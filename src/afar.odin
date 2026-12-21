package main

import "core:math"
import "core:math/linalg"
import "core:sync"

// Distant 3D continental terrain, biomes, province geology, major rivers, lakes and cloud caps
// (Milestone 2 + Realism Overhaul R2). Everything outside a formed island's region reads the
// 1,048 km formed `Continent_World` through smooth Steffen interpolation plus bimodal province-
// driven band-limited micro-relief (ADR 0001), exact 4-neighbor local slope/aspect/curvature,
// continuous `continent_biome_eval` with fractal ecotone transitions, incised terraced river
// valleys with Leopold-Wolman braided gravel bars & wetland deltas, and 4 wave-exposure coast
// regimes. All query procedures here are pure read-only and thread-safe once `continent_form()` runs.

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

// ---- Smoothed Continental River Segment Index (Exact Terrain <-> Ribbon Alignment) ----------

FAR_RIVER_MIN_FLOW :: f32(8.0)    // m³/s, including mountain tributaries shared by adjacent tiles
FAR_RIVER_N        :: 512         // 512x512 spatial index over 1,048,576 m (2,048 m buckets)

Far_River_Seg :: struct {
	a, b:   [2]f32,   // segment endpoints in metres relative to continent_centre_world()
	ya, yb: f32,      // monotonic water surface elevation at a and b (metres)
	ha, hb: f32,      // ribbon half-width at a and b (metres)
	da, db: f32,      // channel depth at a and b (metres)
	fa, fb: f32,      // mean annual discharge at a and b (m³/s)
	sa, sb: f32,      // local channel grade (rise/run) for braided vs meandering planform
	reach:  i32,      // reach id, so continent_ribbon_build joins consecutive segments cleanly
}

Far_Rivers :: struct {
	mu:        sync.Mutex,
	ready_tag: u64,
	segs:      [dynamic]Far_River_Seg,
	ice:       [dynamic]Ice_Reach,
	troughs:   Reach_Index,
	rivers:    Reach_Index,
}

Reach_Index :: struct {
	head:      []i32,   // CSR offsets per 2,048 m bucket
	count:     []i32,   // CSR counts per 2,048 m bucket
	items:     []i32,   // segment indices
}
far_rivers: Far_Rivers

@(private="file")
far_rivers_tag :: #force_inline proc() -> u64 {
	return (u64(1) << 32) | u64(continent_world.seed)
}

@(private="file")
river_stage :: #force_inline proc(w: ^Continent_World, c: int) -> f32 {
	if w.area[c] == 0 do return SEA_SURFACE
	if w.lake[c] > NO_LAKE*0.5 do return w.lake[c]
	return max(w.fill[c], SEA_SURFACE)
}

// Precompute smoothed Chaikin river segments for all major continental rivers and file them
// into a compact read-only CSR spatial grid so `far_column`, `far_ground` and
// `continent_ribbon_build` share the exact same curved river geometry (0 m mismatch).
far_rivers_init :: proc() {
	if !continent_world.ready do return
	tag := far_rivers_tag()
	if sync.atomic_load_explicit(&far_rivers.ready_tag, .Acquire) == tag do return
	sync.mutex_guard(&far_rivers.mu)
	if sync.atomic_load_explicit(&far_rivers.ready_tag, .Acquire) == tag do return

	fr := &far_rivers
	clear(&fr.segs)

	w := &continent_world
	n := w.n
	N := n*n
	cell := w.cell
	half_side := f32(CONTINENT_SIDE/2.0)
	cell_pos :: #force_inline proc(gx, gy: int, cell, half_side: f32) -> [2]f32 {
		return {(f32(gx) + 0.5)*cell - half_side, (f32(gy) + 0.5)*cell - half_side}
	}

	is_riv := make([]bool, N)
	in_deg := make([]u8, N)
	defer { delete(is_riv); delete(in_deg) }

	// Only the open ocean has zero catchment. A through-flowing basin
	// can have a bed below sea level without being classified as a lake.
	for c in 0..<N {
		if w.area[c] >= 16.0 && w.flow[c] >= FAR_RIVER_MIN_FLOW {
			is_riv[c] = true
		}
	}
	for c in 0..<N do if is_riv[c] {
		if r := w.next[c]; r >= 0 && is_riv[r] {
			if in_deg[r] < 255 do in_deg[r] += 1
		}
	}

	Node :: struct { p: [2]f32, y, half, depth, flow, grade: f32 }
	raw := make([dynamic]Node, 0, 256)
	smooth := make([dynamic]Node, 0, 1024)
	tmp := make([dynamic]Node, 0, 1024)
	defer { delete(raw); delete(smooth); delete(tmp) }

	reach_id := i32(0)
	for start in 0..<N {
		if !is_riv[start] || in_deg[start] == 1 do continue

		clear(&raw)
		// If this reach starts at a lake spillway, prepend the upstream lake cell so the outlet
		// connects seamlessly into the lake with no dry land plug between them.
		if in_deg[start] == 0 {
			sx, sy := start%n, start/n
			best_l, best_q := -1, f32(-1)
			for dy in -1..=1 do for dx in -1..=1 {
				if dx == 0 && dy == 0 do continue
				nx, ny := sx + dx, sy + dy
				if nx < 0 || ny < 0 || nx >= n || ny >= n do continue
				nb := ny*n + nx
				if w.lake[nb] > NO_LAKE*0.5 && w.next[nb] == i32(start) && w.flow[nb] > best_q {
					best_l, best_q = nb, w.flow[nb]
				}
			}
			if best_l >= 0 {
				lp := cell_pos(best_l%n, best_l/n, cell, half_side)
				q0 := max(w.flow[start], FAR_RIVER_MIN_FLOW)
				rw0 := continent_river_width(q0)
				append(&raw, Node{lp, w.lake[best_l], max(0.50*rw0, 22.0), clamp(3.5 + 0.05*rw0, 4.0, 9.0), q0, 0.002})
			}
		}

		cur := i32(start)
		steps := 0
		for cur >= 0 && steps < 4096 {
			c := int(cur)
			p := cell_pos(c%n, c/n, cell, half_side)
			q := max(w.flow[c], FAR_RIVER_MIN_FLOW)
			rw := continent_river_width(q)
			half := max(0.50*rw, 22.0)
			depth := clamp(3.5 + 0.05*rw, 4.0, 9.0)
			y := river_stage(w, c)

			r := w.next[c]
			grade := w.slope[c]
			if r >= 0 {
				rp := cell_pos(int(r)%n, int(r)/n, cell, half_side)
				ey := river_stage(w, int(r))
				grade = max(y - ey, 0)/max(linalg.length(rp - p), cell)
			}
			append(&raw, Node{p, y, half, depth, q, grade})

			if r < 0 {
				// The routing grid records the last land cell, leaving up
				// to half a cell between the ribbon and the actual shore.
				// Continue into the adjoining ocean, never across a closed basin.
				if r == -1 {
					x, z := c%n, c/n
					best, outlet := f32(-1e9), -1
					for o in OFFSETS {
						nx, nz := x + o.x, z + o.y
						if nx < 0 || nx >= n || nz < 0 || nz >= n do continue
						nb := nz*n + nx
						if w.area[nb] > 0 do continue
						dir := [2]f32{f32(o.x), f32(o.y)}
						score := -w.h[nb]*0.001 - linalg.length(dir)
						if len(raw) > 1 do score += linalg.dot(linalg.normalize0(p - raw[len(raw)-2].p), linalg.normalize0(dir))
						if score > best do best, outlet = score, nb
					}
					if outlet >= 0 {
						ep := cell_pos(outlet%n, outlet/n, cell, half_side)
						append(&raw, Node{ep, SEA_SURFACE, half*1.15, depth, q, y/cell})
					}
				}
				break
			}
			rc := int(r)
			if !is_riv[rc] {
				ep := cell_pos(rc%n, rc/n, cell, half_side)
				ey := river_stage(w, rc)
				append(&raw, Node{ep, min(y, ey), half*1.05, depth, q, grade})
				break
			}
			if in_deg[rc] >= 2 {
				ep := cell_pos(rc%n, rc/n, cell, half_side)
				eq := max(w.flow[rc], FAR_RIVER_MIN_FLOW)
				ew := max(0.50*continent_river_width(eq), 22.0)
				append(&raw, Node{ep, min(y, river_stage(w, rc)), ew, depth, eq, grade})
				break
			}
			cur = r
			steps += 1
		}
		if len(raw) < 2 do continue

		// Two passes of Chaikin corner-cutting smooth the 512 m cell path into natural curves.
		clear(&smooth)
		append(&smooth, ..raw[:])
		for _ in 0..<2 {
			clear(&tmp)
			append(&tmp, smooth[0])
			for i in 0..<len(smooth) - 1 {
				a, b := smooth[i], smooth[i + 1]
				for t in ([2]f32{0.25, 0.75}) {
					append(&tmp, Node{
						math.lerp(a.p, b.p, t),
						math.lerp(a.y, b.y, t),
						math.lerp(a.half, b.half, t),
						math.lerp(a.depth, b.depth, t),
						math.lerp(a.flow, b.flow, t),
						math.lerp(a.grade, b.grade, t),
					})
				}
			}
			append(&tmp, smooth[len(smooth) - 1])
			clear(&smooth)
			append(&smooth, ..tmp[:])
		}

		// Let long, gentle reaches wander between the grid centres. Pin
		// confluences and outlets, and always take the tangent before bending.
		is_head := in_deg[start] == 0 && w.lake[start] <= NO_LAKE*0.5
		prev := smooth[0].p
		along := f32(0)
		for &node, i in smooth {
			old := node.p
			along += linalg.length(old - prev)
			if i > 0 do node.y = min(smooth[i - 1].y, node.y)
			if i > 0 && i + 1 < len(smooth) {
				t := linalg.normalize0(smooth[i + 1].p - prev)
				taper := smoothstep(0, 4, f32(min(i, len(smooth) - 1 - i)))
				amp := min(4*node.half, 120) * taper * smoothstep(0.055, 0.001, node.grade)
				bend := fbm(f64(node.p.x), f64(node.p.y), 1300, 128, 2, world_seed + 6187)
				// A broad, slowly descending river has room to shift
				// between alternate banks on the alluvial floor. Measure
				// along the reach so bends survive a change of direction.
				free := taper*smoothstep(14, 36, node.flow)*smoothstep(0.018, 0.002, node.grade)
				shift := bend*amp
				if free > 0 {
					phase := fbm(f64(old.x), f64(old.y), 1800, 128, 2, world_seed + 6188)
					turn := math.sin(along*(2*math.PI/1040) + 2.6*phase)
					shift += free*min(node.half*3, 82)*turn
					node.half *= 1 + free*(0.24*turn*turn + 0.30*phase - 0.06)
				}
				node.p += [2]f32{-t.y, t.x}*shift
			}
			prev = old
			if is_head && i < 6 {
				smooth[i].half *= math.lerp(f32(0.25), 1.0, f32(i)/6.0)
			}
		}

		reach_id += 1
		for i in 0..<len(smooth) - 1 {
			a, b := smooth[i], smooth[i + 1]
			seg_len := max(linalg.length(b.p - a.p), 10.0)
			local_g := max((a.y - b.y)/seg_len, 0.5*(a.grade + b.grade))
			append(&fr.segs, Far_River_Seg{a.p, b.p, a.y, b.y, a.half, b.half, a.depth, b.depth, a.flow, b.flow, local_g, local_g, reach_id})
		}
	}

	index_reaches(&fr.rivers, fr.segs[:])
	index_ice(fr, w)
	sync.atomic_store_explicit(&far_rivers.ready_tag, tag, .Release)
}

// The old ice followed the same drainage as today's streams. Include
// dry reaches. The main arm rounds each bend, the smaller arms end on
// its centreline. Strength and half-width meet at the same point too.
Ice_Node :: struct {
	p: [2]f32,
	bed, strength, width: f32,
}
Ice_Reach :: struct { a, b: Ice_Node }
ICE_WALL_RADIUS :: 1840
ICE_RADIUS :: 2750

index_ice :: proc(fr: ^Far_Rivers, w: ^Continent_World) {
	clear(&fr.ice)
	up := make([]i32, w.n*w.n)
	defer delete(up)
	for &u in up do u = -1
	for r, c in w.next {
		if r < 0 || w.area[c] < 1.5 do continue
		if up[r] < 0 || w.area[c] > w.area[up[r]] do up[r] = i32(c)
	}
	point :: proc(w: ^Continent_World, c: int) -> [2]f32 {
		return ([2]f32{f32(c%w.n), f32(c/w.n)} + 0.5)*w.cell - f32(CONTINENT_SIDE/2)
	}
	node :: proc(w: ^Continent_World, up: []i32, c: int) -> Ice_Node {
		p := point(w, c)
		if u, d := up[c], w.next[c]; u >= 0 && d >= 0 {
			p = 0.5*p + 0.25*(point(w, int(u)) + point(w, int(d)))
		}
		ice := smoothstep(0.20, 0.86, w.glacial[c])*smoothstep(4, 32, w.area[c])*smoothstep(12, 140, w.fill[c])
		// A mapped, nearly level river has already built a floodplain.
		// A second grade through it gives the flow a competing channel.
		if d := w.next[c]; d >= 0 && w.flow[c] >= FAR_RIVER_MIN_FLOW {
			run := max(linalg.length(point(w, int(d)) - point(w, c)), 1)
			ice *= river_gorge((w.fill[c] - w.fill[d])/run)
		}
		width := 55 + 265*ice + 110*smoothstep(20, 110, w.area[c])
		return {p, w.fill[c], ice, width}
	}
	for r, c in w.next {
		if r < 0 || w.area[c] <= 4 || max(w.glacial[c], w.glacial[r]) <= 0.20 do continue
		a, b := node(w, up, c), node(w, up, int(r))
		if max(a.strength, b.strength) > 0 do append(&fr.ice, Ice_Reach{a, b})
	}
	index_reaches(&fr.troughs, fr.ice[:])
}

index_reaches :: proc(fr: ^Reach_Index, segments: []$T) {
	delete(fr.head)
	delete(fr.count)
	delete(fr.items)
	half_side := f32(CONTINENT_SIDE/2)
	// Build compact CSR 512x512 spatial index over all segments (padded for terraced valley walls & deltas).
	B := FAR_RIVER_N*FAR_RIVER_N
	fr.head = make([]i32, B)
	fr.count = make([]i32, B)
	bstep := f32(CONTINENT_SIDE)/f32(FAR_RIVER_N)

	seg_bounds :: #force_inline proc(s: $S, half_side, bstep: f32) -> (x0, y0, x1, y1: int) {
		a, b: [2]f32
		pad: f32
		when S == Far_River_Seg {
			a, b, pad = s.a, s.b, max(s.ha, s.hb)*5.5 + 380
		} else {
			a, b, pad = s.a.p, s.b.p, ICE_RADIUS
		}
		x0 = clamp(int(math.floor((min(a.x, b.x) - pad + half_side)/bstep)), 0, FAR_RIVER_N - 1)
		x1 = clamp(int(math.floor((max(a.x, b.x) + pad + half_side)/bstep)), 0, FAR_RIVER_N - 1)
		y0 = clamp(int(math.floor((min(a.y, b.y) - pad + half_side)/bstep)), 0, FAR_RIVER_N - 1)
		y1 = clamp(int(math.floor((max(a.y, b.y) + pad + half_side)/bstep)), 0, FAR_RIVER_N - 1)
		return
	}

	for s in segments {
		x0, y0, x1, y1 := seg_bounds(s, half_side, bstep)
		for by in y0..=y1 do for bx in x0..=x1 {
			fr.count[by*FAR_RIVER_N + bx] += 1
		}
	}
	running := i32(0)
	for b in 0..<B {
		fr.head[b] = running
		running += fr.count[b]
		fr.count[b] = 0
	}
	fr.items = make([]i32, int(running))
	for s, si in segments {
		x0, y0, x1, y1 := seg_bounds(s, half_side, bstep)
		for by in y0..=y1 do for bx in x0..=x1 {
			b := by*FAR_RIVER_N + bx
			fr.items[fr.head[b] + fr.count[b]] = i32(si)
			fr.count[b] += 1
		}
	}
}

// The published index is immutable. Both queries take metres from
// the survey origin and use the same bucket edges as index_reaches.
reaches_at :: #force_inline proc(idx: ^Reach_Index, p: [2]f32) -> []i32 {
	b := (p + f32(CONTINENT_SIDE/2))/f32(CONTINENT_SIDE/FAR_RIVER_N)
	if min(b.x, b.y) < 0 || max(b.x, b.y) >= FAR_RIVER_N || len(idx.count) == 0 do return nil
	i := int(b.y)*FAR_RIVER_N + int(b.x)
	return idx.items[idx.head[i]:][:idx.count[i]]
}

// Query the nearest smoothed continental river segment to known-world km (e, s).
// Returns distance (m), ribbon half-width (m), monotonic water surface y (m), depth (m),
// discharge (m³/s), local channel grade, direction toward the bank, and found.
// Empty buckets return immediately.
river_near_km :: proc(e, s: f32) -> (dist_m, half_m, river_y, depth_m, flow_m3s, grade: f32, bank: [2]f32, found: bool) {
	far_rivers_init()
	p := [2]f32{e*1000, s*1000}
	best_d2 := f32(1e18)
	for j in reaches_at(&far_rivers.rivers, p) {
		seg := far_rivers.segs[j]
		ab := seg.b - seg.a
		len2 := linalg.dot(ab, ab)
		t := clamp(linalg.dot(p - seg.a, ab)/len2, 0, 1) if len2 > 1e-3 else f32(0)
		q := seg.a + ab*t
		d := p - q
		d2 := linalg.dot(d, d)
		if d2 < best_d2 {
			best_d2 = d2
			bank = d
			half_m = math.lerp(seg.ha, seg.hb, t)
			river_y = math.lerp(seg.ya, seg.yb, t)
			depth_m = math.lerp(seg.da, seg.db, t)
			flow_m3s = math.lerp(seg.fa, seg.fb, t)
			grade = math.lerp(seg.sa, seg.sb, t)
			found = true
		}
	}
	if found {
		dist_m = math.sqrt(best_d2)
		bank /= max(dist_m, 0.01)
	}
	return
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

// The surveyed fall line and curvature, shared by the local erosion grid,
// camera height and visible terrain. Sample over most of a survey cell.
continental_flank :: proc(at: [2]f32) -> (gradient: [2]f32, curvature: f32) {
	d_km := f32(CONTINENT_CELL/1000.0)*0.85
	h_c := continent_bilerp(continent_world.h, at.x, at.y)
	h_l := continent_bilerp(continent_world.h, at.x - d_km, at.y)
	h_r := continent_bilerp(continent_world.h, at.x + d_km, at.y)
	h_u := continent_bilerp(continent_world.h, at.x, at.y - d_km)
	h_d := continent_bilerp(continent_world.h, at.x, at.y + d_km)
	mgx := (h_r - h_l)/(2*d_km*1000.0)
	mgz := (h_d - h_u)/(2*d_km*1000.0)
	curv_macro := clamp((0.25*(h_l + h_r + h_u + h_d) - h_c)/75.0, -1, 1)
	return {mgx, mgz}, curv_macro
}

// How far above the neighbouring valleys does the site stand? Use a
// wider circle than the fall line so the crest stays strong even where
// opposite slopes cancel. Keep depressions and low plains quiet.
alpine_exposure :: proc(at: [2]f32, h: f32) -> f32 {
	if h < 380 do return 0
	surround: f32
	ring :: [8][2]f32{
		{1.8, 0}, {-1.8, 0}, {0, 1.8}, {0, -1.8},
		{1.27, 1.27}, {-1.27, 1.27}, {1.27, -1.27}, {-1.27, -1.27},
	}
	for d in ring {
		surround += continent_bilerp(continent_world.h, at.x + d.x, at.y + d.y)
	}
	above := h - surround/8
	// A divide must taper to the valley before it can dam the
	// stream. At 512 m a single headwater cell drains 0.262 km².
	area := continent_bilerp(continent_world.area, at.x, at.y)
	drained := 1/math.sqrt(1 + max(area - 0.27, 0)*1.1)
	high := smoothstep(1050, 2350, h)
	return drained*smoothstep(380, 1150, h)*math.lerp(f32(0.48), 1, high)*smoothstep(-320, 150, above)
}

// Gradient noise on triangles. Unlike interpolated lattice values, a
// zero crossing has a slope even when it passes through a grid point.
alpine_wave :: proc(p: [2]f64, seed: u32) -> f32 {
	directions := [8][2]f32{
		{1, 0}, {0, 1}, {-1, 0}, {0, -1},
		{0.707107, 0.707107}, {-0.707107, 0.707107},
		{0.707107, -0.707107}, {-0.707107, -0.707107},
	}
	s := (p.x + p.y)*0.3660254037844386
	i, j := i32(math.floor(p.x + s)), i32(math.floor(p.y + s))
	unskew :: 0.2113248654051871
	t := f64(i + j)*unskew
	r := [2]f32{f32(p.x - f64(i) + t), f32(p.y - f64(j) + t)}
	mid := [2]i32{1, 0} if r.x > r.y else [2]i32{0, 1}
	v: f32
	for d in ([3][2]i32{{0, 0}, mid, {1, 1}}) {
		u := f32(d.x + d.y)*unskew
		a := r - [2]f32{f32(d.x) - u, f32(d.y) - u}
		w := max(0.5 - linalg.dot(a, a), 0)
		w *= w
		v += w*w*linalg.dot(directions[hash(i + d.x, j + d.y, seed) & 7], a)
	}
	return v*88
}

// Opposing faces meet on the zero contour. Each smaller notch cuts
// deeper on the parent divide and dies away on the apron below it.
// Rotate the finer scales so the notches cross the main wall.
alpine_relief :: proc(wx, wz, cell: f64, exposure: f32) -> f32 {
	if exposure <= 0 do return 0
	p := [2]f64{0.92*wx - 0.39*wz, 0.39*wx + 0.92*wz}/5650
	// Bend the divide off the noise lattice before cutting the spurs.
	a, _, _ := noise(wx/2250, wz/2250, world_seed + 6548)
	b, _, _ := noise(wx/2250, wz/2250, world_seed + 6549)
	p += [2]f64{f64(a), f64(b)}*0.14
	amp, parent := f32(910), f32(1)
	wavelength := f64(3050)
	dh: f32
	for i in 0..<6 {
		w := band(wavelength, cell)
		if w == 0 do break
		n := abs(alpine_wave(p, world_seed + 6570 + u32(i)))
		dh += w*amp*parent*(0.455 - n)
		parent = 1.05 - 0.73*min(n, 1)
		amp *= 0.377
		wavelength *= 0.46
		p = [2]f64{0.8*p.x - 0.6*p.y, 0.6*p.x + 0.8*p.y}/0.46
	}
	// Keep the troughs graded. Leave only a shallow cut in the
	// existing surface where two neighbouring shoulders fall away.
	return exposure*(0.60*dh + 0.40*(math.sqrt(dh*dh + 14400) - 120))*band(1000, cell)
}

// Use one drainage pattern on the surveyed hillside and its cut faces.
flank_gully :: #force_inline proc(wx, wz: f64, fall: [2]f32) -> f32 {
	return abs(strike_field(wx, wz, fall, 245, world_seed + 6130))
}

flank_rill :: #force_inline proc(wx, wz: f64, fall: [2]f32) -> f32 {
	return abs(strike_field(wx, wz, fall, 76, world_seed + 6620))
}

// Bimodal province-driven micro-relief below the 512 m macro cell size, fading smoothly to 0
// by `cell >= 512` so distant terrain matches the average of nearer terrain (ADR 0001).
// Alluvial plains, piedmont fans, deltas and flat playas stay razor-flat (~0 m), while slopes
// and uplands show distinct mesas/cuestas, strike-aligned hogbacks, karst dolines, domes or crags.
continental_relief :: proc(wx, wz, cell: f64, h, slope, sed: f32, prov: Province_Kind, st, gradient: [2]f32, exposure: f32) -> f32 {
	if h <= 0 || cell >= f64(CONTINENT_CELL) do return 0
	b1 := band(420, cell)
	b2 := band(160, cell)
	b3 := band(56, cell)
	alpine := alpine_relief(wx, wz, cell, exposure)
	if b1 <= 0 do return alpine

	shore := smoothstep(0, 16, h)
	// Strictly flat on alluvial floodplains, deltas, piedmont fans, and playa basins.
	flat_plain := smoothstep(4.5, 16.0, sed)*smoothstep(0.026, 0.008, slope)
	plain_keep := 1.0 - 0.94*flat_plain
	if plain_keep <= 0.02 do return 0

	amp: f32
	n := f32(0)
	#partial switch prov {
	case .Fold_Belt:
		// Sharp strike-aligned hogback & cuesta ribs on ridges and flanks.
		amp = (3.5 + 46.0*clamp(slope, 0, 0.78))*shore*plain_keep*smoothstep(0.010, 0.055, slope)
		if b1 > 0 {
			v := strike_field(wx, wz, st, 360, world_seed + 6110)
			r := (1 - abs(v))*2 - 1
			n += 0.56*b1*math.lerp(v, r, smoothstep(0.08, 0.36, slope))
		}
		if b2 > 0 {
			v := strike_field(wx, wz, st, 145, world_seed + 6114)
			r := (1 - abs(v))*2 - 1
			n += 0.30*b2*math.lerp(v, r, smoothstep(0.12, 0.45, slope))
		}
		if b3 > 0 do n += 0.14*b3*fbm(wx, wz, 56, cell, 2, world_seed + 6103)

	case .Sedimentary_Basin, .Flood_Basalt:
		// Stepped plateau benches, mesas, cuestas and sharp canyon rims.
		amp = (3.0 + 36.0*clamp(slope, 0, 0.72))*shore*plain_keep*smoothstep(0.010, 0.052, slope)
		if b1 > 0 {
			v := fbm(wx, wz, 420, cell, 2, world_seed + 6104)
			tier := v - 0.34*math.sin(2*math.PI*v*2.5)/2.5
			n += 0.62*b1*tier
		}
		if b2 > 0 {
			v := fbm(wx, wz, 160, cell, 2, world_seed + 6105)
			n += 0.26*b2*v
		}
		if b3 > 0 do n += 0.12*b3*fbm(wx, wz, 56, cell, 2, world_seed + 6103)

	case .Limestone_Karst:
		// Conical cockpit-karst hills and recessed sinkhole dolines.
		amp = (3.0 + 34.0*clamp(slope, 0, 0.72))*shore*plain_keep*smoothstep(0.008, 0.048, slope)
		if b1 > 0 {
			v := fbm(wx, wz, 380, cell, 2, world_seed + 6106)
			pit := -0.42*smoothstep(-0.18, -0.62, v)
			n += 0.58*b1*(v + pit)
		}
		if b2 > 0 do n += 0.28*b2*fbm(wx, wz, 160, cell, 2, world_seed + 6102)
		if b3 > 0 do n += 0.14*b3*fbm(wx, wz, 56, cell, 2, world_seed + 6103)

	case .Granite_Batholith, .Volcanic_Arc:
		// Bold exfoliation domes, volcanic barrancos and rugged alpine spurs.
		amp = (4.0 + 48.0*clamp(slope, 0, 0.80))*shore*plain_keep*smoothstep(0.010, 0.055, slope)
		if b1 > 0 {
			v := fbm(wx, wz, 400, cell, 2, world_seed + 6101)
			n += 0.54*b1*v
		}
		if b2 > 0 {
			v := fbm(wx, wz, 160, cell, 2, world_seed + 6102)
			r := (1 - abs(v))*2 - 1
			n += 0.32*b2*math.lerp(v, r, smoothstep(0.10, 0.42, slope))
		}
		if b3 > 0 do n += 0.14*b3*fbm(wx, wz, 56, cell, 2, world_seed + 6103)

	case .Craton_Shield:
		// Glaciated knobby roche-moutonnée bedrock swells along structural grain.
		amp = (3.0 + 32.0*clamp(slope, 0, 0.70))*shore*plain_keep*smoothstep(0.008, 0.050, slope)
		if b1 > 0 do n += 0.58*b1*strike_field(wx, wz, st, 340, world_seed + 6118)
		if b2 > 0 do n += 0.28*b2*fbm(wx, wz, 160, cell, 2, world_seed + 6102)
		if b3 > 0 do n += 0.14*b3*fbm(wx, wz, 56, cell, 2, world_seed + 6103)

	case: // .Coastal_Plain
		// Flat near marshes/deltas/fans; gentle interfluves & coastal dune ridges on dry uplands.
		amp = (1.6 + 18.0*clamp(slope, 0, 0.45))*shore*plain_keep*smoothstep(0.012, 0.060, slope)
		if b1 > 0 do n += 0.62*b1*fbm(wx, wz, 420, cell, 2, world_seed + 6108)
		if b2 > 0 do n += 0.26*b2*fbm(wx, wz, 160, cell, 2, world_seed + 6102)
		if b3 > 0 do n += 0.12*b3*fbm(wx, wz, 56, cell, 2, world_seed + 6103)
	}
	// Incise the flank between structural ribs. The narrow troughs run
	// down the surveyed slope and die out where the gradient vanishes.
	relief := amp*n
	grade := linalg.length(gradient)
	if grade > 0.07 && h > 65 && b1 > 0 {
		fall := gradient/grade
		high := smoothstep(65, 360, h)*smoothstep(0.07, 0.26, grade)
		gully := flank_gully(wx, wz, fall)
		depth := min(82*grade, 64)*high*plain_keep*band(350, cell)
		relief += depth*(1.6*min(gully, 0.94) - 0.65)
		// The steeper ribs above the ice line retain their smaller
		// channels where the fine relief of a plain would die out.
		if w := band(106, cell)*smoothstep(0.34, 0.86, grade)*exposure; w > 0 {
			rill := flank_rill(wx, wz, fall)
			alpine += w*(depth*(min(gully, 1) - 0.47) + 29*(min(rill, 1) - 0.41))
		}
	}
	return alpine + relief*(1 - 0.76*exposure)
}

river_gorge :: #force_inline proc(grade: f32) -> f32 {
	return smoothstep(0.005, 0.025, grade)
}

// Compute incised terraced river valley profile parameters for a river reach.
// Lowland rivers carve a broad flat alluvial terrace framed by sweeping valley bluffs;
// steep mountain rivers cut tighter incised canyon gorges.
@(private="file")
river_valley_profile :: #force_inline proc(rhalf, rgrade: f32, cell: f64) -> (eff_half, terrace_outer, valley_outer: f32) {
	eff_half = max(rhalf + min(f32(cell), 64)*0.71, f32(cell)*0.38)
	gorge := river_gorge(rgrade)
	terrace_mult := math.lerp(f32(2.35), f32(1.30), gorge)
	terrace_pad := math.lerp(f32(55.0), f32(20.0), gorge)
	terrace_outer = eff_half*terrace_mult + max(terrace_pad, f32(cell)*0.65)
	valley_outer = terrace_outer + max(eff_half*2.6, 165.0)
	return
}

// Apply smooth incised terraced river valley carving to terrain height `h`:
// lowers the active channel strictly under `ry - rdepth`, levels an alluvial floodplain terrace
// (only cutting down, never building artificial levees above surrounding ground), and rises up
// sweeping valley bluffs into undisturbed upland relief.
@(private="file")
river_valley_carve :: #force_inline proc(h, rdist, eff_half, terrace_outer, valley_outer, ry, rdepth: f32) -> f32 {
	if rdist >= valley_outer do return h
	bed := min(h, ry - rdepth)
	// Gentle terraced alluvial bench just above river stage (strictly <= undisturbed ground).
	bench_target := ry + 1.2 + 1.6*smoothstep(eff_half, terrace_outer, rdist)
	bench := min(h, bench_target)
	if rdist < terrace_outer {
		return math.lerp(bed, bench, smoothstep(eff_half*0.92, terrace_outer, rdist))
	}
	return math.lerp(bench, h, smoothstep(terrace_outer, valley_outer, rdist))
}

// Domain-warped province lookup breaking 512 m macro cell stairsteps into organic geological contacts.
far_province :: #force_inline proc(wx, wz: f64, at: [2]f32, cell: f64, fallback: Province_Kind) -> Province_Kind {
	wl := max(cell*3.0, 2_600.0)
	pw_x := fbm(wx, wz, wl, max(cell, 96.0), 2, world_seed + 6191)*0.68
	pw_z := fbm(wx, wz, wl, max(cell, 96.0), 2, world_seed + 6192)*0.68
	p := continent_province_km(at.x + pw_x, at.y + pw_z)
	return fallback if p == .Ocean_Floor else p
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
	rdist, rhalf, ry, rdepth, _, rgrade, _, near_riv := river_near_km(at.x, at.y)
	eff_half, terrace_outer, valley_outer := river_valley_profile(rhalf, rgrade, cell)
	if !near_lake || h >= ll {
		if h > 0 && cell < f64(CONTINENT_CELL) {
			sl := continent_bilerp(w.slope, at.x, at.y)
			sed := continent_bilerp(w.sediment, at.x, at.y)
			prov := far_province(wx, wz, at, cell, w.province[mc])
			st := continent_strike_km(at.x, at.y) if (prov == .Fold_Belt || prov == .Craton_Shield) else [2]f32{1, 0}
			riv_damp := smoothstep(eff_half*0.85, terrace_outer, rdist) if near_riv else f32(1)
			if near_lake do riv_damp *= smoothstep(0, 12, h - ll)
			gradient, _ := continental_flank(at)
			exposure := alpine_exposure(at, h)
			h += continental_relief(wx, wz, cell, h, sl, sed, prov, st, gradient, exposure)*riv_damp
			h = valley_section(at, h, cell)
		}
		if near_riv && rdist < valley_outer {
			h = river_valley_carve(h, rdist, eff_half, terrace_outer, valley_outer, ry, rdepth)
		}
	} else {
		h = min(h, ll - 2.0)
	}
	// Smooth offshore apron around formed island squares (whose edges sit at SEA_BED = -200 m).
	APRON :: 2000.0
	if d := island_apron(wx, wz); d < APRON {
		h = math.lerp(f32(SEA_BED), h, smoothstep(0, APRON, f32(d)))
	}
	return h
}

// Choose biome-matched true-color canopy species and crown height (metres) for a continental column
// at cell >= 8 m. Driven by `ev.canopy` plus riparian gallery corridors and 2-octave clumped groves
// so savannas, steppes and alpine timberlines cluster organically instead of scattering confetti.
@(private="file")
far_canopy :: proc(
	wx, wz, cell: f64,
	biome: Biome_Kind,
	canopy_target, riparian, temp, slope: f32,
	stand_n, grove_n, species_n: f32,
	r: u32,
) -> (leaf: Mat, height: i32, has: bool) {
	u := f32(r & 0xFFFF)/65536.0
	sp_fine := f32((r >> 16) & 0xFF)/256.0
	ht := f32((r >> 24) & 0xFF)/256.0
	steep_fade := 1.0 - smoothstep(0.48, 0.84, slope)
	if steep_fade <= 0.05 do return .Air, 0, false

	// Blend smoothly across LOD levels (8 -> 64 m) from fine individual crowns to coherent multi-km
	// ecological groves, keeping organic feathered edges and zero LOD ring seams.
	fine_w := clamp(1.0 - (f32(math.log2(cell)) - 3.0)/3.0, 0, 1)
	sp := clamp(0.5 + 0.44*species_n + (sp_fine - 0.5)*(0.26 + 0.44*fine_w), 0, 0.999)
	// Openings and mixed stands persist between rings. Use a common
	// grove at the scale of a clearing, leaving individual gaps to the hash.
	clearing := fbm(wx, wz, 240, cell, 2, world_seed + 6138)
	sp = clamp(sp + 0.32*clearing, 0, 0.999)
	clump := 0.38*stand_n + 0.43*grove_n + 0.72*clearing
	cover_test := 0.5 + 0.62*clump + (u - 0.5)*(0.20 + 0.35*fine_w)

	cover := canopy_target*steep_fade
	h_lo, h_hi := f32(10), f32(18)

	// Riparian gallery woods snaking through dry steppes, savannas and arid interiors.
	if riparian > 0.35 && (biome == .Arid_Desert || biome == .Badlands_Red_Desert || biome == .Sage_Shrubland || biome == .Dry_Woodland_Steppe || biome == .Temperate_Grassland || biome == .Savanna_Woodland) {
		cover = max(cover, (0.28 + 0.52*riparian)*steep_fade)
		h_lo, h_hi = 10, 19
		leaf = .Deep_Canopy if sp < 0.44 else .Alder_Leaves if sp < 0.78 else .Olive_Leaves
		if cover_test >= cover do return .Air, 0, false
		avg_h := math.lerp(h_lo, h_hi, math.lerp(0.5, ht, fine_w))
		return leaf, i32(math.round(avg_h)), true
	}

	if cover <= 0.02 do return .Air, 0, false

	#partial switch biome {
	case .Subalpine_Boreal:
		cover *= smoothstep(-2.0, 2.5, temp)
		h_lo, h_hi = 9, 16
		leaf = .Conifer_Needles if sp < 0.66 else .Pine_Needles if sp < 0.86 else .Birch_Leaves
	case .Cool_Temperate:
		h_lo, h_hi = 12, 21
		leaf = .Conifer_Needles if sp < 0.32 else .Deep_Canopy if sp < 0.60 else .Birch_Leaves if sp < 0.84 else .Alder_Leaves
	case .Temperate_Rainforest:
		h_lo, h_hi = 16, 27
		leaf = .Deep_Canopy if sp < 0.44 else .Conifer_Needles if sp < 0.74 else .Camellia_Leaves if sp < 0.90 else .Alder_Leaves
	case .Warm_Temperate:
		h_lo, h_hi = 13, 22
		leaf = .Deep_Canopy if sp < 0.38 else .Shii_Leaves if sp < 0.70 else .Olive_Leaves if sp < 0.88 else .Pine_Needles
	case .Subtropical_Forest:
		h_lo, h_hi = 14, 24
		leaf = .Deep_Canopy if sp < 0.46 else .Shii_Leaves if sp < 0.76 else .Camellia_Leaves if sp < 0.90 else .Scrub_Leaves
	case .Savanna_Woodland:
		h_lo, h_hi = 7, 13
		leaf = .Olive_Leaves if sp < 0.56 else .Pine_Needles if sp < 0.82 else .Scrub_Leaves
	case .Dry_Woodland_Steppe, .Temperate_Grassland:
		h_lo, h_hi = 6, 11
		leaf = .Olive_Leaves if sp < 0.46 else .Pine_Needles if sp < 0.80 else .Sage_Scrub
	case .Sage_Shrubland:
		h_lo, h_hi = 3, 6
		leaf = .Sage_Scrub if sp < 0.68 else .Olive_Leaves
	case .Wetland_Alluvial, .Delta_Marsh:
		h_lo, h_hi = 9, 17
		leaf = .Alder_Leaves if sp < 0.52 else .Deep_Canopy if sp < 0.82 else .Birch_Leaves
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
		c.under[k] = {body = .Sand, roof = 1e9}
		return SEA_BED
	}

	// Fast O(1) ocean early-out for coarse cells well below sea level (avoids climate/rock/fbm on ocean).
	h := continent_cubic(w.h, at.x, at.y)
	ll, near_lake := lake_level_near(at.x, at.y)
	if cell > COARSE && !near_lake && h < -40.0 {
		c.water[k], c.mat[k], c.floor[k] = SEA_SURFACE, .Sand, .Sand
		c.top[k] = min(i32(math.round(h)), SEA_LEVEL - 1)
		c.ground[k] = c.top[k]
		c.under[k] = {body = .Sand, roof = 1e9}
		return h
	}

	s := continent_ground_km(at.x, at.y)
	h = s.h
	lake_level := ll if near_lake else NO_LAKE

	// Smooth curved river corridor query from the exact same Chaikin segments drawn by continent_ribbon_build.
	rdist, rhalf, ry, rdepth, rflow, rgrade, bank, near_riv := river_near_km(at.x, at.y)
	eff_half, terrace_outer, valley_outer := river_valley_profile(rhalf, rgrade, cell)

	// At coarse LOD levels (cell >= 1024 m) covering multiple 512 m macro cells, check covered
	// subcells so continental lakes stay open under their GPU lake sheets.
	n := w.n
	step_km := f32(CONTINENT_SIDE/1000.0)/f32(n)
	if cell >= f64(CONTINENT_CELL*2) {
		half_cell_km := f32(cell/2000.0)
		x0 := clamp(int((at.x - half_cell_km + half_km)/step_km), 0, n - 1)
		x1 := clamp(int((at.x + half_cell_km + half_km)/step_km), 0, n - 1)
		y0 := clamp(int((at.y - half_cell_km + half_km)/step_km), 0, n - 1)
		y1 := clamp(int((at.y + half_cell_km + half_km)/step_km), 0, n - 1)
		lake_hits, total_hits := 0, 0
		best_lake_level := f32(NO_LAKE)
		best_lake_bed := f32(1e9)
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
			}
		}
		if lake_hits*2 >= max(total_hits, 1) && best_lake_level > NO_LAKE*0.5 {
			lake_level = best_lake_level
			h = min(h, best_lake_bed)
		}
	}

	gradient, curv_macro := continental_flank(at)

	// Domain-warped province breaks 512 m stairsteps into organic geological contact lines.
	prov := far_province(wx, wz, at, cell, s.province)

	// Smooth curved lake shoreline + bimodal province-driven sub-512 m relief + 4-neighbor exact gradient.
	is_lake := lake_level > NO_LAKE*0.5 && h < lake_level
	gx, gz := gradient.x, gradient.y
	talus: f32
	curv := curv_macro
	if !is_lake && h > 0 && cell < f64(CONTINENT_CELL) {
		river_damp := smoothstep(eff_half*0.85, terrace_outer, rdist) if near_riv else f32(1)
		lake_damp := smoothstep(0, 12, h - lake_level) if lake_level > NO_LAKE*0.5 else f32(1)
		damp := river_damp*lake_damp
		st := continent_strike_km(at.x, at.y) if (prov == .Fold_Belt || prov == .Craton_Shield) else [2]f32{1, 0}
		exposure := alpine_exposure(at, h)
		fr_c := continental_relief(wx, wz, cell, h, s.slope, s.sediment, prov, st, gradient, exposure)*damp
		// Estimate the slope of the finer detail with the local exposure fixed.
		dstep := max(cell, 28.0)
		fr_x0 := continental_relief(wx - dstep, wz, cell, h, s.slope, s.sediment, prov, st, gradient, exposure)*damp
		fr_x1 := continental_relief(wx + dstep, wz, cell, h, s.slope, s.sediment, prov, st, gradient, exposure)*damp
		fr_z0 := continental_relief(wx, wz - dstep, cell, h, s.slope, s.sediment, prov, st, gradient, exposure)*damp
		fr_z1 := continental_relief(wx, wz + dstep, cell, h, s.slope, s.sediment, prov, st, gradient, exposure)*damp
		gx += (fr_x1 - fr_x0)/f32(2*dstep)
		gz += (fr_z1 - fr_z0)/f32(2*dstep)
		face := [2]f32{gx, gz}
		h = valley_section(at, h + fr_c, cell, &face, &talus)
		gx, gz = face.x, face.y
		curv_micro := clamp((0.25*(fr_x0 + fr_x1 + fr_z0 + fr_z1) - fr_c)/max(f32(dstep)*0.22, 6.0), -1, 1)
		curv = clamp(curv_macro + 0.72*curv_micro, -1, 1)
	}

	// Smooth continuous incised terraced river valley: lowers riverbed strictly below the GPU river
	// ribbon, carves an alluvial terrace, and slopes up valley bluffs into upland terrain.
	in_channel := false
	clear_trees := false
	if !is_lake && near_riv && rdist < valley_outer {
		h_before := h
		h = river_valley_carve(h, rdist, eff_half, terrace_outer, valley_outer, ry, rdepth)
		// Add valley-bluff steepness contribution so river canyon walls expose real bedrock strata!
		if rdist >= eff_half && rdist < valley_outer && h_before > h + 0.5 {
			bluff_slope := (h_before - h)/max(valley_outer - eff_half, 40.0)*2.4
			gx += bluff_slope*bank.x
			gz += bluff_slope*bank.y
		}
		in_channel = rdist < rhalf*1.02
		clear_trees = rdist < max(rhalf*1.16 + 20.0, eff_half)
	}

	// Smooth offshore apron around formed island squares.
	APRON :: 2000.0
	if d := island_apron(wx, wz); d < APRON {
		h = math.lerp(f32(SEA_BED), h, smoothstep(0, APRON, f32(d)))
		if h < SEA_SURFACE do is_lake = false
	}

	// 1. Open ocean and submerged continental shelves (always populate c.under so mesh_columns never reads nil rocks).
	if !is_lake && h < SEA_SURFACE {
		c.water[k] = SEA_SURFACE
		c.top[k] = min(i32(math.round(h)), SEA_LEVEL - 1)
		c.ground[k] = c.top[k]
		m := Mat.Black_Sand if prov == .Volcanic_Arc || prov == .Flood_Basalt else Mat.Sand
		c.mat[k], c.floor[k] = m, m
		c.under[k] = {body = m, roof = 1e9}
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
		c.under[k] = {body = .Silt, roof = 1e9}
		return bed
	}

	// 3. Continental land: province rock, true local slope/aspect/curvature, continuous biome eval.
	rock: Mat
	if cell >= 256 {
		si := world_rocks.story_index[prov]
		lvl := rock_level(cell)
		idx := clamp(int(h - 0.5 - STACK_LO), 0, STACK_LEN - 1)
		rock = Mat.Granite if prov == .Granite_Batholith else world_rocks.tables[si][lvl][idx]
	} else {
		rock = rock_at_world(wx, wz, f64(h) - 0.5, cell)
	}
	c.under[k] = {body = rock, roof = 1e9}
	scree := MATERIALS[rock].loose if MATERIALS[rock].loose != .Air else rock
	gravel := FORMS[rock].gravel if FORMS[rock].gravel != .Air else Mat.Gravel

	local_steep := math.hypot(gx, gz)
	lat, _ := climate_latitude_km(at.x, at.y)
	temp_here := continent_sea_mean(lat) - LAPSE*max(h, 0)
	eq_sign := f32(-1) if lat >= 0 else f32(1)
	aspect_sun := clamp((gz*eq_sign)/max(local_steep, 0.04), -1, 1)

	// Smooth curved riparian influence from Chaikin segments + bilinear flow (eliminates 512 m river squares).
	rip_outer := max(terrace_outer*1.55, rhalf*4.2 + 210.0)
	riv_corridor := smoothstep(rip_outer, eff_half*0.85, rdist) if near_riv else f32(0)
	smooth_flow := continent_bilerp(w.flow, at.x, at.y)
	eff_flow := max(smooth_flow*0.55, rflow*riv_corridor)
	eff_sed := max(s.sediment, 14.0*smoothstep(terrace_outer*1.2, eff_half, rdist)) if near_riv else s.sediment

	ev := continent_biome_eval(
		h, local_steep, aspect_sun, curv, lake_level, eff_flow, eff_sed,
		temp_here, s.swing, s.rain, s.inland, lat, s.wave_exp, s.glacial,
		prov, wx, wz, cell,
	)

	// Break up biome boundaries at the scale of stands and groves.
	var_n := fbm(wx, wz, 14_000, cell, 2, world_seed + 6120)
	stand_n := fbm(wx, wz, 6_500, cell, 3, world_seed + 6122)
	grove_n := fbm(wx, wz, 1_100, cell, 2, world_seed + 6124)
	species_n := fbm(wx, wz, 4_200, cell, 3, world_seed + 6123)
	eco_n := 0.55*fbm(wx, wz, max(cell*10.0, 2_200.0), cell, 2, world_seed + 6135) +
		0.45*fbm(wx, wz, max(cell*3.5, 220.0), cell, 2, world_seed + 6136)
	active_biome := ev.secondary if (ev.blend > 0.02 && (0.5 + 0.5*eco_n) < ev.blend) else ev.primary

	// Leopold-Wolman braided gravel corridor on steep sediment-laden continental rivers.
	braid_thresh := 0.0125*math.pow(max(rflow, 1.0), -0.44)
	is_braided := near_riv && rgrade > braid_thresh*0.65 && h > 2.5
	braid_bar := is_braided && rdist < rhalf*2.4 + 34.0 && h < ry + 2.6 && (0.5 + 0.5*grove_n) > 0.36
	if braid_bar do clear_trees = true

	// Sheltered river-mouth wetland delta zone.
	in_delta := near_riv && rdist < rhalf*4.5 + 145.0 && h < 4.8 && s.inland < 3.5 && s.wave_exp < 0.48
	// Near-coast band for the 4 physical wave-exposure coastal regimes.
	near_coast := h < 14.0 && s.inland < 1.8

	// Steepness thresholds (aligned to true 3D local slope + aridity/elevation).
	rock_cliff := local_steep > 0.84 || (local_steep > 0.58 && h > 950) || (local_steep > 0.38 && ev.aridity < 0.32)
	scree_slope := local_steep > 0.46 && (temp_here < 7.5 || ev.aridity < 0.60 || h > 750)
	snow_here := active_biome == .Glacier_Snow || active_biome == .Glacier_Ice || ev.snow_frac > 0.48
	// Snow packs hollows and the shaded sides of a divide before
	// the wind-scoured rock edge. Steeper faces shed their cover.
	snow_hold := clamp(0.61 + 0.24*curv - 0.13*aspect_sun + 0.10*grove_n, 0.36, 0.95)
	snow_crest := local_steep > snow_hold
	glacier_here := (active_biome == .Glacier_Ice || (s.glacial > 0.30 && temp_here < 1.0 && curv > 0.06)) && local_steep < 0.44

	// Dryland riparian corridor: lush gallery woods and green/reed banks snaking through ochre steppe/desert.
	rip_strip := smoothstep(rip_outer, eff_half*0.85, rdist)*smoothstep(4.5, 22.0, rflow)*smoothstep(0.18, 0.03, local_steep) if near_riv else f32(0)
	dry_riparian := (rip_strip + 0.25*grove_n > 0.28 || (ev.riparian > 0.32 && near_riv && rdist < rip_outer)) &&
		(active_biome == .Arid_Desert || active_biome == .Badlands_Red_Desert || active_biome == .Sage_Shrubland || active_biome == .Dry_Woodland_Steppe || active_biome == .Temperate_Grassland || active_biome == .Savanna_Woodland)

	m: Mat
	allow_trees := false
	switch {
	case in_channel:
		m = gravel if (is_braided || rgrade > 0.008) else .Mudflat if (h < 3.0 && s.inland < 3.0) else .Silt

	case braid_bar:
		m = gravel if grove_n > -0.15 else .Sand

	// High alpine glaciers & permanent snowfields with dark craggy arêtes cutting through!
	case snow_here && snow_crest:
		m = rock if local_steep > 0.40 else scree
	case snow_here && glacier_here:
		m = .Glacier_Ice if (curv > 0.02 || grove_n > -0.18 || active_biome == .Glacier_Ice) else .Snow
	case snow_here:
		m = .Snow

	// Wave exposure and ice distinguish the four coastal regimes.
	case near_coast && s.glacial > 0.30 && local_steep > 0.14:
		// Regime 4: Glaciated dark rocky fjord walls plunging straight into deep water.
		m = rock if local_steep > 0.24 else .Lichen_Rock if temp_here < 7.0 else scree
	case near_coast && ((s.wave_exp > 0.55 && local_steep > 0.12) || (local_steep > 0.26 && h < 12.0)):
		// Regime 1: Exposed rocky headlands & wave-cut sea cliffs (zero sand ribbon).
		m = rock if local_steep > 0.20 else scree if h > 2.2 else .Shingle
	case in_delta || active_biome == .Tidal_Mudflat || active_biome == .Delta_Marsh || (near_coast && s.wave_exp < 0.25 && local_steep < 0.08 && h < 4.2):
		// Regime 2: Wave-sheltered estuaries, tidal mudflats & river-mouth bronze reed deltas.
		if h < 1.8 {
			m = .Mudflat
		} else {
			m = .Marsh_Reeds if grove_n > -0.30 else .Mudflat
			allow_trees = h > 2.4 && ev.canopy > 0.04
		}
	case active_biome == .Coast_Beach || (near_coast && s.wave_exp >= 0.25 && s.wave_exp <= 0.58 && local_steep < 0.09 && h < 4.5 && s.inland < 0.80 && ev.aridity < 1.35):
		// Regime 3: Moderate-wave depositional beaches & warm golden dune belts.
		sand := Mat.Black_Sand if prov == .Volcanic_Arc || prov == .Flood_Basalt else Mat.Sand
		m = sand if h < 2.2 else .Dune

	// True 3D exposed bedrock cliffs, escarpments, mesa walls & scree aprons.
	case talus > 0 && talus_depth(wx, wz, cell, talus, local_steep) > 0:
		m = scree
	case rock_cliff:
		m = .Red_Sandstone if (ev.aridity < 0.28 && prov == .Sedimentary_Basin) else rock
	case scree_slope:
		m = .Lichen_Rock if (temp_here < 6.5 && (prov == .Granite_Batholith || prov == .Craton_Shield || s.glacial > 0.25)) else scree

	// Riparian oasis corridor cutting visibly across drylands.
	case dry_riparian:
		m = .Marsh_Reeds if (rdist < rhalf*1.65 + 18.0 && grove_n < 0.10) else .Grass if stand_n > -0.35 else .Susuki
		allow_trees = true

	// Ecological biomes mapped to all 13 calibrated Earth materials.
	case active_biome == .Alpine_Tundra:
		m = .Snow if (ev.snow_frac > 0.24 && curv > 0.14 && aspect_sun < 0.05) else
			.Lichen_Rock if (curv < -0.10 || local_steep > 0.22 || stand_n < -0.20) else
			.Tundra_Heath

	case active_biome == .Badlands_Red_Desert:
		m = .Alkali_Flat if (curv > 0.24 && s.sediment > 4 && local_steep < 0.03) else
			.Red_Sandstone_Scree if (local_steep > 0.18 || curv < -0.18) else
			.Red_Earth if grove_n > -0.28 else
			.Steppe_Earth

	case active_biome == .Arid_Desert:
		m = .Alkali_Flat if (s.slope < 0.012 && s.sediment > 6 && stand_n < -0.05) else
			.Sand if stand_n > 0.18 else
			.Red_Earth if (prov == .Sedimentary_Basin && var_n > 0.15) else
			.Steppe_Earth if grove_n > -0.25 else
			scree

	case active_biome == .Sage_Shrubland:
		m = .Steppe_Earth if (curv < -0.14 || stand_n < -0.28) else
			.Dry_Grass if grove_n > 0.26 else
			.Sage_Scrub
		allow_trees = true

	case active_biome == .Dry_Woodland_Steppe:
		m = .Steppe_Earth if (curv < -0.18 && ev.aridity < 0.32) else
			.Sage_Scrub if stand_n < -0.22 else
			.Dry_Grass
		allow_trees = true

	case active_biome == .Temperate_Grassland:
		m = .Susuki if (curv > 0.14 || grove_n > 0.30) else
			.Steppe_Earth if (stand_n < -0.40 && ev.aridity < 0.52) else
			.Dry_Grass
		allow_trees = true

	case active_biome == .Savanna_Woodland:
		m = .Sage_Scrub if (aspect_sun > 0.35 && stand_n < -0.10) else
			.Susuki if (curv > 0.15 || aspect_sun < -0.35) else
			.Dry_Grass
		allow_trees = true

	case active_biome == .Wetland_Alluvial:
		m = .Marsh_Reeds if (curv > 0.08 || stand_n < -0.12) else .Grass if grove_n > -0.20 else .Susuki
		allow_trees = true

	case active_biome == .Subalpine_Boreal:
		m = .Lichen_Rock if (curv < -0.18 && local_steep > 0.18) else
			.Tundra_Heath if (stand_n > 0.10 || temp_here < 3.5) else
			.Litter
		allow_trees = true

	case active_biome == .Cool_Temperate:
		m = .Susuki if (aspect_sun > 0.38 && stand_n > 0.25) else .Grass if stand_n > 0.18 else .Litter
		allow_trees = true

	case active_biome == .Temperate_Rainforest || active_biome == .Subtropical_Forest:
		m = .Litter if stand_n < 0.25 else .Grass
		allow_trees = true

	case: // .Warm_Temperate
		m = .Dry_Grass if (aspect_sun > 0.45 && ev.aridity < 0.95) else .Litter if stand_n < 0.15 else .Grass if stand_n < 0.45 else .Susuki
		allow_trees = true
	}

	top := i32(math.round(h))
	c.water[k] = ry if in_channel else NO_WATER
	c.top[k] = top
	c.ground[k] = top
	c.mat[k] = m
	c.floor[k] = m

	// Biome-matched true-color canopy for far column levels (s >= 8 m), suppressed only on active
	// river channels & braided gravel bars.
	if allow_trees && !clear_trees && cell >= 8 {
		r := hash(i32(math.floor(wx/cell)), i32(math.floor(wz/cell)), world_seed + 6160 + u32(level))
		rip_boost := ev.riparian if !dry_riparian else max(ev.riparian, 0.72)
		if leaf, canopy_h, ok := far_canopy(wx, wz, cell, active_biome, ev.canopy, rip_boost, temp_here, local_steep, stand_n, grove_n, species_n, r); ok {
			fine_w := clamp(1.0 - (f32(math.log2(cell)) - 3.0)/3.0, 0, 1)
			lift := i32(math.round(math.lerp(f32(9), f32(canopy_h), fine_w)))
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
// covering all continental lakes (`w = 2 + depth`) and major rivers (from `far_rivers.segs`,
// aligned identically with `far_column`'s smooth carved channel troughs).
// Matches `vs_river` / `fs_water` in shaders.metal.
continent_ribbon_build :: proc() -> [dynamic][4]f32 {
	out := make([dynamic][4]f32, 0, 32768)
	w := &continent_world
	if !w.ready do return out
	far_rivers_init()

	n := w.n
	cell := w.cell
	half_side := f32(CONTINENT_SIDE/2.0)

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

	// 2. Major continental rivers: emit smooth triangle strips directly from `far_rivers.segs`.
	// Each vertex sits at `y = seg.ya/yb` (exact surface elevation the terrain channel was carved around),
	// slightly widened (`*1.08`) so edges tuck smoothly under the sloping carved riverbanks.
	segs := far_rivers.segs[:]
	i := 0
	for i < len(segs) {
		rid := segs[i].reach
		j := i + 1
		for j < len(segs) && segs[j].reach == rid do j += 1
		m := j - i + 1
		for k in 0..<m {
			p := segs[i + k].a if k < m - 1 else segs[j - 1].b
			y := segs[i + k].ya if k < m - 1 else segs[j - 1].yb
			half := (segs[i + k].ha if k < m - 1 else segs[j - 1].hb)*1.08
			depth := segs[i + k].da if k < m - 1 else segs[j - 1].db
			pa := segs[i + max(k - 1, 0)].a
			pb := segs[i + min(k, j - i - 1)].b
			dir := linalg.normalize0(pb - pa)
			if dir == {} do dir = {1, 0}
			side := [2]f32{-dir.y, dir.x}*half
			surf := y if y > SEA_SURFACE + 0.1 else SEA_SURFACE + 0.02
			ww := 2.0 + clamp(depth, 1.5, 6.0)
			lp := p - side
			rp := p + side
			ribbon_pair(&out, k == 0, {lp.x, surf, lp.y, ww}, {rp.x, surf, rp.y, ww})
		}
		i = j
	}
	return out
}

// Match the island RGBA16F map so the sea and reflection shaders can
// also read depth, wave exposure and albedo outside island regions.
// Each continental pixel averages a 2x2 group of 512 m cells.
continent_lifted_grid :: proc() -> (n: int, data: [][4]f16) {
	w := &continent_world
	if !w.ready || len(w.lifted) == 0 do return 0, nil
	n = w.n / 2
	data = make([][4]f16, n*n)
	albedo: [Biome_Kind]f32
	for b, k in BIOMES do albedo[k] = linear_luma(b.natural*b.natural)
	albedo[.Ocean] = 0.03
	wn := w.n
	#no_bounds_check for y in 0..<n {
		y2 := y*2
		row0, row1 := y2*wn, (y2 + 1)*wn
		dst := y*n
		for x in 0..<n {
			x2 := x*2
			sum: [4]f32
			for c in ([4]int{row0 + x2, row0 + x2 + 1, row1 + x2, row1 + x2 + 1}) {
				sum += [4]f32{w.lifted[c], w.h[c], w.wave_exp[c], albedo[w.biome[c]]}
			}
			for v, i in sum do data[dst + x][i] = f16(v*0.25)
		}
	}
	return
}
