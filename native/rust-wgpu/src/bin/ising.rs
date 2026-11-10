use adaptivenet_rust::*;
use bytemuck::{Pod, Zeroable};
use std::{fs::File, num::NonZeroU64, time::Instant};
use wgpu::util::DeviceExt;

type Error = Box<dyn std::error::Error>;
#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
struct Params {
    size: u32,
    step: u32,
    parity: u32,
    seed: u32,
    p: [u32; 5],
    pad: [u32; 3],
}
fn main() {
    let result = Args::parse()
        .map_err(Error::from)
        .and_then(|a| pollster::block_on(run(a)));
    if let Err(e) = result {
        eprintln!("error: {e}");
        std::process::exit(2);
    }
}
async fn run(a: Args) -> Result<(), Error> {
    let p = cutoffs(a.temp);
    let init = initial(&a);
    let mut state = init.clone();
    let mut trace = if a.trace.is_empty() {
        None
    } else {
        Some(File::create(&a.trace)?)
    };
    let mut wall = Vec::new();
    if a.cpu {
        let mut run = |state: &mut [i32], steps: u32, tracing: bool| -> Result<(), Error> {
            if tracing {
                snapshot(trace.as_mut().unwrap(), state)?;
            }
            for s in 0..steps {
                for parity in 0..2 {
                    half(state, &a, &p, s, parity);
                    if tracing {
                        snapshot(trace.as_mut().unwrap(), state)?;
                    }
                }
            }
            Ok(())
        };
        if a.benchmark {
            run(&mut state, a.warmup, false)?;
        }
        for _ in 0..if a.benchmark { a.repeats } else { 1 } {
            state.clone_from(&init);
            let start = Instant::now();
            run(&mut state, a.steps, !a.trace.is_empty())?;
            wall.push(start.elapsed().as_secs_f64() * 1000.0);
        }
        report(&a, &p, &state, "cpu-rust", &wall)?;
        return Ok(());
    }
    let instance = wgpu::Instance::default();
    let adapter = instance
        .request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            ..Default::default()
        })
        .await
        .ok_or("no GPU adapter found")?;
    let info = adapter.get_info();
    eprintln!(
        "adapter: {} ({:?}, {:?})",
        info.name, info.backend, info.device_type
    );
    let (device, queue) = adapter
        .request_device(&wgpu::DeviceDescriptor::default(), None)
        .await?;
    let bytes = (state.len() * 4) as u64;
    if bytes > device.limits().max_storage_buffer_binding_size as u64 {
        return Err("state exceeds adapter storage binding limit".into());
    }
    let state_buf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: Some("state"),
        contents: bytemuck::cast_slice(&init),
        usage: wgpu::BufferUsages::STORAGE
            | wgpu::BufferUsages::COPY_SRC
            | wgpu::BufferUsages::COPY_DST,
    });
    let read_buf = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("readback"),
        size: bytes,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    // 64 sweeps per submission; immutable, separately aligned params per dispatch.
    // Reusing one queue.write_buffer value for multiple dispatches in the same
    // submission would make all of them read the last value.
    let stride = device.limits().min_uniform_buffer_offset_alignment as usize;
    let params_buf = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("params"),
        size: (stride * 128) as u64,
        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: None,
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::COMPUTE,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Storage { read_only: false },
                    has_dynamic_offset: false,
                    min_binding_size: None,
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 1,
                visibility: wgpu::ShaderStages::COMPUTE,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: true,
                    min_binding_size: NonZeroU64::new(48),
                },
                count: None,
            },
        ],
    });
    let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: None,
        bind_group_layouts: &[&layout],
        push_constant_ranges: &[],
    });
    let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("ising-q24"),
        source: wgpu::ShaderSource::Wgsl(include_str!("../shaders/ising.wgsl").into()),
    });
    let pipeline = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
        label: None,
        layout: Some(&pipeline_layout),
        module: &shader,
        entry_point: Some("main"),
        compilation_options: Default::default(),
        cache: None,
    });
    let bind = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: None,
        layout: &layout,
        entries: &[
            wgpu::BindGroupEntry {
                binding: 0,
                resource: state_buf.as_entire_binding(),
            },
            wgpu::BindGroupEntry {
                binding: 1,
                resource: wgpu::BindingResource::Buffer(wgpu::BufferBinding {
                    buffer: &params_buf,
                    offset: 0,
                    size: NonZeroU64::new(48),
                }),
            },
        ],
    });
    let read = |state: &mut Vec<i32>| -> Result<(), Error> {
        let mut encoder = device.create_command_encoder(&Default::default());
        encoder.copy_buffer_to_buffer(&state_buf, 0, &read_buf, 0, bytes);
        queue.submit(Some(encoder.finish()));
        let slice = read_buf.slice(..);
        let (tx, rx) = std::sync::mpsc::channel();
        slice.map_async(wgpu::MapMode::Read, move |r| {
            let _ = tx.send(r);
        });
        device.poll(wgpu::Maintain::Wait);
        rx.recv()??;
        let view = slice.get_mapped_range();
        state.copy_from_slice(bytemuck::cast_slice(&view));
        drop(view);
        read_buf.unmap();
        Ok(())
    };
    let mut run = |steps: u32, tracing: bool, state: &mut Vec<i32>| -> Result<(), Error> {
        if tracing {
            read(state)?;
            snapshot(trace.as_mut().unwrap(), state)?;
        }
        let total = steps * 2;
        let batch = if tracing {
            1
        } else {
            (2 * a.batch_sweeps) as usize
        };
        for start in (0..total).step_by(batch) {
            let count = (total - start).min(batch as u32);
            let mut data = vec![0_u8; stride * count as usize];
            for j in 0..count {
                let half_step = start + j;
                let params = Params {
                    size: a.size,
                    step: half_step / 2,
                    parity: half_step % 2,
                    seed: hash(a.seed),
                    p,
                    pad: [0; 3],
                };
                data[j as usize * stride..j as usize * stride + 48]
                    .copy_from_slice(bytemuck::bytes_of(&params));
            }
            queue.write_buffer(&params_buf, 0, &data);
            let mut encoder = device.create_command_encoder(&Default::default());
            for j in 0..count {
                // Separate passes establish storage visibility between parities.
                let mut pass = encoder.begin_compute_pass(&Default::default());
                pass.set_pipeline(&pipeline);
                pass.set_bind_group(0, &bind, &[j * stride as u32]);
                pass.dispatch_workgroups((a.size / 2).div_ceil(16), a.size.div_ceil(16), 1);
            }
            queue.submit(Some(encoder.finish()));
            if tracing {
                read(state)?;
                snapshot(trace.as_mut().unwrap(), state)?;
            }
        }
        read(state)?;
        Ok(())
    };
    if a.benchmark {
        run(a.warmup, false, &mut state)?;
    }
    for _ in 0..if a.benchmark { a.repeats } else { 1 } {
        queue.write_buffer(&state_buf, 0, bytemuck::cast_slice(&init));
        // Flush and wait for the reset copy outside the timed region.
        queue.submit([]);
        device.poll(wgpu::Maintain::Wait);
        let start = Instant::now();
        run(a.steps, !a.trace.is_empty(), &mut state)?;
        wall.push(start.elapsed().as_secs_f64() * 1000.0);
    }
    report(&a, &p, &state, "wgpu-compact", &wall)?;
    Ok(())
}
