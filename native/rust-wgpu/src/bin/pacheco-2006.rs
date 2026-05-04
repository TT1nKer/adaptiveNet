// adaptiveNet — Pacheco-Traulsen-Nowak coevolving cooperation (PRL 2006), CPU port.
//
// Network mutation by separate formation/breaking rates is sequential.
// Mirrors src/models/pacheco-2006.ts and the audited paper-faithful algorithm.
//
// Per strategy event: run W·N(N-1)/2 AL relaxation events first, then one
// Fermi-imitation strategy update on a random pair (not necessarily neighbours).
//
// Default: paper Fig 2b parameters (b=1, c=0.5, β=0.1, α=0.4, γ_CC=0.1,
// γ_CD=0.8, γ_DD=0.32, W=4, K_100 init, 50% C). Cooperators should fixate.

use std::time::Instant;

#[derive(Default)]
struct Args {
    n: u32,
    b: f32, c: f32,
    beta: f32,
    alpha_c: f32, alpha_d: f32,
    gamma_cc: f32, gamma_cd: f32, gamma_dd: f32,
    w: f32,
    init_c: f32,
    steps: u32, diag: u32, seed: u32,
}

fn parse_args() -> Args {
    let mut a = Args {
        n: 100, b: 1.0, c: 0.5, beta: 0.1,
        alpha_c: 0.4, alpha_d: 0.4,
        gamma_cc: 0.1, gamma_cd: 0.8, gamma_dd: 0.32,
        w: 4.0, init_c: 0.5, steps: 50, diag: 5, seed: 1,
    };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-N" | "--n" => a.n = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.n),
            "-b" => a.b = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.b),
            "-c" => a.c = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.c),
            "--beta" => a.beta = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.beta),
            "--alpha-c" => a.alpha_c = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.alpha_c),
            "--alpha-d" => a.alpha_d = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.alpha_d),
            "--gamma-cc" => a.gamma_cc = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.gamma_cc),
            "--gamma-cd" => a.gamma_cd = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.gamma_cd),
            "--gamma-dd" => a.gamma_dd = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.gamma_dd),
            "-W" | "--w" => a.w = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.w),
            "--init-c" => a.init_c = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.init_c),
            "-n" | "--steps" => a.steps = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.steps),
            "--diag" => a.diag = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.diag),
            "--seed" => a.seed = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.seed),
            "-h" | "--help" => {
                println!("Usage: pacheco-2006 [-N N] [-b B] [-c C] [--beta β] [--alpha-c A] [--alpha-d A] [--gamma-cc γ] [--gamma-cd γ] [--gamma-dd γ] [-W W] [--init-c F] [--steps N] [--diag K] [--seed N]");
                println!("  Defaults reproduce paper Fig 2b. φ_ij = α_iα_j / (α_iα_j + γ_ij).");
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
fn rand_int(rng: &mut u32, max: usize) -> usize {
    (mulberry32_next(rng) * max as f32) as usize % max.max(1)
}

fn fitness(i: usize, x: &[u8], adj: &[Vec<usize>], b: f32, c: f32) -> f32 {
    let ai = &adj[i];
    let di = ai.len();
    if di == 0 { return 0.0; }
    let mut c_n = 0;
    for &j in ai { if x[j] == 1 { c_n += 1; } }
    if x[i] == 1 { c_n as f32 * b - di as f32 * c }
    else         { c_n as f32 * b }
}

fn main() {
    let args = parse_args();
    println!("# runtime: rust-cpu (pacheco-2006: AL + strategy events sequential)");
    let n = args.n as usize;
    let mut rng_state: u32 = args.seed.max(1);

    // K_N initial topology
    let mut adj: Vec<Vec<usize>> = vec![Vec::new(); n];
    let mut edge_count: usize = 0;
    for i in 0..n {
        for j in (i + 1)..n {
            adj[i].push(j); adj[j].push(i);
            edge_count += 1;
        }
    }
    println!("# topology: K_{} init, edges = {}", n, edge_count);

    let mut x: Vec<u8> = vec![0; n];
    for i in 0..n {
        if mulberry32_next(&mut rng_state) < args.init_c { x[i] = 1; }
    }

    let phi_cc = args.alpha_c * args.alpha_c / (args.alpha_c * args.alpha_c + args.gamma_cc);
    let phi_cd = args.alpha_c * args.alpha_d / (args.alpha_c * args.alpha_d + args.gamma_cd);
    let phi_dd = args.alpha_d * args.alpha_d / (args.alpha_d * args.alpha_d + args.gamma_dd);
    println!("# φ_CC = {:.3}, φ_CD = {:.3}, φ_DD = {:.3} (equilibrium link densities)",
             phi_cc, phi_cd, phi_dd);
    println!("# step\tfrac_C\tedges\tfrac_CC\tfrac_CD\tfrac_DD");

    let al_per_strategy = ((args.w * (n as f32) * (n - 1) as f32 * 0.5) as usize).max(1);
    let strategies_per_step = n;

    let t_start = Instant::now();
    let mut all_edges: Vec<(usize, usize)> = (0..n).flat_map(|i| (i+1..n).map(move |j| (i, j))).collect();
    // build initial edge list to match adjacency above
    let mut edges_set: Vec<(usize, usize)> = all_edges.clone();
    let _ = (&mut all_edges,); // silence

    for step in 0..args.steps {
        for _ in 0..strategies_per_step {
            // AL relaxation
            for _ in 0..al_per_strategy {
                let i = rand_int(&mut rng_state, n);
                let mut j = rand_int(&mut rng_state, n);
                if j == i { j = (j + 1) % n; }
                let xi = x[i]; let xj = x[j];
                let connected = adj[i].contains(&j);
                if connected {
                    let g = if xi == xj {
                        if xi == 1 { args.gamma_cc } else { args.gamma_dd }
                    } else { args.gamma_cd };
                    if mulberry32_next(&mut rng_state) < g {
                        adj[i].retain(|&x| x != j);
                        adj[j].retain(|&x| x != i);
                        let (lo, hi) = if i < j { (i, j) } else { (j, i) };
                        if let Some(idx) = edges_set.iter().position(|&e| e == (lo, hi)) {
                            edges_set.swap_remove(idx);
                        }
                    }
                } else {
                    let ai = if xi == 1 { args.alpha_c } else { args.alpha_d };
                    let aj = if xj == 1 { args.alpha_c } else { args.alpha_d };
                    if mulberry32_next(&mut rng_state) < ai * aj {
                        adj[i].push(j); adj[j].push(i);
                        let (lo, hi) = if i < j { (i, j) } else { (j, i) };
                        edges_set.push((lo, hi));
                    }
                }
            }
            // strategy event — random pair from population
            let a_idx = rand_int(&mut rng_state, n);
            let mut b_idx = rand_int(&mut rng_state, n);
            if b_idx == a_idx { b_idx = (b_idx + 1) % n; }
            if x[a_idx] != x[b_idx] {
                let f_a = fitness(a_idx, &x, &adj, args.b, args.c);
                let f_b = fitness(b_idx, &x, &adj, args.b, args.c);
                let p = 1.0 / (1.0 + (-args.beta * (f_a - f_b)).exp());
                if mulberry32_next(&mut rng_state) < p {
                    x[b_idx] = x[a_idx];
                }
            }
        }

        if step % args.diag == 0 || step == args.steps - 1 {
            let n_c: usize = x.iter().filter(|&&v| v == 1).count();
            let mut cc = 0; let mut cd = 0; let mut dd = 0;
            for &(i, j) in edges_set.iter() {
                if x[i] == 1 && x[j] == 1 { cc += 1; }
                else if x[i] == 0 && x[j] == 0 { dd += 1; }
                else { cd += 1; }
            }
            let total = edges_set.len().max(1);
            println!("{}\t{:.6}\t{}\t{:.4}\t{:.4}\t{:.4}",
                     step, n_c as f64 / n as f64, edges_set.len(),
                     cc as f64 / total as f64,
                     cd as f64 / total as f64,
                     dd as f64 / total as f64);
        }
    }

    let elapsed = t_start.elapsed().as_secs_f64();
    println!("# elapsed: {:.3}s", elapsed);
    println!("# {:.0} steps/sec", args.steps as f64 / elapsed);
}
