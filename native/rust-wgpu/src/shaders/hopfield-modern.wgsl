// adaptiveNet — Modern Hopfield (Ramsauer et al., 2020) on WGSL
//
// Two compute passes per retrieval step:
//
//   PASS A (overlap):   one workgroup per pattern, parallel reduction over
//                       neurons → overlaps[p] = (1/N) Σ_i ξ_p[i] · ξ[i]
//   PASS B (combine):   one thread per neuron i, computes
//                       softmax(β · overlaps) and ξ_new[i] = sign(Σ_p w_p ξ_p[i])
//
// Patterns are stored as i32 ±1 in row-major form (P × N), and softmax is
// computed inline in each combine thread (P fits comfortably in registers).

struct Params {
  N: u32,
  P: u32,
  beta: f32,
  _pad: u32,
}

@group(0) @binding(0) var<storage, read>       patterns: array<i32>;
@group(0) @binding(1) var<storage, read>       x_in:     array<i32>;
@group(0) @binding(2) var<storage, read_write> x_out:    array<i32>;
@group(0) @binding(3) var<storage, read_write> overlaps: array<f32>;
@group(0) @binding(4) var<uniform>             params:   Params;

// ---------- PASS A — overlap reduction ----------

var<workgroup> partial: array<f32, 256>;

@compute @workgroup_size(256)
fn overlap(@builtin(workgroup_id) wid: vec3<u32>,
           @builtin(local_invocation_id) lid: vec3<u32>) {
  let p = wid.x;
  let lane = lid.x;
  let pat_off = p * params.N;

  var s: f32 = 0.0;
  var i: u32 = lane;
  loop {
    if (i >= params.N) { break; }
    s = s + f32(patterns[pat_off + i]) * f32(x_in[i]);
    i = i + 256u;
  }
  partial[lane] = s;
  workgroupBarrier();

  // tree reduction
  var stride: u32 = 128u;
  loop {
    if (stride == 0u) { break; }
    if (lane < stride) {
      partial[lane] = partial[lane] + partial[lane + stride];
    }
    workgroupBarrier();
    stride = stride >> 1u;
  }
  if (lane == 0u) {
    overlaps[p] = partial[0] / f32(params.N);
  }
}

// ---------- PASS B — softmax + update ----------

@compute @workgroup_size(64)
fn combine(@builtin(global_invocation_id) gid: vec3<u32>) {
  let i = gid.x;
  if (i >= params.N) { return; }

  // max-shift trick to keep exp() in range
  var max_a: f32 = overlaps[0];
  var p: u32 = 1u;
  loop {
    if (p >= params.P) { break; }
    if (overlaps[p] > max_a) { max_a = overlaps[p]; }
    p = p + 1u;
  }

  var sum_e: f32 = 0.0;
  p = 0u;
  loop {
    if (p >= params.P) { break; }
    sum_e = sum_e + exp(params.beta * (overlaps[p] - max_a));
    p = p + 1u;
  }

  var x_new: f32 = 0.0;
  p = 0u;
  loop {
    if (p >= params.P) { break; }
    let w = exp(params.beta * (overlaps[p] - max_a)) / sum_e;
    x_new = x_new + w * f32(patterns[p * params.N + i]);
    p = p + 1u;
  }

  if (x_new >= 0.0) { x_out[i] = 1; } else { x_out[i] = -1; }
}
