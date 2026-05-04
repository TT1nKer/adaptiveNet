// adaptiveNet — Leaky Integrate-and-Fire neurons on a 2D grid (CUDA).
// Mirrors native/rust-wgpu/src/bin/lif.rs and shaders/lif.wgsl.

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

__global__ void lif_step(const float2 *in, float2 *out, uint32_t size,
                         uint32_t drive_radius, float W_syn, float I_drive,
                         float tau, float threshold, float V_rest, float dt,
                         uint32_t T_ref, uint32_t age_cap) {
  uint32_t c = blockIdx.x * blockDim.x + threadIdx.x;
  uint32_t r = blockIdx.y * blockDim.y + threadIdx.y;
  if (r >= size || c >= size) return;
  uint32_t i = r * size + c;
  float2 here = in[i];
  float V = here.x;
  float age = here.y;

  if (age < static_cast<float>(T_ref)) {
    out[i] = make_float2(V_rest, age + 1.0f);
    return;
  }

  float2 nl = in[r * size + (c + size - 1u) % size];
  float2 nr = in[r * size + (c + 1u) % size];
  float2 nu = in[((r + size - 1u) % size) * size + c];
  float2 nd = in[((r + 1u) % size) * size + c];
  float syn = 0.0f;
  if (nl.y == 0.0f) syn += W_syn;
  if (nr.y == 0.0f) syn += W_syn;
  if (nu.y == 0.0f) syn += W_syn;
  if (nd.y == 0.0f) syn += W_syn;

  uint32_t cx = size / 2u;
  uint32_t cy = size / 2u;
  int dr = static_cast<int>(r) - static_cast<int>(cy);
  int dc = static_cast<int>(c) - static_cast<int>(cx);
  uint32_t adr = static_cast<uint32_t>(dr < 0 ? -dr : dr);
  uint32_t adc = static_cast<uint32_t>(dc < 0 ? -dc : dc);
  float drive = (adr <= drive_radius && adc <= drive_radius) ? I_drive : 0.0f;

  float V_next = V + dt * (-V / tau + syn + drive);

  if (V_next >= threshold) {
    out[i] = make_float2(V_rest, 0.0f);
  } else {
    float new_age = age + 1.0f;
    if (new_age > static_cast<float>(age_cap)) new_age = static_cast<float>(age_cap);
    out[i] = make_float2(V_next, new_age);
  }
}

struct Args {
  uint32_t size = 96;
  float W_syn = 1.0f;
  float I_drive = 0.5f;
  uint32_t steps = 1000;
  uint32_t diag = 50;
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
    if (std::strcmp(arg, "--size") == 0) a.size = std::atoi(need(arg));
    else if (std::strcmp(arg, "--w-syn") == 0) a.W_syn = std::atof(need(arg));
    else if (std::strcmp(arg, "--i-drive") == 0) a.I_drive = std::atof(need(arg));
    else if (std::strcmp(arg, "--steps") == 0) a.steps = std::atoi(need(arg));
    else if (std::strcmp(arg, "--diag") == 0) a.diag = std::atoi(need(arg));
    else if (std::strcmp(arg, "--seed") == 0) a.seed = std::atoi(need(arg));
    else if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
      std::printf("Usage: lif [--size N] [--w-syn W] [--i-drive I] [--steps N] [--diag K] [--seed N]\n");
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
  std::vector<float2> host_state(n);
  uint32_t rng_state = args.seed > 0 ? args.seed : 1;
  for (size_t i = 0; i < n; ++i) {
    float r = mulberry32_next(&rng_state);
    host_state[i] = make_float2((r - 0.5f) * 0.1f, 1000.0f);
  }

  float2 *d_a = nullptr, *d_b = nullptr;
  CUDA_CHECK(cudaMalloc(&d_a, n * sizeof(float2)));
  CUDA_CHECK(cudaMalloc(&d_b, n * sizeof(float2)));
  CUDA_CHECK(cudaMemcpy(d_a, host_state.data(), n * sizeof(float2), cudaMemcpyHostToDevice));

  dim3 block(16, 16);
  dim3 grid((args.size + 15u) / 16u, (args.size + 15u) / 16u);

  uint32_t drive_radius = args.size / 16u;
  if (drive_radius < 3u) drive_radius = 3u;

  auto t_start = std::chrono::steady_clock::now();
  std::printf("# step\tfiring_rate\n");

  for (uint32_t step = 0; step < args.steps; ++step) {
    if ((step & 1u) == 0u)
      lif_step<<<grid, block>>>(d_a, d_b, args.size, drive_radius, args.W_syn, args.I_drive,
                                20.0f, 1.0f, 0.0f, 1.0f, 4u, 1000u);
    else
      lif_step<<<grid, block>>>(d_b, d_a, args.size, drive_radius, args.W_syn, args.I_drive,
                                20.0f, 1.0f, 0.0f, 1.0f, 4u, 1000u);

    if (step % args.diag == 0u || step == args.steps - 1u) {
      float2 *latest = ((step & 1u) == 0u) ? d_b : d_a;
      CUDA_CHECK(cudaMemcpy(host_state.data(), latest, n * sizeof(float2), cudaMemcpyDeviceToHost));
      uint32_t spikes = 0;
      for (size_t i = 0; i < n; ++i) if (host_state[i].y == 0.0f) ++spikes;
      double firing = static_cast<double>(spikes) / static_cast<double>(n);
      std::printf("%u\t%.6f\n", step, firing);
    }
  }
  CUDA_CHECK(cudaDeviceSynchronize());
  double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
  std::printf("# elapsed: %.3fs\n", elapsed);
  std::printf("# %.0f steps/sec\n", args.steps / elapsed);
  cudaFree(d_a); cudaFree(d_b);
  return 0;
}
