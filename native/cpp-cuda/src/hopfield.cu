// adaptiveNet — Hopfield (Hebbian) on CUDA
//
// Mirrors native/rust-wgpu/src/bin/hopfield.rs. Covers both classical recall
// (small P) and capacity demo (large P). AGS α_c = P/N ≈ 0.138.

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

__global__ void hop_step(const float *W, const int *xin, int *xout, uint32_t N) {
  uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i >= N) return;
  const float *row = W + (size_t)i * N;
  float s = 0.0f;
  for (uint32_t j = 0; j < N; ++j) {
    s += row[j] * static_cast<float>(xin[j]);
  }
  xout[i] = (s >= 0.0f) ? 1 : -1;
}

struct Args {
  uint32_t N = 1024;
  uint32_t P = 4;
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
    else if (std::strcmp(arg, "--noise") == 0) a.noise = std::atof(need(arg));
    else if (std::strcmp(arg, "--target") == 0) a.target = std::atoi(need(arg));
    else if (std::strcmp(arg, "--steps") == 0) a.steps = std::atoi(need(arg));
    else if (std::strcmp(arg, "--seed") == 0) a.seed = std::atoi(need(arg));
    else if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
      std::printf("Usage: hopfield [-N N] [-P P] [--noise F] [--target IDX] [--steps N] [--seed N]\n");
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

  // ---------- Random ±1 patterns ----------
  std::vector<int> patterns(P * N);
  for (size_t i = 0; i < P * N; ++i) {
    float r = mulberry32_next(&rng_state);
    patterns[i] = (r < 0.5f) ? 1 : -1;
  }

  // ---------- Hebbian W ----------
  std::vector<float> W(N * N, 0.0f);
  for (size_t pat = 0; pat < P; ++pat) {
    size_t off = pat * N;
    for (size_t i = 0; i < N; ++i) {
      float pi = static_cast<float>(patterns[off + i]);
      size_t row = i * N;
      for (size_t j = 0; j < N; ++j) {
        if (i == j) continue;
        W[row + j] += pi * static_cast<float>(patterns[off + j]);
      }
    }
  }
  float inv = 1.0f / static_cast<float>(N);
  for (size_t i = 0; i < N * N; ++i) W[i] *= inv;

  // ---------- Initial state ----------
  std::vector<int> x(N);
  const int *target = patterns.data() + (size_t)args.target * N;
  for (size_t i = 0; i < N; ++i) {
    float r = mulberry32_next(&rng_state);
    x[i] = (r < args.noise) ? -target[i] : target[i];
  }

  // ---------- GPU buffers ----------
  float *d_W = nullptr;
  int *d_xa = nullptr, *d_xb = nullptr;
  CUDA_CHECK(cudaMalloc(&d_W, N * N * sizeof(float)));
  CUDA_CHECK(cudaMalloc(&d_xa, N * sizeof(int)));
  CUDA_CHECK(cudaMalloc(&d_xb, N * sizeof(int)));
  CUDA_CHECK(cudaMemcpy(d_W, W.data(), N * N * sizeof(float), cudaMemcpyHostToDevice));
  CUDA_CHECK(cudaMemcpy(d_xa, x.data(), N * sizeof(int), cudaMemcpyHostToDevice));

  uint32_t threads = 64;
  uint32_t blocks = (args.N + threads - 1) / threads;

  double alpha = static_cast<double>(P) / static_cast<double>(N);
  std::printf("# N = %zu, P = %zu, α = P/N = %.4f (AGS α_c ≈ 0.138)\n", N, P, alpha);
  std::printf("# step\toverlap\n");

  std::vector<int> host_x(N);
  std::vector<int> target_local(target, target + N);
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
    if ((step & 1u) == 0u) hop_step<<<blocks, threads>>>(d_W, d_xa, d_xb, args.N);
    else                   hop_step<<<blocks, threads>>>(d_W, d_xb, d_xa, args.N);
    int *latest = ((step & 1u) == 0u) ? d_xb : d_xa;
    report(latest, static_cast<int64_t>(step) + 1);
  }
  CUDA_CHECK(cudaDeviceSynchronize());

  double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
  std::printf("# elapsed: %.3fs\n", elapsed);
  std::printf("# %.0f sweeps/sec\n", args.steps / elapsed);
  cudaFree(d_W); cudaFree(d_xa); cudaFree(d_xb);
  return 0;
}
