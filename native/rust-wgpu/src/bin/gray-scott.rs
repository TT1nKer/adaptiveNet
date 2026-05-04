// adaptiveNet — Gray-Scott on WGPU
//
// Two-field reaction-diffusion on a periodic 2D grid. Ping-pong storage
// buffers (state_a / state_b) so reads and writes never collide. One
// dispatch per Euler step.
//
// Output: σ(u) every --diag steps. This is the same diagnostic that
// tests/gray-scott.test.ts uses to detect pattern formation.

use bytemuck::{Pod, Zeroable};
use std::time::Instant;
use wgpu::util::DeviceExt;

#[derive(Default)]
struct Args {
    size: u32,
    du: f32,
    dv: f32,
    f: f32,
    k: f32,
    steps: u32,
    diag: u32,
    seed: u32,
}

fn parse_args() -> Args {
    let mut a = Args {
        size: 160,
        du: 0.04,
        dv: 0.02,
        f: 0.0367,
        k: 0.0649,
        steps: 2000,
        diag: 200,
        seed: 1,
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-s" | "--size" => a.size = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.size),
            "--du" => a.du = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.du),
            "--dv" => a.dv = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.dv),
            "-f" | "--feed" => a.f = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.f),
            "-k" | "--kill" => a.k = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.k),
            "-n" | "--steps" => a.steps = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.steps),
            "--diag" => a.diag = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.diag),
            "--seed" => a.seed = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.seed),
            "-h" | "--help" => {
                println!("Usage: gray-scott [-s SIZE] [--du Du] [--dv Dv] [-f F] [-k K] [-n STEPS] [--diag N] [--seed N]");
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
    size: u32,
    _pad: u32,
    du: f32,
    dv: f32,
    f: f32,
    k: f32,
    dt: f32,
    _pad2: f32,
}

// Mulberry32 — must match src/rng.ts and the C++/CUDA initialisation.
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

    let (device, queue) = adapter
        .request_device(&wgpu::DeviceDescriptor::default(), None)
        .await
        .expect("device init failed");

    let n = (args.size as usize) * (args.size as usize);

    // ---------- initial state ----------
    // Coarse-grained noise via the same Mulberry32 PRNG, plus a central
    // seed. Doesn't need to match the TS impl byte-for-byte (the TS impl
    // does bilinear-upsampled coarse noise); pure noise + central seed is
    // enough to trigger pattern formation in mitosis / worms / maze regimes.
    let mut state: Vec<[f32; 2]> = vec![[0.0; 2]; n];
    let mut rng_state: u32 = args.seed.max(1);
    for cell in state.iter_mut() {
        let r1 = mulberry32_next(&mut rng_state);
        let r2 = mulberry32_next(&mut rng_state);
        cell[0] = 0.85 + 0.15 * r1;
        cell[1] = 0.20 * r2;
    }
    // Central seed — small disc of perturbed (u, v) so a "first spot" exists.
    let cx = (args.size / 2) as i32;
    let cy = (args.size / 2) as i32;
    let radius = ((args.size / 16).max(4)) as i32;
    for dy in -radius..=radius {
        for dx in -radius..=radius {
            if dx * dx + dy * dy > radius * radius {
                continue;
            }
            let r = cy + dy;
            let c = cx + dx;
            if r < 0 || r >= args.size as i32 || c < 0 || c >= args.size as i32 {
                continue;
            }
            let i = (r as usize) * (args.size as usize) + c as usize;
            let r1 = mulberry32_next(&mut rng_state);
            let r2 = mulberry32_next(&mut rng_state);
            state[i][0] = 0.5 + 0.10 * (r1 - 0.5);
            state[i][1] = 0.30 + 0.10 * (r2 - 0.5);
        }
    }

    // ---------- buffers ----------
    let buf_size = (n * std::mem::size_of::<[f32; 2]>()) as u64;
    let state_a = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("state_a"),
        contents: bytemuck::cast_slice(&state),
        usage: wgpu::BufferUsages::STORAGE
            | wgpu::BufferUsages::COPY_SRC
            | wgpu::BufferUsages::COPY_DST,
    });
    let state_b = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("state_b"),
        size: buf_size,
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
        size: buf_size,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });

    // ---------- shader + pipeline ----------
    let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("gs-wgsl"),
        source: wgpu::ShaderSource::Wgsl(include_str!("../shaders/gray-scott.wgsl").into()),
    });
    let pipeline = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
        label: Some("gs-pipeline"),
        layout: None,
        module: &shader,
        entry_point: Some("main"),
        compilation_options: Default::default(),
        cache: None,
    });

    let make_bg = |a: &wgpu::Buffer, b: &wgpu::Buffer| -> wgpu::BindGroup {
        device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("gs-bg"),
            layout: &pipeline.get_bind_group_layout(0),
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: a.as_entire_binding(),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: b.as_entire_binding(),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: params_buf.as_entire_binding(),
                },
            ],
        })
    };
    let bg_ab = make_bg(&state_a, &state_b);
    let bg_ba = make_bg(&state_b, &state_a);

    let params = Params {
        size: args.size,
        _pad: 0,
        du: args.du,
        dv: args.dv,
        f: args.f,
        k: args.k,
        dt: 1.0,
        _pad2: 0.0,
    };
    queue.write_buffer(&params_buf, 0, bytemuck::bytes_of(&params));

    let workgroups = args.size.div_ceil(16);

    // ---------- main loop ----------
    let t_start = Instant::now();
    println!("# step\tmean_v\tsigma_u");

    for step in 0..args.steps {
        let bg = if step & 1 == 0 { &bg_ab } else { &bg_ba };
        let mut encoder = device.create_command_encoder(&Default::default());
        {
            let mut pass = encoder.begin_compute_pass(&Default::default());
            pass.set_pipeline(&pipeline);
            pass.set_bind_group(0, bg, &[]);
            pass.dispatch_workgroups(workgroups, workgroups, 1);
        }
        queue.submit(Some(encoder.finish()));

        if step % args.diag == 0 || step == args.steps - 1 {
            // Latest state lives in state_b if (step & 1) == 0 (we just wrote
            // state_a → state_b), else state_a.
            let latest = if step & 1 == 0 { &state_b } else { &state_a };
            let mut encoder = device.create_command_encoder(&Default::default());
            encoder.copy_buffer_to_buffer(latest, 0, &read_buf, 0, buf_size);
            queue.submit(Some(encoder.finish()));
            let slice = read_buf.slice(..);
            let (tx, rx) = std::sync::mpsc::channel();
            slice.map_async(wgpu::MapMode::Read, move |r| tx.send(r).unwrap());
            device.poll(wgpu::Maintain::Wait);
            rx.recv().unwrap().unwrap();
            let view = slice.get_mapped_range();
            let pairs: &[[f32; 2]] = bytemuck::cast_slice(&view);
            let mut s_u = 0.0_f64;
            let mut s_uu = 0.0_f64;
            let mut s_v = 0.0_f64;
            for cell in pairs {
                let u = cell[0] as f64;
                let v = cell[1] as f64;
                s_u += u;
                s_uu += u * u;
                s_v += v;
            }
            let nf = n as f64;
            let mean_u = s_u / nf;
            let var_u = (s_uu / nf - mean_u * mean_u).max(0.0);
            let sigma_u = var_u.sqrt();
            let mean_v = s_v / nf;
            println!("{}\t{:.6}\t{:.6}", step, mean_v, sigma_u);
            drop(view);
            read_buf.unmap();
        }
    }

    let elapsed = t_start.elapsed().as_secs_f64();
    println!("# elapsed: {:.3}s", elapsed);
    println!("# {:.0} steps/sec", args.steps as f64 / elapsed);
}
