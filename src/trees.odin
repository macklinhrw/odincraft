package main

import "base:intrinsics"
import "core:math"
import "core:mem"
import "core:simd"
import "core:slice"

// Trees: species, stands with ages and storm gaps, which trees stand in a rectangle (trees_in), and
// the grower that turns one into blocks (grow). See docs/foundations/vegetation.md and
// docs/interesting-world/notes/real-vegetation.md.

Tree :: struct {
	x, z:   i32,   // block the trunk stands on
	base:   i32,   // elevation of the ground there
	height: i32,   // to the crown's top, over the base; of a fallen trunk, its length
	radius: i32,   // of the crown
	kind:   Tree_Kind,
	form:   Tree_Form,
	opened: f32,      // years since the gap opened, for a stem in a gap
	decay:  f32,      // share of the downed wood's life spent, before it returns to litter
	log_y:  i32,      // a supported log may have settled below its stump
	fall:   [2]f32,   // a fallen trunk: the way it lies from its stump
	open:   [2]f32,   // how far the crown's middle stands off the trunk, toward the light and downwind, metres
	wind:   [2]f32,   // downwind, times how open the tree's place is to the wind
}
// Its place in the stand. Only canopy trees and the trees between them are drawn far off; small
// trees under the canopy, standing dead trunks and fallen ones are drawn only near by.
Tree_Form :: enum u8 { Canopy, Between, Under, Dead, Fallen, Stump }

TREE_GRID   :: 3     // at most one tree stands in a square of this many metres
TREE_REACH  :: 6     // the farthest a crown reaches from its trunk
CROWNS_MEET :: 0.75 // a crown's radius is at most this share of the spacing, so neighbours' crowns interlock
FALLEN     :: 8    // the longest fallen trunk, and its stump

// How storms age the woods (foundations/vegetation.md, D3 and D6). The land's grid is cut into
// stands round middles `across` metres apart, the reach of each drawn from the seed, and each has
// the years since a typhoon last threw its canopy, drawn from the seed with the storms coming more
// often to ground open to the wind: young stands gather on windward slopes and crests, old ones in
// sheltered valleys. Ground a slide laid bare is as old as the slide. A young stand is many thin
// trees close together; as it ages the trees grow and the fastest shade out their neighbours, until
// the canopy trees stand `spacing[1]` apart with smaller trees between and beneath them, and gaps
// open where one or a group was thrown, with the trunks lying the way the wind blew.
// The figures are from interesting-world/notes/real-vegetation.md, "Stands".
Stand_Rule :: struct {
	across:   f64,      // metres between the middles of neighbouring stands
	interval: [2]f32,   // mean years between storms that throw a stand's canopy, on sheltered ground and on ground fully exposed
	spacing:  [2]f32,   // metres between canopy trees in a stand just thrown and in an old one
	grows:    f32,      // years for a stand's trees to grow most of the way to their full height
	thins:    f32,      // years for its canopy to thin most of the way to the old spacing
	gaps:     f32,      // share of an old stand's ground in gaps, each where a tree or a group fell
	gap:      [2]f32,   // radius of a gap, metres
	refill:   f32,      // years a gap stays open before its young growth closes it
	between:  f32,      // share of the places between the canopy trees where a smaller tree stands
	snags:    f32,      // share of an old stand's canopy trees standing dead, as broken stubs
	young:    f32,      // share of the places in a gap where young growth has come up
	fallen:   f32,      // mean share of woody canopy trees in a gap left as fallen wood, before the ground limits their length
}
STANDS := Stand_Rule{across = 140, interval = {2000, 40}, spacing = {3.5, 7.5}, grows = 40, thins = 150, gaps = 0.2, gap = {4, 11}, refill = 50, between = 0.25, snags = 0.015, young = 0.2, fallen = 0.1}

// The land's cell a tree or a far cell reads its stand and community from: its own, with the
// edges dithered over 24 m by the hash `r`, so that two stands or communities mix along their edge.
dithered :: #force_inline proc(x, z: f64, r: u32) -> int {
	return land_cell(x + f64(r & 0xFF)/10.6 - 12, z + f64((r >> 8) & 0xFF)/10.6 - 12)
}

// Which stand a point of the land's grid lies in, and its age: the stand whose middle is nearest
// for its reach, read a little way off by noise so the edges wander. A slide's ground is as old as
// the slide.
stand_draw :: proc(x, z: f64, c: int) -> f32 {
	ox := f64(region.origin.x) if region.on_continent else 0
	oz := f64(region.origin.y) if region.on_continent else 0
	hs := hash_seed()
	wx, wz := x + ox, z + oz
	wx, wz = wx + 30*f64(fbm(wx, wz, 80, LAND_CELL, 2, hs + 622)), wz + 30*f64(fbm(wx, wz, 80, LAND_CELL, 2, hs + 623))
	D := STANDS.across
	best, age := f64(1e9), f32(0)
	half := region.size/2
	for j in i32(math.floor(wz/D)) - 2..=i32(math.floor(wz/D)) + 2 do for i in i32(math.floor(wx/D)) - 2..=i32(math.floor(wx/D)) + 2 {
		r := hash(i, j, hs + 620)
		mx, mz := (f64(i) + f64(r & 0xFF)/256)*D, (f64(j) + f64((r >> 8) & 0xFF)/256)*D
		if d := math.hypot(wx - mx, wz - mz)/(0.4 + 1.2*f64(r >> 24)/255); d < best {
			lx, lz := mx - ox, mz - oz
			wind: f32
			if region.on_continent && (abs(lx) >= half || abs(lz) >= half) {
				wind = land.exposed[c]
			} else {
				mc := land_cell(lx, lz)
				wind = land.exposed[mc if !land.grid.sea[mc] else c]
			}
			best, age = d, -math.lerp(STANDS.interval[0], STANDS.interval[1], wind)*math.ln(max(hash01(i, j, hs + 621), 1e-4))
		}
	}
	if abs(land.slid[c]) > 0.5 && landslide.feature < len(region.features) do age = min(age, region.features[landslide.feature].age)
	return age
}

Stand_Tile :: struct {
	mx, mz, w: f64,
	ln_val:    f32,
	pre_age:   f32,
	is_sea:    bool,
}

Stand_Table :: struct {
	i0, j0, w, h: i32,
	tiles:        []Stand_Tile,
}

stand_table_make :: proc() -> (st: Stand_Table) {
	D := STANDS.across
	half := region.size/2 + 35
	i0, _ := fast_floor_i32(-half/D)
	i1, _ := fast_floor_i32(half/D)
	st.i0, st.j0 = i0 - 2, i0 - 2
	st.w = (i1 + 2) - st.i0 + 1
	st.h = st.w
	st.tiles = make([]Stand_Tile, int(st.w*st.h), context.temp_allocator)
	for j in st.j0..<st.j0 + st.h {
		row := int(j - st.j0)*int(st.w)
		for i in st.i0..<st.i0 + st.w {
			r := hash(i, j, seed + 620)
			mx, mz := (f64(i) + f64(r & 0xFF)/256)*D, (f64(j) + f64((r >> 8) & 0xFF)/256)*D
			w := 0.4 + 1.2*f64(r >> 24)/255
			ln_val := math.ln(max(hash01(i, j, seed + 621), 1e-4))
			mc := land_cell(mx, mz)
			is_sea := land.grid.sea[mc]
			pre_age := -math.lerp(STANDS.interval[0], STANDS.interval[1], land.exposed[mc])*ln_val
			st.tiles[row + int(i - st.i0)] = {mx = mx, mz = mz, w = w, ln_val = ln_val, pre_age = pre_age, is_sea = is_sea}
		}
	}
	return
}

stand_draw_fast :: proc(st: ^Stand_Table, x, z: f64, c: int, nc: ^[2][2]Noise_Cache = nil) -> f32 {
	wx := fbm2_cached(&nc[0], x, z, 80, LAND_CELL, seed + 622) if nc != nil else fbm(x, z, 80, LAND_CELL, 2, seed + 622)
	wz := fbm2_cached(&nc[1], x, z, 80, LAND_CELL, seed + 623) if nc != nil else fbm(x, z, 80, LAND_CELL, 2, seed + 623)
	x, z := x + 30*f64(wx), z + 30*f64(wz)
	D := STANDS.across
	cx0, _ := fast_floor_i32(x/D)
	cz0, _ := fast_floor_i32(z/D)
	if cx0 - 2 < st.i0 || cx0 + 2 >= st.i0 + st.w || cz0 - 2 < st.j0 || cz0 + 2 >= st.j0 + st.h {
		return stand_draw(x - 30*f64(wx), z - 30*f64(wz), c)
	}
	tw := int(st.w)
	ci, cj := int(cx0 - st.i0), int(cz0 - st.j0)
	// Seed an exact upper bound from the centre tile so ~22 of 25 tiles skip math.hypot
	// while still visiting all 25 in exact (j, i) order for bit-for-bit tie fidelity.
	c0 := st.tiles[cj*tw + ci]
	prune := math.hypot(x - c0.mx, z - c0.mz)/c0.w
	best := f64(1e9)
	best_idx := -1
	for j in cj - 2..=cj + 2 {
		row := j*tw
		for i in ci - 2..=ci + 2 {
			idx := row + i
			t := st.tiles[idx]
			dx, dz := x - t.mx, z - t.mz
			bw := prune*t.w
			if dx*dx + dz*dz > bw*bw*(1 + 1e-12) do continue
			if d := math.hypot(dx, dz)/t.w; d < best {
				best, prune, best_idx = d, d, idx
			}
		}
	}
	age := f32(0)
	if best_idx >= 0 {
		t := st.tiles[best_idx]
		age = t.pre_age if !t.is_sea else -math.lerp(STANDS.interval[0], STANDS.interval[1], land.exposed[c])*t.ln_val
	}
	if abs(land.slid[c]) > 0.5 do age = min(age, region.features[landslide.feature].age)
	return age
}

// What a stand of an age grows: metres between its canopy trees, the share of their full height
// they have reached, and how far it is from new to old, 0 to 1.
stand :: #force_inline proc(age: f32) -> (spacing, tall, old: f32) {
	old = 1 - math.exp(-age/STANDS.thins)
	return math.lerp(STANDS.spacing[0], STANDS.spacing[1], old), 0.35 + 0.65*(1 - math.exp(-age/STANDS.grows)), old
}

// The gap a point lies in, if any: one may open in each 24 m square, the likelier the older the
// stand, so that gaps take `gaps` of an old stand's ground and a young one has none. It is where
// a canopy tree or a group fell the way the storm blew, `ago` years since.
GAP_TILE :: 24
gap_check :: proc(x, z: f64, old, stand_age: f32) -> (inside: bool, ago: f32, bi, bj: i32) {
	if old <= 0 do return
	a, b := STANDS.gap[0], STANDS.gap[1]
	chance := old*old*STANDS.gaps*GAP_TILE*GAP_TILE/(math.PI*(a*a + a*b + b*b)/3)
	gx, _ := fast_floor_i32(x/GAP_TILE)
	gz, _ := fast_floor_i32(z/GAP_TILE)
	for j in gz - 1..=gz + 1 do for i in gx - 1..=gx + 1 {
		r := hash(i, j, seed + 630)
		if f32(r & 0xFF)/256 >= chance do continue
		mx, mz := (f64(i) + f64((r >> 8) & 0xFF)/256)*GAP_TILE, (f64(j) + f64((r >> 16) & 0xFF)/256)*GAP_TILE
		dx, dz := x - mx, z - mz
		rad := f64(math.lerp(a, b, f32(r >> 24)/255))
		if dx*dx + dz*dz < rad*rad {
			// A later storm can reopen the gap, and a slide or a younger
			// stand erases evidence of any older opening.
			age := STANDS.refill*hash01(i, j, seed + 632)
			if age >= stand_age || inside && age >= ago do continue
			inside, ago, bi, bj = true, age, i, j
		}
	}
	return
}

Gap_Tile_Cached :: struct {
	u, age: f32,
	mx, mz: f64,
	rad2:   f64,
}

GAP_TABLE_MAX :: 4096
Gap_Table :: struct {
	i0, j0, w, h: i32,
	denom:        f32,
	active:       bool,
	tiles:        []Gap_Tile_Cached,
}

gap_table_make :: proc(x0, z0, x1, z1: f64) -> (gt: Gap_Table) {
	a, b := STANDS.gap[0], STANDS.gap[1]
	gt.denom = math.PI*(a*a + a*b + b*b)/3
	gx0, _ := fast_floor_i32(x0/GAP_TILE)
	gx1, _ := fast_floor_i32(x1/GAP_TILE)
	gz0, _ := fast_floor_i32(z0/GAP_TILE)
	gz1, _ := fast_floor_i32(z1/GAP_TILE)
	gt.i0, gt.j0 = gx0 - 1, gz0 - 1
	gt.w = (gx1 + 1) - gt.i0 + 1
	gt.h = (gz1 + 1) - gt.j0 + 1
	total := int(gt.w)*int(gt.h)
	if gt.w <= 0 || gt.h <= 0 || total > GAP_TABLE_MAX do return
	gt_raw, _ := mem.alloc_bytes_non_zeroed(total*size_of(Gap_Tile_Cached), align_of(Gap_Tile_Cached), context.temp_allocator)
	gt.tiles = slice.from_ptr((^Gap_Tile_Cached)(raw_data(gt_raw)), total)
	max_chance := STANDS.gaps*GAP_TILE*GAP_TILE/gt.denom
	for j in gt.j0..<gt.j0 + gt.h {
		row := int(j - gt.j0)*int(gt.w)
		for i in gt.i0..<gt.i0 + gt.w {
			r := hash(i, j, seed + 630)
			u := f32(r & 0xFF)/256
			if u >= max_chance {
				gt.tiles[row + int(i - gt.i0)] = {u = u}
				continue
			}
			mx := (f64(i) + f64((r >> 8) & 0xFF)/256)*GAP_TILE
			mz := (f64(j) + f64((r >> 16) & 0xFF)/256)*GAP_TILE
			rad := f64(math.lerp(a, b, f32(r >> 24)/255))
			gt.tiles[row + int(i - gt.i0)] = {
				u    = u,
				age  = STANDS.refill*hash01(i, j, seed + 632),
				mx   = mx,
				mz   = mz,
				rad2 = rad*rad,
			}
		}
	}
	gt.active = true
	return
}

gap_check_table :: #force_inline proc(gt: ^Gap_Table, x, z: f64, old, stand_age: f32) -> (inside: bool, ago: f32, bi, bj: i32) {
	if old <= 0 do return
	if !gt.active do return gap_check(x, z, old, stand_age)
	gx, _ := fast_floor_i32(x/GAP_TILE)
	gz, _ := fast_floor_i32(z/GAP_TILE)
	if gx - 1 < gt.i0 || gx + 1 >= gt.i0 + gt.w || gz - 1 < gt.j0 || gz + 1 >= gt.j0 + gt.h {
		return gap_check(x, z, old, stand_age)
	}
	chance := old*old*STANDS.gaps*GAP_TILE*GAP_TILE/gt.denom
	tw := int(gt.w)
	ci, cj := int(gx - gt.i0), int(gz - gt.j0)
	for dj in -1..=1 {
		row := (cj + dj)*tw
		for di in -1..=1 {
			t := gt.tiles[row + ci + di]
			if t.u >= chance do continue
			dx, dz := x - t.mx, z - t.mz
			if dx*dx + dz*dz < t.rad2 {
				if t.age >= stand_age || inside && t.age >= ago do continue
				inside, ago, bi, bj = true, t.age, gx + i32(di), gz + i32(dj)
			}
		}
	}
	return
}

gap_fall :: #force_inline proc(bi, bj: i32) -> [2]f32 {
	bearing := math.to_radians(f32(region.shape.swell)) + 1.2*(hash01(bi, bj, seed + 631) - 0.5)   // downwind, give or take 35°
	return {-math.sin(bearing), math.cos(bearing)}
}

gap_at :: proc(x, z: f64, old, stand_age: f32) -> (inside: bool, fall: [2]f32, ago: f32) {
	hx, hz := hash_pos(x, z)
	hs := hash_seed()
	a, b := STANDS.gap[0], STANDS.gap[1]
	chance := old*old*STANDS.gaps*GAP_TILE*GAP_TILE/(math.PI*(a*a + a*b + b*b)/3)
	gx, gz := i32(math.floor(hx/GAP_TILE)), i32(math.floor(hz/GAP_TILE))
	for j in gz - 1..=gz + 1 do for i in gx - 1..=gx + 1 {
		r := hash(i, j, hs + 630)
		if f32(r & 0xFF)/256 >= chance do continue
		mx, mz := (f64(i) + f64((r >> 8) & 0xFF)/256)*GAP_TILE, (f64(j) + f64((r >> 16) & 0xFF)/256)*GAP_TILE
		if math.hypot(hx - mx, hz - mz) < f64(math.lerp(a, b, f32(r >> 24)/255)) {
			// A later storm can reopen the gap, and a slide or a younger
			// stand erases evidence of any older opening.
			age := STANDS.refill*hash01(i, j, hs + 632)
			if age >= stand_age || inside && age >= ago do continue
			bearing := math.to_radians(f32(region.shape.swell)) + 1.2*(hash01(i, j, hs + 631) - 0.5)   // downwind, give or take 35°
			inside, fall, ago = true, {-math.sin(bearing), math.cos(bearing)}, age
		}
	}
	return
}

// The share of a community's ground its crowns cover at a canopy spacing, which is how much of the
// far canopy is leaf.
cover :: #force_inline proc(k: Community_Kind, c: int, spacing: f32) -> f32 {
	r := min(wood_at(k, c).radius, CROWNS_MEET*spacing) + 0.5
	return min(COMMUNITIES[k].density*math.PI*r*r/(spacing*spacing)*(1 + 0.5*STANDS.between), 1)
}

// The share of the community's trees each species has, picked by a number in 0..1.
pick_species :: #force_inline proc(k: Community_Kind, c: int, u: f32) -> Tree_Kind {
	u := u
	last: Tree_Kind
	for share, s in wood_at(k, c).trees do if share > 0 {
		last = s
		u -= share
		if u < 0 do return s
	}
	return last   // rounding at the top of the last non-empty share
}

// 16-slot direct-mapped cache of 4x4 horizontal cubic polynomials for scattered land_at queries inside trees_in.
Cubic_Patch :: struct {
	iu, iw:         i32,
	c0, c1, c2, c3: F4,
}
Cubic_Patch_Cache :: struct {
	slots: [16]Cubic_Patch,
}

cubic_patch_init :: #force_inline proc "contextless" (cc: ^Cubic_Patch_Cache) {
	for &s in cc.slots do s.iu = min(i32)
}

cubic_patch_sample :: #force_inline proc(cc: ^Cubic_Patch_Cache, v: []f32, n: int, x, z: f64) -> f32 {
	cubic_slope :: #force_inline proc "contextless" (a, b: f32) -> f32 {
		if a*b <= 0 do return 0
		return math.sign(a)*min(abs(a), abs(b), 0.25*abs(a + b))*2
	}
	cubic_slope_4 :: #force_inline proc "contextless" (a, b: F4) -> F4 {
		pos := simd.lanes_gt(a*b, F4(0))
		m := simd.min(simd.min(abs4(a), abs4(b)), F4(0.25)*abs4(a + b))
		signed_m := transmute(F4)(transmute(U4)m | (transmute(U4)a & U4(0x80000000)))
		return simd.select(pos, signed_m*F4(2), F4(0))
	}
	d := region.size/f64(n)
	half := region.size/2
	u, w := (x + half)/d - 0.5, (z + half)/d - 0.5
	iu32, fu := fast_floor_i32(u)
	iw32, fw := fast_floor_i32(w)
	tu, tw := f32(u - fu), f32(w - fw)
	idx := (u32(iu32) & 3) | ((u32(iw32) & 3) << 2)
	s := &cc.slots[idx]
	if s.iu != iu32 || s.iw != iw32 {
		iu, iw := int(iu32), int(iw32)
		col0 := clamp(iu - 1, 0, n - 1)
		col1 := clamp(iu, 0, n - 1)
		col2 := clamp(iu + 1, 0, n - 1)
		col3 := clamp(iu + 2, 0, n - 1)
		r0 := clamp(iw - 1, 0, n - 1)*n
		r1 := clamp(iw, 0, n - 1)*n
		r2 := clamp(iw + 1, 0, n - 1)*n
		r3 := clamp(iw + 2, 0, n - 1)*n
		p0 := F4{v[r0 + col0], v[r1 + col0], v[r2 + col0], v[r3 + col0]}
		p1 := F4{v[r0 + col1], v[r1 + col1], v[r2 + col1], v[r3 + col1]}
		p2 := F4{v[r0 + col2], v[r1 + col2], v[r2 + col2], v[r3 + col2]}
		p3 := F4{v[r0 + col3], v[r1 + col3], v[r2 + col3], v[r3 + col3]}
		s0, s1, s2 := p1 - p0, p2 - p1, p3 - p2
		m1, m2 := cubic_slope_4(s0, s1), cubic_slope_4(s1, s2)
		s.iu, s.iw = iu32, iw32
		s.c0 = p1
		s.c1 = m1
		s.c2 = ((F4(3)*s1) - (F4(2)*m1)) - m2
		s.c3 = (m1 + m2) - (F4(2)*s1)
	}
	tu4 := F4(tu)
	rows := simd.to_array(s.c0 + tu4*(s.c1 + tu4*(s.c2 + tu4*s.c3)))
	s0, s1, s2 := rows[1] - rows[0], rows[2] - rows[1], rows[3] - rows[2]
	m1, m2 := cubic_slope(s0, s1), cubic_slope(s1, s2)
	return rows[1] + tw*(m1 + tw*(3*s1 - 2*m1 - m2 + tw*(m1 + m2 - 2*s1)))
}

// Every tree whose trunk stands in a rectangle of blocks, and `near`, the small, dead and fallen as
// well, with the fallen whose trunks reach into it. The same tree is found whichever chunk or level
// of detail asks. Each 3 m square holds a candidate with a vigour; of the candidates whose crowns
// would meet at the stand's spacing, the most vigorous takes the canopy (after Deussen et al.
// 1998). One shaded only from beyond half that reach may stand between the canopy trees, smaller;
// one shaded from nearer is beneath them, a small tree or a bush if anything. In a gap the canopy
// trees lie fallen or stand dead and the rest is young growth.
trees_in :: proc(x0, z0, x1, z1: i32, out: ^[dynamic]Tree, near := false, col: ^Columns = nil, col_x0: i32 = 0, col_z0: i32 = 0, max_form: Tree_Form = .Stump) {
	floor_div :: #force_inline proc(a, b: i32) -> i32 { return (a - a %% b)/b }
	m := i32(FALLEN) if near else 0

	// Skip the whole rectangle if every overlapping land cell (including ±12 m dither) is open sea.
	{
		n := land.n
		half := region.size/2
		cx0 := clamp(int((f64(x0 - m) - 12 + half)/LAND_CELL), 0, n - 1)
		cx1 := clamp(int((f64(x1 + m) + 13 + half)/LAND_CELL), 0, n - 1)
		cz0 := clamp(int((f64(z0 - m) - 12 + half)/LAND_CELL), 0, n - 1)
		cz1 := clamp(int((f64(z1 + m) + 13 + half)/LAND_CELL), 0, n - 1)
		any_land := false
		check_land: for lz in cz0..=cz1 {
			row := lz*n
			for lx in cx0..=cx1 do if land.community[row + lx] != 255 {
				any_land = true
				break check_land
			}
		}
		if !any_land do return
	}

	// Check once whether any hollow overlaps the search rectangle (including fallen_span probes).
	pad_m := f64(m + (FALLEN + 2 if near else 1))
	rx0, rz0 := f64(x0) - pad_m, f64(z0) - pad_m
	rx1, rz1 := f64(x1) + pad_m, f64(z1) + pad_m
	has_hollows := false
	for h in hollows {
		if rx1 >= f64(h.x0) && rx0 < f64(h.x0 + h.w) && rz1 >= f64(h.z0) && rz0 < f64(h.z0 + h.w) {
			has_hollows = true
			break
		}
	}

	has_slide := rx1 > landslide.box[0] && rx0 < landslide.box[2] && rz1 > landslide.box[1] && rz0 < landslide.box[3]
	has_lake := false
	has_slid_debris := false
	if has_slide {
		n := land.n
		half := region.size/2
		six0 := clamp(int(math.floor((rx0 + half)/LAND_CELL - 0.5)) - 1, 0, n - 1)
		six1 := clamp(int(math.floor((rx1 + half)/LAND_CELL - 0.5)) + 2, 0, n - 1)
		siz0 := clamp(int(math.floor((rz0 + half)/LAND_CELL - 0.5)) - 1, 0, n - 1)
		siz1 := clamp(int(math.floor((rz1 + half)/LAND_CELL - 0.5)) + 2, 0, n - 1)
		for iz in siz0..=siz1 {
			row := iz*n
			for ix in six0..=six1 {
				idx := row + ix
				if land.lake[idx] > 0 do has_lake = true
				if land.slid[idx] != 0 do has_slid_debris = true
			}
		}
	}

	no_trails := true
	if len(trails.segments) > 0 && len(trails.fast_off) > 0 {
		rim := region.size/2
		if rx1 >= -rim && rz1 >= -rim {
			tbx0 := clamp(int(max(rx0 + rim, 0))/BUCKET, 0, rivers.side - 1)
			tbx1 := clamp(int(max(rx1 + rim, 0))/BUCKET, 0, rivers.side - 1)
			tbz0 := clamp(int(max(rz0 + rim, 0))/BUCKET, 0, rivers.side - 1)
			tbz1 := clamp(int(max(rz1 + rim, 0))/BUCKET, 0, rivers.side - 1)
			fx0, fz0, fx1, fz1 := f32(rx0) - 2.6, f32(rz0) - 2.6, f32(rx1) + 2.6, f32(rz1) + 2.6
			entries := raw_data(trails.fast_entries)
			offs := raw_data(trails.fast_off)
			check_trails: for bz in tbz0..=tbz1 do for bx in tbx0..=tbx1 {
				bidx := bz*rivers.side + bx
				for ei in offs[bidx]..<offs[bidx + 1] {
					e := entries[ei]
					if fx1 >= e.min_x && fx0 <= e.max_x && fz1 >= e.min_z && fz0 <= e.max_z {
						no_trails = false
						break check_trails
					}
				}
			}
		}
	}

	ground_ready := false
	prev_cull: Rock_Cull
	prev_riv: Chunk_Rivers
	fold_nc: [2]Noise_Cache = ---
	cover_nc: [2]Noise_Cache = ---
	hill_nc: [3]Noise_Cache = ---
	ledge_nc: Ledge_Cache = ---
	vary_nc: [2][2]Noise_Cache = ---
	vary_nc_init := false
	z_patch: Cubic_Patch_Cache = ---
	slope_patch: Cubic_Patch_Cache = ---
	tree_hints: Ground_Hints
	no_fans := false
	simple_surf := false

	init_ground := proc(
		rx0, rz0, rx1, rz1: f64,
		has_lake, has_slid_debris, no_trails: bool,
		prev_cull: ^Rock_Cull, prev_riv: ^Chunk_Rivers,
		fold_nc, cover_nc: ^[2]Noise_Cache, hill_nc: ^[3]Noise_Cache,
		ledge_nc: ^Ledge_Cache, z_patch, slope_patch: ^Cubic_Patch_Cache,
		tree_hints: ^Ground_Hints, no_fans, simple_surf: ^bool,
	) {
		n := land.n
		half := region.size/2
		ix0 := clamp(int(math.floor((rx0 + half)/LAND_CELL - 0.5)), 0, n - 1)
		ix1 := clamp(int(math.floor((rx1 + half)/LAND_CELL - 0.5)) + 1, 0, n - 1)
		iz0 := clamp(int(math.floor((rz0 + half)/LAND_CELL - 0.5)), 0, n - 1)
		iz1 := clamp(int(math.floor((rz1 + half)/LAND_CELL - 0.5)) + 1, 0, n - 1)
		any_surf := false
		any_fan := false
		any_marsh := false
		max_lz := land.z[0][iz0*n + ix0]
		for iz in iz0..=iz1 {
			row := iz*n
			for ix in ix0..=ix1 {
				idx := row + ix
				if land.z[0][idx] > max_lz do max_lz = land.z[0][idx]
				if land.surf[idx] > 0 do any_surf = true
				if land.mouth[idx] != 0 do any_fan = true
				cv := land.community[idx]
				if cv != 255 && Community_Kind(cv) in POOL_COMMUNITIES do any_marsh = true
			}
		}
		no_fans^ = !any_fan
		has_pillars := false
		for pl in pillars {
			reach := f64(pl.r*pl.long*2 + 8)
			if rx1 >= pl.at.x - reach && rx0 <= pl.at.x + reach && rz1 >= pl.at.y - reach && rz0 <= pl.at.y + reach {
				has_pillars = true
				break
			}
		}
		prev_cull^ = rock_cull_begin(rx0, rz0, rx1, rz1, 1)
		prev_riv^ = chunk_rivers_begin(rx0, rz0, rx1, rz1, 1, max_lz + 75)
		noise_cache_init(&fold_nc[0]); noise_cache_init(&fold_nc[1])
		if rocks.cover != nil { noise_cache_init(&cover_nc[0]); noise_cache_init(&cover_nc[1]) }
		noise_cache_init(&hill_nc[0]); noise_cache_init(&hill_nc[1]); noise_cache_init(&hill_nc[2])
		ledge_cache_init(ledge_nc)
		cubic_patch_init(z_patch)
		cubic_patch_init(slope_patch)
		simple_surf^ = !any_surf && !any_fan && !has_lake && !has_slid_debris && no_trails
		tree_hints^ = {
			no_surf    = !any_surf,
			no_slide   = !has_lake && !has_slid_debris,
			no_lake    = !has_lake,
			no_pillars = !has_pillars,
			no_fans    = !any_fan,
			no_marsh   = !any_marsh,
			no_trails  = no_trails,
			fold_nc    = fold_nc,
			cover_nc   = cover_nc if rocks.cover != nil else nil,
			hill_nc    = hill_nc,
			ledge_nc   = ledge_nc,
		}
	}
	defer if ground_ready {
		chunk_rivers_end(prev_riv)
		rock_cull_end(prev_cull)
	}

	gt := gap_table_make(f64(x0 - m) - 9, f64(z0 - m) - 9, f64(x1 + m) + 9, f64(z1 + m) + 9)

	swell_rad := math.to_radians(f32(region.shape.swell))
	wind_dir := [2]f32{-math.sin(swell_rad), math.cos(swell_rad)}
	canopy_only := !near && max_form == .Canopy

	gx_lo, gx_hi := floor_div(x0 - m, TREE_GRID), floor_div(x1 + m, TREE_GRID)
	gz_lo, gz_hi := floor_div(z0 - m, TREE_GRID), floor_div(z1 + m, TREE_GRID)

	// Precompute candidate grid vigours (4 bytes/cell -> 16/cache line for SIMD scans) and
	// metadata ({x, z, r}, only touched on active cells or vigorous hits) in 2 non-zeroed arrays.
	// PAD = 3 covers all neighbours within two_reach <= 8.40 < 10 (dj/di == ±4 has min dist 10).
	Tree_Grid_Meta :: struct { x, z: i32, r: u32 }
	MAX_K :: 2
	PAD   :: 3
	gw, gh := int(gx_hi - gx_lo + 1 + 2*PAD), int(gz_hi - gz_lo + 1 + 2*PAD)
	use_grid := gw*gh <= 65536
	grid_v: []u32
	grid_m: []Tree_Grid_Meta
	if use_grid {
		tot := gw*gh
		gv_raw, _ := mem.alloc_bytes_non_zeroed(tot*size_of(u32), align_of(u32), context.temp_allocator)
		gm_raw, _ := mem.alloc_bytes_non_zeroed(tot*size_of(Tree_Grid_Meta), align_of(Tree_Grid_Meta), context.temp_allocator)
		grid_v = slice.from_ptr((^u32)(raw_data(gv_raw)), tot)
		grid_m = slice.from_ptr((^Tree_Grid_Meta)(raw_data(gm_raw)), tot)
		s140, s141 := seed + 140, seed + 141
		for j in 0..<gh {
			gz := gz_lo - PAD + i32(j)
			gz3 := gz*TREE_GRID
			row := j*gw
			for i in 0..<gw {
				gx := gx_lo - PAD + i32(i)
				r := hash(gx, gz, s140)
				idx := row + i
				grid_v[idx] = hash(gx, gz, s141) >> 8
				grid_m[idx] = {gx*TREE_GRID + i32(r % TREE_GRID), gz3 + i32((r >> 4) % TREE_GRID), r}
			}
		}
	}

	// 4-slot ring cache for stand(age) so dithered stand-boundary hops avoid repeated math.exp.
	stand_age := [4]f32{-1, -1, -1, -1}
	stand_sp, stand_tl, stand_ol: [4]f32
	stand_next := 0

	for gz in gz_lo..=gz_hi {
		row_base := int(gz - gz_lo + PAD)*gw
		for gx in gx_lo..=gx_hi {
			r, v_bits: u32
			x, z: i32
			if use_grid {
				cidx := row_base + int(gx - gx_lo + PAD)
				v_bits = grid_v[cidx]
				gm := grid_m[cidx]
				x, z, r = gm.x, gm.z, gm.r
			} else {
				r = hash(gx, gz, seed + 140)
				v_bits = hash(gx, gz, seed + 141) >> 8
				x, z = gx*TREE_GRID + i32(r % TREE_GRID), gz*TREE_GRID + i32((r >> 4) % TREE_GRID)
			}
			inside := x >= x0 && x <= x1 && z >= z0 && z <= z1
			if !inside && (x < x0 - m || x > x1 + m || z < z0 - m || z > z1 + m) do continue
			fx, fz := f64(x) + 0.5, f64(z) + 0.5
			cell := dithered(fx, fz, r >> 8)
			raw_com := land.community[cell]
			if raw_com == 255 do continue
			com := Community_Kind(raw_com)
			c := COMMUNITIES[com]
			u := hash(gx, gz, seed + 142)
			du := f32((u >> 10) & 0xFF)/255
			if du >= (c.density if !near else max(c.density, c.bushes)) do continue

			age := land.age[cell]
			spacing, tall, old: f32
			if age == stand_age[0] {
				spacing, tall, old = stand_sp[0], stand_tl[0], stand_ol[0]
			} else if age == stand_age[1] {
				spacing, tall, old = stand_sp[1], stand_tl[1], stand_ol[1]
			} else if age == stand_age[2] {
				spacing, tall, old = stand_sp[2], stand_tl[2], stand_ol[2]
			} else if age == stand_age[3] {
				spacing, tall, old = stand_sp[3], stand_tl[3], stand_ol[3]
			} else {
				spacing, tall, old = stand(age)
				stand_age[stand_next] = age
				stand_sp[stand_next], stand_tl[stand_next], stand_ol[stand_next] = spacing, tall, old
				stand_next = (stand_next + 1) & 3
			}
			reach := 0.56*spacing
			reach2 := reach*reach
			k := i32(1) if reach <= 3.0 else (i32(2) if reach <= 6.0 else fast_ceil_f32(reach/TREE_GRID))
			u_mod := f32(u%1000)/1000

			gap := false
			ago := f32(0)
			gi, gj: i32
			form: Tree_Form
			young := false
			years_free := f32(0)

			if canopy_only {
				if u_mod < old*STANDS.snags do continue
				// A canopy tree requires shade == 0 (no stronger neighbour within reach) and !gap.
				shaded := false
				if use_grid && k <= MAX_K {
					ci, cj := int(gx - gx_lo + PAD), int(gz - gz_lo + PAD)
					// Check inner 3x3 first for fast early rejection (~80% of shaded trees hit here).
					inner: for dj in -1..=1 {
						nb_row := (cj + dj)*gw + ci
						for di in -1..=1 {
							idx := nb_row + di
							if grid_v[idx] > v_bits {
								gm := grid_m[idx]
								dx, dz := f32(gm.x - x), f32(gm.z - z)
								if dx*dx + dz*dz < reach2 { shaded = true; break inner }
							}
						}
					}
					// For k == 2, corners (±2, ±2) have min dist^2 = 4^2 + 4^2 = 32 > reach2 (max 17.64), so check only the 12 edge cells.
					if !shaded && k == 2 {
						outer_edge: {
							for dj in ([2]int{-2, 2}) {
								nb_row := (cj + dj)*gw + ci
								for di in -1..=1 {
									idx := nb_row + di
									if grid_v[idx] > v_bits {
										gm := grid_m[idx]
										dx, dz := f32(gm.x - x), f32(gm.z - z)
										if dx*dx + dz*dz < reach2 { shaded = true; break outer_edge }
									}
								}
							}
							for dj in -1..=1 {
								nb_row := (cj + dj)*gw + ci
								for di in ([2]int{-2, 2}) {
									idx := nb_row + di
									if grid_v[idx] > v_bits {
										gm := grid_m[idx]
										dx, dz := f32(gm.x - x), f32(gm.z - z)
										if dx*dx + dz*dz < reach2 { shaded = true; break outer_edge }
									}
								}
							}
						}
					}
				} else {
					fallback_c: for j in gz - k..=gz + k do for i in gx - k..=gx + k do if (hash(i, j, seed + 141) >> 8) > v_bits {
						q := hash(i, j, seed + 140)
						dx, dz := f32(i*TREE_GRID + i32(q % TREE_GRID) - x), f32(j*TREE_GRID + i32((q >> 4) % TREE_GRID) - z)
						if dx*dx + dz*dz < reach2 { shaded = true; break fallback_c }
					}
				}
				if shaded do continue
				if in_gap, _, _, _ := gap_check_table(&gt, fx, fz, old, age); in_gap do continue
				form = .Canopy
			} else {
				gap, ago, gi, gj = gap_check_table(&gt, fx, fz, old, age)
				if !inside && !gap do continue   // from beyond the rectangle only a fallen trunk reaches into it
				if !inside {
					survival := 2*STANDS.fallen*(1 - ago/STANDS.refill)
					if u_mod >= survival do continue
				}
				shade := f32(0)
				stop_on_any := gap || !inside || (!near && u_mod >= STANDS.between)
				if use_grid && k <= MAX_K {
					ci, cj := int(gx - gx_lo + PAD), int(gz - gz_lo + PAD)
					ki := int(k)
					shade_loop: for dj in -ki..=ki {
						nb_row := (cj + dj)*gw + ci
						lim_i := ki - 1 if (dj == -2 || dj == 2) else ki   // corners (±2, ±2) have min d2 = 32 > 17.64
						for di in -lim_i..=lim_i {
							idx := nb_row + di
							if grid_v[idx] > v_bits {
								gm := grid_m[idx]
								dx, dz := f32(gm.x - x), f32(gm.z - z)
								d2 := dx*dx + dz*dz
								if d2 < reach2 {
									s := 1 - math.sqrt(d2)/reach
									if s > shade do shade = s
									if stop_on_any || shade >= 0.5 do break shade_loop
								}
							}
						}
					}
				} else {
					shade_fb: for j in gz - k..=gz + k do for i in gx - k..=gx + k do if (hash(i, j, seed + 141) >> 8) > v_bits {
						q := hash(i, j, seed + 140)
						dx, dz := f32(i*TREE_GRID + i32(q % TREE_GRID) - x), f32(j*TREE_GRID + i32((q >> 4) % TREE_GRID) - z)
						d2 := dx*dx + dz*dz
						if d2 < reach2 {
							s := 1 - math.sqrt(d2)/reach
							if s > shade do shade = s
							if stop_on_any || shade >= 0.5 do break shade_fb
						}
					}
				}
				switch {
				case shade == 0 && gap:
					survival := 2*STANDS.fallen*(1 - ago/STANDS.refill)
					form = .Fallen if u_mod < survival else .Dead if u_mod < 2*survival else .Under
				case shade == 0:        form = .Dead if u_mod < old*STANDS.snags else .Canopy
				case gap:               form = .Under
				case shade < 0.5:       form = .Between if u_mod < STANDS.between else .Under
				case:                   form = .Under
				}
				// Some of the suppressed stems survive the storm. The others
				// establish over the next few years as the opening refills.
				young = gap && form == .Under
				if young {
					years_free = ago + 8 - 16*hash01(gx, gz, seed + 145)
					if years_free < 3 do continue
					if years_free > 26 do form = .Between
				}
				if !near && form > max_form || !near && form > .Between || !inside && form != .Fallen do continue
				if du >= (min(STANDS.young, c.density) if young else c.density if form != .Under else c.bushes) do continue
			}

			if has_hollows && opened_hollow(x, z) do continue
			if !no_trails && trail_near(fx, fz) < 2.5 do continue   // nothing grows within a stride of a trail

			// Reuse level-0 column surface when the candidate stands inside the chunk already generated.
			soil: bool
			gh_val: f32
			if col != nil && col.forest != nil && x >= col_x0 && x < col_x0 + P && z >= col_z0 && z < col_z0 + P {
				ff := col.forest[(z - col_z0)*P + (x - col_x0)]
				soil, gh_val = ff.community != 0, ff.height
			} else {
				if !ground_ready {
					init_ground(rx0, rz0, rx1, rz1, has_lake, has_slid_debris, no_trails, &prev_cull, &prev_riv, &fold_nc, &cover_nc, &hill_nc, &ledge_nc, &z_patch, &slope_patch, &tree_hints, &no_fans, &simple_surf)
					ground_ready = true
				}
				hints := tree_hints
				hints.has_samples = true
				hints.base_z = cubic_patch_sample(&z_patch, land.z[0], land.n, fx, fz)
				hints.raw_slope = cubic_patch_sample(&slope_patch, land.slope, land.n, fx, fz)
				if simple_surf {
					g := ground_core(fx, fz, 1, hints)
					gh_val = g.h
					if g.laid <= 0.3 {
						if g.cover == .Gravel || g.fallen > 0 || g.steep > SOIL_HIGH || g.h <= 0.5 {
							soil = false
						} else if g.steep > SOIL_LOW {
							if !vary_nc_init {
								noise_cache_init(&vary_nc[0][0]); noise_cache_init(&vary_nc[0][1])
								noise_cache_init(&vary_nc[1][0]); noise_cache_init(&vary_nc[1][1])
								vary_nc_init = true
							}
							v := fbm2_cached(&vary_nc[0], fx, fz, 120, 1, seed + 100) + 0.7*fbm2_cached(&vary_nc[1], fx, fz, 22, 1, seed + 101)
							soil = g.steep - soil_limit(fx, fz, 1, v) <= 0
						} else {
							soil = true
						}
					} else {
						p := Point{x = fx, z = fz, cell = 1, g = g, slope_val = hints.raw_slope, land_z_val = hints.base_z, surf_val = 0, cached = {.Slope, .Land_Z, .Surf}}
						soil = surface_row_fast(&p, no_fans, no_trails, !has_lake, !has_slid_debris) == len(SURFACES) - 1
					}
				} else {
					p := Point{x = fx, z = fz, cell = 1}
					p.g = ground_core(fx, fz, 1, hints, &p)
					soil, gh_val = surface_row_fast(&p, no_fans, no_trails, !has_lake, !has_slid_debris) == len(SURFACES) - 1, p.g.h
				}
			}

			t := Tree{x = x, z = z, base = fast_round_f32(gh_val), form = form, opened = ago}
			// A young lake still has the trunks of the trees it drowned standing in it.
			if has_lake do if lake := lake_near(fx, fz); lake != nil && gh_val < lake.level && form <= .Between && region.features[landslide.feature].age < DROWNED {
				if (u >> 24)&1 == 0 do continue   // half have fallen
				if !near && .Dead > max_form do continue
				t.height, t.kind, t.form = 5 + i32((u >> 16)%6), pick_species(com, cell, hash01(gx, gz, seed + 143)), .Dead
				if t.kind != .Scrub && t.kind != .Tree_Fern do append(out, t)
				continue
			}
			if !soil do continue
			t.kind = pick_species(com, cell, hash01(gx, gz, seed + 143))
			if (form == .Dead || form == .Fallen) && (t.kind == .Scrub || t.kind == .Tree_Fern) do continue
			if form == .Under && !gap && (u >> 18)&1 == 0 do t.kind = .Scrub   // a bush, or a sapling of the canopy's own trees
			sp, w := SPECIES[t.kind], hash(gx, gz, seed + 144)
			full := f32(sp.height[0] + i32(w % u32(sp.height[1] - sp.height[0] + 1)))*tall
			t.radius = clamp(i32(CROWNS_MEET*spacing + 0.5), 1, sp.radius[0] + i32((w >> 8) % u32(sp.radius[1] - sp.radius[0] + 1)))
			switch form {
			case .Canopy:  t.height = max(i32(full), 3)
			case .Between: t.height, t.radius = max(i32(0.65*full), 3), clamp(t.radius - 1, 1, 2)
			case .Under:   t.height, t.radius = clamp(1 + i32((w >> 16)%2) if t.kind == .Scrub else 4 + i32((w >> 16)%3), 1, max(i32(full), 2)), 1
			case .Dead:    t.height = clamp(i32(0.3*full), 2, 6)   // broken off by the storm that killed it
			case .Stump: unreachable()   // set below when no stretch of trunk remains
			case .Fallen:
				// Moist wood decomposes sooner. The surviving length is
				// also limited by the original tree and its support.
				t.decay = min(ago/STANDS.refill*(0.8 + 0.5*land.wet[cell]), 1)
				if t.decay >= 1 do continue
				if !ground_ready {
					init_ground(rx0, rz0, rx1, rz1, has_lake, has_slid_debris, no_trails, &prev_cull, &prev_riv, &fold_nc, &cover_nc, &hill_nc, &ledge_nc, &z_patch, &slope_patch, &tree_hints, &no_fans, &simple_surf)
					ground_ready = true
				}
				fallen_span(&t, gap_fall(gi, gj), min(i32(full) - 1, 4 + i32((w >> 16)%4)), tree_hints, has_hollows)
				if t.height == 0 do t.form, t.height = .Stump, 1
			}
			if young {
				t.height = max(2, i32(full*(1 - math.exp(-years_free/STANDS.grows))))
				t.radius = min(t.radius, 1 + t.height/6)
			}
			// Which way the crown reaches: away from stronger neighbours out to twice the reach of a
			// crown, toward a gap beside it, down the slope, where the light comes from, and downwind
			// as far as the place is open to the wind.
			if form <= .Between {
				t.wind = land.exposed[cell]*wind_dir
				if sp.crown != .Bush {   // a bush grows from its root, and the wind only cuts it
					push: [2]f32
					two_reach := 2*reach
					two_reach2 := two_reach*two_reach
					if use_grid && k <= MAX_K && two_reach < 10 {
						ci, cj := int(gx - gx_lo + PAD), int(gz - gz_lo + PAD)
						v4_thresh := U4(v_bits)
						if two_reach <= 7 {
							// |dj| == 3 has min dz = 7 >= two_reach, so only 5x5 (-2..=2) can overlap.
							for dj in -2..=2 {
								nb_row := (cj + dj)*gw + ci
								v4 := intrinsics.unaligned_load((^U4)(&grid_v[nb_row - 2]))
								if simd.reduce_or(simd.lanes_gt(v4, v4_thresh)) != 0 {
									for di in -2..=1 {
										idx := nb_row + di
										if grid_v[idx] > v_bits {
											gm := grid_m[idx]
											d := [2]f32{f32(gm.x - x), f32(gm.z - z)}
											if d2 := d.x*d.x + d.y*d.y; d2 < two_reach2 {
												l := math.sqrt(d2)
												push -= d/l*(1 - l/two_reach)
											}
										}
									}
								}
								if idx := nb_row + 2; grid_v[idx] > v_bits {
									gm := grid_m[idx]
									d := [2]f32{f32(gm.x - x), f32(gm.z - z)}
									if d2 := d.x*d.x + d.y*d.y; d2 < two_reach2 {
										l := math.sqrt(d2)
										push -= d/l*(1 - l/two_reach)
									}
								}
							}
						} else {
							// two_reach in (7, 10): |dj| == 4 has min dz = 10 > two_reach, and corners (±3, ±3) have min d2 = 98 > two_reach2 (max 70.56).
							for dj in -3..=3 {
								nb_row := (cj + dj)*gw + ci
								if dj == -3 || dj == 3 {
									v4 := intrinsics.unaligned_load((^U4)(&grid_v[nb_row - 2]))
									if simd.reduce_or(simd.lanes_gt(v4, v4_thresh)) != 0 {
										for di in -2..=1 {
											idx := nb_row + di
											if grid_v[idx] > v_bits {
												gm := grid_m[idx]
												d := [2]f32{f32(gm.x - x), f32(gm.z - z)}
												if d2 := d.x*d.x + d.y*d.y; d2 < two_reach2 {
													l := math.sqrt(d2)
													push -= d/l*(1 - l/two_reach)
												}
											}
										}
									}
									if idx := nb_row + 2; grid_v[idx] > v_bits {
										gm := grid_m[idx]
										d := [2]f32{f32(gm.x - x), f32(gm.z - z)}
										if d2 := d.x*d.x + d.y*d.y; d2 < two_reach2 {
											l := math.sqrt(d2)
											push -= d/l*(1 - l/two_reach)
										}
									}
								} else {
									v_lo := intrinsics.unaligned_load((^U4)(&grid_v[nb_row - 3]))
									if simd.reduce_or(simd.lanes_gt(v_lo, v4_thresh)) != 0 {
										for di in -3..=0 {
											idx := nb_row + di
											if grid_v[idx] > v_bits {
												gm := grid_m[idx]
												d := [2]f32{f32(gm.x - x), f32(gm.z - z)}
												if d2 := d.x*d.x + d.y*d.y; d2 < two_reach2 {
													l := math.sqrt(d2)
													push -= d/l*(1 - l/two_reach)
												}
											}
										}
									}
									v_hi := intrinsics.unaligned_load((^U4)(&grid_v[nb_row]))
									if simd.reduce_or(simd.lanes_gt(v_hi, v4_thresh) & U4{0, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF}) != 0 {
										for di in 1..=3 {
											idx := nb_row + di
											if grid_v[idx] > v_bits {
												gm := grid_m[idx]
												d := [2]f32{f32(gm.x - x), f32(gm.z - z)}
												if d2 := d.x*d.x + d.y*d.y; d2 < two_reach2 {
													l := math.sqrt(d2)
													push -= d/l*(1 - l/two_reach)
												}
											}
										}
									}
								}
							}
						}
					} else {
						for j in gz - 2*k..=gz + 2*k do for i in gx - 2*k..=gx + 2*k do if (hash(i, j, seed + 141) >> 8) > v_bits {
							q := hash(i, j, seed + 140)
							d := [2]f32{f32(i*TREE_GRID + i32(q % TREE_GRID) - x), f32(j*TREE_GRID + i32((q >> 4) % TREE_GRID) - z)}
							if d2 := d.x*d.x + d.y*d.y; d2 < two_reach2 {
								l := math.sqrt(d2)
								push -= d/l*(1 - l/two_reach)
							}
						}
					}
					for a in 0..<4 {
						d := [2]f32{f32(1 - a%2*2)*f32(a/2), f32(1 - a%2*2)*f32(1 - a/2)}
						if in_gap, _, _, _ := gap_check_table(&gt, fx + f64(d.x)*8, fz + f64(d.y)*8, old, age); in_gap do push += 1.5*d
					}
					bearing := math.to_radians(land.facing[cell])
					push += 0.8*min(land.slope[cell], 1)*[2]f32{math.sin(bearing), -math.cos(bearing)}
					if l := math.sqrt(push.x*push.x + push.y*push.y); l > 1 do push /= l
					t.open = (sp.lean*push + sp.wind*t.wind)*f32(t.height)
					if l, most := math.sqrt(t.open.x*t.open.x + t.open.y*t.open.y), f32(TREE_REACH - t.radius); l > most do t.open *= most/l
				}
			}
			append(out, t)
		}
	}
}

// A stump and a straight, supported piece of bole, with a stride
// between. Try the two axes nearest the storm direction where the
// wind was oblique. A ledge can catch the log one block lower.
fallen_span :: proc(t: ^Tree, wind: [2]f32, length: i32, hints: Ground_Hints = {}, has_hollows := true) {
	limit := fast_round_f32(f32(length)*(1 - 0.65*t.decay*t.decay))
	first := 0 if abs(wind.x) > abs(wind.y) else 1
	for axis in ([2]int{first, 1 - first}) {
		if abs(wind[axis]) < 0.4 do continue
		dir: [2]i32
		dir[axis] = 1 if wind[axis] > 0 else -1
		n, y := i32(0), t.base
		for d in i32(2)..=limit + 1 {
			at := [2]i32{t.x, t.z} + dir*d
			x, z := f64(at.x) + 0.5, f64(at.y) + 0.5
			g := ground_core(x, z, 1, hints)
			h := fast_round_f32(g.h)
			if n == 0 && h == t.base - 1 do y = h
			if h != y || g.water > f32(h) || (!hints.no_trails && trail_near(x, z) < 1) || (has_hollows && opened_hollow(at.x, at.y)) do break
			n += 1
		}
		if n >= 2 && n > t.height do t.height, t.log_y, t.fall = n, y, [2]f32{f32(dir.x), f32(dir.y)}
		if n >= 3 do break
	}
}

// A tree's crown, as the height of its underside and its top over the tree's base, at a
// distance from the crown's middle (the trunk moved by `open`); the underside lies over the top
// outside it. The grower keeps a tree's leaves inside it, and the far crowns draw it.
envelope :: #force_inline proc(t: Tree, d: f32) -> (under, over: f32) {
	r := f32(t.radius) + 0.5
	if d >= r do return 1, 0
	top, q := f32(t.height), math.sqrt(1 - d*d/(r*r))
	clear := min(3, top - 1)   // a tree's leaves begin over a walker's head, as its lower branches die in the shade
	switch SPECIES[t.kind].crown {
	case .Broad: return max(top - r*(1.9 - 0.4*q), clear), top - r*0.5*(1 - q)
	case .Dome:  return max(top - r*(1 + q), clear), top - r*0.8*(1 - q)
	case .Oval:  return max(top - r*1.2*(1 + q), clear), top - r*1.2*(1 - q)
	case .Flat:  return max(top - 0.45*top*q, clear), top - 1.5*(1 - q)
	case .Bush:  return 0, top*q
	case .Spire: return max(clear, 0.25*top), top*(1 - 0.68*d/r)
	case .Fronds: return max(clear, top - 1.5 - d/r), top - d/r
	}
	return 1, 0
}

// The crown's middle, from which the envelope is measured.
crown_at :: #force_inline proc(t: Tree) -> [2]f32 {
	return {f32(t.x) + 0.5 + t.open.x, f32(t.z) + 0.5 + t.open.y}
}

// The tree grower (foundations/vegetation.md, D4 and section 5). One procedure grows every
// species from its row: each stem leans with the crown toward the open and wanders as the
// species does, then gives out into limbs, or goes on to the top as a leader and the limbs leave
// it in tiers. Each limb runs out to a lobe of leaves set inside the envelope, so the crown is a
// cluster of lobes whose lumps and gaps are the species' own, and the far crown is the same
// tree. Downwind the limbs are longer, and the wind cuts the windward side lower. Everything
// is drawn from the tree's own hash and its place, so every chunk grows the same tree.
// Blocks go into a volume whose block (0, 0, 0) is the world block `o`, over the ground in `c`.
grow :: proc(blocks: []Mat, t: Tree, o: [3]i32, c: ^Columns, leaf_roof: ^[P*P]u8 = nil, leaf_dirty: ^bool = nil) {
	H, r := f32(t.height), f32(t.radius) + 0.5
	foot := [3]f32{f32(t.x) + 0.5, f32(t.base), f32(t.z) + 0.5}
	mid := crown_at(t)
	// Conservative horizontal culling: skip trees wholly outside this chunk's [o.x..o.x+P, o.z..o.z+P] footprint.
	reach_pad := r + 3
	if max(foot.x + 2, mid.x + reach_pad) < f32(o.x) || min(foot.x - 2, mid.x - reach_pad) > f32(o.x + P) ||
	   max(foot.z + 2, mid.y + reach_pad) < f32(o.z) || min(foot.z - 2, mid.y - reach_pad) > f32(o.z + P) {
		return
	}
	layers := i32(len(blocks)/(P*P))
	put :: #force_inline proc(blocks: []Mat, layers: i32, p: [3]i32, m: Mat, replace: bool, oy: i32, c: ^Columns, leaf_roof: ^[P*P]u8, leaf_dirty: ^bool) {
		if p.x < 0 || p.x >= P || p.z < 0 || p.z >= P || p.y < 0 || p.y >= layers do return   // below y is this chunk's solid ground: a tree at a cliff's foot
		col_k := int(p.x) + int(p.z)*P
		k := col_k + int(p.y)*P*P
		if blocks[k] == .Air {
			blocks[k] = m
			if leaf_roof != nil && is(m, LEAVES) && p.y + oy >= c.top[col_k] + 3 do leaf_roof[col_k] = 1
		} else if replace && is(blocks[k], LEAVES) {
			blocks[k] = m
			if leaf_dirty != nil && !is(m, LEAVES) do leaf_dirty^ = true
		}
	}
	// Walk the crossed voxel faces in order. Even on a diagonal, successive
	// lengths of bark touch by a face. Ties always step x, then y, then z.
	line :: proc(blocks: []Mat, layers: i32, o: [3]i32, a, b: [3]f32, m: Mat, thick: bool, replace: bool, c: ^Columns, leaf_roof: ^[P*P]u8, leaf_dirty: ^bool) {
		at, end, step: [3]i32
		next, delta: [3]f32
		for axis in 0..<3 {
			at[axis], _ = fast_floor_i32(f64(a[axis]))
			end[axis], _ = fast_floor_i32(f64(b[axis]))
			next[axis] = ANY
			if at[axis] == end[axis] do continue
			d := b[axis] - a[axis]
			step[axis] = 1 if d > 0 else -1
			next[axis] = (f32(at[axis] + (1 if d > 0 else 0)) - a[axis])/d
			delta[axis] = 1/abs(d)
		}
		for {
			for k in 0..<(4 if thick else 1) do put(blocks, layers, at - o + {i32(k%2), 0, i32(k/2)}, m, replace, o.y, c, leaf_roof, leaf_dirty)
			if at == end do break
			axis := 0 if next.x <= next.y else 1
			if next.z < next[axis] do axis = 2
			at[axis] += step[axis]
			next[axis] = ANY if at[axis] == end[axis] else next[axis] + delta[axis]
		}
	}
	sp := SPECIES[t.kind]
	thx, thz := hash_block(t.x, t.z)
	hs := hash_seed()
	leaf := species_leaf(t.kind, t.x, t.z)
	h := hash(thx, thz, hs + 150)
	draw :: #force_inline proc(h: ^u32) -> f32 {   // the tree's own stream of numbers in 0..1
		h^ = h^*0x2C1B3C6D + 0x297A2D39
		return f32(h^ >> 8)/16777216
	}
	middle := [3]f32{mid.x, foot.y, mid.y}
	big := t.height >= 18 && t.form == .Canopy   // the tallest trees stand on a trunk two blocks across
	small := t.form >= .Between || t.height < 6   // crowns too small to carry limbs that show, and a dead stub
	stems := 1 if small else sp.stems[0] + i32(draw(&h)*f32(sp.stems[1] - sp.stems[0] + 1))
	limbs := 0 if small else sp.limbs[0] + i32(draw(&h)*f32(sp.limbs[1] - sp.limbs[0] + 1))
	clear := 0 if sp.crown == .Bush else min(f32(3), H - 1)
	turn := 2*math.PI*draw(&h)

	Lobe :: struct { at: [3]f32, a, b: f32 }
	lobes: [24]Lobe
	n := 0
	ends: [24][3]f32   // where each stem and limb gives out: leaves close over it whatever the wind has cut
	e := 0
	for s in 0..<stems {
		spread := [3]f32{math.cos(turn + 2*math.PI*f32(s)/f32(stems)), 0, math.sin(turn + 2*math.PI*f32(s)/f32(stems))}
		base := foot + (0.5*spread if s > 0 else 0) - {0, 1, 0}
		// Where the stem gives out, or for a leader its top. Stems of a clump splay apart.
		fork := max(sp.fork*H, min(4, H - 2)) if !sp.leader else H - 2
		if small do fork = max(H - 2, 1)   // under its crown's top
		end := foot + (middle - foot)*(fork/H) + {0, fork, 0}
		if stems > 1 do end += 0.35*r*spread
		// The stem in three lengths, each kinked aside by up to the species' crook.
		knee: [4][3]f32 = {base, 0, 0, end}
		for i in 1..=2 {   // the lean is taken low, so a leaning bole turns upright toward the crown
			f := f32(i)/3
			knee[i] = base + (end - base)*f + [3]f32{(end - base).x, 0, (end - base).z}*(math.sqrt(f) - f) + [3]f32{draw(&h) - 0.5, 0, draw(&h) - 0.5}*2*sp.crook*(0 if small || i == 1 else 1)   // straight where a walker passes
		}
		along :: proc(knee: [4][3]f32, f: f32) -> [3]f32 {   // the point a share f of the way up the stem
			i := clamp(int(f*3), 0, 2)
			return knee[i] + (knee[i + 1] - knee[i])*(f*3 - f32(i))
		}
		if sp.crown != .Bush do for i in 0..<3 do line(blocks, layers, o, knee[i], knee[i + 1], sp.bark, big && s == 0, true, c, leaf_roof, leaf_dirty)
		if sp.crown == .Fronds && t.form != .Dead {
			// A single crown of arching fronds. Each rises from the stem
			// and bends down outside the unfurling leaves at the centre.
			count := limbs if !small else 5
			for j in 0..<count {
				az := turn + 2*math.PI*(f32(j) + 0.35*draw(&h))/f32(count)
				ray := [3]f32{math.cos(az), 0, math.sin(az)}*(r - 0.55)*(0.7 + 0.3*draw(&h))
				arch := middle + 0.45*ray + {0, H - 0.5, 0}
				tip := middle + ray + {0, max(clear + 0.25, H - 1 - 1.4*draw(&h)), 0}
				line(blocks, layers, o, end, arch, leaf, false, false, c, leaf_roof, leaf_dirty)
				line(blocks, layers, o, arch, tip, leaf, false, false, c, leaf_roof, leaf_dirty)
			}
			continue
		}
		if small || sp.leader {
			ends[e] = end
			e += 1
		}
		if small && H >= 6 && t.radius == 2 && (t.kind == .Shii || t.kind == .Tabu) {
			// Shaded shii sends a lower spray sideways toward the opening.
			// Tabu concentrates its new growth in the top shoot.
			if t.kind == .Shii {
				side := [3]f32{t.open.x, 0, t.open.y}
				l := math.hypot(side.x, side.z)
				side = side/l if l > 0.1 else spread
				tip := middle + {0, H - 2.5, 0} + 1.1*side
				line(blocks, layers, o, end, tip, sp.bark, false, false, c, leaf_roof, leaf_dirty)
				lobes[0], lobes[1] = {middle + {0, H - 1.5, 0}, 1.9, 1.6}, {tip, 1.4, 1.4}
			} else {
				lobes[0], lobes[1] = {middle + {0, H - 1.8, 0}, 1.2, 2}, {end, 1.4, 1.4}
			}
			n = 2
			continue
		}
		if small || sp.crown == .Bush {
			// One crown, as wide as the room it has over the clear bole is deep; a bush is a dome from
			// the ground, low at its edge.
			deep := (H - clear)/2 + 0.5
			if n < len(lobes) do lobes[n] = {middle + {0, clear + deep - 0.5, 0}, min(r - 0.3, deep + 0.5), deep} if sp.crown != .Bush else {middle, r - 0.3, H + 0.5}
			n += 1
			continue
		}
		// The limbs: from the fork, or from the leader in tiers up it.
		for l in 0..<limbs {
			az := turn + math.PI/f32(stems) + 2*math.PI*(f32(l) + 0.6*draw(&h))/f32(limbs)
			// Turn each successive bough around the leader.
			if sp.crown == .Spire do az += f32(l)*(2.399963 - 2*math.PI/f32(limbs))
			if stems > 1 do az = turn + 2*math.PI*f32(s)/f32(stems) + 0.9*math.PI*(draw(&h) - 0.5)   // each stem of a clump carries its own side of the crown
			dir := [3]f32{math.cos(az), 0, math.sin(az)}
			out := sp.reach*r*(0.75 + 0.5*draw(&h))*(1 + 0.6*(dir.x*t.wind.x + dir.z*t.wind.y))   // longer downwind
			a := sp.lobe*r*(0.8 + 0.4*draw(&h))
			b := a*sp.squash
			tip := middle + min(out, r - 0.9*a)*dir   // the lobe's middle stays well inside the envelope
			from := along(knee, 1 - 1.5*draw(&h)/fork)   // limbs leave over the stem's top metre and a half
			if sp.leader {
				f := (f32(l) + 0.5*draw(&h))/f32(limbs)
				from = along(knee, (sp.fork*H + (H - 2.5 - sp.fork*H)*f)/H)
				if sp.crown == .Spire {
					from.y = max(from.y, foot.y + clear + 0.6)
					// Successive tiers shorten toward the leading shoot.
					tip = middle + (tip - middle)*(1 - 0.83*f)
					a *= 1.12 - 0.59*f
					b = a*sp.squash
				}
				tip.y = from.y + 0.25*out
			} else {
				// Anywhere in the depth of the envelope at its distance, so the lobes stand at
				// different heights and the crown is lumpy and deep.
				d := math.sqrt((tip.x - mid.x)*(tip.x - mid.x) + (tip.z - mid.y)*(tip.z - mid.y))
				under, over := envelope(t, d)
				tip.y = foot.y + max(math.lerp(min(under + b, over - b), over - b, draw(&h)), clear + 0.7*b)   // and rounded underneath, over the clear bole
			}
			line(blocks, layers, o, from, tip - {0, 0.5*b, 0}, sp.bark, false, false, c, leaf_roof, leaf_dirty)
			if e < len(ends) do ends[e] = tip - {0, 0.5*b, 0}
			e = min(e + 1, len(ends))
			if n < len(lobes) do lobes[n] = {tip, a, b}
			n += 1
			// The limb forks once near its end, and the twig carries a smaller lobe beside the first.
			if sp.leader do continue
			side := az + (0.5*math.PI if l%2 == 0 else -0.5*math.PI)*(0.6 + 0.6*draw(&h))
			twig := tip + 0.9*a*[3]f32{math.cos(side), (draw(&h) - 0.4)*sp.squash, math.sin(side)}
			if n < len(lobes) do lobes[n] = {twig, 0.75*a, 0.75*b}
			n += 1
		}
		// The top of the crown over the fork, or the leader's top plate.
		a := sp.lobe*r*(1.1 if sp.leader else 0.9)
		if sp.crown == .Spire do a *= 0.76
		if n < len(lobes) do lobes[n] = {{mid.x, foot.y + H - a*sp.squash, mid.y}, a, a*sp.squash}
		n += 1
	}
	if t.form == .Dead || sp.crown == .Bush do e = 0
	for p in ends[:e] {
		pxi, _ := fast_floor_i32(f64(p.x))
		pyi, _ := fast_floor_i32(f64(p.y))
		pzi, _ := fast_floor_i32(f64(p.z))
		at := [3]i32{pxi, pyi, pzi} - o
		for d in ([5][3]i32{{0, 1, 0}, {1, 0, 0}, {-1, 0, 0}, {0, 0, 1}, {0, 0, -1}}) {
			q := at + d
			if q.x < 0 || q.x >= P || q.z < 0 || q.z >= P || f32(q.y + o.y - c.top[q.z*P + q.x]) < clear do continue
			put(blocks, layers, q, leaf, false, o.y, c, leaf_roof, leaf_dirty)
		}
	}
	if t.form == .Dead do return
	// The leaves: every lobe, its edge a little uneven, inside the envelope and over the clear
	// bole, and cut lower on the windward side.
	r2 := r*r
	top_h := foot.y + H
	wind_cut_base := top_h - sp.wind*H - 1e-4
	E_MAX2 :: f32(1.02*1.02)
	E_MIN2 :: f32(0.94*0.94)
	for lb in lobes[:min(n, len(lobes))] {
		x0 := max(fast_floor_f32(lb.at.x - lb.a), o.x)
		x1 := min(fast_ceil_f32(lb.at.x + lb.a), o.x + P)
		y0 := max(fast_floor_f32(max(lb.at.y - lb.b, foot.y + clear)), o.y)
		y1 := min(fast_ceil_f32(min(lb.at.y + lb.b, top_h)), o.y + layers)
		z0 := max(fast_floor_f32(lb.at.z - lb.a), o.z)
		z1 := min(fast_ceil_f32(lb.at.z + lb.a), o.z + P)
		if x0 >= x1 || y0 >= y1 || z0 >= z1 do continue
		for y in y0..<y1 {
			py := f32(y) + 0.5
			dy := (py - lb.at.y)/lb.b
			dy2 := dy*dy
			if dy2 > E_MAX2 do continue
			wind_active := sp.wind > 0 && py > wind_cut_base
			y_off := int(y - o.y)*P*P
			for z in z0..<z1 {
				pz := f32(z) + 0.5
				dz := (pz - lb.at.z)/lb.a
				dyz2 := dy2 + dz*dz
				if dyz2 > E_MAX2 do continue
				mz := pz - mid.y
				mz2 := mz*mz
				if mz2 > r2 do continue
				lz := int(z - o.z)
				row_k := lz*P
				row_off := y_off + row_k
				rx := math.sqrt(r2 - mz2) + 1e-3
				ax := math.sqrt(E_MAX2 - dyz2)*lb.a + 1e-3
				xl := max(x0, fast_floor_f32(mid.x - rx - 0.5), fast_floor_f32(lb.at.x - ax - 0.5))
				xh := min(x1, fast_floor_f32(mid.x + rx - 0.5) + 1, fast_floor_f32(lb.at.x + ax - 0.5) + 1)
				for x in xl..<xh {
					lx := int(x - o.x)
					if blocks[row_off + lx] != .Air do continue
					col_top := c.top[row_k + lx]
					if f32(y - col_top) < clear do continue   // over a walker's head on the ground beneath as well
					px := f32(x) + 0.5
					mx := px - mid.x
					if mx*mx + mz2 > r2 do continue   // inside the envelope, and so within reach of every chunk that grows the tree
					dx := (px - lb.at.x)/lb.a
					d2 := dx*dx + dyz2
					if d2 > E_MAX2 do continue
					if d2 > E_MIN2 {
						hx, hz := hash_block(x, z)
						e := 1.02 - 0.08*hash01(hx + y*57, hz, hs + 180)
						if d2 > e*e do continue
					}
					if wind_active {
						u := mx*t.wind.x + mz*t.wind.y   // metres downwind of the middle, times how exposed
						if py > top_h - sp.wind*H*max(-u/r, 0) do continue
					}
					blocks[row_off + lx] = leaf
					if leaf_roof != nil && y >= col_top + 3 do leaf_roof[row_k + lx] = 1
				}
			}
		}
	}
}

tile_trees_in :: proc(x0, z0, x1, z1: i32, out: ^[dynamic]Tree, near := false) {
	floor_div :: proc(a, b: i32) -> i32 { return (a - a %% b)/b }
	ox := region.origin.x if region.on_continent else 0
	oz := region.origin.y if region.on_continent else 0
	hs := hash_seed()
	m := i32(FALLEN) if near else 0
	for gz in floor_div(z0 + oz - m, TREE_GRID)..=floor_div(z1 + oz + m, TREE_GRID) {
		for gx in floor_div(x0 + ox - m, TREE_GRID)..=floor_div(x1 + ox + m, TREE_GRID) {
			r := hash(gx, gz, hs + 140)
			wx, wz := gx*TREE_GRID + i32(r % TREE_GRID), gz*TREE_GRID + i32((r >> 4) % TREE_GRID)
			x, z := wx - ox, wz - oz
			inside := x >= x0 && x <= x1 && z >= z0 && z <= z1
			if !inside && (x < x0 - m || x > x1 + m || z < z0 - m || z > z1 + m) || trail_near(f64(x) + 0.5, f64(z) + 0.5) < 2.5 do continue   // nothing grows within a stride of a trail
			fx, fz := f64(x) + 0.5, f64(z) + 0.5
			if opened_hollow(x, z) do continue
			cell := dithered(fx, fz, r >> 8)
			if land.community[cell] == 255 do continue
			spacing, tall, old := stand(land.age[cell])
			gap, fall, ago := gap_at(fx, fz, old, land.age[cell])
			if !inside && !gap do continue   // from beyond the rectangle only a fallen trunk reaches into it
			reach, v, shade := 0.56*spacing, hash01(gx, gz, hs + 141), f32(0)   // canopy trees `spacing` apart on average
			k := i32(math.ceil(reach/TREE_GRID))
			for j in gz - k..=gz + k do for i in gx - k..=gx + k do if hash01(i, j, hs + 141) > v {
				q := hash(i, j, hs + 140)
				dx, dz := f32(i*TREE_GRID + i32(q % TREE_GRID) - wx), f32(j*TREE_GRID + i32((q >> 4) % TREE_GRID) - wz)
				shade = max(shade, 1 - math.sqrt(dx*dx + dz*dz)/reach)
			}
			u := hash(gx, gz, hs + 142)
			form: Tree_Form
			switch {
			case shade == 0 && gap:
				survival := 2*STANDS.fallen*(1 - ago/STANDS.refill)
				form = .Fallen if f32(u%1000)/1000 < survival else .Dead if f32(u%1000)/1000 < 2*survival else .Under
			case shade == 0:        form = .Dead if f32(u%1000)/1000 < old*STANDS.snags else .Canopy
			case gap:               form = .Under
			case shade < 0.5:       form = .Between if f32(u%1000)/1000 < STANDS.between else .Under
			case:                   form = .Under
			}
			// Some of the suppressed stems survive the storm. The others
			// establish over the next few years as the opening refills.
			young := gap && form == .Under
			years_free: f32
			if young {
				years_free = ago + 8 - 16*hash01(gx, gz, hs + 145)
				if years_free < 3 do continue
				if years_free > 26 do form = .Between
			}
			if !near && form > .Between || !inside && form != .Fallen do continue
			com := Community_Kind(land.community[cell])
			c := COMMUNITIES[com]
			if f32((u >> 10) & 0xFF)/255 >= (min(STANDS.young, c.density) if young else c.density if form != .Under else c.bushes) do continue
			p := point_at(fx, fz, 1)
			soil, g := surface_row(&p) == len(SURFACES) - 1, p.g
			t := Tree{x = x, z = z, base = i32(math.round(g.h)), form = form, opened = ago}
			// A young slide-dammed lake still has the trunks of the trees it drowned standing in it.
			if lake := lake_near(fx, fz); lake != nil && g.h < lake.level && form <= .Between && lake.cause >= 0 && lake.cause < len(region.features) && region.features[lake.cause].kind == .Slide && region.features[lake.cause].age < DROWNED {
				if (u >> 24)&1 == 0 do continue   // half have fallen
				t.height, t.kind, t.form = 5 + i32((u >> 16)%6), pick_species(com, cell, hash01(gx, gz, hs + 143)), .Dead
				if t.kind != .Scrub && t.kind != .Tree_Fern do append(out, t)
				continue
			}
			if !soil do continue
			t.kind = pick_species(com, cell, hash01(gx, gz, hs + 143))
			if (form == .Dead || form == .Fallen) && (t.kind == .Scrub || t.kind == .Tree_Fern) do continue
			if form == .Under && !gap && (u >> 18)&1 == 0 do t.kind = .Scrub   // a bush, or a sapling of the canopy's own trees
			sp, w := SPECIES[t.kind], hash(gx, gz, hs + 144)
			full := f32(sp.height[0] + i32(w % u32(sp.height[1] - sp.height[0] + 1)))*tall
			t.radius = clamp(i32(CROWNS_MEET*spacing + 0.5), 1, sp.radius[0] + i32((w >> 8) % u32(sp.radius[1] - sp.radius[0] + 1)))
			switch form {
			case .Canopy:  t.height = max(i32(full), 3)
			case .Between: t.height, t.radius = max(i32(0.65*full), 3), clamp(t.radius - 1, 1, 2)
			case .Under:   t.height, t.radius = clamp(1 + i32((w >> 16)%2) if t.kind == .Scrub else 4 + i32((w >> 16)%3), 1, max(i32(full), 2)), 1
			case .Dead:    t.height = clamp(i32(0.3*full), 2, 6)   // broken off by the storm that killed it
			case .Stump: unreachable()   // set below when no stretch of trunk remains
			case .Fallen:
				// Moist wood decomposes sooner. The surviving length is
				// also limited by the original tree and its support.
				t.decay = min(ago/STANDS.refill*(0.8 + 0.5*land.wet[cell]), 1)
				if t.decay >= 1 do continue
				fallen_span(&t, fall, min(i32(full) - 1, 4 + i32((w >> 16)%4)))
				if t.height == 0 do t.form, t.height = .Stump, 1
			}
			if young {
				t.height = max(2, i32(full*(1 - math.exp(-years_free/STANDS.grows))))
				t.radius = min(t.radius, 1 + t.height/6)
			}
			// Which way the crown reaches: away from stronger neighbours out to twice the reach of a
			// crown, toward a gap beside it, down the slope, where the light comes from, and downwind
			// as far as the place is open to the wind.
			if form <= .Between {
				push: [2]f32
				for j in gz - 2*k..=gz + 2*k do for i in gx - 2*k..=gx + 2*k do if hash01(i, j, hs + 141) > v {
					q := hash(i, j, hs + 140)
					d := [2]f32{f32(i*TREE_GRID + i32(q % TREE_GRID) - wx), f32(j*TREE_GRID + i32((q >> 4) % TREE_GRID) - wz)}
					if l := math.sqrt(d.x*d.x + d.y*d.y); l < 2*reach do push -= d/l*(1 - l/(2*reach))
				}
				for a in 0..<4 {
					d := [2]f32{f32(1 - a%2*2)*f32(a/2), f32(1 - a%2*2)*f32(1 - a/2)}
					if in_gap, _, _ := gap_at(fx + f64(d.x)*8, fz + f64(d.y)*8, old, land.age[cell]); in_gap do push += 1.5*d
				}
				bearing := math.to_radians(land.facing[cell])
				push += 0.8*min(land.slope[cell], 1)*[2]f32{math.sin(bearing), -math.cos(bearing)}
				if l := math.sqrt(push.x*push.x + push.y*push.y); l > 1 do push /= l
				swell := math.to_radians(f32(region.shape.swell))
				t.wind = land.exposed[cell]*[2]f32{-math.sin(swell), math.cos(swell)}
				if sp.crown != .Bush do t.open = (sp.lean*push + sp.wind*t.wind)*f32(t.height)   // a bush grows from its root, and the wind only cuts it
				if l, most := math.sqrt(t.open.x*t.open.x + t.open.y*t.open.y), f32(TREE_REACH - t.radius); l > most do t.open *= most/l
			}
			append(out, t)
		}
	}
}
