from pathlib import Path
p=Path('src/main.odin')
s=p.read_text().split('// The other islands, nearest')[0]
s=s.replace('import "core:sys/posix"','').replace('import sdl "vendor:sdl3"','')
s+='''
    for island in archipelago do fmt.printfln("SITE %d %d %s %.0f", world_seed, island.id, KINDS[island.kind].name, island.size)
    if opt.map_path == "" do return
    alone = true
    gen_init(home)
    bind(home)
    assert(os.write_entire_file(fmt.tprintf("%s.f32", opt.map_path), slice.to_bytes(land.z[0])) == nil)
    assert(os.write_entire_file(fmt.tprintf("%s.lift", opt.map_path), slice.to_bytes(land.grid.uplift)) == nil)
    land_map(opt.map_path, opt.overlay)
}
'''
p.write_text(s)
