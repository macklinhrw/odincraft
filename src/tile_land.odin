package main

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:slice"

// The continental halo can be solid land all the way to the outer row.
// Keep dense routing and weathering passes here. The island passes skip
// empty spans and rely on a sea border around every land cell.

ONWARD :: -3 // water leaves the halo over land

tile_route :: proc(g: ^Grid, trace: f32 = 0.001) #no_bounds_check {
	n := g.n
	clear(&g.order)
	heap_clear(&g.heap)
	copy(g.seen, g.sea)
	slice.fill(g.next, -1)
	copy(g.fill, g.z)
	// The flood starts from the land beside the sea or the grid's edge, row by row. Away from the edge
	// eight cells are read at once, a byte each in one word, so open sea and the land away from the
	// shore are passed eight at a time.
	seed :: #force_inline proc(g: ^Grid, c: int) {
		g.fill[c] = max(g.z[c], 0.05)
		g.seen[c] = true
		heap_push(&g.heap, {g.fill[c], i32(c)})
	}
	beside_sea_edge :: #force_inline proc(sea: []bool, x, y, n: int) -> bool {
		for o in OFFSETS {
			nx, ny := x + o.x, y + o.y
			if nx >= 0 && ny >= 0 && nx < n && ny < n && sea[ny*n + nx] do return true
		}
		return false
	}
	eight :: #force_inline proc(sea: []bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&sea[c])) }
	for y in 0..<n {
		for x := 0; x < n; {
			c := y*n + x
			if y > 0 && y < n - 1 && x > 0 && x + 9 <= n {
				shore := ~eight(g.sea, c) & 0x0101010101010101 & (eight(g.sea, c - n - 1) | eight(g.sea, c - n) | eight(g.sea, c - n + 1) | eight(g.sea, c - 1) |
					eight(g.sea, c + 1) | eight(g.sea, c + n - 1) | eight(g.sea, c + n) | eight(g.sea, c + n + 1))
				for ; shore != 0; shore &= shore - 1 do seed(g, c + int(intrinsics.count_trailing_zeros(shore))/8)
				x += 8
				continue
			}
			if !g.sea[c] {
				on_rim := x == 0 || y == 0 || x == n - 1 || y == n - 1
				near_sea := beside_sea(g.sea, c, n) if !on_rim else beside_sea_edge(g.sea, x, y, n)
				if on_rim || near_sea {
					if region.on_continent && on_rim && !near_sea do g.next[c] = ONWARD
					seed(g, c)
				}
			}
			x += 1
		}
	}
	sinks: [dynamic]i32
	defer delete(sinks)
	for v in region.vents do if v.fallen {
		lowest := -1
		x0, y0, r := int((v.at.x + region.size/2)/f64(g.d)), int((v.at.y + region.size/2)/f64(g.d)), int(v.crater/g.d)
		for y in max(y0 - r, 0)..=min(y0 + r, n - 1) do for x in max(x0 - r, 0)..=min(x0 + r, n - 1) {
			if c := y*n + x; (x - x0)*(x - x0) + (y - y0)*(y - y0) <= r*r && !g.seen[c] && (lowest < 0 || g.z[c] < g.z[lowest]) do lowest = c
		}
		if lowest < 0 do continue
		g.seen[lowest] = true
		heap_push(&g.heap, {g.fill[lowest], i32(lowest)})
		append(&sinks, i32(lowest))
	}
	offsets, ahead := OFFSETS, [8]int{}
	for o, k in offsets do ahead[k] = o.y*n + o.x
	for g.heap.n > 0 {
		item := heap_pop(&g.heap)
		c := int(item.c)
		append(&g.order, item.c)
		// The neighbours not yet reached, a bit each in the order of OFFSETS, read before any is
		// marked (none is another's), so the loop over them branches once for each it reaches.
		y := c/n
		x := c - y*n
		open: u32
		if x > 0 && y > 0 && x < n - 1 && y < n - 1 {
			for k in 0..<8 do open |= u32(!g.seen[c + ahead[k]]) << u32(k)
		} else {
			for o, k in offsets do if x + o.x >= 0 && y + o.y >= 0 && x + o.x < n && y + o.y < n do open |= u32(!g.seen[c + ahead[k]]) << u32(k)
		}
		for ; open != 0; open &= open - 1 {
			k := intrinsics.count_trailing_zeros(open)
			nb := c + ahead[k]
			g.seen[nb] = true
			g.fill[nb] = max(g.z[nb], item.h + trace*step(g, c, offsets[k]))   // a filled hollow keeps a trace of slope
			g.next[nb] = item.c
			heap_push(&g.heap, {g.fill[nb], i32(nb)})
		}
	}
	// Every cell flooded is land, and each finds its own way down, whatever the order.
	shared(n, rows(n), g, proc(g: ^Grid, lo, hi: int) {
		n := g.n
		#no_bounds_check for y in lo..<hi do for x in 0..<n {
			c := y*n + x
			if g.sea[c] do continue
			best := g.next[c]
			steepest: f32
			if best == ONWARD {
				out_h := tile_outward_h(g, x, y)
				steepest = max((g.fill[c] - out_h)/g.d, 0)
			} else {
				steepest = g.fill[c]/g.d if best < 0 else (g.fill[c] - g.fill[best])/span(g, c, int(best))
			}
			for o in OFFSETS {
				if x + o.x < 0 || y + o.y < 0 || x + o.x >= n || y + o.y >= n do continue
				nb := c + o.y*n + o.x
				sea := g.sea[nb]
				s := (g.fill[c] - (0 if sea else g.fill[nb]))/step(g, c, o)
				if s > steepest do steepest, best = s, (-1 if sea else i32(nb))
			}
			g.next[c] = best
			g.area[c] = g.d*g.d*(wear(g, c, g.z[c] - 0.5).runs if rocks.sinks else 1)   // what sinks into the rock runs on under the ground, and cuts nothing
		}
	})
	for c in sinks do if g.next[c] < 0 do g.next[c] = SINK
	if region.on_continent && len(g.inflows) > 0 {
		for inf in g.inflows do if inf.cell >= 0 && int(inf.cell) < n*n && !g.sea[inf.cell] do g.area[inf.cell] += inf.area_m2
	}
	#reverse for c in g.order {
		if r := g.next[c]; r >= 0 do g.area[r] += g.area[c]
	}
}

tile_face_holds :: #force_inline proc(g: ^Grid, c: int, below, z, run, face: f32) -> f32 {
	hi := max(z, below + 1)
	sum: f32
	for k in 0..<4 {
		y := below + (hi - below)*(f32(k) + 0.5)/4
		sum += wear(g, c, y).limit
	}
	return below + (sum/4)*run*face
}

tile_erode :: proc(g: ^Grid, dt: f32) #no_bounds_check {
	on_cont := region.on_continent
	for ci in g.order {
		c := int(ci)
		below, run: f32 = 0, g.d
		if g.next[c] == ONWARD {
			// Inland continental tile rim: pinned at Macro baselevel, never eroded against sea level.
			g.load[c] = 0
			if !g.keep do g.weathered[c] = weathered_share(g.weathered[c], 0, dt, 1)
			continue
		}
		if g.next[c] == SINK || (g.keep && g.fill[c] > g.z[c] + 0.01) || (on_cont && g.lake_floor != nil && g.z[c] < g.lake_floor[c]) {   // nothing runs on from a sink to cut it, and a lake's floor is still
			g.z[c] += g.uplift[c]*g.lift*dt
			g.load[c] = 0
			if !g.keep do g.weathered[c] = weathered_share(g.weathered[c], 0, dt, 1)
			continue
		}
		if r := g.next[c]; r >= 0 {
			below, run = g.z[r], span(g, c, int(r))
			if g.face[r] != 1 do g.face[c] = 1 + (g.face[r] - 1)*math.exp(-run/100)   // a cliff the sea undercuts eases over 100 m inland
			else do g.face[c] = 1   // as that gives where it has eased to nothing, without the exp
		}
		law := wear(g, c, g.z[c])
		// On continental tiles, big rivers (>=6 km²) are transport-limited (graded alluvial profiles
		// already equilibrated in Macro), while headwaters incise at full detachment-limited power.
		eff_area := g.area[c]/(1 + g.area[c]/6e6) if on_cont else g.area[c]
		f := ERODE*g.soft[c]*law.erodes*math.sqrt(eff_area)*dt/run
		z := (g.fill[c] + g.uplift[c]*g.lift*dt + f*below)/(1 + f)
		was := g.z[c] + g.uplift[c]*g.lift*dt
		lim := tile_face_holds(g, c, below, z, run, g.face[c]) if on_cont else below + law.limit*run*g.face[c]
		g.z[c] = clamp(z, below + 0.001*run, lim)
		cut := max(was - g.z[c], 0)
		g.load[c] = cut*g.d*g.d
		if !g.keep do g.weathered[c] = weathered_share(g.weathered[c], cut, dt, law.erodes)
	}
	#reverse for c in g.order do if r := g.next[c]; r >= 0 do g.load[r] += g.load[c]
}

tile_creep :: proc(g: ^Grid, dt: f32) {
	Creep :: struct { g: ^Grid, k: f32 }
	rounds := int(math.ceil(CREEP*dt/(0.2*g.d*g.d)))
	cr := Creep{g, CREEP*dt/(f32(rounds)*g.d*g.d)}
	for _ in 0..<rounds {
		// g.fill holds the ground as it stood: free to use, since route rebuilds it.
		shared(g.n, rows(g.n), g, proc(g: ^Grid, lo, hi: int) { for c in lo*g.n..<hi*g.n do g.fill[c] = max(g.z[c], 0) })
		shared(g.n, rows(g.n), &cr, proc(cr: ^Creep, lo, hi: int) {
			g, n, old := cr.g, cr.g.n, cr.g.fill
			for y in max(lo, 1)..<min(hi, n - 1) {
				for x in 1..<n - 1 {
					c := y*n + x
					if g.sea[c] do continue
					// Ash on volcanoes and weathered debris on the ranges creep
					// where they can collect. Bare faces follow the rock alone.
					rate := wear(g, c, old[c]).creep
					mantle := region.story.mantle
					if region.shape.skew > 0 || mantle > 0 do mantle += 0.14*g.weathered[c]
					if mantle > rate do rate = math.lerp(mantle, rate, smoothstep(0.7, 1.2, math.hypot(old[c + 1] - old[c - 1], old[c + n] - old[c - n])/(2*g.d)))
					g.z[c] = max(old[c] + cr.k*rate*(old[c - 1] + old[c + 1] + old[c - n] + old[c + n] - 4*old[c]), 0.02)
				}
			}
		})
	}
}

tile_coast :: proc(g: ^Grid, dt: f32) {
	n := g.n
	if g.open == nil do g.open = make([]i32, (n + 1)*(n + 1))
	// Where the sea floor rises with the island, and in a warm sea coral builds a reef up from it to
	// just under the sea wherever the water is shallow enough, which grows out as a flat at the sea's
	// level while the sea stands, so that each stand of the sea leaves a terrace as the island rises.
	if sh := region.shape; sh.bank > 0 || sh.reef > 0 do for c in 0..<n*n do if g.sea[c] {
		g.z[c] += f32(sh.bank)*g.uplift[c]*g.lift*dt
		if g.z[c] > -REEF_DEPTH && g.z[c] < -REEF_TOP do g.z[c] = min(g.z[c] + f32(sh.reef)*dt, -REEF_TOP)
		if g.z[c] > 0 do g.sea[c], g.cut[c] = false, 0
	}
	open := sea_table(g, into = g.open)
	// Each cell on its own, shared among threads: the platform wears deeper, and each land cell beside
	// the sea is marked in `seen`, which is free to use, since route rebuilds it.
	Wear :: struct { g: ^Grid, dt: f32 }
	w := Wear{g, dt}
	shared(n, rows(n), &w, proc(w: ^Wear, lo, hi: int) {
		g, n := w.g, w.g.n
		for c in lo*n..<hi*n {
			if g.sea[c] && g.z[c] > -WAVE_BASE do g.z[c] -= ABRADE*w.dt*(1 + g.z[c]/WAVE_BASE)
			if g.sea[c] do continue
			x, y := c%n, c/n
			beside := false
			for o in OFFSETS {
				nx, ny := x + o.x, y + o.y
				if nx >= 0 && ny >= 0 && nx < n && ny < n do beside ||= g.sea[ny*n + nx]
			}
			g.seen[c] = beside
		}
	})
	r := max(int(FETCH/g.d), 2)
	bearing := math.to_radians(f32(region.shape.swell))
	ahead := [2]int{int(math.round(math.sin(bearing)*f32(r))), int(math.round(-math.cos(bearing)*f32(r)))}
	back := max(int(100/g.d), 1)   // the cliff is the highest ground this many cells inland
	for ci in g.order {
		c := int(ci)
		if !g.seen[c] do continue
		x, y := c%n, c/n
		cliff, deep: f32   // the highest ground and the deepest water within 100 m
		for j in max(y - back, 0)..=min(y + back, n - 1) do for i in max(x - back, 0)..=min(x + back, n - 1) do cliff, deep = max(cliff, g.z[j*n + i]), max(deep, -g.z[j*n + i])
		exposed := exposure(open, n, x, y, r, ahead)
		law := wear(g, c, 0.5)
		if exposed >= SHELTER do g.cut[c] += WAVES*dt*exposed*law.erodes*min(deep/WAVE_BASE, 1)/(cliff + PLATFORM)
		if g.cut[c] >= g.d {
			g.z[c], g.sea[c], g.weathered[c] = -PLATFORM, true, 0
			for o in OFFSETS {
				nx, ny := x + o.x, y + o.y
				if nx >= 0 && ny >= 0 && nx < n && ny < n do g.seen[ny*n + nx] = true   // the cells after it beside it now lie beside the sea
			}
		}
		// A face the waves undercut stands steeper than the rock holds on a hillside: up to twice
		// as steep where the shore is open, and no steeper than a hillside where it is sheltered.
		g.face[c] = 1 + smoothstep(SHELTER, 0.2, exposed)
	}

	// Follow each stream's load through the connected, sheltered water of its bay.
	if region.shape.silt == 0 do return
	if g.reached == nil do g.reached = make([]i32, n*n)
	bed := make([dynamic]Deposit)
	defer delete(bed)
	for ci in g.order do if g.next[ci] == -1 && g.area[ci] >= CHANNEL_AREA && g.load[ci] > 0 {
		tile_bay_fill(g, ci, g.load[ci]*f32(region.shape.silt), r, ahead, &bed)
	}
}

tile_bay_fill :: proc(g: ^Grid, mouth: i32, load: f32, r: int, ahead: [2]int, bed: ^[dynamic]Deposit) {
	n := g.n
	clear(bed)
	g.mouths += 1
	heap_clear(&g.heap)
	heap_push(&g.heap, {0, mouth})
	FRONT :: 80   // width in metres over which the deposit thins out into the deeper bay
	need, room, edge := load/(g.d*g.d), f32(0), f32(1e9)
	for g.heap.n > 0 {
		item := heap_pop(&g.heap)
		k := int(item.c)
		if item.h > edge + FRONT do break
		if item.c != mouth {
			if item.h > g.fill[k] do continue
			waves := exposure(g.open, n, k%n, k/n, r, ahead)
			if waves >= SHELTER do continue
			// As the water opens to the swell, only the deeper bed keeps its silt.
			top := max(FLAT - FLAT_FALL*item.h, FLAT_FOOT) - WAVE_BASE*smoothstep(0.8*SHELTER, SHELTER, waves)
			if thick := top - g.z[k]; thick > 0 {
				append(bed, Deposit{k, item.h, thick})
				room += thick
				if room >= need do edge = min(edge, item.h)
			}
		}
		for o in OFFSETS {
			x, y := k%n + o.x, k/n + o.y
			c := y*n + x
			if x < 0 || y < 0 || x >= n || y >= n || !g.sea[c] || i32(c) == mouth do continue
			d := item.h + step(g, k, o)
			if g.reached[c] == g.mouths && g.fill[c] <= d do continue
			g.reached[c], g.fill[c] = g.mouths, d
			heap_push(&g.heap, {d, i32(c)})
		}
	}
	// The front ends between the first distance that could take the whole load if filled
	// to the brim, and one front-width farther. Share the last of the silt over that slope.
	lo, hi := edge, edge + FRONT
	if room >= need do for _ in 0..<20 {
		end, sum := (lo + hi)/2, f32(0)
		for p in bed^ do sum += p.thickness*smoothstep(0, FRONT, end - p.distance)
		if sum > need do hi = end
		else do lo = end
	}
	for p in bed^ {
		g.z[p.c] += p.thickness*smoothstep(0, FRONT, lo - p.distance)
		if g.z[p.c] > 0 do g.sea[p.c] = false
	}
}

tile_land_finish :: proc(g: ^Grid, all := true) -> (highest: f32) {
	n := g.n
	for level in 1..<len(land.z) {
		m := n >> uint(level)
		fine := land.z[level - 1]
		delete(land.z[level])
		land.z[level] = make([]f32, m*m)
		for c in 0..<m*m {
			k := (c/m)*2*(m*2) + (c%m)*2
			land.z[level][c] = (fine[k] + fine[k + 1] + fine[k + m*2] + fine[k + m*2 + 1])/4
		}
	}
	delete(land.slope); delete(land.wet); delete(land.live)
	land.slope, land.wet = make([]f32, n*n), make([]f32, n*n)
	for y in 1..<n - 1 {
		for x in 1..<n - 1 {
			c := y*n + x
			dx, dz := g.z[c + 1] - g.z[c - 1], g.z[c + n] - g.z[c - n]
			land.slope[c] = math.sqrt(dx*dx + dz*dz)/(2*g.d)
			// Wetness follows the land draining to a place: none on a ridge, full in a valley floor.
			if !g.sea[c] do land.wet[c] = clamp((math.log10(g.area[c]) - 2.6)/2.4, 0, 1)
			highest = max(highest, g.z[c])
		}
	}
	if !all {
		tile_land_drained(g)
		return
	}
	// Spread wetness out from the channels into the ground beside them.
	scratch := make([]f32, n*n)
	defer delete(scratch)
	for _ in 0..<3 {
		copy(scratch, land.wet)
		for y in 1..<n - 1 {
			for x in 1..<n - 1 {
				c := y*n + x
				land.wet[c] = (scratch[c]*2 + scratch[c - 1] + scratch[c + 1] + scratch[c - n] + scratch[c + n])/6
			}
		}
	}
	live := make([]bool, n*n, context.temp_allocator)
	for c in 0..<n*n do live[c] = !g.sea[c] && land.lake[c] == 0 && g.z[c] >= 2 && land.slope[c] <= LIVABLE
	group, sizes := patches(n, live, 1)
	land.live = make([]u64, (n*n + 63) >> 6)
	for c in 0..<n*n do if group[c] >= 0 && f32(sizes[group[c]])*g.d*g.d >= 10_000 do land.live[c >> 6] |= u64(1) << uint(c & 63)
	tile_land_local(g)
	return
}

tile_land_local :: proc(g: ^Grid) {
	n := g.n
	for f in ([?][]f32{land.facing, land.hump, land.inland, land.sun, land.exposed, land.soil, land.swell, land.lifted, land.surf, land.supply}) do delete(f)
	land.facing, land.hump, land.inland, land.lifted = make([]f32, n*n), make([]f32, n*n), make([]f32, n*n), make([]f32, n*n)
	land.sun, land.exposed, land.soil, land.swell = make([]f32, n*n), make([]f32, n*n), make([]f32, n*n), make([]f32, n*n)
	land.surf, land.supply = make([]f32, n*n), make([]f32, n*n)

	// Distance to the sea, nearest first: each cell takes the sea cell nearest a neighbour
	// already reached, which is near enough the true nearest that no contour shows the grid.
	// On continental tiles, initialize from the Macro continent's true coastal distance (never 1e9)
	// and let Dijkstra refine locally from actual 16 m sea cells.
	from := make([]i32, n*n, context.temp_allocator)   // the sea cell nearest each cell
	heap_clear(&g.heap)
	for c in 0..<n*n {
		from[c] = i32(c)
		if !g.sea[c] {
			if region.on_continent {
				at := middle_of(g, c)
				land.inland[c] = max(continent_ground(at.x + f64(region.origin.x), at.y + f64(region.origin.y)).inland*1000, g.d)
			} else {
				land.inland[c] = 1e9
			}
		} else do for o in OFFSETS {
			if x, y := c%n + o.x, c/n + o.y; x >= 0 && y >= 0 && x < n && y < n && !g.sea[y*n + x] {
				heap_push(&g.heap, {0, i32(c)})
				break
			}
		}
	}
	for g.heap.n > 0 {
		top := heap_pop(&g.heap)
		c := int(top.c)
		if top.h > land.inland[c] do continue   // reached nearer since
		for o in OFFSETS {
			x, y, s := c%n + o.x, c/n + o.y, int(from[c])
			if x < 0 || y < 0 || x >= n || y >= n do continue
			if d := g.d*math.hypot(f32(x - s%n), f32(y - s/n)); d < land.inland[y*n + x] {
				land.inland[y*n + x], from[y*n + x] = d, i32(s)
				heap_push(&g.heap, {d, i32(y*n + x)})
			}
		}
	}

	// A year of clear sky: the sun the sky draws (`sun_dir`), each hour of six days from midwinter
	// to midsummer, each the weaker by 0.7 for every depth of air it comes through.
	sky := make([dynamic][3]f32, context.temp_allocator)
	flat: f32
	for day in 0..<6 do for hour in 0..<24 {
		s := sun_dir(f32(hour) + 0.5, 355 + (f32(day) + 0.5)*365/12)
		if s.y < 0.02 do continue
		append(&sky, s*math.pow(0.7, 1/s.y))
		flat += sky[len(sky) - 1].y
	}

	// Height summed over the squares above and to the left of each corner, the sea as its surface.
	sums, w := make([]f64, (n + 1)*(n + 1), context.temp_allocator), n + 1
	for y in 0..<n {
		row: f64
		for x in 0..<n {
			row += f64(max(g.z[y*n + x], 0))
			sums[(y + 1)*w + x + 1] = sums[y*w + x + 1] + row
		}
	}
	// The wind blows from the swell's bearing, which it raised.
	Local :: struct { g: ^Grid, sky: [][3]f32, flat: f32, sums: []f64, open: []i32, fetch: int, wind: [2]f32, ahead: [2]int }
	l := Local{g = g, sky = sky[:], flat = flat, sums = sums, open = sea_table(g), fetch = max(int(FETCH/g.d), 2)}
	bearing := math.to_radians(f32(region.shape.swell))
	l.wind = {math.sin(bearing), -math.cos(bearing)}   // toward where it comes from
	l.ahead = {int(math.round(l.wind.x*f32(l.fetch))), int(math.round(l.wind.y*f32(l.fetch)))}
	// How high the wind has been lifted when it reaches each place, sea or land: the highest ground
	// it crossed in the last 400 m, less a metre for each four it has run on since, sinking and
	// drying in the lee. Cloud caps the ground where this passes the cloud base (`cloud_top`).
	shared(n, rows(n), &l, proc(l: ^Local, lo, hi: int) {
		g, n, wind := l.g, l.g.n, l.wind
		for c in lo*n..<hi*n {
			if region.on_continent {
				at := middle_of(g, c)
				wx, wz := at.x + f64(region.origin.x), at.y + f64(region.origin.y)
				land.lifted[c] = continent_ground(wx, wz).lifted
			}
			for d := f32(0); d <= 400; d += g.d {
				fi, fj := int(math.floor(f32(c%n) + 0.5 + wind.x*d/g.d)), int(math.floor(f32(c/n) + 0.5 + wind.y*d/g.d))
				h: f32
				if fi >= 0 && fj >= 0 && fi < n && fj < n {
					h = g.z[fj*n + fi]
				} else if region.on_continent {
					at := middle_of(g, c)
					h = continent_height_at(at.x + f64(region.origin.x) + f64(wind.x*d), at.y + f64(region.origin.y) + f64(wind.y*d))
				} else {
					i, j := clamp(fi, 0, n - 1), clamp(fj, 0, n - 1)
					h = g.z[j*n + i]
				}
				land.lifted[c] = max(land.lifted[c], h - d/4)
			}
		}
	})
	tile_land_drained(g)
	shared(len(g.order), 2048, &l, proc(l: ^Local, lo, hi: int) {
		g, n, wind, w, open, fetch, ahead := l.g, l.g.n, l.wind, l.g.n + 1, l.open, l.fetch, l.ahead
		for ci in g.order[lo:hi] {
			c := int(ci)
			x, y := c%n, c/n
			x0, x1 := max(x - 1, 0), min(x + 1, n - 1)
			y0, y1 := max(y - 1, 0), min(y + 1, n - 1)
			dx := (g.z[y*n + x1] - g.z[y*n + x0])/(f32(max(x1 - x0, 1))*g.d)
			dz := (g.z[y1*n + x] - g.z[y0*n + x])/(f32(max(y1 - y0, 1))*g.d)
			land.facing[c] = math.mod(math.to_degrees(math.atan2(-dx, dz)) + 360, 360)
			up := [3]f32{-dx, 1, -dz}/math.sqrt(dx*dx + dz*dz + 1)
			for s in l.sky do land.sun[c] += max(up.x*s.x + up.y*s.y + up.z*s.z, 0)/l.flat
			hx0, hy0, hx1, hy1 := max(x - HUMP, 0), max(y - HUMP, 0), min(x + HUMP + 1, n), min(y + HUMP + 1, n)
			land.hump[c] = g.z[c] - f32((l.sums[hy1*w + hx1] - l.sums[hy0*w + hx1] - l.sums[hy1*w + hx0] + l.sums[hy0*w + hx0])/f64((hx1 - hx0)*(hy1 - hy0)))
			// Exposure: the steepest rise of the ground toward the wind within 300 m (Winstral's index),
			// lower on a hump and higher in a hollow, and the salt off the first sea toward the wind, by
			// the share of open sea in the kilometre beyond it, fading over a kilometre inland.
			rise, salt, hit := f32(-1), f32(0), false
			for d := g.d; d < 3000 && !(hit && d > 300); d += g.d if d < 300 else 2*g.d {
				fi, fj := int(math.floor(f32(x) + 0.5 + wind.x*d/g.d)), int(math.floor(f32(y) + 0.5 + wind.y*d/g.d))
				if fi >= 0 && fj >= 0 && fi < n && fj < n {
					if d <= 300 do rise = max(rise, (max(g.z[fj*n + fi], 0) - g.z[c])/d)
					if g.sea[fj*n + fi] && !hit do salt, hit = share(open, n, fi + ahead.x, fj + ahead.y, fetch)*math.exp(-d/1000), true
				} else if region.on_continent {
					at := middle_of(g, c)
					ms := continent_ground(at.x + f64(region.origin.x) + f64(wind.x*d), at.y + f64(region.origin.y) + f64(wind.y*d))
					if d <= 300 do rise = max(rise, (max(ms.h, 0) - g.z[c])/d)
					if ms.inland < 0 && !hit do salt, hit = clamp(-ms.inland/2.0, 0, 1)*math.exp(-d/1000), true
				} else {
					i, j := clamp(fi, 0, n - 1), clamp(fj, 0, n - 1)
					if d <= 300 do rise = max(rise, (max(g.z[j*n + i], 0) - g.z[c])/d)
					if g.sea[j*n + i] && !hit do salt, hit = share(open, n, i + ahead.x, j + ahead.y, fetch)*math.exp(-d/1000), true
				}
			}
			land.exposed[c] = 1 - (1 - clamp(0.5 - 2*rise + land.hump[c]/40, 0, 1))*(1 - salt)
			for o in OFFSETS {
				nx, ny := x + o.x, y + o.y
				if nx >= 0 && ny >= 0 && nx < n && ny < n && g.sea[ny*n + nx] do land.swell[c] = exposure(open, n, x, y, fetch, ahead)
			}
			// Soil gathers in hollows and where water collects, thins on humps and as the ground
			// steepens toward what it holds, and lies deeper over weak rock, which weathers faster.
			// Within a few metres of a stream the floods lay silt as well.
			steep := min(land.slope[c]/SOIL_HOLDS, 1)
			weak := 1.3 - 0.6*MATERIALS[rock_in(g.z[c] - 0.5, grid_under(g, c), ROCK_SIM)].strength
			// Incision exposes fresh rock. Only soil made in place depends on how long it has weathered.
			residual := (clamp(1 - land.hump[c]/12, 0.3, 2.5) + 1.5*land.wet[c])*(1 - 0.7*steep*steep)*weak*(0.55 + 0.45*g.weathered[c])
			// Height above the nearest stream alone also selects the bed of
			// a waterfall. Fine overbank soil settles on low-gradient ground.
			silt := 2*clamp(1 - land.above[c]/4, 0, 1)*smoothstep(0.16, 0.035, land.slope[c])
			land.soil[c] = min(residual + silt, 4)
			// A slide's scar is bare rock and its debris rubble; soil weathers back on both with the years.
			if s := land.slid[c]; abs(s) > 0.5 && landslide.feature < len(region.features) do land.soil[c] = min(land.soil[c], (0.3 if s > 0 else 0) + SOIL_GROWS*region.features[landslide.feature].age)
		}
	})
	// The shore the waves work (step 15): each place within 48 m of it, on land or at sea, takes the
	// swell of the shore round it, the nearest the most; and each river's mouth gives the shore sand
	// for 320 m along it, as much as the square root of the km² it drains, up to 1.
	shared(n, rows(n), g, proc(g: ^Grid, lo, hi: int) {
		n := g.n
		for y in max(lo, 3)..<min(hi, n - 3) do for x in 3..<n - 3 {
			c := y*n + x
			if !g.sea[c] && land.inland[c] > 48 do continue
			sum, weight: f32
			for j in -3..=3 do for i in -3..=3 do if s := land.swell[c + j*n + i]; s > 0 {
				w := 1/(1 + math.hypot(f32(i), f32(j)))
				sum, weight = sum + w*s, weight + w
			}
			if weight > 0 do land.surf[c] = sum/weight
		}
	})
	tile_land_rain()
	tile_land_flow(g)
	for ci in g.order do if g.next[ci] == -1 && g.area[ci] >= CHANNEL_AREA {
		x, y, r := int(ci)%n, int(ci)/n, 20
		for j in max(y - r, 0)..=min(y + r, n - 1) do for i in max(x - r, 0)..=min(x + r, n - 1) {
			k := j*n + i
			if land.surf[k] > 0 do land.supply[k] = max(land.supply[k], min(math.sqrt(g.area[ci]/1e6), 1)*(1 - math.hypot(f32(i - x), f32(j - y))/f32(r)))
		}
	}
}

tile_land_drained :: proc(g: ^Grid) {
	delete(land.above); delete(land.valley); delete(land.table)
	land.above, land.valley, land.table = make([]f32, g.n*g.n), make([]f32, g.n*g.n), make([]f32, g.n*g.n)
	for ci in g.order {
		c, r := int(ci), g.next[ci]
		if r == ONWARD {
			// Inland tile exit: height over stream is local relief above the outward valley, never height above sea.
			out_h := tile_outward_h(g, c%g.n, c/g.n)
			land.above[c] = 0 if g.area[c] >= CHANNEL_AREA else min(max(g.z[c] - out_h, 0), 25)
		} else {
			land.above[c] = 0 if g.area[c] >= CHANNEL_AREA || r == SINK else g.z[c] if r < 0 else g.z[c] - g.z[r] + land.above[r]
		}
		land.valley[c] = g.area[c] if g.area[c] >= CHANNEL_AREA || r < 0 else land.valley[r]
		land.table[c] = SANK if r == SINK || r >= 0 && land.table[r] >= SANK || wear(g, c, g.z[c] - 0.5).runs < 0.5 else land.above[c]
	}
}

tile_land_flow :: proc(g: ^Grid) {
	land.hydro = make([]Hydrology, g.n*g.n)
	land.flow = make([]f32, g.n*g.n)
	dry := make([]f32, g.n*g.n)
	defer delete(dry)
	for ci in g.order {
		c := int(ci)
		at := middle_of(g, c)
		p := Point{x = at.x, z = at.y, cell = LAND_CELL}
		runoff, recharge, _ := yield_at(&p)
		// A drier catchment gets less direct flow between rain events.
		contrast := clamp(0.40 + 0.50*dryness(temperature_at(&p), region.climate.swing, max(rain_at(&p), 1)), 0.4, 0.95)
		days := f32(180) if recharge > runoff else 35
		store, _, delayed := season_store(recharge, days, contrast)
		scale := g.d*g.d/(1000*YEAR_SECONDS)
		h := &land.hydro[c]
		h.recharge, h.store, h.through = recharge, store, recharge*scale
		h.low, dry[c], land.flow[c] = runoff*(1 - contrast)*scale, delayed*scale, runoff*scale
	}
	if region.on_continent && len(g.inflows) > 0 {
		for inf in g.inflows {
			if inf.cell < 0 || int(inf.cell) >= g.n*g.n || g.sea[inf.cell] do continue
			land.flow[inf.cell] += inf.flow_m3s
			land.hydro[inf.cell].low += inf.low_m3s
			land.hydro[inf.cell].through += inf.through_m3s
		}
	}
	seep, returned, direct: f64
	#reverse for ci in g.order {
		c, r := int(ci), g.next[ci]
		h := &land.hydro[c]
		if land.table[c] < SANK && h.through > 0 {
			if g.area[c] >= HEAD_AREA || land.lake[c] > 0 {
				h.base = h.through
			} else if r >= 0 && g.area[c] >= SPRING_AREA && h.through >= 0.00002 && land.slope[c] > 0.15 && land.hump[c] < -2 {
				u := grid_under(g, c)
				if is(rock_in(g.z[c]+3, u, ROCK_SIM), PASSES) && !is(rock_in(g.z[c]-2, u, ROCK_SIM), PASSES) {
					if _, _, _, ok := spring_site(g, c); ok do h.spring, h.base = h.through, h.through
				}
			}
		}
		if h.base > 0 {
			land.flow[c] += h.base
			h.low += dry[c]
			dry[c] = 0
			returned += f64(h.base)
		}
		if r >= 0 {
			land.flow[r] += land.flow[c]
			land.hydro[r].low += h.low
			land.hydro[r].through += h.through - h.base
			dry[r] += dry[c]
		} else {
			seep += f64(h.through - h.base)
			direct += f64(land.flow[c])
		}
	}
	fmt.printfln("water in m³/s, %.4f in the surface outlets and closed sinks including %.4f returned from rock, %.4f still under ground at the ends of the paths", direct, returned, seep)
}

tile_spread_flood :: proc(g: ^Grid, h: []Hydrology, streams: []bool, lakes: []u8) {
	heap_clear(&g.heap)
	for c in g.order do if h[c].flood > 0 do heap_push(&g.heap, {1/(1 + g.z[c] + h[c].flood), c})
	for g.heap.n > 0 {
		item := heap_pop(&g.heap)
		c := int(item.c)
		head := g.z[c] + h[c].flood
		if item.h > 1/(1 + head) do continue
		for o in SIDES_OF_CELL {
			x, z := c%g.n + o.x, c/g.n + o.y
			if x < 0 || z < 0 || x >= g.n || z >= g.n do continue
			j := z*g.n + x
			if g.sea[j] || lakes[j] > 0 || streams[j] do continue
			depth := head - 0.12 - g.z[j]
			if depth <= h[j].flood || depth > 2.5 do continue
			h[j].flood = depth
			heap_push(&g.heap, {1/(1 + g.z[j] + depth), i32(j)})
		}
	}
}

tile_tidal_reach :: proc(g: ^Grid, sea: []f32) {
	n := g.n
	q := make([dynamic]i32)
	defer delete(q)
	for c in g.order do if g.z[c] < 1.6 && land.inland[c] <= g.d && land.lake[c] == 0 {
		cx, cz := int(c)%n, int(c)/n
		for o in SIDES_OF_CELL {
			nx, nz := cx + o.x, cz + o.y
			if nx >= 0 && nz >= 0 && nx < n && nz < n && sea[nz*n + nx] > 0 {
				land.hydro[c].salt = 1
				append(&q, c)
				break
			}
		}
	}
	for i := 0; i < len(q); i += 1 {
		c := int(q[i])
		cx, cz := c%n, c/n
		for o in SIDES_OF_CELL {
			nx, nz := cx + o.x, cz + o.y
			if nx < 0 || nz < 0 || nx >= n || nz >= n do continue
			j := nz*n + nx
			if g.sea[j] || g.z[j] >= 1.6 || land.lake[j] > 0 || land.hydro[j].salt > 0 do continue
			if s := land.hydro[c].salt - 0.09; s > 0 {
				land.hydro[j].salt = s
				append(&q, i32(j))
			}
		}
	}
	for c in q do land.hydro[c].salt *= smoothstep(1.6, 0.15, g.z[c])/(1 + 12*land.flow[c])
}

tile_alluvium :: proc(g: ^Grid) {
	n := g.n
	load := make([][2]f32, n*n)
	defer delete(load)
	a := g.d*g.d
	b := &land.sediment
	if region.on_continent && len(g.inflows) > 0 {
		for inf in g.inflows {
			if inf.cell < 0 || int(inf.cell) >= n*n || g.sea[inf.cell] do continue
			load[inf.cell] += inf.sed
			for v, i in inf.sed do b.supplied[i] += f64(v)
		}
	}
	#reverse for ci in g.order {
		c, r := int(ci), g.next[ci]
		h := &land.hydro[c]
		grade: f32
		if r == ONWARD do grade = land.slope[c]
		else if r < 0 do grade = g.fill[c]/g.d
		else do grade = max(g.fill[c] - g.fill[r], 0)/span(g, c, int(r))
		if r != SINK && land.lake[c] == 0 {
			stone := rock_in(g.z[c] - 0.5, grid_under(g, c), ROCK_SIM)
			fraction := clamp(0.95*MATERIALS[stone].strength*(1 - 0.6*g.weathered[c]), 0.04, 0.85)
			rain_area := land.flow[c]*YEAR_SECONDS/2
			cut := min(0.3, 100*ERODE*wear(g, c, g.z[c]).erodes*math.sqrt(rain_area)*grade)
			local := [2]f32{fraction, 1-fraction}*(a*cut)
			load[c] += local
			for v, i in local do b.supplied[i] += f64(v)
		}
		if land.lake[c] > 0 || r == SINK || rivers.stream[c] {
			// The finer load goes on through a gravel bar. Floods also
			// leave silt on adjacent connected flats, away from the bed.
			gravel := 0.43*smoothstep(0.09, 0.002, grade)
			fines := 0.09*smoothstep(0.035, 0.001, grade)
			take := load[c]*[2]f32{gravel, fines}
			if land.lake[c] > 0 || r == SINK {
				take = load[c]
			} else {
				// A level reach on a steep valley side can trap a narrow
				// bar, but cannot blanket the whole 16 m cell in sediment.
				// Carry the excess on downstream with the rest of the load.
				cover := smoothstep(0.20, 0.04, land.slope[c])
				capacity := a*math.lerp(f32(0.25), 2, cover)
				take *= min(1, capacity/max(take.x + take.y, 1))
			}
			load[c] -= take
			for v, i in take do b.stored[i] += f64(v)
			cx, cz := c%n, c/n
			count := 0
			for o in SIDES_OF_CELL {
				nx, nz := cx + o.x, cz + o.y
				if nx < 0 || nz < 0 || nx >= n || nz >= n do continue
				j := nz*n + nx
				if !rivers.stream[j] && land.hydro[j].flood > 0 do count += 1
			}
			if count > 0 {
				silt := 0.65*take.y
				take.y -= silt
				for o in SIDES_OF_CELL {
					nx, nz := cx + o.x, cz + o.y
					if nx < 0 || nz < 0 || nx >= n || nz >= n do continue
					j := nz*n + nx
					if !rivers.stream[j] && land.hydro[j].flood > 0 do land.hydro[j].deposit += silt/(a*f32(count))
				}
			}
			h.deposit += (take.x + take.y)/a
			h.coarse = take.x/max(1e-6, h.deposit*a)
		}
		if r >= 0 do load[r] += load[c]
		else do for v, i in load[c] do b.exported[i] += f64(v)
	}
	fmt.printfln("recent gravel and fines in m³, supplied %.0f and %.0f, deposited %.0f and %.0f, exported %.0f and %.0f", b.supplied.x, b.supplied.y, b.stored.x, b.stored.y, b.exported.x, b.exported.y)
}

tile_floodplains :: proc(g: ^Grid, sea: []f32) {
	n := g.n
	tile_tidal_reach(g, sea)
	for c in g.order {
		h := &land.hydro[c]
		if rivers.stream[c] && g.area[c] >= CHANNEL_AREA && (g.next[c] >= 0 || g.next[c] == ONWARD) && land.table[c] < SANK {
			grade := land.slope[c] if g.next[c] == ONWARD else (g.fill[c] - g.fill[g.next[c]])/g.d
			wet := 2*land.flow[c] - h.low
			h.flood = min(1.95, 2.3*math.sqrt(wet))*smoothstep(0.075, 0.012, grade)
		}
	}
	tile_spread_flood(g, land.hydro, rivers.stream, land.lake)
	tile_alluvium(g)
	#reverse for c in g.order {
		h := &land.hydro[c]
		h.seep = max(h.seep, smoothstep(0, 0.00024, h.spring))
		if r := g.next[c]; r >= 0 do land.hydro[r].seep = max(land.hydro[r].seep, 0.82*h.seep)
	}
	// Flat soil holds water near a spring even just outside its channel.
	for ci in g.order do if land.hydro[ci].spring > 0 {
		c := int(ci)
		cx, cz := c%n, c/n
		for o in OFFSETS {
			nx, nz := cx + o.x, cz + o.y
			if nx < 0 || nz < 0 || nx >= n || nz >= n do continue
			j := nz*n + nx
			if !g.sea[j] && g.z[j] <= g.z[c] + 0.3 && g.z[j] >= g.z[c] - 3 {
				land.hydro[j].seep = max(land.hydro[j].seep, 0.70*land.hydro[c].seep)
			}
		}
	}
	for ci in g.order {
		c := int(ci)
		h := &land.hydro[c]
		land.soil[c] = min(6, land.soil[c] + h.deposit)
		if land.table[c] >= SANK || land.slope[c] > 0.16 || land.lake[c] > 0 do continue
		at := middle_of(g, c)
		p := Point{x = at.x, z = at.y, cell = LAND_CELL}
		excess := rain_at(&p) - max(0, 376 + 31.4*temperature_at(&p))
		flat := smoothstep(0.11, 0.012, land.slope[c])
		// Raised peat lawns need rainfall, a gentle surface and a slow
		// outlet. A highly permeable outcrop drains too quickly.
		sealed := !is(rock_in(g.z[c] - 0.5, grid_under(g, c), ROCK_SIM), PASSES)
		rainfed := flat*smoothstep(1100, 2300, excess)*smoothstep(0.6, 1.7, land.soil[c]) if sealed else f32(0)
		reach := smoothstep(1.8, 0, max(0, land.table[c]))
		wet := max(0.74*flat*reach, rainfed, 0.94*h.seep, 0.88*h.salt, flat*min(0.88, 0.31 + 0.52*h.flood)*smoothstep(0, 0.12, h.flood))
		h.saturation = wet
		if wet > 0.18 do land.table[c] = min(max(0, land.table[c]), 1.1*(1 - wet))
		if wet > 0.76 && h.flood < 0.12 && h.salt < 0.05 {
			last := region.history[len(region.history)-1]
			years := min(f32(6000), last.years*last.steps)
			if abs(land.slid[c]) > 0.5 && landslide.feature < len(region.features) do years = min(years, region.features[landslide.feature].age)
			h.peat = 0.00052*years*smoothstep(0.76, 0.99, wet)
		}
	}
}

tile_land_rain :: proc() {
	n := land.n >> 2
	delete(land.rain)
	land.rain = make([]f32, n*n)
	Sweep :: struct { n: int, wind: [2]f32, weights: []f32 }
	bearing := math.to_radians(f32(region.shape.swell))
	s := Sweep{n = n, wind = {math.sin(bearing), -math.cos(bearing)}, weights = make([]f32, int(3*RAIN_FALL/64) + 1, context.temp_allocator)}   // toward where the wind comes from
	for &w, k in s.weights do w = math.exp(-f32(k)*64/RAIN_FALL)
	shared(n, rows(n), &s, proc(s: ^Sweep, lo, hi: int) {
		n, z := s.n, land.z[2]
		if region.on_continent {
			// Macro advective rain (with full 1,000 km rain shadow), refined locally for sub-512 m relief.
			// Upwind samples past the tile rim read the continuous Macro continent, never open sea.
			for c in lo*n..<hi*n {
				cx, cy := c%n, c/n
				lx, lz := (f64(cx) + 0.5)*64 - region.size/2, (f64(cy) + 0.5)*64 - region.size/2
				wx, wz := lx + f64(region.origin.x), lz + f64(region.origin.y)
				at := known_point(wx, wz)
				base := continent_bilerp(continent_world.rain, at.x, at.y)
				macro_h := max(continent_height_at(wx, wz), 0)
				h := max(z[c], 0)
				// Short-range (~2 km) local ridge/valley modulation relative to the smooth Macro envelope.
				up_local, up_macro, all: f32
				steps := min(len(s.weights), 32)
				for k in 0..<steps {
					w := s.weights[k]
					fi, fj := int(math.floor(f32(cx) + 0.5 + s.wind.x*f32(k))), int(math.floor(f32(cy) + 0.5 + s.wind.y*f32(k)))
					uw := wx + f64(s.wind.x*f32(k)*64)
					uz := wz + f64(s.wind.y*f32(k)*64)
					mh := max(continent_height_at(uw, uz), 0)
					lh := max(z[fj*n + fi], 0) if (fi >= 0 && fj >= 0 && fi < n && fj < n) else mh
					up_local += w*lh
					up_macro += w*mh
					all += w
				}
				dh := (h - up_local/all) - (macro_h - up_macro/all)
				lift_mod := 1 + clamp(0.4*(h - macro_h)/1000 + 0.8*dh/1000, -0.25, 0.35)
				land.rain[c] = max(base*lift_mod, 40)
			}
			return
		}
		for c in lo*n..<hi*n {
			up, all: f32
			for w, k in s.weights {
				i, j := int(math.floor(f32(c%n) + 0.5 + s.wind.x*f32(k))), int(math.floor(f32(c/n) + 0.5 + s.wind.y*f32(k)))
				if i >= 0 && j >= 0 && i < n && j < n do up += w*max(z[j*n + i], 0)   // past the region's rim, the open sea
				all += w
			}
			h := max(z[c], 0)
			land.rain[c] = region.climate.rain*max(RAIN_LEAST, 1 + RAIN_RISE*min(h, RAIN_TOP)/1000 + RAIN_LEE*(h - up/all)/1000)
		}
	})
	sum, cells: f32
	for v, c in land.rain do if land.z[2][c] > 0 { sum += v; cells += 1 }
	land.rained = sum/max(cells, 1)
}
