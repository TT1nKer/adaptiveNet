# Native Ising, with reproducible state validation

CUDA and Rust/WGPU implement one model: a periodic 2D Ising heat bath.
The existing bilingual browser lab is preserved. A generic GPU substrate,
other native models, and a DSL are not implemented.

Read [ISING.md](ISING.md) for the exact update/RNG contract, supported limits,
full-state formats, quantization error, and browser/native differences.
Measured results and limitations are in [VALIDATION.md](VALIDATION.md).

## Reproduce from a clean checkout

Requires Python 3, a C++17 compiler, Rust/Cargo/rustfmt, Bun, and network access
for the pinned Bun/Cargo dependencies. No Python packages are needed.

```sh
git clone https://github.com/TT1nKer/adaptiveNet.git
cd adaptiveNet
bun install --frozen-lockfile
bun run test && bun run build
bash native/check.sh
```

This runs the browser tests/build, C++/Rust CPU references, all boundary and
complete-state tests, and WGSL validation without requiring a GPU. The Cargo
lockfile is committed. For a tagged release, add `git checkout v0.2.0` after
cloning to reproduce that version.

For actual GPU validation, additionally install a compatible CUDA toolkit,
CMake, and a working WGPU/Vulkan adapter/driver:

```sh
# Override CUDA_ARCHITECTURES and compiler paths for your installed toolkit.
PATH=/opt/cuda/bin:$PATH CUDAHOSTCXX=g++-14 CXX=g++-14 \
  bash native/check.sh --gpu
```

The default CUDA architecture is 75 (the tested GTX 1660). CUDA toolkit and
host compiler compatibility are installation-specific. This project does
not change system packages, drivers, or GPU clocks.

Build products default to `native/.build` and `native/rust-wgpu/target`.
Set `ADAPTIVENET_BUILD_DIR` and `CARGO_TARGET_DIR` to dedicated directories
on another filesystem if needed. WGPU portability to Metal/DX12/other GPUs
is a library capability, not hardware coverage established by this project.

## Run and measure

```sh
native/.build/cuda/ising --size 256 --temp 2.27 --steps 1000 --seed 1 --dump state.bin
native/rust-wgpu/target/release/ising --size 256 --temp 2.27 --steps 1000 --seed 1

python3 native/benchmark.py \
  --cuda native/.build/cuda/ising \
  --wgpu native/rust-wgpu/target/release/ising \
  --output native/results/local.json
```

The benchmark saves every repetition, process wall time, environment and
source hashes. CUDA layouts and WGPU submission batch sizes execute the same
workload and must finish with matching tables, energy, spin sums and checksum.
Use `--dump` for a complete final-state comparison; the correctness suite
already compares every half-step for its bounded cases.

`step_wall_ms` measures the update loop through synchronized final readback;
initialization, resets, warmup, JSON/dump output and GPU setup are excluded.
CUDA additionally reports event-measured `device_timeline_ms`: the device
stream interval around updates, including launch starvation/gaps, excluding
final readback. It is **not** a sum of kernel-only durations. The external
`process_wall_ms` includes setup, warmup, every repetition and output; it is
not the cost of one trajectory. WGPU device timestamps are not collected.
Do not compare CUDA device timeline with WGPU wall time as a speedup.

The old six-decimal observable comparison was insufficient to establish
state identity; its historical “bit-for-bit” claim and sweep-rate numbers
have been withdrawn. Current claims are restricted to the explicit tested
inputs and the integer protocol, with complete state evidence.
