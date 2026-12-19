"""Run named trials in a prepared directory. Resume only complete results."""
import concurrent.futures as cf
import os
from pathlib import Path
import subprocess as sp
import sys

CONE = ('base', 'heads', 'graded')
MODES = (*CONE, 'blocks', 'both', 'pulse', 'surge', 'shoulders', 'fork')


def complete(path):
    if not path.is_file() or path.stat().st_size < 12:
        return False
    with path.open('rb') as f:
        f.seek(-12, 2)
        return f.read() == bytes.fromhex('00000000 49454e44 ae426082')


def run(job):
    mode, seed, idx, size = job
    path = Path(mode) / f'{seed}-{idx}.png'
    expected = (int(size) // 16)**2 * 4
    grids = [Path(str(path) + suffix) for suffix in ('.f32', '.lift')]
    if complete(path) and all(p.is_file() and p.stat().st_size == expected for p in grids):
        return
    path.parent.mkdir(exist_ok=True)
    binary = './control' if mode == 'base' else './trial'
    with path.with_suffix('.log').open('w') as log:
        sp.run([binary, '--seed='+seed, '--island='+idx, '--map='+str(path)],
               env={**os.environ, 'RANGES': mode}, stdout=log, check=True)
    print(mode, seed, idx, flush=True)


if __name__ == '__main__':
    modes = sys.argv[1:]
    if not modes or set(modes) - set(MODES):
        sys.exit('Expected one or more of ' + ', '.join(MODES))
    selected = set(os.environ.get('SITES', '').split())
    jobs = []
    for line in Path('sites').read_text().splitlines():
        _, seed, idx, kind, size = line.split()
        if kind not in ('ridge', 'inlets', 'cone'):
            continue
        if selected and f'{seed}-{idx}' not in selected:
            continue
        for mode in dict.fromkeys(modes):
            if kind != 'cone' or mode in CONE:
                jobs.append((mode, seed, idx, size))
    if not jobs:
        sys.exit('No sites match these trials')
    with cf.ThreadPoolExecutor(max_workers=int(os.getenv('JOBS', 4))) as pool:
        list(pool.map(run, jobs))
