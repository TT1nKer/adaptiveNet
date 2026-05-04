// adaptiveNet — Gray-Scott reaction-diffusion (WGSL)
//
// Two reactant fields (u, v) on a 2D periodic grid. Forward Euler with
// 5-point Laplacian stencil. Single-pass per step using ping-pong buffers
// (state_in → state_out swapped externally).
//
//   du/dt = D_u ∇²u - u·v² + f·(1 - u)
//   dv/dt = D_v ∇²v + u·v² - (f + k)·v
//
// The Laplacian here is the unnormalised graph Laplacian on a 4-regular
// torus: Σ_neighbours (X_j - X_i). On an interior grid cell this is 4×
// the textbook normalised stencil — D_u, D_v should be set accordingly
// (the TS runtime uses the same convention).

struct Params {
  size: u32,
  _pad: u32,
  Du: f32,
  Dv: f32,
  f: f32,
  k: f32,
  dt: f32,
  _pad2: f32,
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
  let u = here.x;
  let v = here.y;

  // 4-neighbour periodic Laplacian (sum-of-differences form).
  let nl = state_in[r * s + (c + s - 1u) % s];
  let nr = state_in[r * s + (c + 1u) % s];
  let nu = state_in[((r + s - 1u) % s) * s + c];
  let nd = state_in[((r + 1u) % s) * s + c];
  let lap_u = (nl.x + nr.x + nu.x + nd.x) - 4.0 * u;
  let lap_v = (nl.y + nr.y + nu.y + nd.y) - 4.0 * v;

  let react_u = -u * v * v + params.f * (1.0 - u);
  let react_v =  u * v * v - (params.f + params.k) * v;

  var nu_val = u + params.dt * (params.Du * lap_u + react_u);
  var nv_val = v + params.dt * (params.Dv * lap_v + react_v);
  // soft clamps to keep numerics in physical range
  if (nu_val < 0.0) { nu_val = 0.0; } else if (nu_val > 1.5) { nu_val = 1.5; }
  if (nv_val < 0.0) { nv_val = 0.0; } else if (nv_val > 1.5) { nv_val = 1.5; }

  state_out[i] = vec2<f32>(nu_val, nv_val);
}
