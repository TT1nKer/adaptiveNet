// adaptiveNet — Nakao-Mikhailov on CUDA
//
// Mirrors native/rust-wgpu/src/bin/nakao.rs. Mimura-Murray reaction +
// graph Laplacian on a Barabási-Albert network. CSR adjacency on GPU.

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

__global__ void nakao_step(const float2 *in, float2 *out,
                           const uint32_t *row_off, const uint32_t *col_idx,
                           uint32_t N, float Du, float Dv,
                           float a, float b, float c, float d, float dt) {
  uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i >= N) return;
  float2 here = in[i];
  float u = here.x;
  float v = here.y;

  float f_uv = ((a + b * u - u * u) / c - v) * u;
  float g_uv = (u - (1.0f + d * v)) * v;

  uint32_t beg = row_off[i];
  uint32_t end = row_off[i + 1];
  float lap_u = 0.0f, lap_v = 0.0f;
  for (uint32_t k = beg; k < end; ++k) {
    uint32_t j = col_idx[k];
    float2 nb = in[j];
    lap_u += (nb.x - u);
    lap_v += (nb.y - v);
  }

  float nu = u + dt * (f_uv + Du * lap_u);
  float nv = v + dt * (g_uv + Dv * lap_v);
  out[i] = make_float2(nu, nv);
}

struct Args {
  uint32_t N = 200;
  uint32_t m = 3;
  float du = 0.05f;
  float dv = 3.0f;
  uint32_t steps = 4000;
  uint32_t diag = 400;
  uint32_t seed = 1;
  float dt = 0.05f;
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
    else if (std::strcmp(arg, "-m") == 0) a.m = std::atoi(need(arg));
    else if (std::strcmp(arg, "--du") == 0) a.du = std::atof(need(arg));
    else if (std::strcmp(arg, "--dv") == 0) a.dv = std::atof(need(arg));
    else if (std::strcmp(arg, "--steps") == 0) a.steps = std::atoi(need(arg));
    else if (std::strcmp(arg, "--diag") == 0) a.diag = std::atoi(need(arg));
    else if (std::strcmp(arg, "--dt") == 0) a.dt = std::atof(need(arg));
    else if (std::strcmp(arg, "--seed") == 0) a.seed = std::atoi(need(arg));
    else if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
      std::printf("Usage: nakao [-N N] [-m M] [--du F] [--dv F] [--steps N] [--diag K] [--dt DT] [--seed N]\n");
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

static void build_ba(uint32_t N, uint32_t m, uint32_t *rng_state,
                     std::vector<std::vector<uint32_t>> &adj,
                     uint32_t &edge_count) {
  uint32_t m0 = m + 1;
  adj.assign(N, std::vector<uint32_t>());
  for (uint32_t i = 0; i < m0; ++i) {
    for (uint32_t j = i + 1; j < m0; ++j) {
      adj[i].push_back(j);
      adj[j].push_back(i);
    }
  }
  uint32_t total_degree = m0 * (m0 - 1);
  for (uint32_t i = m0; i < N; ++i) {
    std::vector<uint32_t> chosen;
    chosen.reserve(m);
    uint32_t tries = 0;
    while (chosen.size() < m && tries < m * 10u) {
      float r = mulberry32_next(rng_state);
      uint32_t target = static_cast<uint32_t>(r * total_degree);
      uint32_t acc = 0;
      uint32_t pick = 0;
      for (uint32_t j = 0; j < i; ++j) {
        acc += static_cast<uint32_t>(adj[j].size());
        if (target < acc) { pick = j; break; }
      }
      bool dup = false;
      for (uint32_t c : chosen) if (c == pick) { dup = true; break; }
      if (!dup) chosen.push_back(pick);
      ++tries;
    }
    for (uint32_t j : chosen) {
      adj[i].push_back(j);
      adj[j].push_back(i);
    }
    total_degree += 2u * static_cast<uint32_t>(chosen.size());
  }
  edge_count = total_degree / 2u;
}

int main(int argc, char **argv) {
  Args args = parse_args(argc, argv);

  int device;
  cudaDeviceProp prop;
  CUDA_CHECK(cudaGetDevice(&device));
  CUDA_CHECK(cudaGetDeviceProperties(&prop, device));
  std::printf("# device: %s (sm_%d%d)\n", prop.name, prop.major, prop.minor);

  uint32_t rng_state = args.seed > 0 ? args.seed : 1;

  std::vector<std::vector<uint32_t>> adj;
  uint32_t edge_count = 0;
  build_ba(args.N, args.m, &rng_state, adj, edge_count);
  std::printf("# topology: BA, N=%u, edges=%u, avg_deg=%.2f\n",
              args.N, edge_count, 2.0 * edge_count / args.N);

  std::vector<uint32_t> row_off(args.N + 1, 0);
  std::vector<uint32_t> col_idx;
  for (uint32_t i = 0; i < args.N; ++i) {
    for (uint32_t j : adj[i]) col_idx.push_back(j);
    row_off[i + 1] = static_cast<uint32_t>(col_idx.size());
  }

  std::vector<float2> host_state(args.N);
  for (uint32_t i = 0; i < args.N; ++i) {
    float r1 = mulberry32_next(&rng_state);
    float r2 = mulberry32_next(&rng_state);
    host_state[i] = make_float2(5.0f + (r1 - 0.5f) * 0.5f,
                                10.0f + (r2 - 0.5f) * 0.5f);
  }

  float2 *d_a = nullptr, *d_b = nullptr;
  uint32_t *d_row = nullptr, *d_col = nullptr;
  CUDA_CHECK(cudaMalloc(&d_a, args.N * sizeof(float2)));
  CUDA_CHECK(cudaMalloc(&d_b, args.N * sizeof(float2)));
  CUDA_CHECK(cudaMalloc(&d_row, (args.N + 1) * sizeof(uint32_t)));
  CUDA_CHECK(cudaMalloc(&d_col, col_idx.size() * sizeof(uint32_t)));
  CUDA_CHECK(cudaMemcpy(d_a, host_state.data(), args.N * sizeof(float2), cudaMemcpyHostToDevice));
  CUDA_CHECK(cudaMemcpy(d_row, row_off.data(), (args.N + 1) * sizeof(uint32_t), cudaMemcpyHostToDevice));
  CUDA_CHECK(cudaMemcpy(d_col, col_idx.data(), col_idx.size() * sizeof(uint32_t), cudaMemcpyHostToDevice));

  uint32_t threads = 64;
  uint32_t blocks = (args.N + threads - 1) / threads;

  auto t_start = std::chrono::steady_clock::now();
  std::printf("# step\tmean_u\tsigma_u\n");

  for (uint32_t step = 0; step < args.steps; ++step) {
    if ((step & 1u) == 0u)
      nakao_step<<<blocks, threads>>>(d_a, d_b, d_row, d_col, args.N, args.du, args.dv, 35.0f, 16.0f, 9.0f, 0.4f, args.dt);
    else
      nakao_step<<<blocks, threads>>>(d_b, d_a, d_row, d_col, args.N, args.du, args.dv, 35.0f, 16.0f, 9.0f, 0.4f, args.dt);

    if (step % args.diag == 0u || step == args.steps - 1u) {
      float2 *latest = ((step & 1u) == 0u) ? d_b : d_a;
      CUDA_CHECK(cudaMemcpy(host_state.data(), latest, args.N * sizeof(float2), cudaMemcpyDeviceToHost));
      double s_u = 0.0, s_uu = 0.0;
      for (uint32_t i = 0; i < args.N; ++i) {
        double u = host_state[i].x;
        s_u += u; s_uu += u * u;
      }
      double nf = args.N;
      double mean_u = s_u / nf;
      double var_u = s_uu / nf - mean_u * mean_u; if (var_u < 0.0) var_u = 0.0;
      std::printf("%u\t%.6f\t%.6f\n", step, mean_u, std::sqrt(var_u));
    }
  }
  CUDA_CHECK(cudaDeviceSynchronize());
  double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
  std::printf("# elapsed: %.3fs\n", elapsed);
  std::printf("# %.0f steps/sec\n", args.steps / elapsed);
  cudaFree(d_a); cudaFree(d_b); cudaFree(d_row); cudaFree(d_col);
  return 0;
}
