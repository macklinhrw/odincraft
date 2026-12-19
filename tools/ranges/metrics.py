"""Measure complete grids from one revision, paired to its unpatched controls."""
import csv
from math import isqrt
from pathlib import Path
import re
import subprocess as sp

import numpy as np
from scipy import ndimage as nd

from run import MODES, complete


def grid(path):
    h = np.fromfile(path, '<f4')
    n = isqrt(h.size)
    if not n or n*n != h.size or not np.isfinite(h).all():
        raise ValueError(f'Invalid grid {path}')
    return h.reshape(n, n)


def examine(path, prominence):
    key = path.name.split('.')[0]
    txt = path.with_name(key+'.log').read_text()
    base = Path('base') / path.name
    h, b = grid(path), grid(base)

    def value(label):
        return float(re.search(re.escape(label) + r'([0-9.]+)', txt)[1].rstrip('.'))

    def lift(p):
        return grid(p.with_suffix('.lift')).sum(dtype=float)

    ratio = lift(path) / lift(base)
    if abs(ratio - 1) > 1e-6 or h.shape != b.shape:
        raise ValueError(f'Unmatched pair {path} and {base}')
    top = h.max()
    mask = h > 0
    both = mask & (b > 0)
    r = nd.maximum_filter(h, 63) - nd.minimum_filter(h.clip(min=0), 63)
    hi = h >= top*.80
    slopes = np.degrees(np.arctan(np.hypot(*np.gradient(h, 16))))
    w1, w2 = (a.max(axis=0).clip(min=0) for a in (b, h))
    cols = 'peaks drop second saddle x1 z1 x2 z2 xp zp'.split()
    return dict(
        site=key, kind=re.search(r'^island: (\w+)', txt, re.M)[1], mode=path.parent.name,
        area=mask.sum()*.000256, high=top, mean=h[mask].mean(), upper=100*hi.sum()/mask.sum(),
        topSlope=np.median(slopes[hi]), relief=np.median(r[mask]), mass=h[mask].sum()*.000000256,
        live=value('livable '), landings=value('sheltered landings '), crest=value('fall at a crest '),
        steep=value('over 60° '), low=value('land under 50 m '),
        density=value('streams draining over 0.12 km² '), basin=value('largest basin at the sea '),
        coast=value('shore rising 30 m in 50 m '), above=value('height above the nearest stream '),
        lift_ratio=ratio, sky=np.abs(w1-w2)[(w1 > 0) | (w2 > 0)].mean(),
        change100=100*(np.abs(h-b)[both] > 100).mean(),
        **dict(zip(cols, map(float, prominence), strict=True)))


if __name__ == '__main__':
    paths = sorted(p for m in MODES for p in Path(m).glob('*.png.f32') if complete(p.with_suffix('')))
    lines = sp.check_output(['./promin', *map(str, paths)], text=True).splitlines()
    rows = [examine(p, line.split()[1:]) for p, line in zip(paths, lines, strict=True)]
    with open('data.csv', 'w', newline='') as f:
        w = csv.DictWriter(f, fieldnames=rows[0].keys(), lineterminator='\n')
        w.writeheader()
        for row in rows:
            w.writerow({k: round(float(v), 7) if not isinstance(v, str) else v for k, v in row.items()})
    keys = 'high area upper topSlope relief live landings steep crest low peaks drop sky change100'.split()
    for kind in ('ridge', 'inlets', 'cone'):
        print(kind, ' '.join(keys))
        for mode in MODES:
            group = [r for r in rows if r['mode'] == mode and r['kind'] == kind]
            if group:
                print(mode, len(group), *(round(float(np.median([r[k] for r in group])), 2) for k in keys))
