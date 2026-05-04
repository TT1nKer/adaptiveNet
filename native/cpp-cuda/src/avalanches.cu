// adaptiveNet — BTW sandpile / Beggs-Plenz avalanches (CPU-only port).
//
// In the cpp-cuda workspace for runtime-set completeness, but doesn't use
// the GPU — cascade resolution has fundamental data dependencies that
// resist parallel update. Mirrors native/rust-wgpu/src/bin/avalanches.rs.

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include <cuda_runtime.h>

struct Args {
  uint32_t size = 96;
  float dose = 0.10f;
  float dissipation = 0.04f;
  uint32_t drives = 50000;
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
    else if (std::strcmp(arg, "--dose") == 0) a.dose = std::atof(need(arg));
    else if (std::strcmp(arg, "--eps") == 0 || std::strcmp(arg, "--dissipation") == 0) a.dissipation = std::atof(need(arg));
    else if (std::strcmp(arg, "--drives") == 0) a.drives = std::atoi(need(arg));
    else if (std::strcmp(arg, "--seed") == 0) a.seed = std::atoi(need(arg));
    else if (std::strcmp(arg, "-h") == 0 || std::strcmp(arg, "--help") == 0) {
      std::printf("Usage: avalanches [--size N] [--dose D] [--eps E] [--drives N] [--seed N]\n");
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

  // Print device info even though we don't use the GPU — confirms CUDA env.
  int device;
  cudaDeviceProp prop;
  if (cudaGetDevice(&device) == cudaSuccess && cudaGetDeviceProperties(&prop, device) == cudaSuccess) {
    std::printf("# device: %s (sm_%d%d) — but this binary is CPU-only\n", prop.name, prop.major, prop.minor);
  }
  std::printf("# runtime: cpu (avalanches: cascade is sequential by data dependency)\n");

  size_t cols = args.size, rows = args.size;
  size_t n = cols * rows;
  std::vector<float> activity(n, 0.0f);
  std::vector<float> age(n, 1000.0f);
  uint32_t rng_state = args.seed > 0 ? args.seed : 1;
  for (size_t i = 0; i < n; ++i) activity[i] = mulberry32_next(&rng_state) * 0.5f;

  float threshold = 1.0f;
  float transfer_fraction = (1.0f - args.dissipation) / 4.0f;

  auto nbrs = [cols, rows](size_t i, size_t out[4]) {
    size_t r = i / cols;
    size_t c = i - r * cols;
    out[0] = r * cols + (c + cols - 1) % cols;
    out[1] = r * cols + (c + 1) % cols;
    out[2] = ((r + rows - 1) % rows) * cols + c;
    out[3] = ((r + 1) % rows) * cols + c;
  };

  std::vector<size_t> stack;
  stack.reserve(n);

  const int max_bins = 24;
  std::vector<uint64_t> hist(max_bins, 0);
  size_t max_size = 0;
  uint64_t total_fires = 0;
  uint64_t nonzero_avalanches = 0;

  std::printf("# drives = %u, size = %ux%u, eps = %.3f, dose = %.3f\n",
              args.drives, args.size, args.size, args.dissipation, args.dose);
  auto t_start = std::chrono::steady_clock::now();

  for (uint32_t drive = 0; drive < args.drives; ++drive) {
    for (size_t i = 0; i < n; ++i) {
      if (age[i] < 1000.0f) age[i] = age[i] + 1.0f;
    }
    float r = mulberry32_next(&rng_state);
    size_t seed_i = static_cast<size_t>(r * static_cast<float>(n));
    if (seed_i >= n) seed_i = n - 1;
    activity[seed_i] += args.dose;

    size_t size = 0;
    if (activity[seed_i] >= threshold) stack.push_back(seed_i);
    while (!stack.empty()) {
      size_t i = stack.back();
      stack.pop_back();
      if (activity[i] < threshold) continue;
      activity[i] -= threshold;
      age[i] = 0.0f;
      ++size;
      size_t nb[4];
      nbrs(i, nb);
      for (int p = 0; p < 4; ++p) {
        size_t j = nb[p];
        activity[j] += threshold * transfer_fraction;
        if (activity[j] >= threshold && age[j] > 0.0f) {
          stack.push_back(j);
          if (stack.size() > 16 * n) break;
        }
      }
      if (stack.size() > 16 * n) break;
    }
    if (size > 0) {
      ++nonzero_avalanches;
      total_fires += size;
      if (size > max_size) max_size = size;
      int bin = (size > 0) ? static_cast<int>(std::log2(static_cast<float>(size))) : 0;
      if (bin >= max_bins) bin = max_bins - 1;
      hist[bin]++;
    }
  }
  auto elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();

  std::printf("# drives_with_avalanche = %llu, total_fires = %llu, max_avalanche = %zu\n",
              static_cast<unsigned long long>(nonzero_avalanches),
              static_cast<unsigned long long>(total_fires), max_size);
  std::printf("# avalanche size histogram (log2 bins):\n");
  std::printf("# bin\tlow\thigh\tcount\n");
  for (int b = 0; b < max_bins; ++b) {
    if (hist[b] == 0) continue;
    uint64_t lo = 1ULL << b;
    uint64_t hi = (1ULL << (b + 1)) - 1;
    std::printf("%d\t%llu\t%llu\t%llu\n", b,
                static_cast<unsigned long long>(lo),
                static_cast<unsigned long long>(hi),
                static_cast<unsigned long long>(hist[b]));
  }
  std::printf("# elapsed: %.3fs\n", elapsed);
  std::printf("# %.0f drives/sec\n", args.drives / elapsed);
  return 0;
}
