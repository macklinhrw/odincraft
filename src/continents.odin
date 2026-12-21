package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:sync"
import "core:time"

// Walkable 16 m continental tiles formed on demand from the 512 m Macro continent (continent.odin).
//
// Each continental tile covers a 4,096 m × 4,096 m owned core (256 × 256 cells at LAND_CELL = 16 m,
// exact 8 × 512 m Macro cells and 128 × 32 m chunks). During forming, a 1,024 m halo on every side
// (6,144 m working grid: 96² at 64 m -> 192² at 32 m -> 384² at 16 m) surrounds the core so
// drainage, local relief, wind exposure, and river channels settle without boundary artefacts.
//
// Seam-free 4-color deterministic ordering (`tile_color(tx, tz) in 0..3`, max dependency depth 3):
// earlier-color neighbours supply lightweight in-RAM perimeter bands (`Tile_Band`, ~400 KB covering
// ±256 m across each core edge at 64, 32, and 16 m). Later-color tiles pin overlapping earlier-core
// cells bit-for-bit and apply a smooth quadratic transfinite `held_lean` across 256 m inside their
// own core during every erosion step, keeping cross-border slopes continuous and preventing closed
// hollows. After hydrology and wide river belts (>= 32 m) settle on the 384² halo grid, the tile is
// symmetrically cropped to 4,608 m (288 × 288 at 16 m, exact 256 m margin > RIVER_REACH and exact
// power-of-2 z[0..4] pyramid + BUCKET=64 divisor), centered on `region.origin` for zero-edit
// compatibility with `gen.odin`.

TILE_CORE      :: 4096                         // owned core side, metres (256 cells at 16 m)
TILE_HALO      :: 1024                         // forming halo per side, metres (64 cells at 16 m)
TILE_CROP      :: 256                          // kept overlap margin per side, metres (16 cells at 16 m > RIVER_REACH)
TILE_WORK      :: TILE_CORE + 2*TILE_HALO      // 6,144 m working side (96 / 192 / 384 cells)
TILE_KEPT      :: TILE_CORE + 2*TILE_CROP      // 4,608 m kept side (288 cells; exact z[0..4] & BUCKET=64)
TILE_BAND_M    :: 256                          // perimeter band half-width around each core edge, metres
TILE_LEAN_M    :: 256                          // quadratic held_lean interior blend reach, metres
TILE_OUTER_M   :: 256                          // smooth outer halo relaxation distance beyond -TILE_BAND_M

// Upstream Macro catchment entering a continental tile's rim (used by route, land_flow, alluvium, pebbles).
Tile_Inflow :: struct {
	cell:        i32,
	area_m2:     f32,
	flow_m3s:    f32,
	low_m3s:     f32,
	through_m3s: f32,
	sed:         [2]f32,   // upstream century gravel & fines load, m³
	pebble:      Mat,      // dominant upstream hard rock
}

// One rectangular perimeter strip of a tile band, indexed in global integer lattice coordinates.
Band_Strip :: struct {
	x0, z0, w, h: i32,
	z:            []f32,
	weathered:    []f32,
	sea:          []bool,
}

// All four perimeter strips (W, E, N, S, covering core ± TILE_BAND_M including corners) at one resolution.
Band_Level :: struct {
	d:      f32,
	strips: [4]Band_Strip,
}

// Lightweight in-RAM perimeter band exported by a formed tile for later-color neighbours (~400 KB).
Tile_Band :: struct {
	tx, tz: i32,
	ready:  bool,
	levels: [3]Band_Level,   // 0: 64 m, 1: 32 m, 2: 16 m
}

// Active neighbour bands held by a tile during 4-color forming (indexed in OFFSETS order 0..7).
Tile_Holding :: struct {
	tx, tz:           i32,
	core_lo, core_hi: [2]f64,
	bands:            [8]^Tile_Band,
}

// ---- Public Tile Coordinates & Queries ------------------------------------------------------

// Integer continental tile key owning world coordinate (wx, wz) in metres.
tile_key_at :: #force_inline proc "contextless" (wx, wz: f64) -> [2]i32 {
	return {i32(math.floor(wx/f64(TILE_CORE))), i32(math.floor(wz/f64(TILE_CORE)))}
}

// Deterministic 4-color parity in 0..3.
// Color 0: (even, even), 1: (odd, even), 2: (even, odd), 3: (odd, odd).
tile_color :: #force_inline proc "contextless" (tx, tz: i32) -> int {
	return int(tx & 1) | (int(tz & 1) << 1)
}

// Dependency wave in 0..2: wave 0 (color 0) has no dependencies; wave 1 (colors 1 & 2) depends
// only on wave 0 (so colors 1 and 2 form independently in any order or in parallel); wave 2
// (color 3) depends on waves 0 and 1. Every shared edge connects strictly different waves.
tile_wave :: #force_inline proc "contextless" (tx, tz: i32) -> int {
	return int(tx & 1) + int(tz & 1)
}

// O(1) read-only check whether continental tile (tx, tz) (including its kept margin) contains land or lakes.
tile_has_land :: proc(tx, tz: i32) -> bool {
	x0 := f64(tx)*TILE_CORE - TILE_CROP
	z0 := f64(tz)*TILE_CORE - TILE_CROP
	return continent_has_land(x0, z0, x0 + TILE_KEPT, z0 + TILE_KEPT, margin = 2)
}

// ---- Lattice, Macro Sampling & Outward Baselevel Helpers ------------------------------------

tile_lattice :: #force_inline proc(origin: [2]i32, n: int, d: f32) -> Lattice {
	side := f64(n)*f64(d)
	lo := [2]f64{f64(origin.x) - side/2, f64(origin.y) - side/2}
	return {
		origin = lo,
		step   = f64(d),
		cell0  = {i32(math.floor(lo.x/f64(d) + 1e-6)), i32(math.floor(lo.y/f64(d) + 1e-6))},
	}
}

tile_cell_world :: #force_inline proc(g: ^Grid, c: int) -> (wx, wz: f64) {
	gx := g.at.cell0.x + i32(c%g.n)
	gz := g.at.cell0.y + i32(c/g.n)
	return (f64(gx) + 0.5)*g.at.step, (f64(gz) + 0.5)*g.at.step
}

// Continuous Macro height one cell outside an inland rim cell (x, y), so ONWARD rim routing
// knows whether terrain slopes into the tile (inflow) or out of the tile (exit).
tile_outward_h :: proc(g: ^Grid, x, y: int) -> f32 {
	ox, oy := 0, 0
	if x == 0 do ox = -1
	else if x == g.n - 1 do ox = 1
	if y == 0 do oy = -1
	else if y == g.n - 1 do oy = 1
	gx := g.at.cell0.x + i32(x + ox)
	gz := g.at.cell0.y + i32(y + oy)
	return continent_height_at((f64(gx) + 0.5)*g.at.step, (f64(gz) + 0.5)*g.at.step)
}

// Smooth C¹ Macro area (km²), slope, and sediment at world metres (wx, wz) via Steffen bicubic
// interpolation, eliminating any 512 m square-cell grid artefacts in local relief and trunk anchoring.
@(private="file")
tile_macro_smooth :: #force_inline proc(wx, wz: f64) -> (h, slope, area_km2, sed: f32) {
	w := &continent_world
	at := known_point(wx, wz)
	half_km := f32(CONTINENT_SIDE/2000.0)
	if !w.ready || !(abs(at.x) < half_km && abs(at.y) < half_km) do return -4500, 0, 0, 0
	h = continent_cubic(w.h, at.x, at.y)
	slope = max(continent_cubic(w.slope, at.x, at.y), 0)
	area_km2 = max(continent_cubic(w.area, at.x, at.y), 0)
	sed = max(continent_cubic(w.sediment, at.x, at.y), 0)
	return
}

// Allocate an empty continental Grid with world-space lattice, jitter, soft, rock base & bodies, and lake floor.
@(private="file")
tile_grid_alloc :: proc(n: int, d: f32) -> ^Grid {
	g := new(Grid)
	g.n, g.d = n, d
	g.at = tile_lattice(region.origin, n, d)
	g.block = make([]u8, 10*room(n, f32) + room(n, i32) + room(n, [2]f32) + 2*room(n, bool))
	b, at := g.block, 0
	g.z, g.fill, g.area = carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32)
	g.uplift, g.soft, g.base, g.cut, g.face, g.load = carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32)
	g.weathered = carve(b, &at, n, f32)
	g.bodies = make([]Grid_Body, n*n)
	g.lake_floor = make([]f32, n*n)
	g.next, g.jitter, g.seen, g.sea = carve(b, &at, n, i32), carve(b, &at, n, [2]f32), carve(b, &at, n, bool), carve(b, &at, n, bool)

	shared(n, rows(n), g, proc(g: ^Grid, lo, hi: int) {
		n := g.n
		dk := u32(g.d)
		for c in lo*n..<hi*n {
			gx := g.at.cell0.x + i32(c%n)
			gz := g.at.cell0.y + i32(c/n)
			wx := (f64(gx) + 0.5)*g.at.step
			wz := (f64(gz) + 0.5)*g.at.step
			g.face[c] = 1
			g.jitter[c] = [2]f32{hash01(gx, gz, world_seed + 7 + dk) - 0.5, hash01(gx, gz, world_seed + 8 + dk) - 0.5}*0.9
			g.soft[c] = math.exp(0.8*(hash01(gx, gz, world_seed + 6 + dk) - 0.5))
			prov, u := world_rock_under(wx, wz, LAND_CELL)
			g.base[c] = u.base
			g.bodies[c] = {u.cover, u.roof, u.body, 1, prov}
			s := continent_ground(wx, wz)
			g.lake_floor[c] = s.lake_level
			mh, mslope, marea, _ := tile_macro_smooth(wx, wz)
			// Gentle ridge-weighted equilibrium uplift (~0..0.15 mm/yr) keeps mountain crests aligned
			// with Macro while headwaters carve crisp local V-valleys.
			g.uplift[c] = 0.00018*smoothstep(60, 450, mh)*smoothstep(0.03, 0.25, mslope)*(1 - smoothstep(2.0, 12.0, marea))
		}
	})
	return g
}

// Initialize the coarse 64 m continental working grid from Macro `continent_world`.
@(private="file")
tile_grid_init :: proc(n: int, d: f32) -> ^Grid {
	g := tile_grid_alloc(n, d)
	shared(n, rows(n), g, proc(g: ^Grid, lo, hi: int) {
		n := g.n
		for c in lo*n..<hi*n {
			wx, wz := tile_cell_world(g, c)
			s := continent_ground(wx, wz)
			mh, mslope, _, _ := tile_macro_smooth(wx, wz)
			// Macro ocean vs land mask: only true ocean cells (inland <= 0 & no inland lake) are sea.
			is_lake := s.lake_level > NO_LAKE*0.5
			if mh <= 0 && !is_lake {
				g.z[c] = min(mh, -0.25)
				g.sea[c] = true
				g.weathered[c] = 0
			} else {
				// Start on the same ridges and valley floors seen in flight.
				g.z[c] = max(far_ground(wx, wz, f64(g.d)), 0.25)
				g.sea[c] = false
				g.weathered[c] = clamp(0.65 - 0.45*smoothstep(0.15, 0.75, mslope), 0.15, 0.85)
			}
		}
	})
	return g
}

// World-space deterministic refinement for continental tiles (64 -> 32 -> 16 m).
// Warp, roughness, weathering, face steepness, and sea/lake masks are keyed by global lattice (gx, gz).
tile_refine :: proc(coarse: ^Grid) -> ^Grid {
	g := tile_grid_alloc(coarse.n*2, coarse.d/2)
	g.left = coarse.left
	g.holding = coarse.holding
	grids := [2]^Grid{g, coarse}
	shared(g.n, rows(g.n), &grids, proc(grids: ^[2]^Grid, lo, hi: int) {
		g, coarse := grids[0], grids[1]
		n, m := g.n, coarse.n
		dk := u32(g.d)
		for c in lo*n..<hi*n {
			ix, iz := c%n, c/n
			gx := g.at.cell0.x + i32(ix)
			gz := g.at.cell0.y + i32(iz)
			// Warp keyed by global lattice coordinates so neighbouring tiles warp overlapping terrain identically.
			wx_n, _, _ := noise(f64(gx)/9, f64(gz)/9, world_seed + 11 + dk)
			wz_n, _, _ := noise(f64(gx)/9, f64(gz)/9, world_seed + 12 + dk)
			u := (f32(ix) + 0.5)/2 - 0.5 + 1.4*(wx_n - 0.5)
			v := (f32(iz) + 0.5)/2 - 0.5 + 1.4*(wz_n - 0.5)
			x0, y0 := clamp(int(math.floor(u)), 0, m - 2), clamp(int(math.floor(v)), 0, m - 2)
			tu, tv := clamp(u - f32(x0), 0, 1), clamp(v - f32(y0), 0, 1)
			k := y0*m + x0
			z := math.lerp(math.lerp(coarse.z[k], coarse.z[k + 1], tu), math.lerp(coarse.z[k + m], coarse.z[k + m + 1], tu), tv)
			w := math.lerp(math.lerp(coarse.weathered[k], coarse.weathered[k + 1], tu), math.lerp(coarse.weathered[k + m], coarse.weathered[k + m + 1], tu), tv)
			f := math.lerp(math.lerp(coarse.face[k], coarse.face[k + 1], tu), math.lerp(coarse.face[k + m], coarse.face[k + m + 1], tu), tv)
			is_lake := g.lake_floor[c] > NO_LAKE*0.5
			g.sea[c] = z <= 0 && !is_lake
			if g.sea[c] {
				g.z[c] = z
				g.weathered[c] = 0
				continue
			}
			g.face[c] = f
			g.weathered[c] = clamp(w, 0, 1)
			// World-space fine roughness, damped on flat alluvial plains and lake floors.
			rough := 0.025*g.d*(hash01(gx, gz, world_seed + 10 + dk) - 0.5)
			if is_lake && z < g.lake_floor[c] + 1 do rough = 0
			g.z[c] = max(z, 0.25) + rough
		}
	})
	grid_free(coarse)
	return g
}

// ---- 4-Color Perimeter Band Capture & Held-Lean Coupling ------------------------------------

@(private="file")
band_level_capture :: proc(g: ^Grid, tx, tz: i32) -> (bl: Band_Level) {
	di := i32(g.d)
	cw := i32(TILE_CORE)/di
	bm := i32(TILE_BAND_M)/di
	cx0 := tx*cw
	cz0 := tz*cw
	bl.d = g.d
	// 4 perimeter strips in global lattice coords covering core ± TILE_BAND_M (including all 4 corners).
	rects := [4][4]i32{
		{cx0 - bm,      cz0 - bm,      2*bm,      cw + 2*bm},   // West
		{cx0 + cw - bm, cz0 - bm,      2*bm,      cw + 2*bm},   // East
		{cx0 - bm,      cz0 - bm,      cw + 2*bm, 2*bm},        // North
		{cx0 - bm,      cz0 + cw - bm, cw + 2*bm, 2*bm},        // South
	}
	for r, s in rects {
		st := &bl.strips[s]
		st.x0, st.z0, st.w, st.h = r[0], r[1], r[2], r[3]
		cnt := int(st.w*st.h)
		st.z = make([]f32, cnt)
		st.weathered = make([]f32, cnt)
		st.sea = make([]bool, cnt)
		for j in 0..<int(st.h) {
			lz := int(st.z0 - g.at.cell0.y) + j
			for i in 0..<int(st.w) {
				lx := int(st.x0 - g.at.cell0.x) + i
				c := clamp(lz, 0, g.n - 1)*g.n + clamp(lx, 0, g.n - 1)
				dst := j*int(st.w) + i
				st.z[dst] = g.z[c]
				st.weathered[dst] = g.weathered[c]
				st.sea[dst] = g.sea[c]
			}
		}
	}
	return
}

@(private="file")
band_level_read :: #force_inline proc(bl: ^Band_Level, gx, gz: i32) -> (z, weathered: f32, sea: bool, ok: bool) {
	for &st in bl.strips {
		if gx >= st.x0 && gx < st.x0 + st.w && gz >= st.z0 && gz < st.z0 + st.h {
			k := int(gz - st.z0)*int(st.w) + int(gx - st.x0)
			return st.z[k], st.weathered[k], st.sea[k], true
		}
	}
	return 0, 0, false, false
}

// Apply earlier-color neighbour bands at level `phase_idx` (0=64 m, 1=32 m, 2=16 m):
//   1. Cells inside any earlier-color neighbour's owned core (within TILE_BAND_M) are pinned bit-for-bit.
//   2. Cells inside this tile's own core within TILE_LEAN_M of any earlier-color neighbour smoothly blend
//      via quadratic transfinite Shepard weights (continuous C¹ across shared edges and 2×2 corners).
//   3. Outer halo cells just past -TILE_BAND_M smoothly relax any boundary delta over TILE_OUTER_M so
//      no secondary step forms inside the halo during routing.
@(private="file")
tile_held_apply :: proc(g: ^Grid, phase_idx: int) {
	h := g.holding
	if h == nil do return
	any_band := false
	for b in h.bands do if b != nil && b.ready do any_band = true
	if !any_band do return

	n := g.n
	// Use g.fill as scratch for dz (route rebuilds g.fill every step).
	slice.zero(g.fill)

	Apply :: struct { g: ^Grid, h: ^Tile_Holding, lvl: int }
	a := Apply{g, h, phase_idx}
	shared(n, rows(n), &a, proc(a: ^Apply, lo, hi: int) {
		g, h, lvl, n := a.g, a.h, a.lvl, a.g.n
		for c in lo*n..<hi*n {
			gx := g.at.cell0.x + i32(c%n)
			gz := g.at.cell0.y + i32(c/n)
			wx := (f64(gx) + 0.5)*g.at.step
			wz := (f64(gz) + 0.5)*g.at.step
			otx := i32(math.floor(wx/f64(TILE_CORE)))
			otz := i32(math.floor(wz/f64(TILE_CORE)))
			if otx != h.tx || otz != h.tz {
				// Cell lies inside a neighbour's core: check if that neighbour is held.
				dx, dz := int(otx - h.tx), int(otz - h.tz)
				for o, k in OFFSETS do if o.x == dx && o.y == dz {
					if b := h.bands[k]; b != nil && b.ready {
						if bz, bw, bsea, ok := band_level_read(&b.levels[lvl], gx, gz); ok {
							g.fill[c] = bz - g.z[c]
							g.z[c], g.weathered[c], g.sea[c] = bz, bw, bsea
						}
					}
					break
				}
				continue
			}
			// Cell lies inside THIS tile's owned core: smooth quadratic transfinite held_lean.
			sum_u, sum_z, sum_w, sum_sea := f32(0), f32(0), f32(0), f32(0)
			prod_1mw := f32(1)
			for b in h.bands {
				if b == nil || !b.ready do continue
				dx := f64(0) if b.tx == h.tx else (wx - h.core_lo.x) if b.tx < h.tx else (h.core_hi.x - wx)
				dz := f64(0) if b.tz == h.tz else (wz - h.core_lo.y) if b.tz < h.tz else (h.core_hi.y - wz)
				dist := math.hypot(dx, dz)
				if dist >= f64(TILE_LEAN_M) do continue
				if bz, bw, bsea, ok := band_level_read(&b.levels[lvl], gx, gz); ok {
					t := 1 - f32(dist/f64(TILE_LEAN_M))
					w := t*t
					u := w/(1 - w + 0.005)
					sum_u += u
					sum_z += u*bz
					sum_w += u*bw
					sum_sea += u*(1 if bsea else 0)
					prod_1mw *= (1 - w)
				}
			}
			if sum_u > 0 {
				W := 1 - prod_1mw
				nz := math.lerp(g.z[c], sum_z/sum_u, W)
				g.fill[c] = nz - g.z[c]
				g.z[c] = nz
				g.weathered[c] = math.lerp(g.weathered[c], sum_w/sum_u, W)
				if W > 0.5 do g.sea[c] = (sum_sea/sum_u) >= 0.5
			}
		}
	})

	// Smoothly relax the outer halo past -TILE_BAND_M over TILE_OUTER_M so there is no step at -256 m.
	bm := int(f32(TILE_BAND_M)/g.d)
	om := int(f32(TILE_OUTER_M)/g.d)
	halo := int(f32(TILE_HALO)/g.d)
	// Band inner/outer limits in local grid indices: core is [halo .. n - halo).
	lo_b, hi_b := halo - bm, n - halo + bm
	for y in 0..<n {
		for x in 0..<n {
			if x >= lo_b && x < hi_b && y >= lo_b && y < hi_b do continue
			// Distance outside the [lo_b, hi_b) band box.
			cx := clamp(x, lo_b, hi_b - 1)
			cy := clamp(y, lo_b, hi_b - 1)
			d := math.hypot(f32(x - cx), f32(y - cy))
			if d >= f32(om) do continue
			if dz := g.fill[cy*n + cx]; dz != 0 {
				t := 1 - d/f32(om)
				c := y*n + x
				if !g.sea[c] do g.z[c] = max(g.z[c] + dz*t*t, 0.25)
			}
		}
	}
}

// The smaller tributaries have no ribbon. A diagonal reach between
// two high shoulders still needs a way through. Lower the saddle to a
// V-shaped profile along the surveyed drainage link, leaving space for
// the fine grid to choose its own bed.
tributary_floor :: proc(at: [2]f32, height: f32) -> f32 {
	w := &continent_world
	p := (at*1000 + f32(CONTINENT_SIDE/2))/w.cell - 0.5
	x, z := int(math.round(p.x)), int(math.round(p.y))
	if x < 1 || z < 1 || x >= w.n - 1 || z >= w.n - 1 do return height
	floor := height
	for j in z - 1..=z + 1 do for i in x - 1..=x + 1 {
		c := j*w.n + i
		r := int(w.next[c])
		if r < 0 || w.area[c] < 1.5 || w.flow[c] >= FAR_RIVER_MIN_FLOW do continue
		d := [2]f32{f32(r%w.n - i), f32(r/w.n - j)}
		a := p - [2]f32{f32(i), f32(j)}
		t := clamp(linalg.dot(a, d)/max(linalg.dot(d, d), 1), 0, 1)
		dist := linalg.length(a - t*d)*w.cell
		if dist >= 230 do continue
		bed := math.lerp(w.fill[c], w.fill[r], t) + 0.18*dist
		floor = min(floor, math.lerp(height, bed, smoothstep(230, 45, dist)))
	}
	return floor
}

Valley_Wall :: struct {
	retreat, apron: f32, // horizontal metres
	gully: f32, // metres cut below the adjacent face
	weathered: f32, // susceptibility to rockfall, 0 on intact buttresses
	slabs: f32, // strength of the finer joints at this cell size
	spur: f32, // high ribs between the joints, metres
}

// A resistant spur and its fractures vary the plan of a wall. The
// two sets of steep joints cut into the same spur at different angles.
// Coordinates are metres from the survey origin, shared across tiles.
valley_wall :: proc(p: [2]f32, cell: f64) -> Valley_Wall {
	q := [2]f64{f64(p.x), f64(p.y)}
	spur := alpine_wave(q/1740, world_seed + 6601)
	u := [2]f64{0.92*q.x + 0.39*q.y, 0.92*q.y - 0.39*q.x}
	joint := abs(alpine_wave(u/[2]f64{960, 475}, world_seed + 6602))
	cut := 208*spur + 83*band(275, cell)*(0.38 - joint)
	if w := band(104, cell); w > 0 {
		rift := abs(alpine_wave(q/[2]f64{218, 306}, world_seed + 6603))
		cut += 32*w*(max(1 - 2.3*rift, 0) - 0.35)
	}
	// The broad fractures have a longer apron at their foot.
	weathering := alpine_wave(q/3150, world_seed + 6604)
	broken := smoothstep(-0.70, 0.76, 0.55*spur + 0.58*weathering + 0.18*(0.4 - joint))
	// Continue the drainage grooves on the same fall line as the
	// uncut hillside. Smaller ravines die out on the open apron.
	gully: f32
	if w := band(350, cell); w > 0 {
		at := p/1000
		gradient, _ := continental_flank(at)
		if grade := linalg.length(gradient); grade > 0.07 {
			fall := gradient/grade
			world := world_of(at)
			trunk := flank_gully(world.x, world.y, fall)
			gully = 48*w*smoothstep(0.52, 0, trunk)
			if fine := band(106, cell); fine > 0 {
				gully += 17*fine*smoothstep(0.42, 0, flank_rill(world.x, world.y, fall))
			}
			gully *= smoothstep(0.07, 0.44, grade)
		}
	}
	// The largest joints can run through a whole buttress. The
	// shorter ones interrupt individual shelves along the face.
	rib := abs(alpine_wave(u/[2]f64{2550, 1280}, world_seed + 6605))
	worn := smoothstep(0.74, 0.18, rib + 0.21*joint - 0.14*weathering)
	slabs := band(116, cell)*smoothstep(0.97, 0.35, joint)
	// Where the wall rolls back, the joints separate long ribs.
	// Keep their strike across the rim and cut the shorter notches
	// at the same angle as the fractures below them.
	crest := 162*band(475, cell)*(0.34 - joint)
	if fine := band(174, cell); fine > 0 {
		notch := abs(alpine_wave(u/[2]f64{510, 174}, world_seed + 6606))
		crest += 66*fine*(0.32 - notch)
	}
	return {cut, 35 + 370*broken, gully, worn, slabs, crest}
}

// When a slab breaks away the joint beneath it is exposed as a
// sloping shelf. Vary the spacing and depth from one slab to the next.
joint_shelf :: proc(h, spacing: f32, seed: u32) -> f32 {
	bed := i32(math.floor(h/spacing))
	r := hash(bed, 0, seed)
	start := f32(r & 255)/255*0.32
	thick := 0.09 + 0.20*f32((r >> 8) & 255)/255
	up := h/spacing - f32(bed) - start
	return spacing*clamp(up, 0, thick)*smoothstep(0.65, thick, up)
}

// A gently inclined sediment floor, a skirt of fallen rock and a
// parabolic wall. Close the ends faster than the sides so a lower
// downstream sample cannot leave a step across the valley.
ice_section :: proc(s: Ice_Reach, p: [2]f32, rock: Valley_Wall, height: f32, talus: ^f32 = nil) -> f32 {
	d := s.b.p - s.a.p
	a := p - s.a.p
	len2 := max(linalg.dot(d, d), 1)
	u := linalg.dot(a, d)/len2
	t := clamp(u, 0, 1)
	dist := linalg.length(a - t*d)
	if talus != nil do talus^ = 0
	if dist >= ICE_RADIUS do return height
	ice := math.lerp(s.a.strength, s.b.strength, t)
	bed := math.lerp(s.a.bed, s.b.bed, t)
	width := math.lerp(s.a.width, s.b.width, t)
	rise := max(dist - max(width + ice*rock.retreat, 0.40*width), 0)
	along := u - t
	end_rise := along*along*len2/425
	// Both the wall and the rim close around the end of a reach.
	if dist >= ICE_WALL_RADIUS && height <= bed + 550 + end_rise do return height
	// Continue the toe up to the foot of the cliff. The rock
	// steepens from there, matching both height and slope at the join.
	face := max(rise - ice*rock.apron, 0)
	// Carry on along the tangent once the wall is steep. Letting
	// the parabola run to the rim leaves a second, steeper cliff.
	bend := min(face, 195 - 0.34*rock.apron)
	FLOOR_GRADE :: 0.022
	wall := bed + FLOOR_GRADE*dist + (REPOSE - FLOOR_GRADE)*rise + bend*(2*face - bend)/410
	wall += end_rise
	wall -= ice*rock.gully*smoothstep(75, 320, rise)
	// Leave the lip of the cliff standing, then let fractured rock
	// break back above it. Measure from the bed on the slope as it
	// meets the hillside. Keep the original footprint of the ice.
	side := smoothstep(ICE_WALL_RADIUS, 1060, dist)
	scour := smoothstep(0, 0.65, ice)
	weight := scour*side
	relief := math.lerp(height, wall, side) - bed
	lip := 505 - 175*rock.weathered
	shoulder := smoothstep(lip, lip + 910, relief)
	wall += ice*rock.weathered*(56*smoothstep(225, lip, relief) - 422*shoulder)
	if side > 0 && rock.slabs > 0 && relief > 265 {
		wall -= smoothstep(265, 455, relief)*exposed_slab(p, rock, wall)
	}
	if talus != nil {
		// Fans spread below the chutes and thin out towards the floor.
		toe := rise/max(ice*rock.apron, 1)
		talus^ = weight*smoothstep(0, 24, height - wall)*smoothstep(0.12, 1, toe)*
			smoothstep(195, 0, face)*(0.51 + 0.49*smoothstep(8, 50, rock.gully))
	}
	cut := math.lerp(height, min(wall, height), weight)
	if cut <= bed + 550 do return cut
	// Rock above the ice-cut face breaks back toward the divide.
	// The old grooves continue uphill between resistant ribs.
	// Blend only the excess above this slope so a low divide stays
	// intact and even a deeply cut face keeps some of its old shape.
	run := dist - width - 850
	rim := bed + 830 + 0.80*max(0, run) + end_rise
	rim += 150*(0.5 - rock.weathered) + rock.spur - 1.40*rock.gully
	if rock.slabs > 0 do rim -= exposed_slab(p, rock, rim)
	weather := scour*smoothstep(550, 910, cut - bed)*smoothstep(ICE_RADIUS, 1900, dist)
	return cut - (0.48 + 0.27*rock.weathered)*weather*max(0, cut - rim)
}

// Two dipping sets cross the wall. A broken slab can expose
// either plane. At the intersection only the deeper cut remains.
exposed_slab :: proc(p: [2]f32, rock: Valley_Wall, h: f32) -> f32 {
	block := joint_shelf(h + 0.32*p.x - 0.21*p.y + 0.22*rock.retreat, 210, world_seed + 6680)
	cross := joint_shelf(h - 0.22*p.x - 0.41*p.y - 0.12*rock.retreat, 128, world_seed + 6681)
	return rock.slabs*max(0.90*block, 0.80*cross)
}

valley_section :: proc(at: [2]f32, height: f32, cell: f64, slope: ^[2]f32 = nil, talus: ^f32 = nil) -> f32 {
	if talus != nil do talus^ = 0
	floor := tributary_floor(at, height)
	far_rivers_init()
	fr := &far_rivers
	p := at*1000
	candidates := reaches_at(&fr.troughs, p)
	if len(candidates) == 0 do return floor
	rock := valley_wall(p, cell)
	best := i32(-1)
	for j in candidates {
		cover: f32
		if cut := ice_section(fr.ice[j], p, rock, height, &cover if talus != nil else nil); cut < floor {
			if talus != nil do talus^ = cover
			best, floor = j, cut
		}
	}
	// Read the actual face, including its fractures, for outcrops,
	// tree cover and snow retention on the distant columns.
	if slope != nil && best >= 0 {
		step := f32(clamp(cell, 8, 64))
		for axis in 0..<2 {
			v: [2]f32
			v[axis] = step
			dh := slope^[axis]*step
			lo := ice_section(fr.ice[best], p - v, valley_wall(p - v, cell), height - dh)
			hi := ice_section(fr.ice[best], p + v, valley_wall(p + v, cell), height + dh)
			slope^[axis] = (hi - lo)/(2*step)
		}
	}
	return floor
}

// Cubic interpolation can bridge a diagonal channel with a saddle. Start
// each resolution with one continuous valley floor, common to both tiles.
// The local river pass cuts its own narrower wet channel below this bank.
@(private="file")
Valley_Floor :: struct {
	height, weight, channel, bedrock, talus: f32,
}

@(private="file")
tile_valley_floors :: proc(g: ^Grid) -> []Valley_Floor {
	floors := make([]Valley_Floor, g.n*g.n)
	Survey :: struct { g: ^Grid, floors: []Valley_Floor }
	survey := Survey{g, floors}
	shared(g.n, rows(g.n), &survey, proc(s: ^Survey, lo, hi: int) {
		g := s.g
		for c in lo*g.n..<hi*g.n {
			if g.sea[c] || g.z[c] < g.lake_floor[c] do continue
			wx, wz := tile_cell_world(g, c)
			mh, _, area, sed := tile_macro_smooth(wx, wz)
			weight := max(smoothstep(4, 28, area), 0.75*smoothstep(10, 28, sed))
			at := known_point(wx, wz)
			talus: f32
			cut := valley_section(at, mh, f64(g.d), talus = &talus if g.d == LAND_CELL else nil)
			if cut < mh {
				mh = cut
				weight = 1
				g.z[c] = min(g.z[c], max(cut, 0.25))
			}
			dist, half, stage, _, _, _, _, river := river_near_km(at.x, at.y)
			channel := f32(0)
			if river {
				width := max(half, g.d)
				channel = smoothstep(width + 145, width, dist)
				mh = math.lerp(mh, stage + FREEBOARD + 0.018*dist, channel)
				g.z[c] = math.lerp(g.z[c], mh, channel)
			}
			// Local streams work in a mantle over the mountain already cut
			// by the continental drainage. Otherwise the slope limit in erode
			// planes off the whole ridge again from the valley bottom up.
			bedrock := f32(0)
			if mh > 100 && channel < 1 {
				surface := far_ground(wx, wz, f64(g.d))
				bedrock = max(surface - 24, 0)*smoothstep(100, 300, mh)
			}
			s.floors[c] = {max(mh, 0.25), weight, channel, bedrock, talus*(1 - channel)}
		}
	})
	return floors
}

@(private="file")
tile_trunk_anchor :: proc(g: ^Grid, floors: []Valley_Floor, strength: f32) {
	for floor, c in floors {
		if floor.height == 0 do continue
		w := max(floor.weight, smoothstep(4, 16, g.area[c]/1e6))
		g.z[c] = max(floor.bedrock, math.lerp(g.z[c], floor.height, max(strength*w, floor.channel)))
	}
}

// ---- Macro Upstream Perimeter Inflow Injection ----------------------------------------------

// Find every upstream Macro 512 m cell outside grid `g` whose Macro drainage enters `g`, and map its
// exact upstream catchment area, discharge, dry-season baseflow, underflow, alluvial sediment load,
// and upstream hard pebble rock onto the lowest inward-draining valley cell along `g`'s perimeter.
@(private="file")
tile_compute_inflows :: proc(g: ^Grid) {
	delete(g.inflows)
	g.inflows = nil
	w := &continent_world
	if !w.ready do return
	n := g.n
	x0, z0 := g.at.origin.x, g.at.origin.y
	x1, z1 := x0 + f64(n)*g.at.step, z0 + f64(n)*g.at.step

	in_grid :: #force_inline proc(wp: [2]f64, x0, z0, x1, z1: f64) -> bool {
		return wp.x >= x0 && wp.x < x1 && wp.y >= z0 && wp.y < z1
	}

	// Macro cell bounding box around the tile's working grid (+2 cells pad).
	a_km := known_point(x0, z0)
	b_km := known_point(x1, z1)
	step_km := f32(CONTINENT_SIDE/1000.0)/f32(w.n)
	half_km := f32(CONTINENT_SIDE/2000.0)
	mi0 := clamp(int(math.floor((min(a_km.x, b_km.x) + half_km)/step_km)) - 2, 0, w.n - 1)
	mi1 := clamp(int(math.floor((max(a_km.x, b_km.x) + half_km)/step_km)) + 2, 0, w.n - 1)
	mj0 := clamp(int(math.floor((min(a_km.y, b_km.y) + half_km)/step_km)) - 2, 0, w.n - 1)
	mj1 := clamp(int(math.floor((max(a_km.y, b_km.y) + half_km)/step_km)) + 2, 0, w.n - 1)

	out := make([dynamic]Tile_Inflow, 0, 32)
	search_r := max(int(math.ceil(512.0/g.d)), 4)

	for mj in mj0..=mj1 do for mi in mi0..=mi1 {
		mc := mj*w.n + mi
		mr := int(w.next[mc])
		if mr < 0 || w.area[mc] < 0.25 do continue
		p_out := world_of(macro_km(mi, mj, w.n))
		if in_grid(p_out, x0, z0, x1, z1) do continue
		p_in := world_of(macro_km(mr%w.n, mr/w.n, w.n))
		if !in_grid(p_in, x0, z0, x1, z1) do continue

		// Intersect segment p_out -> p_in with our grid perimeter, then snap to lowest inward-draining valley cell.
		mid := 0.5*(p_out + p_in)
		rx := clamp(int(math.floor((mid.x - x0)/g.at.step)), 0, n - 1)
		rz := clamp(int(math.floor((mid.y - z0)/g.at.step)), 0, n - 1)
		// Snap onto the nearest rim edge (within 0..2 cells inward so we pick a clean inward-draining cell).
		d_w, d_e, d_n, d_s := rx, n - 1 - rx, rz, n - 1 - rz
		min_d := min(d_w, d_e, d_n, d_s)
		best_c := -1
		best_z := f32(1e9)

		// Scan a ±512 m window along that rim edge (up to ~160 m inward so flat floodplains past the
		// Priority-Flood rim watershed still inject into cells draining strictly into the tile interior).
		band := clamp(int(math.ceil(160.0/g.d)), 2, max(n/12, 2))
		need := clamp(int(math.ceil(256.0/g.d)), 3, max(n/6, 3))
		edge := 0
		y_lo, y_hi, x_lo, x_hi: int
		switch {
		case min_d == d_w: edge = 0; x_lo, x_hi, y_lo, y_hi = 0, band, max(rz - search_r, 0), min(rz + search_r, n - 1)
		case min_d == d_e: edge = 1; x_lo, x_hi, y_lo, y_hi = n - 1 - band, n - 1, max(rz - search_r, 0), min(rz + search_r, n - 1)
		case min_d == d_n: edge = 2; x_lo, x_hi, y_lo, y_hi = max(rx - search_r, 0), min(rx + search_r, n - 1), 0, band
		case:              edge = 3; x_lo, x_hi, y_lo, y_hi = max(rx - search_r, 0), min(rx + search_r, n - 1), n - 1 - band, n - 1
		}
		best_tier := 0
		for sy in y_lo..=y_hi do for sx in x_lo..=x_hi {
			c := sy*n + sx
			if g.sea[c] do continue
			// Tier 2: drains strictly inward past `need` cells from this entry rim (never U-turning out the rim!).
			// Tier 1: stays inside at least 2 hops. Tier 0: fallback.
			tier := 0
			cur := g.next[c]
			if cur >= 0 && g.next[cur] >= 0 do tier = 1
			for steps := 0; cur >= 0 && steps < need*3 + 16; steps += 1 {
				cx, cy := int(cur)%n, int(cur)/n
				d_edge := cx if edge == 0 else (n - 1 - cx) if edge == 1 else cy if edge == 2 else (n - 1 - cy)
				if d_edge >= need { tier = 2; break }
				cur = g.next[cur]
			}
			if tier > best_tier || (tier == best_tier && g.z[c] < best_z) {
				best_c, best_z, best_tier = c, g.z[c], tier
			}
		}
		if best_c < 0 do continue

		// Compute seasonal dry-half flow and century upstream alluvial sediment load.
		lat, _ := climate_latitude_km(macro_km(mi, mj, w.n).x, macro_km(mi, mj, w.n).y)
		temp := sea_mean(lat) - LAPSE*max(w.h[mc], 0)
		swing := continent_swing(lat, w.inland[mc])
		contrast := clamp(0.40 + 0.50*dryness(temp, swing, max(w.rain[mc], 1)), 0.4, 0.95)
		q := max(w.flow[mc], 0)
		low_q := q*(1 - 0.65*contrast)
		through_q := q*0.04
		// Upstream century sediment flux (gravel, fines) scaled by discharge & slope.
		slope_m := max(w.slope[mc], 0.001)
		sed_tot := min(18000*math.sqrt(q)*clamp(slope_m*12, 0.15, 2.5), 4e6)
		gravel_frac := clamp(0.15 + 0.55*smoothstep(0.003, 0.06, slope_m), 0.10, 0.70)
		peb := rock_at_world(p_out.x, p_out.y, f64(w.h[mc]) - 2, LAND_CELL)
		if MATERIALS[peb].strength < 0.5 do peb = .Sandstone

		// Merge if another Macro cell mapped to the exact same tile entry cell.
		merged := false
		for &inf in out do if inf.cell == i32(best_c) {
			inf.area_m2 += w.area[mc]*1e6
			inf.flow_m3s += q
			inf.low_m3s += low_q
			inf.through_m3s += through_q
			inf.sed += {sed_tot*gravel_frac, sed_tot*(1 - gravel_frac)}
			merged = true
			break
		}
		if !merged {
			append(&out, Tile_Inflow{
				cell        = i32(best_c),
				area_m2     = w.area[mc]*1e6,
				flow_m3s    = q,
				low_m3s     = low_q,
				through_m3s = through_q,
				sed         = {sed_tot*gravel_frac, sed_tot*(1 - gravel_frac)},
				pebble      = peb,
			})
		}
	}
	g.inflows = out[:]
}

// ---- Wide Continental River Belts (>= 32 m wide) --------------------------------------------

// Carve wide continental rivers (width >= 32 m, i.e. river_half >= BELT_HALF) directly into the
// 16 m working grid with world-space gravel bars and continuous water/seasonal-rise fields.
// Runs on the full 384² working grid after land_flow (so both sides of any border share 1,024 m
// of upstream/downstream belt context) and before symmetric crop to 288².
@(private="file")
tile_carve_belts :: proc(g: ^Grid) {
	n := g.n
	delete(land.belt); delete(land.belt_rise)
	land.belt, land.belt_rise = nil, nil

	Belt_Node :: struct { c: int, half, stage, depth, rise: f32, braided: bool }
	nodes := make([dynamic]Belt_Node, context.temp_allocator)
	for ci in g.order {
		c := int(ci)
		if g.sea[c] || land.lake[c] > 0 || g.area[c] < CHANNEL_AREA do continue
		q := land.flow[c]
		half := river_half(q)
		if half < BELT_HALF do continue
		stage := g.fill[c] - FREEBOARD
		// Adjacent tiles can have different downstream spill elevations
		// in their halos. Tie the belt to the common surveyed stage.
		wx, wz := tile_cell_world(g, c)
		at := known_point(wx, wz)
		dist, width, level, _, _, _, _, river := river_near_km(at.x, at.y)
		if river && dist < width + 90 {
			stage = math.lerp(stage, level, smoothstep(width + 90, width + g.d, dist))
		}
		if stage <= SEA_SURFACE do continue
		r := g.next[c]
		grade := land.slope[c] if r < 0 else max(g.fill[c] - g.fill[r], 0)/span(g, c, int(r))
		wet := max(2*q - land.hydro[c].low, 0)
		flood := min(1.95, 2.3*math.sqrt(wet))*smoothstep(0.075, 0.012, grade)
		// Leopold-Wolman (1957) braiding threshold: steep sediment-laden rivers spread into braided gravel bars.
		braid_thresh := 0.0125*math.pow(max(q, 1.0), -0.44)
		braided := grade > braid_thresh*0.70
		eff_half := half*1.25 if braided else half
		append(&nodes, Belt_Node{c = c, half = eff_half, stage = stage, depth = river_depth(half), rise = section_rise(stage, flood), braided = braided})
	}
	if len(nodes) == 0 do return

	land.belt = make([]f32, n*n)
	land.belt_rise = make([]f32, n*n)
	slice.fill(land.belt, NO_WATER)
	best_d := make([]f32, n*n, context.temp_allocator)
	slice.fill(best_d, 1e9)

	for nd in nodes {
		cx, cz := nd.c%n, nd.c/n
		outer := nd.half*1.45 + 16
		rad := int(math.ceil(outer/g.d))
		y0, y1 := max(cz - rad, 0), min(cz + rad, n - 1)
		x0, x1 := max(cx - rad, 0), min(cx + rad, n - 1)
		for y in y0..=y1 do for x in x0..=x1 {
			k := y*n + x
			if g.sea[k] || land.lake[k] > 0 do continue
			dist := math.hypot(f32(x - cx), f32(y - cz))*g.d
			if dist >= outer do continue
			wx, wz := tile_cell_world(g, k)
			bar_wl := f64(max(nd.half*1.6, 64)) if nd.braided else f64(max(nd.half*2.5, 96))
			bar_n := fbm(wx, wz, bar_wl, LAND_CELL, 2, world_seed + 215)
			target_z: f32
			if dist < nd.half {
				u := dist/nd.half
				bed := nd.stage - nd.depth*(1 - 0.65*u*u)
				// Emergent gravel bars: multi-thread mid-channel braided islands on steep rivers,
				// inside-bend point bars on meandering lowland rivers.
				bar := smoothstep(0.05, 0.58, bar_n)*smoothstep(0.08, 0.62, u) if nd.braided else smoothstep(0.22, 0.72, bar_n)*smoothstep(0.18, 0.78, u)
				target_z = bed + (nd.stage + (0.48 if nd.braided else 0.35) - bed)*bar
			} else {
				t := smoothstep(nd.half, outer, dist)
				target_z = math.lerp(nd.stage - 0.3, nd.stage + FREEBOARD + 1.5, t)
			}
			g.z[k] = min(g.z[k], target_z)
			if dist < nd.half*1.08 && dist < best_d[k] {
				best_d[k] = dist
				land.belt[k] = nd.stage
				land.belt_rise[k] = nd.rise
			}
		}
	}
}

// Smooth water surface and seasonal flood rise of a wide (>= 32 m) continental river belt at local (x, z).
belt_at :: proc(x, z: f64) -> (stage, rise: f32, ok: bool) {
	if len(land.belt) == 0 do return NO_WATER, 0, false
	c := land_cell(x - LAND_CELL/2, z - LAND_CELL/2)
	n := land.n
	if c%n >= n - 1 || c/n >= n - 1 {
		c0 := land_cell(x, z)
		if land.belt[c0] > NO_WATER*0.5 do return land.belt[c0], land.belt_rise[c0], true
		return NO_WATER, 0, false
	}
	// Bilinear average over whichever of the 4 surrounding belt nodes are wet (smooth water surface).
	u := clamp((x + region.size/2)/LAND_CELL - 0.5 - f64(c%n), 0, 1)
	v := clamp((z + region.size/2)/LAND_CELL - 0.5 - f64(c/n), 0, 1)
	ws := [4]f32{f32((1 - u)*(1 - v)), f32(u*(1 - v)), f32((1 - u)*v), f32(u*v)}
	ks := [4]int{c, c + 1, c + n, c + n + 1}
	wsum, ssum, rsum := f32(0), f32(0), f32(0)
	for idx, i in ks {
		if land.belt[idx] > NO_WATER*0.5 {
			wsum += ws[i]
			ssum += ws[i]*land.belt[idx]
			rsum += ws[i]*land.belt_rise[idx]
		}
	}
	if wsum < 0.05 do return NO_WATER, 0, false
	return ssum/wsum, rsum/wsum, true
}

// ---- Symmetric Post-Forming Crop (384² -> 288², 4,608 m) ------------------------------------

@(private="file")
crop_slice :: proc(src: []$T, old_n, new_n, off: int) -> []T {
	if len(src) == 0 do return nil
	dst := make([]T, new_n*new_n)
	for y in 0..<new_n {
		copy(dst[y*new_n:(y + 1)*new_n], src[(y + off)*old_n + off:(y + off)*old_n + off + new_n])
	}
	return dst
}

// Symmetrically crop the finished 384² working grid and all Land fields to 288² (4,608 m,
// core + 256 m margin), preserving exact 1,024 m-halo flow, drainage, soil, exposure, and belt
// fields while remapping g.next, g.order, and rim sediment inflows for rivers_trace & alluvium.
@(private="file")
tile_crop :: proc(old: ^Grid) -> ^Grid {
	old_n := old.n
	new_n := TILE_KEPT/LAND_CELL   // 288
	off := (old_n - new_n)/2       // 48

	ng := new(Grid)
	ng.n, ng.d = new_n, old.d
	ng.at = tile_lattice(region.origin, new_n, ng.d)
	ng.block = make([]u8, 10*room(new_n, f32) + room(new_n, i32) + room(new_n, [2]f32) + 2*room(new_n, bool))
	b, at := ng.block, 0
	ng.z, ng.fill, ng.area = carve(b, &at, new_n, f32), carve(b, &at, new_n, f32), carve(b, &at, new_n, f32)
	ng.uplift, ng.soft, ng.base, ng.cut, ng.face, ng.load = carve(b, &at, new_n, f32), carve(b, &at, new_n, f32), carve(b, &at, new_n, f32), carve(b, &at, new_n, f32), carve(b, &at, new_n, f32), carve(b, &at, new_n, f32)
	ng.weathered = carve(b, &at, new_n, f32)
	ng.next, ng.jitter, ng.seen, ng.sea = carve(b, &at, new_n, i32), carve(b, &at, new_n, [2]f32), carve(b, &at, new_n, bool), carve(b, &at, new_n, bool)
	ng.bodies = crop_slice(old.bodies, old_n, new_n, off)
	ng.lake_floor = crop_slice(old.lake_floor, old_n, new_n, off)

	for y in 0..<new_n {
		sr := (y + off)*old_n + off
		dr := y*new_n
		copy(ng.z[dr:dr + new_n], old.z[sr:sr + new_n])
		copy(ng.fill[dr:dr + new_n], old.fill[sr:sr + new_n])
		copy(ng.area[dr:dr + new_n], old.area[sr:sr + new_n])
		copy(ng.uplift[dr:dr + new_n], old.uplift[sr:sr + new_n])
		copy(ng.soft[dr:dr + new_n], old.soft[sr:sr + new_n])
		copy(ng.base[dr:dr + new_n], old.base[sr:sr + new_n])
		copy(ng.cut[dr:dr + new_n], old.cut[sr:sr + new_n])
		copy(ng.face[dr:dr + new_n], old.face[sr:sr + new_n])
		copy(ng.load[dr:dr + new_n], old.load[sr:sr + new_n])
		copy(ng.weathered[dr:dr + new_n], old.weathered[sr:sr + new_n])
		copy(ng.jitter[dr:dr + new_n], old.jitter[sr:sr + new_n])
		copy(ng.sea[dr:dr + new_n], old.sea[sr:sr + new_n])
		for x in 0..<new_n {
			r := old.next[sr + x]
			if r < 0 {
				ng.next[dr + x] = r
			} else {
				rx, ry := int(r)%old_n - off, int(r)/old_n - off
				if rx >= 0 && rx < new_n && ry >= 0 && ry < new_n {
					ng.next[dr + x] = i32(ry*new_n + rx)
				} else {
					ng.next[dr + x] = -1 if old.sea[r] else ONWARD
				}
			}
		}
	}

	// Preserve exact topological downstream-to-upstream order in O(N).
	reserve(&ng.order, new_n*new_n)
	for ci in old.order {
		ox, oy := int(ci)%old_n - off, int(ci)/old_n - off
		if ox >= 0 && ox < new_n && oy >= 0 && oy < new_n {
			append(&ng.order, i32(oy*new_n + ox))
		}
	}

	// Collect cropped-rim upstream sediment inflows from halo cells draining directly into the kept box
	// so tile_alluvium() on the 288² grid carries full upstream continental sediment across borders.
	sed_in := make([dynamic]Tile_Inflow, 0, 64)
	for ci in old.order {
		c := int(ci)
		ox, oy := c%old_n - off, c/old_n - off
		if ox >= 0 && ox < new_n && oy >= 0 && oy < new_n do continue   // already inside kept box
		r := old.next[c]
		if r < 0 do continue
		rx, ry := int(r)%old_n - off, int(r)/old_n - off
		if rx < 0 || rx >= new_n || ry < 0 || ry >= new_n do continue
		dst := i32(ry*new_n + rx)
		q := land.flow[c]
		if q <= 0 do continue
		slp := max(land.slope[c], 0.001)
		sed_tot := min(18000*math.sqrt(q)*clamp(slp*12, 0.15, 2.5), 4e6)
		g_frac := clamp(0.15 + 0.55*smoothstep(0.003, 0.06, slp), 0.10, 0.70)
		merged := false
		for &inf in sed_in do if inf.cell == dst {
			inf.sed += {sed_tot*g_frac, sed_tot*(1 - g_frac)}
			merged = true
			break
		}
		if !merged {
			append(&sed_in, Tile_Inflow{cell = dst, sed = {sed_tot*g_frac, sed_tot*(1 - g_frac)}})
		}
	}
	ng.inflows = sed_in[:]

	// Crop all Land 16 m arrays & 64 m rain grid, then rebuild z[1..4] mip pyramid & slope.
	swap_crop :: proc(dst: ^[]$T, old_n, new_n, off: int) {
		n := crop_slice(dst^, old_n, new_n, off)
		delete(dst^)
		dst^ = n
	}
	swap_crop(&land.slope, old_n, new_n, off)
	swap_crop(&land.wet, old_n, new_n, off)
	if len(land.live) > 0 {
		live := make([]u64, (new_n*new_n + 63) >> 6)
		for c in 0..<new_n*new_n {
			if land_is_live((c/new_n + off)*old_n + c%new_n + off) do live[c >> 6] |= u64(1) << uint(c & 63)
		}
		delete(land.live)
		land.live = live
	}
	swap_crop(&land.facing, old_n, new_n, off)
	swap_crop(&land.hump, old_n, new_n, off)
	swap_crop(&land.inland, old_n, new_n, off)
	swap_crop(&land.sun, old_n, new_n, off)
	swap_crop(&land.exposed, old_n, new_n, off)
	swap_crop(&land.above, old_n, new_n, off)
	swap_crop(&land.table, old_n, new_n, off)
	swap_crop(&land.soil, old_n, new_n, off)
	swap_crop(&land.valley, old_n, new_n, off)
	if len(land.talus) > 0 do swap_crop(&land.talus, old_n, new_n, off)
	swap_crop(&land.slid, old_n, new_n, off)
	swap_crop(&land.lake, old_n, new_n, off)
	swap_crop(&land.swell, old_n, new_n, off)
	swap_crop(&land.surf, old_n, new_n, off)
	swap_crop(&land.supply, old_n, new_n, off)
	swap_crop(&land.lifted, old_n, new_n, off)
	swap_crop(&land.pebble, old_n, new_n, off)
	swap_crop(&land.hydro, old_n, new_n, off)
	swap_crop(&land.flow, old_n, new_n, off)
	swap_crop(&land.belt, old_n, new_n, off)
	swap_crop(&land.belt_rise, old_n, new_n, off)
	swap_crop(&land.rain, old_n >> 2, new_n >> 2, off >> 2)

	region.size = f64(TILE_KEPT)
	land.n = new_n
	land.at = ng.at
	land.grid = ng
	land.z[0] = ng.z
	for level in 1..<len(land.z) {
		m := new_n >> uint(level)
		fine := land.z[level - 1]
		delete(land.z[level])
		land.z[level] = make([]f32, m*m)
		for c in 0..<m*m {
			k := (c/m)*2*(m*2) + (c%m)*2
			land.z[level][c] = (fine[k] + fine[k + 1] + fine[k + m*2] + fine[k + m*2 + 1])/4
		}
	}
	// Refresh slope over the kept grid (incorporating any wide river belt carving).
	if len(land.slope) == new_n*new_n {
		for y in 0..<new_n do for x in 0..<new_n {
			c := y*new_n + x
			x0, x1 := max(x - 1, 0), min(x + 1, new_n - 1)
			y0, y1 := max(y - 1, 0), min(y + 1, new_n - 1)
			dx := (ng.z[y*new_n + x1] - ng.z[y*new_n + x0])/(f32(max(x1 - x0, 1))*ng.d)
			dz := (ng.z[y1*new_n + x] - ng.z[y0*new_n + x])/(f32(max(y1 - y0, 1))*ng.d)
			land.slope[c] = math.hypot(dx, dz)
		}
	}

	grid_free(old)
	return ng
}

// ---- Tile Rock & Climate Initialization -----------------------------------------------------

@(private="file")
tile_rocks_init :: proc(tx, tz: i32) {
	world_rocks_init()
	// Pick the dominant geological province inside the tile core so region.story and rocks.beds
	// (read directly by gen.odin's ledges) reflect the local province accurately.
	counts: [Province_Kind]int
	x0, z0 := f64(tx)*TILE_CORE, f64(tz)*TILE_CORE
	for j in 0..<8 do for i in 0..<8 {
		wx := x0 + (f64(i) + 0.5)*TILE_CORE/8
		wz := z0 + (f64(j) + 0.5)*TILE_CORE/8
		counts[continent_province(wx, wz)] += 1
	}
	dom := Province_Kind.Sedimentary_Basin
	best := -1
	for cnt, pk in counts do if pk != .Ocean_Floor && cnt > best {
		dom, best = pk, cnt
	}
	si := world_rocks.story_index[dom]
	region.story = &STORIES[si]
	rocks.law = world_rocks.law
	rocks.full = true
	rocks.cover = nil
	rocks.cover_at = STACK_LEN
	rocks.cover_from = max(int)
	rocks.sinks = false
	for k in region.story.kinds do rocks.sinks ||= k.weight > 0 && is(k.kind, SINKS)
	rocks.table = world_rocks.tables[si]
	rocks.bed = world_rocks.bed[si]
	delete(rocks.beds); delete(rocks.floor)
	rocks.beds = make([dynamic]Bed, len(world_rocks.beds[si]))
	copy(rocks.beds[:], world_rocks.beds[si][:])
	rocks.floor = make([dynamic]f32, len(world_rocks.floor[si]))
	copy(rocks.floor[:], world_rocks.floor[si][:])
}

@(private="file")
tile_climate_init :: proc() {
	cp := climate_at(f64(region.origin.x), f64(region.origin.y), 0)
	region.latitude = f64(cp.latitude)
	region.climate = {
		mean     = cp.sea_mean_temp,
		swing    = cp.swing,
		rain     = cp.rain,
		offshore = max(-cp.inland, 0),
		truly    = cp.truly,
	}
}

// ---- Main Tile Forming & Lifecycle API ------------------------------------------------------

// Shared 64 -> 32 -> 16 m bounded equilibrium forming phases used by both `tile_form` and
// `tile_form_band`, guaranteeing bit-identical perimeter `Tile_Band` captures.
@(private="file")
tile_form_phases :: proc(tx, tz: i32, bands: [8]^Tile_Band, out: ^Formed, out_band: ^Tile_Band) -> ^Grid {
	assert(continent_world.ready, "continent_form() must complete before tile_form()")
	out^ = {}
	origin := [2]i32{tx*TILE_CORE + TILE_CORE/2, tz*TILE_CORE + TILE_CORE/2}
	out.island = {
		id     = -1,
		origin = origin,
		size   = f64(TILE_KEPT),
		seed   = world_seed,
	}
	bind(out)

	region.kind = "continent"
	region.on_continent = true
	region.tile_key = {tx, tz}
	region.origin = origin
	region.core_lo = {f64(tx)*TILE_CORE, f64(tz)*TILE_CORE}
	region.core_hi = region.core_lo + {TILE_CORE, TILE_CORE}
	region.size = f64(TILE_WORK)   // working size during forming; symmetrically cropped to TILE_KEPT after hydrology
	region.shape = {
		rate  = 0.0005,
		swell = world_frame.wind,
		silt  = 0.25,
		skew  = 0.1,
	}
	st := continent_strike_km(known_point(f64(origin.x), f64(origin.y)).x, known_point(f64(origin.x), f64(origin.y)).y)
	region.strike = {f64(st.x), f64(st.y)}
	landslide^ = {box = {1e9, 1e9, -1e9, -1e9}}

	// Bounded equilibrium local carving history (64 -> 32 -> 16 m, 45 kyr total):
	// carves crisp headwater gullies, spurs, and rock cliffs without drifting from Macro.
	phases := [3]Phase(f32){
		{cell = 64, years = 3000, steps = 6, uplift = 1},   // 18 kyr at 64 m (96²)
		{cell = 32, years = 2000, steps = 6, uplift = 1},   // 12 kyr at 32 m (192²)
		{cell = 16, years = 1500, steps = 8, uplift = 1},   // 12 kyr at 16 m (384²)
	}
	region.history = make([]Phase(f32), len(phases))
	copy(region.history, phases[:])

	tile_rocks_init(tx, tz)
	tile_climate_init()

	// Filter bands strictly to earlier-wave neighbours (0 -> {1, 2} -> 3) so colors 1 and 2 are
	// mutually independent and determinism never depends on caller visit order or thread schedule.
	my_wave := tile_wave(tx, tz)
	holding := Tile_Holding{tx = tx, tz = tz, core_lo = region.core_lo, core_hi = region.core_hi}
	for o, k in OFFSETS {
		ntx, ntz := tx + i32(o.x), tz + i32(o.y)
		if tile_wave(ntx, ntz) < my_wave && bands[k] != nil && bands[k].ready {
			holding.bands[k] = bands[k]
		}
	}

	g := tile_grid_init(TILE_WORK/64, 64)
	g.holding = &holding
	g.lift = 1

	if out_band != nil {
		out_band^ = {tx = tx, tz = tz}
	}

	// Run 64 -> 32 -> 16 m bounded equilibrium forming with Macro inflow injection, trunk anchoring,
	// and 4-color band pinning + quadratic held_lean.
	for p, pi in phases {
		for g.d > f32(p.cell) do g = tile_refine(g)
		g.lift = p.uplift
		floors := tile_valley_floors(g)
		defer delete(floors)
		if g.d == LAND_CELL {
			for f, c in floors {
				if f.talus <= 0 do continue
				if len(land.talus) == 0 do land.talus = make([]f32, len(floors))
				land.talus[c] = f.talus
			}
		}
		tile_held_apply(g, pi)
		// Initial route to discover valley cells along the rim, then bind Macro upstream inflows.
		tile_route(g)
		tile_compute_inflows(g)
		for _ in 0..<int(p.steps) {
			tile_route(g)
			tile_erode(g, p.years)
			tile_creep(g, p.years)
			tile_coast(g, p.years)
			tile_trunk_anchor(g, floors, 0.28)
			tile_held_apply(g, pi)
		}
		if out_band != nil {
			out_band.levels[pi] = band_level_capture(g, tx, tz)
		}
	}
	if out_band != nil do out_band.ready = true
	g.holding = nil
	return g
}

// Form only the reusable 3-level perimeter `Tile_Band` for an earlier-wave dependency tile that
// lies outside the active playable ring (skipping rivers, flora, hollows, trails, and creatures).
tile_form_band :: proc(tx, tz: i32, bands: [8]^Tile_Band, out_band: ^Tile_Band) {
	prev := here
	defer bind(prev)
	tmp := new(Formed)
	defer { tile_free(tmp); free(tmp) }
	g := tile_form_phases(tx, tz, bands, tmp, out_band)
	delete(g.open); delete(g.reached)
	g.open, g.reached = nil, nil
	grid_free(g)
}

// Form walkable 16 m continental tile `(tx, tz)` into `out`, conditioned on the Macro continent
// and earlier-color neighbour bands `bands` (indexed in OFFSETS order 0..7; pass nil for higher-color
// or ocean neighbours). If `out_band != nil`, writes this tile's reusable 3-level perimeter band.
tile_form :: proc(tx, tz: i32, bands: [8]^Tile_Band, out: ^Formed, out_band: ^Tile_Band) {
	started := time.now()
	prev := here
	defer bind(prev)
	g := tile_form_phases(tx, tz, bands, out, out_band)

	// Final routing & full-halo (384²) hydrology, climate, weathering, soil, and wide river belt carving.
	tile_route(g)
	tile_compute_inflows(g)
	tile_route(g)
	delete(g.open); delete(g.reached)
	g.open, g.reached = nil, nil

	land.n, land.at, land.grid, land.z[0] = g.n, g.at, g, g.z
	land.slid, land.lake = make([]f32, g.n*g.n), make([]u8, g.n*g.n)

	if len(g.order) > 0 {
		continental_lakes_make(g)
		tile_land_finish(g)
		pebbles_make(g)
		tile_carve_belts(g)
	}

	// Symmetrically crop 384² (6,144 m) -> 288² (4,608 m, exact 256 m margin > RIVER_REACH).
	g = tile_crop(g)

	if len(g.order) > 0 {
		// Island grids store face_land compactly. The tile already has
		// one value per cell and keeps it alive with the grid.
		g.face_land = g.face
		rivers.stream = make([]bool, g.n*g.n)
		land.mouth = make([]u16, g.n*g.n)
		rivers_trace()
		tile_plants_init()
		hollows_make()
		trails_make()
		places_make()
		creatures_make()
	} else {
		// Pure-ocean tile fallback: initialize all queried Land/Rivers slices safely.
		n := g.n
		land.slope, land.wet, land.live = make([]f32, n*n), make([]f32, n*n), make([]u64, (n*n + 63) >> 6)
		for y in 0..<n do for x in 0..<n {
			c := y*n + x
			x0, x1 := max(x - 1, 0), min(x + 1, n - 1)
			y0, y1 := max(y - 1, 0), min(y + 1, n - 1)
			dx := (g.z[y*n + x1] - g.z[y*n + x0])/(f32(max(x1 - x0, 1))*g.d)
			dz := (g.z[y1*n + x] - g.z[y0*n + x])/(f32(max(y1 - y0, 1))*g.d)
			land.slope[c] = math.hypot(dx, dz)
		}
		land.belt, land.belt_rise = make([]f32, n*n), make([]f32, n*n)
		slice.fill(land.belt, f32(NO_WATER))
		land.facing, land.hump, land.inland = make([]f32, n*n), make([]f32, n*n), make([]f32, n*n)
		land.sun, land.exposed = make([]f32, n*n), make([]f32, n*n)
		land.above, land.table, land.soil, land.valley = make([]f32, n*n), make([]f32, n*n), make([]f32, n*n), make([]f32, n*n)
		land.swell, land.surf, land.supply, land.lifted = make([]f32, n*n), make([]f32, n*n), make([]f32, n*n), make([]f32, n*n)
		land.pebble, land.mouth = make([]Mat, n*n), make([]u16, n*n)
		land.hydro, land.flow = make([]Hydrology, n*n), make([]f32, n*n)
		rn := n >> 2
		land.rain = make([]f32, rn*rn)
		slice.fill(land.rain, region.climate.rain)
		land.rained = region.climate.rain
		land.community = make([]u8, n*n)
		slice.fill(land.community, 255)
		land.age = make([]f32, n*n)
		land.flora = make([]u8, n*n)
		rivers.side = int(region.size)/BUCKET
		rivers.buckets = make([][dynamic]i32, rivers.side*rivers.side)
		rivers.stream = make([]bool, n*n)
	}

	out.seconds = time.duration_seconds(time.since(started))
	sync.atomic_store_explicit(&out.ready, true, .Release)
}

// Release all CPU memory owned by a continental tile `Formed` (including `Hollow.stage`).
tile_free :: proc(f: ^Formed) {
	if f == nil do return
	// Free heap-allocated strings owned by candidates, places, and haunt features.
	for c in f.candidates do delete(c.why)
	for p in f.places do delete(p.name)
	for feat in f.region.features do if feat.kind == .Haunt do delete(feat.measured[0].what)

	delete(f.region.history)
	delete(f.region.vents)
	delete(f.region.features)

	// land.z[0] aliases land.grid.z, which grid_free releases via g.block.
	for level in 1..<len(f.land.z) do delete(f.land.z[level])
	if f.land.grid != nil {
		grid_free(f.land.grid)
		f.land.grid = nil
	}
	delete(f.land.slope); delete(f.land.wet); delete(f.land.live)
	delete(f.land.belt); delete(f.land.belt_rise)
	delete(f.land.facing); delete(f.land.hump); delete(f.land.inland); delete(f.land.sun); delete(f.land.exposed)
	delete(f.land.above); delete(f.land.table); delete(f.land.soil)
	delete(f.land.flora); delete(f.land.community); delete(f.land.age)
	delete(f.land.valley); delete(f.land.talus); delete(f.land.slid); delete(f.land.lake)
	delete(f.land.swell); delete(f.land.surf); delete(f.land.supply); delete(f.land.lifted)
	delete(f.land.pebble); delete(f.land.mouth); delete(f.land.rain)
	delete(f.land.hydro); delete(f.land.flow)

	delete(f.rocks.beds); delete(f.rocks.floor); delete(f.rocks.drape); delete(f.rocks.bodies)

	delete(f.rivers.stream); delete(f.rivers.segments)
	for b in f.rivers.buckets do delete(b)
	delete(f.rivers.buckets)
	delete(f.rivers.fast_off); delete(f.rivers.fast_ids); delete(f.rivers.fast_segs)
	delete(f.rivers.ribbon_flow); delete(f.rivers.falls_curved); delete(f.rivers.falls_ranges)
	delete(f.rivers.ribbon); delete(f.rivers.rise); delete(f.rivers.spots); delete(f.rivers.falls); delete(f.rivers.drops)

	for h in f.hollows {
		delete(h.span)
		delete(h.stage)
	}
	delete(f.hollows)
	delete(f.pillars)

	delete(f.trails.segments)
	for b in f.trails.buckets do delete(b)
	delete(f.trails.buckets)
	delete(f.trails.going); delete(f.trails.wade); delete(f.trails.cost); delete(f.trails.worn)
	delete(f.trails.first); delete(f.trails.ford); delete(f.trails.back); delete(f.trails.seen)

	delete(f.fauna.barrier); delete(f.fauna.over); delete(f.fauna.haunts); delete(f.fauna.fish)
	delete(f.fauna.lakes); delete(f.fauna.fled)

	delete(f.candidates); delete(f.places)
	f^ = {}
}

// Release all memory owned by a reusable perimeter `Tile_Band`.
tile_band_free :: proc(b: ^Tile_Band) {
	if b == nil do return
	for &lvl in b.levels {
		for &st in lvl.strips {
			delete(st.z)
			delete(st.weathered)
			delete(st.sea)
		}
	}
	b^ = {}
}

// Pick a scenic coastal / river-valley mainland start spot deterministically from `continent_world`,
// preferring a broad continental river valley with nearby hills/mountains and a short walk to the coast.
mainland_start_spot :: proc() -> (wx, wz: f64, yaw: f32, ok: bool) {
	w := &continent_world
	if !w.ready do return
	n := w.n
	best_score := f32(-1e9)
	for j := 160; j < n - 160; j += 2 {
		for i := 160; i < n - 160; i += 2 {
			c := j*n + i
			h := w.h[c]
			if h < 12 || h > 220 || w.flow[c] < 10 || w.lake[c] > NO_LAKE*0.5 do continue
			if w.inland[c] < 0.8 || w.inland[c] > 28 do continue
			wp := world_of(macro_km(i, j, n))
			// Never pick inside an offshore island's apron.
			near_isl := false
			for &f in formed do if off_island(&f, wp.x, wp.y) < 4000 { near_isl = true; break }
			if near_isl do continue
			// A river that only clips a corner can leave no accessible
			// bank in this tile. Prefer room for the channel to turn.
			key := tile_key_at(wp.x, wp.y)
			offset := wp - [2]f64{f64(key.x) + 0.5, f64(key.y) + 0.5}*TILE_CORE
			room := f32(TILE_CORE/2 - max(abs(offset.x), abs(offset.y)))
			hi_near := h
			for dy := -5; dy <= 5; dy += 2 do for dx := -5; dx <= 5; dx += 2 {
				hi_near = max(hi_near, w.h[(j + dy)*n + (i + dx)])
			}
			relief := clamp(hi_near - h, 0, 1100)
			score := 35*math.sqrt(w.flow[c]) + 0.55*relief + 320*smoothstep(100, 1350, room) + 175*smoothstep(380, 1200, w.rain[c])
			if score > best_score {
				best_score = score
				wx, wz, ok = wp.x, wp.y, true
				if r := w.next[c]; r >= 0 {
					rx, rz := int(r)%n - i, int(r)/n - j
					yaw = f32(math.atan2(f64(rx), f64(-rz)))
				}
			}
		}
	}
	// Fallback: any dry continental land cell clear of offshore islands.
	if !ok {
		for j := 120; j < n - 120; j += 8 do for i := 120; i < n - 120; i += 8 {
			c := j*n + i
			if w.h[c] <= 10 || w.h[c] > 400 || w.lake[c] > NO_LAKE*0.5 do continue
			wp := world_of(macro_km(i, j, n))
			near_isl := false
			for &f in formed do if off_island(&f, wp.x, wp.y) < 4000 { near_isl = true; break }
			if !near_isl do return wp.x, wp.y, 0, true
		}
	}
	return
}

// ---- Visual Diagnostic: Stitched 2×2 16 m Mainland Tile Map ---------------------------------

// Render a 1024 × 1024 stitched 16 m height + hillshade + river + lake map for a 2×2 cluster
// ordered as {NW, NE, SW, SE}, placing tiny border tick marks strictly on the outer frame so the
// shared interior borders can be inspected unobstructed for seams.
tile_cluster_map :: proc(tiles: [4]^Formed, path: string) {
	CORE_N :: TILE_CORE/LAND_CELL   // 256 cells per tile core
	FULL_N :: 2*CORE_N              // 512 cells across 2×2 cores (8,192 m)
	IMG_N  :: 1024                  // 2× crisp output (1024 × 1024)
	off := TILE_CROP/LAND_CELL      // 16 cells crop offset in each 288² tile

	z := make([]f32, FULL_N*FULL_N)
	flow := make([]f32, FULL_N*FULL_N)
	belt := make([]bool, FULL_N*FULL_N)
	lake := make([]bool, FULL_N*FULL_N)
	sea := make([]bool, FULL_N*FULL_N)
	defer { delete(z); delete(flow); delete(belt); delete(lake); delete(sea) }

	z_min, z_max := f32(1e9), f32(-1e9)
	for q in 0..<4 {
		f := tiles[q]
		qx, qz := q%2, q/2
		g := f.land.grid
		n := g.n
		for y in 0..<CORE_N do for x in 0..<CORE_N {
			sc := (y + off)*n + (x + off)
			dc := (qz*CORE_N + y)*FULL_N + (qx*CORE_N + x)
			z[dc] = g.z[sc]
			flow[dc] = f.land.flow[sc]
			belt[dc] = len(f.land.belt) > 0 && f.land.belt[sc] > NO_WATER*0.5 && g.z[sc] < f.land.belt[sc]
			lake[dc] = f.land.lake[sc] > 0
			sea[dc] = g.sea[sc]
			if !sea[dc] {
				z_min = min(z_min, z[dc])
				z_max = max(z_max, z[dc])
			}
		}
	}

	pixels := make([]u8, IMG_N*IMG_N*4)
	defer delete(pixels)
	span_z := max(z_max - z_min, 1)

	for py in 0..<IMG_N do for px in 0..<IMG_N {
		x, y := px/2, py/2
		c := y*FULL_N + x
		x0, x1 := max(x - 1, 0), min(x + 1, FULL_N - 1)
		y0, y1 := max(y - 1, 0), min(y + 1, FULL_N - 1)
		dx := (z[y*FULL_N + x1] - z[y*FULL_N + x0])/(f32(max(x1 - x0, 1))*LAND_CELL)
		dz := (z[y1*FULL_N + x] - z[y0*FULL_N + x])/(f32(max(y1 - y0, 1))*LAND_CELL)
		// NW directional hillshade reveals even sub-metre elevation steps immediately.
		inv := 1/math.sqrt(dx*dx + dz*dz + 1)
		shade := clamp(0.45 + 0.65*(-dx*0.55 - dz*0.55 + 0.63)*inv, 0.18, 1.15)
		rgb: [3]f32
		switch {
		case sea[c]:
			rgb = {0.10, 0.24, 0.44}
		case lake[c]:
			rgb = {0.14, 0.46, 0.78}
		case belt[c]:
			rgb = {0.12, 0.42, 0.74}
		case:
			t := clamp((z[c] - z_min)/span_z, 0, 1)
			// Hypsometric terrain ramp (valley green -> ochre foothills -> alpine rock -> summit snow).
			if t < 0.35 do rgb = math.lerp([3]f32{0.24, 0.46, 0.22}, [3]f32{0.56, 0.52, 0.30}, t/0.35)
			else if t < 0.72 do rgb = math.lerp([3]f32{0.56, 0.52, 0.30}, [3]f32{0.48, 0.44, 0.40}, (t - 0.35)/0.37)
			else do rgb = math.lerp([3]f32{0.48, 0.44, 0.40}, [3]f32{0.90, 0.92, 0.95}, (t - 0.72)/0.28)
			rgb *= shade
			// Overlay streams/rivers smoothly by discharge.
			if flow[c] >= 0.08 {
				rw := clamp((math.log10(flow[c]) + 1.1)/3.2, 0.25, 1.0)
				rgb = math.lerp(rgb, [3]f32{0.10, 0.38, 0.78}, rw)
			}
		}
		k := (py*IMG_N + px)*4
		pixels[k + 0] = u8(clamp(rgb.x*255, 0, 255))
		pixels[k + 1] = u8(clamp(rgb.y*255, 0, 255))
		pixels[k + 2] = u8(clamp(rgb.z*255, 0, 255))
		pixels[k + 3] = 255
	}

	// Outer-margin red tick marks pointing at the exact x=512 and y=512 shared core borders (never drawn over interior!).
	for d in 0..<14 {
		for w in -1..=1 {
			for pt in ([4][2]int{{IMG_N/2 + w, d}, {IMG_N/2 + w, IMG_N - 1 - d}, {d, IMG_N/2 + w}, {IMG_N - 1 - d, IMG_N/2 + w}}) {
				k := (pt.y*IMG_N + pt.x)*4
				pixels[k + 0], pixels[k + 1], pixels[k + 2] = 235, 55, 45
			}
		}
	}
	t0 := tiles[0].region.tile_key
	write(pixels, IMG_N, 22, 16, fmt.tprintf("SEED %d 2X2 16M MAINLAND TILES (%d,%d)..(%d,%d)  8.2 KM ACROSS  ELEV %.0F..%.0F M",
		world_seed, t0.x, t0.y, t0.x + 1, t0.y + 1, z_min, z_max), 2, {255, 255, 255})
	write_png(path, pixels, IMG_N, IMG_N, false)
}
