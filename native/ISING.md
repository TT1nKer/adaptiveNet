# Ising numerical contract: `ising-q24-v1`

This is the implemented native model, rather than a claim that the general
substrate/DSL in `SPEC.md` exists. CUDA and WGPU implement only Ising today.
The browser demos remain independently useful.

## Lattice and update

- Square, periodic, ferromagnetic lattice, spins ±1, J = k_B = 1, no external field.
- `size` is **even**, 2..4096; four nearest-neighbour bonds per site.
  For size 2 the opposite neighbours coincide and their two bonds are both
  counted. Odd periodic grids are not bipartite and are rejected before GPU setup.
- One sweep is parity 0 followed by parity 1. Each site is resampled once.
  A parity reads the other parity's current state. Separate CUDA launches /
  WGPU compute passes provide the required inter-parity visibility.
- Heat-bath probability `P(s=+1|h) = 1/(1+exp(-2h/T))`, with `h` in
  `{-4,-2,0,2,4}`. Temperature must be finite in `[1e-6,1e6]`.
- The host evaluates these five probabilities in f64 using an overflow-safe
  sigmoid, then sets `cutoff[h] = floor(P * 2^24 + 0.5)`.
  A draw is the top 24 bits of a 32-bit hash. Accept iff `draw < cutoff`.
  **The GPU update uses only integer arithmetic.**

The effective acceptance probability is `cutoff/2^24`, with rounding error
at most `2^-25` from the mathematical heat-bath rule (apart from host libm
roundoff). This is a quantized approximation, not an exact continuous
Boltzmann sampler. At low enough T some cutoffs become 0 or `2^24`, so rare
thermal transitions disappear. Use a higher precision sampler for rare-event
or precision thermodynamic studies. No claim of RNG independence or general
Monte Carlo quality follows from deterministic replay.

The five cutoffs are part of the run record. On the tested machine they
agree between C++, Rust and Python. Different host libm implementations
could disagree at a rounding boundary; compare the emitted table first.
An unequal table is a contract-input mismatch, never something to conceal
with a state/magnetization tolerance. With identical integer inputs, state
updates have no GPU floating-point determinism dependency.

## Random stream and initialization

All operations below wrap modulo `2^32`; right shifts are unsigned.

```
hash(x):
  x ^= x >> 16; x *= 0x85ebca6b
  x ^= x >> 13; x *= 0xc2b2ae35
  return x ^ (x >> 16)

key = cell_index * 0x9e3779b9 + sweep_index * 0x6d2b79f5
      + parity * 0x12345678 + hash(user_seed)
draw = hash(key) >> 8
```

Initialization uses the Mulberry32 integer transform, comparing its u32
output directly to `2^31` (no f32 conversion). `seed` is any u32, including
zero, without remapping zero to one. The seed affects initialization **and**
update draws. Sweep indices start at zero. `steps=0` returns the initial
state. Steps are bounded to 10,000,000. This protocol deliberately changes
old native trajectories, whose draws used f32 conversion and whose update
stream ignored the user seed.

## CLI and artifacts

All three native executables accept:

```
--size N       default 256; even, 2..4096
--temp T       default 2.27; finite, 1e-6..1e6
--steps N      default 1000; 0..10000000
--seed N       default 1; 0..4294967295
--dump PATH    final state, one byte per row-major spin: 0=-1, 1=+1
--trace PATH   initial state, then state after each parity; same byte encoding
--benchmark    warm up, reset, repeat; requires steps>0 and no trace
--warmup N     default 20; 0..10000
--repeats N    default 5; 1..100
```

CUDA additionally accepts `--kernel compact|baseline` (default compact).
The baseline launches threads for all cells and skips half; compact maps
threads directly to the requested parity. Both execute the same protocol.
WGPU accepts `--batch-sweeps 1..64` (default 64) and `--cpu`.
Trace runs are limited to size ≤128 and steps ≤100 to bound artifacts.
Malformed, negative, out-of-range, missing, and unknown arguments fail with
exit code 2. The size bound is a supported software limit, not a promise
that every adapter has enough memory; WGPU checks its storage binding limit.
Only NVIDIA GTX 1660 / Linux CUDA and Vulkan have been exercised on hardware.

Stdout is one JSON record. Adapter/device messages go to stderr. The record
contains the full probability table, integer spin sum, energy, state checksum
and raw timing samples. Energy is `-sum_i s_i*(s_right+s_down)`, counting each
bond once. The FNV-1a64 checksum is a compact diagnostic, not a proof of state
identity. `--dump` and `--trace` permit complete byte comparisons.

`trace` has exactly `(1+2*steps)*size^2` bytes and `dump` has `size^2` bytes.
A verifier must check length as well as contents.

## Validation layers

1. **Rule / equilibrium check:** independently enumerate all 16 states of the
   2×2 periodic lattice. Its exact Boltzmann distribution is stationary under
   a full Q24 heat-bath sweep to <6e-8 absolute per-state probability at T=1,
   2.27,4. This checks the formula and bond convention; it is not a general
   equilibration proof for a deterministic pseudo-random trajectory.
2. **Complete discrete trajectories:** Python uses frozen half-step snapshots,
   explicit coordinates and independently masked integer arithmetic. The
   validation suite checks every byte after initialization and every parity
   against C++ CPU, Rust CPU, CUDA (both layouts), and WGPU. Tests cover 2×2,
   workgroup tails, seeds 0 and u32::MAX, temperature extremes, zero steps,
   untraced runs crossing WGPU batch boundaries, and warmup/repeat resets.
   Thresholds, energy and spin sums must match exactly. No tolerance is used.
3. **Phase sanity:** five fixed seeds at 64×64, 5000 sweeps, T=1 and 4 give
   broadly ordered/disordered endpoints. These broad gates are regression
   checks, not an accuracy estimate, independent samples, a critical exponent
   measurement, or evidence that all runs have equilibrated.

CI runs the independent reference against both CPU implementations, validates
WGSL through Naga without a GPU, runs Rust unit checks, and builds/tests the
web lab. CUDA/WGPU hardware validation remains an explicit local command.

## Browser boundary

The web Ising demo uses a sequential, random-site heat bath, a stateful
Mulberry32 stream, JS double probabilities, and speed-dependent updates per
frame. The native model uses ordered checkerboard sweeps and hash-based
draws. At the browser UI sizes (32..256), both represent the same intended
equilibrium Hamiltonian, but their
finite-time dynamics, RNG streams, time units and trajectories differ.
**Same seed does not imply the same browser/native trajectory.** The browser
fidelity tests provide broad phase checks; no browser/native statistical
agreement study or critical-point accuracy claim is made here.

The browser UI temperature range is 0.05..5; its step function clamps
programmatic temperatures to at least 0.001. Browser seed zero is remapped
to one. Its graph builder deduplicates coincident neighbours, whereas native
size 2 deliberately counts parallel periodic bonds. Size 2 is outside the
browser UI range and is used only for the explicit native small-system check.
