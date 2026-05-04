// adaptiveNet — Leaky Integrate-and-Fire neurons on a 2D grid (WGPU).
// Mirrors src/models/lif.ts. Diagnostic: per-step firing rate (fraction
// of cells with age == 0).

use bytemuck::{Pod, Zeroable};
use std::time::Instant;
use wgpu::util::DeviceExt;

#[derive(Default)]
struct Args {
    size: u32,
    w_syn: f32,
    i_drive: f32,
    steps: u32,
    diag: u32,
    seed: u32,
}

fn parse_args() -> Args {
    let mut a = Args { size: 96, w_syn: 1.0, i_drive: 0.5, steps: 1000, diag: 50, seed: 1 };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-s" | "--size" => a.size = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.size),
            "--w-syn" => a.w_syn = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.w_syn),
            "--i-drive" => a.i_drive = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.i_drive),
            "-n" | "--steps" => a.steps = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.steps),
            "--diag" => a.diag = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.diag),
            "--seed" => a.seed = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.seed),
            "-h" | "--help" => {
                println!("Usage: lif [-s SIZE] [--w-syn W] [--i-drive I] [-n STEPS] [--diag K] [--seed N]");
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
    drive_radius: u32,
    w_syn: f32,
    i_drive: f32,
    tau: f32,
    threshold: f32,
    v_rest: f32,
    dt: f32,
    t_ref: u32,
    age_cap: u32,
    _pad0: u32,
    _pad1: u32,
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

    // initial state: V near rest, age = 1000 (far from any spike)
    let mut state: Vec<[f32; 2]> = vec![[0.0; 2]; n];
    let mut rng_state: u32 = args.seed.max(1);
    for cell in state.iter_mut() {
        let r = mulberry32_next(&mut rng_state);
        cell[0] = (r - 0.5) * 0.1;
        cell[1] = 1000.0;
    }

    let buf_size = (n * std::mem::size_of::<[f32; 2]>()) as u64;
    let state_a = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("state_a"),
        contents: bytemuck::cast_slice(&state),
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
    });
    let state_b = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("state_b"), size: buf_size,
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let params_buf = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("params"), size: std::mem::size_of::<Params>() as u64,
        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let read_buf = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("readback"), size: buf_size,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });

    let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("lif-wgsl"),
        source: wgpu::ShaderSource::Wgsl(include_str!("../shaders/lif.wgsl").into()),
    });
    let pipeline = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
        label: Some("lif-pipeline"), layout: None, module: &shader,
        entry_point: Some("main"), compilation_options: Default::default(), cache: None,
    });

    let make_bg = |a: &wgpu::Buffer, b: &wgpu::Buffer| -> wgpu::BindGroup {
        device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("lif-bg"), layout: &pipeline.get_bind_group_layout(0),
            entries: &[
                wgpu::BindGroupEntry { binding: 0, resource: a.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 1, resource: b.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 2, resource: params_buf.as_entire_binding() },
            ],
        })
    };
    let bg_ab = make_bg(&state_a, &state_b);
    let bg_ba = make_bg(&state_b, &state_a);

    let drive_radius = (args.size / 16).max(3);
    let params = Params {
        size: args.size,
        drive_radius,
        w_syn: args.w_syn,
        i_drive: args.i_drive,
        tau: 20.0,
        threshold: 1.0,
        v_rest: 0.0,
        dt: 1.0,
        t_ref: 4,
        age_cap: 1000,
        _pad0: 0, _pad1: 0,
    };
    queue.write_buffer(&params_buf, 0, bytemuck::bytes_of(&params));

    let workgroups = args.size.div_ceil(16);

    let t_start = Instant::now();
    println!("# step\tfiring_rate");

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
            let mut spikes = 0_u32;
            for cell in pairs { if cell[1] == 0.0 { spikes += 1; } }
            let firing_rate = spikes as f64 / n as f64;
            println!("{}\t{:.6}", step, firing_rate);
            drop(view); read_buf.unmap();
        }
    }

    let elapsed = t_start.elapsed().as_secs_f64();
    println!("# elapsed: {:.3}s", elapsed);
    println!("# {:.0} steps/sec", args.steps as f64 / elapsed);
}
