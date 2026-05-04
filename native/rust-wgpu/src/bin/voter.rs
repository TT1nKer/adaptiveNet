// adaptiveNet — Coevolving voter (Holme-Newman PRE 2006), CPU port.
//
// Network mutation is sequential by structure. Mirrors src/models/voter.ts.
//
// Algorithm: each tick pick random vertex i; with prob φ rewire one of i's
// edges to a vertex of i's opinion; else copy a random neighbour's opinion.
// Order parameter: S/N = size of largest same-opinion connected component.

use std::time::Instant;

#[derive(Default)]
struct Args {
    n: u32,
    k: u32,
    gamma: u32,
    phi: f32,
    speed: f32,
    steps: u32,
    diag: u32,
    seed: u32,
}

fn parse_args() -> Args {
    let mut a = Args { n: 400, k: 4, gamma: 10, phi: 0.40, speed: 5.0, steps: 200, diag: 10, seed: 1 };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-N" | "--n" => a.n = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.n),
            "-k" => a.k = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.k),
            "-g" | "--gamma" => a.gamma = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.gamma),
            "--phi" => a.phi = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.phi),
            "--speed" => a.speed = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.speed),
            "-n" | "--steps" => a.steps = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.steps),
            "--diag" => a.diag = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.diag),
            "--seed" => a.seed = it.next().and_then(|x| x.parse().ok()).unwrap_or(a.seed),
            "-h" | "--help" => {
                println!("Usage: voter [-N N] [-k K] [-g GAMMA] [--phi P] [--speed S] [--steps N] [--diag K] [--seed N]");
                println!("  Phase transition (Holme-Newman PRE 2006) at φ_c ≈ 0.458 for k̄=4, γ=10.");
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

fn largest_same_op(adj: &[Vec<usize>], op: &[u32]) -> usize {
    let n = adj.len();
    let mut visited = vec![false; n];
    let mut max_size = 0_usize;
    let mut stack: Vec<usize> = Vec::new();
    for start in 0..n {
        if visited[start] { continue; }
        let o = op[start];
        stack.clear();
        stack.push(start);
        let mut size = 0;
        while let Some(i) = stack.pop() {
            if visited[i] { continue; }
            visited[i] = true;
            size += 1;
            for &j in adj[i].iter() {
                if !visited[j] && op[j] == o {
                    stack.push(j);
                }
            }
        }
        if size > max_size { max_size = size; }
    }
    max_size
}

fn main() {
    let args = parse_args();
    println!("# runtime: rust-cpu (voter: vertex/edge mutation is sequential)");
    let n = args.n as usize;
    let k = args.k as usize;
    let gamma = args.gamma as usize;
    let g = (n / gamma).max(1);
    let mut rng_state: u32 = args.seed.max(1);

    // ---------- ER topology ----------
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
    println!("# topology: ER, N={}, edges={}, avg_deg={:.2} (target k={}), G={}",
             n, edges.len(), avg_deg, k, g);

    let mut op: Vec<u32> = vec![0; n];
    let mut members: Vec<Vec<usize>> = vec![Vec::new(); g];
    for i in 0..n {
        let gi = rand_int(&mut rng_state, g);
        op[i] = gi as u32;
        members[gi].push(i);
    }

    println!("# φ = {}, paper φ_c (k̄=4, γ=10) ≈ 0.458", args.phi);
    println!("# step\tS/N\tn_distinct_opinions");

    let t_start = Instant::now();
    for step in 0..args.steps {
        let ticks = ((args.speed * n as f32) as usize).max(1);
        for _ in 0..ticks {
            let i = rand_int(&mut rng_state, n);
            if adj[i].is_empty() { continue; }
            if mulberry32_next(&mut rng_state) < args.phi {
                // rewire
                let idx_on_i = rand_int(&mut rng_state, adj[i].len());
                let j = adj[i][idx_on_i];
                let gi = op[i] as usize;
                if members[gi].is_empty() { continue; }
                let mut j_prime: i32 = -1;
                for _ in 0..30 {
                    let cand = members[gi][rand_int(&mut rng_state, members[gi].len())];
                    if cand == i { continue; }
                    if cand == j { continue; }
                    if adj[i].contains(&cand) { continue; }
                    j_prime = cand as i32;
                    break;
                }
                if j_prime < 0 { continue; }
                let jp = j_prime as usize;

                adj[i][idx_on_i] = jp;
                adj[j].retain(|&x| x != i);
                adj[jp].push(i);

                let (lo1, hi1) = if i < j { (i, j) } else { (j, i) };
                let (lo2, hi2) = if i < jp { (i, jp) } else { (jp, i) };
                if let Some(idx) = edges.iter().position(|&e| e == (lo1, hi1)) {
                    edges[idx] = (lo2, hi2);
                }
            } else {
                // copy
                let j = adj[i][rand_int(&mut rng_state, adj[i].len())];
                let old_op = op[i] as usize;
                let new_op = op[j] as usize;
                if old_op == new_op { continue; }
                op[i] = new_op as u32;
                if let Some(idx) = members[old_op].iter().position(|&x| x == i) {
                    members[old_op].swap_remove(idx);
                }
                members[new_op].push(i);
            }
        }

        if step % args.diag == 0 || step == args.steps - 1 {
            let s = largest_same_op(&adj, &op);
            let distinct = members.iter().filter(|m| !m.is_empty()).count();
            println!("{}\t{:.6}\t{}", step, s as f64 / n as f64, distinct);
        }
    }
    let elapsed = t_start.elapsed().as_secs_f64();
    println!("# elapsed: {:.3}s", elapsed);
    println!("# {:.0} steps/sec", args.steps as f64 / elapsed);
}
