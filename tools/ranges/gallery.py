"""Write an offline comparison of the runs under out/."""
import csv
import json
from pathlib import Path

root = Path('out')
runs = {}
for name in ['strike', 'ranges', 'arm']:
    if name == 'arm' and not (root / name / 'data.csv').exists():
        continue
    shots = root / ('arm' if name == 'arm' else '2ee5769') / 'out/shots'
    sites = {}
    with (root / name / 'data.csv').open() as f:
        for r in csv.DictReader(f):
            site, mode = r['site'], r['mode']
            item = sites.setdefault(site, {'kind': r['kind'], 'modes': {}})
            item['modes'][mode] = {k: round(float(r[k]), 1) if k == 'drop' else round(float(r[k])) for k in
                                   'high peaks drop live landings change100'.split()}
            for view in ('sea', 'air'):
                image = root / name / 'views' / f'{site}-{mode}-{view}.jpg'
                if not image.is_file():
                    raise FileNotFoundError(image)
    for site, item in sites.items():
        if name != 'ranges' and all((shots / f'{site}-{m}.png').is_file() for m in item['modes']):
            item['game'] = str(shots.relative_to(root))
    runs[name] = sites

page = Path(__file__).with_name('gallery.html').read_text()
(root / 'compare.html').write_text(page.replace('/*RESULTS*/', json.dumps(runs)))
