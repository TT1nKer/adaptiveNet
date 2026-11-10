# CUDA Ising

C++17 + CUDA implementation of [ising-q24-v1](../ISING.md). Tested on
Linux, CUDA 13.4, g++ 14, NVIDIA GTX 1660 (sm_75). Other toolkit/compiler/GPU
combinations require compatible architecture settings and are not verified.

```sh
cmake -S native/cpp-cuda -B native/cpp-cuda/build \
  -DCMAKE_CUDA_ARCHITECTURES=75
cmake --build native/cpp-cuda/build --parallel 2
native/cpp-cuda/build/ising --size 256 --steps 1000 --seed 1
```

Set `CUDACXX` and `CUDAHOSTCXX` (or corresponding CMake options) if CUDA is
outside PATH or its compatible host compiler differs from the system default.
The kernels use integer arithmetic and are built without `--use_fast_math`.

See the [native guide](../README.md) for reproducible correctness tests and
benchmarks. `--help` lists shared CLI limits. `--kernel baseline` provides a
full-grid comparison against the default compact parity mapping; neither
layout is claimed to be fastest at all sizes.
