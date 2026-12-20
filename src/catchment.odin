package main

import "core:fmt"
import "core:math"
SIDES_OF_CELL :: [4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}

// A date selected at entry, like the weather. A broad wet-season peak,
// normal stage during the rest of the year. No extra source on dry land.
flood_pulse :: proc(day: f32) -> f32 {
	return smoothstep(150, 178, day)*smoothstep(230, 184, day)
}

// Annual quantities are rates. Recharge and storage are local depths in mm.
// Throughflow is measured just before a spring or stream intercepts it.
// A passage and a spring on the same path read the very same water.
Hydrology :: struct {
	recharge, store: f32,
	through, spring, low: f32,   // m³/s underground, emerging at a spring, in surface drainage in the dry half
	base: f32, // total transfer to surface water here, including a discrete spring
	seep, saturation, salt: f32, // indices 0..1
	peat: f32,
	flood, deposit, coarse: f32, // metres at peak stage, metres of alluvium and its gravel fraction
}

soluble_at :: proc(p: ^Point) -> f32 {
	g, c := land.grid, land_cell(p.x, p.z)
	m := rock_in(g.z[c] - 0.5, grid_under(g, c), ROCK_SIM)
	return 1 if m == .Reef || m == .Limestone else 0
}

// Two equal seasons, solved in periodic equilibrium. During the wet half
// a reservoir fills towards mean storage times (1 + contrast), in the
// dry half towards mean times (1 - contrast). The difference between
// the two end stores is released in the dry half. All depths in mm.
YEAR_SECONDS :: 3.156e7
SEASON_DAYS :: YEAR_SECONDS/(2*86400)
season_store :: proc(recharge, days, contrast: f32) -> (high, low, dry_rate: f32) {
	e := math.exp(-SEASON_DAYS/days)
	mean := recharge*days/(2*SEASON_DAYS)
	rise := mean*contrast*(1 - e)/(1 + e)
	high, low = mean + rise, mean - rise
	dry_rate = recharge*(1 - contrast) + 2*(high - low)
	return
}

// Check the same heights as the broad contact against the rock at the
// chosen block, staying inside the source cell. Keep the channel head there.
spring_site :: proc(g: ^Grid, c: int) -> (at: [2]f64, over, under: Mat, ok: bool) {
	mid := middle_of(g, c)
	for d in ([9][2]f64{{0,0}, {3,0}, {-3,0}, {0,3}, {0,-3}, {6,0}, {-6,0}, {0,6}, {0,-6}}) {
		at = mid + d + {0.5, 0.5}
		u := rock_base(at.x, at.y, 1)
		over, under = rock_in(g.z[c] + 3, u, 0), rock_in(g.z[c] - 2, u, 0)
		if is(over, PASSES) && !is(under, PASSES) do return at, over, under, true
	}
	return
}

// Use the local drainage direction as the first approximation of the
// hydraulic gradient. Keep subterranean and channel water separate even
// at the last cell so a coastal seep cannot be counted at a river mouth.
land_flow :: proc(g: ^Grid) {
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

// Look for a connected spill, not just low ground near the river. A flood
// loses head as it spreads. Do not relay it across a divide or over a cliff.
// The heap orders nonnegative floats, so take inverse head for highest first.
spread_flood :: proc(g: ^Grid, h: []Hydrology, streams: []bool, lakes: []u8) {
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

// A high tide can reach a low flat only from open sea, through other
// low cells. Use a relative index. Fresh river flow dilutes it.
tidal_reach :: proc(g: ^Grid, sea: []f32) {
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

// Recent sediment budget. Re-evaluate stream power on the final drainage.
// g.load belongs to a different step, before coast retreat and slides.
// Keep gravels and fines separate, in m³ over a representative century.
Sediment :: struct { supplied, stored, exported: [2]f64 }
alluvium :: proc(g: ^Grid) {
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
			if land.lake[c] > 0 || r == SINK do take = load[c]
			else do take *= min(1, a*2/max(take.x + take.y, 1))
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

// Form a wet and a dry root-zone estimate separately from cold-air relief.
// These trial depths and durations are indices for the habitat rules.
// A perched rain-fed wetland can stand well above the river below it.
floodplains :: proc(g: ^Grid, sea: []f32) {
	n := g.n
	tidal_reach(g, sea)
	for c in g.order {
		h := &land.hydro[c]
		if rivers.stream[c] && g.area[c] >= CHANNEL_AREA && (g.next[c] >= 0 || g.next[c] == ONWARD) && land.table[c] < SANK {
			grade := land.slope[c] if g.next[c] == ONWARD else (g.fill[c] - g.fill[g.next[c]])/g.d
			wet := 2*land.flow[c] - h.low
			h.flood = min(1.95, 2.3*math.sqrt(wet))*smoothstep(0.075, 0.012, grade)
		}
	}
	spread_flood(g, land.hydro, rivers.stream, land.lake)
	alluvium(g)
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
