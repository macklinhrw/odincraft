package main

import "core:math"

// Temporary, one per metre while a block volume is grown and meshed.
// Project the actual leaves before the cut, the renderer or edits can
// hide them. Retain the unrounded ground for the water-edge host.
Forest_Floor :: struct {
	height:    f32,
	slope:     f32,  // exact land_at(land.slope) from gen_columns, reused in gen_volume and forest_floor
	land_z:    f32,  // exact land_at(land.z[0]) from gen_columns, reused in gen_volume and forest_floor
	has_grid:  bool,
	community: u8,   // one plus the site, or zero on bare ground
	roof:      u8,   // one plus the number of the nine columns carrying leaves
	decay:     u8,   // downed timber only, one plus its percentage decayed
	moss:      u8,   // 0..15, the amount of moss on wood or exposed rock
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
// Scans layer-by-layer (y outer, k inner) so reads are strictly sequential in memory.
leaf_cover :: proc(blocks: []Mat, c: ^Columns, y_base: i32) {
	roof: [P*P]u8
	layers := len(blocks)/(P*P)
	min_top := c.top[0]
	for k in 1..<P*P do min_top = min(min_top, c.top[k])
	y_start := max(int(min_top - y_base + 3), 0)
	for y in y_start..<layers {
		row := blocks[y*P*P : (y + 1)*P*P]
		wy := i32(y) + y_base - 3
		for k in 0..<P*P {
			if roof[k] == 0 && wy >= c.top[k] {
				if m := row[k]; m != .Air && is(m, LEAVES) do roof[k] = 1
			}
		}
	}
	for z in 1..<P - 1 do for x in 1..<P - 1 {
		k := z*P + x
		n := u8(1)
		n += roof[k - P - 1] + roof[k - P] + roof[k - P + 1]
		n += roof[k - 1] + roof[k] + roof[k + 1]
		n += roof[k + P - 1] + roof[k + P] + roof[k + P + 1]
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

forest_floor :: proc(blocks: []Mat, c: ^Columns, o: [3]i32, has_leaves := true, chunk_rain: ^[P*P]f32 = nil) {
	if has_leaves {
		leaf_cover(blocks, c, o.y)
	} else {
		for z in 1..<P - 1 do for x in 1..<P - 1 do c.forest[z*P + x].roof = 1
	}

	x_min, z_min := f64(o.x) + 1.5, f64(o.z) + 1.5
	x_max, z_max := f64(o.x + P - 2) + 0.5, f64(o.z + P - 2) + 0.5
	has_slide := x_max > landslide.box[0] && x_min < landslide.box[2] && z_max > landslide.box[1] && z_min < landslide.box[3]
	has_riv8 := true
	if chunk_rivers.island == here && chunk_rivers.min_reach >= 8 &&
	   x_min >= chunk_rivers.x0 && x_max <= chunk_rivers.x1 &&
	   z_min >= chunk_rivers.z0 && z_max <= chunk_rivers.z1 {
		has_riv8 = len(chunk_rivers.cut_segs) > 0
	}
	any_fan := false
	{
		n := land.n
		half := region.size/2
		cx0 := clamp(int((x_min + half)/LAND_CELL), 0, n - 1)
		cx1 := clamp(int((x_max + half)/LAND_CELL), 0, n - 1)
		cz0 := clamp(int((z_min + half)/LAND_CELL), 0, n - 1)
		cz1 := clamp(int((z_max + half)/LAND_CELL), 0, n - 1)
		check_fan: for lz in cz0..=cz1 {
			row := lz*n
			for lx in cx0..=cx1 do if land.mouth[row + lx] != 0 {
				any_fan = true
				break check_fan
			}
		}
	}
	no_slide_or_fan := !has_slide && !any_fan

	plant_nc: [Plant_Kind][2]Noise_Cache
	plant_nc_init: bit_set[Plant_Kind]
	moss_nc: [2]Noise_Cache
	moss_nc_init := false

	for z in 1..<P - 1 do for x in 1..<P - 1 {
		k := z*P + x
		f, m := &c.forest[k], c.mat[k]
		if c.hollow[k][1] >= c.top[k] && c.hollow[k][1] > c.hollow[k][0] do continue
		if f.height < SEA_SURFACE do continue
		px, pz := f64(o.x) + f64(x) + 0.5, f64(o.z) + f64(z) + 0.5
		lc := land_cell(px, pz)
		p := Point{
			x      = px,
			z      = pz,
			cell   = 1,
			roof   = f.roof,
			land_c = lc,
			cached = {.Cell},
		}
		p.h, p.water = f.height, c.water[k]
		if f.has_grid {
			p.slope_val, p.land_z_val = f.slope, f.land_z
			p.cached += {.Slope, .Land_Z}
			if no_slide_or_fan && (f.slope > 0.2 || (!has_riv8 && f.slope > MARSH_FLAT)) {
				p.over_water_val = ANY
				p.cached += {.Over_Water}
			}
		}
		if chunk_rain != nil {
			p.rain_val = chunk_rain[k]
			p.cached += {.Rain}
		}
		com: Maybe(Community_Kind)
		if f.community != 0 do com = Community_Kind(f.community - 1)
		if kind, ok := plant_at(&p, m, com, nil, &plant_nc, &plant_nc_init); ok && p.water - p.h <= GROUND_PLANTS[kind].wet do c.plant[k] = u8(kind) + 1

		// Only where the surface may carry a mat, or where bark meets it.
		i := k + int(c.top[k] - o.y)*P*P
		if !moss_ground(m, f^) && !is(blocks[i], {.Bark}) do continue
		if p.water > p.h || land.hydro[lc].salt > 0.35 do continue
		wet: f32
		for windows in MOSS {
			v := host(windows, &p)
			if v > wet do wet = v
			if wet >= 1 do break
		}
		if wet <= 0 do continue
		if !moss_nc_init {
			noise_cache_init(&moss_nc[0])
			noise_cache_init(&moss_nc[1])
			moss_nc_init = true
		}
		mat := clamp(0.68 + fbm2_cached(&moss_nc, p.x, p.z, 5, 1, seed + 842), 0, 1)
		if f.decay > 0 do mat *= smoothstep(0, 30, f32(f.decay - 1))
		f.moss = u8(math.round(15*mat*wet))
	}
}

// Recreate the same square for a point inspection, including the
// neighbouring trees. This is a query, never part of the forming pass.
floor_at :: proc(x, z: f64) -> (site: Forest_Floor, blocked: bool) {
	wx, wz := i32(math.floor(x)) + region.origin.x, i32(math.floor(z)) + region.origin.y
	if island_at(f64(wx), f64(wz)) != here do return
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
