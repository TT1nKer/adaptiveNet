// adaptiveNet — Pacheco-Traulsen-Nowak coevolving cooperation (PRL 2006), CPU port.
// In cpp-cuda workspace; doesn't use GPU. Mirrors the audited paper-faithful TS impl.

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <algorithm>

#include <cuda_runtime.h>

struct Args {
  uint32_t N = 100;
  float b = 1.0f, c = 0.5f, beta = 0.1f;
  float alpha_c = 0.4f, alpha_d = 0.4f;
  float gamma_cc = 0.1f, gamma_cd = 0.8f, gamma_dd = 0.32f;
  float W = 4.0f, init_c = 0.5f;
  uint32_t steps = 50, diag = 5, seed = 1;
};

static Args parse_args(int argc, char **argv) {
  Args a;
  for (int i = 1; i < argc; ++i) {
    const char *arg = argv[i];
    auto need = [&](const char *flag) -> const char * {
      if (i + 1 >= argc) { std::fprintf(stderr, "# error: %s requires a value\n", flag); std::exit(2); }
      return argv[++i];
    };
    if (std::strcmp(arg, "-N") == 0) a.N = std::atoi(need(arg));
    else if (std::strcmp(arg, "-b") == 0) a.b = std::atof(need(arg));
    else if (std::strcmp(arg, "-c") == 0) a.c = std::atof(need(arg));
    else if (std::strcmp(arg, "--beta") == 0) a.beta = std::atof(need(arg));
    else if (std::strcmp(arg, "--alpha-c") == 0) a.alpha_c = std::atof(need(arg));
    else if (std::strcmp(arg, "--alpha-d") == 0) a.alpha_d = std::atof(need(arg));
    else if (std::strcmp(arg, "--gamma-cc") == 0) a.gamma_cc = std::atof(need(arg));
    else if (std::strcmp(arg, "--gamma-cd") == 0) a.gamma_cd = std::atof(need(arg));
    else if (std::strcmp(arg, "--gamma-dd") == 0) a.gamma_dd = std::atof(need(arg));
    else if (std::strcmp(arg, "-W") == 0) a.W = std::atof(need(arg));
    else if (std::strcmp(arg, "--init-c") == 0) a.init_c = std::atof(need(arg));
    else if (std::strcmp(arg, "--steps") == 0) a.steps = std::atoi(need(arg));
    else if (std::strcmp(arg, "--diag") == 0) a.diag = std::atoi(need(arg));
    else if (std::strcmp(arg, "--seed") == 0) a.seed = std::atoi(need(arg));
    else if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
      std::printf("Usage: pacheco-2006 [-N N] [-b B] [-c C] [--beta β] [--alpha-c A] [--alpha-d A] [--gamma-cc γ] [--gamma-cd γ] [--gamma-dd γ] [-W W] [--init-c F] [--steps N] [--diag K] [--seed N]\n");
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
static uint32_t rand_int(uint32_t *rng, uint32_t max_) {
  if (max_ == 0) return 0;
  return static_cast<uint32_t>(mulberry32_next(rng) * max_) % max_;
}

static float fitness(uint32_t i, const std::vector<uint8_t> &x,
                     const std::vector<std::vector<uint32_t>> &adj,
                     float b, float c) {
  const auto &ai = adj[i];
  size_t di = ai.size();
  if (di == 0) return 0.0f;
  uint32_t cN = 0;
  for (uint32_t j : ai) if (x[j] == 1) ++cN;
  if (x[i] == 1) return cN * b - di * c;
  return cN * b;
}

int main(int argc, char **argv) {
  Args args = parse_args(argc, argv);
  int dev; cudaDeviceProp prop;
  if (cudaGetDevice(&dev) == cudaSuccess && cudaGetDeviceProperties(&prop, dev) == cudaSuccess) {
    std::printf("# device: %s (sm_%d%d) — but this binary is CPU-only\n", prop.name, prop.major, prop.minor);
  }
  std::printf("# runtime: cpu (pacheco-2006: AL + strategy events sequential)\n");

  uint32_t N = args.N;
  uint32_t rng_state = args.seed > 0 ? args.seed : 1;
  std::vector<std::vector<uint32_t>> adj(N);
  std::vector<std::pair<uint32_t, uint32_t>> edges;
  for (uint32_t i = 0; i < N; ++i) {
    for (uint32_t j = i + 1; j < N; ++j) {
      adj[i].push_back(j); adj[j].push_back(i);
      edges.emplace_back(i, j);
    }
  }
  std::printf("# topology: K_%u init, edges = %zu\n", N, edges.size());

  std::vector<uint8_t> x(N, 0);
  for (uint32_t i = 0; i < N; ++i) {
    if (mulberry32_next(&rng_state) < args.init_c) x[i] = 1;
  }

  float phi_cc = args.alpha_c * args.alpha_c / (args.alpha_c * args.alpha_c + args.gamma_cc);
  float phi_cd = args.alpha_c * args.alpha_d / (args.alpha_c * args.alpha_d + args.gamma_cd);
  float phi_dd = args.alpha_d * args.alpha_d / (args.alpha_d * args.alpha_d + args.gamma_dd);
  std::printf("# φ_CC = %.3f, φ_CD = %.3f, φ_DD = %.3f (equilibrium link densities)\n",
              phi_cc, phi_cd, phi_dd);
  std::printf("# step\tfrac_C\tedges\tfrac_CC\tfrac_CD\tfrac_DD\n");

  size_t al_per_strategy = std::max<size_t>(1, static_cast<size_t>(args.W * static_cast<float>(N) * static_cast<float>(N - 1) * 0.5f));

  auto t_start = std::chrono::steady_clock::now();
  for (uint32_t step = 0; step < args.steps; ++step) {
    for (uint32_t s2 = 0; s2 < N; ++s2) {
      // AL relaxation
      for (size_t t = 0; t < al_per_strategy; ++t) {
        uint32_t i = rand_int(&rng_state, N);
        uint32_t j = rand_int(&rng_state, N);
        if (j == i) j = (j + 1) % N;
        uint8_t xi = x[i], xj = x[j];
        bool connected = false;
        for (uint32_t nb : adj[i]) if (nb == j) { connected = true; break; }
        if (connected) {
          float g = (xi == xj) ? (xi == 1 ? args.gamma_cc : args.gamma_dd) : args.gamma_cd;
          if (mulberry32_next(&rng_state) < g) {
            auto pos_j = std::find(adj[i].begin(), adj[i].end(), j);
            if (pos_j != adj[i].end()) adj[i].erase(pos_j);
            auto pos_i = std::find(adj[j].begin(), adj[j].end(), i);
            if (pos_i != adj[j].end()) adj[j].erase(pos_i);
            uint32_t lo = i < j ? i : j, hi = i < j ? j : i;
            for (size_t e_i = 0; e_i < edges.size(); ++e_i) {
              if (edges[e_i].first == lo && edges[e_i].second == hi) {
                edges[e_i] = edges.back();
                edges.pop_back();
                break;
              }
            }
          }
        } else {
          float ai = (xi == 1) ? args.alpha_c : args.alpha_d;
          float aj = (xj == 1) ? args.alpha_c : args.alpha_d;
          if (mulberry32_next(&rng_state) < ai * aj) {
            adj[i].push_back(j); adj[j].push_back(i);
            uint32_t lo = i < j ? i : j, hi = i < j ? j : i;
            edges.emplace_back(lo, hi);
          }
        }
      }
      // strategy event
      uint32_t A = rand_int(&rng_state, N);
      uint32_t B = rand_int(&rng_state, N);
      if (B == A) B = (B + 1) % N;
      if (x[A] != x[B]) {
        float f_a = fitness(A, x, adj, args.b, args.c);
        float f_b = fitness(B, x, adj, args.b, args.c);
        float p = 1.0f / (1.0f + std::exp(-args.beta * (f_a - f_b)));
        if (mulberry32_next(&rng_state) < p) x[B] = x[A];
      }
    }

    if (step % args.diag == 0u || step == args.steps - 1u) {
      uint32_t n_c = 0; for (uint32_t i = 0; i < N; ++i) if (x[i] == 1) ++n_c;
      uint32_t cc = 0, cd = 0, dd = 0;
      for (auto &e : edges) {
        if (x[e.first] == 1 && x[e.second] == 1) ++cc;
        else if (x[e.first] == 0 && x[e.second] == 0) ++dd;
        else ++cd;
      }
      size_t total = std::max<size_t>(1, edges.size());
      std::printf("%u\t%.6f\t%zu\t%.4f\t%.4f\t%.4f\n",
                  step, static_cast<double>(n_c) / N, edges.size(),
                  static_cast<double>(cc) / total,
                  static_cast<double>(cd) / total,
                  static_cast<double>(dd) / total);
    }
  }
  double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
  std::printf("# elapsed: %.3fs\n", elapsed);
  std::printf("# %.0f steps/sec\n", args.steps / elapsed);
  return 0;
}
