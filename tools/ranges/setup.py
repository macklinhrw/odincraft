"""Prepare a scratch checkout for grid export or for the experimental generator."""
import argparse
from pathlib import Path
from shutil import copyfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('action', choices=['export', 'trial'])
action = parser.parse_args().action
here = Path(__file__).resolve().parent
if Path('.git').exists() or Path.cwd() == here.parents[1]:
    parser.error('Use a scratch directory extracted with git archive')


def edit(name, changes):
    p = Path('src') / name
    source = p.read_text()
    for old, new in changes:
        if source.count(old) != 1:
            raise ValueError(f'Expected one {old!r} in {p}')
        source = source.replace(old, new)
    p.write_text(source)


if action == 'trial':
    # Keep the game entry point for shots. This works with both revisions.
    if Path('src/ranges.odin').exists():
        parser.error('The trial is already installed')
    root_area = 'math.sqrt(g.area[c])'
    rate = 'ERODE*g.soft[c]*law.erodes*' + root_area + '*dt/run'
    edit('land.odin', [
        ('Region :: struct {', 'Region :: struct {\n\ttrial:    Range_Trial,'),
        ('\tfmt.printf("island:', '\trange_trial()\n\tfmt.printf("island:'),
        ('\treturn g\n}', '\tredistribute(g)\n\treturn g\n}'),
        (root_area, f'trial_incision({root_area}, g.area[c])'),
    ])
    edit('erosion.odin', [(rate, f'trial_incision({rate}, g.area[c])')])
    copyfile(here / 'ranges.odin', 'src/ranges.odin')
else:
    # Stop before worker startup, SDL and Metal. The selected island still
    # goes through the full gen_init and produces the normal --map.
    p = Path('src/main.odin')
    start, marker, _ = p.read_text().partition('// The other islands, nearest')
    if not marker:
        parser.error('Missing startup marker in src/main.odin')
    start = start.replace('import "core:sys/posix"', '').replace('import sdl "vendor:sdl3"', '')
    p.write_text(start.rstrip() + '''
    for island in archipelago do fmt.printfln("SITE %d %d %s %.0f", world_seed, island.id, KINDS[island.kind].name, island.size)
    if opt.map_path == "" do return
    alone = true
    gen_init(home)
    bind(home)
    assert(os.write_entire_file(fmt.tprintf("%s.f32", opt.map_path), slice.to_bytes(land.z[0])) == nil)
    assert(os.write_entire_file(fmt.tprintf("%s.lift", opt.map_path), slice.to_bytes(land.grid.uplift)) == nil)
    land_map(opt.map_path, opt.overlay)
}
''')
