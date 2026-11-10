#!/usr/bin/env python3
"""Broad fixed-seed phase sanity checks, not accuracy/equilibration estimates."""
import argparse
import json
from pathlib import Path
import statistics
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('--cpu', action='store_true')
    parser.add_argument('--output', type=Path)
    parser.add_argument('--compare', type=Path)
    a = parser.parse_args()
    rows = []
    for temp in (1, 4):
        group = []
        for seed in (1, 7, 42, 123, 2026):
            cmd = [str(a.binary.resolve()), *(['--cpu'] if a.cpu else []), '--size', '64',
                   '--temp', str(temp), '--steps', '5000', '--seed', str(seed)]
            result = subprocess.run(cmd, text=True, capture_output=True, timeout=120, check=True)
            report = json.loads(result.stdout)
            row = {'temperature': temp, 'seed': seed, 'abs_m': abs(report['magnetization_sum']) / 4096,
                   'energy_per_spin': report['energy'] / 4096, 'report': report}
            group.append(row)
        m = statistics.mean(r['abs_m'] for r in group)
        e = statistics.mean(r['energy_per_spin'] for r in group)
        if temp == 1:
            assert -2 <= e < -1.8 and m > 0.4, (temp, m, e)
        else:
            assert -0.8 < e < -0.3 and m < 0.1, (temp, m, e)
        print(f'PASS T={temp}, 5 seeds: mean |m|={m:.6f}, mean E/N={e:.6f}')
        rows.extend(group)
    if a.compare:
        previous = json.loads(a.compare.read_text())['runs']
        for old, new in zip(previous, rows, strict=True):
            for key in ('size', 'temp', 'steps', 'seed', 'cutoffs', 'energy', 'magnetization_sum', 'state_fnv1a64'):
                assert old['report'][key] == new['report'][key], (key, old, new)
        print('PASS exact phase endpoint diagnostics match CPU record')
    if a.output:
        a.output.write_text(json.dumps({'note': 'Fixed-seed endpoint phase sanity only; samples are not confidence intervals or proof of equilibration.', 'runs': rows}, indent=2) + '\n')


if __name__ == '__main__':
    main()
