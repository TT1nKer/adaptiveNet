#!/usr/bin/env python3
"""Save raw paired measurements and environment; never infer speed from printed sweep rates."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import platform
import statistics
import subprocess
import time


def capture(cmd):
    p = subprocess.run(cmd, text=True, capture_output=True)
    return {'command': cmd, 'returncode': p.returncode, 'stdout': p.stdout, 'stderr': p.stderr}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cuda', type=Path, required=True)
    parser.add_argument('--wgpu', type=Path, required=True)
    parser.add_argument('--sizes', type=int, nargs='+', default=[64, 256, 1024, 2048, 4096])
    parser.add_argument('--steps', type=int, default=200)
    parser.add_argument('--repeats', type=int, default=7)
    parser.add_argument('--warmup', type=int, default=20)
    parser.add_argument('--output', type=Path, required=True)
    a = parser.parse_args()
    data = {'date_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
            'revision': capture(['git', 'rev-parse', 'HEAD']),
            'working_tree': capture(['git', 'status', '--short']),
            'platform': platform.platform(), 'cpu': platform.processor(),
            'note': 'Desktop GPU in use by other applications; no clocks/power locks. Not a dedicated-machine benchmark.',
            'environment': [capture(cmd) for cmd in (
                ['lscpu'], ['nvidia-smi'], ['nvidia-smi', '--query-gpu=name,driver_version,pstate,temperature.gpu,utilization.gpu,memory.used,clocks.current.sm,clocks.current.memory,power.draw', '--format=csv'],
                ['/opt/cuda/bin/nvcc', '--version'], ['rustc', '--version'], ['cargo', '--version'],
                ['g++', '--version'], ['g++-14', '--version'], ['cmake', '--version'], ['bun', '--version'])],
            'source_sha256': {str(path): hashlib.sha256(path.read_bytes()).hexdigest() for path in sorted(Path('native').rglob('*')) if path.is_file() and path.suffix in ('.cu', '.cpp', '.hpp', '.rs', '.wgsl', '.toml', '.lock', '.sh', '.py') and not any(part in path.parts for part in ('target', 'build', '.build'))},
            'runs': []}
    a.output.parent.mkdir(parents=True, exist_ok=True)
    for size in a.sizes:
        records = []
        # Reverse the CUDA order on alternating sizes to reduce fixed order bias.
        cuda = [('cuda-baseline', a.cuda, ['--kernel', 'baseline']), ('cuda-compact', a.cuda, [])]
        variants = cuda if a.sizes.index(size) % 2 == 0 else cuda[::-1]
        variants = variants + [('wgpu-unbatched', a.wgpu, ['--batch-sweeps', '1']), ('wgpu-batched', a.wgpu, [])]
        for label, binary, extra in variants:
            cmd = [str(binary.resolve()), '--size', str(size), '--steps', str(a.steps), '--temp', '2.27',
                   '--seed', '1', '--benchmark', '--warmup', str(a.warmup), '--repeats', str(a.repeats), *extra]
            start = time.perf_counter()
            result = subprocess.run(cmd, text=True, capture_output=True, timeout=600)
            process_ms = 1000 * (time.perf_counter() - start)
            if result.returncode:
                raise RuntimeError((cmd, result.stderr))
            report = json.loads(result.stdout)
            record = {'label': label, 'command': cmd, 'process_wall_ms': process_ms, 'stderr': result.stderr, 'report': report}
            data['runs'].append(record)
            records.append(record)
            times = report['step_wall_ms']
            print(f'{size:4} {label:14} wall ms median={statistics.median(times):.3f} min={min(times):.3f} max={max(times):.3f}', flush=True)
        # Performance variants must execute the same discrete model/workload.
        for key in ('cutoffs', 'magnetization_sum', 'energy', 'state_fnv1a64'):
            assert all(r['report'][key] == records[0]['report'][key] for r in records), (size, key)
        a.output.write_text(json.dumps(data, indent=2) + '\n')
    data['environment_after'] = capture(['nvidia-smi'])
    a.output.write_text(json.dumps(data, indent=2) + '\n')


if __name__ == '__main__':
    main()
