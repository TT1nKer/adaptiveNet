# adaptiveNet — Rust + WGPU runtime

Portable GPU implementation of the adaptiveNet substrate. WGPU compiles to
Vulkan / Metal / DX12 / OpenGL natively, and can also compile to WebGPU in
the browser. One shader source (WGSL) runs on every platform.

## Install Rust

```sh
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
source $HOME/.cargo/env
```

## Build all binaries

```sh
cd native/rust-wgpu
cargo build --release
```

Binaries land in `target/release/`. Each is run as `./target/release/<name> [args]`.

## Demo set

| Binary | Substrate shape | GPU-accelerated? |
|---|---|---|
| `ising` | 2D periodic grid, ±1 spins, Glauber checkerboard | ✓ |
| `gray-scott` | 2D periodic grid, 2 reactant fields, Euler reaction-diffusion | ✓ |
| `brusselator` | same as gray-scott (different reaction terms) | ✓ |
| `hopfield` | dense N×N weight matrix, Hebbian-trained, sign update. Covers BOTH classical recall (small `-P`) and capacity demo (large `-P`) — AGS α_c = P/N ≈ 0.138. | ✓ |
| `hopfield-modern` | Ramsauer 2020 softmax retrieval = transformer attention | ✓ |
| `nakao` | Mimura-Murray reaction + graph Laplacian on Barabási-Albert net (CSR) | ✓ |
| `lif` | Leaky integrate-and-fire neurons on grid, sparse synaptic kicks | ✓ |
| `avalanches` | BTW sandpile / Beggs-Plenz cascade resolution | ✗ CPU-only — cascade has data deps |
| `adaptive-sis` | per-tick edge rewiring (Gross-D'Lima-Blasius PRL 2006) | ✗ CPU-only — sequential |
| `voter` | vertex-then-edge mutation (Holme-Newman PRE 2006) | ✗ CPU-only — sequential |
| `pacheco-2006` | separate AL formation/breaking + Fermi imitation (PRL 2006) | ✗ CPU-only — sequential |

The 7 GPU-accelerated demos use compute shaders in `src/shaders/*.wgsl`.
The 4 CPU-only demos live in this workspace for runtime-set completeness;
they don't use the GPU because their algorithms have intrinsic data
dependencies (cascade resolution, edge rewiring) that resist parallel
update.

## Examples

```sh
# Ising at the critical point
./target/release/ising --size 256 --temp 2.27 --steps 1000 --seed 1

# Gray-Scott mitosis preset
./target/release/gray-scott --size 160 -f 0.0367 -k 0.0649 --steps 4000 --seed 1

# Hopfield classical: 4 random patterns, 30% noise → recall
./target/release/hopfield -N 1024 -P 4 --noise 0.30 --steps 30

# Hopfield capacity: α=0.20 (past AGS critical) → spin-glass
./target/release/hopfield -N 1024 -P 200 --noise 0.30 --steps 30

# Hopfield modern: α=1.0 (10× past classical capacity), high β → still recalls
./target/release/hopfield-modern -N 1024 -P 1024 --beta 20 --noise 0.30 --steps 30

# Nakao Turing on BA network
./target/release/nakao -N 200 -m 3 --du 0.05 --dv 3.0 --steps 4000

# LIF wave propagation
./target/release/lif --size 96 --w-syn 1.0 --i-drive 0.5 --steps 1000 --diag 50

# Avalanche statistics: critical regime
./target/release/avalanches --size 96 --eps 0.04 --drives 100000

# Adaptive SIS endemic
./target/release/adaptive-sis -N 800 -w 0.30 -p 0.10 -r 0.05 --steps 500

# Coevolving voter — consensus
./target/release/voter -N 400 --phi 0.04 --steps 200

# Pacheco fig 2b — cooperators fixate
./target/release/pacheco-2006 -N 100 -W 4 --steps 50
```

Run any binary with `--help` for the full flag list.

## Output format

All binaries print the same shape:

```
# adapter: NVIDIA GeForce GTX 1660 (Vulkan)        ← runtime info, comments
# step    diagnostic_1    diagnostic_2             ← column header
0         0.0021          0.000000
100       0.0123          0.001234
...
# elapsed: 0.18s
# 5634 steps/sec
```

Strip `#` lines for clean numerical output: `./binary | grep -v '^#'`.

## Cross-validation

To verify the Rust+WGPU and C++/CUDA runtimes agree, run

```sh
./tests/native-cross-check.sh             # exact match per line
TOLERANT=1 ./tests/native-cross-check.sh  # allow ULP-level FP drift
```

from the repo root. GPU-amenable demos use Mulberry32 init + MurmurHash3
finaliser in both runtimes; bit-for-bit match is expected. CPU-only
demos use the same algorithms but adjacency-list state may diverge after
many steps due to `Vec`/`std::vector` ordering differences (Rust uses
swap-remove, C++ uses pop_back) — TOLERANT mode handles this.

## Spec correspondence

Each binary implements the model in [`../../SPEC.md`](../../SPEC.md) per
the audited paper-faithful TS implementation in [`../../src/models/`](../../src/models/).
The web TS impl is the reference; native runtimes mirror its algorithm
but are not bit-identical to it (different RNG paths, different
implementation idioms).
