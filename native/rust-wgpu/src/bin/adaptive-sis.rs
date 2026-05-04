// adaptiveNet — Adaptive SIS (Gross-D'Lima-Blasius PRL 2006), CPU port.
//
// In rust-wgpu workspace for runtime-set completeness, but doesn't use GPU —
// per-time-step edge rewiring is sequential by structure (each rewire
// changes which edges exist and depends on which other rewires already
// happened in the same tick). Mirrors src/models/adaptive-sis.ts.
//
// Algorithm per paper Eq. (1):
//   For every SI link, independent Bernoulli(w) rewire + Bernoulli(p) infect.
//   Then for every I node, Bernoulli(r) recovery.

use std::time::Instant;

#[derive(Default)]
struct Args {
    n: u32,
    k: u32,
    w: f32,
    p: f32,
    r: f32,
    init_inf: f32,
    steps: u32,
    diag: u32,
    seed: u32,
}

fn parse_args() -> Args {
    let mut a = Args { n: 800, k: 6, w: 0.30, p: 0.10, r: 0.05, init_inf: 0.10, steps: 500, diag: 25, seed: 1 };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-N" | "--n" => a.n = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.n),
            "-k" | "--avg-degree" => a.k = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.k),
            "-w" => a.w = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.w),
            "-p" => a.p = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.p),
            "-r" => a.r = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.r),
            "--init-inf" => a.init_inf = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.init_inf),
            "-n" | "--steps" => a.steps = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.steps),
            "--diag" => a.diag = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.diag),
            "--seed" => a.seed = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.seed),
            "-h" | "--help" => {
                println!("Usage: adaptive-sis [-N N] [-k K] [-w W] [-p P] [-r R] [--init-inf F] [--steps N] [--diag K] [--seed N]");
                println!("  Endemic threshold (paper Eq. 1): p* = w / [<k>(1 - exp(-w/r))]");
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
    println!("# runtime: rust-cpu (adaptive-sis: edge rewiring is sequential)");
    let n = args.n as usize;
    let k = args.k as usize;
    let mut rng_state: u32 = args.seed.max(1);

    // ---------- Erdős-Rényi G(N, p_er) with target average degree k ----------
    let p_er = (k as f64) / (n as f64 - 1.0);
    let mut adj: Vec<Vec<usize>> = vec![Vec::new(); n];
    let mut edges: Vec<(usize, usize)> = Vec::new();
    for i in 0..n {
        for j in (i + 1)..n {
            if (mulberry32_next(&mut rng_state) as f64) < p_er {
                adj[i].push(j); adj[j].push(i);
                edges.push((i, j));
            }
        }
    }
    let avg_deg = (2.0 * edges.len() as f64) / n as f64;
    println!("# topology: ER, N={}, edges={}, avg_deg={:.2} (target k={})", n, edges.len(), avg_deg, k);

    // 0 = S, 1 = I
    let mut state: Vec<u8> = vec![0; n];
    for i in 0..n {
        if mulberry32_next(&mut rng_state) < args.init_inf { state[i] = 1; }
    }

    let p_star = args.w / (avg_deg as f32 * (1.0 - (-args.w / args.r).exp()));
    println!("# w = {}, p = {}, r = {}, paper-Eq1 p* ≈ {:.4}", args.w, args.p, args.r, p_star);
    println!("# step\tfrac_I\tfrac_SI_edges");

    let t_start = Instant::now();

    for step in 0..args.steps {
        // snapshot SI edges, randomise order
        let mut si_edges: Vec<(usize, usize)> = edges.iter().copied()
            .filter(|&(i, j)| state[i] != state[j])
            .collect();
        for m in (1..si_edges.len()).rev() {
            let k2 = (mulberry32_next(&mut rng_state) * (m + 1) as f32) as usize;
            si_edges.swap(m, k2.min(m));
        }

        for (i, j) in si_edges {
            // re-check: edge may have been rewired this tick
            if !adj[i].contains(&j) { continue; }
            if state[i] == state[j] { continue; }
            let s_node = if state[i] == 0 { i } else { j };
            let i_node = if state[i] == 0 { j } else { i };

            let do_rewire = mulberry32_next(&mut rng_state) < args.w;
            let do_infect = mulberry32_next(&mut rng_state) < args.p;

            if do_rewire {
                // remove edge (i, j)
                adj[i].retain(|&x| x != j);
                adj[j].retain(|&x| x != i);
                let (lo, hi) = if i < j { (i, j) } else { (j, i) };
                if let Some(idx) = edges.iter().position(|&e| e == (lo, hi)) {
                    edges.swap_remove(idx);
                }
                // S forms new link to a random non-neighbour S
                for _ in 0..30 {
                    let cand = (mulberry32_next(&mut rng_state) * (n as f32)) as usize;
                    let cand = cand.min(n - 1);
                    if cand == s_node { continue; }
                    if state[cand] != 0 { continue; }
                    if adj[s_node].contains(&cand) { continue; }
                    adj[s_node].push(cand); adj[cand].push(s_node);
                    let (lo2, hi2) = if s_node < cand { (s_node, cand) } else { (cand, s_node) };
                    edges.push((lo2, hi2));
                    break;
                }
            }
            if do_infect {
                state[s_node] = 1;
            }
            let _ = i_node;
        }

        // recovery
        for i in 0..n {
            if state[i] == 1 && mulberry32_next(&mut rng_state) < args.r {
                state[i] = 0;
            }
        }

        if step % args.diag == 0 || step == args.steps - 1 {
            let inf_count: usize = state.iter().map(|&x| x as usize).sum();
            let si_count: usize = edges.iter().filter(|&&(i, j)| state[i] != state[j]).count();
            let frac_i = inf_count as f64 / n as f64;
            let frac_si = if edges.is_empty() { 0.0 } else { si_count as f64 / edges.len() as f64 };
            println!("{}\t{:.6}\t{:.6}", step, frac_i, frac_si);
        }
    }
    let elapsed = t_start.elapsed().as_secs_f64();
    println!("# elapsed: {:.3}s", elapsed);
    println!("# {:.0} steps/sec", args.steps as f64 / elapsed);
}
