// adaptiveNet — BTW sandpile / Beggs-Plenz avalanches (CPU-only port).
//
// This binary is in the rust-wgpu workspace for runtime-set completeness,
// but it does NOT use the GPU. The cascade-resolution loop is fundamentally
// sequential — each fire's transfer to neighbours can push them past
// threshold, and resolving them in arbitrary parallel order changes
// avalanche statistics. The TS impl uses a DFS stack; this port mirrors
// that on the CPU.
//
// Diagnostic: per-drive avalanche size (number of fires), aggregated as a
// log-bin histogram at the end. Critical (low dissipation) → heavy tail;
// subcritical (high dissipation) → bounded.

use std::time::Instant;

#[derive(Default)]
struct Args {
    size: u32,
    dose: f32,
    dissipation: f32,
    drives: u32,
    seed: u32,
}

fn parse_args() -> Args {
    let mut a = Args { size: 96, dose: 0.10, dissipation: 0.04, drives: 50_000, seed: 1 };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-s" | "--size" => a.size = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.size),
            "--dose" => a.dose = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.dose),
            "--eps" | "--dissipation" => a.dissipation = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.dissipation),
            "-n" | "--drives" => a.drives = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.drives),
            "--seed" => a.seed = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.seed),
            "-h" | "--help" => {
                println!("Usage: avalanches [-s SIZE] [--dose D] [--eps E] [-n DRIVES] [--seed N]");
                println!("  Critical (low ε):  ε ≈ 0.04  → heavy-tail avalanches (Beggs-Plenz τ ≈ 3/2 / BTW class)");
                println!("  Subcritical:       ε ≈ 0.30  → bounded local fires");
                println!("  Supercritical:     ε = 0     → runaway global fires");
                std::process::exit(0);
            }
            other => eprintln!("# warning: unrecognised arg `{}`", other),
        }
    }
    a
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
    println!("# runtime: rust-cpu (avalanches: cascade is sequential by data dependency)");

    let n = (args.size as usize) * (args.size as usize);
    let cols = args.size as usize;
    let rows = args.size as usize;

    let mut activity: Vec<f32> = vec![0.0; n];
    let mut age: Vec<f32> = vec![1000.0; n];
    let mut rng_state: u32 = args.seed.max(1);
    for i in 0..n { activity[i] = mulberry32_next(&mut rng_state) * 0.5; }

    let threshold = 1.0_f32;
    let transfer_fraction = (1.0 - args.dissipation) / 4.0;

    // 4-neighbour periodic indexing
    let nbrs = |i: usize| -> [usize; 4] {
        let r = i / cols;
        let c = i - r * cols;
        let l = r * cols + (c + cols - 1) % cols;
        let rt = r * cols + (c + 1) % cols;
        let u = ((r + rows - 1) % rows) * cols + c;
        let d = ((r + 1) % rows) * cols + c;
        [l, rt, u, d]
    };

    let mut stack: Vec<usize> = Vec::with_capacity(n);

    // Histogram of avalanche sizes (log bins, 1..=N).
    let max_bins = 24;
    let mut hist: Vec<u64> = vec![0; max_bins];
    let mut max_size: usize = 0;
    let mut total_fires: u64 = 0;
    let mut nonzero_avalanches: u64 = 0;

    let t_start = Instant::now();
    println!("# drives = {}, size = {}×{}, ε = {:.3}, dose = {:.3}",
             args.drives, args.size, args.size, args.dissipation, args.dose);

    for _ in 0..args.drives {
        // age all cells
        for v in age.iter_mut() { *v = (*v + 1.0).min(1000.0); }

        // drive
        let r = mulberry32_next(&mut rng_state);
        let seed_i = ((r * (n as f32)) as usize).min(n - 1);
        activity[seed_i] += args.dose;

        // resolve cascade
        let mut size: usize = 0;
        if activity[seed_i] >= threshold {
            stack.push(seed_i);
        }
        while let Some(i) = stack.pop() {
            if activity[i] < threshold { continue; }
            activity[i] -= threshold;
            age[i] = 0.0;
            size += 1;
            for &j in nbrs(i).iter() {
                activity[j] += threshold * transfer_fraction;
                if activity[j] >= threshold && age[j] > 0.0 {
                    stack.push(j);
                    if stack.len() > 16 * n { break; }
                }
            }
            if stack.len() > 16 * n { break; }
        }
        if size > 0 {
            nonzero_avalanches += 1;
            total_fires += size as u64;
            if size > max_size { max_size = size; }
            // log2 bin
            let bin = (size as f32).log2() as usize;
            hist[bin.min(max_bins - 1)] += 1;
        }
    }

    let elapsed = t_start.elapsed().as_secs_f64();
    println!("# drives_with_avalanche = {}, total_fires = {}, max_avalanche = {}",
             nonzero_avalanches, total_fires, max_size);
    println!("# avalanche size histogram (log2 bins):");
    println!("# bin\tlow\thigh\tcount");
    for b in 0..max_bins {
        if hist[b] == 0 { continue; }
        let lo = 1u64 << b;
        let hi = (1u64 << (b + 1)) - 1;
        println!("{}\t{}\t{}\t{}", b, lo, hi, hist[b]);
    }
    println!("# elapsed: {:.3}s", elapsed);
    println!("# {:.0} drives/sec", args.drives as f64 / elapsed);
}
