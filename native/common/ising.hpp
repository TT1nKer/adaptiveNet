#pragma once
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <string>
#include <vector>

namespace ising {
using Clock = std::chrono::steady_clock;
static_assert(sizeof(int) == 4, "native spin buffers require 32-bit int");
struct Args {
  uint32_t size = 256, steps = 1000, seed = 1, warmup = 20, repeats = 5;
  double temp = 2.27;
  bool benchmark = false, baseline = false;
  std::string dump, trace;
};
inline uint32_t integer(const std::string &s) {
  if (s.empty() || s.find_first_not_of("0123456789") != std::string::npos)
    throw std::runtime_error("expected an unsigned decimal integer: " + s);
  size_t used = 0;
  auto v = std::stoull(s, &used);
  if (v > UINT32_MAX)
    throw std::runtime_error("integer exceeds u32: " + s);
  return static_cast<uint32_t>(v);
}
inline Args parse(int argc, char **argv, bool cuda = false) {
  Args a;
  for (int i = 1; i < argc; ++i) {
    std::string flag = argv[i];
    if (flag == "--help" || flag == "-h") {
      std::cout
          << "ising [--size even:2..4096] [--temp 1e-6..1e6] [--steps "
             "0..10000000]\n"
             "      [--seed u32] [--dump PATH] [--trace PATH] [--benchmark]\n"
             "      [--warmup 0..10000] [--repeats 1..100]"
          << (cuda ? " [--kernel compact|baseline]" : "") << "\n";
      std::exit(0);
    }
    if (flag == "--benchmark") {
      a.benchmark = true;
      continue;
    }
    if (i + 1 >= argc)
      throw std::runtime_error("missing value for " + flag);
    std::string value = argv[++i];
    if (flag == "--size")
      a.size = integer(value);
    else if (flag == "--steps")
      a.steps = integer(value);
    else if (flag == "--seed")
      a.seed = integer(value);
    else if (flag == "--warmup")
      a.warmup = integer(value);
    else if (flag == "--repeats")
      a.repeats = integer(value);
    else if (flag == "--temp") {
      if (value.find_first_of(" xX\t\n\r\f\v") != std::string::npos)
        throw std::runtime_error(
            "temperature must be decimal without whitespace");
      size_t used = 0;
      a.temp = std::stod(value, &used);
      if (used != value.size())
        throw std::runtime_error("invalid temperature");
    } else if (flag == "--dump")
      a.dump = value;
    else if (flag == "--trace")
      a.trace = value;
    else if (flag == "--kernel" && cuda &&
             (value == "compact" || value == "baseline"))
      a.baseline = value == "baseline";
    else
      throw std::runtime_error("unknown option or value: " + flag);
  }
  if (a.size < 2 || a.size > 4096 || a.size % 2)
    throw std::runtime_error(
        "size must be even in [2,4096] (periodic checkerboard)");
  if (!std::isfinite(a.temp) || a.temp < 1e-6 || a.temp > 1e6)
    throw std::runtime_error("temp must be finite in [1e-6,1e6]");
  if (a.steps > 10000000 || a.warmup > 10000 || a.repeats < 1 ||
      a.repeats > 100)
    throw std::runtime_error("steps/warmup/repeats out of range");
  if (a.benchmark && (a.steps == 0 || !a.trace.empty()))
    throw std::runtime_error("benchmark needs steps>0 and no trace");
  if (!a.trace.empty() && (a.size > 128 || a.steps > 100))
    throw std::runtime_error("trace limited to size<=128 and steps<=100");
  if (!a.trace.empty() && a.trace == a.dump)
    throw std::runtime_error("dump and trace paths must differ");
  return a;
}
inline uint32_t hash(uint32_t x) {
  x ^= x >> 16;
  x *= 0x85ebca6bu;
  x ^= x >> 13;
  x *= 0xc2b2ae35u;
  return x ^ (x >> 16);
}
inline std::array<uint32_t, 5> cutoffs(double temp) {
  std::array<uint32_t, 5> p{};
  for (int j = 0; j < 5; ++j) {
    double x = 2.0 * (2 * j - 4) / temp;
    double e = std::exp(-std::abs(x));
    double q = x < 0 ? e / (1 + e) : 1 / (1 + e);
    p[j] = static_cast<uint32_t>(std::floor(q * 16777216.0 + 0.5));
  }
  return p;
}
inline std::vector<int> initial(const Args &a) {
  std::vector<int> v(size_t(a.size) * a.size);
  uint32_t s = a.seed;
  for (auto &spin : v) {
    s += 0x6d2b79f5u;
    uint32_t t = s;
    t = (t ^ (t >> 15)) * (t | 1u);
    t ^= t + ((t ^ (t >> 7)) * (t | 61u));
    spin = (t ^ (t >> 14)) < 0x80000000u ? 1 : -1;
  }
  return v;
}
inline void half(std::vector<int> &v, const Args &a,
                 const std::array<uint32_t, 5> &p, uint32_t step,
                 uint32_t parity) {
  uint32_t s = a.size;
  for (uint32_t r = 0; r < s; ++r)
    for (uint32_t c = (r + parity) & 1u; c < s; c += 2) {
      uint32_t i = r * s + c;
      int h = v[r * s + (c + s - 1) % s] + v[r * s + (c + 1) % s] +
              v[((r + s - 1) % s) * s + c] + v[((r + 1) % s) * s + c];
      uint32_t draw = hash(i * 0x9e3779b9u + step * 0x6d2b79f5u +
                           parity * 0x12345678u + hash(a.seed)) >>
                      8;
      v[i] = draw < p[(h + 4) / 2] ? 1 : -1;
    }
}
inline std::ofstream file(const std::string &path) {
  std::ofstream f(path, std::ios::binary);
  if (!f)
    throw std::runtime_error("cannot open output: " + path);
  return f;
}
inline void snapshot(std::ostream &out, const std::vector<int> &v) {
  std::vector<char> b(v.size());
  for (size_t i = 0; i < v.size(); ++i)
    b[i] = v[i] > 0 ? 1 : 0;
  out.write(b.data(), b.size());
  out.flush();
  if (!out)
    throw std::runtime_error("state write failed");
}
inline double ms(Clock::time_point start) {
  return std::chrono::duration<double, std::milli>(Clock::now() - start)
      .count();
}
inline void report(const Args &a, const std::array<uint32_t, 5> &p,
                   const std::vector<int> &v, const std::string &backend,
                   const std::vector<double> &wall,
                   const std::vector<double> &device = {}) {
  uint64_t hash64 = 14695981039346656037ull;
  int64_t m = 0, e = 0;
  for (uint32_t r = 0; r < a.size; ++r)
    for (uint32_t c = 0; c < a.size; ++c) {
      auto i = r * a.size + c;
      int spin = v[i];
      m += spin;
      e -= spin * (v[r * a.size + (c + 1) % a.size] +
                   v[((r + 1) % a.size) * a.size + c]);
      hash64 ^= spin > 0 ? 1 : 0;
      hash64 *= 1099511628211ull;
    }
  if (!a.dump.empty()) {
    auto f = file(a.dump);
    snapshot(f, v);
  }
  std::cout << std::setprecision(17)
            << "{\"protocol\":\"ising-q24-v1\",\"backend\":\"" << backend
            << "\",\"size\":" << a.size << ",\"temp\":" << a.temp
            << ",\"steps\":" << a.steps << ",\"seed\":" << a.seed
            << ",\"cutoffs\":[";
  for (int j = 0; j < 5; ++j)
    std::cout << (j ? "," : "") << p[j];
  std::cout << "],\"magnetization_sum\":" << m << ",\"energy\":" << e
            << ",\"state_fnv1a64\":\"" << std::hex << std::setw(16)
            << std::setfill('0') << hash64 << std::dec
            << "\",\"warmup\":" << (a.benchmark ? a.warmup : 0)
            << ",\"step_wall_ms\":[";
  for (size_t j = 0; j < wall.size(); ++j)
    std::cout << (j ? "," : "") << wall[j];
  std::cout << "],\"device_timeline_ms\":[";
  for (size_t j = 0; j < device.size(); ++j)
    std::cout << (j ? "," : "") << device[j];
  std::cout << "]}\n";
}
} // namespace ising
