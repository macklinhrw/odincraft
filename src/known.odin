package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:time"

// What the game keeps of the world's history (plates.odin): the known world as the history left it,
// read once the history has run, and kept on disk, since it depends only on the world's seed. The
// islands near the start and the continent they lie off are read from it (archipelago.odin).
KNOWN_N    :: 500         // samples along a side of the known world,
KNOWN_STEP :: f32(2)      // km apart
Known_Sample :: struct {
	h:       f32,   // m over the sea: the history's ground and its relief, without its volcanoes
	front:   f32,   // km past the volcanic front toward the back-arc, under 0 toward the trench; 1e4 with no trench within 700 km on the plate
	setback: f32,   // km from the trench back to the volcanic front, where there is one
	slab:    f32,   // km out from the trench on the plate going down; 1e4 if none within 150 km
	age:     f32,   // Myr, of the crust
	rising:  f32,   // mm/yr, over the history's last step
	thick:   f32,   // km of crust
	row:     u8,    // its row in PLATE_SETTINGS
	plate:   u8,    // the plate it rides
	cont:    bool,  // continental crust
}
Known_Vent :: struct {
	at:          [2]f32,   // km east and south of the known world's middle
	arc:         bool,     // on an arc's volcanic front; otherwise over a hotspot
	spot:        i16,      // the hotspot that built it
	born, last:  f32,      // Myr ago it began, and last erupted
	built, top:  f32,      // m it stands over the ground it was built on, and its top over the sea
}
Known_Hotspot :: struct { at: [2]f32, spot: i16 }
Known :: struct {
	seed:                u32,
	centre, east, north: [3]f32,   // the known world's middle on the planet, and its axes
	samples:             []Known_Sample,
	vents:               [dynamic]Known_Vent,
	hotspots:            [dynamic]Known_Hotspot,   // alive today
	// Made from the above once read (known_finish):
	mass:                []i32,                 // each sample's land mass, from 1, or 0 under the sea
	masses:              [dynamic]Known_Mass,
	inland:              []f32,                 // km behind the coast of land larger than a region; under 0, out to sea from it
	chains:              [dynamic][2][2]f32,    // the hotspots' tracks, as segments from each volcano to the next older
	feet:                [VENT_N*VENT_N][dynamic]i32,   // the volcanoes whose foot reaches each square of the known world,
	tracks:              [VENT_N*VENT_N][dynamic]i32,   // and the tracks within a square of it
	past:                [][PAST]f32,           // each cell of the regional history: how fast its crust rose over its last steps (regional_past)
	took, regional_took: f64,                   // seconds the history and its reading took, and of it the regional history, when not read back
}
Known_Mass :: struct { area: f32, top: int, large: bool }   // km²; its highest sample; larger than a region could hold, or cut by the known world's edge
known: Known

VENT_N :: 50   // squares along a side of the known world that its volcanoes and tracks are filed in, 20 km each

// km a volcano's foot reaches from its top, as the known world's map draws it.
foot :: proc(v: Known_Vent) -> f32 { return v.built/(1000*(0.2 if v.arc else 0.09)) }
vent_square :: proc(at: [2]f32) -> [2]int { return {int((at.x + WINDOW/2)/(WINDOW/VENT_N)), int((at.y + WINDOW/2)/(WINDOW/VENT_N))} }

// A land mass of more than this many km² is land larger than an island a region forms: it is not
// formed yet (step 21), and stands in the record as the continent's.
LARGE :: f32(400)

// A point of the planet as km east and south of the known world's middle.
window_of :: proc(p: [3]f32) -> [2]f32 {
	q := p/linalg.dot(p, globe.window) - globe.window
	return {linalg.dot(q, globe.east), -linalg.dot(q, globe.north)}*PLANET
}

// Smooth three-band domain warp (km) applied when sampling the 6 km regional grid into the 2 km
// known world, breaking residual 6 km grid axes while staying strictly invertible (max |∇| < 0.64).
known_warp :: proc(e, s: f32) -> [2]f32 {
	x, z := f64(e), f64(s)
	dx := 17.0*fbm(x, z, 155, 0, 2, world_seed + 101) + 6.5*fbm(x, z, 54, 0, 2, world_seed + 103) + 2.0*fbm(x, z, 18, 0, 2, world_seed + 105)
	dz := 17.0*fbm(x, z, 155, 0, 2, world_seed + 102) + 6.5*fbm(x, z, 54, 0, 2, world_seed + 104) + 2.0*fbm(x, z, 18, 0, 2, world_seed + 106)
	return {dx, dz}
}

// Inverse of known_warp by fixed-point iteration, so vents and hotspots stay aligned with the
// warped volcanic front, trenches and swells.
known_unwarp :: proc(y: [2]f32) -> [2]f32 {
	x := y
	for _ in 0..<10 do x = y - known_warp(x.x, x.y)
	return x
}

// Multifractal ridged noise in 0..1 with per-octave domain rotation to avoid axis alignment.
ridge2 :: proc(x, z, wl: f64, octaves: int, seed: u32) -> f32 {
	sum, amp, total, weight: f32 = 0, 1, 0, 1
	px, pz, w := x, z, wl
	for i in 0..<octaves {
		v, _, _ := noise(px/w, pz/w, seed + u32(i))
		r := 1 - abs(v*2 - 1)
		r = r*r*weight
		weight = clamp(r*1.6, 0.25, 1)
		sum += amp*r
		total += amp
		amp *= 0.5
		w *= 0.5
		px, pz = 0.8*px - 0.6*pz, 0.6*px + 0.8*pz
	}
	return sum/total
}

catmull_weights :: proc(t: f32) -> [4]f32 {
	t2 := t*t
	t3 := t2*t
	return {-0.5*t + t2 - 0.5*t3, 1 - 2.5*t2 + 1.5*t3, 0.5*t + 2*t2 - 1.5*t3, -0.5*t2 + 0.5*t3}
}

bspline_weights :: proc(t: f32) -> [4]f32 {
	om := 1 - t
	t2 := t*t
	t3 := t2*t
	return {om*om*om/6, (3*t3 - 6*t2 + 4)/6, (-3*t3 + 3*t2 + 3*t + 1)/6, t3/6}
}

sample_bicubic :: proc(vals: []f32, W, H: int, u, v, overshoot: f32) -> f32 {
	i0 := clamp(int(math.floor(u)), 0, W - 2)
	j0 := clamp(int(math.floor(v)), 0, H - 2)
	wx := catmull_weights(clamp(u - f32(i0), 0, 1))
	wy := catmull_weights(clamp(v - f32(j0), 0, 1))
	sum: f32
	for dj in -1..=2 {
		y := clamp(j0 + dj, 0, H - 1)
		row: f32
		for di in -1..=2 {
			x := clamp(i0 + di, 0, W - 1)
			row += wx[di + 1]*vals[y*W + x]
		}
		sum += wy[dj + 1]*row
	}
	v00, v10 := vals[j0*W + i0], vals[j0*W + i0 + 1]
	v01, v11 := vals[(j0 + 1)*W + i0], vals[(j0 + 1)*W + i0 + 1]
	lo := min(min(v00, v10), min(v01, v11)) - overshoot
	hi := max(max(v00, v10), max(v01, v11)) + overshoot
	return clamp(sum, lo, hi)
}

binomial_smooth :: proc(dst, src: []f32, W, H: int) {
	for y in 0..<H do for x in 0..<W {
		xm, xp := max(x - 1, 0), min(x + 1, W - 1)
		ym, yp := max(y - 1, 0), min(y + 1, H - 1)
		dst[y*W + x] = (
			src[ym*W + xm] + 2*src[ym*W + x] + src[ym*W + xp] +
			2*src[y*W + xm] + 4*src[y*W + x] + 2*src[y*W + xp] +
			src[yp*W + xm] + 2*src[yp*W + x] + src[yp*W + xp])/16
	}
}

@(private="file")
Known_Prep :: struct {
	rh, rth, rsmash:       []f32,
	rst_x, rst_y, rst_m:   []f32,   // smoothed double-angle tectonic strike tensor (cos 2θ, sin 2θ, weight)
	rrow:                  []u8,
}
@(private="file")
known_prep: Known_Prep

// Read the known world from the regional history that has just run (regional_history), pre-smoothing
// the 6 km regional grid, resampling through a smooth domain warp with bicubic height and C2
// B-spline plate-consistent fields, synthesizing strike-aligned geological relief, and tapering any
// border-approaching continent into a natural continental margin inside the 1,000 km world.
known_read :: proc() {
	r := &regional
	// Resolve generation tags once before sampling the regional fields.
	for f in ([3]Globe_Field{.Front, .Slab, .Smash}) {
		valid := u32(r.exp_gen[f]*4) << SPREAD_SHIFT
		for &v in r.df[f] do if v.tag < valid do v.dist = 1e9
	}
	k := &known
	k^ = {seed = world_seed, centre = r.window, east = r.east, north = r.north, samples = make([]Known_Sample, KNOWN_N*KNOWN_N), past = regional_past()}
	globe = r
	defer globe = &planet

	RN :: REGION_N
	NC :: RN*RN
	rh := make([]f32, NC)
	rth := make([]f32, NC)
	rsmash := make([]f32, NC)
	rst_x := make([]f32, NC)
	rst_y := make([]f32, NC)
	rst_m := make([]f32, NC)
	rtmp := make([]f32, NC)
	rrow := make([]u8, NC)
	defer {
		delete(rh); delete(rth); delete(rsmash)
		delete(rst_x); delete(rst_y); delete(rst_m); delete(rtmp); delete(rrow)
		known_prep = {}
	}
	for c in 0..<NC {
		rh[c] = r.h[c] - r.sea
		rth[c] = r.thick[c]
		rsmash[c] = smoothstep(320, 0, r.df[.Smash][c].dist) if r.df[.Smash][c].dist < 1e8 else 0
		rrow[c] = u8(setting_row(c))
	}
	// Three passes of 3x3 binomial smoothing (σ = 7.3 km) remove residual 6 km grid staircases and
	// harsh 1-cell suture scarps while preserving all tectonic mountain belts, basins and shelves.
	binomial_smooth(rtmp, rh, RN, RN)
	binomial_smooth(rh, rtmp, RN, RN)
	binomial_smooth(rtmp, rh, RN, RN)
	copy(rh, rtmp)
	binomial_smooth(rtmp, rth, RN, RN)
	binomial_smooth(rth, rtmp, RN, RN)
	binomial_smooth(rtmp, rsmash, RN, RN)
	copy(rsmash, rtmp)

	// Build a branch-cut-free double-angle strike tensor from smoothed crustal thickness and arc
	// front gradients so orogenic mountain ridges run coherently along mountain belts and margins.
	for y in 0..<RN do for x in 0..<RN {
		xm, xp := max(x - 1, 0), min(x + 1, RN - 1)
		ym, yp := max(y - 1, 0), min(y + 1, RN - 1)
		c := y*RN + x
		gx := (rth[y*RN + xp] - rth[y*RN + xm])*0.5
		gy := (rth[yp*RN + x] - rth[ym*RN + x])*0.5
		// Also include volcanic-arc gradient where present, scaled to match thickness gradient units.
		if f := r.df[.Front][c].dist; f < 400 && f > -400 {
			fl, fr := r.df[.Front][y*RN + xm].dist, r.df[.Front][y*RN + xp].dist
			fu, fd := r.df[.Front][ym*RN + x].dist, r.df[.Front][yp*RN + x].dist
			if fl < 1e8 && fr < 1e8 && fu < 1e8 && fd < 1e8 {
				fgx, fgy := (fr - fl)*0.04, (fd - fu)*0.04
				gx += fgx; gy += fgy
			}
		}
		mag2 := gx*gx + gy*gy
		// Rotate gradient 90° to get strike, then double angle: (gy² - gx², -2*gx*gy).
		rst_x[c] = gy*gy - gx*gx
		rst_y[c] = -2*gx*gy
		rst_m[c] = mag2
	}
	for _ in 0..<4 {
		binomial_smooth(rtmp, rst_x, RN, RN); copy(rst_x, rtmp)
		binomial_smooth(rtmp, rst_y, RN, RN); copy(rst_y, rtmp)
		binomial_smooth(rtmp, rst_m, RN, RN); copy(rst_m, rtmp)
	}
	known_prep = {rh = rh, rth = rth, rsmash = rsmash, rst_x = rst_x, rst_y = rst_y, rst_m = rst_m, rrow = rrow}

	crew_run(KNOWN_N*KNOWN_N, proc(id, lo, hi: int) {
		r := &regional
		kp := &known_prep
		RN :: REGION_N
		// Three 60°-spaced orientations for branch-cut-free cos⁴ strike-aligned mountain ridges.
		COS_A := [3]f32{1.0, 0.5, -0.5}
		SIN_A := [3]f32{0.0, 0.8660254, 0.8660254}
		COS_2A := [3]f32{1.0, -0.5, -0.5}
		SIN_2A := [3]f32{0.0, 0.8660254, -0.8660254}
		COS_4A := [3]f32{1.0, -0.5, -0.5}
		SIN_4A := [3]f32{0.0, -0.8660254, 0.8660254}

		for i in lo..<hi {
			e, s := (f32(i%KNOWN_N) + 0.5)*KNOWN_STEP - WINDOW/2, (f32(i/KNOWN_N) + 0.5)*KNOWN_STEP - WINDOW/2
			w := known_warp(e, s)
			we, ws := e + w.x, s + w.y
			u := clamp((we + REGION_SIDE/2)/REGION_KM - 0.5, 1, f32(RN - 3))
			v := clamp((ws + REGION_SIDE/2)/REGION_KM - 0.5, 1, f32(RN - 3))
			i0, j0 := int(math.floor(u)), int(math.floor(v))
			bwx := bspline_weights(u - f32(i0))
			bwy := bspline_weights(v - f32(j0))

			// Vote winning plate using C2 B-spline weights over the 4x4 regional neighborhood so
			// plate boundaries are smooth curves rather than 6 km stair-steps.
			plates: [16]u8
			pw: [16]f32
			np := 0
			for dj in -1..=2 {
				y := j0 + dj
				wy := bwy[dj + 1]
				for di in -1..=2 {
					c := y*RN + i0 + di
					wt := wy*bwx[di + 1]
					pl := r.plate[c]
					found := false
					for m in 0..<np do if plates[m] == pl { pw[m] += wt; found = true; break }
					if !found { plates[np], pw[np] = pl, wt; np += 1 }
				}
			}
			best_p := 0
			for m in 1..<np do if pw[m] > pw[best_p] || pw[m] == pw[best_p] && plates[m] < plates[best_p] do best_p = m
			plate := plates[best_p]

			// Blend plate-local tectonic fields across cells riding the winning plate.
			front_s, front_w, setback_s: f32
			slab_s, slab_w: f32
			rise_s, age_s, cont_w, all_w: f32
			stx, sty, stm, smash_s: f32
			row_w: [len(PLATE_SETTINGS)]f32
			for dj in -1..=2 {
				y := j0 + dj
				wy := bwy[dj + 1]
				for di in -1..=2 {
					c := y*RN + i0 + di
					wt := wy*bwx[di + 1]
					stx += wt*kp.rst_x[c]
					sty += wt*kp.rst_y[c]
					stm += wt*kp.rst_m[c]
					smash_s += wt*kp.rsmash[c]
					cr := Crust{plate = r.plate[c], cont = r.cont[c], born = r.born[c]}
					if cr.plate != plate do continue
					all_w += wt
					if cr.cont do cont_w += wt
					age_s += wt*(r.t - cr.born)
					rise_s += wt*r.rose[c]
					row_w[kp.rrow[c]] += wt
					if fv := r.df[.Front][c].dist; fv < 1e8 {
						front_s += wt*fv
						setback_s += wt*arc_front(i32(r.df[.Front][c].tag & SPREAD_FROM_MASK))
						front_w += wt
					}
					if sv := r.df[.Slab][c].dist; sv < 1e8 {
						slab_s += wt*sv
						slab_w += wt
					}
				}
			}

			o := &known.samples[i]
			o.plate = plate
			o.cont = cont_w >= 0.5*all_w
			o.age = age_s/all_w
			o.rising = rise_s/(all_w*1000)
			o.front = front_s/front_w if front_w > 0.35*all_w else 1e4
			o.setback = setback_s/front_w if front_w > 0.35*all_w else 200
			o.slab = slab_s/slab_w if slab_w > 0.35*all_w else 1e4
			best_row := 0
			for m in 1..<len(PLATE_SETTINGS) do if row_w[m] > row_w[best_row] do best_row = m
			o.row = u8(best_row)

			h_base := sample_bicubic(kp.rh, RN, RN, u, v, 80)
			thick_base := sample_bicubic(kp.rth, RN, RN, u, v, 1.5)
			o.thick = thick_base

			// C1-continuous Earth hypsometric shaping: preserves broad continental coastal plains and
			// interior basins (0..650 m) without creating artificially flat wide outer shelves,
			// amplifies thickened orogens into true 3-4.3 km alpine belts, and gently tapers broad
			// 32 km massif bulges above 1,650 m before Stage 1-3 uplift & incision.
			h_hypso := h_base*(0.66 + 0.34*smoothstep(750, 2500, h_base)) if h_base > 0 else h_base*(0.37 + 0.63*smoothstep(-350, -2500, h_base))
			if h_hypso > 1600 do h_hypso = 1600 + (h_hypso - 1600)*0.32

			// Allow true continental margins to extend naturally to 1-2 window edges (like real
			// PNW and Patagonia — continent.odin routes continental edge exits cleanly via MACRO_OUT).
			// Apply only a gentle noise-amplitude fade in the outermost 2% border so no noise spike
			// touches row 0/499.
			ex, sz := f64(e), f64(s)
			nx, ny := e/(WINDOW/2), s/(WINDOW/2)
			r_edge := max(abs(nx), abs(ny))
			edge_fade := 1 - smoothstep(0.95, 0.995, r_edge)

			// Multi-scale geologically-grounded relief in continuous world km coordinates
			// (no per-cell quaternion seams): flat broad sedimentary basins/coastal plains,
			// strike-aligned folded orogenic belts, and realistic fractal coasts (not Swiss-cheese).
			land_w := smoothstep(-750, 120, h_hypso)*edge_fade
			shelf_w := smoothstep(-2200, -150, h_hypso)*edge_fade
			basin_n := fbm(ex, sz, 270, 0, 3, world_seed + 201)
			upland_n := fbm(ex, sz, 150, 0, 3, world_seed + 205)
			// Keep sedimentary basins and coastal plains broad and genuinely low-relief (<1° plains).
			plain_w := land_w*(1 - smoothstep(35, 42, o.thick))
			relief := plain_w*(75*basin_n + 30*upland_n)

			// Tectonic mountain-building weight: active collisions, volcanic cordilleras, thickened
			// crust and uplifting belts, plus eroded ancient fold-belt spines across upland cratons.
			ancient_hi := smoothstep(0.24, 0.72, basin_n + 0.55*upland_n)*land_w*0.16
			orogen := clamp(
				smoothstep(35.0, 46.5, o.thick)*0.95 +
				0.55*smash_s*land_w +
				0.50*smoothstep(95, 0, abs(o.front))*f32(int(o.cont))*edge_fade +
				0.35*smoothstep(0.20, 1.1, o.rising)*land_w +
				ancient_hi,
				0, 1.25,
			)
			if orogen > 0.01 {
				st_len := math.hypot(stx, sty)
				aniso := clamp(st_len/(stm + 0.06), 0, 1)
				u2 := stx/st_len if st_len > 1e-6 else 0
				v2 := sty/st_len if st_len > 1e-6 else 0
				c2, s2 := u2*aniso, v2*aniso
				a2 := aniso*aniso
				c4, s4 := (2*u2*u2 - 1)*a2, (2*u2*v2)*a2
				// Organic bend warp keeps folded mountain belts curved rather than straight.
				be := ex + f64(18*fbm(ex, sz, 115, 0, 2, world_seed + 211))
				bs := sz + f64(18*fbm(ex, sz, 115, 0, 2, world_seed + 212))
				strike_ridge: f32
				w_total: f32
				for k in 0..<3 {
					cos2 := c2*COS_2A[k] + s2*SIN_2A[k]
					cos4 := c4*COS_4A[k] + s4*SIN_4A[k]
					wk := 0.375 + 0.5*cos2 + 0.125*cos4
					along := be*f64(COS_A[k]) + bs*f64(SIN_A[k])
					across := -be*f64(SIN_A[k]) + bs*f64(COS_A[k])
					rk := ridge2(along*0.36, across, 48, 4, world_seed + 220 + u32(k)*11)
					strike_ridge += wk*rk
					w_total += wk
				}
				strike_ridge /= w_total
				spur := ridge2(be, bs, 18, 4, world_seed + 260)
				relief += orogen*(260*(math.pow(max(strike_ridge, 0), 1.12) - 0.30) + 230*(spur - 0.42))
			}

			// Realistic fractal coastlines modulated by tectonic regime without over-fragmenting
			// interior landmasses into narrow Swiss-cheese strips (keeps compactness ~2.5-4.5 and
			// preserves full continental drainage density).
			ce := ex + f64(14*fbm(ex, sz, 85, 0, 2, world_seed + 271))
			cs := sz + f64(14*fbm(ex, sz, 85, 0, 2, world_seed + 272))
			coast_band := math.exp(-math.pow((h_hypso + 35)/680, 2))*edge_fade
			gulf_n := fbm(ce, cs, 175, 0, 2, world_seed + 277)
			coast_n := fbm(ce, cs, 88, 0, 5, world_seed + 281)
			abyss_n := fbm(ex, sz, 150, 0, 3, world_seed + 289)
			fine_n := fbm(ex, sz, 14, 0, 3, world_seed + 295)
			trench_calm := smoothstep(0, 120, o.slab)
			active_coast := smoothstep(0.14, 0.72, o.rising)*195
			relief += coast_band*(72*gulf_n + 72*coast_n + active_coast) + 40*shelf_w*coast_n + 135*(1 - shelf_w)*trench_calm*abyss_n + (10*land_w + 105*orogen + 10)*fine_n

			o.h = h_hypso + relief
		}
	})
	for v in r.volcanoes do if !v.gone && v.built > 0 && km(v.at, r.window) < WINDOW {
		at := known_unwarp(window_of(v.at))
		if abs(at.x) > WINDOW/2 - 15 || abs(at.y) > WINDOW/2 - 15 do continue
		base := known_height_at(at)
		append(&k.vents, Known_Vent{at = at, arc = v.arc, spot = v.spot, born = -v.born, last = -v.last, built = v.built, top = base + v.built})
	}
	for h, i in r.hotspots do if r.t >= h.from && r.t < h.until && km(h.at, r.window) < WINDOW {
		at := known_unwarp(window_of(h.at))
		if abs(at.x) <= WINDOW/2 - 10 && abs(at.y) <= WINDOW/2 - 10 do append(&k.hotspots, Known_Hotspot{at, i16(i)})
	}
}

// The four cells of the regional history round a point of the known world, km east and south of
// its middle, and their shares.
square :: proc(e, s: f32) -> (cells: [4]i32, share: [4]f32) {
	u, v := (e + REGION_SIDE/2)/REGION_KM - 0.5, (s + REGION_SIDE/2)/REGION_KM - 0.5
	i, j := clamp(int(math.floor(u)), 0, REGION_N - 2), clamp(int(math.floor(v)), 0, REGION_N - 2)
	fx, fy := clamp(u - f32(i), 0, 1), clamp(v - f32(j), 0, 1)
	c := i32(j*REGION_N + i)
	return {c, c + 1, c + REGION_N, c + REGION_N + 1}, {(1 - fx)*(1 - fy), fx*(1 - fy), (1 - fx)*fy, fx*fy}
}

// How fast the crust at a point of the known world rose over each of the regional history's last
// PAST steps, newest first, mm/yr.
past_at :: proc(at: [2]f32) -> (rates: [PAST]f32) {
	w := at + known_warp(at.x, at.y)
	cells, share := square(w.x, w.y)
	for c, j in cells do rates += share[j]*known.past[c]
	return
}

// What is made from the samples once they are read: the land masses, how far each place lies
// behind the coast of land larger than a region, and the hotspots' tracks.
known_finish :: proc() {
	k := &known
	N :: KNOWN_N
	k.mass, k.inland = make([]i32, N*N), make([]f32, N*N)
	stack := make([dynamic]int, context.temp_allocator)
	for start in 0..<N*N do if k.samples[start].h > 0 && k.mass[start] == 0 {
		append(&k.masses, Known_Mass{top = start})
		id := i32(len(k.masses))
		m := &k.masses[id - 1]
		k.mass[start] = id
		append(&stack, start)
		for len(stack) > 0 {
			c := pop(&stack)
			m.area += KNOWN_STEP*KNOWN_STEP
			if k.samples[c].h > k.samples[m.top].h do m.top = c
			x, y := c%N, c/N
			if x == 0 || y == 0 || x == N - 1 || y == N - 1 do m.large = true
			for d in ([4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) {
				nx, ny := x + d.x, y + d.y
				if nx < 0 || ny < 0 || nx >= N || ny >= N do continue
				if n := ny*N + nx; k.samples[n].h > 0 && k.mass[n] == 0 { k.mass[n] = id; append(&stack, n) }
			}
		}
		m.large ||= m.area > LARGE
	}
	// km to the coast of large land, by two sweeps of the grid, then signed: over 0 on that land.
	on := proc(k: ^Known, c: int) -> bool { return k.mass[c] > 0 && k.masses[k.mass[c] - 1].large }
	for c in 0..<N*N {
		k.inland[c] = 1e4
		x, y := c%N, c/N
		for d in ([4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do if nx, ny := x + d.x, y + d.y; nx >= 0 && ny >= 0 && nx < N && ny < N && on(k, ny*N + nx) != on(k, c) do k.inland[c] = 0.5*KNOWN_STEP
	}
	steps := [4][3]f32{{-1, 0, 1}, {0, -1, 1}, {-1, -1, math.SQRT_TWO}, {1, -1, math.SQRT_TWO}}
	for pass in 0..<2 {
		for i in 0..<N*N {
			c := i if pass == 0 else N*N - 1 - i
			x, y := c%N, c/N
			for s in steps {
				dx, dy := int(s.x) if pass == 0 else -int(s.x), int(s.y) if pass == 0 else -int(s.y)
				if nx, ny := x + dx, y + dy; nx >= 0 && ny >= 0 && nx < N do if ny < N do k.inland[c] = min(k.inland[c], k.inland[ny*N + nx] + s.z*KNOWN_STEP)
			}
		}
	}
	for c in 0..<N*N do if !on(k, c) do k.inland[c] = -k.inland[c]
	// Each volcano filed in every square its foot reaches.
	for v, i in k.vents {
		lo, hi := vent_square(v.at - foot(v)), vent_square(v.at + foot(v))
		for y in max(lo.y, 0)..=min(hi.y, VENT_N - 1) do for x in max(lo.x, 0)..=min(hi.x, VENT_N - 1) do append(&k.feet[y*VENT_N + x], i32(i))
	}
	// Each hotspot's volcanoes, youngest first from the hotspot itself, joined where they lie close
	// enough to be one track.
	for spot in i16(0)..<i16(64) {
		chain := make([dynamic]Known_Vent, context.temp_allocator)
		for h in k.hotspots do if h.spot == spot do append(&chain, Known_Vent{at = h.at, born = -1})
		for v in k.vents do if !v.arc && v.spot == spot do append(&chain, v)
		for i in 1..<len(chain) do for j := i; j > 0 && chain[j].born < chain[j - 1].born; j -= 1 do chain[j], chain[j - 1] = chain[j - 1], chain[j]
		for i in 1..<len(chain) do if linalg.length(chain[i].at - chain[i - 1].at) < 150 do append(&k.chains, [2][2]f32{chain[i - 1].at, chain[i].at})
	}
	for c, i in k.chains {
		lo, hi := vent_square(linalg.min(c[0], c[1])) - 2, vent_square(linalg.max(c[0], c[1])) + 2
		for y in max(lo.y, 0)..=min(hi.y, VENT_N - 1) do for x in max(lo.x, 0)..=min(hi.x, VENT_N - 1) do append(&k.tracks[y*VENT_N + x], i32(i))
	}
}

// Clamped Catmull-Rom bicubic elevation over known.samples (smooth at 1 km and 512 m scales).
known_height_at :: proc(at: [2]f32) -> f32 {
	if !(abs(at.x) <= WINDOW/2 && abs(at.y) <= WINDOW/2) do return -5000
	u := clamp((at.x + WINDOW/2)/KNOWN_STEP - 0.5, 0, f32(KNOWN_N - 1))
	v := clamp((at.y + WINDOW/2)/KNOWN_STEP - 0.5, 0, f32(KNOWN_N - 1))
	i0 := clamp(int(math.floor(u)), 0, KNOWN_N - 2)
	j0 := clamp(int(math.floor(v)), 0, KNOWN_N - 2)
	wx := catmull_weights(clamp(u - f32(i0), 0, 1))
	wy := catmull_weights(clamp(v - f32(j0), 0, 1))
	sum: f32
	for dj in -1..=2 {
		y := clamp(j0 + dj, 0, KNOWN_N - 1)
		row: f32
		for di in -1..=2 {
			x := clamp(i0 + di, 0, KNOWN_N - 1)
			row += wx[di + 1]*known.samples[y*KNOWN_N + x].h
		}
		sum += wy[dj + 1]*row
	}
	v00, v10 := known.samples[j0*KNOWN_N + i0].h, known.samples[j0*KNOWN_N + i0 + 1].h
	v01, v11 := known.samples[(j0 + 1)*KNOWN_N + i0].h, known.samples[(j0 + 1)*KNOWN_N + i0 + 1].h
	lo := min(min(v00, v10), min(v01, v11)) - 40
	hi := max(max(v00, v10), max(v01, v11)) + 40
	return clamp(sum, lo, hi)
}

// The known world's samples at a point, km east and south of its middle, bicubic in height and
// smoothly blended in its tectonic fields; out of it, the open ocean.
known_depth_at :: #force_inline proc(at: [2]f32) -> f32 {
	u, v := (at.x + WINDOW/2)/KNOWN_STEP - 0.5, (at.y + WINDOW/2)/KNOWN_STEP - 0.5
	if !(u >= 0 && v >= 0 && u <= KNOWN_N - 1 && v <= KNOWN_N - 1) do return 5000
	i, j := min(int(u), KNOWN_N - 2), min(int(v), KNOWN_N - 2)
	fx, fy := u - f32(i), v - f32(j)
	row0 := j*KNOWN_N + i
	row1 := row0 + KNOWN_N
	samples := known.samples
	h: f32
	h += ((1 - fx)*(1 - fy))*samples[row0].h
	h += (fx*(1 - fy))*samples[row0 + 1].h
	h += ((1 - fx)*fy)*samples[row1].h
	h += (fx*fy)*samples[row1 + 1].h
	return max(-h, 0)
}

// Fast inland-only bilinear read of `known.inland` at km point `at`, bit-identical to known_at(at).inland.
known_inland_at :: #force_inline proc(at: [2]f32) -> f32 {
	u, v := (at.x + WINDOW/2)/KNOWN_STEP - 0.5, (at.y + WINDOW/2)/KNOWN_STEP - 0.5
	if !(u >= 0 && v >= 0 && u <= KNOWN_N - 1 && v <= KNOWN_N - 1) do return -1e4
	i, j := min(int(u), KNOWN_N - 2), min(int(v), KNOWN_N - 2)
	fx, fy := u - f32(i), v - f32(j)
	row0 := j*KNOWN_N + i
	row1 := row0 + KNOWN_N
	inlands := known.inland
	inland: f32
	inland += ((1 - fx)*(1 - fy))*inlands[row0]
	inland += (fx*(1 - fy))*inlands[row0 + 1]
	inland += ((1 - fx)*fy)*inlands[row1]
	inland += (fx*fy)*inlands[row1 + 1]
	return inland
}

// The known world's samples at a point, km east and south of its middle, blended between the four
// round it; out of it, the open ocean.
known_at :: proc(at: [2]f32) -> (o: Known_Sample, inland: f32) {
	if !(abs(at.x) <= WINDOW/2 && abs(at.y) <= WINDOW/2) do return {h = -5000, front = 1e4, setback = 200, slab = 1e4, age = 100, row = u8(len(PLATE_SETTINGS) - 1)}, -1e4
	u := clamp((at.x + WINDOW/2)/KNOWN_STEP - 0.5, 0, f32(KNOWN_N - 1))
	v := clamp((at.y + WINDOW/2)/KNOWN_STEP - 0.5, 0, f32(KNOWN_N - 1))
	i, j := min(int(u), KNOWN_N - 2), min(int(v), KNOWN_N - 2)
	fx, fy := u - f32(i), v - f32(j)
	share := [4]f32{(1 - fx)*(1 - fy), fx*(1 - fy), (1 - fx)*fy, fx*fy}
	idx := [4]int{j*KNOWN_N + i, j*KNOWN_N + i + 1, (j + 1)*KNOWN_N + i, (j + 1)*KNOWN_N + i + 1}
	over, slab: [3]f32   // front, setback and weight, where the plate is over a slab; slab and weight before a trench
	p_ids: [4]u8
	p_w: [4]f32
	np := 0
	for c, q in idx {
		s := known.samples[c]
		o.age += share[q]*s.age
		o.rising += share[q]*s.rising
		o.thick += share[q]*s.thick
		inland += share[q]*known.inland[c]
		if s.front < 1e3 do over += share[q]*[3]f32{s.front, s.setback, 1}
		if s.slab < 1e3 do slab += share[q]*[3]f32{s.slab, 0, 1}
		found := false
		for m in 0..<np do if p_ids[m] == s.plate { p_w[m] += share[q]; found = true; break }
		if !found { p_ids[np], p_w[np] = s.plate, share[q]; np += 1 }
	}
	o.h = known_height_at(at)
	o.front, o.setback = 1e4, 200
	if over.z > 0.5 do o.front, o.setback = over.x/over.z, over.y/over.z
	o.slab = slab.x/slab.z if slab.z > 0.5 else 1e4
	best_p := 0
	for m in 1..<np do if p_w[m] > p_w[best_p] || p_w[m] == p_w[best_p] && p_ids[m] < p_ids[best_p] do best_p = m
	o.plate = p_ids[best_p]
	near := known.samples[idx[int(fx > 0.5) + 2*int(fy > 0.5)]]
	if near.plate != o.plate {
		best_q := 0
		best_s: f32 = -1
		for c, q in idx do if known.samples[c].plate == o.plate && share[q] > best_s { best_s, best_q = share[q], q }
		near = known.samples[idx[best_q]]
	}
	o.row, o.cont = near.row, near.cont
	return
}

// km from the nearest hotspot's track, exact within 40 km; 1e4 with none within reach.
track_at :: proc(at: [2]f32) -> f32 {
	d := f32(1e4)
	q := vent_square(at)
	if q.x < 0 || q.y < 0 || q.x >= VENT_N || q.y >= VENT_N do return d
	for i in known.tracks[q.y*VENT_N + q.x] {
		a, b := known.chains[i][0], known.chains[i][1]
		t := clamp(linalg.dot(at - a, b - a)/max(linalg.dot(b - a, b - a), 1e-6), 0, 1)
		d = min(d, linalg.length(at - linalg.lerp(a, b, t)))
	}
	return d
}

// Myr since the land at a point was made: on a volcano's foot, since it was built over its
// hotspot, or since an arc's vent last erupted, and half a million years more, the young cone's
// own, which the regional history's steps of 0.5 Myr cannot tell; elsewhere the crust's age. And
// Myr since the volcano whose foot it lies on began, 1e4 on none.
age_at :: proc(at: [2]f32, crust: f32) -> (age, vent: f32) {
	v, on := vent_under(at)
	if !on do return crust, 1e4
	return v.last + 0.5 if v.arc else v.born, v.born
}

// The volcano whose foot a point of the known world lies on, the nearest its top by its foot's reach.
vent_under :: proc(at: [2]f32) -> (v: Known_Vent, on: bool) {
	best := f32(1)
	if q := vent_square(at); q.x >= 0 && q.y >= 0 && q.x < VENT_N && q.y < VENT_N do for i in known.feet[q.y*VENT_N + q.x] {
		w := known.vents[i]
		if d := linalg.length(w.at - at)/foot(w); d < best do best, v, on = d, w, true
	}
	return
}

// Where the known world of the world's seed is kept: beside the game, named by the seed and by what
// made it, so a change to the history or its reading makes it again.
known_path :: proc() -> string {
	PLATES_SOURCE :: #load_hash("plates.odin", "fnv32a")
	KNOWN_SOURCE :: #load_hash("known.odin", "fnv32a")
	helpers := hash(12345, 678, 9) ~ transmute(u32)smoothstep(0, 1, 0.3)   // the noise's hash and blend, which live elsewhere
	return fmt.tprintf("%s/worlds/known-%d-%08x.bin", os.dir(os.args[0]), world_seed, u32(PLATES_SOURCE) ~ u32(KNOWN_SOURCE) ~ helpers*16777619)
}

Known_Header :: struct { magic, seed: u32, samples, vents, hotspots, past: i32, centre, east, north: [3]f32 }
KNOWN_MAGIC :: 0x4b4e5730   // "0WNK"

known_save :: proc(path: string) {
	k := &known
	h := Known_Header{KNOWN_MAGIC, k.seed, i32(len(k.samples)), i32(len(k.vents)), i32(len(k.hotspots)), i32(len(k.past)), k.centre, k.east, k.north}
	total_bytes := size_of(Known_Header) + len(k.samples)*size_of(Known_Sample) + len(k.vents)*size_of(Known_Vent) + len(k.hotspots)*size_of(Known_Hotspot) + len(k.past)*size_of([PAST]f32)
	out := make([dynamic]u8, 0, total_bytes, context.temp_allocator)
	append(&out, ..mem.ptr_to_bytes(&h))
	append(&out, ..mem.slice_to_bytes(k.samples))
	append(&out, ..mem.slice_to_bytes(k.vents[:]))
	append(&out, ..mem.slice_to_bytes(k.hotspots[:]))
	append(&out, ..mem.slice_to_bytes(k.past))
	_ = os.make_directory(os.dir(path))
	// Written whole under another name and then renamed, so a game reading it never sees half.
	temp := fmt.tprintf("%s.%d", path, os.get_pid())
	if err := os.write_entire_file(temp, out[:]); err == nil { _ = os.rename(temp, path) } else { fmt.eprintln("could not keep the known world in", temp, err) }
}

known_load :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) < size_of(Known_Header) do return false
	h := (^Known_Header)(raw_data(data))^
	body := data[size_of(Known_Header):]
	sizes := [4]int{int(h.samples)*size_of(Known_Sample), int(h.vents)*size_of(Known_Vent), int(h.hotspots)*size_of(Known_Hotspot), int(h.past)*size_of([PAST]f32)}
	if h.magic != KNOWN_MAGIC || h.seed != world_seed || int(h.samples) != KNOWN_N*KNOWN_N || int(h.past) != REGION_N*REGION_N || len(body) != sizes[0] + sizes[1] + sizes[2] + sizes[3] do return false
	k := &known
	k^ = {seed = h.seed, centre = h.centre, east = h.east, north = h.north, samples = make([]Known_Sample, h.samples)}
	copy(mem.slice_to_bytes(k.samples), body[:sizes[0]])
	resize_dynamic_array(&k.vents, int(h.vents))
	copy(mem.slice_to_bytes(k.vents[:]), body[sizes[0]:][:sizes[1]])
	resize_dynamic_array(&k.hotspots, int(h.hotspots))
	copy(mem.slice_to_bytes(k.hotspots[:]), body[sizes[0] + sizes[1]:][:sizes[2]])
	k.past = make([][PAST]f32, h.past)
	copy(mem.slice_to_bytes(k.past), body[sizes[0] + sizes[1] + sizes[2]:])
	return true
}

// The known world of the world's seed: read back from where it was kept, or made by running the
// history (about 2.3 s on its crew of threads) and kept.
known_make :: proc() {
	if !known_load(known_path()) {
		started := time.now()
		crew_init()
		regional_wanted = true
		plates_history(nil, "")
		regional_wanted = false
		window_choose()
		took := regional_history()
		known_read()
		regional_say()
		crew_end()
		globe_free()
		known.took, known.regional_took = time.duration_seconds(time.since(started)), took
		known_save(known_path())   // made again: the history frees the temporary memory as it runs
	}
	known_finish()
	free_all(context.temp_allocator)
}

// Let the histories' grids go once the known world is read from them.
globe_free :: proc() {
	for g in ([2]^Globe{&planet, &regional}) {
		delete(g.centre); delete(g.cx); delete(g.cy); delete(g.cz); delete(g.cell_xyza); delete(g.area); delete(g.nbr); delete(g.block); delete(g.near); delete(g.block_cx); delete(g.block_cy); delete(g.block_cz); delete(g.masks); delete(g.block_reach); delete(g.window_cells)
		delete(g.plate); delete(g.cont); delete(g.thick); delete(g.born); delete(g.q)
		delete(g.q_id); delete(g.next_q_id); delete(g.q_table); delete(g.q_owner)
		delete(g.next_plate); delete(g.next_cont); delete(g.next_thick); delete(g.next_born); delete(g.next_q)
		delete(g.lift); delete(g.next_lift); delete(g.went); delete(g.next_went)
		delete(g.crust); delete(g.next); delete(g.h); delete(g.sank); delete(g.src); delete(g.before); delete(g.setback)
		delete(g.bound); delete(g.collide); delete(g.fresh); delete(g.worn); delete(g.flow); delete(g.incoming); delete(g.rose); delete(g.active_stamp); delete(g.slab_blk); delete(g.spot_blk); delete(g.sea_bits)
		for f in Globe_Field do delete(g.df[f])
		delete(g.volcanoes); delete(g.hotspots); delete(g.events)
		g^ = {}
	}
	globe = &planet
}
