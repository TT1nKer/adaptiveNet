// adaptiveNet — Coevolving voter (Holme-Newman PRE 2006), CPU port.
// In cpp-cuda workspace; doesn't use GPU.

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <algorithm>

#include <cuda_runtime.h>

struct Args {
  uint32_t N = 400, k = 4, gamma = 10;
  float phi = 0.40f, speed = 5.0f;
  uint32_t steps = 200, diag = 10, seed = 1;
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
    else if (std::strcmp(arg, "-g") == 0 || std::strcmp(arg, "--gamma") == 0) a.gamma = std::atoi(need(arg));
    else if (std::strcmp(arg, "--phi") == 0) a.phi = std::atof(need(arg));
    else if (std::strcmp(arg, "--speed") == 0) a.speed = std::atof(need(arg));
    else if (std::strcmp(arg, "--steps") == 0) a.steps = std::atoi(need(arg));
    else if (std::strcmp(arg, "--diag") == 0) a.diag = std::atoi(need(arg));
    else if (std::strcmp(arg, "--seed") == 0) a.seed = std::atoi(need(arg));
    else if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
      std::printf("Usage: voter [-N N] [-k K] [-g G] [--phi P] [--speed S] [--steps N] [--diag K] [--seed N]\n");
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

static size_t largest_same_op(const std::vector<std::vector<uint32_t>> &adj,
                              const std::vector<uint32_t> &op) {
  size_t n = adj.size();
  std::vector<uint8_t> visited(n, 0);
  size_t max_size = 0;
  std::vector<uint32_t> stack;
  for (size_t start = 0; start < n; ++start) {
    if (visited[start]) continue;
    uint32_t o = op[start];
    stack.clear();
    stack.push_back(static_cast<uint32_t>(start));
    size_t size = 0;
    while (!stack.empty()) {
      uint32_t i = stack.back(); stack.pop_back();
      if (visited[i]) continue;
      visited[i] = 1; ++size;
      for (uint32_t j : adj[i]) {
        if (!visited[j] && op[j] == o) stack.push_back(j);
      }
    }
    if (size > max_size) max_size = size;
  }
  return max_size;
}

int main(int argc, char **argv) {
  Args args = parse_args(argc, argv);
  int dev; cudaDeviceProp prop;
  if (cudaGetDevice(&dev) == cudaSuccess && cudaGetDeviceProperties(&prop, dev) == cudaSuccess) {
    std::printf("# device: %s (sm_%d%d) — but this binary is CPU-only\n", prop.name, prop.major, prop.minor);
  }
  std::printf("# runtime: cpu (voter: vertex/edge mutation is sequential)\n");

  uint32_t N = args.N;
  uint32_t k = args.k;
  uint32_t gamma = args.gamma;
  uint32_t G = std::max(1u, N / gamma);
  uint32_t rng_state = args.seed > 0 ? args.seed : 1;

  std::vector<std::vector<uint32_t>> adj(N);
  std::vector<std::pair<uint32_t, uint32_t>> edges;
  double p_er = static_cast<double>(k) / static_cast<double>(N - 1);
  for (uint32_t i = 0; i < N; ++i) {
    for (uint32_t j = i + 1; j < N; ++j) {
      if (mulberry32_next(&rng_state) < p_er) {
        adj[i].push_back(j); adj[j].push_back(i);
        edges.emplace_back(i, j);
      }
    }
  }
  double avg_deg = 2.0 * edges.size() / static_cast<double>(N);
  std::printf("# topology: ER, N=%u, edges=%zu, avg_deg=%.2f, G=%u\n",
              N, edges.size(), avg_deg, G);

  std::vector<uint32_t> op(N, 0);
  std::vector<std::vector<uint32_t>> members(G);
  for (uint32_t i = 0; i < N; ++i) {
    uint32_t gi = rand_int(&rng_state, G);
    op[i] = gi;
    members[gi].push_back(i);
  }
  std::printf("# φ = %g, paper φ_c (k̄=4, γ=10) ≈ 0.458\n", args.phi);
  std::printf("# step\tS/N\tn_distinct_opinions\n");

  auto t_start = std::chrono::steady_clock::now();
  for (uint32_t step = 0; step < args.steps; ++step) {
    uint32_t ticks = std::max(1u, static_cast<uint32_t>(args.speed * N));
    for (uint32_t t = 0; t < ticks; ++t) {
      uint32_t i = rand_int(&rng_state, N);
      if (adj[i].empty()) continue;
      if (mulberry32_next(&rng_state) < args.phi) {
        uint32_t idx_on_i = rand_int(&rng_state, static_cast<uint32_t>(adj[i].size()));
        uint32_t j = adj[i][idx_on_i];
        uint32_t gi = op[i];
        if (members[gi].empty()) continue;
        int64_t j_prime = -1;
        for (int attempt = 0; attempt < 30; ++attempt) {
          uint32_t cand = members[gi][rand_int(&rng_state, static_cast<uint32_t>(members[gi].size()))];
          if (cand == i) continue;
          if (cand == j) continue;
          bool already = false;
          for (uint32_t nb : adj[i]) if (nb == cand) { already = true; break; }
          if (already) continue;
          j_prime = cand; break;
        }
        if (j_prime < 0) continue;
        uint32_t jp = static_cast<uint32_t>(j_prime);

        adj[i][idx_on_i] = jp;
        auto pos = std::find(adj[j].begin(), adj[j].end(), i);
        if (pos != adj[j].end()) adj[j].erase(pos);
        adj[jp].push_back(i);

        uint32_t lo1 = i < j ? i : j, hi1 = i < j ? j : i;
        uint32_t lo2 = i < jp ? i : jp, hi2 = i < jp ? jp : i;
        for (size_t e_i = 0; e_i < edges.size(); ++e_i) {
          if (edges[e_i].first == lo1 && edges[e_i].second == hi1) {
            edges[e_i] = std::make_pair(lo2, hi2);
            break;
          }
        }
      } else {
        uint32_t j = adj[i][rand_int(&rng_state, static_cast<uint32_t>(adj[i].size()))];
        uint32_t old_op = op[i];
        uint32_t new_op = op[j];
        if (old_op == new_op) continue;
        op[i] = new_op;
        auto pos = std::find(members[old_op].begin(), members[old_op].end(), i);
        if (pos != members[old_op].end()) {
          *pos = members[old_op].back();
          members[old_op].pop_back();
        }
        members[new_op].push_back(i);
      }
    }
    if (step % args.diag == 0u || step == args.steps - 1u) {
      size_t s = largest_same_op(adj, op);
      uint32_t distinct = 0;
      for (auto &m : members) if (!m.empty()) ++distinct;
      std::printf("%u\t%.6f\t%u\n", step, static_cast<double>(s) / N, distinct);
    }
  }
  double elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
  std::printf("# elapsed: %.3fs\n", elapsed);
  std::printf("# %.0f steps/sec\n", args.steps / elapsed);
  return 0;
}
