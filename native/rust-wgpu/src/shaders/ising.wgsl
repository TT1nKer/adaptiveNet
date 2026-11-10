// ising-q24-v1: five host-generated integer thresholds, no GPU floating point.
struct Params {
  size: u32, step: u32, parity: u32, seed: u32,
  p0: u32, p1: u32, p2: u32, p3: u32, p4: u32,
  pad0: u32, pad1: u32, pad2: u32,
}
@group(0) @binding(0) var<storage, read_write> state: array<i32>;
@group(0) @binding(1) var<uniform> params: Params;
fn hash_u32(x: u32) -> u32 {
  var h=x;
  h=h^(h>>16u); h=h*0x85ebca6bu; h=h^(h>>13u); h=h*0xc2b2ae35u;
  return h^(h>>16u);
}
@compute @workgroup_size(16,16)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
  let s=params.size; let r=gid.y; let c=2u*gid.x+((r+params.parity)&1u);
  if(r>=s || c>=s) {return;}
  let i=r*s+c;
  let h=state[r*s+(c+s-1u)%s]+state[r*s+(c+1u)%s]
    +state[((r+s-1u)%s)*s+c]+state[((r+1u)%s)*s+c];
  let p=array<u32,5>(params.p0,params.p1,params.p2,params.p3,params.p4);
  let key=i*0x9e3779b9u+params.step*0x6d2b79f5u+params.parity*0x12345678u+params.seed;
  state[i]=select(-1,1,(hash_u32(key)>>8u)<p[u32((h+4)/2)]);
}
