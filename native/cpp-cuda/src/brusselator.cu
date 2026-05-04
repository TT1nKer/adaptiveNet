// adaptiveNet — Brusselator on CUDA
//
// Mirrors native/rust-wgpu/src/bin/brusselator.rs.
//   du/dt = D_u ∇²u + a − (b + 1) u + u² v
//   dv/dt = D_v ∇²v + b u − u² v
// Stiff: dt ≲ 0.04 at default (a=4.5, b=7.5, D_v=2.4).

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

__global__ void brus_step(const float2 *in, float2 *out, uint32_t size,
                          float Du, float Dv, float a, float b, float dt) {
  uint32_t c = blockIdx.x * blockDim.x + threadIdx.x;
  uint32_t r = blockIdx.y * blockDim.y + threadIdx.y;
  if (r >= size || c >= size) return;
  uint32_t i = r * size + c;
  float2 here = in[i];
  float u = here.x;
  float v = here.y;
  float2 nl = in[r * size + (c + size - 1u) % size];
  float2 nr = in[r * size + (c + 1u) % size];
  float2 nu = in[((r + size - 1u) % size) * size + c];
  float2 nd = in[((r + 1u) % size) * size + c];
  float lap_u = (nl.x + nr.x + nu.x + nd.x) - 4.0f * u;
  float lap_v = (nl.y + nr.y + nu.y + nd.y) - 4.0f * v;
  float react_u = a - (b + 1.0f) * u + u * u * v;
  float react_v = b * u - u * u * v;
  float nu_val = u + dt * (Du * lap_u + react_u);
  float nv_val = v + dt * (Dv * lap_v + react_v);
  if (nu_val < 0.0f) nu_val = 0.0f; else if (nu_val > 20.0f) nu_val = 20.0f;
  if (nv_val < 0.0f) nv_val = 0.0f; else if (nv_val > 20.0f) nv_val = 20.0f;
  out[i] = make_float2(nu_val, nv_val);
}

struct Args {
  uint32_t size = 160;
  float a = 4.5f;
  float b = 7.5f;
  float du = 0.3f;
  float dv = 2.4f;
  uint32_t steps = 4000;
  uint32_t diag = 400;
  uint32_t seed = 1;
  float dt = 0.02f;
};

static Args parse_args(int argc, char **argv) {
  Args a;
  for (int i = 1; i < argc; ++i) {
    const char *arg = argv[i];
    auto need = [&](const char *flag) -> const char * {
      if (i + 1 >= argc) { std::fprintf(stderr, "# error: %s requires a value\n", flag); std::exit(2); }
      return argv[++i];
    };
    if (std::strcmp(arg, "--size") == 0) a.size = std::atoi(need(arg));
    else if (std::strcmp(arg, "-a") == 0) a.a = std::atof(need(arg));
    else if (std::strcmp(arg, "-b") == 0) a.b = std::atof(need(arg));
    else if (std::strcmp(arg, "--du") == 0) a.du = std::atof(need(arg));
    else if (std::strcmp(arg, "--dv") == 0) a.dv = std::atof(need(arg));
    else if (std::strcmp(arg, "--steps") == 0) a.steps = std::atoi(need(arg));
    else if (std::strcmp(arg, "--diag") == 0) a.diag = std::atoi(need(arg));
    else if (std::strcmp(arg, "--dt") == 0) a.dt = std::atof(need(arg));
    else if (std::strcmp(arg, "--seed") == 0) a.seed = std::atoi(need(arg));
    else if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
      std::printf("Usage: brusselator [--size N] [-a A] [-b B] [--du F] [--dv F] [--steps N] [--diag N] [--dt DT] [--seed N]\n");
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

  int device;
  cudaDeviceProp prop;
  CUDA_CHECK(cudaGetDevice(&device));
  CUDA_CHECK(cudaGetDeviceProperties(&prop, device));
  std::printf("# device: %s (sm_%d%d)\n", prop.name, prop.major, prop.minor);

  size_t n = static_cast<size_t>(args.size) * args.size;
  float u0 = args.a;
  float v0 = args.b / args.a;
  float u_amp = u0 * 0.3f;
  float v_amp = v0 * 0.5f; if (v_amp < 0.3f) v_amp = 0.3f;

  std::vector<float2> host_state(n);
  uint32_t rng_state = args.seed > 0 ? args.seed : 1;
  for (size_t i = 0; i < n; ++i) {
    float r1 = mulberry32_next(&rng_state);
    float r2 = mulberry32_next(&rng_state);
    host_state[i] = make_float2(u0 + (r1 - 0.5f) * u_amp,
                                v0 + (r2 - 0.5f) * v_amp);
  }

  float2 *d_a = nullptr, *d_b = nullptr;
  CUDA_CHECK(cudaMalloc(&d_a, n * sizeof(float2)));
  CUDA_CHECK(cudaMalloc(&d_b, n * sizeof(float2)));
  CUDA_CHECK(cudaMemcpy(d_a, host_state.data(), n * sizeof(float2), cudaMemcpyHostToDevice));

  dim3 block(16, 16);
  dim3 grid((args.size + 15u) / 16u, (args.size + 15u) / 16u);

  auto t_start = std::chrono::steady_clock::now();
  std::printf("# step\tmean_u\tsigma_u\n");

  for (uint32_t step = 0; step < args.steps; ++step) {
    if ((step & 1u) == 0u)
      brus_step<<<grid, block>>>(d_a, d_b, args.size, args.du, args.dv, args.a, args.b, args.dt);
    else
      brus_step<<<grid, block>>>(d_b, d_a, args.size, args.du, args.dv, args.a, args.b, args.dt);

    if (step % args.diag == 0u || step == args.steps - 1u) {
      float2 *latest = ((step & 1u) == 0u) ? d_b : d_a;
      CUDA_CHECK(cudaMemcpy(host_state.data(), latest, n * sizeof(float2), cudaMemcpyDeviceToHost));
      double s_u = 0.0, s_uu = 0.0;
      for (size_t i = 0; i < n; ++i) {
        double u = host_state[i].x;
        s_u += u; s_uu += u * u;
      }
      double nf = static_cast<double>(n);
      double mean_u = s_u / nf;
      double var_u = s_uu / nf - mean_u * mean_u; if (var_u < 0.0) var_u = 0.0;
      double sigma_u = std::sqrt(var_u);
      std::printf("%u\t%.6f\t%.6f\n", step, mean_u, sigma_u);
    }
  }
  CUDA_CHECK(cudaDeviceSynchronize());
  double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
  std::printf("# elapsed: %.3fs\n", elapsed);
  std::printf("# %.0f steps/sec\n", args.steps / elapsed);
  cudaFree(d_a); cudaFree(d_b);
  return 0;
}
