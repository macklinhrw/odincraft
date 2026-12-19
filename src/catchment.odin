package main

import "core:fmt"
import "core:math"


// Annual quantities are rates. Recharge and storage are local depths in mm.
// Throughflow is measured just before a spring or stream intercepts it.
// A passage and a spring on the same path read the very same water.
Hydrology :: struct {
	recharge, store: f32,
	through, spring, low: f32,   // m³/s underground, emerging at a spring, in surface drainage in the dry half
	base: f32, // total transfer to surface water here, including a discrete spring
	seep, saturation, salt: f32, // indices 0..1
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
