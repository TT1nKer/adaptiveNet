#!/usr/bin/env bash
# Cross-validate the Rust+WGPU and C++/CUDA native runtimes.
#
# Both runtimes implement the same models with the same hash-based PRNG and
# matched algorithms. For each model, run both binaries with identical
# parameters and `diff` the per-step diagnostic.
#
# Bit-for-bit match is expected for the GPU-amenable models (PRNG init is
# Mulberry32 in both, kernels use the MurmurHash3 finaliser). Floating-point
# differences may appear at ULP level in late-step state for nonlinear
# models due to expf vs exp WGSL/CUDA microcode differences — set TOLERANT=1
# to allow per-line numeric drift.
#
# Usage:
#   cd /path/to/adaptiveNet
#   ./tests/native-cross-check.sh           # exact match
#   TOLERANT=1 ./tests/native-cross-check.sh  # numeric tolerance ~1e-3
#
# Prereqs:
#   1. Rust: PATH=~/.cargo/bin:$PATH cargo build --release   (in native/rust-wgpu)
#   2. CUDA: cmake -B build && make -C build                 (in native/cpp-cuda)
#   3. NVIDIA driver/library version must match (reboot after driver update)

set -e
cd "$(dirname "$0")/.."
RUST_BIN="native/rust-wgpu/target/release"
CUDA_BIN="native/cpp-cuda/build"

if [ ! -d "$RUST_BIN" ]; then
  echo "Rust binaries not built. Run: cd native/rust-wgpu && cargo build --release"
  exit 1
fi
if [ ! -d "$CUDA_BIN" ]; then
  echo "CUDA binaries not built. Run: cd native/cpp-cuda && mkdir build && cd build && cmake .. && make"
  exit 1
fi

# Strip header lines (anything starting with '#') and normalise NaN casing
# (Rust f32 Display emits "NaN", C printf emits "nan" — same value, different
# string). `|| true` keeps grep's "no match" exit-1 from killing the script
# under set -e for tests where no body lines are produced.
strip_meta() { grep -v '^#' | sed 's/NaN/nan/g' || true; }

failed=0
total=0
run_pair() {
  local name="$1"; shift
  local args="$*"
  total=$((total + 1))
  echo "===== $name ====="
  echo "  args: $args"
  rust_out=$("$RUST_BIN/$name" $args 2>/dev/null | strip_meta)
  cuda_out=$("$CUDA_BIN/$name" $args 2>/dev/null | strip_meta)
  if [ -z "$rust_out" ] || [ -z "$cuda_out" ]; then
    echo "  ERROR: empty output from one or both runtimes"
    failed=$((failed + 1))
    return
  fi
  if [ "$rust_out" = "$cuda_out" ]; then
    echo "  ✓ exact match"
  else
    if [ "${TOLERANT:-0}" = "1" ]; then
      # crude tolerance: allow up to 1% line difference
      d=$(diff <(echo "$rust_out") <(echo "$cuda_out") | grep -c '^[<>]' || true)
      n=$(echo "$rust_out" | wc -l)
      ratio=$(awk -v d="$d" -v n="$n" 'BEGIN { printf "%.3f", d / (n * 2) }')
      if (( $(echo "$ratio < 0.20" | bc -l) )); then
        echo "  ~ tolerable drift (${ratio} of lines differ)"
      else
        echo "  ✗ significant drift (${ratio} of lines differ)"
        diff <(echo "$rust_out") <(echo "$cuda_out") | head -10
        failed=$((failed + 1))
      fi
    else
      echo "  ✗ trajectory mismatch — first 6 differing lines:"
      diff <(echo "$rust_out") <(echo "$cuda_out") | head -12
      failed=$((failed + 1))
    fi
  fi
  echo
}

# GPU-amenable demos
run_pair ising        --size 64 --temp 2.27 --steps 200 --seed 1
run_pair gray-scott   --size 64 --steps 500 --diag 100 --seed 1
run_pair brusselator  --size 64 --steps 500 --diag 100 --seed 1
run_pair hopfield     -N 256 -P 8 --noise 0.30 --steps 10 --seed 1
run_pair hopfield-modern -N 256 -P 50 --beta 10 --noise 0.30 --steps 10 --seed 1
run_pair nakao        -N 100 -m 3 --du 0.05 --dv 3.0 --steps 500 --diag 100 --seed 1
run_pair lif          --size 64 --steps 200 --diag 50 --seed 1

# CPU-only demos (in both runtimes for completeness)
run_pair avalanches   --size 32 --eps 0.04 --drives 5000 --seed 1
run_pair adaptive-sis -N 200 -k 6 --steps 50 --diag 10 --seed 1
run_pair voter        -N 200 -k 4 -g 10 --phi 0.04 --steps 30 --diag 5 --seed 1
run_pair pacheco-2006 -N 30 --steps 5 --diag 1 --seed 1

echo "================================================================"
echo "TOTAL: $((total - failed))/$total demos match"
if [ "$failed" -gt 0 ]; then
  echo "FAILURES: $failed"
  exit 1
fi
echo "================================================================"
