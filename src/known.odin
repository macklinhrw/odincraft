package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:simd"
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

// Read the known world from the regional history that has just run (regional_history), its
// cells blended between the four round each sample.
known_read :: proc() {
	r := &regional
	k := &known
	k^ = {seed = world_seed, centre = r.window, east = r.east, north = r.north, samples = make([]Known_Sample, KNOWN_N*KNOWN_N), past = regional_past()}
	// Materialize 1e9 into unstamped regional Front/Slab cells once before sampling.
	fvis_sh, svis_sh := u32(r.exp_gen[.Front]*4) << SPREAD_SHIFT, u32(r.exp_gen[.Slab]*4) << SPREAD_SHIFT
	for c in 0..<r.n_cells {
		if r.df[.Front][c].tag < fvis_sh do r.df[.Front][c].dist = 1e9
		if r.df[.Slab][c].tag < svis_sh do r.df[.Slab][c].dist = 1e9
	}
	globe = r
	defer globe = &planet
	crew_run_dyn(KNOWN_N*KNOWN_N, proc(id, lo, hi: int) {
		r := &regional
		fdf := r.df[.Front]
		sdf := r.df[.Slab]
		setbacks := r.setback
		roses := r.rose
		hs := r.h
		sea := r.sea
		rt := r.t
		qs_arr := r.q
		conts := r.cont
		thicks := r.thick
		borns := r.born
		plates := r.plate
		noise_seed := world_seed + 31
		blend :: #force_inline proc(cells: [4]i32, share: [4]f32, v: []f32) -> f32 {
			sum, total: f32
			for c, j in cells do if v[c] < 1e8 {
				sum += share[j]*v[c]
				total += share[j]
			}
			return sum/total if total > 0 else 1e4
		}
		blend_df :: #force_inline proc(cells: [4]i32, share: [4]f32, v: []Spread_Val) -> f32 {
			sum, total: f32
			for c, j in cells do if v[c].dist < 1e8 {
				sum += share[j]*v[c].dist
				total += share[j]
			}
			return sum/total if total > 0 else 1e4
		}
		row := lo/KNOWN_N
		col := lo - row*KNOWN_N
		fill_common :: #force_inline proc(
			o: ^Known_Sample, cells: [4]i32, share: [4]f32,
			fdf, sdf: []Spread_Val, setbacks, roses: []f32,
		) {
			o.front = blend_df(cells, share, fdf)
			{
				sum, total: f32
				for c, j in cells do if sv := fdf[c]; sv.dist < 1e8 {
					sum += share[j]*setbacks[sv.tag & SPREAD_FROM_MASK]
					total += share[j]
				}
				o.setback = sum/total if total > 0 else 1e4
			}
			o.slab = blend_df(cells, share, sdf)
			o.rising = blend(cells, share, roses)/1000
		}
		for i := lo; i < hi; {
			if col + 4 <= KNOWN_N && i + 4 <= hi {
				s_y := (f32(row) + 0.5)*KNOWN_STEP - WINDOW/2
				p4: [4][3]f32
				cells4: [4][4]i32
				share4: [4][4]f32
				uq: [4]quaternion128
				all_uni := true
				for m in 0..<4 {
					e := (f32(col + m) + 0.5)*KNOWN_STEP - WINDOW/2
					p4[m] = window_point(e, s_y)
					cells4[m], share4[m] = square(e, s_y)
					cm := cells4[m]
					q0 := qs_arr[cm[0]]
					uq[m] = q0
					if all_uni && (qs_arr[cm[1]] != q0 || qs_arr[cm[2]] != q0 || qs_arr[cm[3]] != q0) {
						all_uni = false
					}
				}
				if all_uni {
					rx, ry, rz: [4]f32
					for m in 0..<4 {
						v := linalg.quaternion_mul_vector3(conj(uq[m]), p4[m])
						rx[m], ry[m], rz[m] = v.x, v.y, v.z
					}
					nv4 := simd.to_array(noise3_4(
						simd.f32x4{rx[0], rx[1], rx[2], rx[3]},
						simd.f32x4{ry[0], ry[1], ry[2], ry[3]},
						simd.f32x4{rz[0], rz[1], rz[2], rz[3]},
						160, 6, noise_seed,
					))
					for m in 0..<4 {
						cells := cells4[m]
						share := share4[m]
						o := &known.samples[i + m]
						fill_common(o, cells, share, fdf, sdf, setbacks, roses)
						nv := nv4[m]
						most := 0
						for c, j in cells {
							cont := conts[c]
							thick := thicks[c]
							amp: f32 = 350 if cont else 260 if thick > 12 else 150
							o.h += share[j]*(hs[c] - sea + amp*nv)
							o.age += share[j]*(rt - borns[c])
							o.thick += share[j]*thick
							if share[j] > share[most] do most = j
						}
						mc := int(cells[most])
						o.row, o.cont, o.plate = u8(setting_row(mc)), conts[mc], plates[mc]
					}
				} else {
					for m in 0..<4 {
						cells := cells4[m]
						share := share4[m]
						o := &known.samples[i + m]
						fill_common(o, cells, share, fdf, sdf, setbacks, roses)
						most := 0
						cached_q: [4]quaternion128
						cached_n: [4]f32
						n_cached := 0
						for c, j in cells {
							cq := qs_arr[c]
							nv: f32
							hit := false
							for k_c in 0..<n_cached do if cached_q[k_c] == cq { nv, hit = cached_n[k_c], true; break }
							if !hit {
								nv = noise3(linalg.quaternion_mul_vector3(conj(cq), p4[m]), 160, 6, noise_seed)
								cached_q[n_cached], cached_n[n_cached] = cq, nv
								n_cached += 1
							}
							cont := conts[c]
							thick := thicks[c]
							amp: f32 = 350 if cont else 260 if thick > 12 else 150
							o.h += share[j]*(hs[c] - sea + amp*nv)
							o.age += share[j]*(rt - borns[c])
							o.thick += share[j]*thick
							if share[j] > share[most] do most = j
						}
						mc := int(cells[most])
						o.row, o.cont, o.plate = u8(setting_row(mc)), conts[mc], plates[mc]
					}
				}
				col += 4
				if col == KNOWN_N { col = 0; row += 1 }
				i += 4
				continue
			}
			e, s := (f32(col) + 0.5)*KNOWN_STEP - WINDOW/2, (f32(row) + 0.5)*KNOWN_STEP - WINDOW/2
			col += 1
			if col == KNOWN_N { col = 0; row += 1 }
			p := window_point(e, s)
			cells, share := square(e, s)
			o := &known.samples[i]
			fill_common(o, cells, share, fdf, sdf, setbacks, roses)
			most := 0
			cached_q: [4]quaternion128
			cached_n: [4]f32
			n_cached := 0
			for c, j in cells {
				cq := qs_arr[c]
				nv: f32
				hit := false
				for m in 0..<n_cached do if cached_q[m] == cq { nv, hit = cached_n[m], true; break }
				if !hit {
					nv = noise3(linalg.quaternion_mul_vector3(conj(cq), p), 160, 6, noise_seed)
					cached_q[n_cached], cached_n[n_cached] = cq, nv
					n_cached += 1
				}
				cont := conts[c]
				thick := thicks[c]
				amp: f32 = 350 if cont else 260 if thick > 12 else 150
				o.h += share[j]*(hs[c] - sea + amp*nv)
				o.age += share[j]*(rt - borns[c])
				o.thick += share[j]*thick
				if share[j] > share[most] do most = j
			}
			mc := int(cells[most])
			o.row, o.cont, o.plate = u8(setting_row(mc)), conts[mc], plates[mc]
			i += 1
		}
	})
	for v in r.volcanoes do if !v.gone && v.built > 0 && km(v.at, r.window) < WINDOW {
		append(&k.vents, Known_Vent{at = window_of(v.at), arc = v.arc, spot = v.spot, born = -v.born, last = -v.last, built = v.built, top = v.top})
	}
	for h, i in r.hotspots do if r.t >= h.from && r.t < h.until && km(h.at, r.window) < WINDOW do append(&k.hotspots, Known_Hotspot{window_of(h.at), i16(i)})
}

// The four cells of the regional history round a point of the known world, km east and south of
// its middle, and their shares.
square :: #force_inline proc(e, s: f32) -> (cells: [4]i32, share: [4]f32) {
	u, v := (e + REGION_SIDE/2)/REGION_KM - 0.5, (s + REGION_SIDE/2)/REGION_KM - 0.5
	iu, _ := fast_floor(u)
	iv, _ := fast_floor(v)
	i, j := clamp(int(iu), 0, REGION_N - 2), clamp(int(iv), 0, REGION_N - 2)
	fx, fy := clamp(u - f32(i), 0, 1), clamp(v - f32(j), 0, 1)
	c := i32(j*REGION_N + i)
	return {c, c + 1, c + REGION_N, c + REGION_N + 1}, {(1 - fx)*(1 - fy), fx*(1 - fy), (1 - fx)*fy, fx*fy}
}

// How fast the crust at a point of the known world rose over each of the regional history's last
// PAST steps, newest first, mm/yr.
past_at :: proc(at: [2]f32) -> (rates: [PAST]f32) {
	cells, share := square(at.x, at.y)
	for c, j in cells do rates += share[j]*known.past[c]
	return
}

// What is made from the samples once they are read: the land masses, how far each place lies
// behind the coast of land larger than a region, and the hotspots' tracks.
known_finish :: proc() {
	k := &known
	N :: KNOWN_N
	k.mass, k.inland = make([]i32, N*N), make([]f32, N*N)
	samples := k.samples
	mass := k.mass
	stack := make([dynamic][2]i16, 0, 4096, context.temp_allocator)
	for sy in 0..<N do for sx in 0..<N {
		start := sy*N + sx
		if samples[start].h <= 0 || mass[start] != 0 do continue
		append(&k.masses, Known_Mass{top = start})
		id := i32(len(k.masses))
		m := &k.masses[id - 1]
		top_h := samples[start].h
		mass[start] = id
		append(&stack, [2]i16{i16(sx), i16(sy)})
		for len(stack) > 0 {
			pt := pop(&stack)
			x, y := int(pt.x), int(pt.y)
			c := y*N + x
			m.area += KNOWN_STEP*KNOWN_STEP
			if ch := samples[c].h; ch > top_h { m.top = c; top_h = ch }
			if x == 0 || y == 0 || x == N - 1 || y == N - 1 do m.large = true
			if x + 1 < N {
				n := c + 1
				if samples[n].h > 0 && mass[n] == 0 { mass[n] = id; append(&stack, [2]i16{i16(x + 1), i16(y)}) }
			}
			if x > 0 {
				n := c - 1
				if samples[n].h > 0 && mass[n] == 0 { mass[n] = id; append(&stack, [2]i16{i16(x - 1), i16(y)}) }
			}
			if y + 1 < N {
				n := c + N
				if samples[n].h > 0 && mass[n] == 0 { mass[n] = id; append(&stack, [2]i16{i16(x), i16(y + 1)}) }
			}
			if y > 0 {
				n := c - N
				if samples[n].h > 0 && mass[n] == 0 { mass[n] = id; append(&stack, [2]i16{i16(x), i16(y - 1)}) }
			}
		}
		m.large ||= m.area > LARGE
	}
	// km to the coast of large land, by two sweeps of the grid, then signed: over 0 on that land.
	is_large := make([]bool, N*N, context.temp_allocator)
	#no_bounds_check {
	il := raw_data(is_large)
	inland := raw_data(k.inland)
	mass_p := raw_data(mass)
	for c in 0..<N*N do if m := mass_p[c]; m > 0 do il[c] = k.masses[m - 1].large
	half_step := f32(0.5*KNOWN_STEP)
	for y in 0..<N {
		row := y*N
		for x in 0..<N {
			c := row + x
			mine := il[c]
			if (x + 1 < N && il[c + 1] != mine) ||
			   (x > 0     && il[c - 1] != mine) ||
			   (y + 1 < N && il[c + N] != mine) ||
			   (y > 0     && il[c - N] != mine) {
				inland[c] = half_step
			} else {
				inland[c] = 1e4
			}
		}
	}
	ortho := f32(KNOWN_STEP)
	diag := f32(math.SQRT_TWO)*KNOWN_STEP
	// Forward sweep: (-1, 0), (0, -1), (-1, -1), (1, -1)
	for y in 0..<N {
		row := y*N
		for x in 0..<N {
			c := row + x
			v := inland[c]
			if x > 0 do v = min(v, inland[c - 1] + ortho)
			if y > 0 {
				up := c - N
				v = min(v, inland[up] + ortho)
				if x > 0 do v = min(v, inland[up - 1] + diag)
				if x + 1 < N do v = min(v, inland[up + 1] + diag)
			}
			inland[c] = v
		}
	}
	// Backward sweep: (1, 0), (0, 1), (1, 1), (-1, 1)
	for y := N - 1; y >= 0; y -= 1 {
		row := y*N
		for x := N - 1; x >= 0; x -= 1 {
			c := row + x
			v := inland[c]
			if x + 1 < N do v = min(v, inland[c + 1] + ortho)
			if y + 1 < N {
				dn := c + N
				v = min(v, inland[dn] + ortho)
				if x + 1 < N do v = min(v, inland[dn + 1] + diag)
				if x > 0 do v = min(v, inland[dn - 1] + diag)
			}
			inland[c] = v
		}
	}
	for c in 0..<N*N do if !il[c] do inland[c] = -inland[c]
	}
	// Each volcano filed in every square its foot reaches.
	for v, i in k.vents {
		lo, hi := vent_square(v.at - foot(v)), vent_square(v.at + foot(v))
		for y in max(lo.y, 0)..=min(hi.y, VENT_N - 1) do for x in max(lo.x, 0)..=min(hi.x, VENT_N - 1) do append(&k.feet[y*VENT_N + x], i32(i))
	}
	// Each hotspot's volcanoes, youngest first from the hotspot itself, joined where they lie close
	// enough to be one track. Bucketed once by spot id instead of scanning 64 times.
	chains_by_spot: [64][dynamic]Known_Vent
	for &ch in chains_by_spot do ch = make([dynamic]Known_Vent, context.temp_allocator)
	for h in k.hotspots do if h.spot >= 0 && h.spot < 64 do append(&chains_by_spot[h.spot], Known_Vent{at = h.at, born = -1})
	for v in k.vents do if !v.arc && v.spot >= 0 && v.spot < 64 do append(&chains_by_spot[v.spot], v)
	for spot in 0..<64 {
		chain := chains_by_spot[spot]
		for i in 1..<len(chain) do for j := i; j > 0 && chain[j].born < chain[j - 1].born; j -= 1 do chain[j], chain[j - 1] = chain[j - 1], chain[j]
		for i in 1..<len(chain) do if linalg.length(chain[i].at - chain[i - 1].at) < 150 do append(&k.chains, [2][2]f32{chain[i - 1].at, chain[i].at})
	}
	for c, i in k.chains {
		lo, hi := vent_square(linalg.min(c[0], c[1])) - 2, vent_square(linalg.max(c[0], c[1])) + 2
		for y in max(lo.y, 0)..=min(hi.y, VENT_N - 1) do for x in max(lo.x, 0)..=min(hi.x, VENT_N - 1) do append(&k.tracks[y*VENT_N + x], i32(i))
	}
}

// Fast depth-only bilinear read of `known.samples[c].h` at km point `at`, bit-identical to max(-known_at(at).h, 0).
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
	u, v := (at.x + WINDOW/2)/KNOWN_STEP - 0.5, (at.y + WINDOW/2)/KNOWN_STEP - 0.5
	if !(u >= 0 && v >= 0 && u <= KNOWN_N - 1 && v <= KNOWN_N - 1) do return {h = -5000, front = 1e4, setback = 200, slab = 1e4, age = 100, row = u8(len(PLATE_SETTINGS) - 1)}, -1e4
	i, j := min(int(u), KNOWN_N - 2), min(int(v), KNOWN_N - 2)
	fx, fy := u - f32(i), v - f32(j)
	share := [4]f32{(1 - fx)*(1 - fy), fx*(1 - fy), (1 - fx)*fy, fx*fy}
	at_idx := [4]int{j*KNOWN_N + i, j*KNOWN_N + i + 1, (j + 1)*KNOWN_N + i, (j + 1)*KNOWN_N + i + 1}
	over, slab: [3]f32   // front, setback and weight, where the plate is over a slab; slab and weight before a trench
	for c, q in at_idx {
		s := known.samples[c]
		o.h += share[q]*s.h
		o.age += share[q]*s.age
		o.rising += share[q]*s.rising
		o.thick += share[q]*s.thick
		inland += share[q]*known.inland[c]
		if s.front < 1e3 do over += share[q]*[3]f32{s.front, s.setback, 1}
		if s.slab < 1e3 do slab += share[q]*[3]f32{s.slab, 0, 1}
	}
	o.front, o.setback = 1e4, 200
	if over.z > 0.5 do o.front, o.setback = over.x/over.z, over.y/over.z
	o.slab = slab.x/slab.z if slab.z > 0.5 else 1e4
	near := known.samples[at_idx[int(fx > 0.5) + 2*int(fy > 0.5)]]
	o.row, o.cont, o.plate = near.row, near.cont, near.plate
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
