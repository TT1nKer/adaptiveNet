# adaptiveNet — C++ + CUDA runtime

Bare-metal NVIDIA implementation of the adaptiveNet substrate. Shortest
path to maximum GPU performance, easy access to NVIDIA-specific features
(NCCL, cuDNN, Tensor Cores, etc.) when needed.

Hardware: any NVIDIA GPU with compute capability ≥ 6.0 (Pascal or newer).
Tested on GTX 1660 (sm_75 / Turing).

## Install (Arch Linux)

```sh
sudo pacman -S cuda cmake
```

CUDA toolkit installs to `/opt/cuda/`. Add `/opt/cuda/bin` to PATH:

```sh
echo 'export PATH="/opt/cuda/bin:$PATH"' >> ~/.bashrc
source ~/.bashrc
nvcc --version    # verify
```

### Host compiler compatibility

CUDA's nvcc is fussy about which C++ host compiler it accepts. As of
CUDA 13.2 the supported GCC range is roughly 12–14. **GCC 16 (current
Arch default as of 2026-05) does not work** — the C++ stdlib headers
fail to parse via the CUDA frontend. If you hit `<error-type>` /
`__type_identity` errors at configure time, you need an older host
compiler:

```sh
yay -S gcc14            # AUR
# then in build:
cmake -DCMAKE_CUDA_HOST_COMPILER=/usr/bin/g++-14 ..
```

The Rust+WGPU runtime has no such constraint.

## Build all binaries

```sh
cd native/cpp-cuda
mkdir -p build && cd build
cmake -DCMAKE_BUILD_TYPE=Release ..
make -j
```

Each binary lands in `build/<name>` and is run as `./<name> [args]`.

## Demo set

| Binary | Substrate shape | GPU-accelerated? |
|---|---|---|
| `ising` | 2D periodic grid, ±1 spins, Glauber checkerboard | ✓ |
| `gray-scott` | 2D periodic grid, 2 reactant fields, Euler reaction-diffusion | ✓ |
| `brusselator` | same as gray-scott (different reaction terms) | ✓ |
| `hopfield` | dense N×N weight matrix, Hebbian + sign update. Covers BOTH classical recall (small `-P`) and capacity demo (large `-P`). | ✓ |
| `hopfield-modern` | Ramsauer 2020 softmax retrieval = transformer attention | ✓ |
| `nakao` | Mimura-Murray reaction + graph Laplacian on Barabási-Albert net | ✓ |
| `lif` | Leaky integrate-and-fire neurons on grid | ✓ |
| `avalanches` | BTW sandpile / Beggs-Plenz cascade | ✗ CPU-only — cascade has data deps |
| `adaptive-sis` | per-tick edge rewiring | ✗ CPU-only — sequential |
| `voter` | vertex-then-edge mutation | ✗ CPU-only — sequential |
| `pacheco-2006` | separate AL formation/breaking + Fermi imitation | ✗ CPU-only — sequential |

Each GPU-accelerated demo is a single `.cu` translation unit with a host
loop and one or two `__global__` kernels.

## Examples

```sh
cd build
./ising --size 256 --temp 2.27 --steps 1000 --seed 1
./gray-scott --size 160 -f 0.0367 -k 0.0649 --steps 4000
./hopfield -N 1024 -P 4 --noise 0.30 --steps 30
./hopfield-modern -N 1024 -P 1024 --beta 20 --noise 0.30 --steps 30
./nakao -N 200 -m 3 --du 0.05 --dv 3.0 --steps 4000
./lif --size 96 --w-syn 1.0 --i-drive 0.5 --steps 1000
./avalanches --size 96 --eps 0.04 --drives 100000
./adaptive-sis -N 800 -w 0.30 -p 0.10 -r 0.05 --steps 500
./voter -N 400 --phi 0.04 --steps 200
./pacheco-2006 -N 100 -W 4 --steps 50
```

Run any binary with `--help` for the full flag list.

## Output format

```
# device: NVIDIA GeForce GTX 1660 (sm_75)
# step    diagnostic_1    diagnostic_2
0         0.0021          0.000000
100       0.0123          0.001234
...
# elapsed: 0.06s
# 16203 steps/sec
```

Tab-separated body lines, `#` comments. CPU-only demos still print a
device line but follow it with `# runtime: cpu`.

## Cross-validation

```sh
cd ../..   # repo root
./tests/native-cross-check.sh                # Rust output == CUDA output
TOLERANT=1 ./tests/native-cross-check.sh     # allow ULP drift
```

GPU-amenable demos use the same Mulberry32 init and MurmurHash3
finaliser as the Rust+WGPU runtime, so per-step trajectories should
match bit-for-bit modulo `expf()`/`exp()` ULP differences. CPU-only
demos use the same algorithms; ordering of `std::vector` `pop_back` vs
Rust `swap_remove` can lead to drift over many steps — TOLERANT mode
allows this.

## Spec correspondence

Each binary implements the model in [`../../SPEC.md`](../../SPEC.md) per
the audited paper-faithful TS implementation in
[`../../src/models/`](../../src/models/). The web TS impl is the
reference.

## Compute capability note

`CMakeLists.txt` defaults to `CMAKE_CUDA_ARCHITECTURES=75` (Turing, GTX 1660).
For other GPUs:

| Family | Compute capability |
|---|---|
| Pascal (GTX 10-series) | 60 / 61 |
| Volta (V100) | 70 |
| Turing (RTX 20-series, GTX 1660) | 75 |
| Ampere (RTX 30-series, A100) | 80 / 86 |
| Ada (RTX 40-series) | 89 |
| Hopper (H100) | 90 |

Override via `cmake -DCMAKE_CUDA_ARCHITECTURES=86 ..` etc.
