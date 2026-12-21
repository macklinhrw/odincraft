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

forest_floor :: proc(blocks: []Mat, c: ^Columns, o: [3]i32, has_leaves := true, chunk_rain: ^[P*P]f32 = nil, pre_roof: ^[P*P]u8 = nil, has_lake := true) {
	if region.on_continent {
		tile_forest_floor(blocks, c, o)
		return
	}
	if pre_roof != nil {
		for z in 1..<P - 1 do for x in 1..<P - 1 {
			k := z*P + x
			n := u8(1)
			n += pre_roof[k - P - 1] + pre_roof[k - P] + pre_roof[k - P + 1]
			n += pre_roof[k - 1] + pre_roof[k] + pre_roof[k + 1]
			n += pre_roof[k + P - 1] + pre_roof[k + P] + pre_roof[k + P + 1]
			c.forest[k].roof = n
		}
	} else if has_leaves {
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

	// Precompute chunk warmth / dryness bounds to eliminate per-column climate checks where uniform.
	hints := Plant_Hints{no_slide = !has_slide}
	all_grid := true
	min_lz, max_lz := f32(1e9), f32(-1e9)
	min_rain := f32(1e9)
	for z in 1..<P - 1 {
		row_k := z*P
		for x in 1..<P - 1 {
			k := row_k + x
			f := c.forest[k]
			if f.height < SEA_SURFACE do continue
			if !f.has_grid {
				all_grid = false
				break
			}
			if f.land_z < min_lz do min_lz = f.land_z
			if f.land_z > max_lz do max_lz = f.land_z
			if chunk_rain != nil && chunk_rain[k] < min_rain do min_rain = chunk_rain[k]
		}
		if !all_grid do break
	}
	if all_grid && min_lz <= max_lz {
		min_w := warmth_from_z(max_lz)
		max_w := warmth_from_z(min_lz)
		hints.warm_always = min_w > 85.001
		hints.warm_never = max_w <= 79.0 - 1e-4
		hints.bamboo_cold0 = min_w >= 91.0 + 1e-4
		if chunk_rain != nil && min_rain < 1e8 {
			max_dry := 58.93*dryness_bio_from_z(min_lz)/max(min_rain, 1)
			hints.fern_dry1 = max_dry <= 0.25 - 1e-5
			hints.moss_dry1 = max_dry <= 0.34 - 1e-5
		}
	}

	plant_nc: [Plant_Kind]^Plant_Fbm_Cache
	moss_nc: ^Plant_Fbm_Cache
	p_buf: Point = ---
	has_rain := chunk_rain != nil

	for z in 1..<P - 1 {
		cz := o.z + i32(z)
		pz := f64(cz) + 0.5
		z06, z08 := 0.6*pz, 0.8*pz
		row_k := z*P
		for x in 1..<P - 1 {
			k := row_k + x
			f, m := &c.forest[k], c.mat[k]
			if c.hollow[k][1] >= c.top[k] && c.hollow[k][1] > c.hollow[k][0] do continue
			if f.height < SEA_SURFACE do continue
			cx := o.x + i32(x)
			px := f64(cx) + 0.5
			lc := land_cell(px, pz)
			water := c.water[k]
			rain := chunk_rain[k] if has_rain else 0
			no_ow := f.has_grid &&
				(f.slope > 0.2 || (!has_riv8 && f.slope > MARSH_FLAT)) &&
				(!has_lake || !in_slide(px, pz)) &&
				(!any_fan || land.mouth[lc] == 0)

			if kind, ok := plant_at_floor(cx, cz, px, pz, z06, z08, lc, m, f^, water, rain, has_rain, no_ow, &p_buf, &plant_nc, hints); ok && water - f.height <= GROUND_PLANTS[kind].wet {
				c.plant[k] = u8(kind) + 1
			}

			// Only where the surface may carry a mat, or where bark meets it.
			i := k + int(c.top[k] - o.y)*P*P
			if !moss_ground(m, f^) && !is(blocks[i], {.Bark}) do continue
			h_cell := land.hydro[lc]
			if water > f.height || h_cell.salt > 0.35 do continue
			wet: f32
			// MOSS[0]: Canopy [0.55, ANY, 0.4] (>0 iff roof >= 3), Dryness [-ANY, 0.34, 0.35], Exposure [-ANY, 0.45, 0.4]
			if f.roof >= 3 {
				exp_v := land.exposed[lc]
				if se := score({.Exposure, -ANY, 0.45, 0.4}, exp_v); se > 0 {
					sc := MOSS_CANOPY_SCORE[f.roof]
					sd: f32
					if hints.moss_dry1 {
						sd = 1
					} else {
						lz := f.land_z if f.has_grid else land_at(land.z[0], land.n, px, pz)
						rv := rain if has_rain else (land_at(land.rain, land.n >> 2, px, pz) if len(land.rain) > 0 else region.climate.rain)
						sd = score({.Dryness, -ANY, 0.34, 0.35}, 58.93*dryness_bio_from_z(lz)/max(rv, 1))
					}
					wet = (sc*sd)*se
				}
			}
			// MOSS[1]: Seep [0.5, ANY, 0.45], Exposure [-ANY, 0.5, 0.3]
			if wet < 1 && h_cell.seep > 0.05 {
				v := score({.Seep, 0.5, ANY, 0.45}, h_cell.seep)*score({.Exposure, -ANY, 0.5, 0.3}, land.exposed[lc])
				if v > wet do wet = v
			}
			// MOSS[2]: Saturation [0.76, ANY, 0.4], Salinity [-ANY, 0.1, 0.2]
			if wet < 1 && h_cell.saturation > 0.36 {
				v := score({.Saturation, 0.76, ANY, 0.4}, h_cell.saturation)*score({.Salinity, -ANY, 0.1, 0.2}, h_cell.salt)
				if v > wet do wet = v
			}
			if wet <= 0 do continue
			if moss_nc == nil do moss_nc = plant_fbm_cache_new(5)
			mat := clamp(0.68 + plant_fbm2_row(moss_nc, px, pz, z06, z08, 5, seed + 842), 0, 1)
			if f.decay > 0 do mat *= smoothstep(0, 30, f32(f.decay - 1))
			f.moss = u8(fast_round_f32(15*mat*wet))
		}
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

tile_forest_floor :: proc(blocks: []Mat, c: ^Columns, o: [3]i32) {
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
