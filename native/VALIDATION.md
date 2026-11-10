# Validation record — 2026-11-10

## Scope and machine

The implemented model is [ising-q24-v1](ISING.md). Hardware runs used one
NVIDIA GeForce GTX 1660 (6 GiB, sm_75), Linux, driver 615.78.08, CUDA toolkit
13.4, g++ 14.3.1, Rust 1.95.0, wgpu 23.0.1 / Vulkan, and Bun 1.3.13.
Full CPU/OS/tool versions and source hashes accompany the
[raw performance record](results/gtx1660-2026-11-10.json).

The GPU also served a desktop and a running game. Clocks and power were not
locked; other processes were not stopped. These are contended-machine
measurements, not reproducible absolute throughput promises or a clean
hardware comparison. No GPU other than the GTX 1660, OS other than Linux,
or WGPU backend other than Vulkan has been hardware-tested.

## Checks performed

- Baseline web suite: 12/12 fidelity test files, typecheck and production build
  passed before native changes. Final web suite/typecheck/build also passed;
  generated web assets retained the same content hashes. HTML/CSS/models
  were not edited, preserving the bilingual UI.
- Original CUDA and WGPU programs both built and ran at size 32 / 5 sweeps;
  their six-decimal observations agreed. Original CUDA also accepted size 31,
  demonstrating that invalid periodic checkerboard sizes were not guarded.
- New C++ CPU, Rust CPU, CUDA compact, CUDA baseline, WGPU batched and WGPU
  unbatched passed **10 complete half-step trajectories** against independent
  Python, plus untraced replay, warmup/reset/repeat checks, and **34–36 invalid
  argument cases** per path. These tests compare every state byte and check
  thresholds, integer energy, spin sum, and checksum. The trace case with 70
  sweeps and the 137-sweep repeat case cross WGPU batch boundaries.
- Exhaustive 2×2 Boltzmann stationarity residual was <6e-8 absolute probability
  per state at T=1,2.27,4, consistent with Q24 rounding. This is a small-system
  rule check, not validation of all finite-size thermodynamics.
- Rust unit checks passed known hash/probability vectors and Naga WGSL
  validation without a GPU. `cargo fmt --check` and Clippy with warnings
  denied passed. Dependencies are pinned in Cargo.lock and bun.lock.
- CUDA Compute Sanitizer memcheck at size 34, 7 sweeps: **0 errors**.
  Racecheck reported 0 shared-memory hazards on that case; racecheck alone
  does not prove absence of global-memory races. The even-lattice dependency
  argument and complete-state tests are the primary parity-correctness evidence.
- Phase sanity: 64×64, 5000 sweeps, seeds 1,7,42,123,2026. T=1:
  mean |m|=0.847266, E/N=-1.982227; T=4: mean |m|=0.028906,
  E/N=-0.555859. CUDA/WGPU endpoint diagnostics matched C++ CPU for all ten
  runs. These fixed-seed endpoints are not confidence intervals, equilibration
  evidence, a critical-temperature estimate, or a precise accuracy claim.
  Raw records: [CPU](results/physics-2026-11-10.json),
  [CUDA](results/physics-cuda-2026-11-10.json),
  [WGPU](results/physics-wgpu-2026-11-10.json).

Clean checkout **125472077e56b5b7889f8234ebeebfb3c102e114** passed the web
suite/typecheck/build, a fresh native CPU/GPU build, complete trace suite,
large-grid final-state comparisons (256², 1024², 4096²), phase sanity, shader
validation, formatting, and Clippy. The working tree remained clean. Download
caches were warm; build directories were new. See the
[command/output record](results/clean-checkout-2026-11-10.txt).
The final evidence commit changes documentation and result records only;
the measured source files are identified individually in the benchmark JSON.

## Performance method and findings

Every variant uses size N×N, T=2.27, seed=1, 200 full sweeps (400 parity
updates), warmup=20, seven repetitions. Each repetition resets the same
initial state and sweep index. No per-step print, checksum or dump occurs
inside the measured region. `step_wall_ms` includes update submission,
synchronization and one final i32-state readback; it excludes setup, reset,
warmup and reporting. CUDA event `device_timeline_ms` excludes final readback
but includes device-stream gaps. It is not kernel-only timing. External
process wall time includes the entire process, all seven repetitions and
warmup; it must not be divided as though it represented one trajectory.

CUDA baseline vs compact changes only thread mapping; WGPU unbatched vs
batched changes only command submission grouping and parameter-buffer
layout. Each measured size must have matching integer tables and final
energy/spin sum/checksum across variants. The complete-state tests, rather
than the checksum alone, establish state identity for their tested cases.

The 200-sweep WGPU path reduces update command-buffer submissions from 200
(one per sweep) to 4 (up to 64 sweeps each), while preserving 400 separate
parity passes and immutable parameter records. This isolates submission
overhead without changing physical work, precision or RNG. The old code
submitted 400 times; that old floating-point protocol is not used as a
numerical/performance baseline.

Wall-time medians in milliseconds from the recorded scan:

| Side | CUDA baseline | CUDA compact | WGPU 1 sweep/submit | WGPU ≤64 sweeps/submit |
|---:|---:|---:|---:|---:|
| 64 | 1.761 | 1.744 | 10.130 | 8.204 |
| 256 | 2.462 | 2.143 | 11.889 | 10.416 |
| 1024 | 42.842 | 41.308 | 64.979 | 58.304 |
| 2048 | 168.558 | 164.729 | 227.831 | 216.002 |
| 4096 | 695.515 | 653.492 | 869.193 | 851.180 |

The full record includes all samples, min/max can be much wider than these
medians, and long outliers are retained. Multiple exploratory scans reversed
some small-grid/layout rankings under changing desktop load. The compact
CUDA layout and WGPU batching are useful controlled alternatives; these
measurements do **not** establish a universal winner or a portable speedup.
No Nsight Systems/Compute executable was available, so no hardware-counter,
occupancy, bandwidth-bound or pure-kernel bottleneck claim is made. The
submission count and paired measurements are the evidence for the WGPU
host-overhead change.

## Reproduce and remaining boundaries

Run the [clean-checkout commands](README.md#reproduce-from-a-clean-checkout).
`native/check.sh --gpu` also compares every final byte at 256², 1024² and
4096² against C++ CPU, complementing bounded Python half-step traces.
Ordinary GitHub Actions runners run the CPU/web/WGSL checks; they do not
exercise NVIDIA hardware. GPU measurement records remain local hardware
results. There are no prebuilt cross-platform GPU binaries or CUDA release
asset workflow.

The Q24 approximation can remove rare transitions at low T. Host libm
cutoffs are emitted and compared, not silently assumed universal. The browser
uses a different update schedule and RNG; browser/native trajectory identity
and quantitative equilibrium agreement are not claimed. Larger statistical
studies, critical slowing-down analyses, RNG quality studies and additional
GPU/OS coverage remain outside this release.
