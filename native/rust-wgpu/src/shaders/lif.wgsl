// adaptiveNet — Leaky Integrate-and-Fire on a 2D periodic grid (WGSL)
//
// Each cell stores (V, age):
//   if age < T_ref          : refractory, V held at rest, age++
//   else                    : synInput = Σ_neighbours (W if neighbour.age==0)
//                             drive = I_drive if cell in central disc else 0
//                             V_next = V + dt(-V/tau + synInput + drive)
//                             if V_next >= threshold: spike (V=rest, age=0)
//                             else                  : (V_next, min(age+1, 1000))

struct Params {
  size: u32,
  drive_radius: u32,    // half-side of central drive square
  W_syn: f32,
  I_drive: f32,
  tau: f32,
  threshold: f32,
  V_rest: f32,
  dt: f32,
  T_ref: u32,
  age_cap: u32,
  _pad0: u32,
  _pad1: u32,
}

@group(0) @binding(0) var<storage, read>       state_in:  array<vec2<f32>>;
@group(0) @binding(1) var<storage, read_write> state_out: array<vec2<f32>>;
@group(0) @binding(2) var<uniform>             params:    Params;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
  let s = params.size;
  let r = gid.y;
  let c = gid.x;
  if (r >= s || c >= s) { return; }

  let i = r * s + c;
  let here = state_in[i];
  let V = here.x;
  let age = here.y;

  if (age < f32(params.T_ref)) {
    state_out[i] = vec2<f32>(params.V_rest, age + 1.0);
    return;
  }

  // gather synaptic input
  let nl = state_in[r * s + (c + s - 1u) % s];
  let nr = state_in[r * s + (c + 1u) % s];
  let nu = state_in[((r + s - 1u) % s) * s + c];
  let nd = state_in[((r + 1u) % s) * s + c];
  var syn: f32 = 0.0;
  if (nl.y == 0.0) { syn = syn + params.W_syn; }
  if (nr.y == 0.0) { syn = syn + params.W_syn; }
  if (nu.y == 0.0) { syn = syn + params.W_syn; }
  if (nd.y == 0.0) { syn = syn + params.W_syn; }

  // drive: cells inside |r-cy| <= driveR and |c-cx| <= driveR
  let cx = s / 2u;
  let cy = s / 2u;
  let dr = i32(r) - i32(cy);
  let dc = i32(c) - i32(cx);
  let abs_dr = u32(abs(dr));
  let abs_dc = u32(abs(dc));
  var drive: f32 = 0.0;
  if (abs_dr <= params.drive_radius && abs_dc <= params.drive_radius) {
    drive = params.I_drive;
  }

  let V_next = V + params.dt * (-V / params.tau + syn + drive);

  if (V_next >= params.threshold) {
    state_out[i] = vec2<f32>(params.V_rest, 0.0);
  } else {
    var new_age = age + 1.0;
    if (new_age > f32(params.age_cap)) { new_age = f32(params.age_cap); }
    state_out[i] = vec2<f32>(V_next, new_age);
  }
}
