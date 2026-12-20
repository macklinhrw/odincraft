package main

import "core:math"
import "core:math/linalg"

// Distant 3D continental terrain, biomes, province geology, major rivers, lakes and cloud caps
// (Milestone 2). Everything outside a formed island's region reads the 1,048 km formed `Continent_World`
// through smooth Steffen interpolation plus band-limited world-space micro-relief (ADR 0001).
// All query procedures here are pure read-only and thread-safe once `continent_form()` has run.

// Centre of `continent_world` (known-world km {0, 0}) in game-world metres.
continent_centre_world :: #force_inline proc() -> [2]f64 {
	return world_of({0, 0})
}

// North-west corner of `continent_world` (u=0, v=0 of `lifted`) in game-world metres.
continent_corner_world :: #force_inline proc() -> [2]f64 {
	half_km := f32(CONTINENT_SIDE/2000.0)
	return world_of({-half_km, -half_km})
}

// Minimum distance in metres from (wx, wz) to any island region in `formed` (0 inside one).
@(private="file")
island_apron :: proc(wx, wz: f64) -> f64 {
	best := f64(1e12)
	for &f in formed {
		d := off_island(&f, wx, wz)
		if d < best do best = d
	}
	return best
}

// Check the 3x3 macro cells around known-world km (e, s) for a continental lake surface.
// Testing smooth interpolated terrain `h < ll` against this level produces smooth curved lake
// shorelines down to fine LODs instead of 512 m grid stairsteps.
@(private="file")
lake_level_near :: #force_inline proc(e, s: f32) -> (level: f32, found: bool) {
	w := &continent_world
	n := w.n
	step_km := f32(CONTINENT_SIDE/1000.0)/f32(n)
	half_km := f32(CONTINENT_SIDE/2000.0)
	ix := clamp(int((e + half_km)/step_km), 0, n - 1)
	iy := clamp(int((s + half_km)/step_km), 0, n - 1)
	level = NO_LAKE
	#no_bounds_check for dy in -1..=1 {
		ny := clamp(iy + dy, 0, n - 1)
		row := ny*n
		for dx in -1..=1 {
			nx := clamp(ix + dx, 0, n - 1)
			if ll := w.lake[row + nx]; ll > NO_LAKE*0.5 && ll > level {
				level = ll
				found = true
			}
		}
	}
	return
}

// Band-limited world-space micro-relief below the 512 m macro cell size, fading smoothly to 0
// by `cell >= 512` so distant terrain matches the average of nearer terrain (ADR 0001).
@(private="file")
far_relief :: proc(wx, wz, cell: f64, h, slope: f32, prov: Province_Kind) -> f32 {
	if h <= 0 || cell >= f64(CONTINENT_CELL) do return 0
	b1 := band(380, cell)
	b2 := band(140, cell)
	b3 := band(48, cell)
	if b1 <= 0 && b2 <= 0 && b3 <= 0 do return 0
	shore := smoothstep(0, 22, h)
	rough := f32(1.35) if (prov == .Fold_Belt || prov == .Granite_Batholith || prov == .Volcanic_Arc || prov == .Craton_Shield) else f32(1.0)
	amp := (1.8 + 26.0*clamp(slope, 0, 0.75))*rough*shore
	n := f32(0)
	if b1 > 0 {
		v := fbm(wx, wz, 380, cell, 2, world_seed + 6101)
		n += 0.58*b1*v
	}
	if b2 > 0 {
		v := fbm(wx, wz, 140, cell, 2, world_seed + 6102)
		r := (1 - abs(v))*2 - 1   // crisp spur-and-gully ridgelines on slopes
		n += 0.28*b2*math.lerp(v, r, smoothstep(0.15, 0.50, slope))
	}
	if b3 > 0 {
		n += 0.14*b3*fbm(wx, wz, 48, cell, 2, world_seed + 6103)
	}
	return amp*n
}

// Smooth continental ground height at game-world metres (wx, wz) for a given cell size.
// Blends seamlessly into SEA_BED around formed offshore island squares so no square rim wall forms.
far_ground :: proc(wx, wz, cell: f64) -> f32 {
	if !continent_world.ready do return SEA_BED
	at := known_point(wx, wz)
	half_km := f32(CONTINENT_SIDE/2000.0)
	if !(abs(at.x) < half_km && abs(at.y) < half_km) do return SEA_BED
	w := &continent_world
	h := continent_cubic(w.h, at.x, at.y)
	step_km := f32(CONTINENT_SIDE/1000.0)/f32(w.n)
	ix := clamp(int((at.x + half_km)/step_km), 0, w.n - 1)
	iy := clamp(int((at.y + half_km)/step_km), 0, w.n - 1)
	mc := iy*w.n + ix
	ll, near_lake := lake_level_near(at.x, at.y)
	if !near_lake || h > ll + 4.0 {
		if h > 0 && cell < f64(CONTINENT_CELL) {
			sl := continent_bilerp(w.slope, at.x, at.y)
			h += far_relief(wx, wz, cell, h, sl, w.province[mc])
		}
	} else if h < ll {
		h = min(h, ll - 1.5)
	}
	// Smooth offshore apron around formed island squares (whose edges sit at SEA_BED = -200 m).
	APRON :: 2000.0
	if d := island_apron(wx, wz); d < APRON {
		h = math.lerp(f32(SEA_BED), h, smoothstep(0, APRON, f32(d)))
	}
	return h
}

// Choose biome-matched canopy species and crown height (metres) for a continental column at
// cell >= 8 m. Near by (8..32 m) individual crowns and gaps show; from afar (>= 64 m) coherent
// multi-kilometre ecological forest stands vary smoothly by noise, elevation and moisture
// instead of per-cell confetti (ADR 0001).
@(private="file")
far_canopy :: proc(wx, wz, cell: f64, biome: Biome_Kind, rain, temp, slope: f32, stand_n, species_n: f32, r: u32) -> (leaf: Mat, height: i32, has: bool) {
	u := f32(r & 0xFFFF)/65536.0
	sp_fine := f32((r >> 16) & 0xFF)/256.0
	ht := f32((r >> 24) & 0xFF)/256.0
	steep_fade := 1.0 - smoothstep(0.38, 0.54, slope)
	if steep_fade <= 0.05 do return .Air, 0, false

	// Blend smoothly across LOD levels (8 -> 64 m) from fine individual-crown grain to coherent
	// multi-km ecological stands, keeping subtle edge feathering so stand edges read organically
	// and adjacent LOD rings match seamlessly with zero visible ring line.
	fine_w := clamp(1.0 - (f32(math.log2(cell)) - 3.0)/3.0, 0, 1)
	sp := clamp(0.5 + 0.44*species_n + (sp_fine - 0.5)*(0.26 + 0.44*fine_w), 0, 0.999)
	cover_test := 0.5 + 0.42*stand_n + (u - 0.5)*(0.22 + 0.60*fine_w)

	cover := f32(0)
	h_lo, h_hi := f32(10), f32(18)
	#partial switch biome {
	case .Subalpine_Boreal:
		cover = 0.74*steep_fade*smoothstep(0.5, 4.0, temp + 2.0)
		h_lo, h_hi = 9, 15
		leaf = .Pine_Needles if sp < 0.62 else .Camellia_Leaves if sp < 0.84 else .Birch_Leaves
	case .Cool_Temperate:
		cover = 0.82*steep_fade
		h_lo, h_hi = 12, 20
		leaf = .Pine_Needles if sp < 0.28 else .Alder_Leaves if sp < 0.56 else .Shii_Leaves if sp < 0.80 else .Birch_Leaves
	case .Temperate_Rainforest:
		cover = 0.92*steep_fade
		h_lo, h_hi = 16, 26
		leaf = .Leaves if sp < 0.38 else .Camellia_Leaves if sp < 0.64 else .Pine_Needles if sp < 0.84 else .Alder_Leaves
	case .Warm_Temperate:
		cover = 0.86*steep_fade
		h_lo, h_hi = 13, 22
		leaf = .Leaves if sp < 0.34 else .Shii_Leaves if sp < 0.64 else .Hisakaki_Leaves if sp < 0.82 else .Pine_Needles
	case .Subtropical_Forest:
		cover = 0.88*steep_fade
		h_lo, h_hi = 14, 24
		leaf = .Leaves if sp < 0.42 else .Shii_Leaves if sp < 0.74 else .Scrub_Leaves if sp < 0.90 else .Camellia_Leaves
	case .Dry_Woodland_Steppe:
		cover = (0.12 + 0.28*smoothstep(450, 1050, rain))*steep_fade
		h_lo, h_hi = 6, 12
		leaf = .Pine_Needles if sp < 0.50 else .Scrub_Leaves if sp < 0.82 else .Hisakaki_Leaves
	case .Wetland_Alluvial:
		cover = 0.42*steep_fade
		h_lo, h_hi = 10, 18
		leaf = .Alder_Leaves if sp < 0.56 else .Leaves if sp < 0.84 else .Birch_Leaves
	case:
		return .Air, 0, false
	}
	if cover_test >= cover do return .Air, 0, false
	avg_h := math.lerp(h_lo, h_hi, math.lerp(0.5, ht, fine_w))
	return leaf, i32(math.round(avg_h)), true
}

// Fill one column of `Columns` from the formed continental world at game-world metres (wx, wz).
// Returns the smooth pre-rounded ground height (metres) for chunk hillside normal shading.
far_column :: proc(wx, wz, cell: f64, level: i32, c: ^Columns, k: i32) -> f32 {
	w := &continent_world
	at := known_point(wx, wz)
	half_km := f32(CONTINENT_SIDE/2000.0)
	if !w.ready || !(abs(at.x) < half_km && abs(at.y) < half_km) {
		c.water[k], c.mat[k], c.floor[k], c.top[k], c.ground[k] = SEA_SURFACE, .Sand, .Sand, SEA_BED, SEA_BED
		return SEA_BED
	}

	// Fast O(1) ocean early-out for coarse cells well below sea level (avoids climate/rock/fbm on ocean).
	h := continent_cubic(w.h, at.x, at.y)
	ll, near_lake := lake_level_near(at.x, at.y)
	if cell > COARSE && !near_lake && h < -40.0 {
		c.water[k], c.mat[k], c.floor[k] = SEA_SURFACE, .Sand, .Sand
		c.top[k] = min(i32(math.round(h)), SEA_LEVEL - 1)
		c.ground[k] = c.top[k]
		return h
	}

	s := continent_ground_km(at.x, at.y)
	h = s.h
	lake_level := ll if near_lake else NO_LAKE
	river_width := s.river_width
	river_flow := s.river_flow

	// At coarse LOD levels (cell >= 1024 m) covering multiple 512 m macro cells, check covered
	// subcells so continental lakes and major river valleys stay open under their water ribbons.
	if cell >= f64(CONTINENT_CELL*2) {
		n := w.n
		step_km := f32(CONTINENT_SIDE/1000.0)/f32(n)
		half_cell_km := f32(cell/2000.0)
		x0 := clamp(int((at.x - half_cell_km + half_km)/step_km), 0, n - 1)
		x1 := clamp(int((at.x + half_cell_km + half_km)/step_km), 0, n - 1)
		y0 := clamp(int((at.y - half_cell_km + half_km)/step_km), 0, n - 1)
		y1 := clamp(int((at.y + half_cell_km + half_km)/step_km), 0, n - 1)
		lake_hits, total_hits := 0, 0
		best_lake_level := f32(NO_LAKE)
		best_lake_bed := f32(1e9)
		best_river_flow := river_flow
		best_river_h := h
		#no_bounds_check for gy in y0..=y1 {
			row := gy*n
			for gx in x0..=x1 {
				mc := row + gx
				total_hits += 1
				if ml := w.lake[mc]; ml > NO_LAKE*0.5 && ml > w.h[mc] {
					lake_hits += 1
					if ml > best_lake_level do best_lake_level = ml
					if w.h[mc] < best_lake_bed do best_lake_bed = w.h[mc]
				}
				if w.flow[mc] > best_river_flow && w.area[mc] >= 12 && w.h[mc] > 0 && w.lake[mc] <= NO_LAKE*0.5 {
					best_river_flow = w.flow[mc]
					best_river_h = w.h[mc]
				}
			}
		}
		if lake_hits*2 >= max(total_hits, 1) && best_lake_level > NO_LAKE*0.5 {
			lake_level = best_lake_level
			h = min(h, best_lake_bed)
		} else if best_river_flow >= 35.0 && !(lake_level > NO_LAKE*0.5 && h < lake_level) {
			river_flow = best_river_flow
			river_width = continent_river_width(river_flow)
			h = min(h, best_river_h)
		}
	}

	// Smooth curved lake shoreline: inside the 3x3 macro lake neighborhood, `h < lake_level`
	// uses the smooth Steffen elevation to cut natural curved coves and headlands.
	is_lake := lake_level > NO_LAKE*0.5 && h < lake_level
	if !is_lake && h > 0 && cell < f64(CONTINENT_CELL) {
		river_damp := 1.0 - smoothstep(18, 45, river_width)
		lake_damp := smoothstep(0, 12, h - lake_level) if lake_level > NO_LAKE*0.5 else f32(1)
		h += far_relief(wx, wz, cell, h, s.slope, s.province)*river_damp*lake_damp
	}

	// Smooth offshore apron around formed island squares.
	APRON :: 2000.0
	if d := island_apron(wx, wz); d < APRON {
		h = math.lerp(f32(SEA_BED), h, smoothstep(0, APRON, f32(d)))
		if h < SEA_SURFACE do is_lake = false
	}

	// 1. Open ocean and submerged continental shelves.
	if !is_lake && h < SEA_SURFACE {
		c.water[k] = SEA_SURFACE
		c.top[k] = min(i32(math.round(h)), SEA_LEVEL - 1)
		c.ground[k] = c.top[k]
		m := Mat.Black_Sand if s.province == .Volcanic_Arc || s.province == .Flood_Basalt else Mat.Sand
		c.mat[k], c.floor[k] = m, m
		return h
	}

	// 2. Continental lakes: keep column bed strictly under the GPU lake sheet.
	if is_lake {
		bed := min(h, lake_level - clamp(lake_level - h, 2.0, 16.0))
		c.water[k] = lake_level
		c.still[k] = true
		c.top[k] = i32(math.round(bed))
		c.ground[k] = c.top[k]
		c.mat[k], c.floor[k] = .Silt, .Silt
		return bed
	}

	// 3. Major continental river troughs: depress the valley bottom below the river ribbon
	// without painting 512 m dark silt/gravel squares across surrounding green floodplains.
	in_river := river_width >= 25.0
	if in_river {
		depth := clamp(4.0 + 0.06*river_width, 4.5, 9.0)
		h = max(h - depth, SEA_SURFACE)
	}

	// 4. Continental land: province rock, seasonal/alpine snowline, scree, biome floor & coherent stands.
	rock: Mat
	if cell >= 256 {
		// Fast O(1) world-rocks table lookup using precomputed macro province for coarse horizon cells.
		si := world_rocks.story_index[s.province]
		lvl := rock_level(cell)
		idx := clamp(int(h - 0.5 - STACK_LO), 0, STACK_LEN - 1)
		rock = Mat.Granite if s.province == .Granite_Batholith else world_rocks.tables[si][lvl][idx]
	} else {
		rock = rock_at_world(wx, wz, f64(h) - 0.5, cell)
	}
	c.under[k] = {body = rock, roof = 1e9}
	scree := MATERIALS[rock].loose if MATERIALS[rock].loose != .Air else rock

	// Coherent multi-kilometre stand and landscape variation (always evaluated at cell-clamped octaves).
	var_n := fbm(wx, wz, 14_000, cell, 2, world_seed + 6120)
	stand_n := fbm(wx, wz, 6_500, cell, 3, world_seed + 6122)
	species_n := fbm(wx, wz, 4_200, cell, 3, world_seed + 6123)
	fine_n := fbm(wx, wz, 1_800, cell, 2, world_seed + 6121)
	steep := s.slope + 0.06*max(fine_n, 0)*smoothstep(0.15, 0.55, s.slope)

	// Physically grounded alpine snowline: exposes dark craggy rock ridges/arêtes cutting through
	// high snowfields so peaks show sculptural 3D alpine structure.
	snow_temp := s.temp - 0.12*max(s.swing - 10, 0) + 1.0*var_n
	snow_here := s.biome == .Glacier_Snow || snow_temp < 1.3
	snow_ridge := steep > 0.21 || (steep > 0.14 && fine_n > 0.15)

	m: Mat
	allow_trees := false
	switch {
	case snow_here && !snow_ridge:
		m = .Snow
	case snow_here && snow_ridge:
		m = rock if steep > 0.19 else scree
	case steep > 0.36 || (steep > 0.27 && h > 1100):
		m = rock
	case steep > 0.25 && (s.temp < 7.5 || s.rain < 950 || h > 850):
		m = scree
	case s.biome == .Alpine_Tundra:
		m = .Snow if (snow_temp < 2.0 && steep < 0.18 && fine_n > 0.25) else rock if steep > 0.22 else scree if (steep > 0.13 || stand_n < 0.05) else .Susuki if fine_n > -0.10 else .Dune
	case s.biome == .Coast_Beach || (h < 5.5 && s.inland < 1.0 && steep < 0.12):
		sand := Mat.Black_Sand if s.province == .Volcanic_Arc || s.province == .Flood_Basalt else Mat.Sand
		m = sand if h < 2.6 else .Dune
	case s.biome == .Arid_Desert:
		m = .Red_Sandstone_Scree if (s.province == .Sedimentary_Basin && var_n > 0.1) else scree if steep > 0.20 else .Sand if stand_n > 0.25 else .Dune if stand_n > -0.25 else scree
	case s.biome == .Dry_Woodland_Steppe:
		m = scree if steep > 0.24 else .Dune if (stand_n > -0.15 && s.rain < 880) else .Susuki if fine_n > -0.20 else .Dune
		allow_trees = true
	case s.biome == .Wetland_Alluvial:
		m = .Grass if stand_n > -0.25 else .Susuki
		allow_trees = !in_river
	case s.biome == .Subalpine_Boreal:
		m = scree if steep > 0.26 else .Susuki if stand_n > 0.15 else .Grass if stand_n > -0.20 else .Litter
		allow_trees = true
	case s.biome == .Cool_Temperate:
		m = .Grass if stand_n > 0.05 else .Susuki if stand_n > -0.25 else .Litter
		allow_trees = true
	case s.biome == .Temperate_Rainforest:
		m = .Grass if stand_n > -0.20 else .Litter
		allow_trees = true
	case s.biome == .Subtropical_Forest:
		m = .Grass if stand_n > -0.20 else .Litter
		allow_trees = true
	case: // .Warm_Temperate
		m = .Grass if stand_n > -0.15 else .Susuki if stand_n > -0.35 else .Litter
		allow_trees = true
	}

	top := i32(math.round(h))
	c.water[k] = h if in_river else NO_WATER
	c.top[k] = top
	c.ground[k] = top
	c.mat[k] = m
	c.floor[k] = m

	// Biome-matched forest canopy for far column levels (s >= 8 m), world-coordinate hashed.
	if allow_trees && !in_river && cell >= 8 {
		r := hash(i32(math.floor(wx/cell)), i32(math.floor(wz/cell)), world_seed + 6160 + u32(level))
		if leaf, canopy_h, ok := far_canopy(wx, wz, cell, s.biome, s.rain, s.temp, steep, stand_n, species_n, r); ok {
			// Smooth canopy thickness transition across LOD levels prevents any ring step.
			fine_w := clamp(1.0 - (f32(math.log2(cell)) - 3.0)/3.0, 0, 1)
			lift := i32(math.round(math.lerp(f32(10), f32(canopy_h), fine_w)))
			c.top[k] = top + lift
			c.mat[k] = leaf
		}
	}
	return h
}

// ---- GPU Continental Water Surface (Major Rivers & Lakes) -----------------------------------

@(private="file")
ribbon_pair :: proc(out: ^[dynamic][4]f32, bridge: bool, left, right: [4]f32) {
	if bridge && len(out) > 0 {
		append(out, out[len(out) - 1], left)
	}
	append(out, left, right)
}

// Build a single GPU triangle-strip vertex buffer ([4]f32 relative to continent_centre_world())
// covering all continental lakes (`w = 2 + depth`) and major rivers (`width >= 26 m`).
// Matches `vs_river` / `fs_water` in shaders.metal.
continent_ribbon_build :: proc() -> [dynamic][4]f32 {
	out := make([dynamic][4]f32, 0, 32768)
	w := &continent_world
	if !w.ready do return out

	n := w.n
	cell := w.cell
	half_side := f32(CONTINENT_SIDE/2.0)
	cell_pos :: #force_inline proc(gx, gy: int, cell, half_side: f32) -> [2]f32 {
		return {(f32(gx) + 0.5)*cell - half_side, (f32(gy) + 0.5)*cell - half_side}
	}

	// 1. Continental lakes: row-merged quads subdivided to <= 4,096 m for round-world curvature.
	// Shore-bordering edges extend outward by ~0.95 cell under the smooth Steffen shoreline terrain,
	// so depth testing clips the flat lake sheet to a crisp curved natural shoreline.
	MAX_LAKE_RUN :: 8   // 8 * 512 m = 4,096 m (Earth-curve sagitta <= 0.28 m)
	PAD := cell*0.95
	for gy in 0..<n {
		row := gy*n
		gx := 0
		for gx < n {
			c := row + gx
			ll := w.lake[c]
			if ll <= NO_LAKE*0.5 || ll <= w.h[c] {
				gx += 1
				continue
			}
			gx0 := gx
			top_shore := gy == 0 || w.lake[(gy - 1)*n + gx0] <= NO_LAKE*0.5
			bot_shore := gy + 1 >= n || w.lake[(gy + 1)*n + gx0] <= NO_LAKE*0.5
			depth_sum := f32(0)
			for gx < n && gx - gx0 < MAX_LAKE_RUN {
				mc := row + gx
				ml := w.lake[mc]
				if ml <= NO_LAKE*0.5 || ml <= w.h[mc] || abs(ml - ll) > 0.25 do break
				ts := gy == 0 || w.lake[(gy - 1)*n + gx] <= NO_LAKE*0.5
				bs := gy + 1 >= n || w.lake[(gy + 1)*n + gx] <= NO_LAKE*0.5
				if ts != top_shore || bs != bot_shore do break
				depth_sum += clamp(ml - w.h[mc], 1.0, 45.0)
				gx += 1
			}
			mean_depth := depth_sum/f32(gx - gx0)
			pad_l := PAD if gx0 == 0 || w.lake[row + gx0 - 1] <= NO_LAKE*0.5 else 0
			pad_r := PAD if gx >= n || w.lake[row + gx] <= NO_LAKE*0.5 else 0
			pad_t := PAD if top_shore else 0
			pad_b := PAD if bot_shore else 0

			x0 := f32(gx0)*cell - half_side - pad_l
			x1 := f32(gx)*cell - half_side + pad_r
			z0 := f32(gy)*cell - half_side - pad_t
			z1 := f32(gy + 1)*cell - half_side + pad_b
			ww := 2.0 + mean_depth
			ribbon_pair(&out, true, {x0, ll, z0, ww}, {x0, ll, z1, ww})
			ribbon_pair(&out, false, {x1, ll, z0, ww}, {x1, ll, z1, ww})
		}
	}

	// 2. Major continental rivers (width >= ~26 m -> flow >= 20 m³/s).
	// Trace each reach from headwater or confluence to the next confluence, lake or sea,
	// apply three passes of Chaikin smoothing, and emit a smooth deep-water ribbon strip.
	RIVER_MIN_FLOW :: f32(20.0)
	N := n*n
	is_riv := make([]bool, N)
	in_deg := make([]u8, N)
	defer { delete(is_riv); delete(in_deg) }

	for c in 0..<N {
		if w.area[c] >= 16.0 && w.flow[c] >= RIVER_MIN_FLOW && w.h[c] > 0 && w.lake[c] <= NO_LAKE*0.5 {
			is_riv[c] = true
		}
	}
	for c in 0..<N do if is_riv[c] {
		if r := w.next[c]; r >= 0 && is_riv[r] {
			if in_deg[r] < 255 do in_deg[r] += 1
		}
	}

	Node :: struct { p: [2]f32, y, half, depth: f32 }
	raw := make([dynamic]Node, 0, 256)
	smooth := make([dynamic]Node, 0, 1024)
	tmp := make([dynamic]Node, 0, 1024)
	defer { delete(raw); delete(smooth); delete(tmp) }

	for start in 0..<N {
		if !is_riv[start] do continue
		if in_deg[start] == 1 do continue

		clear(&raw)
		cur := i32(start)
		steps := 0
		for cur >= 0 && steps < 4096 {
			c := int(cur)
			p := cell_pos(c%n, c/n, cell, half_side)
			rw := continent_river_width(max(w.flow[c], RIVER_MIN_FLOW))
			half := max(0.80*rw, 32.0)
			depth := clamp(2.0 + 0.04*rw, 2.0, 6.0)
			y := max(w.h[c], SEA_SURFACE)
			if w.lake[c] > NO_LAKE*0.5 && w.lake[c] > w.h[c] do y = w.lake[c]
			append(&raw, Node{p, y, half, depth})

			r := w.next[c]
			if r < 0 do break
			rc := int(r)
			if !is_riv[rc] {
				ep := cell_pos(rc%n, rc/n, cell, half_side)
				ey := SEA_SURFACE if w.h[rc] <= 0 else w.lake[rc] if w.lake[rc] > NO_LAKE*0.5 else max(w.h[rc], SEA_SURFACE)
				append(&raw, Node{ep, min(y, ey), half*1.2, depth})
				break
			}
			if in_deg[rc] >= 2 {
				ep := cell_pos(rc%n, rc/n, cell, half_side)
				ew := max(0.80*continent_river_width(max(w.flow[rc], RIVER_MIN_FLOW)), 32.0)
				append(&raw, Node{ep, min(y, max(w.h[rc], SEA_SURFACE)), ew, depth})
				break
			}
			cur = r
			steps += 1
		}
		if len(raw) < 2 do continue

		// Two passes of Chaikin corner-cutting smooth the 512 m cell path while staying inside the carved trough.
		clear(&smooth)
		append(&smooth, ..raw[:])
		for _ in 0..<2 {
			clear(&tmp)
			append(&tmp, smooth[0])
			for i in 0..<len(smooth) - 1 {
				a, b := smooth[i], smooth[i + 1]
				for t in ([2]f32{0.25, 0.75}) {
					append(&tmp, Node{math.lerp(a.p, b.p, t), math.lerp(a.y, b.y, t), math.lerp(a.half, b.half, t), math.lerp(a.depth, b.depth, t)})
				}
			}
			append(&tmp, smooth[len(smooth) - 1])
			clear(&smooth)
			append(&smooth, ..tmp[:])
		}

		// Emit triangle strip along smoothed centerline with monotonic downstream elevation.
		// Using deep-water encoding `w = 2 + depth` renders clear reflective river blue without pale grey washout.
		prev_y := smooth[0].y
		for i in 0..<len(smooth) {
			a := smooth[max(i - 1, 0)].p
			b := smooth[min(i + 1, len(smooth) - 1)].p
			dir := linalg.normalize0(b - a)
			if dir == {} do dir = {1, 0}
			side := [2]f32{-dir.y, dir.x}*smooth[i].half
			sample_h := continent_cubic(w.h, smooth[i].p.x/1000.0, smooth[i].p.y/1000.0)
			y := min(prev_y, max(min(smooth[i].y, sample_h), SEA_SURFACE))
			prev_y = y
			surf := y + 2.8 if y > SEA_SURFACE + 0.5 else SEA_SURFACE + 0.02
			ww := 2.0 + smooth[i].depth
			lp := smooth[i].p - side
			rp := smooth[i].p + side
			ribbon_pair(&out, i == 0, {lp.x, surf, lp.y, ww}, {rp.x, surf, rp.y, ww})
		}
	}
	return out
}

// Downsample `continent_world.lifted` (2048x2048) 2x2 into a 1024x1024 f16 grid for the GPU
// continental orographic cloud-cap texture (R16_FLOAT, 2 MB).
continent_lifted_grid :: proc() -> (n: int, data: []f16) {
	w := &continent_world
	if !w.ready || len(w.lifted) == 0 do return 0, nil
	n = w.n / 2
	data = make([]f16, n*n)
	wn := w.n
	#no_bounds_check for y in 0..<n {
		y2 := y*2
		row0, row1 := y2*wn, (y2 + 1)*wn
		dst := y*n
		for x in 0..<n {
			x2 := x*2
			avg := 0.25*(w.lifted[row0 + x2] + w.lifted[row0 + x2 + 1] + w.lifted[row1 + x2] + w.lifted[row1 + x2 + 1])
			data[dst + x] = f16(avg)
		}
	}
	return
}
