# Changelog

## 0.2.0 — 2026-11-10

Native Ising now has a defined integer update protocol, strict parameter
validation, independent Python reference, C++/Rust CPU paths, complete
half-step state artifacts, and repeated GPU benchmark tooling. CUDA and WGPU
hardware validation is recorded for Linux / GTX 1660. WGPU batches submissions
with immutable per-dispatch uniforms; CUDA retains both full-grid and compact
parity layouts for controlled comparisons.

The native CLI now emits JSON and optional raw state files. Numerical
trajectories intentionally change: acceptance uses Q24 integer thresholds,
seed zero is distinct, and the seed enters the update stream. Odd periodic
sizes, invalid numbers and unsupported ranges are rejected. See
[native/ISING.md](native/ISING.md) for quantization and reproducibility limits.

CI runs all web fidelity tests and builds, both CPU paths against the
independent reference, WGSL validation without a GPU, and Rust linting.
The bilingual browser UI and existing model implementations are preserved.
Historical observable-only “bit-for-bit” and unqualified performance claims
are withdrawn. [Validation and measurements](native/VALIDATION.md) distinguish
complete-state evidence, phase sanity, wall time and device timeline.

## 0.1.0 — 2026-05-04

First tagged browser-lab release with eleven demos and bilingual teaching
content. See the original GitHub release for its scope.
