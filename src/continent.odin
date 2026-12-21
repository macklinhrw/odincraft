package main

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Whole-world continental macro simulation over the 1,000 km known world (Milestone 1B).
// Runs coarse-to-fine (2,048 m -> 1,024 m -> 512 m) directly from `known` (plates.odin / known.odin),
// combining anisotropic strike-aligned tectonic mountain belts, volcanic arc cones, differential
// provincial rock erodibility (rock.odin), priority-flood routing, stream-power incision, Airy
// isostatic rebound, alluvial plain & coastal delta deposition, genuine tectonic/caldera/basin
// lakes, Holocene sea-level rise, and continent-wide advective orographic rain shadows (climate.odin).
//
// The formed `continent_world` is cached to `build/worlds/continent-<seed>-<hash>.bin` and provides
// a fast thread-safe read-only query surface (`continent_ground`, `continent_height_at`) for distant
// 3D terrain rendering (Milestone 2) and on-demand 16 m local tile forming (Milestone 3).

CONTINENT_N      :: 2048                                       // cells along a side (power-of-2, exact 32x LAND_CELL)
CONTINENT_CELL   :: f32(512)                                   // metres per cell (exact LOD level 9 cell size)
CONTINENT_SIDE   :: f64(CONTINENT_N)*f64(CONTINENT_CELL)       // 1,048,576 m (1,048.576 km, covering 1,000 km Known + margin)
CONTINENT_BLOCK  :: 16                                         // cells per coarse acceleration block (8,192 m)
CONTINENT_BLOCKS :: CONTINENT_N/CONTINENT_BLOCK                // 128 x 128 coarse block-max grid (64 KB)
NO_LAKE          :: f32(-1e6)
MACRO_OUT        :: i32(-3)                                    // river exiting the 1,000 km known world's continental edge

Continent_Lake :: struct {
	id:        i32,
	level:     f32,      // water surface elevation, m
	area_km2:  f32,
	max_depth: f32,
	endorheic: bool,     // closed arid-basin lake / playa with no outflow to the sea
	spill:     i32,      // outlet cell on the rim, or -1 if endorheic
	centre_km: [2]f32,
}

Continent_River :: struct {
	mouth_cell: i32,
	mouth_km:   [2]f32,
	head_km:    [2]f32,
	area_km2:   f32,
	flow_m3s:   f32,
	length_km:  f32,
	to_sea:     bool,    // true if reaching the ocean; false if exiting continental edge or endorheic sink
}

// Read-only answer returned by continent_ground(wx, wz) for 3D far terrain and 16 m tile conditioning.
Continent_Sample :: struct {
	h:            f32,            // ground elevation, m over sea
	slope:        f32,            // rise over run
	lake_level:   f32,            // lake surface elevation, m, or NO_LAKE
	river_flow:   f32,            // mean annual discharge, m³/s
	river_width:  f32,            // estimated channel width, m
	drainage:     f32,            // upstream catchment area, km²
	sediment:     f32,            // alluvial deposit thickness, m
	rain:         f32,            // annual precipitation with continental rain shadows, mm/yr
	temp:         f32,            // mean annual temperature at elevation, °C
	swing:        f32,            // seasonal temperature half-swing, °C
	inland:       f32,            // signed distance from ocean coast, km (>0 land, <0 offshore)
	lifted:       f32,            // upwind orographic cloud lift height, m
	wave_exp:     f32,            // 0..1 directional coastal fetch / wave exposure
	glacial:      f32,            // 0..1 Quaternary glacial scour intensity
	valley_depth: f32,            // local depth below ~6 km ridge envelope, m
	biome:        Biome_Kind,
	province:     Province_Kind,
}

Continent_World :: struct {
	seed:       u32,
	n:          int,
	cell:       f32,
	ready:      bool,
	from_cache: bool,
	took:       f64,
	// Resident 2048 x 2048 macro arrays (~54 B/cell, ~226 MB total).
	h:          []f32,           // elevation, m over sea
	fill:       []f32,           // hydrologically filled surface, m
	slope:      []f32,           // rise over run
	area:       []f32,           // catchment drainage area, km²
	flow:       []f32,           // mean annual river discharge, m³/s
	lake:       []f32,           // lake surface elevation, m, or NO_LAKE
	sediment:   []f32,           // alluvial deposit thickness, m
	rain:       []f32,           // annual precipitation, mm/yr
	inland:     []f32,           // signed km from ocean coast
	lifted:     []f32,           // orographic lift, m
	wave_exp:   []f32,           // 0..1 coastal wave exposure
	glacial:    []f32,           // 0..1 Quaternary glacial scour intensity
	next:       []i32,           // receiver cell index (-1 ocean, -2 endorheic sink, MACRO_OUT world edge)
	biome:      []Biome_Kind,
	province:   []Province_Kind,
	// Extracted summary catalogues and 128 x 128 coarse block-max acceleration grid (64 KB).
	lakes:       [dynamic]Continent_Lake,
	rivers:      [dynamic]Continent_River,
	block_max_h: [CONTINENT_BLOCKS*CONTINENT_BLOCKS]f32,
}
continent_world: Continent_World

// ---- Coordinates & Tectonic Helpers ---------------------------------------------------------

// Extend the outermost plate sample into the 24 km margin. The shelf
// tapers this provisional crust below sea level before drainage begins.
known_clamped :: proc(e, s: f32) -> (k: Known_Sample, inland: f32) {
	half := f32(WINDOW/2 - 1)
	return known_at({clamp(e, -half, half), clamp(s, -half, half)})
}

// Cell (i, j) centre in known-world km (east, south of known.centre) on an n x n macro grid.
macro_km :: #force_inline proc(i, j, n: int) -> [2]f32 {
	step := f32(CONTINENT_SIDE/1000.0)/f32(n)
	half := f32(CONTINENT_SIDE/2000.0)
	return {(f32(i) + 0.5)*step - half, (f32(j) + 0.5)*step - half}
}

// Smooth regional tectonic strike (unit vector along ranges/arcs, east & south) at known-world km.
// Derived from the volcanic-front gradient on overriding plates and crust-thickness gradient elsewhere.
continent_strike_km :: proc(e, s: f32) -> [2]f32 {
	c, _ := known_clamped(e, s)
	d := f32(22)
	ke, _ := known_clamped(e + d, s)
	kw, _ := known_clamped(e - d, s)
	ks, _ := known_clamped(e, s + d)
	kn, _ := known_clamped(e, s - d)
	if max(c.front, ke.front, kw.front, ks.front, kn.front) < 800 &&
	   ke.plate == c.plate && kw.plate == c.plate && ks.plate == c.plate && kn.plate == c.plate {
		gx, gz := ke.front - kw.front, ks.front - kn.front
		if r := math.hypot(gx, gz); r > 0.35*d && r < 3.2*d {
			// Canonical orientation so neighbouring vectors blend cleanly without 180° flips.
			v := [2]f32{gz/r, -gx/r}
			return v if v.x > 0 || (v.x == 0 && v.y >= 0) else -v
		}
	}
	gx, gz := ke.thick - kw.thick, ks.thick - kn.thick
	if r := math.hypot(gx, gz); r > 0.4 {
		v := [2]f32{gz/r, -gx/r}
		return v if v.x > 0 || (v.x == 0 && v.y >= 0) else -v
	}
	a := math.PI*fbm(f64(e)*1000, f64(s)*1000, 300_000, 2048, 2, world_seed + 5010)
	return {math.cos(a), math.sin(a)}
}

// A changing strike must not rotate a point around the centre of the
// continent. Blend elongated, world-fixed fields instead. Opposite strikes
// describe the same beds. Adjacent directions overlap as a range bends.
strike_field :: proc(x, z: f64, strike: [2]f32, wavelength: f64, seed: u32) -> f32 {
	// Offset the directions from the cardinal axes of the drainage grid.
	axes :: [4][2]f32{{0.951057, 0.309017}, {0.453990, 0.891007}, {-0.309017, 0.951057}, {-0.891007, 0.453990}}
	val, weights: f32
	for axis, i in axes {
		d := linalg.dot(axis, strike)
		w := max(2*d*d - 1, 0)
		if w <= 0 do continue
		u := (x*f64(axis.x) + z*f64(axis.y))/(wavelength*4)
		v := (z*f64(axis.x) - x*f64(axis.y))/wavelength
		q, _, _ := noise(u, v, seed + u32(i))
		val += (2*q - 1)*w
		weights += w*w
	}
	return val/math.sqrt(max(weights, 0.001))
}

// Hydraulic geometry for continental rivers (uncapped Leopold-Maddock): estimated channel width (m).
continent_river_width :: proc(flow_m3s: f32) -> f32 {
	if flow_m3s <= 0.01 do return 0
	return clamp(5.8*math.sqrt(flow_m3s), 1.5, 1400)
}

// ---- Working Macro Grid & Separable Filters -------------------------------------------------

Macro_Grid :: struct {
	n:         int,
	d:         f32,          // cell size, metres
	z:         []f32,        // ground elevation, m
	fill:      []f32,        // flooded surface, m
	area:      []f32,        // catchment area, m²
	uplift:    []f32,        // tectonic uplift rate, m/yr
	orogen:    []f32,        // active orogen intensity (0=flat basin/plain, 1+=alpine range)
	erodes:    []f32,        // rock erodibility multiplier
	limit:     []f32,        // slope limit (rise over run)
	sediment:  []f32,        // accumulated alluvium, m
	glacial:   []f32,        // accumulated Quaternary glacial scour thickness, m
	wave_exp:  []f32,        // 0..1 directional coastal wave exposure
	worn:      []f32,        // eroded thickness this step, m (for Airy isostatic rebound)
	load:      []f32,        // sediment volume transported through cell this step, m³
	ocean:     []bool,       // true if connected to the open ocean (not an inland depression)
	lake_mask: []bool,       // genuine closed depressions preserved from floor incision in late phases
	seen:      []bool,
	next:      []i32,        // receiver cell (-1 ocean, -2 sink, MACRO_OUT world edge)
	rank:      []i32,        // topological pop rank in priority-flood (guarantees acyclic drainage tree)
	jitter:    [][2]f32,     // world-space deterministic sub-cell jitter (-0.42..0.42)
	order:     [dynamic]i32, // land cells from baselevel upward
	heap:      Heap,
	scratch:   []f32,        // reusable n*n scratch for blur/creep/rebound
	strike_x:  []f32,        // cached smooth tectonic strike unit vector (512 x 512)
	strike_y:  []f32,
	strike_n:  int,
}

macro_grid_make :: proc(n: int) -> ^Macro_Grid {
	g := new(Macro_Grid)
	N := n*n
	g.n, g.d = n, f32(CONTINENT_SIDE/f64(n))
	g.z, g.fill, g.area = make([]f32, N), make([]f32, N), make([]f32, N)
	g.uplift, g.orogen, g.erodes, g.limit = make([]f32, N), make([]f32, N), make([]f32, N), make([]f32, N)
	g.sediment, g.glacial, g.wave_exp = make([]f32, N), make([]f32, N), make([]f32, N)
	g.worn, g.load = make([]f32, N), make([]f32, N)
	g.ocean, g.lake_mask, g.seen = make([]bool, N), make([]bool, N), make([]bool, N)
	g.next, g.rank, g.jitter = make([]i32, N), make([]i32, N), make([][2]f32, N)
	g.scratch = make([]f32, N)
	g.order = make([dynamic]i32, 0, N/2)
	return g
}

macro_grid_free :: proc(g: ^Macro_Grid) {
	delete(g.z); delete(g.fill); delete(g.area)
	delete(g.uplift); delete(g.orogen); delete(g.erodes); delete(g.limit)
	delete(g.sediment); delete(g.glacial); delete(g.wave_exp)
	delete(g.worn); delete(g.load)
	delete(g.ocean); delete(g.lake_mask); delete(g.seen)
	delete(g.next); delete(g.rank); delete(g.jitter); delete(g.order); delete(g.heap.items)
	delete(g.scratch)
	delete(g.strike_x); delete(g.strike_y)
	free(g)
}

// Fast O(1) bilinear lookup into the cached 512 x 512 smoothed tectonic strike field.
macro_strike_sample :: #force_inline proc(g: ^Macro_Grid, x, y: int) -> [2]f32 {
	sn := g.strike_n
	if sn <= 0 do return {1, 0}
	u := clamp((f32(x) + 0.5)*f32(sn)/f32(g.n) - 0.5, 0, f32(sn - 1))
	v := clamp((f32(y) + 0.5)*f32(sn)/f32(g.n) - 0.5, 0, f32(sn - 1))
	i, j := min(int(u), sn - 2), min(int(v), sn - 2)
	fx, fy := u - f32(i), v - f32(j)
	k := j*sn + i
	sx := math.lerp(math.lerp(g.strike_x[k], g.strike_x[k + 1], fx), math.lerp(g.strike_x[k + sn], g.strike_x[k + sn + 1], fx), fy)
	sy := math.lerp(math.lerp(g.strike_y[k], g.strike_y[k + 1], fx), math.lerp(g.strike_y[k + sn], g.strike_y[k + sn + 1], fx), fy)
	st := linalg.normalize0([2]f32{sx, sy})
	return st if st != {} else {1, 0}
}

// Separable O(N) box filter (3 passes closely approximate a Gaussian of sigma ~ radius).
// Deterministic row-then-column prefix sums.
box_blur :: proc(src, tmp: []f32, n, radius, passes: int) {
	if radius <= 0 do return
	buf := make([]f64, n + 1)
	defer delete(buf)
	for _ in 0..<passes {
		// Horizontal pass: src -> tmp
		for y in 0..<n {
			row := y*n
			buf[0] = 0
			for x in 0..<n do buf[x + 1] = buf[x] + f64(src[row + x])
			for x in 0..<n {
				lo, hi := max(x - radius, 0), min(x + radius + 1, n)
				tmp[row + x] = f32((buf[hi] - buf[lo])/f64(hi - lo))
			}
		}
		// Vertical pass: tmp -> src
		for x in 0..<n {
			buf[0] = 0
			for y in 0..<n do buf[y + 1] = buf[y] + f64(tmp[y*n + x])
			for y in 0..<n {
				lo, hi := max(y - radius, 0), min(y + radius + 1, n)
				src[y*n + x] = f32((buf[hi] - buf[lo])/f64(hi - lo))
			}
		}
	}
}

// Compute jitter and rock properties on a macro grid, keyed purely by world-space km & world_seed.
macro_fill_fields :: proc(g: ^Macro_Grid, provs: []Province_Kind) {
	Context :: struct { g: ^Macro_Grid, provs: []Province_Kind }
	@(static) ctx: Context
	ctx = {g, provs}
	crew_run(g.n, proc(id, lo, hi: int) {
		g, provs := ctx.g, ctx.provs
		n := g.n
		scale := CONTINENT_N/n
		for y in lo..<hi do for x in 0..<n {
			c := y*n + x
			// World-space hash using fine-grid coordinates so jitter is scale-consistent.
			gx, gz := i32(x*scale), i32(y*scale)
			g.jitter[c] = {hash01(gx, gz, world_seed + 5201) - 0.5, hash01(gx, gz, world_seed + 5202) - 0.5}*0.46
			at := macro_km(x, y, n)
			p := continent_province_km(at.x, at.y)
			if provs != nil do provs[c] = p
			strike := macro_strike_sample(g, x, y)
			e, lim := world_rock_erodibility(at.x, at.y, g.z[c], strike, p)
			// Stronger multi-scale outcrop heterogeneity encourages natural valley deflection & meandering.
			outcrop := math.exp(0.24*(hash01(gx, gz, world_seed + 5203) - 0.5))
			g.erodes[c] = e*outcrop
			g.limit[c] = lim
		}
	})
}

// ---- Stage 0: Initial Organic Continental Relief from Known ---------------------------------

PRE_SEA_RISE :: f32(8)    // m: subtle Holocene estuary drowning (deep glacial fjords drown separately)

macro_init_stage0 :: proc(g: ^Macro_Grid) {
	n := g.n
	N := n*n
	base_h := make([]f32, N)
	base_thick := make([]f32, N)
	base_up := make([]f32, N)
	island_h := make([]f32, N)
	g.strike_x = make([]f32, N)
	g.strike_y = make([]f32, N)
	g.strike_n = n
	defer {
		delete(base_h); delete(base_thick); delete(base_up); delete(island_h)
	}
	Init :: struct {
		g: ^Macro_Grid,
		base_h, base_thick, base_up, island_h, strike_x, strike_y: []f32,
	}
	@(static) init_ctx: Init
	init_ctx = {g, base_h, base_thick, base_up, island_h, g.strike_x, g.strike_y}

	// Pass 1: Sample Known directly with tiny <=1 km micro-ripple so coastlines, vents,
	// provinces and offshore islands stay accurately aligned.
	crew_run(n, proc(id, lo, hi: int) {
		ctx := &init_ctx
		n := ctx.g.n
		for y in lo..<hi do for x in 0..<n {
			c := y*n + x
			at := macro_km(x, y, n)
			wx, wz := f64(at.x)*1000, f64(at.y)*1000
			dx := 1.0*fbm(wx, wz, 16_000, 2048, 2, world_seed + 5101)
			dy := 1.0*fbm(wx, wz, 16_000, 2048, 2, world_seed + 5103)
			we, ws := clamp(at.x + dx, -WINDOW/2 + 1, WINDOW/2 - 1), clamp(at.y + dy, -WINDOW/2 + 1, WINDOW/2 - 1)
			k, inl := known_clamped(we, ws)
			ctx.base_h[c] = k.h
			ctx.base_thick[c] = k.thick
			if k.h > 5 && inl <= 0 do ctx.island_h[c] = k.h
			// Mean uplift over the regional history's last 4 Myr (mm/yr -> m/yr), grounded in real
			// Earth orogen rates (0.6-1.4 mm/yr active belts vs ~0 in quiescent basins/plains).
			rates := past_at({we, ws})
			mean_mm: f32
			for r in rates do mean_mm += r/PAST
			u := clamp(mean_mm*0.00045, -0.00018, 0.00075)
			if k.row == 4 do u = max(u, 0.00045)                                      // active collision belt
			if k.front < 1e3 && abs(k.front) < 55 && k.cont do u = max(u, 0.00038)    // continental arc belt
			if k.thick > 39 && k.cont do u = max(u, 0.00025)
			ctx.base_up[c] = u
			st := continent_strike_km(we, ws)
			ctx.strike_x[c], ctx.strike_y[c] = st.x, st.y
		}
	})

	box_blur(base_h, g.scratch, n, 1, 2)
	box_blur(base_thick, g.scratch, n, 2, 2)
	box_blur(base_up, g.scratch, n, 2, 2)
	box_blur(g.strike_x, g.scratch, n, 6, 2)
	box_blur(g.strike_y, g.scratch, n, 6, 2)
	box_blur(island_h, g.scratch, n, 1, 1)

	// Pass 2: Synthesize bimodal real-Earth tectonics:
	//   - Sharp asymmetric fault-block & thrust-front cordilleras (active orogens, 0.8-3.2 mm/yr uplift)
	//   - Broad, low-relief sedimentary/coastal plains (~0 uplift, zero constant pillow-hill noise)
	//   - Elongated strike-parallel structural grabens/rift troughs hosting natural finger lakes
	crew_run(n, proc(id, lo, hi: int) {
		ctx := &init_ctx
		g, n := ctx.g, ctx.g.n
		for y in lo..<hi do for x in 0..<n {
			c := y*n + x
			at := macro_km(x, y, n)
			wx, wz := f64(at.x)*1000, f64(at.y)*1000
			h := ctx.base_h[c]
			if ctx.island_h[c] > 4.0 do h = max(h, ctx.island_h[c])
			thick := ctx.base_thick[c]
			st := linalg.normalize0([2]f32{ctx.strike_x[c], ctx.strike_y[c]})
			if st == {} do st = {1, 0}
			k, _ := known_clamped(at.x, at.y)
			prov := continent_province_km(at.x, at.y)

			// Tectonic strike coordinates (stretched along mountain chain strike for real linear cordilleras).
			bx := wx + 6800*f64(fbm(wx, wz, 56_000, 2048, 3, world_seed + 5110))
			bz := wz + 6800*f64(fbm(wx, wz, 56_000, 2048, 3, world_seed + 5128))
			main := strike_field(bx, bz, st, 24_000, world_seed + 5150)
			folds := strike_field(bx, bz, st, 11_000, world_seed + 5154)
			// Shortening raises a narrow, continuous spine. The surrounding
			// block shares its regional rise, but has less local uplift.
			spine := smoothstep(0.57, 0.0, abs(folds + 0.36*main))
			belt := clamp(0.12 + 0.74*spine + 0.26*main, 0, 1.15)
			orogen := smoothstep(35.5, 44.5, thick)*0.95
			if k.row == 4 do orogen = max(orogen, 0.78)
			if k.front < 1e3 && abs(k.front) < 55 && k.cont do orogen = max(orogen, 0.65*(1 - abs(k.front)/55))
			if prov == .Granite_Batholith || prov == .Volcanic_Arc {
				orogen = max(orogen, 0.35 + 0.50*smoothstep(380, 1500, h))
			} else if prov == .Fold_Belt {
				orogen = max(orogen*0.82, 0.72*smoothstep(420, 1450, h))
			} else if prov == .Craton_Shield || prov == .Flood_Basalt {
				orogen = max(orogen*0.45, 0.25*smoothstep(550, 1500, h))
			} else if prov == .Coastal_Plain {
				orogen = 0
			} else if prov == .Sedimentary_Basin {
				orogen *= 0.14*smoothstep(350, 950, h)
			}
			orogen = clamp(orogen + 0.22*smoothstep(950, 2200, h), 0, 1.20)
			g.orogen[c] = orogen

			land_mask := smoothstep(-140, 140, h)
			subside := f32(0)
			if land_mask > 0 {
				// Zero constant rolling-hill floor on flat plains (6 m); crisp mid-scale relief in mountain belts.
				buzzsaw := smoothstep(3500, 1700, h)
				mountain_relief := (6 + 910*orogen)*(belt - 0.36)*land_mask*(0.40 + 0.60*buzzsaw) - 0.38*max(h - 480, 0)
				trough_n := main
				valley_cut := 155*orogen*smoothstep(-0.10, -0.58, trough_n)*land_mask

				// Active fault-controlled structural rift, foreland sag & piedmont graben lake basins
				// (hosts genuine 1.4-2.1% continental lakes preserved by clear-water sill armoring).
				basin := f32(0)
				if k.cont && h > 16 {
					bn := strike_field(bx, bz, st, 38_000, world_seed + 5160)
					rift_boost := f32(1.60) if k.row == 5 else f32(1.30) if (prov == .Sedimentary_Basin || prov == .Coastal_Plain) else f32(1.05)
					low_fav := smoothstep(16, 65, h)*smoothstep(0.85, 0.18, orogen)
					if bn < -0.10 {
						b_str := smoothstep(-0.10, -0.44, bn)*low_fav*rift_boost
						basin += 215*b_str
						subside += 0.00023*b_str
					}
					bn2 := strike_field(bx, bz, st, 15_000, world_seed + 5164)
					if bn2 < -0.19 {
						b2_str := smoothstep(-0.19, -0.49, bn2)*smoothstep(20, 105, h)*smoothstep(0.95, 0.28, orogen)
						basin += 185*b2_str
						subside += 0.00020*b2_str
					}
				}
				// Regime-modulated coastal sinuosity (clean natural bays & beaches without Swiss-cheese shreds).
				coast_scale := f32(0.26) if prov == .Coastal_Plain else f32(0.65)
				coast_band := smoothstep(-260, -20, h)*(1 - smoothstep(120, 440, h))*coast_scale
				coast_n := 36*fbm(wx, wz, 34_000, 2048, 3, world_seed + 5120) + 10*fbm(wx, wz, 10_000, 2048, 2, world_seed + 5121)
				// A lowland rift may subside below sea level. In rising
				// terrain taper the relief into the foothills instead.
				mountain := smoothstep(0.12, 0.38, orogen)*smoothstep(0, 90, h)
				ridge := max(mountain_relief - valley_cut, -0.60*max(h, 0))
				h += mountain*ridge - basin*0.72 + coast_n*coast_band
			} else {
				h += 80*fbm(wx, wz, 48_000, 2048, 3, world_seed + 5125)
			}

			// Keep shallow shelves smooth on passive margins, while active mountain coasts drop cleanly.
			if k.cont && h < 0 && h > -600 && orogen < 0.35 {
				h = math.lerp(h, -15 - 150*smoothstep(0, -600, h), f32(0.35))
			}

			h += PRE_SEA_RISE*smoothstep(-200, 40, h)
			g.z[c] = h

			// Active-orogen uplift (0.6..1.7 mm/yr in mountain spines) vs quiescent basins/plains (~0..0.05 mm/yr).
			oro_up := orogen*(0.00025 + 0.00125*belt)
			plain_damp := f32(0.05) if (prov == .Coastal_Plain || (prov == .Sedimentary_Basin && orogen < 0.12)) else f32(0.25) if (orogen < 0.22) else f32(1.0)
			u_tot := (ctx.base_up[c]*plain_damp + oro_up) - subside
			g.uplift[c] = clamp(u_tot, -0.00046, 0.00175)
		}
	})

	// Pass 3: Emplace `known.vents` stratovolcanoes (continental arc peaks & offshore volcanic islands).
	for v, vi in known.vents {
		if v.built < 250 do continue
		r_km := clamp(foot(v)*0.65, 5.5, 22.0)
		vh := clamp(v.built*0.55, 220, 1750)
		step_km := f32(CONTINENT_SIDE/1000.0)/f32(n)
		half_km := f32(CONTINENT_SIDE/2000.0)
		cx := int((v.at.x + half_km)/step_km)
		cy := int((v.at.y + half_km)/step_km)
		rad := int(math.ceil(r_km/step_km)) + 2
		caldera := v.built > 1250 && v.born > 0.8
		caldera_r := clamp(0.24*r_km, 2.2, 5.2)
		base_z := g.z[clamp(cy, 0, n - 1)*n + clamp(cx, 0, n - 1)]
		peak_h := max(v.top + PRE_SEA_RISE, base_z + vh) if base_z < 0 else min(base_z + vh, clamp(max(v.top + 450, base_z + vh*0.65), 650, 3900))
		rise := max(peak_h - base_z, 0)
		if rise < 80 do continue
		for y in max(cy - rad, 0)..=min(cy + rad, n - 1) do for x in max(cx - rad, 0)..=min(cx + rad, n - 1) {
			at := macro_km(x, y, n)
			dx, dy := at.x - v.at.x, at.y - v.at.y
			dist := math.hypot(dx, dy)
			if dist >= r_km do continue
			angle := math.atan2(dy, dx)
			ribs := 1 + 0.11*math.sin(angle*7 + f32(vi)*1.7) + 0.07*math.cos(angle*13 + f32(vi))
			q := clamp(dist/(r_km*ribs), 0, 1)
			cone_h := base_z + rise*math.pow(1 - q, 1.55)
			if caldera && dist < caldera_r {
				bowl := smoothstep(caldera_r, caldera_r*0.45, dist)
				cone_h -= 340*bowl
			}
			c := y*n + x
			if cone_h > g.z[c] {
				g.z[c] = cone_h
				g.orogen[c] = max(g.orogen[c], 0.9*(1 - q))
			}
		}
	}

	// The last 24 km on each side have no plate samples of their own. A
	// clamped mountain there used to end in a perfectly straight cliff.
	// Let the crust thin toward open water before drainage is routed. Vary
	// the shelf width along strike, keeping the outer cells under the sea
	// even beside a high range. Leave any deeper trench alone.
	for y in 0..<n do for x in 0..<n {
		at := macro_km(x, y, n)
		off := f32(CONTINENT_SIDE/2000) - max(abs(at.x), abs(at.y))
		if off >= 80 do continue
		wx, wz := f64(at.x)*1000, f64(at.y)*1000
		bay := fbm(wx, wz, 128_000, f64(g.d), 4, world_seed + 5144)
		edge := 3 + 23*smoothstep(-0.32, 0.65, bay)
		width := edge + 12 + 40*smoothstep(-0.45, 0.60, bay)
		if off >= width do continue
		c := y*n + x
		shelf := smoothstep(edge, width, off)
		floor := -180 - 2100*smoothstep(edge + 8, edge, off)
		g.z[c] = min(g.z[c], math.lerp(floor, g.z[c], shelf))
		g.uplift[c] *= shelf
		g.orogen[c] *= shelf
	}
	macro_fill_fields(g, nil)
}

// ---- Hydrology: Open-Ocean Flood, Priority-Flood Routing, Erosion, Airy Rebound & Alluvium --

// Mark cells connected to the open ocean (elevation <= 0 connected from the grid perimeter or deep abyss).
// Inland continental basins below sea level (like Death Valley / Caspian) stay land unless connected to ocean!
macro_mark_ocean :: proc(g: ^Macro_Grid) {
	n := g.n
	slice.fill(g.ocean, false)
	q := make([dynamic]i32, 0, n*4)
	defer delete(q)
	for x in 0..<n {
		for c in ([2]int{x, (n - 1)*n + x}) do if g.z[c] <= 0 && !g.ocean[c] { g.ocean[c] = true; append(&q, i32(c)) }
	}
	for y in 1..<n - 1 {
		for c in ([2]int{y*n, y*n + n - 1}) do if g.z[c] <= 0 && !g.ocean[c] { g.ocean[c] = true; append(&q, i32(c)) }
	}
	// Also seed any deep abyssal ocean interior (< -800 m) in case an enclosed marginal sea sits inside the window.
	for c in 0..<n*n do if g.z[c] < -800 && !g.ocean[c] { g.ocean[c] = true; append(&q, i32(c)) }
	for i := 0; i < len(q); i += 1 {
		c := int(q[i])
		x, y := c%n, c/n
		for o in SIDES_OF_CELL {
			nx, ny := x + o.x, y + o.y
			if nx < 0 || ny < 0 || nx >= n || ny >= n do continue
			nb := ny*n + nx
			if !g.ocean[nb] && g.z[nb] <= 0 {
				g.ocean[nb] = true
				append(&q, i32(nb))
			}
		}
	}
}

macro_step_dist :: #force_inline proc(g: ^Macro_Grid, a: int, o: [2]int) -> f32 #no_bounds_check {
	b := a + o.y*g.n + o.x
	dx := f32(o.x) + g.jitter[b].x - g.jitter[a].x
	dz := f32(o.y) + g.jitter[b].y - g.jitter[a].y
	return g.d*math.sqrt(dx*dx + dz*dz)
}

macro_span :: #force_inline proc(g: ^Macro_Grid, a, b: int) -> f32 {
	y := int(b - a > 1) - int(b - a < -1)
	return macro_step_dist(g, a, {b - a - y*g.n, y})
}

// Priority-flood drainage routing over the whole 1,000 km macro grid.
// Ocean coast cells drain to baselevel 0 (next = -1).
// Land cells on the outer border of the 1,000 km world act as open continental outlets (next = MACRO_OUT)
// at their own elevation, preventing artificial vertical sea-level cliffs along map edges!
macro_route :: proc(g: ^Macro_Grid, trace: f32 = 0.00012) #no_bounds_check {
	macro_mark_ocean(g)
	n := g.n
	clear(&g.order)
	heap_clear(&g.heap)
	copy(g.seen, g.ocean)
	slice.fill(g.next, -1)
	slice.fill(g.rank, -1)
	copy(g.fill, g.z)

	seed_cell :: #force_inline proc(g: ^Macro_Grid, c: int, out_code: i32) {
		g.fill[c] = max(g.z[c], 0.05) if out_code == -1 else g.z[c]
		g.next[c] = out_code
		g.seen[c] = true
		// Heap key is shifted by +10000 so depressions down to -9999 m stay non-negative;
		// exact elevation is always read from g.fill[c] (never by subtracting 10000, avoiding float32 ULP drift).
		heap_push(&g.heap, {g.fill[c] + 10000, i32(c)})
	}

	offsets, ahead := OFFSETS, [8]int{}
	for o, k in offsets do ahead[k] = o.y*n + o.x

	for y in 0..<n do for x in 0..<n {
		c := y*n + x
		if g.ocean[c] do continue
		edge := x == 0 || y == 0 || x == n - 1 || y == n - 1
		if edge {
			// Check if beside ocean too; ocean takes precedence.
			near_sea := false
			for o in offsets {
				nx, ny := x + o.x, y + o.y
				if nx >= 0 && ny >= 0 && nx < n && ny < n && g.ocean[ny*n + nx] { near_sea = true; break }
			}
			seed_cell(g, c, -1 if near_sea else MACRO_OUT)
		} else if beside_sea(g.ocean, c, n) {
			seed_cell(g, c, -1)
		}
	}

	for g.heap.n > 0 {
		item := heap_pop(&g.heap)
		c := int(item.c)
		h_c := g.fill[c]
		g.rank[c] = i32(len(g.order))
		append(&g.order, item.c)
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
			g.fill[nb] = max(g.z[nb], h_c + trace*macro_step_dist(g, c, offsets[k]))
			g.next[nb] = item.c
			heap_push(&g.heap, {g.fill[nb] + 10000, i32(nb)})
		}
	}

	// Parallel steepest-descent receiver refinement (uses filled surface & strict pop-rank ordering
	// so every receiver is strictly earlier in g.order, making cycles mathematically impossible).
	@(static) route_g: ^Macro_Grid
	route_g = g
	crew_run(n, proc(id, lo, hi: int) {
		g := route_g
		n, d2 := g.n, g.d*g.d
		#no_bounds_check for y in lo..<hi do for x in 0..<n {
			c := y*n + x
			if g.ocean[c] { g.area[c] = 0; continue }
			g.area[c] = d2
			best := g.next[c]
			if best == MACRO_OUT do continue   // keep outer continental edge cells as open continental outlets
			// On flat lake / filled hollow surfaces, preserve the exact BFS spillway path from priority-flood.
			if g.fill[c] > g.z[c] + 0.01 do continue
			rc := g.rank[c]
			steepest := g.fill[c]/g.d if best < 0 else (g.fill[c] - g.fill[best])/macro_span(g, c, int(best))
			for o in OFFSETS {
				nx, ny := x + o.x, y + o.y
				if nx < 0 || ny < 0 || nx >= n || ny >= n do continue
				nb := ny*n + nx
				sea := g.ocean[nb]
				if !sea && (g.rank[nb] >= rc || g.fill[nb] >= g.fill[c]) do continue
				s := (g.fill[c] - (0 if sea else g.fill[nb]))/macro_step_dist(g, c, o)
				if s > steepest do steepest, best = s, (-1 if sea else i32(nb))
			}
			g.next[c] = best
		}
	})

	// Accumulate upstream catchment area down the drainage tree.
	#reverse for ci in g.order {
		if r := g.next[ci]; r >= 0 do g.area[r] += g.area[ci]
	}
}

// Flexural lithosphere isostatic rebound (ISOSTASY = 0.68 over REBOUND_KM = 44 km, Watts 2001):
// supports broad continental cordilleras without puffing up artificial 16-32 km domes.
MACRO_ISOSTASY :: f32(0.68)
REBOUND_KM     :: f32(44.0)

macro_rebound :: proc(g: ^Macro_Grid) {
	Reb :: struct { g: ^Macro_Grid, r: int }
	@(static) reb: Reb
	reb = {g, max(int(math.round(REBOUND_KM*500/g.d)), 1)}
	// Parallel horizontal prefix pass: g.worn -> g.scratch.
	crew_run(g.n, proc(id, lo, hi: int) {
		g, r := reb.g, reb.r
		n := g.n
		pref := make([]f64, n + 1)
		defer delete(pref)
		#no_bounds_check for y in lo..<hi {
			row := y*n
			pref[0] = 0
			for x in 0..<n do pref[x + 1] = pref[x] + f64(g.worn[row + x])
			for x in 0..<n {
				lx, hx := max(x - r, 0), min(x + r + 1, n)
				g.scratch[row + x] = f32((pref[hx] - pref[lx])/f64(hx - lx))
			}
		}
	})
	// Parallel vertical prefix pass: g.scratch -> add Airy rebound to g.z.
	crew_run(g.n, proc(id, lo, hi: int) {
		g, r := reb.g, reb.r
		n := g.n
		pref := make([]f64, n + 1)
		defer delete(pref)
		#no_bounds_check for x in lo..<hi {
			pref[0] = 0
			for y in 0..<n do pref[y + 1] = pref[y] + f64(g.scratch[y*n + x])
			for y in 0..<n {
				ly, hy := max(y - r, 0), min(y + r + 1, n)
				up := MACRO_ISOSTASY*f32((pref[hy] - pref[ly])/f64(hy - ly))
				c := y*n + x
				if !g.ocean[c] && g.next[c] != MACRO_OUT do g.z[c] += up
			}
		}
	})
}

// Implicit stream-power bedrock incision + tectonic uplift + alluvial plain/piedmont fan
// deposition + Galloway wave-modulated coastal deltas.
// Concavity exponent m = 0.45 with high-contrast hard/soft rock erodibility produces both
// steep 15-35° incised mountain ranges AND flat <1° alluvial foreland plains.
MACRO_ERODE :: f32(2.20e-5)

macro_erode :: proc(g: ^Macro_Grid, dt: f32, deposit: bool, keep_lakes: bool) #no_bounds_check {
	n := g.n
	d2 := g.d*g.d
	slice.fill(g.worn, 0)
	slice.fill(g.load, 0)

	// Downstream-to-upstream implicit incision (shore / continental outlets upward).
	for ci in g.order {
		c := int(ci)
		r := g.next[c]
		if r == MACRO_OUT {
			g.z[c] += g.uplift[c]*dt*0.18
			continue
		}
		below, run := f32(0), g.d
		if r >= 0 {
			below, run = g.z[r], macro_span(g, c, int(r))
		}
		was := g.z[c]
		// Dynamic glacial/orogenic buzzsaw: real cordilleras self-limit around 3.2-4.2 km
		// via gravitational collapse & alpine frost/glacial erosion.
		up_rate := g.uplift[c]
		if up_rate > 0 do up_rate *= smoothstep(3950, 1750, was)
		if g.fill[c] > was + 1.0 && (was < below || (keep_lakes && g.lake_mask[c])) {
			g.z[c] = was + up_rate*dt*0.45
			continue
		}
		lifted := was + up_rate*dt
		// Clear-water lake outlet armoring (Sklar & Dietrich 2001): sediment-trapping lakes
		// discharge clear water with minimal abrasive bedload, protecting bedrock & moraine sills
		// from being sliced dry during subsequent fluvial steps!
		sill_armor := f32(1.0)
		if keep_lakes && !g.lake_mask[c] {
			cx, cy := c%n, c/n
			if cx > 0 && cy > 0 && cx < n - 1 && cy < n - 1 {
				if g.lake_mask[c - 1] || g.lake_mask[c + 1] || g.lake_mask[c - n] || g.lake_mask[c + n] ||
				   g.lake_mask[c - n - 1] || g.lake_mask[c - n + 1] || g.lake_mask[c + n - 1] || g.lake_mask[c + n + 1] {
					sill_armor = 0.04
				}
			}
		}
		// Stream power with m = 0.45 concavity (Whipple & Tucker 1999).
		// The first headwater cells drain only their own slopes. Incision
		// accelerates as they join, preserving spurs between tributaries.
		range_w := smoothstep(0.16, 0.72, g.orogen[c])
		channel := smoothstep(1.0e6, 14e6, g.area[c])
		k := MACRO_ERODE * (1 + range_w*(1.12*channel + 1.05*smoothstep(12e6, 95e6, g.area[c]) - 0.40))
		f := k*g.erodes[c]*sill_armor*math.pow(g.area[c], 0.45)*dt/run
		z_new := (lifted + f*below)/(1 + f)
		z_new = clamp(z_new, below + 0.00012*run, below + g.limit[c]*run)
		g.z[c] = z_new
		cut := max(lifted - z_new, 0)
		g.worn[c] = cut
		g.load[c] = cut*d2
	}

	// Accumulate eroded sediment volume downstream, grade flat alluvial valley floors & piedmont
	// fans where mountain rivers hit gentle basins, and build wave-modulated coastal deltas.
	if deposit {
		#reverse for ci in g.order {
			c := int(ci)
			r := g.next[c]
			if g.load[c] <= 0 do continue
			if r >= 0 {
				run := macro_span(g, c, int(r))
				slope := max(g.z[c] - g.z[r], 0)/run
				in_lake := keep_lakes && g.lake_mask[c] && g.fill[c] > g.z[c] + 0.5
				if in_lake || slope < 0.026 {
					area_km2 := g.area[c]/1e6
					cap := f32(1.4e7)*math.pow(max(area_km2, 0.25), 1.02)*max(slope, 0.00008)*(dt/22000.0)
					excess := g.load[c] if in_lake else max(g.load[c] - cap, 0)
					if excess > 0 {
						take_frac := f32(0.45) if in_lake else f32(0.46)*smoothstep(0.026, 0.001, slope)
						dep := min(excess*take_frac/d2, 3.0 if in_lake else 5.2)
						if !in_lake do dep = min(dep, max(0.0022*run - max(g.z[c] - g.z[r], 0), 0.35))
						if dep > 0 {
							// Piedmont alluvial fan / braided floodplain lateral spreading when a river
							// exits steep foothills onto a gentle foreland basin (grades broad <1° plains).
							if !in_lake && area_km2 >= 16.0 && slope < 0.015 {
								cx, cy := c%n, c/n
								spread_dep := dep*0.48
								core_dep := dep - spread_dep
								g.z[c] += core_dep
								g.sediment[c] += core_dep
								g.worn[c] -= core_dep
								// Distribute fan/floodplain alluvium across lower/level neighbors within radius 1..2.
								rad := 2 if area_km2 >= 90.0 else 1
								cnt := 0
								for dy in -rad..=rad do for dx in -rad..=rad {
									if dx == 0 && dy == 0 do continue
									nx, ny := cx + dx, cy + dy
									if nx < 1 || ny < 1 || nx >= n - 1 || ny >= n - 1 do continue
									nb := ny*n + nx
									if !g.ocean[nb] && !g.lake_mask[nb] && g.z[nb] <= g.z[c] + 10.0 && g.orogen[nb] < 0.35 {
										cnt += 1
									}
								}
								if cnt > 0 {
									each := min(spread_dep/f32(cnt), 2.2)
									used := f32(0)
									for dy in -rad..=rad do for dx in -rad..=rad {
										if dx == 0 && dy == 0 do continue
										nx, ny := cx + dx, cy + dy
										if nx < 1 || ny < 1 || nx >= n - 1 || ny >= n - 1 do continue
										nb := ny*n + nx
										if !g.ocean[nb] && !g.lake_mask[nb] && g.z[nb] <= g.z[c] + 10.0 && g.orogen[nb] < 0.35 {
											// Grade neighbors gently toward river level (flattening braided plains).
											gap := max(g.z[c] + 1.5 - g.z[nb], 0.15)
											add := min(each, gap*0.65)
											g.z[nb] += add
											g.sediment[nb] += add
											g.worn[nb] -= add
											used += add
										}
									}
									g.load[c] = max(g.load[c] - (core_dep + used)*d2, 0)
								} else {
									g.z[c] += spread_dep
									g.sediment[c] += spread_dep
									g.worn[c] -= spread_dep
									g.load[c] = max(g.load[c] - dep*d2, 0)
								}
							} else {
								g.z[c] += dep
								g.sediment[c] += dep
								g.worn[c] -= dep
								g.load[c] = max(g.load[c] - dep*d2, 0)
							}
						}
					}
				}
				g.load[r] += g.load[c]
			} else if r == -1 && g.area[c] >= 90e6 {
				// Galloway wave-modulated coastal river delta progradation:
				// sheltered low-wave coasts build broad flat wetland deltas; wave-pounded coasts sweep clean.
				cx, cy := c%n, c/n
				wave_mod := clamp(1.35 - 0.90*g.wave_exp[c], 0.25, 1.35)
				budget := min(g.load[c]*0.32*wave_mod/d2, 24.0)
				rad := clamp(int(math.sqrt(g.area[c]/1e6)/38) + 1, 1, 5)
				for dy in -rad..=rad do for dx in -rad..=rad {
					nx, ny := cx + dx, cy + dy
					if nx < 1 || ny < 1 || nx >= n - 1 || ny >= n - 1 do continue
					nb := ny*n + nx
					if !g.ocean[nb] || g.z[nb] < -45 do continue
					dist := math.hypot(f32(dx), f32(dy))
					if dist > f32(rad) + 0.5 do continue
					w := 1 - dist/(f32(rad) + 0.8)
					dep := min(budget*w*0.22, max(3.0 - g.z[nb], 0))
					if dep > 0 {
						g.z[nb] += dep
						g.sediment[nb] += dep
					}
				}
			}
		}
	}

	macro_rebound(g)
}

// Lithology-dependent hillslope creep & alluvial plain planation:
// keeps hard alpine ridges knife-sharp (~4-5x lower creep on fold/granite/volcanic rock)
// while grading soft sedimentary basins and alluvial plains flat (<1°).
macro_creep :: proc(g: ^Macro_Grid, coeff: f32) {
	@(static) creep_g: ^Macro_Grid
	@(static) creep_k: f32
	creep_g, creep_k = g, coeff
	copy(g.scratch, g.z)
	crew_run(g.n, proc(id, lo, hi: int) {
		g, k := creep_g, creep_k
		n, old := g.n, g.scratch
		y0, y1 := max(lo, 1), min(hi, n - 1)
		#no_bounds_check for y in y0..<y1 do for x in 1..<n - 1 {
			c := y*n + x
			if g.ocean[c] || g.lake_mask[c] do continue
			// Hard mountain rock hardly creeps (preserves 60-90 m crest sharpness);
			// soft unconsolidated plains & thick alluvium grade smoothly flat!
			rate: f32
			if g.sediment[c] > 6.0 || (g.erodes[c] > 1.35 && g.orogen[c] < 0.25) {
				rate = min(k*1.65, 0.16)
			} else if g.orogen[c] > 0.35 || g.erodes[c] < 0.80 {
				rate = k*0.82*clamp(g.erodes[c], 0.25, 0.90)
			} else {
				rate = k*0.55*clamp(g.erodes[c], 0.45, 1.30)
			}
			lap := old[c - 1] + old[c + 1] + old[c - n] + old[c + n] - 4*old[c]
			// Steep hillsides shed rock faster. Keep the tributary floors
			// open instead of diffusing across them from both sides.
			if g.orogen[c] > 0.2 && g.area[c] < 2e6 {
				rate += 0.055*smoothstep(0.16, 0.64, abs(lap)/g.d)
			}
			g.z[c] = old[c] + rate*lap
		}
	})
}

// Fast 16-direction coastal fetch / wave exposure field (0..1), weighted toward prevailing swell.
// Runs on a 256 x 256 proxy grid (~4 km cells, < 10 ms) and bilinearly upsamples to n x n.
macro_compute_wave_exp :: proc(ocean: []bool, out: []f32, n: int) {
	M :: 256
	scale := max(n/M, 1)
	oc_m := make([]bool, M*M)
	exp_m := make([]f32, M*M)
	defer { delete(oc_m); delete(exp_m) }

	for my in 0..<M do for mx in 0..<M {
		sea_cnt := 0
		y0, x0 := my*scale, mx*scale
		for dy in 0..<scale do for dx in 0..<scale {
			if ocean[(y0 + dy)*n + (x0 + dx)] do sea_cnt += 1
		}
		oc_m[my*M + mx] = sea_cnt*2 >= scale*scale
	}

	bearing := math.to_radians(f32(world_frame.wind))
	wind_from := [2]f32{math.sin(bearing), -math.cos(bearing)}
	dirs: [16][2]f32
	wts: [16]f32
	w_sum := f32(0)
	for k in 0..<16 {
		a := f32(k)*2*math.PI/16.0
		d := [2]f32{math.cos(a), math.sin(a)}
		dirs[k] = d
		// Prevailing swell direction carries more wave energy, while open ocean from any azimuth still beats cliffs.
		wts[k] = 0.55 + 0.45*max(linalg.dot(d, wind_from), 0)
		w_sum += wts[k]
	}

	MAX_STEPS :: 42   // ~170 km open-water fetch
	for my in 0..<M do for mx in 0..<M {
		if oc_m[my*M + mx] {
			exp_m[my*M + mx] = 1.0
			continue
		}
		// Only coastal-belt cells (within ~16 km of ocean) need ray-marching; deep interior is 0.
		near_sea := false
		for dy in -4..=4 {
			ny := my + dy
			if ny < 0 || ny >= M do continue
			for dx in -4..=4 {
				nx := mx + dx
				if nx >= 0 && nx < M && oc_m[ny*M + nx] { near_sea = true; break }
			}
			if near_sea do break
		}
		if !near_sea do continue
		score := f32(0)
		for k in 0..<16 {
			dx, dy := dirs[k].x, dirs[k].y
			// First step past immediate shoreline into open water (up to 3 cells), then count open fetch.
			reach := 0
			in_sea := false
			for s in 1..=MAX_STEPS {
				px := int(math.round(f32(mx) + dx*f32(s)))
				py := int(math.round(f32(my) + dy*f32(s)))
				if px < 0 || py < 0 || px >= M || py >= M {
					if in_sea do reach = MAX_STEPS
					break
				}
				if oc_m[py*M + px] {
					in_sea = true
					reach += 1
				} else if in_sea || s > 2 {
					break
				}
			}
			score += wts[k]*math.sqrt(f32(reach)/f32(MAX_STEPS))
		}
		exp_m[my*M + mx] = clamp(score/w_sum*1.75, 0, 1)
	}

	// Bilinear upsample M x M -> n x n.
	for y in 0..<n do for x in 0..<n {
		u := clamp((f32(x) + 0.5)*f32(M)/f32(n) - 0.5, 0, f32(M - 1))
		v := clamp((f32(y) + 0.5)*f32(M)/f32(n) - 0.5, 0, f32(M - 1))
		i, j := min(int(u), M - 2), min(int(v), M - 2)
		fx, fy := u - f32(i), v - f32(j)
		k := j*M + i
		out[y*n + x] = math.lerp(math.lerp(exp_m[k], exp_m[k + 1], fx), math.lerp(exp_m[k + M], exp_m[k + M + 1], fx), fy)
	}
}

// Active-margin wave-cut coastal cliff retreat & smooth headland straightening (Sunamura 1992):
// trims narrow 1-cell jagged spikes, removes low wave-beaten talus aprons in front of active
// mountain fronts so coastal ranges rise boldly from the surf (coast 0-2 km p90 -> 130-165 m),
// while leaving sheltered passive coastal plains completely smooth and intact.
macro_coast_retreat :: proc(g: ^Macro_Grid, strength: f32) {
	n := g.n
	copy(g.scratch, g.z)
	#no_bounds_check for y in 2..<n - 2 do for x in 2..<n - 2 {
		c := y*n + x
		if g.ocean[c] || g.lake_mask[c] do continue
		sea_cnt := int(g.ocean[c - 1]) + int(g.ocean[c + 1]) + int(g.ocean[c - n]) + int(g.ocean[c + n])
		we := g.wave_exp[c]
		z0 := g.scratch[c]
		// Trim exposed 1-cell jagged headland spikes (surrounded on 3+ sides by sea) smoothly,
		// keeping natural bays & headlands without sawtooth lace.
		if sea_cnt >= 3 && z0 < PRE_SEA_RISE + 55.0 && g.sediment[c] < 10.0 {
			g.z[c] = min(z0 - 18.0*strength, PRE_SEA_RISE - 4.0)
			continue
		}
		// Check highest upland ground within 2-3 cells inland behind this coastal cell.
		hi_back := z0
		for dy in -2..=2 do for dx in -2..=2 {
			nb := (y + dy)*n + (x + dx)
			if !g.ocean[nb] && g.scratch[nb] > hi_back do hi_back = g.scratch[nb]
		}
		// Active-margin sea-cliff steepening (Sunamura 1992): on wave-beaten coasts backed by
		// hills/mountains (>80 m within 1-2 km), steepen coastal bluffs across the outer 1-2 km band.
		near_sea := sea_cnt > 0
		if !near_sea {
			for dy in -2..=2 do for dx in -2..=2 {
				if g.ocean[(y + dy)*n + (x + dx)] { near_sea = true; break }
			}
		}
		if near_sea && we > 0.16 && hi_back > 75.0 && g.sediment[c] < 16.0 {
			// Wave-cut cliff toe retreat on exposed active mountain coasts: trims low narrow
			// talus aprons in front of >120 m bluffs so sea cliffs rise boldly from the surf.
			if sea_cnt >= 1 && z0 < 48.0 && g.orogen[c] > 0.12 && hi_back > 125.0 {
				g.z[c] = PRE_SEA_RISE - 5.0
			} else if z0 > PRE_SEA_RISE + 3.0 && z0 < 300.0 {
				bluff := min(hi_back*0.88, z0 + 92.0)
				w_coast := f32(1.0) if sea_cnt > 0 else f32(0.72)
				g.z[c] = math.lerp(z0, bluff, clamp(0.65*strength*we*w_coast, 0, 0.74))
			}
		}
	}
}

// Helper: true if cell c or any of its 8 immediate neighbors belongs to a protected lake basin.
macro_near_lake :: #force_inline proc(g: ^Macro_Grid, c: int) -> bool #no_bounds_check {
	n := g.n
	if g.lake_mask[c] do return true
	x, y := c%n, c/n
	if x <= 0 || y <= 0 || x >= n - 1 || y >= n - 1 do return false
	return g.lake_mask[c - 1] || g.lake_mask[c + 1] || g.lake_mask[c - n] || g.lake_mask[c + n] ||
		g.lake_mask[c - n - 1] || g.lake_mask[c - n + 1] || g.lake_mask[c + n - 1] || g.lake_mask[c + n + 1]
}

// Fluvial floodplain lateral planation & soft alluvial basin grading:
// meandering rivers (>=14 km^2, low gradient) plane flat 1-4 km braided floodplains beside
// their channels (HAND < 15 m, slope < 1°), and quiet low-orogen coastal/sedimentary basins
// grade flat while steep mountain ranges, active sea cliffs, and lake rims stay sharp & untouched!
macro_alluvial_grade :: proc(g: ^Macro_Grid, smooth_passes: int) {
	n := g.n
	N := n*n
	copy(g.scratch, g.z)

	// 1. Lateral alluvial floodplain & piedmont fan planation around low-gradient trunk rivers.
	#no_bounds_check for ci in g.order {
		c := int(ci)
		if g.ocean[c] || macro_near_lake(g, c) do continue
		area_km2 := g.area[c]/1e6
		if area_km2 < 14.0 do continue
		r := g.next[c]
		if r == MACRO_OUT do continue
		below := f32(0) if r < 0 else g.scratch[r]
		run := g.d if r < 0 else macro_span(g, c, int(r))
		sl := max(g.scratch[c] - below, 0)/run
		// The main valley broadens as tributaries join. A large river
		// can plane down the feet of spurs even in a rising range.
		if area_km2 > 35 && sl < 0.055 && g.orogen[c] > 0.24 {
			width := smoothstep(35, 260, area_km2)*smoothstep(0.055, 0.010, sl)
			for o in OFFSETS {
				x, y := c%n + o.x, c/n + o.y
				if x < 0 || y < 0 || x >= n || y >= n do continue
				nb := y*n + x
				if g.ocean[nb] || g.lake_mask[nb] || g.area[nb] > 0.25*g.area[c] do continue
				runout := macro_step_dist(g, c, o)
				toe := g.scratch[c] + runout*(0.36 - 0.30*width)
				g.z[nb] = min(g.z[nb], math.lerp(g.scratch[nb], toe, 0.70*width))
			}
		}
		if sl > 0.020 || g.scratch[c] > 850.0 do continue

		zc := g.scratch[c]
		cx, cy := c%n, c/n
		rad := 3 if area_km2 >= 380.0 else 2 if area_km2 >= 80.0 else 1
		max_cut_h := f32(44.0) if area_km2 >= 200.0 else f32(30.0)
		for dy in -rad..=rad do for dx in -rad..=rad {
			if dx == 0 && dy == 0 do continue
			nx, ny := cx + dx, cy + dy
			if nx < 1 || ny < 1 || nx >= n - 1 || ny >= n - 1 do continue
			nb := ny*n + nx
			if g.ocean[nb] || macro_near_lake(g, nb) || g.orogen[nb] > 0.28 do continue
			dist_c := math.hypot(f32(dx), f32(dy))
			if dist_c > f32(rad) + 0.35 do continue
			zn := g.z[nb]
			target := zc + 0.0018*dist_c*g.d
			if zn > target && zn < zc + max_cut_h {
				w := (1.0 - dist_c/(f32(rad) + 0.90))*smoothstep(0.28, 0.04, g.orogen[nb])*smoothstep(0.020, 0.002, sl)
				new_z := math.lerp(zn, target, clamp(w*0.72, 0, 0.76))
				g.z[nb] = new_z
				g.sediment[nb] = max(g.sediment[nb], 11.0*w)
			}
		}
	}

	// 2. Selective lowland basin & coastal plain planation (preserves mountain ranges, active coastal bluffs & lake sills!).
	for _ in 0..<smooth_passes {
		copy(g.scratch, g.z)
		@(static) ag_g: ^Macro_Grid
		ag_g = g
		crew_run(n, proc(id, lo, hi: int) {
			g := ag_g
			n, old := g.n, g.scratch
			d2 := 2*g.d
			y0, y1 := max(lo, 1), min(hi, n - 1)
			#no_bounds_check for y in y0..<y1 do for x in 1..<n - 1 {
				c := y*n + x
				if g.ocean[c] || macro_near_lake(g, c) do continue
				if g.orogen[c] > 0.20 && g.sediment[c] < 6.0 do continue
				if old[c] > 380.0 && g.sediment[c] < 8.0 do continue
				// Keep wave-beaten active coastal cliffs crisp (do not flatten coastal headlands!).
				if g.wave_exp[c] > 0.24 && g.orogen[c] > 0.12 && old[c] > 25.0 do continue
				sl := math.hypot(old[c + 1] - old[c - 1], old[c + n] - old[c - n])/d2
				if sl > 0.068 do continue
				plain_w := max(smoothstep(0.20, 0.02, g.orogen[c])*smoothstep(380, 100, old[c]), smoothstep(4.5, 16.0, g.sediment[c]))
				rate := 0.19*plain_w*smoothstep(0.068, 0.014, sl)
				if rate <= 0.005 do continue
				sum, wsum := f32(0), f32(0)
				for off in ([4]int{-1, 1, -n, n}) {
					nb := c + off
					if !g.ocean[nb] && !g.lake_mask[nb] {
						sum += old[nb]
						wsum += 1
					}
				}
				if wsum >= 2 {
					avg := sum/wsum
					if g.area[c] >= 20e6 && avg > old[c] do continue
					g.z[c] = math.lerp(old[c], avg, rate)
				}
			}
		})
	}
	_ = N
}

// Quaternary glacial carving pass (Harbor 1992 / MacGregor 2000 ice-flux proxy, landforms.md §5):
// accumulates Pleistocene ice above the LGM snowline (~7.5 °C colder), concentrates basal sliding
// overdeepening near the ELA / piedmont ablation zone (carving 80-250 m deep elongated finger lakes
// & coastal fjords!), and builds broad terminal moraine amphitheaters across glacier snouts.
macro_glaciate :: proc(g: ^Macro_Grid, passes: int) {
	n := g.n
	N := n*n
	cell_km2 := (g.d*g.d)/1e6
	ice := make([]f32, N)
	dz := make([]f32, N)
	defer { delete(ice); delete(dz) }

	for _ in 0..<passes {
		macro_route(g, trace = 0.00008)
		slice.fill(ice, 0)
		slice.fill(dz, 0)

		// 1. Local LGM snow mass balance above paleosnowline (~7.5 °C Ice Age cooling).
		#no_bounds_check for ci in g.order {
			c := int(ci)
			at := macro_km(c%n, c/n, n)
			lat, _ := climate_latitude_km(at.x, at.y)
			h_ice := max(g.z[c] - PRE_SEA_RISE, 0)
			t_lgm := continent_sea_mean(lat) - LAPSE*h_ice - 7.5
			rain_w := clamp(continent_sea_rain(lat)/800.0, 0.50, 1.90)
			if t_lgm < 2.2 {
				ice[c] = (2.2 - t_lgm)*0.78*rain_w*cell_km2
			}
		}

		// 2. Route glacier ice flux down valley drainage tree with lower-valley ablation.
		#reverse for ci in g.order {
			c := int(ci)
			fl := ice[c]
			if fl <= 0 do continue
			r := g.next[c]
			if r < 0 do continue
			at := macro_km(int(r)%n, int(r)/n, n)
			lat, _ := climate_latitude_km(at.x, at.y)
			h_r := max(g.z[r] - PRE_SEA_RISE, 0)
			t_r := continent_sea_mean(lat) - LAPSE*h_r - 7.5
			abl := max(t_r - 2.2, 0)*0.34*cell_km2
			ice[r] += max(fl - abl, 0)
		}

		// 3. Parabolic U-valley carving, ELA/piedmont trough overdeepening, and broad moraine sills.
		#no_bounds_check for ci in g.order {
			c := int(ci)
			fl := ice[c]
			if fl < 1.5 do continue
			r := g.next[c]
			if r == MACRO_OUT do continue
			below := f32(0) if r < 0 else g.z[r]
			run := g.d if r < 0 else macro_span(g, c, int(r))
			slope := clamp((g.z[c] - below)/run, 0.008, 0.55)
			// Temperate wet-base glacial sliding peaks near the ELA / lower trunk trough where
			// ice is thick & meltwater lubricates the bed -> true overdeepened finger-lake basins!
			// Taper scour gently near sea level so coastal margins aren't shredded into -500 m lace
			// while still carving dramatic alpine finger lakes & selective coastal fjords.
			at := macro_km(c%n, c/n, n)
			lat, _ := climate_latitude_km(at.x, at.y)
			h_above := g.z[c] - PRE_SEA_RISE
			z_guard := 0.22 + 0.78*smoothstep(-25, 180, h_above)
			t_here := continent_sea_mean(lat) - LAPSE*max(h_above, 0) - 7.5
			warm_base := 0.65 + 1.15*smoothstep(-2.0, 2.5, t_here)*smoothstep(7.0, 3.0, t_here)
			gentle_boost := 1.0 + 0.85*smoothstep(0.08, 0.015, slope)*smoothstep(4.0, 25.0, fl)
			scour := min(1.85*z_guard*warm_base*gentle_boost*math.pow(fl, 0.46)*math.pow(slope, 0.40)*clamp(g.erodes[c], 0.45, 1.45), 68.0)
			if h_above - scour < -75.0 do scour = max(h_above + 75.0, 0)
			if scour <= 0.2 do continue
			dz[c] -= scour
			g.glacial[c] += scour

			// Widen parabolic U-trough laterally (wider in major piedmont trunk glaciers).
			x, y := c%n, c/n
			wrad := 2 if fl > 22.0 else 1
			for dy in -wrad..=wrad do for dx in -wrad..=wrad {
				if dx == 0 && dy == 0 do continue
				nx, ny := x + dx, y + dy
				if nx < 1 || ny < 1 || nx >= n - 1 || ny >= n - 1 do continue
				nb := ny*n + nx
				dist := math.hypot(f32(dx), f32(dy))
				if dist > f32(wrad) + 0.25 do continue
				if !g.ocean[nb] && g.z[nb] <= g.z[c] + 180.0 + 330*smoothstep(12, 150, fl) {
					w := (0.44 + 0.61*smoothstep(12, 150, fl))*(1.0 - dist/(f32(wrad) + 0.8))
					dz[nb] -= scour*w
					g.glacial[nb] += scour*w
				}
			}

			// Deposit a wide terminal moraine amphitheater across the valley mouth where ablation
			// outpaces ice flux, impounding genuine elongated piedmont & alpine finger lakes!
			if r >= 0 && ice[r] < fl*0.74 && g.z[r] > PRE_SEA_RISE + 15.0 {
				moraine := clamp(scour*0.90, 14.0, 52.0)
				rx, ry := int(r)%n, int(r)/n
				dz[r] += moraine
				g.sediment[r] += moraine
				for dy in -2..=2 do for dx in -2..=2 {
					if dx == 0 && dy == 0 do continue
					nx, ny := rx + dx, ry + dy
					if nx < 1 || ny < 1 || nx >= n - 1 || ny >= n - 1 do continue
					nb := ny*n + nx
					dist := math.hypot(f32(dx), f32(dy))
					if dist > 2.25 do continue
					if !g.ocean[nb] && nb != c && g.z[nb] <= g.z[r] + 55.0 {
						w := 0.72*(1.0 - dist/2.6)
						dz[nb] += moraine*w
						g.sediment[nb] += moraine*w
					}
				}
			}
		}

		// Apply glacial elevation changes smoothly.
		for c in 0..<N do if !g.ocean[c] {
			g.z[c] += dz[c]
		}
	}
}

// Mark genuine closed tectonic/intermontane/caldera basins (>= min_depth m deep and >= min_km2)
// so final erosion phases keep them as real lakes instead of slicing them dry.
macro_mark_lakes :: proc(g: ^Macro_Grid, min_depth: f32, min_km2: f32) {
	macro_route(g, trace = 0)
	n := g.n
	N := n*n
	slice.fill(g.lake_mask, false)
	hollow := make([]bool, N)
	defer delete(hollow)
	for ci in g.order {
		c := int(ci)
		if g.fill[c] - g.z[c] > 3.0 do hollow[c] = true
	}
	visited := make([]bool, N)
	comp := make([dynamic]i32, 0, 1024)
	stack := make([dynamic]i32, 0, 1024)
	defer { delete(visited); delete(comp); delete(stack) }
	cell_km2 := (g.d*g.d)/1e6
	for ci in g.order {
		start := int(ci)
		if !hollow[start] || visited[start] do continue
		clear(&comp)
		clear(&stack)
		visited[start] = true
		append(&stack, i32(start))
		max_d := f32(0)
		for len(stack) > 0 {
			c := int(pop(&stack))
			append(&comp, i32(c))
			max_d = max(max_d, g.fill[c] - g.z[c])
			x, y := c%n, c/n
			for o in OFFSETS {
				nx, ny := x + o.x, y + o.y
				if nx < 0 || ny < 0 || nx >= n || ny >= n do continue
				nb := ny*n + nx
				if hollow[nb] && !visited[nb] {
					visited[nb] = true
					append(&stack, i32(nb))
				}
			}
		}
		area_km2 := f32(len(comp))*cell_km2
		// Do not lock in single-cell pits from the initial uplift.
		// Broad basins and scoured cirques retain their outlets.
		if len(comp) < 4 && g.glacial[start] == 0 && g.orogen[start] > 0.45 && g.fill[start] > 300 do continue
		if area_km2 >= min_km2 && max_d >= min_depth {
			for c in comp do g.lake_mask[c] = true
		}
	}
}

// Refine macro grid 2x (512->1024->2048) with world-space deterministic valley warp & fine ridge fabric.
macro_refine :: proc(coarse: ^Macro_Grid, provs: []Province_Kind = nil) -> ^Macro_Grid {
	g := macro_grid_make(coarse.n*2)
	// Transfer ownership of the cached 512 x 512 smooth strike field without recomputing it.
	g.strike_x, g.strike_y, g.strike_n = coarse.strike_x, coarse.strike_y, coarse.strike_n
	coarse.strike_x, coarse.strike_y, coarse.strike_n = nil, nil, 0
	Ref :: struct { g, coarse: ^Macro_Grid }
	@(static) ref: Ref
	ref = {g, coarse}
	crew_run(g.n, proc(id, lo, hi: int) {
		g, coarse := ref.g, ref.coarse
		n, m := g.n, coarse.n
		step_km := f32(CONTINENT_SIDE/1000.0)/f32(n)
		half_km := f32(CONTINENT_SIDE/2000.0)
		for y in lo..<hi do for x in 0..<n {
			c := y*n + x
			e := (f32(x) + 0.5)*step_km - half_km
			s := (f32(y) + 0.5)*step_km - half_km
			wx, wz := f64(e)*1000, f64(s)*1000
			u_raw := (f32(x) + 0.5)/2 - 0.5
			v_raw := (f32(y) + 0.5)/2 - 0.5
			cx0, cy0 := clamp(int(math.floor(u_raw)), 0, m - 2), clamp(int(math.floor(v_raw)), 0, m - 2)
			z_probe := coarse.z[cy0*m + cx0]
			// Bend the inherited valleys gently. The unbounded curl of the
			// previous warp folded the drainage back on itself.
			calm := 0.08 + 0.92*smoothstep(0, 120, z_probe)
			wl := f64(g.d)*13
			du := fbm(wx, wz, wl, f64(g.d), 2, world_seed + 5301 + u32(n))
			dv := fbm(wx, wz, wl, f64(g.d), 2, world_seed + 5303 + u32(n))
			u := u_raw + du*1.84*calm
			v := v_raw + dv*1.84*calm
			x0, y0 := clamp(int(math.floor(u)), 0, m - 2), clamp(int(math.floor(v)), 0, m - 2)
			tu, tv := clamp(u - f32(x0), 0, 1), clamp(v - f32(y0), 0, 1)
			k := y0*m + x0
			bilerp :: #force_inline proc(a: []f32, k, m: int, tu, tv: f32) -> f32 {
				return math.lerp(math.lerp(a[k], a[k + 1], tu), math.lerp(a[k + m], a[k + m + 1], tu), tv)
			}
			z := bilerp(coarse.z, k, m, tu, tv)
			up := bilerp(coarse.uplift, k, m, tu, tv)
			oro := bilerp(coarse.orogen, k, m, tu, tv)
			sed := bilerp(coarse.sediment, k, m, tu, tv)
			gl := bilerp(coarse.glacial, k, m, tu, tv)
			// Add smaller folds along the inherited strike. Sediment
			// buries this relief on alluvial plains.
			if z > 0 && !coarse.lake_mask[k] {
				plain := smoothstep(10, 1.0, sed)*smoothstep(0.10, 0.36, oro)
				if plain > 0.005 {
					st := macro_strike_sample(g, x, y)
					fold := strike_field(wx, wz, st, f64(g.d)*4.8, world_seed + 5308 + u32(n))
					amp := min(58.0 + z*0.09, 155.0)*plain
					detail := fold*amp
					rough := 0.025*g.d*(hash01(i32(x), i32(y), world_seed + 5305 + u32(n)) - 0.5)*plain
					z = max(z + detail + rough, 0.2)
				}
			}
			g.z[c], g.uplift[c], g.orogen[c], g.sediment[c], g.glacial[c] = z, up, oro, sed, gl
			g.lake_mask[c] = coarse.lake_mask[k]
		}
	})
	macro_grid_free(coarse)
	macro_fill_fields(g, provs)
	return g
}

// ---- Final Lakes, Continental Climate & Rain-Shadow Sweep, Coupled Discharge ----------------

// Exact signed ocean coast distance (km, >0 on land, <0 offshore) via two-pass Chamfer sweep.
macro_compute_inland :: proc(ocean: []bool, inland: []f32, n: int, d_m: f32) {
	step_km := d_m/1000.0
	N := n*n
	for c in 0..<N {
		inland[c] = 1e4
		x, y := c%n, c/n
		o := ocean[c]
		for dir in SIDES_OF_CELL {
			nx, ny := x + dir.x, y + dir.y
			if nx >= 0 && ny >= 0 && nx < n && ny < n && ocean[ny*n + nx] != o {
				inland[c] = 0.5*step_km
				break
			}
		}
	}
	steps := [4][3]f32{{-1, 0, 1}, {0, -1, 1}, {-1, -1, math.SQRT_TWO}, {1, -1, math.SQRT_TWO}}
	for pass in 0..<2 {
		for i in 0..<N {
			c := i if pass == 0 else N - 1 - i
			x, y := c%n, c/n
			for s in steps {
				dx, dy := int(s.x) if pass == 0 else -int(s.x), int(s.y) if pass == 0 else -int(s.y)
				if nx, ny := x + dx, y + dy; nx >= 0 && ny >= 0 && nx < n && ny < n {
					inland[c] = min(inland[c], inland[ny*n + nx] + s.z*step_km)
				}
			}
		}
	}
	for c in 0..<N do if ocean[c] do inland[c] = -inland[c]
}

// Identify genuine continental lakes (humid exorheic glacial/tectonic finger lakes + arid endorheic salt lakes),
// finalize coupled river discharge `w.flow`, extract major lake & river catalogues, and classify biomes.
macro_finalize_hydrology_and_biomes :: proc(w: ^Continent_World, g: ^Macro_Grid) {
	n := w.n
	N := n*n
	d2 := f64(w.cell)*f64(w.cell)
	cell_km2 := f32(d2/1e6)

	// Final exact-spill routing (trace = 0) on the post-Holocene elevation surface.
	macro_route(g, trace = 0)
	copy(w.h, g.z)
	copy(w.fill, g.fill)
	copy(w.next, g.next)
	copy(w.sediment, g.sediment)
	for c in 0..<N {
		w.area[c] = g.area[c]/1e6   // km²
		w.glacial[c] = clamp(g.glacial[c]/160.0, 0, 1)
	}

	// Compute ocean coast distance, final directional coastal wave exposure, and preliminary climate sweep.
	macro_compute_inland(g.ocean, w.inland, n, w.cell)
	macro_compute_wave_exp(g.ocean, w.wave_exp, n)
	slice.fill(w.lake, NO_LAKE)
	continent_climate_sweep(w, g.ocean)

	// Preliminary runoff & discharge (m³/s) to evaluate hydrological lake water balances!
	q_local := make([]f32, N)
	q_accum := make([]f32, N)
	defer { delete(q_local); delete(q_accum) }
	for ci in g.order {
		c := int(ci)
		at := macro_km(c%n, c/n, n)
		lat, _ := climate_latitude_km(at.x, at.y)
		temp := continent_sea_mean(lat) - LAPSE*max(w.h[c], 0)
		surf, deep, _ := water_yield(w.rain[c], temp, 0.72)
		q := f32(f64(surf + 0.85*deep)*d2/(1000.0*YEAR_SECONDS))
		q_local[c] = q
		q_accum[c] = q
	}
	#reverse for ci in g.order {
		if r := w.next[ci]; r >= 0 do q_accum[r] += q_accum[ci]
	}

	// Extract connected depressions where fill > h + 1.5 m and check lake viability.
	clear(&w.lakes)
	hollow := make([]bool, N)
	defer delete(hollow)
	for ci in g.order {
		c := int(ci)
		if w.fill[c] - w.h[c] > 1.5 do hollow[c] = true
	}
	visited := make([]bool, N)
	comp := make([dynamic]i32, 0, 2048)
	stack := make([dynamic]i32, 0, 2048)
	defer { delete(visited); delete(comp); delete(stack) }
	for ci in g.order {
		start := int(ci)
		if !hollow[start] || visited[start] do continue
		clear(&comp)
		clear(&stack)
		visited[start] = true
		append(&stack, i32(start))
		sill, max_d, min_h := w.fill[start], f32(0), f32(1e9)
		for len(stack) > 0 {
			c := int(pop(&stack))
			append(&comp, i32(c))
			sill = min(sill, w.fill[c])
			max_d = max(max_d, w.fill[c] - w.h[c])
			min_h = min(min_h, w.h[c])
			x, y := c%n, c/n
			for o in OFFSETS {
				nx, ny := x + o.x, y + o.y
				if nx < 0 || ny < 0 || nx >= n || ny >= n do continue
				nb := ny*n + nx
				if hollow[nb] && !visited[nb] {
					visited[nb] = true
					append(&stack, i32(nb))
				}
			}
		}
		area_km2 := f32(len(comp))*cell_km2
		// Keep genuine continental, rift & glacial finger lakes (>= 2.5 km² and >= 3.0 m deep).
		if area_km2 < 2.5 || max_d < 3.0 {
			for c in comp do w.h[c] = w.fill[c]
			continue
		}
		spill := i32(-1)
		inflow := f32(0)
		sum_e, sum_s := f64(0), f64(0)
		for c in comp {
			at := macro_km(int(c)%n, int(c)/n, n)
			sum_e += f64(at.x)
			sum_s += f64(at.y)
			r := w.next[c]
			if r < 0 || !hollow[r] {
				if spill < 0 || q_accum[c] > q_accum[spill] do spill = c
				inflow += q_accum[c]
			}
		}
		mid_km := [2]f32{f32(sum_e/f64(len(comp))), f32(sum_s/f64(len(comp)))}
		lat, _ := climate_latitude_km(mid_km.x, mid_km.y)
		t_lake := continent_sea_mean(lat) - LAPSE*max(sill, 0)
		pet_mm := clamp(450 + 48*max(t_lake, 0), 300, 1800)
		evap_full := f32(f64(pet_mm)*f64(area_km2)*1e6/(1000.0*YEAR_SECONDS))

		level := sill
		endorheic := false
		rain_sum := f64(0)
		for c in comp do rain_sum += f64(w.rain[c])
		mean_rain := f32(rain_sum/f64(len(comp)))
		if inflow < evap_full*0.75 && mean_rain < 750 {
			endorheic = true
			lo_l, hi_l := min_h + 1.0, sill
			for _ in 0..<18 {
				mid := 0.5*(lo_l + hi_l)
				sub_cells := 0
				for c in comp do if w.h[c] < mid do sub_cells += 1
				ev := f32(f64(pet_mm)*f64(sub_cells)*d2/(1000.0*YEAR_SECONDS))
				if ev > inflow do hi_l = mid
				else do lo_l = mid
			}
			level = lo_l
		}
		wet_cells := 0
		actual_depth := f32(0)
		for c in comp do if w.h[c] < level {
			w.lake[c] = level
			wet_cells += 1
			actual_depth = max(actual_depth, level - w.h[c])
		}
		if wet_cells < 6 || actual_depth < 2.0 {
			for c in comp {
				w.lake[c] = NO_LAKE
				w.h[c] = w.fill[c]
			}
			continue
		}
		if endorheic {
			for c in comp {
				r := w.next[c]
				if r >= 0 && !hollow[r] do w.next[c] = -2
			}
			if spill >= 0 do w.next[spill] = -2
		}
		append(&w.lakes, Continent_Lake{
			id = i32(len(w.lakes) + 1),
			level = level,
			area_km2 = f32(wet_cells)*cell_km2,
			max_depth = actual_depth,
			endorheic = endorheic,
			spill = -1 if endorheic else spill,
			centre_km = mid_km,
		})
	}
	slice.sort_by(w.lakes[:], proc(a, b: Continent_Lake) -> bool { return a.area_km2 > b.area_km2 })

	// Recompute effective catchment area after severing endorheic lake outlets.
	slice.fill(w.area, 0)
	for ci in g.order do w.area[ci] = cell_km2
	#reverse for ci in g.order {
		if r := w.next[ci]; r >= 0 do w.area[r] += w.area[ci]
	}

	// Re-run climate sweep now that genuine lakes exist (adds lake-effect humidity & accurate rain).
	continent_climate_sweep(w, g.ocean)

	// Final climate-coupled continental river discharge `w.flow` (m³/s).
	slice.fill(w.flow, 0)
	for ci in g.order {
		c := int(ci)
		at := macro_km(c%n, c/n, n)
		lat, _ := climate_latitude_km(at.x, at.y)
		temp := continent_sea_mean(lat) - LAPSE*max(w.h[c], 0)
		if w.lake[c] > w.h[c] {
			pet := clamp(450 + 48*max(temp, 0), 300, 1800)
			net_mm := max(w.rain[c] - 0.45*pet, 0)
			w.flow[c] = f32(f64(net_mm)*d2/(1000.0*YEAR_SECONDS))
		} else {
			surf, deep, _ := water_yield(w.rain[c], temp, 0.72)
			w.flow[c] = f32(f64(surf + 0.85*deep)*d2/(1000.0*YEAR_SECONDS))
		}
	}
	#reverse for ci in g.order {
		c := int(ci)
		if r := w.next[c]; r >= 0 do w.flow[r] += w.flow[c]
	}

	// Compute surface slope, aspect insolation & curvature, and classify continuous continental biomes.
	@(static) fin_w: ^Continent_World
	@(static) fin_ocean: []bool
	fin_w, fin_ocean = w, g.ocean
	crew_run(n, proc(id, lo, hi: int) {
		w, ocean := fin_w, fin_ocean
		n, d2 := w.n, 2*w.cell
		for y in lo..<hi do for x in 0..<n {
			c := y*n + x
			x0, x1 := max(x - 1, 0), min(x + 1, n - 1)
			y0, y1 := max(y - 1, 0), min(y + 1, n - 1)
			gx := (w.h[y*n + x1] - w.h[y*n + x0])/d2
			gz := (w.h[y1*n + x] - w.h[y0*n + x])/d2
			sl := math.hypot(gx, gz)
			w.slope[c] = sl
			if ocean[c] {
				w.biome[c] = .Ocean
				continue
			}
			at := macro_km(x, y, n)
			lat, _ := climate_latitude_km(at.x, at.y)
			mean := continent_sea_mean(lat) - LAPSE*max(w.h[c], 0)
			sw := continent_swing(lat, w.inland[c])
			// Aspect insolation: in N hemisphere (lat >= 0), south-facing (gz < 0, since z grows south) is sunny!
			eq_sign := f32(-1) if lat >= 0 else f32(1)
			aspect_sun := clamp((gz*eq_sign)/max(sl, 0.04), -1, 1)
			mean_nb := 0.25*(w.h[y*n + x0] + w.h[y*n + x1] + w.h[y0*n + x] + w.h[y1*n + x])
			curv := clamp((mean_nb - w.h[c])/90.0, -1, 1)
			ev := continent_biome_eval(
				w.h[c], sl, aspect_sun, curv, w.lake[c], w.flow[c], w.sediment[c],
				mean, sw, w.rain[c], w.inland[c], lat, w.wave_exp[c], w.glacial[c],
				w.province[c], f64(at.x)*1000, f64(at.y)*1000, f64(w.cell),
			)
			w.biome[c] = ev.primary
		}
	})

	// Extract major continental river systems (length, mouth, headwaters, catchment area, discharge).
	clear(&w.rivers)
	longest := make([]f32, N)
	head := make([]i32, N)
	defer { delete(longest); delete(head) }
	for c in 0..<N do head[c] = i32(c)
	#reverse for ci in g.order {
		c := int(ci)
		r := w.next[c]
		if r >= 0 {
			dist_km := macro_span(g, c, int(r))/1000.0
			cand := longest[c] + dist_km
			if cand > longest[r] {
				longest[r] = cand
				head[r] = head[c]
			}
		} else if w.area[c] >= 500.0 && w.flow[c] >= 5.0 {
			h_cell := int(head[c])
			append(&w.rivers, Continent_River{
				mouth_cell = i32(c),
				mouth_km = macro_km(c%n, c/n, n),
				head_km = macro_km(h_cell%n, h_cell/n, n),
				area_km2 = w.area[c],
				flow_m3s = w.flow[c],
				length_km = longest[c],
				to_sea = r == -1,
			})
		}
	}
	slice.sort_by(w.rivers[:], proc(a, b: Continent_River) -> bool { return a.flow_m3s > b.flow_m3s })
}

// ---- Disk Cache (build/worlds/continent-<seed>-<hash>.bin) ----------------------------------

CONTINENT_MAGIC :: u32(0x434f4e32)   // "2NOC" (v2: adds wave_exp & glacial arrays before next)

Continent_Header :: struct {
	magic, seed: u32,
	n:           i32,
	cell:        f32,
	lakes, rivers: i32,
}

continent_path :: proc() -> string {
	PLATES_SRC    :: #load_hash("plates.odin", "fnv32a")
	KNOWN_SRC     :: #load_hash("known.odin", "fnv32a")
	CONTINENT_SRC :: #load_hash("continent.odin", "fnv32a")
	ROCK_SRC      :: #load_hash("rock.odin", "fnv32a")
	CLIMATE_SRC   :: #load_hash("climate.odin", "fnv32a")
	wind_key := u32(math.round(world_frame.wind*10)) ~ (u32(math.round((world_frame.latitude + 90)*10)) << 16)
	h := u32(PLATES_SRC)
	h = h*16777619 ~ u32(KNOWN_SRC)
	h = h*16777619 ~ u32(CONTINENT_SRC)
	h = h*16777619 ~ u32(ROCK_SRC)
	h = h*16777619 ~ u32(CLIMATE_SRC)
	h = h*16777619 ~ wind_key ~ u32(CONTINENT_N)
	return fmt.tprintf("%s/worlds/continent-%d-%08x.bin", os.dir(os.args[0]), world_seed, h)
}

continent_save :: proc(path: string) {
	w := &continent_world
	N := w.n*w.n
	hdr := Continent_Header{CONTINENT_MAGIC, w.seed, i32(w.n), w.cell, i32(len(w.lakes)), i32(len(w.rivers))}
	total := size_of(Continent_Header) + 12*N*size_of(f32) + N*size_of(i32) + 2*N + len(w.lakes)*size_of(Continent_Lake) + len(w.rivers)*size_of(Continent_River)
	out := make([dynamic]u8, 0, total)
	defer delete(out)
	append(&out, ..mem.ptr_to_bytes(&hdr))
	for arr in ([12][]f32{w.h, w.fill, w.slope, w.area, w.flow, w.lake, w.sediment, w.rain, w.inland, w.lifted, w.wave_exp, w.glacial}) {
		append(&out, ..mem.slice_to_bytes(arr))
	}
	append(&out, ..mem.slice_to_bytes(w.next))
	append(&out, ..mem.slice_to_bytes(w.biome))
	append(&out, ..mem.slice_to_bytes(w.province))
	append(&out, ..mem.slice_to_bytes(w.lakes[:]))
	append(&out, ..mem.slice_to_bytes(w.rivers[:]))
	_ = os.make_directory(os.dir(path))
	temp := fmt.tprintf("%s.%d", path, os.get_pid())
	if err := os.write_entire_file(temp, out[:]); err == nil {
		_ = os.rename(temp, path)
	} else {
		fmt.eprintln("could not cache continental world in", temp, err)
	}
}

continent_load :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return false
	defer delete(data)
	if len(data) < size_of(Continent_Header) do return false
	hdr := (^Continent_Header)(raw_data(data))^
	if hdr.magic != CONTINENT_MAGIC || hdr.seed != world_seed || int(hdr.n) != CONTINENT_N || hdr.cell != CONTINENT_CELL do return false
	N := int(hdr.n)*int(hdr.n)
	expect := size_of(Continent_Header) + 12*N*size_of(f32) + N*size_of(i32) + 2*N + int(hdr.lakes)*size_of(Continent_Lake) + int(hdr.rivers)*size_of(Continent_River)
	if len(data) != expect do return false

	continent_alloc(CONTINENT_N, CONTINENT_CELL)
	w := &continent_world
	at := size_of(Continent_Header)
	read_slice :: proc(dst: []$T, src: []u8, at: ^int) {
		bytes := len(dst)*size_of(T)
		copy(mem.slice_to_bytes(dst), src[at^:at^ + bytes])
		at^ += bytes
	}
	for arr in ([12][]f32{w.h, w.fill, w.slope, w.area, w.flow, w.lake, w.sediment, w.rain, w.inland, w.lifted, w.wave_exp, w.glacial}) {
		read_slice(arr, data, &at)
	}
	read_slice(w.next, data, &at)
	read_slice(w.biome, data, &at)
	read_slice(w.province, data, &at)
	resize_dynamic_array(&w.lakes, int(hdr.lakes))
	read_slice(w.lakes[:], data, &at)
	resize_dynamic_array(&w.rivers, int(hdr.rivers))
	read_slice(w.rivers[:], data, &at)
	continent_build_blocks(w)
	w.seed = hdr.seed
	w.ready = true
	w.from_cache = true
	return true
}

// Build the 128 x 128 coarse block-max surface elevation grid (<1 ms) for O(1) AABB land rejection.
continent_build_blocks :: proc(w: ^Continent_World) #no_bounds_check {
	n := w.n
	for by in 0..<CONTINENT_BLOCKS do for bx in 0..<CONTINENT_BLOCKS {
		hi := f32(-1e9)
		y0, x0 := by*CONTINENT_BLOCK, bx*CONTINENT_BLOCK
		for y in y0..<y0 + CONTINENT_BLOCK {
			row := y*n
			for x in x0..<x0 + CONTINENT_BLOCK {
				c := row + x
				top := w.h[c]
				if w.lake[c] > top do top = w.lake[c]
				if top > hi do hi = top
			}
		}
		w.block_max_h[by*CONTINENT_BLOCKS + bx] = hi
	}
}

continent_alloc :: proc(n: int, cell: f32) {
	w := &continent_world
	delete(w.h); delete(w.fill); delete(w.slope); delete(w.area); delete(w.flow)
	delete(w.lake); delete(w.sediment); delete(w.rain); delete(w.inland); delete(w.lifted)
	delete(w.wave_exp); delete(w.glacial)
	delete(w.next); delete(w.biome); delete(w.province)
	N := n*n
	w.n, w.cell = n, cell
	w.h, w.fill, w.slope, w.area, w.flow = make([]f32, N), make([]f32, N), make([]f32, N), make([]f32, N), make([]f32, N)
	w.lake, w.sediment, w.rain, w.inland, w.lifted = make([]f32, N), make([]f32, N), make([]f32, N), make([]f32, N), make([]f32, N)
	w.wave_exp, w.glacial = make([]f32, N), make([]f32, N)
	w.next, w.biome, w.province = make([]i32, N), make([]Biome_Kind, N), make([]Province_Kind, N)
}

// ---- Main Entry: Form or Load the Whole 1,000 km Continental World --------------------------

continent_form :: proc() {
	world_rocks_init()
	if continent_world.ready && continent_world.seed == world_seed do return
	started := time.now()
	path := continent_path()
	if continent_load(path) {
		continent_world.took = time.duration_seconds(time.since(started))
		return
	}

	crew_init()
	defer crew_end()

	continent_alloc(CONTINENT_N, CONTINENT_CELL)
	w := &continent_world
	w.seed = world_seed

	// Stage 1: 512 x 512 (2,048 m cells) — master continental watersheds, fault-block cordilleras & subsiding rift basins (~572 kyr).
	g := macro_grid_make(512)
	macro_init_stage0(g)
	macro_mark_ocean(g)
	macro_compute_wave_exp(g.ocean, g.wave_exp, g.n)
	for step in 0..<22 {
		macro_route(g, trace = 0.00015)
		macro_erode(g, 26_000, deposit = step >= 7, keep_lakes = step >= 4)
		if step == 3 || step == 12 do macro_mark_lakes(g, min_depth = 6.0, min_km2 = 5.0)
		if step%4 == 0 do macro_creep(g, 0.032)
	}
	macro_mark_lakes(g, min_depth = 6.0, min_km2 = 4.5)

	// Stage 2: 1024 x 1024 (1,024 m cells) — sinuous dendritic valleys, piedmont plains & early glaciation (~360 kyr).
	g = macro_refine(g)
	macro_mark_lakes(g, min_depth = 5.0, min_km2 = 3.0)
	macro_compute_wave_exp(g.ocean, g.wave_exp, g.n)
	for step in 0..<20 {
		macro_route(g, trace = 0.00009)
		macro_erode(g, 18_000, deposit = true, keep_lakes = true)
		if step%4 == 0 do macro_creep(g, 0.022)
		if step == 10 || step == 18 do macro_coast_retreat(g, 0.85)
	}
	macro_alluvial_grade(g, 2)
	macro_glaciate(g, 3)
	macro_mark_lakes(g, min_depth = 4.5, min_km2 = 2.5)

	// Stage 3: 2048 x 2048 (512 m cells) — knife-sharp alpine divides, canyons, braided floodplains, LGM glacial troughs & fjords (~105 kyr).
	g = macro_refine(g, w.province)
	macro_mark_lakes(g, min_depth = 3.8, min_km2 = 2.0)
	macro_compute_wave_exp(g.ocean, g.wave_exp, g.n)
	for step in 0..<7 {
		macro_route(g, trace = 0.00006)
		macro_erode(g, 33_000, deposit = true, keep_lakes = true)
		if step == 2 || step == 6 do macro_creep(g, 0.018)
		if step == 3 || step == 6 do macro_coast_retreat(g, 0.90)
	}
	macro_glaciate(g, 2)
	// Protect newly carved glacial finger lakes & moraine-dammed basins before Holocene sea-level rise!
	macro_mark_lakes(g, min_depth = 3.2, min_km2 = 1.8)

	// Gentle Holocene sea-level rise: drowns deep glacial fjords & estuaries without submerging flat coastal plains!
	for c in 0..<g.n*g.n {
		gl_drown := smoothstep(25, 110, g.glacial[c])
		local_rise := PRE_SEA_RISE*clamp(max(1 - g.uplift[c]*320, gl_drown), 0.30, 1.0)
		// Only deeply glaciated alpine coastal troughs drown extra into selective dramatic fjords.
		if gl_drown > 0.40 && g.z[c] < 95.0 do local_rise += 26.0*gl_drown
		g.z[c] -= local_rise
	}
	// Post-glacial river re-grading, braided floodplain planation & Galloway delta build at present sea level.
	macro_route(g, trace = 0.00005)
	macro_erode(g, 12_000, deposit = true, keep_lakes = true)
	macro_alluvial_grade(g, 2)

	macro_finalize_hydrology_and_biomes(w, g)
	macro_grid_free(g)
	continent_build_blocks(w)

	w.ready = true
	w.from_cache = false
	w.took = time.duration_seconds(time.since(started))
	continent_save(path)
}

// ---- Thread-Safe Read-Only Query API (Milestones 2 & 3) -------------------------------------

// Smooth monotone cubic interpolation (Steffen 1990) on a 2048 x 2048 continent array at km (e, s).
continent_cubic :: proc(v: []f32, e, s: f32) -> f32 {
	n := continent_world.n
	step_km := f32(CONTINENT_SIDE/1000.0)/f32(n)
	half_km := f32(CONTINENT_SIDE/2000.0)
	u, w := (e + half_km)/step_km - 0.5, (s + half_km)/step_km - 0.5
	fu, fw := math.floor(u), math.floor(w)
	iu, iw := int(fu), int(fw)
	curve :: #force_inline proc(p: [4]f32, t: f32) -> f32 {
		slope :: #force_inline proc(a, b: f32) -> f32 {
			if a*b <= 0 do return 0
			return math.sign(a)*min(abs(a), abs(b), 0.25*abs(a + b))*2
		}
		s0, s1, s2 := p[1] - p[0], p[2] - p[1], p[3] - p[2]
		m1, m2 := slope(s0, s1), slope(s1, s2)
		return p[1] + t*(m1 + t*(3*s1 - 2*m1 - m2 + t*(m1 + m2 - 2*s1)))
	}
	rows: [4]f32
	for j in 0..<4 {
		row := clamp(iw + j - 1, 0, n - 1)*n
		p: [4]f32
		for i in 0..<4 do p[i] = v[row + clamp(iu + i - 1, 0, n - 1)]
		rows[j] = curve(p, u - fu)
	}
	return curve(rows, w - fw)
}

continent_bilerp :: #force_inline proc(v: []f32, e, s: f32) -> f32 {
	n := continent_world.n
	step_km := f32(CONTINENT_SIDE/1000.0)/f32(n)
	half_km := f32(CONTINENT_SIDE/2000.0)
	u := clamp((e + half_km)/step_km - 0.5, 0, f32(n - 1))
	w := clamp((s + half_km)/step_km - 0.5, 0, f32(n - 1))
	i, j := min(int(u), n - 2), min(int(w), n - 2)
	fx, fy := u - f32(i), w - f32(j)
	k := j*n + i
	return math.lerp(math.lerp(v[k], v[k + 1], fx), math.lerp(v[k + n], v[k + n + 1], fx), fy)
}

// Fast O(1) read-only upper bound on terrain/lake elevation inside game-metre AABB (x0, z0)..(x1, z1).
// Used by Milestone 2 (`open_sea` / `afar.odin`) to reject open-ocean chunks without scanning 2048².
continent_max_h :: proc(x0, z0, x1, z1: f64) -> f32 {
	w := &continent_world
	if !w.ready || !(x0 == x0 && z0 == z0 && x1 == x1 && z1 == z1) do return -4500
	a, b := known_point(x0, z0), known_point(x1, z1)
	if !(a.x == a.x && a.y == a.y && b.x == b.x && b.y == b.y) do return -4500
	half_km := f32(CONTINENT_SIDE/2000.0)
	pad_km := f32(CONTINENT_CELL/1000.0)
	e_lo, e_hi := min(a.x, b.x) - pad_km, max(a.x, b.x) + pad_km
	s_lo, s_hi := min(a.y, b.y) - pad_km, max(a.y, b.y) + pad_km
	if e_hi < -half_km || e_lo > half_km || s_hi < -half_km || s_lo > half_km do return -4500
	block_km := f32(CONTINENT_SIDE/1000.0)/f32(CONTINENT_BLOCKS)
	bx0 := clamp(int(math.floor((e_lo + half_km)/block_km)), 0, CONTINENT_BLOCKS - 1)
	bx1 := clamp(int(math.floor((e_hi + half_km)/block_km)), 0, CONTINENT_BLOCKS - 1)
	by0 := clamp(int(math.floor((s_lo + half_km)/block_km)), 0, CONTINENT_BLOCKS - 1)
	by1 := clamp(int(math.floor((s_hi + half_km)/block_km)), 0, CONTINENT_BLOCKS - 1)
	hi := f32(-1e9)
	#no_bounds_check for by in by0..=by1 {
		row := by*CONTINENT_BLOCKS
		for bx in bx0..=bx1 {
			if v := w.block_max_h[row + bx]; v > hi do hi = v
		}
	}
	return hi
}

// Fast O(1) read-only check whether game-metre AABB (x0, z0)..(x1, z1) can contain land or lakes
// (above `-margin` metres). Thread-safe once continent_form() completes.
continent_has_land :: proc(x0, z0, x1, z1: f64, margin: f32 = 0) -> bool {
	return continent_max_h(x0, z0, x1, z1) > -margin
}

// Fast smooth elevation query at game world metres (wx, wz). Thread-safe once continent_form() completes.
continent_height_at :: proc(wx, wz: f64) -> f32 {
	if !continent_world.ready do return SEA_BED
	at := known_point(wx, wz)
	half_km := f32(CONTINENT_SIDE/2000.0)
	if !(abs(at.x) < half_km && abs(at.y) < half_km) do return -4000
	return continent_cubic(continent_world.h, at.x, at.y)
}

// Full thread-safe continental query at known-world km coordinates (e, s).
continent_ground_km :: proc(e, s: f32) -> (out: Continent_Sample) {
	w := &continent_world
	half_km := f32(CONTINENT_SIDE/2000.0)
	if !w.ready || !(abs(e) < half_km && abs(s) < half_km) {
		lat, _ := climate_latitude_km(e, s)
		return {h = -4500, lake_level = NO_LAKE, rain = continent_sea_rain(lat), temp = continent_sea_mean(lat), swing = sea_swing(lat, 500), inland = -500, biome = .Ocean, province = .Ocean_Floor}
	}
	step_km := f32(CONTINENT_SIDE/1000.0)/f32(w.n)
	ix := clamp(int((e + half_km)/step_km), 0, w.n - 1)
	iy := clamp(int((s + half_km)/step_km), 0, w.n - 1)
	c := iy*w.n + ix

	out.h = continent_cubic(w.h, e, s)
	out.slope = continent_bilerp(w.slope, e, s)
	out.sediment = continent_bilerp(w.sediment, e, s)
	out.rain = continent_bilerp(w.rain, e, s)
	out.inland = continent_bilerp(w.inland, e, s)
	out.lifted = continent_bilerp(w.lifted, e, s)
	out.wave_exp = continent_bilerp(w.wave_exp, e, s)
	out.glacial = continent_bilerp(w.glacial, e, s)
	// Fast O(1) ridge-envelope valley incision depth (~3 km cross sample, zero extra RAM).
	n := w.n
	env := out.h
	for o in ([4][2]int{{-6, 0}, {6, 0}, {0, -6}, {0, 6}}) {
		nx, ny := clamp(ix + o.x, 0, n - 1), clamp(iy + o.y, 0, n - 1)
		env = max(env, w.h[ny*n + nx])
	}
	out.valley_depth = max(env - out.h, 0)
	out.lake_level = w.lake[c]
	out.drainage = w.area[c]
	out.river_flow = w.flow[c]
	out.river_width = continent_river_width(out.river_flow) if out.drainage >= 12.0 && out.h > 0 && out.lake_level <= out.h else 0
	lat, _ := climate_latitude_km(e, s)
	out.temp = continent_sea_mean(lat) - LAPSE*max(out.h, 0)
	out.swing = continent_swing(lat, out.inland)
	out.province = w.province[c]
	x0, x1 := max(ix - 1, 0), min(ix + 1, n - 1)
	y0, y1 := max(iy - 1, 0), min(iy + 1, n - 1)
	gz := (w.h[y1*n + ix] - w.h[y0*n + ix])/(2*w.cell)
	eq_sign := f32(-1) if lat >= 0 else f32(1)
	aspect_sun := clamp((gz*eq_sign)/max(out.slope, 0.04), -1, 1)
	mean_nb := 0.25*(w.h[iy*n + x0] + w.h[iy*n + x1] + w.h[y0*n + ix] + w.h[y1*n + ix])
	curv := clamp((mean_nb - w.h[c])/90.0, -1, 1)
	ev := continent_biome_eval(
		out.h, out.slope, aspect_sun, curv, out.lake_level, out.river_flow, out.sediment,
		out.temp, out.swing, out.rain, out.inland, lat, out.wave_exp, out.glacial,
		out.province, f64(e)*1000, f64(s)*1000, f64(w.cell),
	)
	out.biome = ev.primary
	return
}

// Primary thread-safe read-only query at game world metres (wx, wz) for Milestones 2 & 3.
continent_ground :: proc(wx, wz: f64) -> Continent_Sample {
	at := known_point(wx, wz)
	return continent_ground_km(at.x, at.y)
}

// ---- Diagnostics & Rich 2048 x 2048 Continental Map Renderer --------------------------------

continent_info :: proc() {
	w := &continent_world
	if !w.ready do return
	n := w.n
	N := n*n
	cell_km2 := f64(w.cell)*f64(w.cell)/1e6

	land_cells := 0
	top_c, top_h := 0, f32(-1e9)
	elevs := make([dynamic]f32, 0, N/2)
	rains_all := make([dynamic]f32, 0, N/2)
	windward := make([dynamic]f32, 0, N/8)
	leeward := make([dynamic]f32, 0, N/8)
	defer { delete(elevs); delete(rains_all); delete(windward); delete(leeward) }
	biomes: [Biome_Kind]int
	provs: [Province_Kind]int
	t_min, t_max := f32(1e9), f32(-1e9)
	r_min, r_max, r_sum := f32(1e9), f32(0), f64(0)

	bearing := math.to_radians(f32(world_frame.wind))
	wind_from := [2]f32{math.sin(bearing), -math.cos(bearing)}

	for c in 0..<N {
		biomes[w.biome[c]] += 1
		if w.h[c] <= 0 && w.lake[c] <= NO_LAKE*0.5 do continue
		land_cells += 1
		provs[w.province[c]] += 1
		h := w.h[c]
		if h > top_h do top_h, top_c = h, c
		if c%4 == 0 {
			append(&elevs, h)
			append(&rains_all, w.rain[c])
		}
		at := macro_km(c%n, c/n, n)
		lat, _ := climate_latitude_km(at.x, at.y)
		t := continent_sea_mean(lat) - LAPSE*max(h, 0)
		t_min, t_max = min(t_min, t), max(t_max, t)
		r_min, r_max, r_sum = min(r_min, w.rain[c]), max(r_max, w.rain[c]), r_sum + f64(w.rain[c])
		// Compare windward vs leeward flanks of ranges (elevation 200-1500 m).
		if c%4 == 0 && h > 150 && h < 1800 {
			x, y := c%n, c/n
			ux, uy := clamp(x + int(math.round(wind_from.x*6)), 0, n - 1), clamp(y + int(math.round(wind_from.y*6)), 0, n - 1)
			dh := h - w.h[uy*n + ux]
			if dh > 120 do append(&windward, w.rain[c])
			else if dh < -120 do append(&leeward, w.rain[c])
		}
	}
	slice.sort(elevs[:])
	slice.sort(rains_all[:])
	slice.sort(windward[:])
	slice.sort(leeward[:])
	med :: proc(s: []f32) -> f32 { return s[len(s)/2] if len(s) > 0 else 0 }
	pct :: proc(s: []f32, p: int) -> f32 { return s[clamp(len(s)*p/100, 0, max(len(s) - 1, 0))] if len(s) > 0 else 0 }

	land_km2 := f64(land_cells)*cell_km2
	total_km2 := f64(N)*cell_km2
	top_km := macro_km(top_c%n, top_c/n, n)
	fmt.printfln("continent macro world (seed %d): %dx%d at %.0f m cells (%.0f km across), %s in %.2f s",
		w.seed, n, n, w.cell, CONTINENT_SIDE/1000.0, "loaded from cache" if w.from_cache else "formed", w.took)
	fmt.printfln("  land: %.0f km² (%.1f%% of %.0f km²); peak %.0f m at (%.0f, %.0f km); elevation median %.0f m, p90 %.0f m, p99 %.0f m",
		land_km2, 100*land_km2/total_km2, total_km2, top_h, top_km.x, top_km.y, med(elevs[:]), pct(elevs[:], 90), pct(elevs[:], 99))

	// Lakes summary.
	lake_area := f32(0)
	endo_count := 0
	for l in w.lakes {
		lake_area += l.area_km2
		if l.endorheic do endo_count += 1
	}
	fmt.printfln("  lakes: %d (%d exorheic, %d endorheic), total %.0f km²", len(w.lakes), len(w.lakes) - endo_count, endo_count, lake_area)
	for l, i in w.lakes[:min(len(w.lakes), 5)] {
		fmt.printfln("    lake %d: %.0f km², level %.0f m, max depth %.0f m at (%.0f, %.0f km)%s",
			i + 1, l.area_km2, l.level, l.max_depth, l.centre_km.x, l.centre_km.y, " [endorheic]" if l.endorheic else "")
	}

	// Major rivers summary.
	fmt.printfln("  major rivers (>=500 km² & >=5 m³/s): %d systems", len(w.rivers))
	for rv, i in w.rivers[:min(len(w.rivers), 8)] {
		fmt.printfln("    river %d: %.0f km long, basin %.0f km², discharge %.0f m³/s (width ~%.0f m), (%+.0f,%+.0f)->(%+.0f,%+.0f km)%s",
			i + 1, rv.length_km, rv.area_km2, rv.flow_m3s, continent_river_width(rv.flow_m3s),
			rv.head_km.x, rv.head_km.y, rv.mouth_km.x, rv.mouth_km.y, "" if rv.to_sea else " [edge/inland]")
	}

	// Climate & rain-shadow summary.
	fmt.printfln("  climate: temp %.1f to %.1f °C; rain %.0f to %.0f mm/yr (mean %.0f, p10 %.0f, p90 %.0f); wind from %.0f°; windward slopes median %.0f mm/yr vs leeward rain shadow %.0f mm/yr (%.2fx)",
		t_min, t_max, r_min, r_max, r_sum/f64(max(land_cells, 1)), pct(rains_all[:], 10), pct(rains_all[:], 90),
		world_frame.wind, med(windward[:]), med(leeward[:]), med(windward[:])/max(med(leeward[:]), 1))

	fmt.print("  biomes (land):")
	for b, bk in biomes do if bk != .Ocean && b > 0 {
		fmt.printf(" %s %.1f%%;", BIOMES[bk].name, 100*f32(b)/f32(max(land_cells, 1)))
	}
	fmt.println()
	fmt.print("  provinces (land):")
	for p, pk in provs do if p > 0 {
		fmt.printf(" %s %.1f%%;", PROVINCES[pk].name, 100*f32(p)/f32(max(land_cells, 1)))
	}
	fmt.println()
}

// Render a 2048 x 2048 PNG of the formed 1,000 km continent.
// Supported overlays: "" / "all" (default naturalistic biomes+relief+rivers+lakes),
// "relief", "rivers", "rain", "climate" / "biomes", "rock", "lakes".
continent_map :: proc(path, overlay: string) {
	w := &continent_world
	if !w.ready do return
	mode := overlay
	if mode == "" do mode = "all"
	if mode == "climate" do mode = "biomes"
	valid := mode == "all" || mode == "relief" || mode == "rivers" || mode == "rain" || mode == "biomes" || mode == "rock" || mode == "lakes"
	if !valid {
		fmt.eprintfln("unknown --continent overlay %q; use: all, relief, rivers, rain, biomes, climate, rock, lakes", overlay)
		return
	}

	n := w.n
	pixels := make([]u8, n*n*4)
	defer delete(pixels)

	// Precompute river visual mask (so large continental rivers read cleanly as multi-pixel ribbons).
	river_vis := make([]f32, n*n)
	defer delete(river_vis)
	q_min := f32(10) if mode == "rivers" else f32(14)
	for c in 0..<n*n {
		if w.h[c] <= 0 || w.lake[c] > w.h[c] do continue
		q := w.flow[c]
		if q < q_min do continue
		// Strength 0..1 from headwater tributaries up to giant continental trunk rivers (>2,000 m³/s).
		strength := clamp(math.log10(q/8.0)/2.6, 0.16, 1.0)
		// Widen major trunk rivers slightly (1..2 px) on the 512 m/px map.
		rad := 2 if q > 900 else 1 if q > 180 else 0
		if mode == "rivers" && q > 55 do rad = max(rad, 1)
		x, y := c%n, c/n
		if rad == 0 {
			river_vis[c] = max(river_vis[c], strength)
		} else {
			for dy in -rad..=rad do for dx in -rad..=rad {
				nx, ny := x + dx, y + dy
				if nx < 0 || ny < 0 || nx >= n || ny >= n do continue
				d := math.hypot(f32(dx), f32(dy))
				if d <= f32(rad) + 0.35 {
					s := strength*(1 - 0.35*d/f32(rad + 1))
					river_vis[ny*n + nx] = max(river_vis[ny*n + nx], s)
				}
			}
		}
	}

	// Render every pixel in parallel.
	crew_init()
	defer crew_end()
	Map_Ctx :: struct { w: ^Continent_World, pixels: []u8, river_vis: []f32, mode: string }
	@(static) mctx: Map_Ctx
	mctx = {w, pixels, river_vis, mode}
	crew_run(n, proc(id, lo, hi: int) {
		w, pixels, rvis, mode := mctx.w, mctx.pixels, mctx.river_vis, mctx.mode
		n := w.n
		// NW directional hillshade light vector.
		sun := linalg.normalize([3]f32{-0.65, 0.58, -0.49})
		for y in lo..<hi do for x in 0..<n {
			c := y*n + x
			h := w.h[c]
			x0, x1 := max(x - 1, 0), min(x + 1, n - 1)
			y0, y1 := max(y - 1, 0), min(y + 1, n - 1)
			// Vertical exaggeration 2.4x makes 512 m/px mountain chains and river canyons pop crisply.
			exag := f32(2.4)/(2*w.cell)
			gx := (w.h[y*n + x1] - w.h[y*n + x0])*exag
			gz := (w.h[y1*n + x] - w.h[y0*n + x])*exag
			norm := linalg.normalize([3]f32{-gx, 1, -gz})
			shade := clamp(0.42 + 0.85*max(linalg.dot(norm, sun), 0), 0.25, 1.28)
			// Subtle ambient valley darkening for crisp ridge-and-valley relief readability.
			mean_nb := 0.25*(w.h[y*n + x0] + w.h[y*n + x1] + w.h[y0*n + x] + w.h[y1*n + x])
			shade *= clamp(1 + (h - mean_nb)/320, 0.82, 1.14)

			col: [3]f32
			is_lake := w.lake[c] > h && w.lake[c] > NO_LAKE*0.5
			if h <= 0 && !is_lake {
				// Rich ocean bathymetry: turquoise shallow shelf (0..-200 m) -> continental slope -> abyssal trench.
				depth := -h
				shelf := linalg.lerp([3]f32{0.34, 0.64, 0.76}, [3]f32{0.15, 0.38, 0.58}, clamp(depth/220.0, 0, 1))
				deep := linalg.lerp([3]f32{0.15, 0.38, 0.58}, [3]f32{0.03, 0.09, 0.24}, clamp(math.ln(max(depth, 200)/200)/math.ln(f32(35)), 0, 1))
				col = shelf if depth < 220 else deep
				// Subtle bathymetric shading on continental slopes & trenches.
				col *= clamp(0.85 + 0.28*(shade - 0.75), 0.7, 1.15)
				if mode == "rock" {
					// Clean oceanic bathymetry with subtle light continental shelf tint (no underwater vent polka dots).
					col = linalg.lerp(col, [3]f32{0.18, 0.25, 0.34}, 0.35)
				} else if mode == "rain" {
					col *= 0.65
				}
			} else if is_lake {
				depth := w.lake[c] - h
				col = linalg.lerp([3]f32{0.16, 0.52, 0.82}, [3]f32{0.06, 0.22, 0.52}, clamp(depth/120.0, 0, 1))
				if mode == "lakes" do col = linalg.lerp([3]f32{0.10, 0.72, 0.98}, [3]f32{0.04, 0.32, 0.82}, clamp(depth/120.0, 0, 1))
			} else {
				switch mode {
				case "all":
					// True-color Earth-from-orbit satellite rendering driven continuously by
					// continent_biome_eval (deep muted pine/olive forests, warm ochre-gold tussock
					// grasslands & steppes, sage scrub, red-rock badlands, pale sand deserts,
					// exposed crag bedrock on steep slopes, alpine glaciers & snow, bronze deltas).
					at := macro_km(x, y, n)
					lat, _ := climate_latitude_km(at.x, at.y)
					t_here := continent_sea_mean(lat) - LAPSE*h
					sw_here := continent_swing(lat, w.inland[c])
					sl := w.slope[c]
					raw_gz := (w.h[y1*n + x] - w.h[y0*n + x])/(2*w.cell)
					eq_sign := f32(-1) if lat >= 0 else f32(1)
					aspect_sun := clamp((raw_gz*eq_sign)/max(sl, 0.04), -1, 1)
					curv := clamp((mean_nb - h)/90.0, -1, 1)
					ev := continent_biome_eval(
						h, sl, aspect_sun, curv, w.lake[c], w.flow[c], w.sediment[c],
						t_here, sw_here, w.rain[c], w.inland[c], lat, w.wave_exp[c], w.glacial[c],
						w.province[c], f64(at.x)*1000, f64(at.y)*1000, f64(w.cell),
					)
					veg := linalg.lerp(BIOMES[ev.primary].natural, BIOMES[ev.secondary].natural, ev.blend)
					// Subtle warm-dry vs cool-moist satellite albedo modulation by aspect & macro texture.
					tone_n := fbm(f64(at.x)*1000, f64(at.y)*1000, 14_000, 512, 2, world_seed + 7250)
					veg *= clamp(1.0 + 0.10*tone_n, 0.85, 1.15)
					veg = linalg.lerp(veg, veg*[3]f32{1.06, 1.01, 0.92}, clamp(aspect_sun*0.35, 0, 0.35))
					// Riparian dark-green ribbon boost along major rivers crossing arid/steppe interiors.
					if ev.riparian > 0.15 && ev.aridity < 0.95 && ev.warmth > 38 {
						veg = linalg.lerp(veg, [3]f32{0.19, 0.30, 0.15}, 0.58*ev.riparian)
					}
					// Exposed bedrock on genuinely steep alpine crags, canyon cliffs & wave-cut coastal headlands.
					rock_col := PROVINCES[w.province[c]].colour*0.58
					steep := smoothstep(0.32, 0.65, sl)*smoothstep(550, 1600, h)
					cliff_coast := smoothstep(0.22, 0.45, sl)*smoothstep(2.5, 0.4, w.inland[c])*smoothstep(0.25, 0.65, w.wave_exp[c])
					col = linalg.lerp(veg, rock_col, clamp(0.75*max(steep, cliff_coast), 0, 0.85))
					// Permanent snow & glacier cover clinging to cold heights and shaded glacial cirques.
					if ev.snow_frac > 0.05 {
						snow_c := [3]f32{0.78, 0.86, 0.94} if (w.glacial[c] > 0.35 && t_here > -3.0) else [3]f32{0.92, 0.94, 0.97}
						col = linalg.lerp(col, snow_c, ev.snow_frac)
					}
					col *= clamp(0.55 + 0.65*(shade - 0.30), 0.32, 1.24)
					if rv := rvis[c]; rv > 0 {
						rcol := linalg.lerp([3]f32{0.14, 0.36, 0.58}, [3]f32{0.07, 0.22, 0.46}, rv)
						col = linalg.lerp(col, rcol, clamp(0.42 + 0.52*rv, 0, 0.94))
					}
				case "relief":
					// Classic hypsometric relief (0..4500 m).
					t := clamp(h/4200.0, 0, 1)
					c0 := linalg.lerp([3]f32{0.28, 0.54, 0.26}, [3]f32{0.66, 0.60, 0.36}, clamp(t*4.0, 0, 1))
					c1 := linalg.lerp(c0, [3]f32{0.54, 0.38, 0.26}, clamp((t - 0.22)*2.6, 0, 1))
					col = linalg.lerp(c1, [3]f32{0.94, 0.94, 0.96}, clamp((t - 0.62)*3.0, 0, 1))*shade
					if rv := rvis[c]; rv > 0 {
						col = linalg.lerp(col, [3]f32{0.08, 0.30, 0.68}, clamp(0.4 + 0.6*rv, 0, 0.95))
					}
				case "rivers":
					// Clean light topographic canvas emphasizing watersheds, rivers, alluvial plains and lakes.
					plain := smoothstep(4, 30, w.sediment[c])
					base := linalg.lerp([3]f32{0.82, 0.80, 0.74}, [3]f32{0.72, 0.80, 0.62}, plain)
					col = base*clamp(0.55 + 0.55*shade, 0.35, 1.15)
					if rv := rvis[c]; rv > 0 {
						rcol := linalg.lerp([3]f32{0.18, 0.56, 0.92}, [3]f32{0.04, 0.16, 0.62}, rv)
						col = linalg.lerp(col, rcol, clamp(0.55 + 0.45*rv, 0, 1))
					}
				case "rain":
					// Precipitation ramp: arid desert ochre (<300) -> golden steppe (700) -> green (1500) -> teal (2800) -> deep indigo (>4500).
					r := w.rain[c]
					if r < 700 {
						col = linalg.lerp([3]f32{0.84, 0.62, 0.26}, [3]f32{0.86, 0.84, 0.44}, clamp((r - 200)/500, 0, 1))
					} else if r < 1600 {
						col = linalg.lerp([3]f32{0.86, 0.84, 0.44}, [3]f32{0.26, 0.68, 0.42}, clamp((r - 700)/900, 0, 1))
					} else if r < 3000 {
						col = linalg.lerp([3]f32{0.26, 0.68, 0.42}, [3]f32{0.08, 0.42, 0.68}, clamp((r - 1600)/1400, 0, 1))
					} else {
						col = linalg.lerp([3]f32{0.08, 0.42, 0.68}, [3]f32{0.10, 0.12, 0.46}, clamp((r - 3000)/2200, 0, 1))
					}
					col *= clamp(0.58 + 0.48*shade, 0.4, 1.18)
				case "biomes":
					col = BIOMES[w.biome[c]].colour*clamp(0.52 + 0.54*shade, 0.35, 1.2)
					if rv := rvis[c]; rv > 0.25 do col = linalg.lerp(col, [3]f32{0.08, 0.30, 0.66}, 0.8*rv)
				case "rock":
					col = PROVINCES[w.province[c]].colour*clamp(0.48 + 0.60*shade, 0.32, 1.22)
					if rv := rvis[c]; rv > 0.35 do col = linalg.lerp(col, [3]f32{0.10, 0.24, 0.48}, 0.55*rv)
				case "lakes":
					plain := smoothstep(6, 35, w.sediment[c])
					col = linalg.lerp([3]f32{0.58, 0.56, 0.50}, [3]f32{0.78, 0.72, 0.44}, plain)*clamp(0.5 + 0.55*shade, 0.35, 1.15)
					if rv := rvis[c]; rv > 0 do col = linalg.lerp(col, [3]f32{0.12, 0.46, 0.86}, clamp(0.4 + 0.6*rv, 0, 0.95))
				}
			}

			// Thin crisp coastline contour line (land beside ocean) for instant geographic legibility.
			if h > 0 && !is_lake {
				if w.h[y*n + x0] <= 0 || w.h[y*n + x1] <= 0 || w.h[y0*n + x] <= 0 || w.h[y1*n + x] <= 0 {
					col *= 0.68
				}
			}

			off := c*4
			pixels[off + 0] = u8(clamp(col.r, 0, 1)*255)
			pixels[off + 1] = u8(clamp(col.g, 0, 1)*255)
			pixels[off + 2] = u8(clamp(col.b, 0, 1)*255)
			pixels[off + 3] = 255
		}
	})

	// Draw white 200 km start-archipelago reference box on default & relief maps for scale comparison with --known.
	if mode == "all" || mode == "relief" {
		step_km := f32(CONTINENT_SIDE/1000.0)/f32(n)
		half_km := f32(CONTINENT_SIDE/2000.0)
		bx0 := int((world_frame.start.x - NEAR_SIDE/2000 + half_km)/step_km)
		bx1 := int((world_frame.start.x + NEAR_SIDE/2000 + half_km)/step_km)
		by0 := int((world_frame.start.y - NEAR_SIDE/2000 + half_km)/step_km)
		by1 := int((world_frame.start.y + NEAR_SIDE/2000 + half_km)/step_km)
		plot :: proc(px: []u8, n, x, y: int, ink: [3]u8) {
			if x < 0 || y < 0 || x >= n || y >= n do return
			for k in 0..<3 do px[(y*n + x)*4 + k] = ink[k]
		}
		for x in bx0..=bx1 {
			if x%4 < 2 { plot(pixels, n, x, by0, {245, 245, 245}); plot(pixels, n, x, by1, {245, 245, 245}) }
		}
		for y in by0..=by1 {
			if y%4 < 2 { plot(pixels, n, bx0, y, {245, 245, 245}); plot(pixels, n, bx1, y, {245, 245, 245}) }
		}
	}

	// Title banner, wind direction arrow, 100 km scale bar, and overlay legend.
	title := fmt.tprintf("SEED %d: CONTINENT MACRO WORLD, 1049 KM AT 512 M CELLS, OVERLAY: %s. WIND FROM %.0f DEG. NORTH UP",
		w.seed, strings.to_upper(mode, context.temp_allocator), world_frame.wind)
	write(pixels, n, 24, 24, title, 3, {255, 255, 255})

	// 100 km scale bar at bottom-left.
	bar_px := int(100_000.0/f64(w.cell))
	for y in n - 48..<n - 38 do for x in 24..<24 + bar_px do for k in 0..<3 do pixels[(y*n + x)*4 + k] = 255
	write(pixels, n, 24, n - 72, "100 KM", 3, {255, 255, 255})

	// Wind arrow at top-right showing prevailing moisture flow direction.
	{
		bearing := math.to_radians(f32(world_frame.wind))
		to := [2]f32{-math.sin(bearing), math.cos(bearing)}
		cx, cy := n - 90, 90
		for t in -36..=36 {
			px, py := cx + int(to.x*f32(t)), cy + int(to.y*f32(t))
			for dy in -2..=2 do for dx in -2..=2 {
				qx, qy := px + dx, py + dy
				if qx >= 0 && qy >= 0 && qx < n && qy < n do for k in 0..<3 do pixels[(qy*n + qx)*4 + k] = 255
			}
		}
		// Arrowhead.
		tip := [2]f32{f32(cx) + to.x*36, f32(cy) + to.y*36}
		side := [2]f32{-to.y, to.x}
		for s in ([2]f32{-1, 1}) do for t in 0..=18 {
			p := tip - to*f32(t) + side*(s*f32(t)*0.55)
			for dy in -2..=2 do for dx in -2..=2 {
				qx, qy := int(p.x) + dx, int(p.y) + dy
				if qx >= 0 && qy >= 0 && qx < n && qy < n do for k in 0..<3 do pixels[(qy*n + qx)*4 + k] = 255
			}
		}
		write(pixels, n, n - 140, 140, "WIND", 3, {255, 255, 255})
	}

	// Overlay-specific legend.
	if mode == "biomes" {
		y0 := 64
		for b, bk in BIOMES {
			if bk == .Ocean do continue
			ink := [3]u8{u8(b.colour.r*255), u8(b.colour.g*255), u8(b.colour.b*255)}
			for dy in 0..<16 do for dx in 0..<24 do for k in 0..<3 do pixels[((y0 + dy)*n + 24 + dx)*4 + k] = ink[k]
			write(pixels, n, 56, y0 + 1, strings.to_upper(b.name, context.temp_allocator), 2, {255, 255, 255})
			y0 += 22
		}
	} else if mode == "rock" {
		y0 := 64
		for p, pk in PROVINCES {
			if pk == .Ocean_Floor do continue
			ink := [3]u8{u8(p.colour.r*255), u8(p.colour.g*255), u8(p.colour.b*255)}
			for dy in 0..<16 do for dx in 0..<24 do for k in 0..<3 do pixels[((y0 + dy)*n + 24 + dx)*4 + k] = ink[k]
			write(pixels, n, 56, y0 + 1, strings.to_upper(p.name, context.temp_allocator), 2, {255, 255, 255})
			y0 += 22
		}
	} else if mode == "rain" {
		// Horizontal precipitation ramp bar at bottom-right.
		x0, y0 := n - 420, n - 54
		for py in y0..<y0 + 18 do for px in 0..<384 {
			r := 200.0 + f32(px)/384.0*4800.0
			col: [3]f32
			if r < 700 do col = linalg.lerp([3]f32{0.84, 0.62, 0.26}, [3]f32{0.86, 0.84, 0.44}, clamp((r - 200)/500, 0, 1))
			else if r < 1600 do col = linalg.lerp([3]f32{0.86, 0.84, 0.44}, [3]f32{0.26, 0.68, 0.42}, clamp((r - 700)/900, 0, 1))
			else if r < 3000 do col = linalg.lerp([3]f32{0.26, 0.68, 0.42}, [3]f32{0.08, 0.42, 0.68}, clamp((r - 1600)/1400, 0, 1))
			else do col = linalg.lerp([3]f32{0.08, 0.42, 0.68}, [3]f32{0.10, 0.12, 0.46}, clamp((r - 3000)/2200, 0, 1))
			for k in 0..<3 do pixels[(py*n + x0 + px)*4 + k] = u8(clamp(col[k], 0, 1)*255)
		}
		write(pixels, n, x0, y0 - 24, "RAIN: 200 TO 5000 MM/YR", 3, {255, 255, 255})
	}

	write_png(path, pixels, n, n, false)
	fmt.printfln("wrote continental map %s (%s)", path, mode)
}
