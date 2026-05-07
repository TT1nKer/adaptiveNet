// adaptiveNet — Nakao-Mikhailov on WGPU
//
// Network Turing patterns: Mimura-Murray reaction on each node, diffusion
// via the unnormalised graph Laplacian. CSR adjacency on GPU.
//
// Topology: Barabási-Albert (preferential attachment) by default. Other
// topologies live in the TS impl; the native runtime exposes BA as the
// canonical case for paper Fig 3 reproduction.

use bytemuck::{Pod, Zeroable};
use std::time::Instant;
use wgpu::util::DeviceExt;

#[derive(Default)]
struct Args {
    n: u32,
    m: u32,        // BA links per new node
    du: f32,
    dv: f32,
    steps: u32,
    diag: u32,
    seed: u32,
    dt: f32,
}

fn parse_args() -> Args {
    let mut a = Args {
        n: 200,
        m: 3,
        du: 0.05,
        dv: 3.0,
        steps: 4000,
        diag: 400,
        seed: 1,
        dt: 0.05,
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-N" | "--n" => a.n = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.n),
            "-m" => a.m = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.m),
            "--du" => a.du = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.du),
            "--dv" => a.dv = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.dv),
            "-n" | "--steps" => a.steps = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.steps),
            "--diag" => a.diag = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.diag),
            "--dt" => a.dt = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.dt),
            "--seed" => a.seed = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.seed),
            "-h" | "--help" => {
                println!("Usage: nakao [-N N] [-m M_LINKS] [--du Du] [--dv Dv] [-n STEPS] [--diag K] [--dt DT] [--seed N]");
                println!("  Mimura-Murray reaction params fixed at (a, b, c, d) = (35, 16, 9, 0.4).");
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
    du: f32,
    dv: f32,
    a: f32,
    b: f32,
    c: f32,
    d: f32,
    dt: f32,
    _pad1: u32,
    _pad2: u32,
    _pad3: u32,
}

fn mulberry32_next(state: &mut u32) -> f32 {
    *state = state.wrapping_add(0x6d2b79f5);
    let mut t = *state;
    t = (t ^ (t >> 15)).wrapping_mul(t | 1);
    t ^= t.wrapping_add((t ^ (t >> 7)).wrapping_mul(t | 61));
    ((t ^ (t >> 14)) as f32) / 4_294_967_296.0
}

// Barabási-Albert preferential attachment. Start from a complete graph on m+1
// nodes and add new nodes attaching to m existing nodes weighted by degree.
fn build_ba(n: usize, m: usize, rng_state: &mut u32) -> (Vec<Vec<usize>>, usize) {
    let m0 = m + 1;
    let mut adj: Vec<Vec<usize>> = vec![Vec::new(); n];
    // initial K_{m0}
    for i in 0..m0 {
        for j in (i + 1)..m0 {
            adj[i].push(j);
            adj[j].push(i);
        }
    }
    let mut total_degree: usize = m0 * (m0 - 1);
    for i in m0..n {
        // pick m unique targets weighted by degree (with replacement, then dedupe)
        let mut chosen: Vec<usize> = Vec::with_capacity(m);
        let mut tries = 0;
        while chosen.len() < m && tries < m * 10 {
            let r = mulberry32_next(rng_state);
            let target = (r * total_degree as f32) as usize;
            let mut acc = 0_usize;
            let mut pick = 0_usize;
            for j in 0..i {
                acc += adj[j].len();
                if target < acc {
                    pick = j;
                    break;
                }
            }
            if !chosen.contains(&pick) {
                chosen.push(pick);
            }
            tries += 1;
        }
        for &j in &chosen {
            adj[i].push(j);
            adj[j].push(i);
        }
        total_degree += 2 * chosen.len();
    }
    let edge_count = total_degree / 2;
    (adj, edge_count)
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

    let n = args.n as usize;
    let mut rng_state: u32 = args.seed.max(1);

    // ---------- topology ----------
    let (adj, edge_count) = build_ba(n, args.m as usize, &mut rng_state);
    println!("# topology: BA, N={}, edges={}, avg_deg={:.2}", n, edge_count, 2.0 * edge_count as f64 / n as f64);

    // CSR
    let mut row_off: Vec<u32> = Vec::with_capacity(n + 1);
    row_off.push(0);
    let mut col_idx: Vec<u32> = Vec::new();
    for i in 0..n {
        for &j in &adj[i] {
            col_idx.push(j as u32);
        }
        row_off.push(col_idx.len() as u32);
    }

    // ---------- initial state ----------
    // Reaction-fixed-point (5, 10) plus small noise so Turing instability has
    // something to amplify. Match TS impl in spirit.
    let u_fp = 5.0_f32;
    let v_fp = 10.0_f32;
    let mut state: Vec<[f32; 2]> = vec![[0.0; 2]; n];
    for cell in state.iter_mut() {
        let r1 = mulberry32_next(&mut rng_state);
        let r2 = mulberry32_next(&mut rng_state);
        cell[0] = u_fp + (r1 - 0.5) * 0.5;
        cell[1] = v_fp + (r2 - 0.5) * 0.5;
    }

    // ---------- buffers ----------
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
    let row_buf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("row_off"),
        contents: bytemuck::cast_slice(&row_off),
        usage: wgpu::BufferUsages::STORAGE,
    });
    let col_buf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("col_idx"),
        contents: bytemuck::cast_slice(&col_idx),
        usage: wgpu::BufferUsages::STORAGE,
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
        label: Some("nakao-wgsl"),
        source: wgpu::ShaderSource::Wgsl(include_str!("../shaders/nakao.wgsl").into()),
    });
    let pipeline = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
        label: Some("nakao-pipeline"), layout: None, module: &shader,
        entry_point: Some("main"), compilation_options: Default::default(), cache: None,
    });

    let make_bg = |a: &wgpu::Buffer, b: &wgpu::Buffer| -> wgpu::BindGroup {
        device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("nakao-bg"), layout: &pipeline.get_bind_group_layout(0),
            entries: &[
                wgpu::BindGroupEntry { binding: 0, resource: a.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 1, resource: b.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 2, resource: row_buf.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 3, resource: col_buf.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 4, resource: params_buf.as_entire_binding() },
            ],
        })
    };
    let bg_ab = make_bg(&state_a, &state_b);
    let bg_ba = make_bg(&state_b, &state_a);

    let params = Params {
        n: args.n, _pad0: 0,
        du: args.du, dv: args.dv,
        a: 35.0, b: 16.0, c: 9.0, d: 0.4,
        dt: args.dt,
        _pad1: 0, _pad2: 0, _pad3: 0,
    };
    queue.write_buffer(&params_buf, 0, bytemuck::bytes_of(&params));

    let workgroups = args.n.div_ceil(64);

    let t_start = Instant::now();
    println!("# step\tmean_u\tsigma_u");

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
            let mut s_u = 0.0_f64; let mut s_uu = 0.0_f64;
            for cell in pairs {
                let u = cell[0] as f64;
                s_u += u; s_uu += u * u;
            }
            let nf = n as f64;
            let mean_u = s_u / nf;
            let var_raw = s_uu / nf - mean_u * mean_u;
            let var_u = if var_raw < 0.0 { 0.0 } else { var_raw };
            println!("{}\t{:.6}\t{:.6}", step, mean_u, var_u.sqrt());
            drop(view); read_buf.unmap();
        }
    }

    let elapsed = t_start.elapsed().as_secs_f64();
    println!("# elapsed: {:.3}s", elapsed);
    println!("# {:.0} steps/sec", args.steps as f64 / elapsed);
}
