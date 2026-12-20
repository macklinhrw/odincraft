package main

import "core:math"

// Temporary, one per metre while a block volume is grown and meshed.
// Project the actual leaves before the cut, the renderer or edits can
// hide them. Retain the unrounded ground for the water-edge host.
Forest_Floor :: struct {
	height: f32,
	community: u8, // one plus the site, or zero on bare ground
	roof: u8,      // one plus the number of the nine columns carrying leaves
	decay: u8,     // downed timber only, one plus its percentage decayed
	moss: u8,      // 0..15, the amount of moss on wood or exposed rock
}

moss_ground :: #force_inline proc(m: Mat, site: Forest_Floor) -> bool {
	return MATERIALS[m].strength > 0 || is(m, RUBBLE) || m == .Peat || site.community == 1 + u8(Community_Kind.Bog) || site.community == 1 + u8(Community_Kind.Fen)
}

fallen_blocks :: proc(blocks: []Mat, t: Tree, o: [3]i32, c: ^Columns) {
	end := 0 if t.form == .Stump else t.height + 1
	for d in i32(0)..=end {
		if d == 1 do continue   // the break beyond the stump
		x, z := t.x - o.x + i32(t.fall.x)*d, t.z - o.z + i32(t.fall.y)*d
		y := (t.base if d == 0 else t.log_y) - o.y
		if x < 0 || x >= P || z < 0 || z >= P || y < 0 || y >= i32(len(blocks)/(P*P)) do continue
		k := z*P + x
		j := y*P*P + k
		if blocks[j] != .Air || c.top[k] != y + o.y || y == 0 || blocks[j - P*P] == .Air do continue
		blocks[j] = SPECIES[t.kind].bark
		c.forest[k].decay = 1 + u8(100*t.decay)
	}
}

// Cover on a 3 m square. A chunk already has the one extra column
// around it. A low bush occupies the floor and does not shade itself.
leaf_cover :: proc(blocks: []Mat, c: ^Columns, y_base: i32) {
	roof: [P*P]u8
	for k in 0..<P*P {
		for j := k + int(c.top[k] - y_base + 3)*P*P; j < len(blocks); j += P*P {
			if is(blocks[j], LEAVES) {
				roof[k] = 1
				break
			}
		}
	}
	for z in 1..<P - 1 do for x in 1..<P - 1 {
		k := z*P + x
		n := u8(1)
		for j in ([3]int{k - P, k, k + P}) do n += roof[j - 1] + roof[j] + roof[j + 1]
		c.forest[k].roof = n
	}
}

// Shade, shelter and a source of moisture. Seepage and persistent
// saturation can sustain moss in gaps. Keep salt and scoured beds clear.
MOSS := [?][]Window{
	{{.Canopy, 0.55, ANY, 0.4}, {.Dryness, -ANY, 0.34, 0.35}, {.Exposure, -ANY, 0.45, 0.4}},
	{{.Seep, 0.5, ANY, 0.45}, {.Exposure, -ANY, 0.5, 0.3}},
	{{.Saturation, 0.76, ANY, 0.4}, {.Salinity, -ANY, 0.1, 0.2}},
}

forest_floor :: proc(blocks: []Mat, c: ^Columns, o: [3]i32) {
	leaf_cover(blocks, c, o.y)
	for z in 1..<P - 1 do for x in 1..<P - 1 {
		k := z*P + x
		f, m := &c.forest[k], c.mat[k]
		if c.hollow[k][1] >= c.top[k] && c.hollow[k][1] > c.hollow[k][0] do continue
		if f.height < SEA_SURFACE do continue
		if m == .Snow || m == .Glacier_Ice || m == .Alkali_Flat || m == .Mudflat do continue
		p := Point{x = f64(o.x) + f64(x) + 0.5, z = f64(o.z) + f64(z) + 0.5, cell = 1, roof = f.roof}
		p.h, p.water = f.height, c.water[k]
		com: Maybe(Community_Kind)
		if f.community != 0 do com = Community_Kind(f.community - 1)
		if kind, ok := plant_at(&p, m, com); ok && p.water - p.h <= GROUND_PLANTS[kind].wet do c.plant[k] = u8(kind) + 1

		// Only where the surface may carry a mat, or where bark meets it.
		i := k + int(c.top[k] - o.y)*P*P
		if !moss_ground(m, f^) && !is(blocks[i], {.Bark}) do continue
		if p.water > p.h || FIELDS[.Salinity].at(&p) > 0.35 do continue
		wet: f32
		for windows in MOSS do wet = max(wet, host(windows, &p))
		if wet <= 0 do continue
		hx, hz := hash_pos(p.x, p.z)
		mat := clamp(0.68 + fbm(hx, hz, 5, 1, 2, hash_seed() + 842), 0, 1)
		if f.decay > 0 do mat *= smoothstep(0, 30, f32(f.decay - 1))
		f.moss = u8(math.round(15*mat*wet))
	}
}

// Recreate the same square for a point inspection, including the
// neighbouring trees. This is a query, never part of the forming pass.
floor_at :: proc(x, z: f64) -> (site: Forest_Floor, blocked: bool) {
	wx, wz := i32(math.floor(x)) + region.origin.x, i32(math.floor(z)) + region.origin.y
	if !region.on_continent && island_at(f64(wx), f64(wz)) != here do return
	if here == nil do return
	bound(here)
	cx, cz := wx >> CHUNK_SHIFT, wz >> CHUNK_SHIFT
	c := new(Columns, context.temp_allocator)
	gen_columns(0, cx, cz, c)
	blocks, base, _ := gen_volume(cx, cz, c, max(i32), min(i32))
	defer delete(blocks)
	k := 1 + wx - cx*CHUNK + (1 + wz - cz*CHUNK)*P
	i := int(k + (c.top[k] - base)*P*P)
	blocked = blocks[i] != .Air || blocks[i - P*P] == .Air
	if c.plant[k] > 0 && GROUND_PLANTS[Plant_Kind(c.plant[k] - 1)].tall && i + P*P < len(blocks) && blocks[i + P*P] != .Air do blocked = true
	return c.forest[k], blocked
}
