// adaptiveNet — Brusselator reaction-diffusion (WGSL)
//
// Two reactant fields (u, v) on a 2D periodic grid. Forward Euler.
//
//   du/dt = D_u ∇²u + a − (b + 1) u + u² v
//   dv/dt = D_v ∇²v + b u − u² v
//
// Same buffer layout and Laplacian convention as gray-scott.wgsl.
// Brusselator is stiff: stable Euler step requires dt ≲ 0.04 at default
// parameters (a=4.5, b=7.5, D_v=2.4); the runner sets dt accordingly.

struct Params {
  size: u32,
  _pad: u32,
  Du: f32,
  Dv: f32,
  a: f32,
  b: f32,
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

  let nl = state_in[r * s + (c + s - 1u) % s];
  let nr = state_in[r * s + (c + 1u) % s];
  let nu = state_in[((r + s - 1u) % s) * s + c];
  let nd = state_in[((r + 1u) % s) * s + c];
  let lap_u = (nl.x + nr.x + nu.x + nd.x) - 4.0 * u;
  let lap_v = (nl.y + nr.y + nu.y + nd.y) - 4.0 * v;

  let react_u = params.a - (params.b + 1.0) * u + u * u * v;
  let react_v = params.b * u - u * u * v;

  var nu_val = u + params.dt * (params.Du * lap_u + react_u);
  var nv_val = v + params.dt * (params.Dv * lap_v + react_v);
  if (nu_val < 0.0) { nu_val = 0.0; } else if (nu_val > 20.0) { nu_val = 20.0; }
  if (nv_val < 0.0) { nv_val = 0.0; } else if (nv_val > 20.0) { nv_val = 20.0; }

  state_out[i] = vec2<f32>(nu_val, nv_val);
}
