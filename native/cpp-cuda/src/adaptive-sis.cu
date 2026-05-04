// adaptiveNet — Adaptive SIS (Gross-D'Lima-Blasius PRL 2006), CPU port.
// Cascade-style sequential model. CUDA workspace runtime presence only;
// this binary doesn't use the GPU.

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
  uint32_t N = 800; uint32_t k = 6;
  float w = 0.30f, p = 0.10f, r = 0.05f, init_inf = 0.10f;
  uint32_t steps = 500, diag = 25, seed = 1;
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
    else if (std::strcmp(arg, "-k") == 0) a.k = std::atoi(need(arg));
    else if (std::strcmp(arg, "-w") == 0) a.w = std::atof(need(arg));
    else if (std::strcmp(arg, "-p") == 0) a.p = std::atof(need(arg));
    else if (std::strcmp(arg, "-r") == 0) a.r = std::atof(need(arg));
    else if (std::strcmp(arg, "--init-inf") == 0) a.init_inf = std::atof(need(arg));
    else if (std::strcmp(arg, "--steps") == 0) a.steps = std::atoi(need(arg));
    else if (std::strcmp(arg, "--diag") == 0) a.diag = std::atoi(need(arg));
    else if (std::strcmp(arg, "--seed") == 0) a.seed = std::atoi(need(arg));
    else if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
      std::printf("Usage: adaptive-sis [-N N] [-k K] [-w W] [-p P] [-r R] [--init-inf F] [--steps N] [--diag K] [--seed N]\n");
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
  int dev; cudaDeviceProp prop;
  if (cudaGetDevice(&dev) == cudaSuccess && cudaGetDeviceProperties(&prop, dev) == cudaSuccess) {
    std::printf("# device: %s (sm_%d%d) — but this binary is CPU-only\n", prop.name, prop.major, prop.minor);
  }
  std::printf("# runtime: cpu (adaptive-sis: edge rewiring is sequential)\n");

  uint32_t N = args.N;
  std::vector<std::vector<uint32_t>> adj(N);
  std::vector<std::pair<uint32_t, uint32_t>> edges;
  uint32_t rng_state = args.seed > 0 ? args.seed : 1;
  double p_er = static_cast<double>(args.k) / static_cast<double>(N - 1);
  for (uint32_t i = 0; i < N; ++i) {
    for (uint32_t j = i + 1; j < N; ++j) {
      if (mulberry32_next(&rng_state) < p_er) {
        adj[i].push_back(j); adj[j].push_back(i);
        edges.emplace_back(i, j);
      }
    }
  }
  double avg_deg = 2.0 * edges.size() / static_cast<double>(N);
  std::printf("# topology: ER, N=%u, edges=%zu, avg_deg=%.2f (target k=%u)\n",
              N, edges.size(), avg_deg, args.k);

  std::vector<uint8_t> state(N, 0);
  for (uint32_t i = 0; i < N; ++i) {
    if (mulberry32_next(&rng_state) < args.init_inf) state[i] = 1;
  }

  float p_star = args.w / (static_cast<float>(avg_deg) * (1.0f - std::exp(-args.w / args.r)));
  std::printf("# w = %g, p = %g, r = %g, paper-Eq1 p* ≈ %.4f\n",
              args.w, args.p, args.r, p_star);
  std::printf("# step\tfrac_I\tfrac_SI_edges\n");

  auto t_start = std::chrono::steady_clock::now();
  for (uint32_t step = 0; step < args.steps; ++step) {
    std::vector<std::pair<uint32_t, uint32_t>> si_edges;
    for (auto &e : edges) {
      if (state[e.first] != state[e.second]) si_edges.push_back(e);
    }
    for (size_t m = si_edges.size(); m > 1; --m) {
      size_t k2 = static_cast<size_t>(mulberry32_next(&rng_state) * m);
      if (k2 >= m) k2 = m - 1;
      std::swap(si_edges[m - 1], si_edges[k2]);
    }
    for (auto &e : si_edges) {
      uint32_t i = e.first, j = e.second;
      auto pos_j_in_i = std::find(adj[i].begin(), adj[i].end(), j);
      if (pos_j_in_i == adj[i].end()) continue;
      if (state[i] == state[j]) continue;
      uint32_t s_node = state[i] == 0 ? i : j;
      bool do_rewire = mulberry32_next(&rng_state) < args.w;
      bool do_infect = mulberry32_next(&rng_state) < args.p;
      if (do_rewire) {
        adj[i].erase(pos_j_in_i);
        auto pos_i_in_j = std::find(adj[j].begin(), adj[j].end(), i);
        if (pos_i_in_j != adj[j].end()) adj[j].erase(pos_i_in_j);
        uint32_t lo = i < j ? i : j, hi = i < j ? j : i;
        for (size_t e_i = 0; e_i < edges.size(); ++e_i) {
          if (edges[e_i].first == lo && edges[e_i].second == hi) {
            edges[e_i] = edges.back();
            edges.pop_back();
            break;
          }
        }
        for (int attempt = 0; attempt < 30; ++attempt) {
          uint32_t cand = static_cast<uint32_t>(mulberry32_next(&rng_state) * N);
          if (cand >= N) cand = N - 1;
          if (cand == s_node) continue;
          if (state[cand] != 0) continue;
          bool already = false;
          for (uint32_t nb : adj[s_node]) if (nb == cand) { already = true; break; }
          if (already) continue;
          adj[s_node].push_back(cand); adj[cand].push_back(s_node);
          uint32_t lo2 = s_node < cand ? s_node : cand;
          uint32_t hi2 = s_node < cand ? cand : s_node;
          edges.emplace_back(lo2, hi2);
          break;
        }
      }
      if (do_infect) state[s_node] = 1;
    }
    for (uint32_t i = 0; i < N; ++i) {
      if (state[i] == 1 && mulberry32_next(&rng_state) < args.r) state[i] = 0;
    }
    if (step % args.diag == 0u || step == args.steps - 1u) {
      uint32_t inf = 0; for (uint32_t i = 0; i < N; ++i) inf += state[i];
      uint32_t si = 0; for (auto &e : edges) if (state[e.first] != state[e.second]) ++si;
      double frac_si = edges.empty() ? 0.0 : static_cast<double>(si) / static_cast<double>(edges.size());
      std::printf("%u\t%.6f\t%.6f\n", step, static_cast<double>(inf) / N, frac_si);
    }
  }
  double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
  std::printf("# elapsed: %.3fs\n", elapsed);
  std::printf("# %.0f steps/sec\n", args.steps / elapsed);
  return 0;
}
