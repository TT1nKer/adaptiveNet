#!/usr/bin/env python3
"""Fail on any unequal spin, half-step, threshold, observable, or invalid CLI acceptance."""
import argparse
import itertools
import json
import math
from pathlib import Path
import subprocess
import tempfile
from reference import trajectory, thresholds, energy


def equilibrium_check():
    # Exhaustively enumerate all 16 states of a 2x2 periodic Ising system.
    # Multiply the independent heat-bath probabilities for both colours.
    states = list(itertools.product((-1, 1), repeat=4))
    for temp in (1.0, 2.27, 4.0):
        weights = [math.exp(-energy(s, 2) / temp) for s in states]
        pi = [w / sum(weights) for w in weights]
        current = pi[:]
        for parity in (0, 1):
            updated = [0.0] * 16
            for i, src in enumerate(states):
                for j, dst in enumerate(states):
                    probability = 1.0
                    for site in range(4):
                        row, col = divmod(site, 2)
                        if (row + col) % 2 != parity:
                            if src[site] != dst[site]:
                                probability = 0
                                break
                        else:
                            h = 2 * (src[row * 2 + (1 - col)] + src[(1 - row) * 2 + col])
                            p = thresholds(temp)[(h + 4) // 2] / (1 << 24)
                            probability *= p if dst[site] == 1 else 1 - p
                    updated[j] += current[i] * probability
            current = updated
        error = max(abs(a - b) for a, b in zip(pi, current))
        assert error < 6e-8, (temp, error)
    print('PASS exact 2x2 Boltzmann stationarity (Q24 rounding residual <6e-8)')


def run(binary, args, rust_cpu=False):
    return subprocess.run([str(binary), *(['--cpu'] if rust_cpu else []), *args],
                          text=True, capture_output=True, timeout=120)


def validate(binary, rust_cpu=False, baseline=False, unbatched=False):
    extra = ['--kernel', 'baseline'] if baseline else (['--batch-sweeps', '1'] if unbatched else [])
    cases = [(2, 1e-6, 3, 0), (2, 1e6, 5, 4294967295), (4, 2.27, 0, 1),
             (4, 2.27, 12, 1), (6, 1.0, 9, 42), (18, 4.0, 10, 7),
             (32, 2.269185314213022, 8, 123456789), (34, 2.27, 7, 4294967295),
             (128, 2.27, 3, 0), (18, 2.27, 70, 13)]
    with tempfile.TemporaryDirectory(prefix='adaptivenet-validation-') as d:
        trace_path, dump_path = Path(d) / 'trace', Path(d) / 'state'
        for size, temp, steps, seed in cases:
            args = ['--size', str(size), '--temp', str(temp), '--steps', str(steps),
                    '--seed', str(seed), '--trace', str(trace_path), '--dump', str(dump_path)]
            expected_trace, expected_state, expected = trajectory(size, temp, steps, seed)
            result = run(binary, args + extra, rust_cpu)
            assert result.returncode == 0, (args, result.stderr)
            actual = json.loads(result.stdout)
            assert actual['protocol'] == 'ising-q24-v1'
            for key, value in expected.items():
                assert actual[key] == value, (key, args, actual[key], value)
            trace = trace_path.read_bytes()
            if trace != expected_trace:
                position = next((i for i, (a, b) in enumerate(zip(trace, expected_trace)) if a != b), min(len(trace), len(expected_trace)))
                raise AssertionError(f'{args}: unequal trace at half-step frame {position // (size*size)}, cell {position % (size*size)}')
            assert dump_path.read_bytes() == expected_state, args
            # Re-run final state without tracing: batching/synchronization must
            # preserve results even when no intermediate host readbacks occur.
            plain = run(binary, args[:8] + ['--dump', str(dump_path)] + extra, rust_cpu)
            assert plain.returncode == 0, plain.stderr
            assert dump_path.read_bytes() == expected_state
        invalid = [
            ['--size', v] for v in ('0', '1', '3', '31', '4098', '-2', '4294967296', '999999999999999999999', '2x', '2.0', '+2')
        ] + [['--temp', v] for v in ('0', '-1', 'nan', 'inf', '1e-9', '1e9', '2x', '0x1p0', ' 2.27')] + [
            ['--steps', '-1'], ['--steps', '4294967296'], ['--steps', '10000001'],
            ['--seed', '-1'], ['--seed', '4294967296'], ['--repeats', '0'], ['--repeats', '101'],
            ['--warmup', '10001'], ['--bogus', '1'], ['--size'], ['--benchmark', '--steps', '0'],
            ['--trace', str(trace_path), '--size', '256'],
            ['--trace', str(trace_path), '--steps', '101'],
            ['--trace', str(trace_path), '--dump', str(trace_path)],
        ]
        if rust_cpu or unbatched:
            invalid.extend([['--batch-sweeps', '0'], ['--batch-sweeps', '65']])
        for args in invalid:
            result = run(binary, args, rust_cpu)
            assert result.returncode == 2 and 'error:' in result.stderr, (args, result.returncode, result.stderr)
        # Warmup and repeats must reset both state and random step index.
        result = run(binary, ['--size', '18', '--steps', '137', '--seed', '7', '--temp', '4',
                             '--benchmark', '--warmup', '129', '--repeats', '3', '--dump', str(dump_path)] + extra, rust_cpu)
        assert result.returncode == 0, result.stderr
        report = json.loads(result.stdout)
        assert dump_path.read_bytes() == trajectory(18, 4, 137, 7)[1]
        assert len(report['step_wall_ms']) == 3 and all(t > 0 for t in report['step_wall_ms'])
        print(f'PASS {binary.name}{" --cpu" if rust_cpu else ""}{" baseline" if baseline else ""}{" unbatched" if unbatched else ""}: {len(cases)} complete traces + untraced replay, {len(invalid)} invalid inputs, warmup/reset/repeats')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--cpp', type=Path)
    p.add_argument('--rust', type=Path)
    p.add_argument('--cuda', type=Path)
    p.add_argument('--wgpu', type=Path)
    args = p.parse_args()
    equilibrium_check()
    for path, cpu, baseline, unbatched in ((args.cpp, False, False, False), (args.rust, True, False, False),
                                (args.cuda, False, False, False), (args.cuda, False, True, False),
                                (args.wgpu, False, False, False), (args.wgpu, False, False, True)):
        if path:
            validate(path.resolve(), cpu, baseline, unbatched)


if __name__ == '__main__':
    main()
