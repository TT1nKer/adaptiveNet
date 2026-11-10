#!/usr/bin/env bash
# Compare every spin after initialization and every checkerboard half-step
# against an independent scalar reference. No tolerance or observable-only diff.
set -euo pipefail
if [[ $# -ne 0 ]]; then
  echo "Usage: $0 (fixed full-state validation suite; no model arguments)" >&2; exit 2
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CUDA_BIN="${CUDA_BIN:-$ROOT/native/cpp-cuda/build/ising}"
WGPU_BIN="${WGPU_BIN:-$ROOT/native/rust-wgpu/target/release/ising}"
python3 "$ROOT/native/tests/validate.py" --cuda "$CUDA_BIN" --wgpu "$WGPU_BIN"
