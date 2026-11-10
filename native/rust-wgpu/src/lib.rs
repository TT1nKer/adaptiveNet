use std::{fs::File, io::Write};

#[derive(Clone)]
pub struct Args {
    pub size: u32,
    pub temp: f64,
    pub steps: u32,
    pub seed: u32,
    pub warmup: u32,
    pub repeats: u32,
    pub batch_sweeps: u32,
    pub benchmark: bool,
    pub cpu: bool,
    pub dump: String,
    pub trace: String,
}
impl Args {
    pub fn parse() -> Result<Self, String> {
        let mut a = Self {
            size: 256,
            temp: 2.27,
            steps: 1000,
            seed: 1,
            warmup: 20,
            repeats: 5,
            batch_sweeps: 64,
            benchmark: false,
            cpu: false,
            dump: String::new(),
            trace: String::new(),
        };
        let mut it = std::env::args().skip(1);
        while let Some(flag) = it.next() {
            if flag == "--help" || flag == "-h" {
                println!("ising [--size even:2..4096] [--temp 1e-6..1e6] [--steps 0..10000000]\n      [--seed u32] [--dump PATH] [--trace PATH] [--benchmark]\n      [--warmup 0..10000] [--repeats 1..100] [--batch-sweeps 1..64] [--cpu]");
                std::process::exit(0);
            }
            if flag == "--benchmark" {
                a.benchmark = true;
                continue;
            }
            if flag == "--cpu" {
                a.cpu = true;
                continue;
            }
            let v = it.next().ok_or(format!("missing value for {flag}"))?;
            let number = || -> Result<u32, String> {
                if v.is_empty() || !v.bytes().all(|c| c.is_ascii_digit()) {
                    return Err(format!("expected unsigned decimal integer: {v}"));
                }
                v.parse().map_err(|_| format!("integer exceeds u32: {v}"))
            };
            match flag.as_str() {
                "--size" => a.size = number()?,
                "--steps" => a.steps = number()?,
                "--seed" => a.seed = number()?,
                "--warmup" => a.warmup = number()?,
                "--repeats" => a.repeats = number()?,
                "--batch-sweeps" => a.batch_sweeps = number()?,
                "--temp" => a.temp = v.parse().map_err(|_| "invalid temperature")?,
                "--dump" => a.dump = v,
                "--trace" => a.trace = v,
                _ => return Err(format!("unknown option: {flag}")),
            }
        }
        if a.size < 2 || a.size > 4096 || a.size & 1 != 0 {
            return Err("size must be even in [2,4096] (periodic checkerboard)".into());
        }
        if !a.temp.is_finite() || !(1e-6..=1e6).contains(&a.temp) {
            return Err("temp must be finite in [1e-6,1e6]".into());
        }
        if !(1..=64).contains(&a.batch_sweeps) {
            return Err("batch-sweeps must be in [1,64]".into());
        }
        if a.steps > 10000000 || a.warmup > 10000 || !(1..=100).contains(&a.repeats) {
            return Err("steps/warmup/repeats out of range".into());
        }
        if a.benchmark && (a.steps == 0 || !a.trace.is_empty()) {
            return Err("benchmark needs steps>0 and no trace".into());
        }
        if !a.trace.is_empty() && (a.size > 128 || a.steps > 100) {
            return Err("trace limited to size<=128 and steps<=100".into());
        }
        if !a.trace.is_empty() && a.trace == a.dump {
            return Err("dump and trace paths must differ".into());
        }
        Ok(a)
    }
}
pub fn hash(mut x: u32) -> u32 {
    x ^= x >> 16;
    x = x.wrapping_mul(0x85ebca6b);
    x ^= x >> 13;
    x = x.wrapping_mul(0xc2b2ae35);
    x ^ (x >> 16)
}
pub fn cutoffs(temp: f64) -> [u32; 5] {
    std::array::from_fn(|j| {
        let x = 2.0 * (2 * j as i32 - 4) as f64 / temp;
        let e = (-x.abs()).exp();
        let p = if x < 0.0 {
            e / (1.0 + e)
        } else {
            1.0 / (1.0 + e)
        };
        (p * 16777216.0 + 0.5).floor() as u32
    })
}
pub fn initial(a: &Args) -> Vec<i32> {
    let mut s = a.seed;
    (0..a.size * a.size)
        .map(|_| {
            s = s.wrapping_add(0x6d2b79f5);
            let mut t = s;
            t = (t ^ (t >> 15)).wrapping_mul(t | 1);
            t ^= t.wrapping_add((t ^ (t >> 7)).wrapping_mul(t | 61));
            if (t ^ (t >> 14)) < 0x80000000 {
                1
            } else {
                -1
            }
        })
        .collect()
}
pub fn half(v: &mut [i32], a: &Args, p: &[u32; 5], step: u32, parity: u32) {
    let s = a.size as usize;
    for r in 0..s {
        for c in (((r as u32 + parity) & 1) as usize..s).step_by(2) {
            let i = r * s + c;
            let h = v[r * s + (c + s - 1) % s]
                + v[r * s + (c + 1) % s]
                + v[((r + s - 1) % s) * s + c]
                + v[((r + 1) % s) * s + c];
            let key = (i as u32)
                .wrapping_mul(0x9e3779b9)
                .wrapping_add(step.wrapping_mul(0x6d2b79f5))
                .wrapping_add(parity.wrapping_mul(0x12345678))
                .wrapping_add(hash(a.seed));
            v[i] = if (hash(key) >> 8) < p[((h + 4) / 2) as usize] {
                1
            } else {
                -1
            };
        }
    }
}
pub fn snapshot(f: &mut File, v: &[i32]) -> std::io::Result<()> {
    f.write_all(&v.iter().map(|&s| u8::from(s > 0)).collect::<Vec<_>>())
}
pub fn report(
    a: &Args,
    p: &[u32; 5],
    v: &[i32],
    backend: &str,
    wall: &[f64],
) -> std::io::Result<()> {
    let mut checksum = 14695981039346656037_u64;
    let mut m = 0_i64;
    let mut energy = 0_i64;
    let s = a.size as usize;
    for r in 0..s {
        for c in 0..s {
            let spin = v[r * s + c];
            m += spin as i64;
            energy -= (spin * (v[r * s + (c + 1) % s] + v[((r + 1) % s) * s + c])) as i64;
            checksum ^= u64::from(spin > 0);
            checksum = checksum.wrapping_mul(1099511628211);
        }
    }
    if !a.dump.is_empty() {
        snapshot(&mut File::create(&a.dump)?, v)?;
    }
    println!("{{\"protocol\":\"ising-q24-v1\",\"backend\":\"{backend}\",\"size\":{},\"temp\":{},\"steps\":{},\"seed\":{},\"cutoffs\":{:?},\"magnetization_sum\":{m},\"energy\":{energy},\"state_fnv1a64\":\"{checksum:016x}\",\"warmup\":{},\"step_wall_ms\":{:?},\"device_timeline_ms\":[]}}",
        a.size,a.temp,a.steps,a.seed,p,if a.benchmark {a.warmup} else {0},wall);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn shader_is_valid_without_a_gpu() {
        let module = naga::front::wgsl::parse_str(include_str!("shaders/ising.wgsl")).unwrap();
        naga::valid::Validator::new(
            naga::valid::ValidationFlags::all(),
            naga::valid::Capabilities::empty(),
        )
        .validate(&module)
        .unwrap();
    }
    #[test]
    fn probability_table_and_random_vectors() {
        assert_eq!(
            cutoffs(2.27),
            [480343, 2458293, 8388608, 14318923, 16296873]
        );
        assert_eq!(cutoffs(1e-6), [0, 0, 8388608, 16777216, 16777216]);
        assert_eq!(hash(0), 0);
        assert_eq!(hash(1), 0x514e28b7);
        assert_eq!(hash(u32::MAX), 0x81f16f39);
    }
}
