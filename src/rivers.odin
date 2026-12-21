package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"

// Rivers. The simulation says where water runs and how much; this file turns that into
// channels a person can stand beside. Each stream is traced down the drainage network,
// smoothed and given a slight wander. Its width comes from the water it carries, and its
// bank level comes from the filled surface the water ran down, so it only ever falls
// toward the sea. The generator cuts bed, banks and a strip of valley floor along the
// line. Near the player the water in the channel is simulated (water.odin); beyond that
// it is a ribbon drawn at the true water level. Where the
// channel turns, the outside bank is cut steep and the inside builds a gravel bar. Where
// the ground is steep, the stream drops from pool to pool, and where it is steeper still across a
// strong bed, it falls (`falls_make`).

FREEBOARD   :: 0.4   // metres from the water up to the bank top
MOUTH_BANK  :: -1    // bank level where a channel runs on under the sea
RIVER_REACH :: 96    // metres from a channel beyond which the ground is never touched
BUCKET      :: 64    // metres; segments are filed by the squares they can affect
FLOOD       :: 20    // how many times the mean flow a flood that scours a plunge pool carries (a guess)
FALL_STEEP  :: 0.3   // a stream steeper than this over 30 m falls where a strong bed holds a lip
FALL_AREA   :: 120_000   // m² a stream must drain to wear a fall back into a gorge; a smaller one hangs and runs down the face (Crosby & Whipple 2006: knickpoints stall at 0.1 to 1 km²)
// m² of land that must drain through a cell before a stream runs there. On Japan's humid forested
// hills a stream with water in it drains a hectare or less (a first-order catchment of 0.84 ha at
// Hitachi Ohta, Sidle et al. 2000; a second-order one of 2.3 ha on granite, Fujimoto et al. 2016),
// finer than the 16 m land shows: on real islands and ours alike, at 0.01 to 0.03 km² half or more
// of the cells a stream would run in lie in a hollow across its flow, and below 0.01 fewer than half
// (interesting-world/notes/real-hydrology.md). So streams begin at 0.02 km². CHANNEL_AREA stays the
// land's valleys, as the real islands were measured.
HEAD_AREA   :: 20_000
SPRING_AREA :: 5_000    // m² of land above a contact that feeds a spring, a quarter of what starts a stream (a guess)
// The rocks that pass water, through their pores or joints, have this trait in TRAITS (gen.odin);
// the others hold it (after the ranges in Freeze and Cherry, Groundwater, 1979, from memory):
// sandstone and grit, jointed limestone, lava flows broken by their joints and the cinders and
// pumice between them. Mudstone and siltstone hold it, as does stiff lava.
PASSES :: bit_set[Trait]{.Passes}
FALL_MIN    :: 2.5   // metres: a drop taller than this is a fall with water of its own; a step pool's steps of a block or two are not

River_Point :: struct {
	p:    [2]f32,   // x, z
	bank: f32,      // elevation of the bank top
	area: f32,      // land draining through here, m²
	flow: f32,      // water reaching here, m³/s
	flood: f32,     // high water above bank level
	deposit, gravel: f32, // recent alluvium and its coarse part, metres
}

Segment :: struct {
	a, b:           [2]f32,
	bank_a, bank_b: f32,
	half_a, half_b: f32,   // half the channel width
	bed_a, bed_b:   f32,   // half the width of the bed of stones the floods keep bare, the channel in it
	bend_a, bend_b: f32,   // how sharply the channel turns: -1 hard right to 1 hard left, looking downstream
	drop:           f32,   // how far the water drops at the downstream end
	pool:           f32,   // how much deeper than the channel a fall has scoured the bed at the upstream end
	gorge:          bool,  // it runs in the gorge a fall cut, whose walls rise from the water
	old_a, old_b:   [2]f32, // channel before lateral erosion
	moved:          bool,
	rise_a, rise_b: f32, // seasonal rise of the surface, in metres
	flow:           f32, // reach discharge, m³/s (for D7 upstream supply & steady-state init)
}

// A place on a river bank, for choosing where to start.
Spot :: struct {
	p:    [3]f32,
	yaw:  f32,   // facing downstream
	stream: [2]f32, // centre of the channel beside the bank
	rank: f32,   // mean flow, or negative distance inland on a dry island
}

Drop :: struct { lip, dir: [2]f32, top, foot, half, speed, flow: f32, feature: int }   // where the water leaves the lip, which way and how fast, and the levels it falls between

River_Seg_Fast :: struct {
	min_x, max_x, min_z, max_z: f32,   // segment AABB padded by max(half_a, half_b) + 1e-3
	ax, az, abx, abz, ab2, mh:  f32,   // inline segment geometry to avoid random Segment reads on rejects
	flags:                      u32,   // bit 0: moved, bit 1: drop > FALL_MIN
}

// Slice ranges into `rivers.falls_curved` for one waterfall, so Stage 2 can scale each fall's
// primary curtain, parallax veil, and impact foam live by coupled SWE discharge.
Fall_Range :: struct {
	drop_index:  i32,
	sheet_first: u32,
	sheet_count: u32,
	veil_first:  u32,
	veil_count:  u32,
	foam_first:  u32,
	foam_count:  u32,
	height:      f32,
	design_q:    f32,
}

Rivers :: struct {
	stream:       []bool,   // a traced channel passes through this land cell
	segments:     [dynamic]Segment,
	buckets:      [][dynamic]i32,   // `side` to a side of the region (fallback for unit tests)
	fast_off:     []i32,
	fast_ids:     []i32,            // 4 B per bucket reference (12x smaller than duplicating geometry per bucket)
	fast_segs:    []River_Seg_Fast, // 44 B once per segment
	side:         int,
	ribbon:       [dynamic][4]f32,   // the water surface as one triangle strip: x, y, z relative to the region's middle, and -1 to 1 across the channel or 2 + depth in a lake
	ribbon_flow:  [dynamic][4]f32,   // parallel to `ribbon`: flow_x, flow_z (m/s), depth (m), slope_churn (0..1)
	rise:         [dynamic]f32,      // same order as the ribbon, ending before the lakes
	spots:        [dynamic]Spot,
	falls:        [dynamic]Water_Quad,   // legacy falling water, relative to the region's middle (preserved for forming_test GOLDEN)
	falls_curved: [dynamic]Water_Quad,   // curved 3D bowed waterfall ribbons + parallax veil + impact-foam rings
	falls_ranges: [dynamic]Fall_Range,   // per-drop ranges in `falls_curved`
	drops:        [dynamic]Drop,         // each fall, for the spray it throws and SWE lip-to-pool coupling
}

// A channel's width grows as the root of its flow and its depth as the flow to the power 0.4
// (Leopold and Maddock). Before local variation, a brook is at least a block wide,
// a stream carrying 63 L/s is 3.5 m wide and one carrying 410 L/s is 9 m wide.
// On continental tiles, width is uncapped past 28 m so major continental rivers grow naturally
// into wide alluvial river belts (>= 32 m wide).
BELT_HALF :: 16.0   // half-width (m) above which continental rivers form grid-carved river belts (>= 32 m wide)
river_half :: proc(flow: f32) -> f32 {
	if region != nil && region.on_continent {
		if flow <= 4 do return 0.5*clamp(14*math.sqrt(max(flow, 0)), 1, 28)
		return 0.5*min(28 + 5.8*(math.sqrt(flow) - 2), 1200)
	}
	return 0.5*clamp(14*math.sqrt(flow), 1, 28)
}

river_depth :: proc(half: f32) -> f32 {
	if region != nil && region.on_continent && half >= BELT_HALF {
		return clamp(2.1*math.pow(2*half/14, 0.55), 2.5, 14)
	}
	return 2.1*math.pow(2*half/14, 0.8)
}

river_bed :: proc(area: f32) -> f32 {
	if region != nil && region.on_continent {
		return 0.5*min(6.4*math.pow(max(area, 0)/1e6, 0.35), 800)
	}
	return 0.5*min(6.4*math.pow(area/1e6, 0.35), 56)
}

// A point off the channel reads the first stream or lake it drains to. The
// channel grid includes spring brooks smaller than the valley threshold.
stream_flow :: proc(c: int) -> f32 {
	g := land.grid
	if g.sea[c] do return 0
	for k := c; k >= 0; k = int(g.next[k]) {
		if rivers.stream[k] || land.lake[k] > 0 do return land.flow[k]
	}
	return 0
}

// Which way a mouth continues through shoals to the open sea. Flood the
// deep sea from the rim first. Then work back through shallow water, charging
// for distance and the depth of sediment in the way. A closed basin gets
// no route. Never cut a dry saddle on the strength of a sea flag.
sea_routes :: proc(g: ^Grid) -> (cost: []f32, next: []i32) #no_bounds_check {
	n := g.n
	cost = make([]f32, n*n)   // unseen 0, deep 1, shoals >1
	next = make([]i32, n*n)
	sea_routes_into(g, cost, next)
	return
}

@(private="file")
sea_routes_into :: proc(g: ^Grid, cost: []f32, next: []i32) #no_bounds_check {
	n := g.n
	dm := fast_div_make(n)
	deep := make([dynamic]i32, 0, min(n*n, max(n*n/2, 4096)), context.temp_allocator)
	heap_clear(&g.heap)
	TOE :: -2.5   // favour water below the foot of the beach
	sea := raw_data(g.sea)
	z_raw := raw_data(g.z)
	cost_raw := raw_data(cost)
	next_raw := raw_data(next)
	// Visit the four border edges in exact ascending cell order.
	for x in 0..<n do if sea[x] {
		cost_raw[x] = 1
		append(&deep, i32(x))
	}
	for y in 1..<n - 1 {
		c0 := y*n
		if sea[c0] {
			cost_raw[c0] = 1
			append(&deep, i32(c0))
		}
		c1 := c0 + n - 1
		if sea[c1] {
			cost_raw[c1] = 1
			append(&deep, i32(c1))
		}
	}
	if n > 1 {
		base := (n - 1)*n
		for x in 0..<n do if sea[base + x] {
			cost_raw[base + x] = 1
			append(&deep, i32(base + x))
		}
	}
	offsets := OFFSETS
	for i := 0; i < len(deep) || g.heap.n > 0; {
		c: int
		if i < len(deep) {
			c = int(deep[i])
			i += 1
		} else {
			item := heap_pop(&g.heap)
			c = int(item.c)
			if cost_raw[c] < item.h do continue
		}
		cx, cz := fast_divmod(c, dm)
		cc := cost_raw[c]
		is_deep := cc == 1
		for o, k in offsets {
			x, z := cx + o.x, cz + o.y
			if x < 0 || z < 0 || x >= n || z >= n do continue
			j := z*n + x
			if !sea[j] || cost_raw[j] == 1 do continue
			if is_deep && z_raw[j] < SHORE_BASE {
				cost_raw[j] = 1
				append(&deep, i32(j))
				continue
			}
			d := cc + (1 + max(z_raw[j] - TOE, 0))*(1 if k < 4 else 1.4142)
			if cost_raw[j] != 0 && cost_raw[j] <= d do continue
			cost_raw[j], next_raw[j] = d, i32(c)
			heap_push(&g.heap, {d, i32(j)})
		}
	}
	return
}

rivers_index_build :: proc() #no_bounds_check {
	side := rivers.side
	nb := side*side
	segs := rivers.segments[:]
	n_segs := len(segs)
	rivers.fast_off = make([]i32, nb + 1)
	rivers.fast_segs = make([]River_Seg_Fast, n_segs)
	fsegs := raw_data(rivers.fast_segs)
	offs := raw_data(rivers.fast_off)
	rim := f32(region.size/2)
	// Pass 1: build per-segment compact geometry once and count bucket references.
	for i in 0..<n_segs {
		s := &segs[i]
		mh := max(s.half_a, s.half_b)
		pad := mh + 1e-3
		ab := s.b - s.a
		flags := u32(1 if s.moved else 0) | u32(2 if s.drop > FALL_MIN else 0)
		sx0, sx1 := min(s.a.x, s.b.x), max(s.a.x, s.b.x)
		sz0, sz1 := min(s.a.y, s.b.y), max(s.a.y, s.b.y)
		fsegs[i] = {
			min_x = sx0 - pad, max_x = sx1 + pad,
			min_z = sz0 - pad, max_z = sz1 + pad,
			ax = s.a.x, az = s.a.y,
			abx = ab.x, abz = ab.y, ab2 = ab.x*ab.x + ab.y*ab.y,
			mh = mh, flags = flags,
		}
		bx0 := max(int(sx0 - RIVER_REACH + rim)/BUCKET, 0)
		bx1 := min(int(sx1 + RIVER_REACH + rim)/BUCKET, side - 1)
		bz0 := max(int(sz0 - RIVER_REACH + rim)/BUCKET, 0)
		bz1 := min(int(sz1 + RIVER_REACH + rim)/BUCKET, side - 1)
		for bz in bz0..=bz1 {
			row := bz*side
			for bx in bx0..=bx1 do offs[row + bx + 1] += 1
		}
	}
	total := i32(0)
	for i in 0..<nb {
		c := offs[i + 1]
		offs[i + 1] = total + c
		total += c
	}
	rivers.fast_ids = make([]i32, int(total))
	if total > 0 {
		wpos := make([]i32, nb, context.temp_allocator)
		copy(wpos, rivers.fast_off[:nb])
		wptr := raw_data(wpos)
		ids := raw_data(rivers.fast_ids)
		// Pass 2: scatter segment ids into CSR buckets in exact ascending id order.
		for i in 0..<n_segs {
			s := &segs[i]
			sx0, sx1 := min(s.a.x, s.b.x), max(s.a.x, s.b.x)
			sz0, sz1 := min(s.a.y, s.b.y), max(s.a.y, s.b.y)
			bx0 := max(int(sx0 - RIVER_REACH + rim)/BUCKET, 0)
			bx1 := min(int(sx1 + RIVER_REACH + rim)/BUCKET, side - 1)
			bz0 := max(int(sz0 - RIVER_REACH + rim)/BUCKET, 0)
			bz1 := min(int(sz1 + RIVER_REACH + rim)/BUCKET, side - 1)
			id := i32(i)
			for bz in bz0..=bz1 {
				row := bz*side
				for bx in bx0..=bx1 {
					bidx := row + bx
					p := wptr[bidx]
					wptr[bidx] = p + 1
					ids[p] = id
				}
			}
		}
	}
}

rivers_trace :: proc() {
	g := land.grid
	n := g.n
	rivers.side = int(region.size)/BUCKET
	point :: proc(g: ^Grid, c: i32) -> River_Point {
		p := [2]f32{f32(int(c)%g.n) + 0.5, f32(int(c)/g.n) + 0.5} + g.jitter[c]
		q := p*g.d - f32(region.size/2)
		if land.hydro[c].spring > 0 {
			at, _, _, _ := spring_site(g, int(c))
			q = {f32(at.x), f32(at.y)}
		}
		h := land.hydro[c]
		return {q, g.fill[c], g.area[c], land.flow[c], h.flood, h.deposit, h.coarse*h.deposit}
	}

	// A stream runs where enough land drains, unless its water sinks into a crater floor
	// before it gathers: there the ground stays dry. It ends at a lake, and a new one leaves
	// from the lake's outlet.
	stream := rivers.stream if len(rivers.stream) == n*n else sparse_make(bool, n*n)
	rivers.stream = stream
	feeders := sparse_make(u8, n*n)
	defer sparse_free(feeders)
	for c in g.order {
		r := g.next[c]
		if g.area[c] >= HEAD_AREA && land.flow[c] > 0 && land.lake[c] == 0 && (r == -1 || r == ONWARD || (r >= 0 && (stream[r] || land.lake[r] > 0))) {
			stream[c] = true
			if r >= 0 do feeders[r] += 1
		}
	}
	// Springs (foundations/water.md, D6). Rain soaks down through a bed that passes water until
	// it meets one that does not, and comes out along the contact. Where the contact crosses a
	// valley side in a hollow, with enough land above to feed it, a brook starts there and runs
	// down to the stream below; on dry ground nearby the same hollow carries no water.
	springs := 0
	for c in g.order do if !stream[c] && land.hydro[c].spring > 0 {
		at, _, under, _ := spring_site(g, int(c))
		// Closely spaced seepage still supplies the ground and stream.
		// Name one head along a stretch of the same contact.
		near := false
		for f in region.features[len(region.features) - springs:] do near ||= math.hypot(f.at.x - at.x, f.at.y - at.y) < 150
		if near do continue
		append(&region.features, Feature{kind = .Spring, at = at, size = land.hydro[c].spring, level = g.z[c], cause = -1,
			measured = {{"km² of land above it feeding it", g.area[c]/1e6}, {"strength of the bed it rises from", MATERIALS[under].strength}, {}}})
		springs += 1
		for k := int(c); k >= 0 && !stream[k] && land.lake[k] == 0; k = int(g.next[k]) {
			stream[k] = true
			if g.next[k] >= 0 do feeders[g.next[k]] += 1
		}
	}
	fmt.printfln("springs: %d, where a bed that passes water lies on one that holds it, in a hollow on a valley side", springs)
	cost := sparse_make(f32, n*n)
	out := sparse_make(i32, n*n)
	sea_routes_into(g, cost, out)
	if region.on_continent do tile_floodplains(g, cost)
	else do floodplains(g, cost)
	defer { sparse_free(cost); sparse_free(out) }   // reach_build clears the temporary allocator
	closed := 0
	points: [dynamic]River_Point
	defer delete(points)
	for c in g.order {
		if !stream[c] || feeders[c] == 1 do continue   // a reach begins at a spring or below a confluence
		clear(&points)
		at, under := c, f32(1e6)   // the outlet stream of a lake keeps its water under the lake's
		cx, cz := int(c)%n, int(c)/n
		for o in OFFSETS {
			nx, nz := cx + o.x, cz + o.y
			if nx >= 0 && nz >= 0 && nx < n && nz < n {
				if k := nz*n + nx; land.lake[k] > 0 && g.next[k] == c do under = region.features[land.lake[k] - 1].level + FREEBOARD - 0.2
			}
		}
		for {
			append(&points, point(g, at))
			r := g.next[at]
			if r >= 0 && land.lake[r] > 0 {   // into a lake, at its level
				append(&points, River_Point{point(g, r).p, min(g.fill[r], region.features[land.lake[r] - 1].level + FREEBOARD), g.area[r], land.flow[r], 0, 0, 0})
				break
			}
			if r == ONWARD {
				// Inland continental tile exit: continue smoothly half a cell past the rim at true bank level (never MOUTH_BANK!).
				last_p := points[len(points) - 1]
				dir := [2]f32{}
				if len(points) >= 2 do dir = linalg.normalize0(last_p.p - points[len(points) - 2].p)
				if dir == {} {
					ax, az := int(at)%n, int(at)/n
					if ax == 0 do dir.x = -1
					else if ax == n - 1 do dir.x = 1
					if az == 0 do dir.y = -1
					else if az == n - 1 do dir.y = 1
					dir = linalg.normalize0(dir)
				}
				out_bank := min(last_p.bank, max(tile_outward_h(g, int(at)%n, int(at)/n), last_p.bank - 0.5))
				append(&points, River_Point{last_p.p + dir*(0.5*g.d), out_bank, last_p.area, last_p.flow, last_p.flood, last_p.deposit, last_p.gravel})
				break
			}
			if r < 0 {
				// The mouth. The first sea cell is often only ankle deep, so carry on down
				// the sea bed past the last place a beach can build over it. The
				// channel is cut through the shallows and the sea fills it.
				ax, az := int(at)%n, int(at)/n
				cell, best := -1, f32(ANY)
				for o in OFFSETS {
					nx, nz := ax + o.x, az + o.y
					if nx < 0 || nz < 0 || nx >= n || nz >= n do continue
					j := nz*n + nx
					if !g.sea[j] do continue
					d := cost[j] if cost[j] > 0 else f32(ANY)
					if cell < 0 || d < best || d == best && g.z[j] < g.z[cell] do cell, best = j, d
				}
				if cell >= 0 && cost[cell] == 0 && g.area[at] >= HEAD_AREA do closed += 1
				for cell >= 0 {
					append(&points, River_Point{([2]f32{f32(cell%n), f32(cell/n)} + 0.5)*g.d - f32(region.size/2), MOUTH_BANK, g.area[at], land.flow[at], 0, 0, 0})
					if cost[cell] <= 1 do break
					cell = int(out[cell])
				}
				break
			}
			at = r
			if feeders[at] != 1 {
				// Share the meeting point and stage. The combined discharge
				// and flood bed begin on the reach leaving this junction.
				end := point(g, at)
				up := points[len(points) - 1]
				end.area, end.flow, end.deposit, end.gravel = up.area, up.flow, up.deposit, up.gravel
				append(&points, end)
				break
			}
		}
		for &q in points do q.bank = min(q.bank, under)
		if len(points) >= 2 do reach_build(points[:], u32(c))
	}
	rivers_index_build()
	lakes_draw()
	// Keep `ribbon_flow` 1:1 with `ribbon` after lakes are appended: lakes are still water with their depth in v.w - 2.
	for len(rivers.ribbon_flow) < len(rivers.ribbon) {
		v := rivers.ribbon[len(rivers.ribbon_flow)]
		lake_depth := max(v.w - 2, 0) if v.w >= 2 else 0
		append(&rivers.ribbon_flow, [4]f32{0, 0, lake_depth, 0})
	}
	mouths_make()
	shrink_dyn(&rivers.segments)
	shrink_dyn(&rivers.ribbon)
	shrink_dyn(&rivers.rise)
	shrink_dyn(&rivers.spots)
	shrink_dyn(&rivers.falls)
	shrink_dyn(&rivers.drops)
	if closed > 0 do fmt.printfln("  %d mouths enter enclosed water with no sea route on the land grid", closed)
	heights, tallest := [4]int{}, -1
	for f, i in region.features do if f.kind == .Fall {
		h := f.measured[0].value
		heights[0 if h < 5 else 1 if h < 10 else 2 if h < 30 else 3] += 1
		if tallest < 0 || h > region.features[tallest].measured[0].value do tallest = i
	}
	if tallest >= 0 {
		f := region.features[tallest]
		fmt.printfln("falls: %d of 2.5 to 5 m, %d of 5 to 10, %d of 10 to 30, %d over 30; the tallest %.0f m, at %.0f, %.0f over %v",
			heights[0], heights[1], heights[2], heights[3], f.measured[0].value, f.at.x + f64(region.origin.x), f.at.y + f64(region.origin.y), fall_rock(f))
	} else do fmt.println("falls: none")
}

// Let both views interpolate the same rise between sections. Taper to
// the ordinary surface where the river meets the sea. A drop has its own
// sheet, so the sections touching it and the gorge stay at its height.
section_rise :: proc(level, flood: f32) -> f32 {
	return (FREEBOARD + flood)*smoothstep(0, 0.2, flood)*smoothstep(0, FREEBOARD, level)
}

// Join strips with repeated vertices. The repeats must rise too, or the
// bridge between two rivers becomes a visible triangle at high water.
river_pair :: proc(r: ^Rivers, rise: f32, bridge: bool, left, right: [4]f32, flow_l := [4]f32{}, flow_r := [4]f32{}) {
	if bridge && len(r.ribbon) > 0 {
		append(&r.ribbon, r.ribbon[len(r.ribbon) - 1], left)
		append(&r.rise, r.rise[len(r.rise) - 1], rise)
		if len(r.ribbon_flow) > 0 do append(&r.ribbon_flow, r.ribbon_flow[len(r.ribbon_flow) - 1], flow_l)
	}
	append(&r.ribbon, left, right)
	append(&r.rise, rise, rise)
	append(&r.ribbon_flow, flow_l, flow_r)
}

// Once at upload. The island keeps its ordinary surface whatever day was
// chosen. Lakes follow the rivers, beginning with a copy of the last vertex.
river_surface :: proc(r: ^Rivers, flood: f32) -> [][4]f32 {
	if flood == 0 || len(r.rise) == 0 do return r.ribbon[:]
	points := slice.clone(r.ribbon[:], context.temp_allocator)
	for rise, i in r.rise do points[i].y += flood*rise
	if n := len(r.rise); n < len(points) do points[n] = points[n - 1]
	return points
}

// Parallel far-river flow/depth/churn vertex data matching `river_surface(r, flood)` 1:1.
// Encodes {flow_x, flow_z, depth, slope_churn} per ribbon vertex so Stage 2 eliminates the 256 m seam.
river_surface_flow :: proc(r: ^Rivers, flood: f32) -> [][4]f32 {
	if flood == 0 || len(r.rise) == 0 || len(r.ribbon_flow) == 0 do return r.ribbon_flow[:]
	flows := slice.clone(r.ribbon_flow[:], context.temp_allocator)
	boost := 1 + 0.35*flood
	for rise, i in r.rise {
		if i >= len(flows) do break
		flows[i].x *= boost
		flows[i].y *= boost
		flows[i].z += flood*rise
		flows[i].w = clamp(flows[i].w + 0.15*flood, 0, 1)
	}
	if n := len(r.rise); n < len(flows) && n > 0 do flows[n] = flows[n - 1]
	return flows
}

// One reach, from a spring or confluence down to the next confluence or the sea.
reach_build :: proc(traced: []River_Point, id: u32) {
	// Round the corners of the cell-to-cell path. Every new point lies between two old
	// ones, so bank levels still only fall.
	pts := slice.clone(traced, context.temp_allocator)
	for _ in 0..<2 {
		out := make([dynamic]River_Point, 0, len(pts)*2, context.temp_allocator)
		append(&out, pts[0])
		for i in 0..<len(pts) - 1 {
			a, b := pts[i], pts[i + 1]
			for t in ([2]f32{0.25, 0.75}) {
				append(&out, River_Point{math.lerp(a.p, b.p, t), math.lerp(a.bank, b.bank, t), math.lerp(a.area, b.area, t), math.lerp(a.flow, b.flow, t),
					math.lerp(a.flood, b.flood, t), math.lerp(a.deposit, b.deposit, t), math.lerp(a.gravel, b.gravel, t)})
			}
		}
		append(&out, pts[len(pts) - 1])
		pts = out[:]
	}
	last := len(pts) - 1

	// Direction of flow at each point, and distance along the reach.
	flow := make([][2]f32, len(pts), context.temp_allocator)
	along := make([]f32, len(pts), context.temp_allocator)
	directions :: proc(pts: []River_Point, flow: [][2]f32) {
		last := len(pts) - 1
		for i in 0..=last do flow[i] = linalg.normalize0(pts[min(i + 1, last)].p - pts[max(i - 1, 0)].p)
	}
	directions(pts, flow)
	for i in 1..=last do along[i] = along[i - 1] + linalg.length(pts[i].p - pts[i - 1].p)
	// A wander from side to side, a couple of channel widths at most and fading to nothing
	// at both ends so reaches still meet. On continental tiles, noise is keyed by global world
	// coordinates so adjacent tiles trace the exact same channel centerline across shared borders.
	for i in 1..<last {
		half := river_half(pts[i].flow)
		if region.on_continent && half >= BELT_HALF do continue   // wide river belts follow their 16 m carved grid channel directly
		swing: f32
		if region.on_continent {
			wx, wz := f64(pts[i].p.x) + f64(region.origin.x), f64(pts[i].p.y) + f64(region.origin.y)
			swing, _, _ = noise(wx/(22*f64(half)), wz/(22*f64(half)), world_seed + 200)
		} else {
			swing, _, _ = noise(f64(along[i]/(22*half)), f64(id%977), seed + 200)
		}
		taper := clamp(min(along[i], along[last] - along[i])/(6*half), 0, 1)
		pts[i].p += [2]f32{-flow[i].y, flow[i].x}*min(2.4*half, 6)*(swing*2 - 1)*taper
	}
	directions(pts, flow)
	former := slice.clone(pts, context.temp_allocator)
	migrate_bends(pts, flow, along)
	directions(pts, flow)
	for i in 1..=last do along[i] = along[i - 1] + linalg.length(pts[i].p - pts[i - 1].p)

	// Width follows the water the valley supplies, swelling and narrowing along the way. The bend is the
	// channel's curvature measured against its width, smoothed so bars and cut banks are
	// a few widths long.
	half, stones := make([]f32, len(pts), context.temp_allocator), make([]f32, len(pts), context.temp_allocator)
	bend := make([]f32, len(pts), context.temp_allocator)
	for i in 0..=last {
		swell, spread: f32
		if region.on_continent {
			wx, wz := f64(pts[i].p.x) + f64(region.origin.x), f64(pts[i].p.y) + f64(region.origin.y)
			swell, _, _ = noise(wx/45, wz/45, world_seed + 201)
			spread, _, _ = noise(wx/90, wz/90, world_seed + 202)
		} else {
			swell, _, _ = noise(f64(along[i]/45), f64(id%977) + 31, seed + 201)
			spread, _, _ = noise(f64(along[i]/90), f64(id%977) + 57, seed + 202)   // the bed widens and narrows over a few of its widths
		}
		half[i] = river_half(pts[i].flow)*(0.8 + 0.45*swell)
		stones[i] = max(river_bed(pts[i].area)*(0.85 + 0.4*spread), half[i])
	}
	for i in 1..<last {
		turn := flow[i - 1].x*flow[i + 1].y - flow[i - 1].y*flow[i + 1].x
		bend[i] = clamp((6*half[i] + 2)*turn/(along[i + 1] - along[i - 1]), -1, 1)
	}
	for _ in 0..<3 {
		before := bend[0]
		for i in 1..<last {
			here := bend[i]
			bend[i] = (before + 2*here + bend[i + 1])/4
			before = here
		}
	}

	// Bars stand farther out where gravel is actually settling.
	for &b, i in bend do if b != 0 {
		b = clamp(b*(0.85 + 0.95*smoothstep(0, 0.24, pts[i].gravel)), -1, 1)
	}

	// Bank level at the two ends of each stretch between points. On gentle ground it
	// follows the land. On steep ground the stream falls in steps: level pools with a
	// sheer drop between them, which is what steep streams do and what blocks can show.
	// Steeper than FALL_STEEP it cannot hold pools, and runs down the land as a cascade.
	// A pool sits at or below the land's own level, never above it, and both ends of the
	// reach keep the land's level so that reaches meet.
	from := make([]f32, last, context.temp_allocator)
	to := make([]f32, last, context.temp_allocator)
	slope := make([]f32, last, context.temp_allocator)
	level := pts[0].bank
	for i in 0..<last {
		up, down := max(i - 3, 0), min(i + 4, last)
		fall := (pts[up].bank - pts[down].bank)/max(along[down] - along[up], 1)
		slope[i] = fall
		if fall > 0.045 && fall <= FALL_STEEP && min(along[i], along[last] - along[i + 1]) > 12 {
			pool := max(math.floor(pts[i + 1].bank - 0.55) + 0.55, pts[last].bank)   // so the water stands a little over a block top
			from[i] = min(pool, level)
			to[i] = from[i]
		} else {
			from[i] = min(pts[i].bank, level)
			to[i] = min(pts[i + 1].bank, from[i])
		}
		level = to[i]
	}
	gorge := make([]bool, last, context.temp_allocator)
	falls_make(pts[:], along, slope, half, from, to, flow, gorge)

	// The water surface: a pair of points across the channel at each end of each stretch.
	// Where the level drops between stretches the two pairs stand one above the other and
	// the strip between them is a sheet of falling water. Where the river comes down to
	// the sea its surface ends, at the line where the two meet: from there on the channel
	// lies under the sea, which fills it.
	MEETS :: SEA_SURFACE + 0.01
	// The water is drawn wider than the channel, and wider still over a bar, so that it
	// always reaches into its banks and nothing below its level is left uncovered. `wide`
	// is the reach to the right and to the left of the flow.
	across :: proc(p, flow: [2]f32, wide: [2]f32, water: f32) -> (r, l: [4]f32) {
		left := [2]f32{-flow.y, flow.x}
		return {p.x - left.x*wide[0], water, p.y - left.y*wide[0], -1}, {p.x + left.x*wide[1], water, p.y + left.y*wide[1], 1}
	}
	wide := make([][2]f32, len(pts), context.temp_allocator)
	for i in 0..=last {
		if region.on_continent && half[i] >= BELT_HALF {
			w := half[i]*1.15 + 2
			wide[i] = {w, w}
		} else {
			wide[i] = half[i]*(1.3 + 0.45*[2]f32{max(-bend[i], 0), max(bend[i], 0)}) + 0.3   // the bar is on the side the channel turns toward
		}
	}
	rise := make([]f32, len(pts), context.temp_allocator)
	for p, i in pts {
		if i > 0 && gorge[i - 1] || i < last && gorge[i] do continue
		if i > 0 && i < last && to[i - 1] - from[i] > 0.01 do continue
		bank := from[i] if i < last else to[last - 1]
		rise[i] = section_rise(bank - FREEBOARD, p.flood)
	}
	section_flow :: proc(pts: []River_Point, flow: [][2]f32, half, slope: []f32, i, last: int, drop_step: bool) -> [4]f32 {
		d := river_depth(half[i])
		sp := clamp(pts[i].flow/max(2*half[i]*max(d, 0.2), 0.1), 0.15, 6.0)
		sl := slope[min(i, last - 1)]
		churn := clamp((sl - 0.02)/0.25, 0, 1)
		if drop_step do churn = max(churn, 0.85)
		return {flow[i].x*sp, flow[i].y*sp, d, churn}
	}
	// Both tiles trace the halo. Only the owner of the upstream point
	// emits each section. Restart the strip when it re-enters the core.
	in_strip := false
	for i in 0..=last {
		if i > 0 && in_strip {
			before, water := from[i - 1] - FREEBOARD, to[i - 1] - FREEBOARD
			fl := section_flow(pts, flow, half, slope, i, last, false)
			if water > MEETS {
				rl, ll := across(pts[i].p, flow[i], wide[i], water)
				river_pair(rivers, rise[i], false, rl, ll, fl, fl)
			} else {
				t := clamp((before - MEETS)/max(before - water, 0.001), 0, 1)
				rl, ll := across(math.lerp(pts[i - 1].p, pts[i].p, t), flow[i], math.lerp(wide[i - 1], wide[i], t), MEETS)
				river_pair(rivers, 0, false, rl, ll, {fl.x*0.35, fl.y*0.35, fl.z, 0}, {fl.x*0.35, fl.y*0.35, fl.z, 0})
				in_strip = false
			}
		}
		if i == last do break
		p := pts[i].p
		owned := !region.on_continent || (p.x >= -TILE_CORE/2 && p.x < TILE_CORE/2 && p.y >= -TILE_CORE/2 && p.y < TILE_CORE/2)
		if !owned || (region.on_continent && from[i] - FREEBOARD <= MEETS) {
			in_strip = false
		} else if i == 0 || (region.on_continent && !in_strip) || (in_strip && from[i] < to[i - 1] - 0.01) {
			water := from[i] - FREEBOARD
			bridge := !in_strip || to[i - 1] - from[i] > FALL_MIN
			step_drop := i > 0 && to[i - 1] - from[i] > 0.01
			fl := section_flow(pts, flow, half, slope, i, last, step_drop)
			rl, ll := across(pts[i].p, flow[i], wide[i], max(water, MEETS))
			river_pair(rivers, rise[i], bridge, rl, ll, fl, fl)
			in_strip = water > MEETS
		}

		a, b := pts[i], pts[i + 1]
		if owned && i%4 == 2 && slope[i] <= FALL_STEEP && !gorge[i] {   // a bank to start on, but not by a fall or a cascade
			for side in ([2]f32{-1, 1}) {
				off := half[i]*1.04 + 2 if region.on_continent else half[i]*1.3 + 3
				bank := a.p + [2]f32{-flow[i].y, flow[i].x}*(side*off)
				turn := side*math.to_radians(f32(42)) if region.on_continent else 0
				append(&rivers.spots, Spot{{bank.x, from[i], bank.y}, math.atan2(flow[i].x, -flow[i].y) - turn, a.p, a.flow})
			}
		}
		drop := to[i] - from[i + 1] if i + 1 < last else 0
		pool := to[i - 1] - from[i] if i > 0 else 0
		pool = max(plunge(pool, a.flow, half[i]) - river_depth(half[i]), 0) if pool > FALL_MIN else 0
		old_a, old_b := former[i].p, former[i + 1].p
		moved := max(linalg.length(old_a - a.p), linalg.length(old_b - b.p)) > 1
		append(&rivers.segments, Segment{a.p, b.p, from[i], to[i], half[i] + 0.5*pool, half[i + 1], max(stones[i], half[i] + 0.5*pool), stones[i + 1], bend[i], bend[i + 1], drop, pool, gorge[i], old_a, old_b, moved, rise[i], rise[i + 1], 0.5*(a.flow + b.flow)})
	}
	free_all(context.temp_allocator)
}

// How deep a fall scours the pool under it, metres of water: Veronese's rule for the scour under
// a falling jet, 1.9 H^0.225 q^0.54, with q the flow of a flood over each metre of the lip.
plunge :: proc(height, flow, half: f32) -> f32 {
	return 1.9*math.pow(height, 0.225)*math.pow(FLOOD*flow/(2*half), 0.54)
}

// The rock a fall's lip is made of.
fall_rock :: proc(f: Feature) -> Mat {
	return rock_in(f.level - 0.6, rock_base(f.at.x, f.at.y, 1), 0)
}

// Falls (foundations/water.md, section 5). A stream steeper than FALL_STEEP cannot hold a bed of
// pools. Where it runs so across a strong bed, that bed holds a lip on its top, and the weaker rock
// under it is worn back by the water falling on it; so the stream falls in one drop from the strong
// bed's top to the next strong bed's top or the foot of the steep ground, and below the fall runs at
// that level in the gorge the fall cut as it wore back. Every drop taller than FALL_MIN, these and
// the steps of a steep stream alike, is then a feature with water of its own: a sheet that leaves
// the lip at the speed the water crosses it, falls freely to the pool, and churns it white.
falls_make :: proc(pts: []River_Point, along, slope, half, from, to: []f32, flow: [][2]f32, gorge: []bool) {
	last := len(pts) - 1
	bed :: proc(q: River_Point, level: f32) -> (strong: bool, n: u16, u: Under) {
		y := level - 1
		u = rock_base(f64(q.p.x), f64(q.p.y), 1)
		beds, _, bed_idx := rock_stack_for(u)
		n = bed_idx[stack_index(y, u)]
		if int(n) >= len(beds) do return false, n, u
		return MATERIALS[beds[n].kind].strength >= 0.5, n, u
	}
	for k := 1; k < last - 1; {
		if slope[k] <= FALL_STEEP {
			k += 1
			continue
		}
		end := k
		for end < last - 1 && slope[end] > FALL_STEEP do end += 1
		lips := make([dynamic]int, context.temp_allocator)   // the first stretch of the run in each strong bed
		for m in k..<end {
			strong, n, _ := bed(pts[m], from[m])
			_, above, _ := bed(pts[m - 1], from[m - 1])
			if strong && (m == k || n != above) do append(&lips, m)
		}
		for m, j in lips {
			if pts[m].area < FALL_AREA do continue
			next := lips[j + 1] if j + 1 < len(lips) else end
			cliff := from[next] < 0.5 && len(land.grid.face_land) > 0 && land.grid.face_land[land_idx(land_cell(f64(pts[m].p.x), f64(pts[m].p.y)))] > 1.3   // it falls from the lowest strong bed over a cliff the waves undercut
			_, n, u := bed(pts[m], from[m])
			if _, below, _ := bed(pts[next], from[next]); below == n && !cliff do continue   // it runs down the bed, as on a lava flow's back, and never falls past it
			// It wears back only the weak rock under its own bed, so it falls no further than the top
			// of the next strong bed beneath its lip; below that the stream steps down as before.
			beds, fl, _ := rock_stack_for(u)
			under := int(n) - 1
			for under > 0 && MATERIALS[beds[under].kind].strength < 0.5 do under -= 1
			if under + 1 < len(fl) {
				if floor := fl[under + 1] + bed_base(under + 1, u) + STACK_LO; !cliff {
					for s in m + 1..<next do if from[s] <= floor {
						next = s
						break
					}
				}
			}
			for s in m + 1..<next {
				from[s], to[s] = from[next], from[next]
				gorge[s] = pts[s].bank - from[next] > 6*half[s]   // walls several channel widths high
			}
		}
		k = end
	}
	CORE_HALF :: f32(TILE_CORE/2)
	for i in 0..<last - 1 {
		h := to[i] - from[i + 1]
		if h <= FALL_MIN do continue
		if region.on_continent {
			lp := pts[i + 1].p
			if lp.x < -CORE_HALF || lp.x >= CORE_HALF || lp.y < -CORE_HALF || lp.y >= CORE_HALF do continue
		}
		top, foot := to[i] - FREEBOARD, max(from[i + 1] - FREEBOARD, SEA_SURFACE)
		gorge := i + 1
		for gorge < last && pts[gorge].bank > from[i + 1] + 2 do gorge += 1
		q := pts[i + 1].flow
		append(&region.features, Feature{kind = .Fall, at = {f64(pts[i + 1].p.x), f64(pts[i + 1].p.y)}, reach = along[gorge] - along[i + 1], size = q, level = top, cause = -1,
			measured = {{"its height, metres", h}, {"km² draining over it", pts[i + 1].area/1e6}, {"metres of water in the pool it scoured", plunge(h, q, half[i + 1])}}})
		lip := half[i + 1]
		unit := q/(2*lip)
		v := max(math.cbrt(9.8*unit), 0.4)
		fall := math.sqrt(2*(top - foot)/9.8)
		dir := flow[i + 1]
		side := [2]f32{-dir.y, dir.x}
		start := pts[i + 1].p + dir*0.6
		ROWS :: 14
		drop_idx := i32(len(rivers.drops))
		append(&rivers.drops, Drop{start, dir, top, foot, lip, v, q, len(region.features) - 1})
		// The sheet is as wide as the stream that feeds it and begins on that stream, a stride back
		// from the lip, so the two are one water; then it falls freely.
		wide := max(lip, 0.5) + 0.15
		back := start - dir*1.6
		before := [2][3]f32{{back.x - side.x*wide, top + 0.05, back.y - side.y*wide}, {back.x + side.x*wide, top + 0.05, back.y + side.y*wide}}
		age := -1.6/v
		for r in 0..=ROWS {
			t := fall*f32(r)/ROWS
			c, y := start + dir*v*t, top + 0.05 - 4.9*t*t
			w := wide + min(0.04*(top - y), lip + 0.5)   // it spreads as it falls
			row := [2][3]f32{{c.x - side.x*w, y, c.y - side.y*w}, {c.x + side.x*w, y, c.y + side.y*w}}
			// The shader can follow a parcel from the lip without deriving
			// an axis from a nearly vertical face. The pool uses -2 to -3.
			sheet := Water_Quad{p = {before[0], before[1], row[0], row[1]}}
			for &m, j in sheet.more do m = {-1 if j%2 == 0 else 1, age if j < 2 else t, wide, -4 - unit}
			append(&rivers.falls, sheet)
			before, age = row, t
		}
		// White water where it lands, fading out over a few metres.
		at, spread := start + dir*v*fall, 1.2*lip + 0.6 + 0.08*h
		for q_idx in 0..<4 {
			corner :: proc(at, dir, side: [2]f32, spread, y: f32, u, v: int) -> [3]f32 {
				p := at + (dir*f32(u - 1) + side*f32(v - 1))*spread
				return {p.x, y, p.y}
			}
			u, v := q_idx & 1, q_idx >> 1
			quad: Water_Quad
			for k in 0..<4 {
				cu, cv := u + (k & 1), v + (k >> 1)
				quad.p[k] = corner(at, dir, side, spread, foot + 0.06, cu, cv)
				quad.more[k] = {dir.x, dir.y, 1, -3 if cu == 1 && cv == 1 else -2}
			}
			append(&rivers.falls, quad)
		}

		// Tier 1 curved 3D bowed waterfall ribbon + secondary parallax veil (tall falls > 5 m)
		// + circular multi-ring impact foam (stored in `rivers.falls_curved` + `rivers.falls_ranges`).
		fr := Fall_Range{drop_index = drop_idx, height = h, design_q = q}
		fr.sheet_first = u32(len(rivers.falls_curved))
		COLS :: 4   // 4 columns across lip width -> smooth cylindrical arc bowed outward by +0.25*lip*(1 - u^2)
		bow_point :: proc(center, dir, side: [2]f32, y, w, lip, bow_scale, extra_out, u: f32) -> [3]f32 {
			bow := (0.25*lip*(1 - u*u))*bow_scale + extra_out
			p := center + side*(w*u) + dir*bow
			return {p.x, y, p.y}
		}
		prev_row: [COLS + 1][3]f32
		for col in 0..=COLS {
			u := -1 + 2*f32(col)/f32(COLS)
			prev_row[col] = bow_point(back, dir, side, top + 0.05, wide, lip, 0.25, 0, u)
		}
		prev_age := -1.6/v
		for r in 0..=ROWS {
			t := fall*f32(r)/ROWS
			c, y := start + dir*v*t, top + 0.05 - 4.9*t*t
			w := wide + min(0.04*(top - y), lip + 0.5)
			bow_s := smoothstep(-0.2, 0.35, t/max(fall, 0.1))
			cur_row: [COLS + 1][3]f32
			for col in 0..=COLS {
				u := -1 + 2*f32(col)/f32(COLS)
				cur_row[col] = bow_point(c, dir, side, y, w, lip, 0.35 + 0.65*bow_s, 0, u)
			}
			for col in 0..<COLS {
				u0 := -1 + 2*f32(col)/f32(COLS)
				u1 := -1 + 2*f32(col + 1)/f32(COLS)
				sheet := Water_Quad{
					p = {prev_row[col], prev_row[col + 1], cur_row[col], cur_row[col + 1]},
					more = {
						{u0, prev_age, wide, -4 - unit},
						{u1, prev_age, wide, -4 - unit},
						{u0, t,        wide, -4 - unit},
						{u1, t,        wide, -4 - unit},
					},
				}
				append(&rivers.falls_curved, sheet)
			}
			prev_row, prev_age = cur_row, t
		}
		fr.sheet_count = u32(len(rivers.falls_curved)) - fr.sheet_first

		// Secondary offset parallax veil for tall falls (> 5 m) to give real 3D curtain volume.
		fr.veil_first = u32(len(rivers.falls_curved))
		if h > 5.0 {
			VEIL_COLS :: 3
			VEIL_ROWS :: 10
			v_wide := wide*1.08 + 0.12
			v_prev: [VEIL_COLS + 1][3]f32
			for col in 0..=VEIL_COLS {
				u := -1 + 2*f32(col)/f32(VEIL_COLS)
				v_prev[col] = bow_point(start, dir, side, top + 0.02, v_wide, lip, 0.6, 0.22, u)
			}
			v_prev_age := f32(0)
			for r in 1..=VEIL_ROWS {
				t := fall*f32(r)/VEIL_ROWS
				c, y := start + dir*(v*1.05)*t, top + 0.02 - 4.9*t*t
				w := v_wide + min(0.06*(top - y), lip + 0.85)
				v_cur: [VEIL_COLS + 1][3]f32
				for col in 0..=VEIL_COLS {
					u := -1 + 2*f32(col)/f32(VEIL_COLS)
					v_cur[col] = bow_point(c, dir, side, y, w, lip, 1.0, 0.24 + 0.12*t/max(fall, 0.1), u)
				}
				for col in 0..<VEIL_COLS {
					u0 := -1 + 2*f32(col)/f32(VEIL_COLS)
					u1 := -1 + 2*f32(col + 1)/f32(VEIL_COLS)
					veil := Water_Quad{
						p = {v_prev[col], v_prev[col + 1], v_cur[col], v_cur[col + 1]},
						more = {
							{u0, v_prev_age, v_wide + 0.37, -4 - unit*0.45},
							{u1, v_prev_age, v_wide + 0.37, -4 - unit*0.45},
							{u0, t,          v_wide + 0.37, -4 - unit*0.45},
							{u1, t,          v_wide + 0.37, -4 - unit*0.45},
						},
					}
					append(&rivers.falls_curved, veil)
				}
				v_prev, v_prev_age = v_cur, t
			}
		}
		fr.veil_count = u32(len(rivers.falls_curved)) - fr.veil_first

		// Circular multi-ring impact foam (8 radial sectors x 2 rings -> no square corners).
		fr.foam_first = u32(len(rivers.falls_curved))
		SECTORS :: 8
		r_mid := spread*0.48
		r_out := spread*1.05
		fy := foot + 0.06
		for s_idx in 0..<SECTORS {
			a0 := math.TAU*f32(s_idx)/f32(SECTORS)
			a1 := math.TAU*f32(s_idx + 1)/f32(SECTORS)
			d0 := dir*math.cos(a0) + side*math.sin(a0)
			d1 := dir*math.cos(a1) + side*math.sin(a1)
			p_ctr := [3]f32{at.x, fy, at.y}
			p_m0 := [3]f32{at.x + d0.x*r_mid, fy, at.y + d0.y*r_mid}
			p_m1 := [3]f32{at.x + d1.x*r_mid, fy, at.y + d1.y*r_mid}
			p_o0 := [3]f32{at.x + d0.x*r_out, fy, at.y + d0.y*r_out}
			p_o1 := [3]f32{at.x + d1.x*r_out, fy, at.y + d1.y*r_out}
			// Inner core sector (degenerate apex quad: p0=p1=center, p2=m0, p3=m1)
			append(&rivers.falls_curved, Water_Quad{
				p = {p_ctr, p_ctr, p_m0, p_m1},
				more = {
					{dir.x, dir.y, 1, -3.0},
					{dir.x, dir.y, 1, -3.0},
					{d0.x,  d0.y,  1, -2.55},
					{d1.x,  d1.y,  1, -2.55},
				},
			})
			// Outer dissipating foam ring (m0, m1 -> o0, o1)
			append(&rivers.falls_curved, Water_Quad{
				p = {p_m0, p_m1, p_o0, p_o1},
				more = {
					{d0.x, d0.y, 1, -2.55},
					{d1.x, d1.y, 1, -2.55},
					{d0.x, d0.y, 1, -2.0},
					{d1.x, d1.y, 1, -2.0},
				},
			})
		}
		fr.foam_count = u32(len(rivers.falls_curved)) - fr.foam_first
		append(&rivers.falls_ranges, fr)
	}
}

// Build live discharge-scaled curved waterfall quads from `r.falls_curved` using per-drop scales
// (`scale = live_q / design_q` from `water_fall_discharge_scale`). Dry falls (`scale < 0.02`) are omitted.
falls_build_live_quads :: proc(r: ^Rivers, scales: []f32, out: ^[dynamic]Water_Quad) {
	for fr in r.falls_ranges {
		s := scales[fr.drop_index] if int(fr.drop_index) < len(scales) else f32(1)
		if s < 0.02 do continue
		s = clamp(s, 0, 2.5)
		// Scale primary curtain discharge density
		for k in fr.sheet_first..<fr.sheet_first + fr.sheet_count {
			q := r.falls_curved[k]
			for &m in q.more {
				unit := max(-m.w - 4.0, 0)
				m.w = -4.0 - unit*s
			}
			append(out, q)
		}
		// Secondary veil fades out first when discharge drops
		if s > 0.25 {
			vs := smoothstep(0.25, 0.85, s)
			for k in fr.veil_first..<fr.veil_first + fr.veil_count {
				q := r.falls_curved[k]
				for &m in q.more {
					unit := max(-m.w - 4.0, 0)
					m.w = -4.0 - unit*vs
				}
				append(out, q)
			}
		}
		// Impact foam scales down smoothly with falling discharge
		fs := smoothstep(0.02, 0.65, s)
		for k in fr.foam_first..<fr.foam_first + fr.foam_count {
			q := r.falls_curved[k]
			for &m in q.more {
				foam_a := max(-m.w - 2.0, 0)
				m.w = -2.0 - foam_a*fs
			}
			append(out, q)
		}
	}
}

// One generation of lateral erosion. Move the outside of a bend where
// the river is depositing its load and both banks are low. A reach keeps
// its ends. Limit the change of displacement along each edge so adjacent
// points cannot swap, even where a floodplain abruptly ends.
migrate_bends :: proc(pts: []River_Point, flow: [][2]f32, along: []f32) {
	last := len(pts) - 1
	if last < 6 do return
	delta := make([][2]f32, len(pts), context.temp_allocator)
	for p, i in pts {
		if p.flood <= 0 || p.deposit <= 0 || p.bank < 1.5 || p.area < CHANNEL_AREA do continue
		up, down := max(i - 4, 0), min(i + 4, last)
		turn := flow[up].x*flow[down].y - flow[up].y*flow[down].x
		room := min(along[i], along[last] - along[i])
		scale := min(13, 2 + 2.7*river_bed(p.area))
		shift := [2]f32{flow[i].y, -flow[i].x}*clamp(2.4*turn, -1, 1)*scale
		shift *= smoothstep(4, 22, room)*smoothstep(0, 0.38, p.flood)*smoothstep(0, 0.16, p.deposit)
		for t in ([3]f32{-0.35, 0.5, 1}) {
			q := p.p + t*shift
			height := land_at(land.z[0], land.n, f64(q.x), f64(q.y))
			if abs(height - p.bank) > 2 || height < 1 do shift = {}
		}
		delta[i] = shift
	}
	for _ in 0..<3 {
		prev := delta[0]
		for i in 1..<last {
			here := delta[i]
			if here != {} do delta[i] = (prev + 2*here + delta[i + 1])/4
			prev = here
		}
	}
	// Limit the entire span of nonzero offsets together, preserving
	// both fixed ends and the direction at each bend.
	for i := 1; i < last; {
		if delta[i] == {} { i += 1; continue }
		first, factor := i, f32(1)
		for {
			d := linalg.length(pts[i].p - pts[i - 1].p)
			factor = min(factor, 0.75*d/max(0.001, linalg.length(delta[i] - delta[i - 1])))
			if delta[i] == {} do break
			i += 1
		}
		for j in first..<i do pts[j].p += factor*delta[j]
	}
}

River_Near :: struct {
	d:      f32,   // distance from the centre line
	half:   f32,   // half the channel width there
	bank:   f32,   // bank level there
	inside: f32,   // 1 on the inside of a sharp bend, -1 on the outside, 0 on a straight
	lip:    bool,  // just above a drop
	fall:   bool,  // and the drop is a fall, whose lip is rock
	pool:   f32,   // how much deeper a fall has scoured the bed here
	gorge:  bool,  // in a fall's gorge
	bed:    f32,   // half the width of the bed of stones round the channel
	rise, former: f32,
	seg_id: i32,     // segment index
}

// The nearest river to a point, judged from the water's edge, if one is within reach.
river_near :: proc(x, z: f32) -> (r: River_Near, ok: bool) #no_bounds_check {
	rim := f32(region.size*0.5)
	if x < -rim || z < -rim do return
	bx, bz := int(x + rim) >> 6, int(z + rim) >> 6
	if bx >= rivers.side || bz >= rivers.side do return
	p := [2]f32{x, z}
	nearest: f32 = RIVER_REACH
	bidx := bz*rivers.side + bx
	segs := raw_data(rivers.segments)
	if len(rivers.fast_off) > bidx + 1 {
		lo, hi := int(rivers.fast_off[bidx]), int(rivers.fast_off[bidx + 1])
		ids := raw_data(rivers.fast_ids)
		fsegs := raw_data(rivers.fast_segs)
		for ei in lo..<hi {
			id := ids[ei]
			e := fsegs[id]
			flags := e.flags
			if flags & 1 != 0 {
				s := &segs[id]
				rm := max(f32(1.3), e.mh)
				if x >= min(s.old_a.x, s.old_b.x) - rm && x <= max(s.old_a.x, s.old_b.x) + rm &&
				   z >= min(s.old_a.y, s.old_b.y) - rm && z <= max(s.old_a.y, s.old_b.y) + rm {
					v, w := s.old_b - s.old_a, p - s.old_a
					u := clamp(linalg.dot(w, v)/max(0.0001, linalg.dot(v, v)), 0, 1)
					dv := w - u*v
					if d2 := dv.x*dv.x + dv.y*dv.y; d2 <= rm*rm {
						r.former = max(r.former, smoothstep(max(1.3, math.lerp(s.half_a, s.half_b, u)), 0, math.sqrt(d2)))
					}
				}
			}
			margin := max(nearest, f32(0.71)) if flags & 2 != 0 else nearest
			if x < e.min_x - margin || x > e.max_x + margin || z < e.min_z - margin || z > e.max_z + margin do continue
			apx, apz := x - e.ax, z - e.az
			t := clamp((apx*e.abx + apz*e.abz)/e.ab2, 0, 1)
			dx, dz := apx - e.abx*t, apz - e.abz*t
			d2 := dx*dx + dz*dz
			lim := margin + e.mh
			if lim <= 0 || d2 > lim*lim do continue
			s := &segs[id]
			d := math.sqrt(d2)
			half := math.lerp(s.half_a, s.half_b, t)
			distance := d - half
			// The plunge pool is wider and can otherwise reach back over
			// the lip. Keep the last upstream section ahead of it in the
			// search, only behind the plane the falling sheet leaves from.
			if flags & 2 != 0 && d < half + 0.71 && t > 0 {
				dir := linalg.normalize0(segs[id + 1].b - s.a)
				if along := linalg.dot(p - s.b, dir); along <= 0 && along > -max(1.6, half) do distance -= RIVER_REACH
			}
			if distance < nearest {
				nearest = distance
				side: f32 = 1 if e.abx*apz - e.abz*apx > 0 else -1   // left or right of the flow
				ab_len := math.sqrt(e.ab2)
				lip := s.drop > 0.01 && (1 - t)*ab_len < 1.6
				pool := s.pool*smoothstep(s.half_a*1.5, 0, t*ab_len)
				r, ok = {d, half, math.lerp(s.bank_a, s.bank_b, t), side*math.lerp(s.bend_a, s.bend_b, t), lip, lip && s.drop > FALL_MIN, pool, s.gorge, math.lerp(s.bed_a, s.bed_b, t), math.lerp(s.rise_a, s.rise_b, t), r.former, id}, true
			}
		}
		return
	}
	for id in rivers.buckets[bidx] {
		s := &segs[id]
		if s.moved {
			v, w := s.old_b - s.old_a, p - s.old_a
			u := clamp(linalg.dot(w, v)/max(0.0001, linalg.dot(v, v)), 0, 1)
			r.former = max(r.former, smoothstep(max(1.3, math.lerp(s.half_a, s.half_b, u)), 0, linalg.length(w - u*v)))
		}
		mh := max(s.half_a, s.half_b)
		margin := max(nearest, f32(0.71)) if s.drop > FALL_MIN else nearest
		lim := margin + mh
		if lim <= 0 do continue
		if x < min(s.a.x, s.b.x) - lim || x > max(s.a.x, s.b.x) + lim || z < min(s.a.y, s.b.y) - lim || z > max(s.a.y, s.b.y) + lim do continue
		ab, ap := s.b - s.a, p - s.a
		t := clamp(linalg.dot(ap, ab)/linalg.dot(ab, ab), 0, 1)
		diff := ap - ab*t
		d2 := diff.x*diff.x + diff.y*diff.y
		if d2 > lim*lim do continue
		d := math.sqrt(d2)
		half := math.lerp(s.half_a, s.half_b, t)
		distance := d - half
		if s.drop > FALL_MIN && d < half + 0.71 && t > 0 {
			dir := linalg.normalize0(segs[id + 1].b - s.a)
			if along := linalg.dot(p - s.b, dir); along <= 0 && along > -max(1.6, half) do distance -= RIVER_REACH
		}
		if distance < nearest {
			nearest = distance
			side: f32 = 1 if ab.x*ap.y - ab.y*ap.x > 0 else -1
			ab_len := linalg.length(ab)
			lip := s.drop > 0.01 && (1 - t)*ab_len < 1.6
			pool := s.pool*smoothstep(s.half_a*1.5, 0, t*ab_len)
			r, ok = {d, half, math.lerp(s.bank_a, s.bank_b, t), side*math.lerp(s.bend_a, s.bend_b, t), lip, lip && s.drop > FALL_MIN, pool, s.gorge, math.lerp(s.bed_a, s.bed_b, t), math.lerp(s.rise_a, s.rise_b, t), r.former, id}, true
		}
	}
	return
}

// Steady-state cross-channel parabolic velocity and unit discharge for initializing incoming
// level-0 river chunks in dynamic equilibrium (zero surges at 120 m/s panning under D7).
river_steady_velocity :: proc(x, z, depth: f32, flood := f32(0)) -> (vel: [2]f32, q_unit: f32, ok: bool) {
	r, found := river_near(x, z)
	if !found do return
	edge := r.half*(1.2 + 0.6*max(r.inside, 0))
	if r.d >= edge + 1.0 do return
	// Only the solver needs current and slope. Keep terrain queries to a segment index.
	seg := &rivers.segments[r.seg_id]
	ab := seg.b - seg.a
	seg_len := max(linalg.length(ab), 0.001)
	slope := max(seg.bank_a - seg.bank_b, 0)/seg_len
	q_eff := seg.flow*(1 + 0.35*flood)
	q_unit = q_eff/max(2*r.half, 0.5)
	h_eff := max(depth, 0.2)
	// Cross-channel parabolic profile, calibrated against Manning velocity on local slope so
	// fresh chunks enter near equilibrium without spilling undisturbed banks.
	u_q := q_unit/h_eff
	u_manning := (math.pow(h_eff, f32(2.0/3.0))*math.sqrt(max(slope, 1e-4)))/MANNING_N if slope > 1e-5 else u_q
	u_center := clamp(min(max(u_q, 0.15), max(u_manning, u_q)*1.25), 0.0, WATER_U_MAX)
	frac := clamp(r.d/max(edge, 0.5), 0, 1)
	profile := max(1 - frac*frac, 0.15)
	vel = ab/seg_len*(u_center*profile)
	return vel, q_unit, true
}

// Cut a river into the ground at a point: a bed, banks rising to the bank top, the bed of stones
// at the bank top's level that the floods keep bare, then a strip of valley floor that eases back
// into the hillside. On the outside of a bend the bank is
// steep; on the inside the bed ramps up into a bar. Just above a drop the bed rises to a
// lip that holds the pool back. `gravel` is true where the ground is river bed or bar,
// and `water` is the river's level within the channel. At a coarse cell size the cut is
// widened by the cell, so a far-off column that a stream crosses is always lowered
// beneath the water drawn over it; past COARSE a stream is under a pixel wide and cuts nothing.
river_cut :: proc(h: f32, x, z, cell: f64, site: ^Ground) -> (cut: f32, gravel: bool, water: f32) {
	if cell > COARSE do return h, false, NO_WATER
	r, ok := river_near(f32(x), f32(z))
	if !ok do return h, false, NO_WATER
	return river_section(h, x, z, cell, site, r, nil)
}

// Both the point query and the chunk's culled search finish here. seg_cut_reach
// bounds this section before we know the height of the bank. Confinement and
// bend scour can only narrow the strip it has to consider.
river_section :: proc(h: f32, x, z, cell: f64, site: ^Ground, r: River_Near, nc: ^[2]Noise_Cache) -> (cut: f32, gravel: bool, water: f32) {
	bar, outer := max(r.inside, 0), max(-r.inside, 0)
	wall := max(h - r.bank, 0)
	pinch := max(outer, smoothstep(1, 5, wall)*(1 - bar))
	edge := r.half*(1.2 + 0.6*bar)
	stones := edge if r.gorge else max(edge, r.bed*(1 + 0.3*bar)*(0.83 + 0.17*bar - 0.48*pinch))
	top := stones + (0.3 if r.gorge else 1.25 - 0.95*pinch)
	floor := top + (max(1.5, 0.3*wall) if r.gorge else (r.half*2 + 5)*(1 - 0.48*pinch))
	d := r.d
	if cell > 1 {
		d = max(d - 0.71*f32(cell), 0)
	} else {
		if d - 0.22*r.half >= floor && r.former == 0 do return h, false, NO_WATER
		ragged := fbm2_cached(nc, x, z, 9, 1, seed + 210) if nc != nil else fbm(x, z, 9, 1, 2, seed + 210)
		d = max(d + 0.22*r.half*ragged, 0)
	}
	if r.former > 0 && !r.gorge && r.d > 0.71*f32(cell) && d > stones && abs(h - r.bank) < 2 && h > 1 {
		site.former = r.former*smoothstep(stones, top + 0.5, d)
		surface := math.lerp(math.ceil(r.bank - FREEBOARD + 0.3), h, smoothstep(top, floor, d))
		return surface - 1.1*site.former, false, NO_WATER
	}
	if d >= floor do return h, false, NO_WATER
	level := r.bank - FREEBOARD
	bed := level - (0.15 if r.lip else river_depth(r.half)*(1 + 0.4*outer) + r.pool)
	// Once the channel is under the sea it can scour a way through a
	// shoal, but it cannot raise gravel banks across a deeper bay.
	if level <= SEA_SURFACE {
		if h <= bed do return h, false, NO_WATER
		core := max(0.6*r.half, 0.71)
		across := r.d if h < SEA_SURFACE else d
		return math.lerp(bed, h, smoothstep(core, core + r.half, across)), false, NO_WATER
	}
	// The bank top is a whole block that stands at least 30 cm clear of the water. Ground
	// is cut into whole blocks, and a bank that rounded down would let the river out.
	crest := math.ceil(level + 0.3)
	// A square crossed by the centre line can be half its diagonal
	// away. Leave at least that one thread below the water after block
	// rounding, and a wet core across the lip of a fall.
	thread := r.d <= 0.71*f32(cell) || r.fall && d <= 0.8*r.half
	if thread do d = min(d, 0.5*r.half)
	// Start the rise later against the outer wall. A point bar slopes up
	// gradually, with a low shelf beyond it. Keep the pool and the lip clear.
	if d < edge {
		site.rise = r.rise
		u := d/edge
		rise := math.lerp(smoothstep(0.48 + 0.24*outer, 1, u), u, bar)
		cut = math.lerp(bed, crest, rise)
		if thread && math.round(cut) >= level - 0.05 do cut = math.floor(level - 0.05) + 0.49
		return cut, !r.fall && (bar > 0.35 || math.round(cut) < level - 0.05), level
	}
	if d < stones do return crest, true, NO_WATER
	return math.lerp(crest, h, smoothstep(top, floor, d)), false, NO_WATER
}

// Spray: drops thrown up where a fall lands and shed down its length, as small white boxes posed
// each frame from the fall, the drop's number and the clock, as the creatures are (creatures.odin).
// `e` is the eye from the region's middle.
SPRAY_FAR :: 220
spray :: proc(out: ^[dynamic]Box, e: [3]f64, clock: f64) {
	WHITE :: f32(0xe4ecf2)
	for d, n in rivers.drops {
		if math.hypot(f64(d.lip.x) - e.x, f64(d.lip.y) - e.z) > SPRAY_FAR do continue
		h := d.top - d.foot
		fall := math.sqrt(2*h/9.8)
		land, side := d.lip + d.dir*d.speed*fall, [2]f32{-d.dir.y, d.dir.x}
		for k in 0..<int(clamp(8 + h/2 + 8*d.half, 10, 60)) {
			r: [6]f32
			for &v, j in r do v = hash01(i32(n), i32(k), seed + 900 + u32(j))
			p: [2]f32
			y, size: f32
			if k%3 == 0 {   // shed from the sheet's edge on the way down
				t := fall*f32(math.mod(clock/f64(fall) + f64(r[1]), 1))
				p = d.lip + d.dir*(d.speed*t + 0.3*r[0]) + side*(d.half + 0.3 + 0.4*r[3])*(1 if r[4] < 0.5 else -1)
				y, size = d.top - 4.9*t*t, 0.05
			} else {   // thrown up from where it lands, farther by a taller fall
				life := 0.5 + 0.7*r[0]
				t := life*f32(math.mod(clock/f64(life) + f64(r[1]), 1))
				bearing := math.TAU*r[4]
				p = land + side*(2*r[5] - 1)*(d.half + 0.3) + ([2]f32{math.cos(bearing), math.sin(bearing)}*(0.4 + 1.4*r[3]) + 0.8*d.dir)*t
				y, size = d.foot + (1.5 + 3*r[2])*min(math.sqrt(h/12), 1.3)*t - 4.9*t*t, (0.04 + 0.05*r[2])*(1 - 0.5*t/life)
				if y < d.foot do continue
			}
			append(out, Box{{f32(f64(p.x) - e.x), f32(f64(y) - e.y), f32(f64(p.y) - e.z)}, WHITE, {size, 0, 0}, WHITE, {0, size, 0}, 0, {0, 0, size}, 0})
		}
	}
}

// River mouths (foundations/water.md, section 4: mouths by kind). What a stream brings to the sea is
// as coarse as its bed is steep where it ends. Japan's rivers lay blocks of every size where they fall
// more than 1 in 60, gravel down to 1 in 400, sand down to 1 in 5,000 and silt below that (Yamamoto's
// segments, 1994, as the Ministry of Land, Infrastructure, Transport and Tourism gives them); on
// Yakushima's south coast short steep streams roll blocks of granite to the very mouth and the beach
// beside it, while longer ones leave theirs on the way down (Shimazu, JpGU 2022 and 2023). Each mouth
// is a feature, measured by its last MOUTH_RUN metres down to the sea, and the ground round it is its
// fan, out to a reach that grows with the root of the land it drains: what the stream lays there is
// read by the rows of SURFACES (the fields fan and grade).
BLOCKS_GRADE :: 1.0/60
SAND_GRADE   :: 1.0/400
MOUTH_RUN    :: 300
FAN          :: [2]f32{30, 200}   // metres a fan reaches, and more for each root of a km² drained (a guess)

mouths_make :: proc() {
	g := land.grid
	n := g.n
	// Down each stream: the mouth it reaches, how far off, and the farthest point of its main stem (the
	// cells draining at least half what its mouth does) within MOUTH_RUN of it.
	mouth, run := make([]i32, n*n, context.temp_allocator), make([]f32, n*n, context.temp_allocator)
	far, top := make([]f32, n*n, context.temp_allocator), make([]f32, n*n, context.temp_allocator)
	for ci in g.order {
		c, r := int(ci), int(g.next[ci])
		mouth[c] = i32(c) if r == -1 else mouth[r] if r >= 0 else -1
		if mouth[c] < 0 do continue
		if r >= 0 do run[c] = run[r] + span(g, c, r)
		m := int(mouth[c])
		if run[c] <= MOUTH_RUN && g.area[c] >= g.area[m]/2 && run[c] >= far[m] do far[m], top[m] = run[c], g.z[c]
	}
	if len(land.mouth) != n*n {
		sparse_free(land.mouth)
		land.mouth = sparse_make(u16, n*n)
	}
	near := make([]f32, n*n, context.temp_allocator)
	kinds, largest: [3]int   // how many of each grade of load, and the largest of each
	largest = -1
	dm := fast_div_make(n)
	d64, half := f64(g.d), region.size/2
	#no_bounds_check for ci in g.order do if g.next[ci] == -1 && g.area[ci] >= HEAD_AREA && rivers.stream[ci] {
		c := int(ci)
		cx, cy := fast_divmod(c, dm)
		if region.on_continent {
			sea_nb := false
			for o in OFFSETS {
				x, z := cx + o.x, cy + o.y
				if x >= 0 && z >= 0 && x < n && z < n && g.sea[z*n + x] {
					sea_nb = true
					break
				}
			}
			if !sea_nb do continue
		}
		grade := max(top[c], 0)/(far[c] + g.d/2)   // the fall to the sea, from the middle of its last cell
		reach := FAN[0] + FAN[1]*math.sqrt(g.area[c]/1e6)
		at := [2]f64{(f64(cx) + 0.5)*d64 - half, (f64(cy) + 0.5)*d64 - half}
		append(&region.features, Feature{kind = .Mouth, at = at, reach = reach, size = land.flow[c], cause = -1,
			measured = {{"km² draining to it", g.area[c]/1e6}, {"its fall in a metre over its last 300 m", grade}, {"how open its shore is to the swell", land.swell[land_idx_xy(cx, cy)]}}})
		k := 0 if grade > BLOCKS_GRADE else 1 if grade > SAND_GRADE else 2
		kinds[k] += 1
		if largest[k] < 0 || g.area[c] > region.features[largest[k]].measured[0].value*1e6 do largest[k] = len(region.features) - 1
		r := int(reach/g.d) + 1
		id_mouth := u16(len(region.features))
		for y in max(cy - r, 0)..=min(cy + r, n - 1) {
			ky := (f64(y) + 0.5)*d64 - half
			yrow := y*n
			for x in max(cx - r, 0)..=min(cx + r, n - 1) {
				kk := yrow + x
				kx := (f64(x) + 0.5)*d64 - half
				if d := 1 - f32(math.hypot(kx - at.x, ky - at.y))/reach; d > near[kk] do near[kk], land.mouth[kk] = d, id_mouth
			}
		}
	}
	fmt.printf("mouths: %d streams reach sea level; %d falling more than 1 in 60 over their last 300 m bring blocks, %d gravel, %d sand and silt", kinds[0] + kinds[1] + kinds[2], kinds[0], kinds[1], kinds[2])
	LOADS := [3]string{"bringing blocks", "bringing gravel", "bringing sand"}
	for f, k in largest do if f >= 0 {
		m := region.features[f]
		fmt.printf("; the largest %s at %.0f, %.0f, draining %.2f km²", LOADS[k], m.at.x + f64(region.origin.x), m.at.y + f64(region.origin.y), m.measured[0].value)
	}
	fmt.println()
}

// The rock a stream's blocks and gravel are of: the rock upstream, where that was read, or else the
// strongest bed in the 40 m it cuts down through at its mouth, since a weak one breaks to sand.
mouth_rock :: proc(f: Feature) -> (m: Mat) {
	c := land_cell(f.at.x, f.at.y)
	if len(land.pebble) > 0 && land.pebble[c] != .Air do return land.pebble[c]
	for d := f32(0.5); d < 40; d += 4 {
		if k := rock_in(land.grid.z[c] - d, cell_under(land.grid, c), ROCK_SIM); d == 0.5 || MATERIALS[k].strength > MATERIALS[m].strength do m = k
	}
	return
}

// The stream mouth whose fan a point lies on, if any, and how near its mouth: 1 there, 0 at the fan's edge.
fan_at :: proc(x, z: f64) -> (f: ^Feature, near: f32) {
	k := land.mouth[land_cell(x, z)]
	if k == 0 do return nil, 0
	f = &region.features[k - 1]
	return f, max(1 - f32(math.hypot(x - f.at.x, z - f.at.y))/f.reach, 0)
}

tile_river_cut :: proc(h: f32, x, z, cell: f64, site: ^Ground) -> (cut: f32, gravel: bool, water: f32) {
	// Wide continental river belts (>= 32 m wide) are carved directly into the 16 m grid;
	// read their continuous water surface and seasonal flood rise directly from land.belt.
	if region.on_continent && len(land.belt) > 0 && cell <= COARSE {
		if stage, rise, on_belt := belt_at(x, z); on_belt {
			if h < stage {
				site.rise = rise
				return h, true, stage
			}
			if h < stage + 0.65 do return h, true, NO_WATER
		}
	}
	r, ok := river_near(f32(x), f32(z))
	if !ok || cell > COARSE || (region.on_continent && r.half >= BELT_HALF) do return h, false, NO_WATER
	d := r.d
	if cell > 1 {
		d = max(d - 0.71*f32(cell), 0)
	} else {
		hx, hz := hash_pos(x, z)
		d = max(d + 0.22*r.half*fbm(hx, hz, 9, 1, 2, hash_seed() + 210), 0)   // a ragged water's edge
	}
	bar, undercut := max(r.inside, 0), max(-r.inside, 0)
	edge := r.half*(1.2 + 0.6*bar)   // where the bank top is reached
	stones := edge if r.gorge else max(r.bed*(1 + 0.3*bar), edge)   // the bed of stones, at the bank top's level, out to here; a gorge's walls rise from the water
	top := stones + (0.3 if r.gorge else 1.5)   // the bank top is level this far, which keeps the water's edge in its banks
	floor := top + (max(1.5, 0.3*(h - r.bank)) if r.gorge else r.half*2 + 5)   // and a gorge's walls rise from it, leaning back a little
	if r.former > 0 && !r.gorge && d > stones && abs(h - r.bank) < 2 && h > 1 {
		site.former = r.former*smoothstep(stones, top + 0.5, d)
		surface := math.lerp(math.ceil(r.bank - FREEBOARD + 0.3), h, smoothstep(top, floor, d))
		return surface - 1.1*site.former, false, NO_WATER
	}
	if d >= floor do return h, false, NO_WATER
	level := r.bank - FREEBOARD
	bed := level - (0.15 if r.lip else river_depth(r.half) + r.pool)
	// Once the channel is under the sea it can scour a way through a
	// shoal, but it cannot raise gravel banks across a deeper bay.
	if level <= SEA_SURFACE {
		if h <= bed do return h, false, NO_WATER
		core := max(0.6*r.half, 0.71)
		across := r.d if h < SEA_SURFACE else d
		return math.lerp(bed, h, smoothstep(core, core + r.half, across)), false, NO_WATER
	}
	// The bank top is a whole block that stands at least 30 cm clear of the water. Ground
	// is cut into whole blocks, and a bank that rounded down would let the river out.
	crest := math.ceil(level + 0.3)
	// A square crossed by the centre line can be half its diagonal
	// away. Leave at least that one thread below the water after block
	// rounding, and a wet core across the lip of a fall.
	thread := r.d <= 0.71*f32(cell) || r.fall && d <= 0.8*r.half
	if thread do d = min(d, 0.5*r.half)
	if d < edge {
		site.rise = r.rise
		steep := bed + (crest - bed)*smoothstep(r.half*(0.55 + 0.3*undercut), r.half*1.2, d)
		ramp := bed + (crest - bed)*d/edge
		cut = math.lerp(steep, ramp, bar)
		if thread && math.round(cut) >= level - 0.05 do cut = math.floor(level - 0.05) + 0.49
		return cut, !r.fall && (bar > 0.35 || math.round(cut) < level - 0.05), level   // gravel on a bar, or where the block's top is under water; a fall's lip is rock
	}
	if d < stones do return crest, true, NO_WATER
	return math.lerp(crest, h, smoothstep(top, floor, d)), false, NO_WATER
}
