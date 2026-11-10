#include "../common/ising.hpp"
int main(int argc, char **argv) {
  try {
    auto a = ising::parse(argc, argv);
    auto p = ising::cutoffs(a.temp);
    auto init = ising::initial(a), state = init;
    auto trace = a.trace.empty() ? std::ofstream{} : ising::file(a.trace);
    std::vector<double> wall;
    auto run = [&](uint32_t steps, bool tracing) {
      if (tracing)
        ising::snapshot(trace, state);
      for (uint32_t s = 0; s < steps; ++s)
        for (uint32_t parity = 0; parity < 2; ++parity) {
          ising::half(state, a, p, s, parity);
          if (tracing)
            ising::snapshot(trace, state);
        }
    };
    if (a.benchmark)
      run(a.warmup, false);
    for (uint32_t k = 0; k < (a.benchmark ? a.repeats : 1); ++k) {
      state = init;
      auto start = ising::Clock::now();
      run(a.steps, !a.trace.empty());
      wall.push_back(ising::ms(start));
    }
    ising::report(a, p, state, "cpu-cpp", wall);
  } catch (const std::exception &e) {
    std::cerr << "error: " << e.what() << "\n";
    return 2;
  }
}
