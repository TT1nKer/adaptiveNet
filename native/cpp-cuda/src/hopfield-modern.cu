// adaptiveNet — Modern Hopfield (Ramsauer 2020) on CUDA
//
// Mirrors native/rust-wgpu/src/bin/hopfield-modern.rs.
//
// Two kernels per step:
//   overlap_kernel:  P blocks of 256 threads, each block computes one
//                    overlap_p = (1/N) Σ_i ξ_p[i] · ξ[i] via shared-mem reduction
//   combine_kernel:  N threads total, each computes softmax + new-state sign
//
// At high β the softmax sharpens to one-hot — exponential capacity in N.

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include <cuda_runtime.h>

#define CUDA_CHECK(x)                                                         \
  do {                                                                        \
    cudaError_t err = (x);                                                    \
    if (err != cudaSuccess) {                                                 \
      std::fprintf(stderr, "CUDA error %s:%d: %s\n", __FILE__, __LINE__,      \
                   cudaGetErrorString(err));                                  \
      std::exit(1);                                                           \
    }                                                                         \
  } while (0)

__global__ void overlap_kernel(const int *patterns, const int *xin,
                               float *overlaps, uint32_t N) {
  __shared__ float partial[256];
  uint32_t p = blockIdx.x;
  uint32_t lane = threadIdx.x;
  size_t pat_off = (size_t)p * N;

  float s = 0.0f;
  for (uint32_t i = lane; i < N; i += 256u) {
    s += static_cast<float>(patterns[pat_off + i]) * static_cast<float>(xin[i]);
  }
  partial[lane] = s;
  __syncthreads();

  for (uint32_t stride = 128u; stride > 0u; stride >>= 1u) {
    if (lane < stride) partial[lane] += partial[lane + stride];
    __syncthreads();
  }
  if (lane == 0u) overlaps[p] = partial[0] / static_cast<float>(N);
}

__global__ void combine_kernel(const int *patterns, int *xout,
                               const float *overlaps, uint32_t N, uint32_t P,
                               float beta) {
  uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i >= N) return;

  float max_a = overlaps[0];
  for (uint32_t p = 1; p < P; ++p) {
    if (overlaps[p] > max_a) max_a = overlaps[p];
  }
  float sum_e = 0.0f;
  for (uint32_t p = 0; p < P; ++p) sum_e += expf(beta * (overlaps[p] - max_a));

  float x_new = 0.0f;
  for (uint32_t p = 0; p < P; ++p) {
    float w = expf(beta * (overlaps[p] - max_a)) / sum_e;
    x_new += w * static_cast<float>(patterns[(size_t)p * N + i]);
  }
  xout[i] = (x_new >= 0.0f) ? 1 : -1;
}

struct Args {
  uint32_t N = 1024;
  uint32_t P = 200;
  float beta = 10.0f;
  float noise = 0.30f;
  uint32_t target = 0;
  uint32_t steps = 30;
  uint32_t seed = 1;
};

static Args parse_args(int argc, char **argv) {
  Args a;
  for (int i = 1; i < argc; ++i) {
    const char *arg = argv[i];
    auto need = [&](const char *flag) -> const char * {
      if (i + 1 >= argc) { std::fprintf(stderr, "# error: %s requires a value\n", flag); std::exit(2); }
      return argv[++i];
    };
    if (std::strcmp(arg, "-N") == 0 || std::strcmp(arg, "--n") == 0) a.N = std::atoi(need(arg));
    else if (std::strcmp(arg, "-P") == 0 || std::strcmp(arg, "--num-patterns") == 0) a.P = std::atoi(need(arg));
    else if (std::strcmp(arg, "--beta") == 0) a.beta = std::atof(need(arg));
    else if (std::strcmp(arg, "--noise") == 0) a.noise = std::atof(need(arg));
    else if (std::strcmp(arg, "--target") == 0) a.target = std::atoi(need(arg));
    else if (std::strcmp(arg, "--steps") == 0) a.steps = std::atoi(need(arg));
    else if (std::strcmp(arg, "--seed") == 0) a.seed = std::atoi(need(arg));
    else if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
      std::printf("Usage: hopfield-modern [-N N] [-P P] [--beta F] [--noise F] [--target IDX] [--steps N] [--seed N]\n");
      std::exit(0);
    } else { std::fprintf(stderr, "# warning: unrecognised arg `%s`\n", arg); }
  }
  return a;
}

static float mulberry32_next(uint32_t *state) {
  *state += 0x6d2b79f5u;
  uint32_t t = *state;
  t = (t ^ (t >> 15)) * (t | 1);
  t ^= t + ((t ^ (t >> 7)) * (t | 61));
  return static_cast<float>((t ^ (t >> 14))) / 4294967296.0f;
}

int main(int argc, char **argv) {
  Args args = parse_args(argc, argv);
  if (args.target >= args.P) {
    std::fprintf(stderr, "# error: --target %u >= --num-patterns %u\n", args.target, args.P);
    std::exit(2);
  }

  int device;
  cudaDeviceProp prop;
  CUDA_CHECK(cudaGetDevice(&device));
  CUDA_CHECK(cudaGetDeviceProperties(&prop, device));
  std::printf("# device: %s (sm_%d%d)\n", prop.name, prop.major, prop.minor);

  size_t N = args.N;
  size_t P = args.P;
  uint32_t rng_state = args.seed > 0 ? args.seed : 1;

  std::vector<int> patterns(P * N);
  for (size_t i = 0; i < P * N; ++i) {
    float r = mulberry32_next(&rng_state);
    patterns[i] = (r < 0.5f) ? 1 : -1;
  }
  size_t target_off = (size_t)args.target * N;
  std::vector<int> target_local(patterns.begin() + target_off,
                                patterns.begin() + target_off + N);
  std::vector<int> x(N);
  for (size_t i = 0; i < N; ++i) {
    float r = mulberry32_next(&rng_state);
    x[i] = (r < args.noise) ? -patterns[target_off + i] : patterns[target_off + i];
  }

  int *d_pat = nullptr, *d_xa = nullptr, *d_xb = nullptr;
  float *d_ovl = nullptr;
  CUDA_CHECK(cudaMalloc(&d_pat, P * N * sizeof(int)));
  CUDA_CHECK(cudaMalloc(&d_xa, N * sizeof(int)));
  CUDA_CHECK(cudaMalloc(&d_xb, N * sizeof(int)));
  CUDA_CHECK(cudaMalloc(&d_ovl, P * sizeof(float)));
  CUDA_CHECK(cudaMemcpy(d_pat, patterns.data(), P * N * sizeof(int), cudaMemcpyHostToDevice));
  CUDA_CHECK(cudaMemcpy(d_xa, x.data(), N * sizeof(int), cudaMemcpyHostToDevice));

  uint32_t combine_blocks = (args.N + 63u) / 64u;

  double alpha = static_cast<double>(P) / static_cast<double>(N);
  std::printf("# N = %zu, P = %zu, α = P/N = %.4f, β = %g\n", N, P, alpha, args.beta);
  std::printf("# step\toverlap\n");

  std::vector<int> host_x(N);
  auto report = [&](int *buf, int64_t step) {
    CUDA_CHECK(cudaMemcpy(host_x.data(), buf, N * sizeof(int), cudaMemcpyDeviceToHost));
    int64_t s = 0;
    for (size_t i = 0; i < N; ++i) s += static_cast<int64_t>(host_x[i]) * target_local[i];
    double overlap = static_cast<double>(s) / static_cast<double>(N);
    std::printf("%lld\t%.6f\n", static_cast<long long>(step), overlap);
  };
  report(d_xa, 0);

  auto t_start = std::chrono::steady_clock::now();
  for (uint32_t step = 0; step < args.steps; ++step) {
    int *xin = ((step & 1u) == 0u) ? d_xa : d_xb;
    int *xout = ((step & 1u) == 0u) ? d_xb : d_xa;
    overlap_kernel<<<args.P, 256>>>(d_pat, xin, d_ovl, args.N);
    combine_kernel<<<combine_blocks, 64>>>(d_pat, xout, d_ovl, args.N, args.P, args.beta);
    report(xout, static_cast<int64_t>(step) + 1);
  }
  CUDA_CHECK(cudaDeviceSynchronize());

  double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
  std::printf("# elapsed: %.3fs\n", elapsed);
  std::printf("# %.0f sweeps/sec\n", args.steps / elapsed);
  cudaFree(d_pat); cudaFree(d_xa); cudaFree(d_xb); cudaFree(d_ovl);
  return 0;
}
