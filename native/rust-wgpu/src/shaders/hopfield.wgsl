// adaptiveNet — Hopfield synchronous update (WGSL)
//
// Synchronous version of the Hopfield 1982 dynamics:
//   x_new[i] = sign( Σ_j W[i, j] · x[j] )
//
// W is symmetric and dense (N×N, zero diagonal), pre-computed on the host
// via the Hebbian rule W = (1/N) Σ_p ξ_p ξ_p^T (W_ii = 0).
//
// Note: synchronous (parallel) update can fall into period-2 limit cycles
// in pathological cases. The original Hopfield 1982 formulation used
// asynchronous random-node update; we use synchronous here because it
// parallelises trivially. For recall tests (start near a pattern) the
// difference is invisible.

struct Params {
  N: u32,
  _pad0: u32,
  _pad1: u32,
  _pad2: u32,
}

@group(0) @binding(0) var<storage, read>       W:       array<f32>;
@group(0) @binding(1) var<storage, read>       x_in:    array<i32>;
@group(0) @binding(2) var<storage, read_write> x_out:   array<i32>;
@group(0) @binding(3) var<uniform>             params:  Params;

@compute @workgroup_size(64)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
  let N = params.N;
  let i = gid.x;
  if (i >= N) { return; }

  let row = i * N;
  var s: f32 = 0.0;
  for (var j: u32 = 0u; j < N; j = j + 1u) {
    s = s + W[row + j] * f32(x_in[j]);
  }
  if (s >= 0.0) {
    x_out[i] = 1;
  } else {
    x_out[i] = -1;
  }
}
