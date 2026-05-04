// adaptiveNet — Hopfield (Hebbian) on WGPU
//
// Covers BOTH the recall demo (small P) and the capacity demo (large P).
// AGS critical load α_c = P/N ≈ 0.138; below it stored patterns are stable
// fixed points, above it spin-glass chaos.
//
// Init:
//   - Generate P random ±1 patterns of length N via Mulberry32(seed).
//   - W[i,j] = (1/N) Σ_p ξ_p[i] ξ_p[j]  (W_ii = 0).
//   - x_0 = ξ_target with `noise` fraction of bits flipped.
//
// Step: synchronous parallel update via the GPU shader.
// Diagnostic: overlap m = (1/N) Σ_i x[i] · ξ_target[i]  ∈ [-1, 1].

use bytemuck::{Pod, Zeroable};
use std::time::Instant;
use wgpu::util::DeviceExt;

#[derive(Default)]
struct Args {
    n: u32,
    p: u32,
    noise: f32,
    target: u32,
    steps: u32,
    seed: u32,
}

fn parse_args() -> Args {
    let mut a = Args {
        n: 1024,
        p: 4,
        noise: 0.30,
        target: 0,
        steps: 30,
        seed: 1,
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-N" | "--n" => a.n = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.n),
            "-P" | "--num-patterns" => a.p = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.p),
            "--noise" => a.noise = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.noise),
            "--target" => a.target = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.target),
            "-n" | "--steps" => a.steps = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.steps),
            "--seed" => a.seed = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.seed),
            "-h" | "--help" => {
                println!("Usage: hopfield [-N N] [-P P] [--noise F] [--target IDX] [-n STEPS] [--seed N]");
                println!("  Storage capacity: AGS α_c = P/N ≈ 0.138.");
                std::process::exit(0);
            }
            other => eprintln!("# warning: unrecognised arg `{}`", other),
        }
    }
    a
}

#[repr(C)]
#[derive(Copy, Clone, Pod, Zeroable)]
struct Params {
    n: u32,
    _pad0: u32,
    _pad1: u32,
    _pad2: u32,
}

fn mulberry32_next(state: &mut u32) -> f32 {
    *state = state.wrapping_add(0x6d2b79f5);
    let mut t = *state;
    t = (t ^ (t >> 15)).wrapping_mul(t | 1);
    t ^= t.wrapping_add((t ^ (t >> 7)).wrapping_mul(t | 61));
    ((t ^ (t >> 14)) as f32) / 4_294_967_296.0
}

fn main() {
    let args = parse_args();
    pollster::block_on(run(args));
}

async fn run(args: Args) {
    if args.target >= args.p {
        eprintln!("# error: --target {} >= --num-patterns {}", args.target, args.p);
        std::process::exit(2);
    }

    let instance = wgpu::Instance::default();
    let adapter = instance
        .request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            ..Default::default()
        })
        .await
        .expect("no GPU adapter found");
    let info = adapter.get_info();
    println!("# adapter: {} ({:?})", info.name, info.backend);

    // Storage buffers can get large; raise the limit for big N.
    let mut limits = wgpu::Limits::downlevel_defaults();
    limits.max_storage_buffer_binding_size =
        ((args.n as u64) * (args.n as u64) * 4).max(limits.max_storage_buffer_binding_size as u64) as u32;
    limits.max_buffer_size = ((args.n as u64) * (args.n as u64) * 4)
        .max(limits.max_buffer_size);
    let (device, queue) = adapter
        .request_device(&wgpu::DeviceDescriptor {
            label: None,
            required_features: wgpu::Features::empty(),
            required_limits: limits,
            memory_hints: Default::default(),
        }, None)
        .await
        .expect("device init failed");

    let n = args.n as usize;
    let p = args.p as usize;

    // ---------- Generate P random ±1 patterns ----------
    let mut rng_state: u32 = args.seed.max(1);
    let mut patterns: Vec<i32> = Vec::with_capacity(p * n);
    for _ in 0..(p * n) {
        let r = mulberry32_next(&mut rng_state);
        patterns.push(if r < 0.5 { 1 } else { -1 });
    }

    // ---------- Hebbian W ----------
    let mut w: Vec<f32> = vec![0.0; n * n];
    for pat in 0..p {
        let off = pat * n;
        for i in 0..n {
            let pi = patterns[off + i] as f32;
            let row = i * n;
            for j in 0..n {
                if i == j { continue; }
                w[row + j] += pi * (patterns[off + j] as f32);
            }
        }
    }
    let inv = 1.0_f32 / (n as f32);
    for v in w.iter_mut() { *v *= inv; }

    // ---------- Initial state ----------
    let target = &patterns[(args.target as usize) * n..(args.target as usize + 1) * n];
    let mut x: Vec<i32> = Vec::with_capacity(n);
    for i in 0..n {
        let r = mulberry32_next(&mut rng_state);
        if r < args.noise { x.push(-target[i]); } else { x.push(target[i]); }
    }

    // ---------- GPU buffers ----------
    let w_buf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("W"),
        contents: bytemuck::cast_slice(&w),
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_DST,
    });
    let x_a = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("x_a"),
        contents: bytemuck::cast_slice(&x),
        usage: wgpu::BufferUsages::STORAGE
            | wgpu::BufferUsages::COPY_SRC
            | wgpu::BufferUsages::COPY_DST,
    });
    let x_b = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("x_b"),
        size: (n * std::mem::size_of::<i32>()) as u64,
        usage: wgpu::BufferUsages::STORAGE
            | wgpu::BufferUsages::COPY_SRC
            | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let params_buf = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("params"),
        size: std::mem::size_of::<Params>() as u64,
        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let read_buf = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("readback"),
        size: (n * std::mem::size_of::<i32>()) as u64,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });

    let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("hopfield-wgsl"),
        source: wgpu::ShaderSource::Wgsl(include_str!("../shaders/hopfield.wgsl").into()),
    });
    let pipeline = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
        label: Some("hopfield-pipeline"),
        layout: None,
        module: &shader,
        entry_point: Some("main"),
        compilation_options: Default::default(),
        cache: None,
    });

    let make_bg = |xi: &wgpu::Buffer, xo: &wgpu::Buffer| -> wgpu::BindGroup {
        device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("hopfield-bg"),
            layout: &pipeline.get_bind_group_layout(0),
            entries: &[
                wgpu::BindGroupEntry { binding: 0, resource: w_buf.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 1, resource: xi.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 2, resource: xo.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 3, resource: params_buf.as_entire_binding() },
            ],
        })
    };
    let bg_ab = make_bg(&x_a, &x_b);
    let bg_ba = make_bg(&x_b, &x_a);

    let params = Params { n: args.n, _pad0: 0, _pad1: 0, _pad2: 0 };
    queue.write_buffer(&params_buf, 0, bytemuck::bytes_of(&params));

    let workgroups = args.n.div_ceil(64);

    let alpha = (p as f64) / (n as f64);
    println!("# N = {}, P = {}, α = P/N = {:.4} (AGS α_c ≈ 0.138)", n, p, alpha);
    println!("# step\toverlap");

    let target_owned: Vec<i32> = target.to_vec();
    let report_overlap = |buf: &wgpu::Buffer, step: i64| {
        let mut encoder = device.create_command_encoder(&Default::default());
        encoder.copy_buffer_to_buffer(buf, 0, &read_buf, 0, (n * 4) as u64);
        queue.submit(Some(encoder.finish()));
        let slice = read_buf.slice(..);
        let (tx, rx) = std::sync::mpsc::channel();
        slice.map_async(wgpu::MapMode::Read, move |r| tx.send(r).unwrap());
        device.poll(wgpu::Maintain::Wait);
        rx.recv().unwrap().unwrap();
        let view = slice.get_mapped_range();
        let cur: &[i32] = bytemuck::cast_slice(&view);
        let mut s = 0_i64;
        for i in 0..n { s += (cur[i] * target_owned[i]) as i64; }
        let overlap = (s as f64) / (n as f64);
        println!("{}\t{:.6}", step, overlap);
        drop(view);
        read_buf.unmap();
    };

    // Initial state diagnostic.
    report_overlap(&x_a, 0);

    let t_start = Instant::now();
    for step in 0..args.steps {
        let bg = if step & 1 == 0 { &bg_ab } else { &bg_ba };
        let mut encoder = device.create_command_encoder(&Default::default());
        {
            let mut pass = encoder.begin_compute_pass(&Default::default());
            pass.set_pipeline(&pipeline);
            pass.set_bind_group(0, bg, &[]);
            pass.dispatch_workgroups(workgroups, 1, 1);
        }
        queue.submit(Some(encoder.finish()));

        let latest = if step & 1 == 0 { &x_b } else { &x_a };
        report_overlap(latest, (step + 1) as i64);
    }

    let elapsed = t_start.elapsed().as_secs_f64();
    println!("# elapsed: {:.3}s", elapsed);
    println!("# {:.0} sweeps/sec", args.steps as f64 / elapsed);
}
