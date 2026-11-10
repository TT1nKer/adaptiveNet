# Rust / WGPU Ising

Rust + wgpu 23 implementation of [ising-q24-v1](../ISING.md). Tested on
Linux/Vulkan with NVIDIA GTX 1660; other backends and hardware are unverified.

```sh
cargo build --release --locked --manifest-path native/rust-wgpu/Cargo.toml
native/rust-wgpu/target/release/ising --size 256 --steps 1000 --seed 1
native/rust-wgpu/target/release/ising --cpu --size 32 --steps 10
```

`--cpu` requires no adapter and is checked by CI against an independent
Python reference. Naga validates the WGSL shader in `cargo test` without a GPU.
The lockfile pins dependencies; `cargo fmt` and `cargo clippy -- -D warnings`
are checked too.

The default submits up to 64 sweeps per command buffer with a separately
aligned dynamic uniform record for each parity dispatch. Storage visibility
is established by separate passes. `--batch-sweeps 1` retains an unbatched
comparison with exactly the same numerical work and state. Queue writes are
ordered between submissions, never reused as if they were per-dispatch data
inside a single submission. Complete trace and untraced batch-boundary tests
verify this distinction.

See the [native guide](../README.md) for all CLI limits, timing definitions
and the hardware validation command. Device timestamps are not currently
collected. WGPU's support for Metal/DX12/WebGPU is not a project test result.
