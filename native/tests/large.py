#!/usr/bin/env python3
"""GPU-only large-grid final-state comparison, complementary to Python half-step tests."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('cpp', 'cuda', 'wgpu'):
        parser.add_argument('--' + name, type=Path, required=True)
    a = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='adaptivenet-large-') as d:
        path = Path(d) / 'state'
        for size, seed in ((256, 1), (1024, 4294967295), (4096, 7)):
            expected = None
            for name, binary, extra in (('cpu', a.cpp, []), ('cuda-compact', a.cuda, []),
                                         ('cuda-baseline', a.cuda, ['--kernel', 'baseline']),
                                         ('wgpu', a.wgpu, [])):
                cmd = [str(binary.resolve()), '--size', str(size), '--seed', str(seed),
                       '--temp', '2.27', '--steps', '3', '--dump', str(path), *extra]
                result = subprocess.run(cmd, text=True, capture_output=True, timeout=120, check=True)
                report = json.loads(result.stdout)
                actual = path.read_bytes()
                assert len(actual) == size * size
                diagnostics = {k: report[k] for k in ('cutoffs', 'energy', 'magnetization_sum', 'state_fnv1a64')}
                if expected is None:
                    expected = actual, diagnostics
                else:
                    assert (actual, diagnostics) == expected, (size, name)
            print(f'PASS {size}x{size}, 3 sweeps, seed={seed}: all final bytes match C++ CPU / CUDA layouts / WGPU')


if __name__ == '__main__':
    main()
