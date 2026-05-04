// adaptiveNet — Nakao-Mikhailov network Turing patterns (WGSL)
//
// Mimura-Murray reaction kinetics on each node:
//   f(u, v) = ((a + b·u - u²)/c - v) · u
//   g(u, v) = (u - (1 + d·v)) · v
// Diffusion via the unnormalised graph Laplacian:
//   du_i/dt = f(u_i, v_i) + D_u · Σ_j A_ij (u_j - u_i)
//   dv_i/dt = g(u_i, v_i) + D_v · Σ_j A_ij (v_j - v_i)
//
// Adjacency stored as CSR: row_off[i..i+1] indexes into col_idx[].
// Forward Euler with small dt.

struct Params {
  N: u32,
  _pad0: u32,
  Du: f32,
  Dv: f32,
  a: f32,
  b: f32,
  c: f32,
  d: f32,
  dt: f32,
  _pad1: u32,
  _pad2: u32,
  _pad3: u32,
}

@group(0) @binding(0) var<storage, read>       state_in:  array<vec2<f32>>;
@group(0) @binding(1) var<storage, read_write> state_out: array<vec2<f32>>;
@group(0) @binding(2) var<storage, read>       row_off:   array<u32>;
@group(0) @binding(3) var<storage, read>       col_idx:   array<u32>;
@group(0) @binding(4) var<uniform>             params:    Params;

@compute @workgroup_size(64)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
  let i = gid.x;
  if (i >= params.N) { return; }

  let here = state_in[i];
  let u = here.x;
  let v = here.y;

  // Mimura-Murray reaction
  let f_uv = ((params.a + params.b * u - u * u) / params.c - v) * u;
  let g_uv = (u - (1.0 + params.d * v)) * v;

  // graph Laplacian: Σ_j A_ij (X_j - X_i) for j in neighbours
  let beg = row_off[i];
  let end = row_off[i + 1u];
  var lap_u: f32 = 0.0;
  var lap_v: f32 = 0.0;
  var k: u32 = beg;
  loop {
    if (k >= end) { break; }
    let j = col_idx[k];
    let nb = state_in[j];
    lap_u = lap_u + (nb.x - u);
    lap_v = lap_v + (nb.y - v);
    k = k + 1u;
  }

  let nu = u + params.dt * (f_uv + params.Du * lap_u);
  let nv = v + params.dt * (g_uv + params.Dv * lap_v);
  state_out[i] = vec2<f32>(nu, nv);
}
