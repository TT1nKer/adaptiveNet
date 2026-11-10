// Integer-only ising-q24-v1 update; see native/ISING.md for the numerical
// contract.
#include "../../common/ising.hpp"
#include <algorithm>
#include <cuda_runtime.h>
#define CUDA_CHECK(call)                                                       \
  do {                                                                         \
    auto err = (call);                                                         \
    if (err != cudaSuccess)                                                    \
      throw std::runtime_error(std::string(#call) + ": " +                     \
                               cudaGetErrorString(err));                       \
  } while (0)

struct Thresholds {
  uint32_t p[5];
};
__device__ __forceinline__ uint32_t hash_u32(uint32_t x) {
  x ^= x >> 16;
  x *= 0x85ebca6bu;
  x ^= x >> 13;
  x *= 0xc2b2ae35u;
  return x ^ (x >> 16);
}
template <bool Compact>
__global__ void update(int *state, uint32_t size, Thresholds p, uint32_t seed,
                       uint32_t step, uint32_t parity) {
  uint32_t r = blockIdx.y * blockDim.y + threadIdx.y;
  uint32_t x = blockIdx.x * blockDim.x + threadIdx.x;
  uint32_t c = Compact ? 2 * x + ((r + parity) & 1u) : x;
  if (r >= size || c >= size)
    return;
  if (!Compact && ((r + c) & 1u) != parity)
    return;
  uint32_t i = r * size + c;
  int h = state[r * size + (c + size - 1) % size] +
          state[r * size + (c + 1) % size] +
          state[((r + size - 1) % size) * size + c] +
          state[((r + 1) % size) * size + c];
  uint32_t draw = hash_u32(i * 0x9e3779b9u + step * 0x6d2b79f5u +
                           parity * 0x12345678u + seed) >>
                  8;
  state[i] = draw < p.p[(h + 4) / 2] ? 1 : -1;
}
int main(int argc, char **argv) {
  try {
    auto a = ising::parse(argc, argv, true);
    auto p = ising::cutoffs(a.temp);
    Thresholds thresholds{};
    std::copy(p.begin(), p.end(), thresholds.p);
    auto init = ising::initial(a), state = init;
    auto trace = a.trace.empty() ? std::ofstream{} : ising::file(a.trace);
    int device;
    cudaDeviceProp props{};
    CUDA_CHECK(cudaGetDevice(&device));
    CUDA_CHECK(cudaGetDeviceProperties(&props, device));
    std::cerr << "device: " << props.name << " sm_" << props.major
              << props.minor << "\n";
    int *gpu = nullptr;
    size_t bytes = state.size() * sizeof(int);
    CUDA_CHECK(cudaMalloc(&gpu, bytes));
    dim3 block(16, 16), grid(((a.baseline ? a.size : a.size / 2) + 15) / 16,
                             (a.size + 15) / 16);
    auto copyback = [&] {
      CUDA_CHECK(cudaMemcpy(state.data(), gpu, bytes, cudaMemcpyDeviceToHost));
    };
    auto run = [&](uint32_t steps, bool tracing) {
      if (tracing) {
        copyback();
        ising::snapshot(trace, state);
      }
      for (uint32_t s = 0; s < steps; ++s)
        for (uint32_t parity = 0; parity < 2; ++parity) {
          if (a.baseline)
            update<false><<<grid, block>>>(gpu, a.size, thresholds,
                                           ising::hash(a.seed), s, parity);
          else
            update<true><<<grid, block>>>(gpu, a.size, thresholds,
                                          ising::hash(a.seed), s, parity);
          CUDA_CHECK(cudaGetLastError());
          if (tracing) {
            copyback();
            ising::snapshot(trace, state);
          }
        }
    };
    CUDA_CHECK(cudaMemcpy(gpu, init.data(), bytes, cudaMemcpyHostToDevice));
    if (a.benchmark) {
      run(a.warmup, false);
      CUDA_CHECK(cudaDeviceSynchronize());
    }
    cudaEvent_t begin, end;
    CUDA_CHECK(cudaEventCreate(&begin));
    CUDA_CHECK(cudaEventCreate(&end));
    std::vector<double> wall, timeline;
    for (uint32_t k = 0; k < (a.benchmark ? a.repeats : 1); ++k) {
      CUDA_CHECK(cudaMemcpy(gpu, init.data(), bytes, cudaMemcpyHostToDevice));
      auto start = ising::Clock::now();
      CUDA_CHECK(cudaEventRecord(begin));
      run(a.steps, !a.trace.empty());
      CUDA_CHECK(cudaEventRecord(end));
      CUDA_CHECK(cudaEventSynchronize(end));
      float elapsed;
      CUDA_CHECK(cudaEventElapsedTime(&elapsed, begin, end));
      copyback();
      wall.push_back(ising::ms(start));
      timeline.push_back(elapsed);
    }
    ising::report(a, p, state, a.baseline ? "cuda-baseline" : "cuda-compact",
                  wall, timeline);
    CUDA_CHECK(cudaEventDestroy(begin));
    CUDA_CHECK(cudaEventDestroy(end));
    CUDA_CHECK(cudaFree(gpu));
  } catch (const std::exception &e) {
    std::cerr << "error: " << e.what() << "\n";
    return 2;
  }
}
