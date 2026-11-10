#!/usr/bin/env bash
# CPU-only default, plus real GPU tests with --gpu. All builds stay project-local.
set -euo pipefail
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--gpu" ) ]]; then
  echo "Usage: $0 [--gpu]" >&2; exit 2
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${ADAPTIVENET_BUILD_DIR:-$ROOT/native/.build}"
mkdir -p "$BUILD_DIR"
"${CXX:-c++}" -std=c++17 -O3 -Wall -Wextra -Werror "$ROOT/native/cpu/ising.cpp" -o "$BUILD_DIR/ising-cpu"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/native/rust-wgpu/target}"
cargo fmt --manifest-path "$ROOT/native/rust-wgpu/Cargo.toml" -- --check
cargo test --locked --manifest-path "$ROOT/native/rust-wgpu/Cargo.toml"
cargo build --release --locked --manifest-path "$ROOT/native/rust-wgpu/Cargo.toml"
python3 "$ROOT/native/tests/validate.py" --cpp "$BUILD_DIR/ising-cpu" --rust "$CARGO_TARGET_DIR/release/ising"
python3 "$ROOT/native/tests/physics.py" "$BUILD_DIR/ising-cpu"
if [[ "${1:-}" == "--gpu" ]]; then
  cmake -S "$ROOT/native/cpp-cuda" -B "$BUILD_DIR/cuda" -DCMAKE_CUDA_ARCHITECTURES="${CUDA_ARCHITECTURES:-75}"
  cmake --build "$BUILD_DIR/cuda" --parallel 2
  python3 "$ROOT/native/tests/large.py" --cpp "$BUILD_DIR/ising-cpu" --cuda "$BUILD_DIR/cuda/ising" --wgpu "$CARGO_TARGET_DIR/release/ising"
  CUDA_BIN="$BUILD_DIR/cuda/ising" WGPU_BIN="$CARGO_TARGET_DIR/release/ising" "$ROOT/native/cross-validate.sh"
fi
