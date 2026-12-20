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
	m := rock_in(g.z[c] - 0.5, cell_under(g, c), ROCK_SIM)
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
land_flow :: proc(g: ^Grid) #no_bounds_check {
	if len(land.hydro) != g.n*g.n do land.hydro = sparse_make(Hydrology, g.n*g.n)
	if len(land.flow) != g.n*g.n do land.flow = sparse_make(f32, g.n*g.n)
	dry := make([]f32, g.n*g.n, context.temp_allocator)
	Flow_Ctx :: struct {
		g:     ^Grid,
		dm:    Fast_Div,
		dry:   []f32,
		e180:  f32,
		e35:   f32,
		scale: f32,
	}
	fctx := Flow_Ctx{
		g     = g,
		dm    = fast_div_make(g.n),
		dry   = dry,
		e180  = math.exp(-SEASON_DAYS/f32(180)),
		e35   = math.exp(-SEASON_DAYS/f32(35)),
		scale = g.d*g.d/(1000*YEAR_SECONDS),
	}
	shared(len(g.order), 2048, &fctx, proc(fc: ^Flow_Ctx, lo, hi: int) {
		g, dm := fc.g, fc.dm
		d64, half := f64(g.d), region.size/2
		rn := land.n >> 2
		cmean, cswing := region.climate.mean, region.climate.swing
		e180, e35, scale := fc.e180, fc.e35, fc.scale
		z_raw := raw_data(g.z)
		hydro_raw := raw_data(land.hydro)
		flow_raw := raw_data(land.flow)
		dry_raw := raw_data(fc.dry)
		#no_bounds_check for ci in g.order[lo:hi] {
			c := int(ci)
			cx, cy := fast_divmod(c, dm)
			ax, az := (f64(cx) + 0.5)*d64 - half, (f64(cy) + 0.5)*d64 - half
			rain := land_at(land.rain, rn, ax, az)
			temp := cmean - LAPSE*max(z_raw[c], 0)
			m := rock_in(z_raw[c] - 0.5, grid_under(g, c), ROCK_SIM)
			runs := 1 - SOAKS if is(m, SINKS) else 0.48 if is(m, PASSES) else f32(0.91)
			runoff, recharge, _ := water_yield(rain, temp, runs)
			// A drier catchment gets less direct flow between rain events.
			contrast := clamp(0.40 + 0.50*dryness(temp, cswing, max(rain, 1)), 0.4, 0.95)
			days := f32(180) if recharge > runoff else f32(35)
			e := e180 if recharge > runoff else e35
			mean := recharge*days/(2*SEASON_DAYS)
			rise := mean*contrast*(1 - e)/(1 + e)
			high, low := mean + rise, mean - rise
			delayed := recharge*(1 - contrast) + 2*(high - low)
			h := &hydro_raw[c]
			h.recharge, h.store, h.through = recharge, high, recharge*scale
			h.low, dry_raw[c], flow_raw[c] = runoff*(1 - contrast)*scale, delayed*scale, runoff*scale
		}
	})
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
spread_flood :: proc(g: ^Grid, h: []Hydrology, streams: []bool, lakes: []u8) #no_bounds_check {
	n := g.n
	dm := fast_div_make(n)
	heap_clear(&g.heap)
	z_raw := raw_data(g.z)
	sea_raw := raw_data(g.sea)
	h_raw := raw_data(h)
	s_raw := raw_data(streams)
	l_raw := raw_data(lakes)
	for c in g.order do if h_raw[c].flood > 0 do heap_push(&g.heap, {1/(1 + z_raw[c] + h_raw[c].flood), c})
	for g.heap.n > 0 {
		item := heap_pop(&g.heap)
		c := int(item.c)
		head := z_raw[c] + h_raw[c].flood
		if item.h > 1/(1 + head) do continue
		cx, cz := fast_divmod(c, dm)
		for o in SIDES_OF_CELL {
			x, z := cx + o.x, cz + o.y
			if x < 0 || z < 0 || x >= n || z >= n do continue
			j := z*n + x
			if sea_raw[j] || l_raw[j] > 0 || s_raw[j] do continue
			depth := head - 0.12 - z_raw[j]
			if depth <= h_raw[j].flood || depth > 2.5 do continue
			h_raw[j].flood = depth
			heap_push(&g.heap, {1/(1 + z_raw[j] + depth), i32(j)})
		}
	}
}

// A high tide can reach a low flat only from open sea, through other
// low cells. Use a relative index. Fresh river flow dilutes it.
tidal_reach :: proc(g: ^Grid, sea: []f32) #no_bounds_check {
	q := make([dynamic]i32, context.temp_allocator)
	for c in g.order do if g.z[c] < 1.6 && land.inland[c] <= g.d && land.lake[c] == 0 {
		for o in SIDES_OF_CELL do if sea[int(c) + o.x + o.y*g.n] > 0 {
			land.hydro[c].salt = 1
			append(&q, c)
			break
		}
	}
	for i := 0; i < len(q); i += 1 {
		c := int(q[i])
		for o in SIDES_OF_CELL {
			j := c + o.x + o.y*g.n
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
alluvium :: proc(g: ^Grid) #no_bounds_check {
	load := make([][2]f32, g.n*g.n, context.temp_allocator)
	a := g.d*g.d
	b := &land.sediment
	#reverse for ci in g.order {
		c, r := int(ci), g.next[ci]
		h := &land.hydro[c]
		grade := g.fill[c]/g.d if r < 0 else max(g.fill[c] - g.fill[r], 0)/span(g, c, int(r))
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
			count := 0
			for o in SIDES_OF_CELL {
				j := c + o.x + o.y*g.n
				if !rivers.stream[j] && land.hydro[j].flood > 0 do count += 1
			}
			if count > 0 {
				silt := 0.65*take.y
				take.y -= silt
				for o in SIDES_OF_CELL {
					j := c + o.x + o.y*g.n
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
floodplains :: proc(g: ^Grid, sea: []f32) #no_bounds_check {
	tidal_reach(g, sea)
	for c in g.order {
		h := &land.hydro[c]
		if rivers.stream[c] && g.area[c] >= CHANNEL_AREA && g.next[c] >= 0 && land.table[c] < SANK {
			grade := (g.fill[c] - g.fill[g.next[c]])/g.d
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
		for o in OFFSETS {
			j := c + o.x + o.y*g.n
			if !g.sea[j] && g.z[j] <= g.z[c] + 0.3 && g.z[j] >= g.z[c] - 3 {
				land.hydro[j].seep = max(land.hydro[j].seep, 0.70*land.hydro[c].seep)
			}
		}
	}
	Flood_Ctx :: struct { g: ^Grid, dm: Fast_Div, last_years: f32 }
	last := region.history[len(region.history) - 1]
	fctx := Flood_Ctx{g = g, dm = fast_div_make(g.n), last_years = min(f32(6000), last.years*last.steps)}
	shared(len(g.order), 2048, &fctx, proc(fc: ^Flood_Ctx, lo, hi: int) {
		g, dm, last_years := fc.g, fc.dm, fc.last_years
		d64, half := f64(g.d), region.size/2
		rn := land.n >> 2
		cmean := region.climate.mean
		z_raw := raw_data(g.z)
		hydro_raw := raw_data(land.hydro)
		soil_raw := raw_data(land.soil)
		table_raw := raw_data(land.table)
		slope_raw := raw_data(land.slope)
		lake_raw := raw_data(land.lake)
		slid_raw := raw_data(land.slid)
		#no_bounds_check for ci in g.order[lo:hi] {
			c := int(ci)
			h := &hydro_raw[c]
			soil_raw[c] = min(6, soil_raw[c] + h.deposit)
			if table_raw[c] >= SANK || slope_raw[c] > 0.16 || lake_raw[c] > 0 do continue
			cx, cy := fast_divmod(c, dm)
			ax, az := (f64(cx) + 0.5)*d64 - half, (f64(cy) + 0.5)*d64 - half
			temp := cmean - LAPSE*max(z_raw[c], 0)
			excess := land_at(land.rain, rn, ax, az) - max(0, 376 + 31.4*temp)
			flat := smoothstep(0.11, 0.012, slope_raw[c])
			// Raised peat lawns need rainfall, a gentle surface and a slow
			// outlet. A highly permeable outcrop drains too quickly.
			sealed := !is(rock_in(z_raw[c] - 0.5, grid_under(g, c), ROCK_SIM), PASSES)
			rainfed := flat*smoothstep(1100, 2300, excess)*smoothstep(0.6, 1.7, soil_raw[c]) if sealed else f32(0)
			reach := smoothstep(1.8, 0, max(0, table_raw[c]))
			wet := max(0.74*flat*reach, rainfed, 0.94*h.seep, 0.88*h.salt, flat*min(0.88, 0.31 + 0.52*h.flood)*smoothstep(0, 0.12, h.flood))
			h.saturation = wet
			if wet > 0.18 do table_raw[c] = min(max(0, table_raw[c]), 1.1*(1 - wet))
			if wet > 0.76 && h.flood < 0.12 && h.salt < 0.05 {
				years := last_years
				if abs(slid_raw[c]) > 0.5 do years = min(years, region.features[landslide.feature].age)
				h.peat = 0.00052*years*smoothstep(0.76, 0.99, wet)
			}
		}
	})
}
