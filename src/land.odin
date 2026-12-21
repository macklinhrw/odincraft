package main

import "base:intrinsics"
import "core:fmt"
import fnv "core:hash"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:simd"
import "core:slice"
import "core:time"

sparse_make :: proc($T: typeid, count: int) -> []T {
	if count <= 0 do return nil
	bytes := uint(count) * size_of(T)
	data, err := virtual.reserve_and_commit(bytes)
	if err != nil do panic("sparse_make: virtual memory allocation failed")
	return slice.from_ptr((^T)(raw_data(data)), count)
}

sparse_free :: proc(s: []$T) {
	if len(s) == 0 do return
	virtual.release(raw_data(s), uint(len(s)) * size_of(T))
}

shrink_dyn :: proc(a: ^[dynamic]$T) {
	if cap(a^) > len(a^) {
		if len(a^) == 0 {
			delete(a^)
			a^ = nil
			return
		}
		exact := make([dynamic]T, len(a^), len(a^))
		copy(exact[:], a^[:])
		delete(a^)
		a^ = exact
	}
}

when ODIN_OS == .Linux {
	foreign import libc_trim "system:c"
	@(default_calling_convention="c")
	foreign libc_trim {
		@(link_name="malloc_trim")
		_malloc_trim :: proc(pad: uint) -> i32 ---
	}
	heap_trim :: proc() { _ = _malloc_trim(0) }
} else when ODIN_OS == .Darwin {
	foreign import libsys_trim "system:System"
	@(default_calling_convention="c")
	foreign libsys_trim {
		@(link_name="malloc_zone_pressure_relief")
		_malloc_zone_pressure_relief :: proc(zone: rawptr, goal: uint) -> uint ---
	}
	heap_trim :: proc() { _ = _malloc_zone_pressure_relief(nil, 0) }
} else {
	heap_trim :: proc() {}
}

Shore_Entry :: struct { c, oi: i32 }

// Packed 32-byte (half cache line) per-cell erosion working record.
// Collapses 7 scattered random array accesses in erode_slice_fwd into 1 single 32-byte fetch.
// base holds 1e30 sentinel when g.bodies[c].roof != NO_ROOF so erode_slice_fwd skips roof_bits.
Erode_Cell :: struct {
	soft:   f32,
	uplift: f32,
	base:   f32,
	nlen:   f32,
	ndecay: f32,
	face:   f32,
	load:   f32,
	cut:    f32,
}

// What lies under a land cell, falling back to rock_base() once Grid.base/bodies are freed.
cell_under :: #force_inline proc(g: ^Grid, c: int) -> Under {
	if g.base != nil do return grid_under(g, c)
	at := middle_of(g, c)
	return rock_base(at.x, at.y, LAND_CELL)
}

land_is_live :: #force_inline proc(c: int) -> bool #no_bounds_check {
	return len(land.live) > 0 && (land.live[c >> 6] & (u64(1) << uint(c & 63))) != 0
}

land_slots :: #force_inline proc(g: ^Grid) -> int {
	return g.n*g.n if region.on_continent else len(g.order) + 1
}

land_idx_xy :: #force_inline proc(x, y: int) -> u32 #no_bounds_check {
	if region.on_continent do return u32(y*land.n + x)
	rx := x - land.cell_x0
	ry := y - land.cell_y0
	if uint(rx) >= uint(land.cell_w) || uint(ry) >= uint(land.cell_h) do return 0
	return land.cell_idx[ry*land.cell_w + rx]
}

land_idx :: #force_inline proc(c: int) -> u32 #no_bounds_check {
	n := land.n
	y := c / n
	x := c - y*n
	return land_idx_xy(x, y)
}

land_cell_idx_build :: proc(g: ^Grid) #no_bounds_check {
	n := g.n
	x0, y0, x1, y1 := 0, 0, n - 1, n - 1
	if g.spans_valid && g.ly0 <= g.ly1 {
		x0, y0, x1, y1 = g.lx0, g.ly0, g.lx1, g.ly1
	}
	w := max(x1 - x0 + 1, 0)
	h := max(y1 - y0 + 1, 0)
	land.cell_x0, land.cell_y0, land.cell_w, land.cell_h = x0, y0, w, h
	delete(land.cell_idx)
	land.cell_idx = make([]u32, w*h)
	dm := fast_div_make(n)
	for ci, i in g.order {
		x, y := fast_divmod(int(ci), dm)
		land.cell_idx[(y - y0)*w + (x - x0)] = u32(i + 1)
	}
}

land_at_idx :: proc(v: []f32, n: int, x, z: f64) -> f32 #no_bounds_check {
	if len(v) == 0 do return 0
	half := region.size*0.5
	inv_d := f64(n)/region.size
	u, w := (x + half)*inv_d - 0.5, (z + half)*inv_d - 0.5
	fu, fw := math.floor(u), math.floor(w)
	iu, iw := int(fu), int(fw)
	get :: #force_inline proc(v: []f32, x, y, n: int) -> f32 #no_bounds_check {
		return v[land_idx_xy(clamp(x, 0, n - 1), clamp(y, 0, n - 1))]
	}
	if iu >= 0 && iu <= n - 2 && iw >= 0 && iw <= n - 2 {
		v0 := get(v, iu, iw, n)
		if get(v, iu + 1, iw, n) == v0 && get(v, iu, iw + 1, n) == v0 && get(v, iu + 1, iw + 1, n) == v0 do return v0
	}
	tu, tw := f32(u - fu), f32(w - fw)
	curve :: #force_inline proc(p0, p1, p2, p3, t: f32) -> f32 {
		slope :: #force_inline proc(a, b: f32) -> f32 {
			m := min(abs(a), abs(b), 0.25*abs(a + b))*2
			sm := transmute(f32)(transmute(u32)m | (transmute(u32)a & 0x80000000))
			return sm if a*b > 0 else 0
		}
		s0, s1, s2 := p1 - p0, p2 - p1, p3 - p2
		m1, m2 := slope(s0, s1), slope(s1, s2)
		return p1 + t*(m1 + t*(3*s1 - 2*m1 - m2 + t*(m1 + m2 - 2*s1)))
	}
	r0 := curve(get(v, iu - 1, iw - 1, n), get(v, iu, iw - 1, n), get(v, iu + 1, iw - 1, n), get(v, iu + 2, iw - 1, n), tu)
	r1 := curve(get(v, iu - 1, iw,     n), get(v, iu, iw,     n), get(v, iu + 1, iw,     n), get(v, iu + 2, iw,     n), tu)
	r2 := curve(get(v, iu - 1, iw + 1, n), get(v, iu, iw + 1, n), get(v, iu + 1, iw + 1, n), get(v, iu + 2, iw + 1, n), tu)
	r3 := curve(get(v, iu - 1, iw + 2, n), get(v, iu, iw + 2, n), get(v, iu + 1, iw + 2, n), get(v, iu + 2, iw + 2, n), tu)
	return curve(r0, r1, r2, r3, tw)
}

@(private="file") LF4 :: #simd[4]f32
@(private="file") LU4 :: #simd[4]u32
@(private="file") LF8 :: #simd[8]f32

// The land is formed before play. An island is pushed up out of the sea for about four
// million years while running water cuts it down, hillsides slump to the steepest
// angle they can hold, the sea cuts its exposed shores back into cliffs and what the streams
// carry down fills its sheltered bays. Valleys, ridges, flats and the river network come out of
// that together, which is the point: a river here is the reason its valley exists.
//
// The work runs coarse to fine. Most of the time passes on a 64 m grid, where a step is
// cheap; each refinement doubles the detail and runs long enough for the next size of
// valley to cut in.

LAND_CELL :: 16          // metres, on the finest grid
ERODE     :: 1.3e-5      // how fast water cuts: per year, times root of drainage area, times slope
CREEP     :: 0.012       // m²/yr of soil creep, which rounds hilltops, on the weakest rock

CHANNEL_AREA :: 120_000   // m² of land that must drain through a cell before its valley is a stream's, as the real islands were measured; streams themselves begin higher (HEAD_AREA, rivers.odin)

// What kind of island this is lives in one record, drawn from the seed within the ranges of
// a kind's row. Forming reads nothing else, so a seed and a record make the same land
// wherever the region lies. Lengths in a row are metres on a region 8,192 m across and
// stretch with the region; heights, rates and years are true.
REFERENCE :: 8192

// The island's outline, and the pattern it rises in.
Shape :: struct($T: typeid) {
	radius:              T,   // of the island at the start, as a share of the region's side; 0 for none, where vents build it from the sea floor
	xx, zz, xz:          T,   // how the outline, and the forms the vents build, are stretched and turned
	ragged, ragged_wave: T,   // the coast wanders in and out by this share of the radius, over this distance
	rate:                T,   // uplift at the heart of the island, m/yr
	swell:               T,   // the bearing the swell and the wind that raises it come from, degrees from north
	silt:                T,   // the share of what the rivers carry down that settles where the sea is sheltered
	floor:               T,   // the share of it found everywhere, to the shore,
	ridge:               T,   // and more along a range
	axis:                T,   // offset by this much across its strike,
	bend, bend_wave:     T,   // swinging this far either way over this distance,
	wander, wander_wave: T,   // wandering this far besides,
	width:               T,   // and this wide.
	lumps, lumps_wave:   T,   // The uplift, and the fall of a vent's form, vary by this share over this distance.
	taper:               T,   // the uplift dies away to nothing toward the outline over this share of the way in from it; 0 for none
	bank:                T,   // the share of the uplift the sea floor inside the outline takes; 0 where it stands still, as in the kinds made before the reef
	reef:                T,   // m/yr coral builds up toward the sea where the water over it is shallower than REEF_DEPTH; 0 in a cold sea
	skew:                T,   // for a regional range, the share of its width shifted from the outer to the inner flank
	bend_phase:          T,   // phase of the bend at the island's centre, radians
	swelling:            T,   // minimum exponent for how the magma's uplift falls away from the vent
	fork:                T,   // separation of two limbs of a range, in widths, signed along strike
	ribs:                T,   // share of a flow's directional variation on the scale of individual lobes
}

// A stretch of the island's history: steps of so many years on cells of a size, with the
// island rising at a share of the shape's rate, begun by the sea rising (or, below zero,
// falling) so many metres. Cells halve from one phase to the next or stay.
//
// Vents may open at a phase's start, each `spread` metres from the middle of the vents of the
// phase before (from the region's middle, for the first). Over the phase each raises the
// ground at its top by `build` metres and lays what it erupts over the land and sea around,
// filling valleys and building out into the sea, in a form that falls away from its top as
// distance to the power `form`, `flank` metres a metre on average down to the ground it was
// built on. At 1 the sides are straight. Higher exponents broaden the shoulder, from cones
// of lava and ash to domes of stiff lava (1.5 and over) with broad tops and steep sides.
// At the phase's end a vent's top may fall in within `crater` metres of it, to a closed floor
// `deep` metres under the lowest point of what is left of its rim.
Phase :: struct($T: typeid) {
	cell:  int,
	years: f32,   // per step
	steps, uplift, sea: T,
	vents, spread, build, form, flank, crater, deep: T,
}

// The real islands the kinds and stories stand for, by the figures start-up prints (measured on the
// game's own grid: interesting-world/notes/real-islands.md): metres standing within 100 m of the
// shore, the share of shore rising 30 m within 50 m, the slope of the first 100 m, the share of land
// under 50 m and over 60°, the fall at a crest, the height above the nearest stream and the deepest
// closed hollow; and the streams' figures (interesting-world/notes/real-hydrology.md): km of stream
// draining CHANNEL_AREA or more for each km² of land, and the largest basin that reaches the sea,
// km², in the window where a window cuts the island (Aogashima's crater, whose water sinks, is not one). An island is judged against the islands its rock's story names (`judged` in
// STORIES), or where it names none, against those its kind is after; not against all of them.
// Yakushima is an 8 km window from its south coast up its granite to 1,731 m.
Real :: struct { name: string, v: [10]f32 }
REAL := [?]Real{
	{"Toshima", {82, 65, 40, 14, 1.2, 0.19, 130, 2, 0.49, 0.2}}, {"Mikurajima", {117, 81, 51, 5, 2.5, 0.69, 122, 7, 1.58, 2.6}}, {"Aogashima", {107, 85, 50, 9, 2.9, 0.63, 96, 77, 0.99, 0.2}},
	{"Kōzushima", {70, 48, 34, 14, 1.8, 0.56, 72, 10, 1.26, 1.9}}, {"Hahajima", {85, 85, 39, 16, 1.9, 0.81, 79, 9, 0.92, 1.9}}, {"Chichijima", {60, 67, 29, 28, 0.8, 0.73, 54, 7, 1.19, 3.5}},
	{"Kikaijima", {4, 0, 2, 57, 0, 0.05, 10, 1, 1.83, 4.4}}, {"Tsushima", {39, 40, 24, 74, 0, 1.25, 29, 4, 0.32, 0.7}}, {"Yakushima", {24, 4, 15, 6, 0.0, 0.42, 80, 3, 2.05, 11.7}},
}

// The real islands the island is judged against, and whether its rock's story names them.
judged_by :: proc() -> (names: []string, by_story: bool) {
	if region.story != nil && len(region.story.judged) > 0 do return region.story.judged, true
	for k in KINDS do if k.name == region.kind do return k.after, false
	return nil, false
}

// A figure of ours beside the same on the islands this one is judged against, with a ! where ours
// lies outside theirs by more than half as much again and `slack`.
against :: proc(i: int, ours: f32, format: string, slack: f32) -> string {
	lo, hi := max(f32), min(f32)
	names, _ := judged_by()
	for name in names do for r in REAL do if r.name == name do lo, hi = min(lo, r.v[i]), max(hi, r.v[i])
	if lo > hi do return fmt.tprintf(format, ours)
	real := fmt.tprintf(format, lo) if lo == hi else fmt.tprintf("%s-%s", fmt.tprintf(format, lo), fmt.tprintf(format, hi))
	return fmt.tprintf("%s (%s)%s", fmt.tprintf(format, ours), real, "!" if ours > 1.5*hi + slack || ours < lo/1.5 - slack else "")
}

Kind :: struct {
	name:    string,
	after:   []string, // the real islands it stands for (REAL); none is a guess
	weight:  f32,      // how often the seed draws this kind, against the other rows' weights
	story:   string,   // what an island's rock is where no story's host holds at its middle (story_for, rock.odin)
	hosts:   [][]Window, // where the world's plates put it, on the world's fields (archipelago.odin): it takes the best of them
	shape:   Shape([2]f64),
	history: []Phase([2]f32),
}

KINDS := [?]Kind{
	{
		// A long island, a range towards the trench and a back slope with room for rivers. It
		// rises for 3 to 4 million years, and the sea then rises 40 to 60 m into the mouths of its
		// valleys, leaving coves between the cliffs; much more and it is the inlets kind. After
		// Hahajima, though its shore is half as long.
		name = "ridge", after = {"Hahajima"}, weight = 3, story = "layered, gently tilted",
		hosts = {{{.Rising, 0.3, 1.2, 0.5}, {.Front, 12, ANY, 4}, {.Depth, -ANY, 4000, 300}}},   // rising steadily, off the volcanic front, on a raised floor: the forearc's flanks
		shape = {
			radius = {0.35, 0.39}, xx = {0.85, 1.0}, zz = {1.3, 1.8}, xz = {-0.4, 0.4}, ragged = {0.35, 0.45}, ragged_wave = {2500, 3500},
			rate = {0.00065, 0.00075}, swell = {0, 360}, silt = {0.1, 0.3}, floor = {0.25, 0.35}, ridge = {0.93, 1.12}, fork = {-1.9, 1.9}, skew = {0.12, 0.24}, bend_phase = {0, 2*math.PI},
			axis = {-1100, -600}, bend = {250, 550}, bend_wave = {1400, 2200}, wander = {250, 450}, wander_wave = {2000, 3000}, width = {850, 1200},
			lumps = {0.3, 0.45}, lumps_wave = {1800, 2600},
		},
		history = {
			{cell = 64, years = 20000, steps = {140, 175}, uplift = {1, 1}},
			{cell = 32, years = 6000, steps = {40, 60}, uplift = {1, 1}},
			{cell = 16, years = 3000, steps = {30, 30}, uplift = {1, 1}},
			{cell = 16, years = 1000, steps = {5, 8}, uplift = {1, 1}, sea = {40, 60}},   // the last rise, and the thousands of years since
		},
	},
	{
		// Drowned: a ridge island, larger, that the sea rose 115 to 120 m into at the end of the
		// last ice age, so its valleys are long branching inlets between high steep spurs, and in
		// the 5,000 to 8,000 years since the rivers have filled the head of each with a flat.
		// After Tsushima's Asō Bay and Chichijima.
		name = "inlets", after = {"Tsushima", "Chichijima"}, weight = 3, story = "layered, gently tilted",
		hosts = {{{.Rising, -ANY, 0.3, 0.3}, {.Age, 1, ANY, 0.5}, {.Front, 12, ANY, 4}, {.Depth, -ANY, 4000, 300}}},   // rising slowly or sinking, so the sea drowned its valleys once they were cut
		shape = {
			radius = {0.40, 0.42}, xx = {0.85, 1.0}, zz = {1.15, 1.35}, xz = {-0.4, 0.4}, ragged = {0.35, 0.45}, ragged_wave = {2500, 3500},
			rate = {0.0004, 0.0005}, swell = {0, 360}, silt = {0.4, 0.8}, floor = {0.19, 0.29}, ridge = {0.79, 1.01}, fork = {-2.55, 2.55}, skew = {0.10, 0.20}, bend_phase = {0, 2*math.PI},
			axis = {-1100, -600}, bend = {250, 550}, bend_wave = {1400, 2200}, wander = {250, 450}, wander_wave = {2000, 3000}, width = {850, 1200},
			lumps = {0.3, 0.45}, lumps_wave = {1800, 2600},
		},
		history = {
			{cell = 64, years = 20000, steps = {140, 175}, uplift = {1, 1}},
			{cell = 32, years = 6000, steps = {40, 60}, uplift = {1, 1}},
			{cell = 16, years = 3000, steps = {30, 30}, uplift = {1, 1}},
			{cell = 16, years = 1000, steps = {5, 8}, uplift = {1, 1}, sea = {115, 120}},
		},
	},
	{
		// A cone after Toshima and Mikurajima. Lava and ash build it out of the sea. The
		// mountain rises and streams cut radial gorges for a few hundred thousand years.
		// A small late vent builds a second shoulder on the ground those streams left.
		name = "cone", after = {"Toshima", "Mikurajima"}, weight = 1, story = "lava and ash",
		hosts = {{{.Front, 0, 6, 4}, {.Vent, -ANY, 1, 0.5}, {.Crust, -ANY, 22, 4}}},   // a young vent on the volcanic front, of runny lava from an arc's thin crust
		shape = {xx = {0.9, 1.1}, zz = {0.9, 1.1}, xz = {-0.2, 0.2}, rate = {0.00095, 0.0013}, swelling = {2.1, 2.7}, swell = {0, 360}, silt = {0, 0.1}, lumps = {0.10, 0.16}, lumps_wave = {2000, 3000}, ribs = {0.45, 0.72}},
		history = {
			{cell = 64, years = 2000, steps = {15, 25}, vents = {1, 1}, spread = {0, 400}, build = {665, 940}, form = {1.12, 1.36}, flank = {0.29, 0.38}},
			{cell = 64, years = 10000, steps = {25, 40}, uplift = {1, 1}},
			{cell = 32, years = 5000, steps = {30, 30}, uplift = {1, 1}},
			{cell = 16, years = 3000, steps = {30, 30}, uplift = {1, 1}},
			{cell = 16, years = 1000, steps = {3, 6}, vents = {1, 1}, spread = {470, 820}, build = {140, 230}, form = {1.5, 2.2}, flank = {0.19, 0.31}},
			{cell = 16, years = 1000, steps = {5, 8}, sea = {3, 8}},
		},
	},
	{
		// A crater after Aogashima: a steep cone of lava and ash, cut by the sea into cliffs for a
		// few hundred thousand years, whose top then falls in after a last small eruption, leaving
		// a rim round a closed floor, in which a small cone grows with a crater of its own.
		name = "crater", after = {"Aogashima"}, weight = 1, story = "lava and ash",
		hosts = {{{.Front, 0, 6, 4}, {.Vent, 0.6, ANY, 0.3}}},   // a vent on the front long at work, whose top falls in at the end of its life
		shape = {xx = {0.75, 1}, zz = {1, 1.3}, xz = {-0.3, 0.3}, rate = {0.0011, 0.0015}, swelling = {1.6, 1.8}, swell = {0, 360}, silt = {0, 0.1}, lumps = {0.07, 0.12}, lumps_wave = {1500, 2500}, ribs = {0.4, 0.65}},
		history = {
			{cell = 64, years = 2000, steps = {15, 20}, vents = {1, 1}, build = {880, 980}, form = {1.25, 1.45}, flank = {0.49, 0.58}},
			{cell = 64, years = 10000, steps = {5, 10}, uplift = {1, 1}},
			{cell = 32, years = 5000, steps = {30, 40}, uplift = {1, 1}},
			{cell = 16, years = 3000, steps = {25, 30}, uplift = {1, 1}},
			{cell = 16, years = 500, steps = {2, 3}, vents = {1, 1}, spread = {0, 200}, build = {20, 40}, form = {0.6, 0.8}, flank = {0.3, 0.4}, crater = {550, 700}, deep = {60, 110}},
			{cell = 16, years = 500, steps = {3, 5}, vents = {1, 1}, spread = {0, 250}, build = {80, 140}, form = {0.6, 0.8}, flank = {0.3, 0.4}, crater = {50, 90}, deep = {10, 25}},
			{cell = 16, years = 1000, steps = {3, 5}, sea = {3, 8}},
		},
	},
	{
		// Domes after Kōzushima: an explosive vent spreads a low fan of pumice and ash, then
		// several vents of stiff pale lava pile steep-sided domes on it, with bays where the sea
		// lies between them. The sea cuts the headlands, the streams fill the bays' heads, and at
		// last a young dome grows with a shallow sunken top.
		name = "domes", after = {"Kōzushima"}, weight = 2, story = "pale lava and pumice",
		hosts = {{{.Front, 0, 6, 4}, {.Crust, 20, ANY, 4}}},   // a vent on the front over thick crust, which melts to stiff pale lava
		shape = {xx = {0.9, 1.1}, zz = {0.9, 1.1}, xz = {-0.2, 0.2}, rate = {0.0011, 0.0016}, swell = {0, 360}, silt = {0.2, 0.5}, lumps = {0.15, 0.25}, lumps_wave = {1500, 2500}},
		history = {
			{cell = 64, years = 2000, steps = {3, 5}, vents = {1, 1}, spread = {0, 600}, build = {230, 290}, form = {2.5, 3.5}, flank = {0.1, 0.13}},
			{cell = 64, years = 2000, steps = {10, 15}, vents = {4, 6}, spread = {1000, 2300}, build = {350, 550}, form = {2, 3.5}, flank = {0.35, 0.5}},
			{cell = 32, years = 5000, steps = {8, 12}, uplift = {1, 1}},
			{cell = 16, years = 3000, steps = {10, 15}, uplift = {1, 1}},
			{cell = 16, years = 1000, steps = {3, 5}, vents = {1, 1}, spread = {0, 1000}, build = {250, 350}, form = {2.5, 3.5}, flank = {0.35, 0.45}, crater = {150, 250}, deep = {10, 30}},
			{cell = 16, years = 1000, steps = {5, 8}, sea = {3, 8}},
		},
	},
	{
		// Worn down: it rose as the ridge island does, then the uplift stopped some 400,000 years
		// ago, the sea rose into its valleys, and the land has been wearing away and the waves
		// cutting the new shore since: low rounded hills round wide bays whose heads have filled
		// with flats. No real island in the set is close; the drowned ones are the inlets kind.
		// Much longer at rest and it wears down to the sea.
		name = "worn", after = {}, weight = 2, story = "layered, gently tilted",
		hosts = {{{.Rising, -ANY, 0.05, 0.25}, {.Age, 2.5, ANY, 1}, {.Front, 12, ANY, 4}, {.Depth, -ANY, 4000, 300}}},   // still or sinking, and long enough for the land to wear low
		shape = {
			radius = {0.34, 0.38}, xx = {0.85, 1.15}, zz = {0.85, 1.2}, xz = {-0.5, 0.5}, ragged = {0.35, 0.5}, ragged_wave = {2500, 3500},
			rate = {0.0005, 0.0007}, swell = {0, 360}, silt = {0.1, 0.3}, floor = {0.3, 0.5}, ridge = {0.6, 0.95},
			axis = {-900, 900}, bend = {200, 500}, bend_wave = {1500, 2500}, wander = {200, 400}, wander_wave = {2500, 2500}, width = {1000, 1400},
			lumps = {0.3, 0.5}, lumps_wave = {2000, 3000},
		},
		history = {
			{cell = 64, years = 20000, steps = {150, 170}, uplift = {1, 1}},
			{cell = 32, years = 6000, steps = {40, 60}, uplift = {0, 0}, sea = {20, 40}},
			{cell = 16, years = 3000, steps = {30, 30}, uplift = {0, 0}},
			{cell = 16, years = 1000, steps = {5, 8}, uplift = {0, 0}, sea = {4, 8}},
		},
	},
	{
		// Raised: the sea fell twice late in the island's rise and uncovered the platform its
		// waves had cut, broad where the swell struck and narrow in the lee, so the old cliff
		// stands behind a terrace, and the streams crossing it cut back into it, the larger
		// faster, until a last rise of 10 to 20 m floods their mouths into small coves. A step for
		// each fall waits for the sea to cut its own shore. After Kikaijima, though steeper behind
		// its terraces.
		name = "raised", after = {"Kikaijima"}, weight = 2, story = "layered, gently tilted",
		hosts = {{{.Rising, 1, ANY, 0.5}, {.Front, 12, ANY, 4}, {.Depth, -ANY, 4000, 300}}},   // rising fast: the forearc's outer ridge
		shape = {
			radius = {0.26, 0.30}, xx = {0.8, 1.2}, zz = {0.8, 1.25}, xz = {-0.5, 0.5}, ragged = {0.3, 0.45}, ragged_wave = {2500, 3500},
			rate = {0.0005, 0.0007}, swell = {0, 360}, silt = {0.1, 0.3}, floor = {0.3, 0.5}, ridge = {0.6, 0.95},
			axis = {-900, 900}, bend = {200, 500}, bend_wave = {1500, 2500}, wander = {200, 400}, wander_wave = {2500, 2500}, width = {1000, 1400},
			lumps = {0.3, 0.5}, lumps_wave = {2000, 3000},
		},
		history = {
			{cell = 64, years = 20000, steps = {150, 170}, uplift = {1, 1}},
			{cell = 32, years = 6000, steps = {40, 50}, uplift = {1, 1}, sea = {-8, -12}},
			{cell = 16, years = 3000, steps = {30, 30}, uplift = {1, 1}, sea = {-8, -12}},
			{cell = 16, years = 1000, steps = {5, 8}, uplift = {1, 1}, sea = {10, 20}},
		},
	},
	{
		// Reef, after Kikaijima: a bank lies drowned in a warm sea, and rises with the island, most
		// along a line and in lumps a few hundred metres across, nothing at its edge, while the sea
		// falls and rises with the ice six times in 100,000 years, each time to about where it
		// stands today. Each rise floods a band of the land the last fall left, coral fills it up
		// to the sea as a flat in a few thousand years, and the next fall leaves that flat as a
		// terrace over the reef's front: the island comes up a ring at a time, a flight of terraces
		// round the oldest, highest flat, and only a few metres of each rise reach the slowly rising
		// shore. The rain sinks into the reef, so no stream cuts it. Where its host holds as well as
		// the raised kind's, it is as likely: no field says yet how warm or clear the sea is, which
		// decides whether coral caps a rising bank. (At weight 0 it lost every such tie, and stood on
		// the forearc only where a neighbour had taken the raised kind.)
		name = "reef", after = {"Kikaijima"}, weight = 2, story = "reef on mudstone",
		hosts = {
			{{.Rising, 1.2, ANY, 0.4}, {.Front, 12, ANY, 4}, {.Depth, -ANY, 4000, 300}},   // rising fast on the forearc, as Kikaijima on the Ryukyu forearc's outer ridge
			{{.Setting, 4.5, 5, 0}, {.Rising, 0.1, ANY, 0.2}},                            // or a little on the shelf
		},
		shape = {
			radius = {0.36, 0.39}, xx = {0.82, 0.92}, zz = {1.15, 1.35}, xz = {-0.4, 0.4}, ragged = {0.1, 0.2}, ragged_wave = {2500, 3500},
			rate = {0.0016, 0.0019}, swell = {0, 360}, floor = {0.3, 0.4}, ridge = {0.6, 0.7},
			axis = {-1100, 1100}, bend = {100, 300}, bend_wave = {2500, 3500}, wander = {100, 200}, wander_wave = {3000, 4000}, width = {900, 1200},
			lumps = {0.45, 0.55}, lumps_wave = {500, 850}, taper = {0.9, 1}, bank = {1, 1}, reef = {0.010, 0.015},
		},
		history = {
			{cell = 32, years = 2000, steps = {3, 4}, uplift = {1, 1}, sea = {102, 108}},   // the sea rises over the bank as the ice melts, and the reef caps its top
			{cell = 32, years = 2000, steps = {4, 5}, uplift = {1, 1}, sea = {-28, -22}},   // then falls, and rises again, five times more
			{cell = 32, years = 2000, steps = {3, 3}, uplift = {1, 1}, sea = {22, 28}},
			{cell = 32, years = 2000, steps = {4, 5}, uplift = {1, 1}, sea = {-28, -22}},
			{cell = 16, years = 2000, steps = {3, 3}, uplift = {1, 1}, sea = {22, 28}},
			{cell = 16, years = 2000, steps = {4, 5}, uplift = {1, 1}, sea = {-28, -22}},
			{cell = 16, years = 2000, steps = {3, 3}, uplift = {1, 1}, sea = {22, 28}},
			{cell = 16, years = 2000, steps = {4, 5}, uplift = {1, 1}, sea = {-28, -22}},
			{cell = 16, years = 2000, steps = {3, 3}, uplift = {1, 1}, sea = {22, 28}},
			{cell = 16, years = 2000, steps = {4, 5}, uplift = {1, 1}, sea = {-28, -22}},
			{cell = 16, years = 2000, steps = {3, 3}, uplift = {1, 1}, sea = {22, 28}},
			{cell = 16, years = 2000, steps = {4, 5}, uplift = {1, 1}, sea = {-28, -22}},
			{cell = 16, years = 1000, steps = {7, 9}, uplift = {1, 1}, sea = {30, 36}},     // the last rise, and the thousands of years since
		},
	},
}

Lattice :: struct {
	origin: [2]f64,   // world-space (wx, wz) of the grid's (0, 0) corner
	step:   f64,      // metres per cell (64, 32, 16)
	cell0:  [2]i32,   // global integer lattice index of cell (0, 0)
}

Region :: struct {
	kind:         string,
	size:         f64,      // metres along a side; the region's rim is always sea on an island
	origin:       [2]i32,   // where its middle lies in the world; everything in it is stored relative to that
	on_continent: bool,     // true for a 4,096 m walkable continental tile (continents.odin)
	tile_key:     [2]i32,   // integer tile coordinates (tx, tz) when on_continent
	core_lo:      [2]f64,   // world-space owned core bounds [core_lo, core_hi) when on_continent
	core_hi:      [2]f64,
	latitude:     f64,      // degrees north the island's climate follows (climate.odin), which the sun's path and the land's sunlight both read
	climate:      Climate,  // its base climate, from that latitude and the sea round it
	shape:        Shape(f64),
	strike:       [2]f64,   // unit vector along the range, east and south
	story:        ^Story,
	history:      []Phase(f32),
	vents:        [dynamic]Vent,   // in the order they open
	features:     [dynamic]Feature,   // what events made, in the order they were made (events.odin)
}

// World-space coordinates and seed for procedural hashing on continental tiles; region-local on islands.
hash_pos :: #force_inline proc(x, z: f64) -> (f64, f64) {
	if region != nil && region.on_continent do return x + f64(region.origin.x), z + f64(region.origin.y)
	return x, z
}
hash_block :: #force_inline proc(bx, bz: i32) -> (i32, i32) {
	if region != nil && region.on_continent do return bx + region.origin.x, bz + region.origin.y
	return bx, bz
}
hash_seed :: #force_inline proc() -> u32 {
	return world_seed if (region != nil && region.on_continent) else seed
}
grid_world_cell :: #force_inline proc(g: ^Grid, c: int) -> (gx, gz: i32) {
	if region != nil && region.on_continent do return g.at.cell0.x + i32(c%g.n), g.at.cell0.y + i32(c/g.n)
	return i32(c%g.n), i32(c/g.n)
}

// A vent, drawn from its phase's ranges.
Vent :: struct {
	phase:         int,
	swells:        bool,     // part of the original edifice, before the uplift
	at:            [2]f64,   // relative to the region's middle
	top, build:    f32,      // height of its top once built, and how much it raised the ground there
	reach:         f32,      // how far out its form comes down to the ground it was built on
	form:          f32,
	crater, deep:  f32,      // the radius its top falls in over, or 0, and the depth of the floor under the rim
	floor:         f32,      // the height of that floor
	fallen:        bool,     // its top has fallen in, and the water reaching its floor sinks there
}

SEA_BED :: -200   // metres, the floor of the open sea round a high island

// Height of a vent's form at a point, once built, and how much rock it lays there at most: the
// height of its form over the ground it was built on, all it built at its top and nothing at its
// foot. So it fills the hollows near it up to its form, and lies thinly over the ground further
// out, never more than it erupted. It falls away faster or slower by direction, as flows ran
// further one way than another.
vent_top :: proc(v: Vent, x, z: f64) -> (top, thick: f32) {
	return vent_top_cached(nil, v, x, z)
}

fbm4_cached :: #force_inline proc "contextless" (nc: ^[4]Noise_Cache, x, z, wavelength, cell: f64, seed: u32) -> f32 {
	if wavelength <= 2*cell do return 0
	sum: f32 = 0
	if w0 := band(wavelength, cell); w0 > 0 {
		v0 := noise1_cached(&nc[0], x/wavelength, z/wavelength, seed)
		sum += w0*(v0*2 - 1)
		wl1 := wavelength*0.5
		if w1 := band(wl1, cell); w1 > 0 {
			px, pz := 0.8*x - 0.6*z, 0.6*x + 0.8*z
			v1 := noise1_cached(&nc[1], px/wl1, pz/wl1, seed + 1)
			sum += w1*0.5*(v1*2 - 1)
			wl2 := wl1*0.5
			if w2 := band(wl2, cell); w2 > 0 {
				px, pz = 0.8*px - 0.6*pz, 0.6*px + 0.8*pz
				v2 := noise1_cached(&nc[2], px/wl2, pz/wl2, seed + 2)
				sum += w2*0.25*(v2*2 - 1)
				wl3 := wl2*0.5
				if w3 := band(wl3, cell); w3 > 0 {
					px, pz = 0.8*px - 0.6*pz, 0.6*px + 0.8*pz
					v3 := noise1_cached(&nc[3], px/wl3, pz/wl3, seed + 3)
					sum += w3*0.125*(v3*2 - 1)
				}
			}
		}
	}
	return sum/1.875
}

vent_top_cached :: #force_inline proc(l_nc: ^[3]Noise_Cache, v: Vent, x, z: f64) -> (top, thick: f32) {
	sh, k := region.shape, REFERENCE/region.size
	dx, dz := x - v.at.x, z - v.at.y
	r := math.sqrt(dx*dx*sh.xx + dz*dz*sh.zz + dx*dz*sh.xz)
	out := [2]f64{dx, dz}/max(r, 1)*f64(v.reach)
	// Sample on the rim, so each lobe runs downhill from the vent without a
	// seam at north. Keep the same bound on reach used to cull distant cells.
	u, w := (v.at.x + out.x)*k, (v.at.y + out.y)*k
	lobe := fbm3_cached(l_nc, u, w, sh.lumps_wave, 1, seed + 3) if l_nc != nil else fbm(u, w, sh.lumps_wave, 1, 3, seed + 3)
	if sh.ribs > 0 && v.swells {
		lobe = math.lerp(lobe, fbm(u, w, sh.lumps_wave*0.29, 1, 2, seed + 531), f32(sh.ribs))
	}
	top = v.top - v.build*math.pow(f32(r)/v.reach, v.form)*(1 + f32(sh.lumps)*lobe)
	return top, max(top - (v.top - v.build), 0)
}

// The ground the vents built at a point, before anything wore it: the open sea's floor, raised
// to each vent's form in turn, lowered into each crater, and swelled as the magma rose. With
// `upto`, the ground the next vent opened on. The rock's beds lie parallel to it; the forming
// builds each vent on the ground as the history has left it, worn as well.
built :: proc(x, z: f64, upto := max(int)) -> f32 {
	upto := min(upto, len(region.vents))
	lift := uplift_at(x, z, shore(x, z))
	h, phase := f32(SEA_BED), 0
	swell :: proc(h: ^f32, phase: ^int, until: int, lift: f32) {
		for ; phase^ < until; phase^ += 1 do h^ += lift*region.history[phase^].steps*region.history[phase^].years*region.history[phase^].uplift
	}
	for v in region.vents[:upto] {
		swell(&h, &phase, v.phase, lift)
		top, thick := vent_top(v, x, z)
		h = max(h, min(top, h + thick))
		if v.crater > 0 && math.hypot(x - v.at.x, z - v.at.y) < f64(v.crater) do h = min(h, v.floor)
	}
	swell(&h, &phase, region.vents[upto].phase if upto < len(region.vents) else len(region.history), lift)
	return h
}

// A phase of a kind's history as a seed draws it: its steps, uplift, sea and how many vents open,
// but not where. Its own procedure, so that the world can read an island's sea before forming it
// (arrivals.odin).
phase_draw :: proc(p: Phase([2]f32), i: int, key: i32, s: u32) -> Phase(f32) {
	draw :: proc(r: [2]f32, i, key: i32, s: u32) -> f32 { return r[0] + (r[1] - r[0])*hash01(i, key, s + 521) }
	k := i32(3*i)
	return {cell = p.cell, years = p.years, steps = math.round(draw(p.steps, k, key, s)), uplift = draw(p.uplift, k + 1, key, s), sea = draw(p.sea, k + 2, key, s), vents = math.round(draw(p.vents, k, key + 1, s))}
}

// The gradients of signed distance across the volcanic front and, away
// from a front, crust thickness. Turn through 90 degrees to follow the
// structure. Positive across-strike is towards the back of the arc. Try
// the shorter baseline at a plate edge. Distances are kilometres.
range_strike :: proc(at: [2]f32) -> (strike: [2]f64, source: string) {
	c, _ := known_at(at)
	for d in ([2]f32{12, 6}) {
		e, _ := known_at(at + {d, 0})
		w, _ := known_at(at - {d, 0})
		s, _ := known_at(at + {0, d})
		n, _ := known_at(at - {0, d})
		if min(c.thick, e.thick, w.thick, s.thick, n.thick) <= 0 do continue   // outside the sampled world
		if e.plate != c.plate || w.plate != c.plate || s.plate != c.plate || n.plate != c.plate do continue
		if max(c.front, e.front, w.front, s.front, n.front) < 1e3 {
			x, z := f64(e.front - w.front), f64(s.front - n.front)
			if r := math.hypot(x, z); r > 0.5*f64(d) && r < 3*f64(d) do return {z/r, -x/r}, "volcanic front"
		}
		x, z := f64(e.thick - w.thick), f64(s.thick - n.thick)
		if r := math.hypot(x, z); r > 0.1 do return {z/r, -x/r}, "crust thickness"
	}
	a := 2*math.PI*f64(hash01(0, 0, seed + 524))
	return {math.cos(a), math.sin(a)}, "local draw where no regional direction was clear"
}

along_range :: proc(x, z: f64) -> (along, across: f64) {
	d := region.strike
	return x*d.x + z*d.y, z*d.x - x*d.y
}

// Draw the region's record from the seed, of the named kind or, with none named, of the kind
// the seed picks: each row draws a number keyed by its name, raised to one over its weight, and
// the highest wins, so a row wins in proportion to its weight and a new row changes only the
// seeds it wins. The region is `size` metres across. With a record of the regional history's, what
// it says is read in place of the draws (record_phases). False if no kind has the name.
region_init :: proc(name: string, size: f64 = REFERENCE, record: ^Record = nil) -> bool {
	kind: ^Kind
	best: f32 = -1
	for &k in KINDS {
		h := math.pow(hash01(i32(fnv.fnv32a(transmute([]u8)k.name)), 0, seed + 500), 1/k.weight)
		if (name == "" && h > best) || k.name == name do kind, best = &k, h
	}
	if kind == nil do return false
	key := i32(fnv.fnv32a(transmute([]u8)kind.name))
	N :: size_of(Shape(f64))/size_of(f64)
	ranges, drawn := transmute([N][2]f64)kind.shape, [N]f64{}
	for r, i in ranges do drawn[i] = r[0] + (r[1] - r[0])*f64(hash01(i32(i), key, seed + 520))
	region.kind, region.size, region.shape = kind.name, size, transmute(Shape(f64))drawn   // its origin is its island's (gen_init)
	region.strike = {1, 0}
	source: string
	if region.shape.skew > 0 && record != nil {
		region.strike, source = range_strike(known_point(f64(region.origin.x), f64(region.origin.y)))
	}
	region.latitude = 30   // as the islands the plants come from (27 to 34° N), until the island's own is read (climate_init)
	for &s in STORIES do if s.name == kind.story do region.story = &s
	region.history = make([]Phase(f32), len(kind.history))
	plan := make([]Phase(f32), len(kind.history), context.temp_allocator)
	for p, i in kind.history do plan[i] = phase_draw(p, i, key, seed)
	if record != nil do record_phases(kind, record, plan, &region.shape)
	from := [2]f64{}   // the middle of the last vents to open
	// Uplift is laid out once for the whole history, so only original vents can drive it.
	early := true
	for p, i in kind.history {
		region.history[i] = plan[i]
		// Each vent draws its own place, size and form within the phase's ranges.
		middle, first := [2]f64{}, len(region.vents)   // the vents of a phase erupt together, each onto the ground as it stood
		for _ in 0..<int(region.history[i].vents) {
			j := i32(len(region.vents))*8
			vary :: proc(r: [2]f32, j, key: i32) -> f32 { return r[0] + (r[1] - r[0])*hash01(j, key, seed + 522) }
			turn, out := 2*math.PI*f64(hash01(j, key, seed + 523)), f64(vary(p.spread, j, key))*region.size/REFERENCE
			v := Vent{phase = i, swells = early, at = from + out*[2]f64{math.cos(turn), math.sin(turn)}, build = vary(p.build, j + 1, key), form = vary(p.form, j + 2, key)}
			if record != nil && record.on && record.vent.arc && j == 0 do v.build = math.lerp(p.build[0], p.build[1], clamp((record.vent.built - ARC_TOP[0])/(ARC_TOP[1] - ARC_TOP[0]), 0, 1))   // the history's volcano, the taller the higher it builds
			v.reach = v.build/vary(p.flank, j + 3, key)*f32(region.size/REFERENCE)
			v.top = built(v.at.x, v.at.y, first) + v.build
			append(&region.vents, v)
			middle += v.at/f64(region.history[i].vents)
			// The floor lies under the lowest point of the rim, so the crater is closed.
			if crater := vary(p.crater, j + 4, key)*f32(region.size/REFERENCE); crater > 0 {
				rim: f32 = 1e6
				for a in 0..<32 do rim = min(rim, built(v.at.x + f64(crater)*math.cos(f64(a)*math.PI/16), v.at.y + f64(crater)*math.sin(f64(a)*math.PI/16)))
				last := &region.vents[len(region.vents) - 1]
				last.crater, last.deep = crater, vary(p.deep, j + 5, key)
				last.floor = rim - last.deep
			}
		}
		if region.history[i].vents > 0 do from = middle
		if region.history[i].uplift > 0 do early = false
	}
	fmt.printf("island: %s, %.1f km across, the swell from %.0f°", region.kind, region.size/1000, region.shape.swell)
	if source != "" do fmt.printf("; range follows the %s at %.1f° from east towards south", source, math.to_degrees(math.atan2(region.strike.y, region.strike.x)))
	if r := region.shape.reef; r > 0 do fmt.printf("; coral builds up to the sea %.1f mm/yr where it is shallower than %.0f m, on a bank rising with the island", r*1000, f32(REEF_DEPTH))
	for p, i in region.history {
		if p.sea != 0 do fmt.printf("; the sea %s %.0f m", "rises" if p.sea > 0 else "falls", abs(p.sea))
		for v in region.vents do if v.phase == i {
			fmt.printf("; a vent %.1f km from the middle builds a %s %.0f m high", math.hypot(v.at.x, v.at.y)/1000, "cone" if v.form < 1.5 else "dome", v.build)
			if v.crater > 0 do fmt.printf(" whose top falls in, %.1f km across, to a floor %.0f m under its rim", 2*v.crater/1000, v.deep)
		}
		rising := fmt.tprintf(" rising %.2f mm/yr", p.uplift*f32(region.shape.rate)*1000) if p.uplift > 0 else " at rest" if region.shape.rate > 0 else ""
		if p.steps > 0 do fmt.printf("; %.0f kyr%s on %d m cells", p.steps*p.years/1000, rising, p.cell)
	}
	fmt.println()
	return true
}

// What an island's record says, read in place of its kind's draws, each into its kind's range, since
// the forming's rates are its own, not the plates' (they make an island's relief from its rock and
// the erosion's law, over a few million years): its uplift at the heart, by how fast its crust rose
// on average over the regional history's last steps, against the window on how fast it rises that
// its kind's host reads; on a volcano, how high it builds by how high the history's built, and how
// long the sea has cut it since, by the volcano's age.
record_phases :: proc(kind: ^Kind, record: ^Record, plan: []Phase(f32), shape: ^Shape(f64)) {
	rising := Window{lo = 1e30}
	for w in (kind.hosts[0] if len(kind.hosts) > 0 else nil) do if w.field == .Rising do rising = w
	if rising.lo < 1e29 {
		lo, hi := rising.lo if rising.lo > -ANY else rising.hi - 1, rising.hi if rising.hi < ANY else rising.lo + 1
		mean: f32
		for r in record.past do mean += r/PAST
		shape.rate = math.lerp(kind.shape.rate[0], kind.shape.rate[1], f64(clamp((mean - lo)/(hi - lo), 0, 1)))
	}
	// The phases after a volcano's first: the older it is, against the window on a volcano's age its
	// kind's host reads (or with none, a vent's whole life), the longer the sea has cut it.
	age := Window{lo = 0, hi = VENT_LIFE[1]}
	for w in (kind.hosts[0] if len(kind.hosts) > 0 else nil) do if w.field == .Vent do age = w
	young, old := age.lo if age.lo > -ANY else max(age.hi - 1, 0), age.hi if age.hi < ANY else age.lo + 1
	if record.on && record.vent.arc && laid_by(kind) != .Plates do for &p, i in plan[1:] {
		r := kind.history[i + 1].steps
		if p.vents == 0 do p.steps = math.round(math.lerp(r[0], r[1], clamp((record.vent.born - young)/(old - young), 0, 1)))
	}
}

Grid :: struct {
	// Continental grids have land on the rim. They keep a dense halo
	// until the final crop, including the work arrays below.
	at: Lattice,
	holding: ^Tile_Holding,
	inflows: []Tile_Inflow,
	lake_floor, soft, cut, face: []f32,
	n:      int,
	d:      f32,            // cell size, metres
	z:      []f32,          // ground elevation, over the sea as it stands now
	fill:   []f32,          // elevation once hollows are filled: the surface water runs down
	next:   []i32,          // the cell each land cell drains into, -1 for the sea or SINK for a crater floor
	area:   []f32,          // land draining through each cell, m²
	uplift: []f32,          // m/yr at the shape's full rate
	sea:    []bool,
	weathered: []f32,       // share of a shallow mantle weathered since the last cut, from 0 to 1
	ec:     []Erode_Cell,   // packed 32-byte erosion state (soft, uplift, base, nlen, ndecay, face, load, cut), freed after slide_make
	load:   []f32,          // unused in normal runs (held inside ec); kept for unit test lake_silt compatibility
	face_land: []f32,       // compact land-indexed copy of ec.face kept until rivers_trace/falls_make
	base:   []f32,          // height of the rock stack's base under each cell (rock.odin),
	bodies: []Grid_Body,    // and any cover or body, where the island's rock has one the cells can hold; nil where not (grid_under)
	jitter: [][2]f32,       // where each cell's node sits in its square, so flow has no favourite compass direction
	seen:   []bool,
	order:  [dynamic]i32,   // land cells from the shore upward
	heap:   Heap,
	lift:   f32,            // the share of the uplift in this phase
	left:   f32,            // years of full uplift still to come
	rise:   f32,            // metres the sea has still to rise
	keep:   bool,           // the water that stands in a hollow is a lake, and the ground under it is left as it is
	block:       []u8,             // persistent arrays: z, area, weathered, next, sea
	erode_block: []u8,             // transient block 1 (freed after slide_make): ec, steps, seen
	gen_block:   []u8,             // transient block 2 (freed after gen_init): fill, base, uplift, jitter
	z_orig:      [^]f32,           // original persistent z slot in block (in case creep swapped z and fill)
	open:     []i32,            // the table of sea cells the coast reads, kept from step to step (sea_table),
	reached:  []i32,            // the last mouth whose silt reached each cell, numbered on the grid from 1 so it is never cleared,
	mouths:   i32,              // and the mouths so far
	steps:       [][8]f32,         // precomputed edge lengths in OFFSETS order, carved from erode_block
	sinks:       [dynamic]i32,     // reusable buffer for route()
	bed:         [dynamic]Deposit, // reusable buffer for bay_fill()
	basin:       []u8,             // disjoint drainage basin group per cell for parallel erode()
	dirty_stamp: []i32,            // O(1) collapse dirty box stamp for coast()
	max_col_z:   []f32,            // max pre-collapse z of any cell collapsed within `back` of cell c on current stamp
	dirty_seq:   i32,
	erode_law:   []Erode_Law,      // precomputed {erodes, limit} for rocks.table[ROCK_SIM][0..STACK_LEN)
	creep_law:   []f32,            // precomputed creep rate for rocks.table[ROCK_SIM][0..STACK_LEN)
	group_bufs:  [ERODE_GROUPS][dynamic]i32,   // disjoint basin buffers built in route() and reused by erode()
	group_order: [ERODE_GROUPS]int,
	groups_n:    int,
	groups_len:  int,
	groups_ready: bool,
	land_tbl:    Land_Table,       // tight-bbox prefix sum of !sea for coast() and bay_fill()
	sea_dirty:   bool,             // true whenever g.sea changed since land_tbl was built
	sea_dirty_y: int,              // lowest row y whose g.sea changed since land_tbl was built
	land_lo:     []i32,            // inclusive min x of land (!sea) per row, or n if none
	land_hi:     []i32,            // inclusive max x of land (!sea) per row, or -1 if none
	shallow_lo:  []i32,            // inclusive min x of (!sea || z > -WAVE_BASE) per row, or n if none
	shallow_hi:  []i32,            // inclusive max x of (!sea || z > -WAVE_BASE) per row, or -1 if none
	ly0, ly1:    int,              // inclusive min/max y of land rows
	lx0, lx1:    int,              // inclusive min/max x of land cols
	sy0, sy1:    int,              // inclusive min/max y of shallow/land rows
	spans_valid: bool,
	seen_halo:   bool,             // true when g.seen is initialized to 1 outside active land spans
	bheap:       []u64,            // SoA binary heap scratch buffer for route_flood_soa (dynamically grown)
	bheap_cap:   int,              // capacity of hk/hc in g.bheap
	shore_seeds: [dynamic]i32,     // cached row-major shore cells when g.sea is unchanged since previous step
	shore_seeds_valid: bool,
	roof_bits:   []u64,            // 1 bit per cell: 1 iff g.bodies[c].roof != NO_ROOF (51 KB vs 6.5 MB)
	shore_buf:   [dynamic]Shore_Entry, // shore cells in exact g.order order, collected inside route_flood_soa
	shore_stamp: []i32,            // per-cell stamp tracking shore membership in coast() without scanning g.order
	shore_seq:   i32,
	shore_valid: bool,             // true when shore_buf holds exact interior shore cells since last sea change
	fill_valid:  bool,             // true when g.fill is untouched since route() (sorted along g.order)
}

// The finished land, read by the generator.
Land :: struct {
	at: Lattice,
	has_lakes: bool,
	belt, belt_rise, talus: []f32,
	n:     int,        // cells along a side at 16 m
	block: []u8,       // single cache-line-staggered anonymous mmap holding all n*n persistent Land grids
	z:     [5][]f32,   // elevation at 16 to 256 m cells, each the mean of the one finer
	slope: []f32,      // steepness
	wet:   []f32,      // 0 on ridges to 1 in valley floors
	live:  []u64,      // 1-bit-per-cell mask of ground a person could live on
	grid:  ^Grid,      // the finest grid, kept for the river network
	// Compact land-cell index over the island's tight bounding box [cell_x0..+cell_w) x [cell_y0..+cell_h).
	// Entry 0 is the sentinel zero slot for sea cells; 1..=len(g.order) index land cells.
	cell_x0, cell_y0, cell_w, cell_h: int,
	cell_idx: []u32,
	// What a place on the land gives what grows there (land_local): on land cells only.
	facing:  []f32,    // the bearing the ground falls toward, degrees from north
	hump:    []f32,    // metres the ground stands over the mean ground in a square 208 m across; under it, a hollow
	inland:  []f32,    // metres to the nearest sea
	sun:     []f32,    // clear-sky sunlight through a year, against the same ground lying flat (indexed by land_idx)
	exposed: []f32,    // 0 in a hollow sheltered from the wind to 1 on a crest or shore facing the wind and salt
	above:   []f32,    // metres over the stream or shore a cell drains to; the cold air of a still night pools from there up
	table:   []f32,    // metres under the ground the water in it stands: `above`, where the water runs off to that stream or shore; SANK where it sinks into the rock or a crater's floor
	soil:    []f32,    // metres of soil over the rock
	flora: []u8,       // index into FLORAS, zero keeps the community's mix
	mix: [len(FLORAS)]Mix,
	flora_count: [len(FLORAS)]int,
	community: []u8,   // the plant community that won the race for each land cell (plants_init), 255 at sea
	age:     []f32,    // years since a storm or slide last threw the canopy of the stand a cell lies in (plants_init)
	valley:  []f32,    // m² drained by the stream a cell drains to (indexed by land_idx)
	slid:    []f32,    // metres of slide debris laid on a cell, or under 0, taken from it (events.odin)
	lake:    []u8,     // 1 + the feature whose lake or pond covers a cell, or 0
	swell:   []f32,    // on land beside the sea, how open the shore is to the waves (exposure, indexed by land_idx)
	surf:    []f32,    // within 48 m of the shore, on land or at sea, how open the shore nearest is to the waves
	supply:  []f32,    // sand the rivers bring the shore, from each mouth along 320 m of it
	lifted:  []f32,    // metres the wind off the sea has been raised to by the ground it crossed, at sea too
	pebble:  []Mat,    // the rock a stream's gravel is of (pebbles_make, rock.odin), or Air; none where the rock was not read from the island's setting
	mouth:   []u16,    // 1 + the stream mouth whose fan a cell lies in (mouths_make, rivers.odin), or 0
	rain:    []f32,    // mm a year, on the 64 m grid (land_rain, climate.odin)
	hydro:   []Hydrology,
	sediment: Sediment,
	flow:    []f32,    // mean m³/s reaching each cell through the surface drainage (land_flow)
	rained:  f32,      // and its mean over the land
}

// Ground a person could live on, from where the villages on eight real islands stand
// (interesting-world/notes/real-islands.md, "Livable ground"): no steeper than 20°, which
// holds 85 to 93% of their buildings on six of them and the gentler half of Mikurajima's, at
// least 2 m above the sea, in a patch of a hectare or more. Height above the sea, distance
// from it and distance from a stream told the villages from the rest of the land not at all.
LIVABLE :: 0.364   // tan 20°

// Positive inland, negative at sea, at a point relative to the region's middle.
shore :: proc(x, z: f64, positive_only := false) -> f32 {
	sh, k := region.shape, REFERENCE/region.size
	if sh.radius == 0 do return -1
	u, v := along_range(x, z)
	r := f32(math.sqrt(u*u*sh.xx + v*v*sh.zz + u*v*sh.xz))/f32(sh.radius*region.size)
	edge := f32(max(abs(x), abs(z)))/f32(0.5*region.size)
	falloff := 4*smoothstep(0.86, 1, edge)
	if positive_only && 1 - r*(1 - f32(abs(sh.ragged))) - falloff <= 0 do return -1
	return 1 - r*(1 + f32(sh.ragged)*fbm(u*k, v*k, sh.ragged_wave, 1, 4, seed + 1)) - falloff
}

shore_cached :: #force_inline proc(sh_nc: ^[4]Noise_Cache, x, z: f64, positive_only := false) -> f32 {
	sh, k := region.shape, REFERENCE/region.size
	if sh.radius == 0 do return -1
	u, v := along_range(x, z)
	r := f32(math.sqrt(u*u*sh.xx + v*v*sh.zz + u*v*sh.xz))/f32(sh.radius*region.size)
	edge := f32(max(abs(x), abs(z)))/f32(0.5*region.size)
	falloff := 4*smoothstep(0.86, 1, edge)
	if positive_only && 1 - r*(1 - f32(abs(sh.ragged))) - falloff <= 0 do return -1
	return 1 - r*(1 + f32(sh.ragged)*fbm4_cached(sh_nc, u*k, v*k, sh.ragged_wave, 1, seed + 1)) - falloff
}

// Arrays of a value for each of n × n cells, carved one after another from a block, each begun 20
// cache lines further into a page than the one before. Arrays made alone begin a whole number of
// pages apart, which puts a cell's values in all of them into one set of the cache, which holds
// eight, and a step of the forming reads a dozen for each cell.
room :: proc(n: int, $T: typeid) -> int { return ((n*n*size_of(T) + 127) &~ 127) + 1280 }
carve :: proc(block: []u8, at: ^int, n: int, $T: typeid) -> []T {
	defer at^ += room(n, T)
	return slice.from_ptr((^T)(&block[at^]), n*n)
}

// Rows of an n × n grid to a part of the work shared among threads (`shared`, regions.odin).
// Small grids (64 m, n <= 160) run inline to avoid waking helper threads hundreds of times per island.
rows :: proc(n: int) -> int {
	if n <= 160 do return n
	return max(n/16, 16)
}

// Allocate a Grid's 3 lifetime-tiered array blocks (persistent, erosion-transient, gen-transient)
// via anonymous mmap so skipped/sea pages never fault into RSS and munmap returns RAM immediately.
grid_alloc_blocks :: proc(g: ^Grid) {
	n := g.n
	// Disjoint initial staggers (0, 2304, 3072 mod 4096) prevent L1D cache set aliasing across blocks.
	stagger_e :: 2304
	stagger_g :: 3072
	g.block       = sparse_make(u8, 3*room(n, f32) + room(n, i32) + room(n, bool))
	g.erode_block = sparse_make(u8, stagger_e + room(n, Erode_Cell) + room(n, [8]f32) + room(n, bool))
	g.gen_block   = sparse_make(u8, stagger_g + 3*room(n, f32) + room(n, [2]f32))
	at := 0
	g.z, g.area, g.weathered = carve(g.block, &at, n, f32), carve(g.block, &at, n, f32), carve(g.block, &at, n, f32)
	g.next, g.sea = carve(g.block, &at, n, i32), carve(g.block, &at, n, bool)
	g.z_orig = raw_data(g.z)
	at = stagger_e
	g.ec    = carve(g.erode_block, &at, n, Erode_Cell)
	g.steps = carve(g.erode_block, &at, n, [8]f32)
	g.seen  = carve(g.erode_block, &at, n, bool)
	at = stagger_g
	g.fill, g.base, g.uplift = carve(g.gen_block, &at, n, f32), carve(g.gen_block, &at, n, f32), carve(g.gen_block, &at, n, f32)
	g.jitter = carve(g.gen_block, &at, n, [2]f32)
	if rocks_held() {
		g.bodies = sparse_make(Grid_Body, n*n)
		g.roof_bits = make([]u64, (n*n + 63) >> 6)
	}
	mem.set(raw_data(g.next), 0xFF, n*n*size_of(i32))
}

// Allocate all persistent n*n Land grids + rivers.stream from one cache-line-staggered mmap.
// Gives 1 mmap syscall per island, zero L1D set aliasing, and 0 physical RSS for untouched sea/slide/lake/hydro pages.
land_alloc_block :: proc(g: ^Grid) {
	n := g.n
	sparse_free(land.block)
	total := 15*room(n, f32) + 2*room(n, u8) + room(n, u16) + room(n, bool) + room(n, Hydrology)
	land.block = sparse_make(u8, total)
	at := 0
	land.slope   = carve(land.block, &at, n, f32)
	land.wet     = carve(land.block, &at, n, f32)
	land.facing  = carve(land.block, &at, n, f32)
	land.hump    = carve(land.block, &at, n, f32)
	land.inland  = carve(land.block, &at, n, f32)
	land.exposed = carve(land.block, &at, n, f32)
	land.above   = carve(land.block, &at, n, f32)
	land.table   = carve(land.block, &at, n, f32)
	land.soil    = carve(land.block, &at, n, f32)
	land.surf    = carve(land.block, &at, n, f32)
	land.supply  = carve(land.block, &at, n, f32)
	land.lifted  = carve(land.block, &at, n, f32)
	land.slid    = carve(land.block, &at, n, f32)
	land.flow    = carve(land.block, &at, n, f32)
	land.age     = carve(land.block, &at, n, f32)
	land.lake    = carve(land.block, &at, n, u8)
	land.flora   = carve(land.block, &at, n, u8)
	land.mouth   = carve(land.block, &at, n, u16)
	rivers.stream = carve(land.block, &at, n, bool)
	land.hydro   = carve(land.block, &at, n, Hydrology)
}

// A grid over the region as it stands at the start.
grid_make :: proc(n: int, skip_init_z := false) -> ^Grid {
	g := new(Grid)
	g.n, g.d = n, f32(region.size)/f32(n)
	grid_alloc_blocks(g)
	has_faults := false
	for body in rocks.bodies do if body.what == .Fault { has_faults = true; break }
	Make_Ctx :: struct { g: ^Grid, skip_init_z, has_faults: bool }
	mctx := Make_Ctx{g = g, skip_init_z = skip_init_z, has_faults = has_faults}
	shared(n, max(n/16, 8), &mctx, proc(mc: ^Make_Ctx, lo, hi: int) {
		g := mc.g
		n, k := g.n, REFERENCE/region.size
		d64, half := f64(g.d), region.size/2
		s6, s7, s8, s9 := seed + 6 + u32(n), seed + 7 + u32(n), seed + 8 + u32(n), seed + 9
		no_cover := rocks.cover == nil
		has_bodies := g.bodies != nil
		rbits := raw_data(g.roof_bits)
		skip_z, has_faults := mc.skip_init_z, mc.has_faults
		sh_nc: [4]Noise_Cache
		w_nc, fold_nc, cover_nc: [2]Noise_Cache
		l_nc, z_nc: [3]Noise_Cache
		for &c in sh_nc do noise_cache_init(&c)
		for &c in w_nc do noise_cache_init(&c)
		for &c in fold_nc do noise_cache_init(&c)
		for &c in cover_nc do noise_cache_init(&c)
		for &c in l_nc do noise_cache_init(&c)
		for &c in z_nc do noise_cache_init(&c)
		z_min := (f64(lo) + 0.5)*d64 - half
		z_max := (f64(hi - 1) + 0.5)*d64 - half
		prev_cull := rock_cull_begin(-half, z_min, half, z_max, LAND_CELL)
		defer rock_cull_end(prev_cull)
		#no_bounds_check for y in lo..<hi {
			row := y*n
			iz := i32(y)
			z := (f64(y) + 0.5)*d64 - half
			for x in 0..<n {
				c := row + x
				ix := i32(x)
				px := (f64(x) + 0.5)*d64 - half
				s := shore_cached(&sh_nc, px, z, skip_z)
				g.jitter[c] = [2]f32{hash01(ix, iz, s7) - 0.5, hash01(ix, iz, s8) - 0.5}*0.9
				// The beds decide how the rock wears; it also varies a little from one outcrop to the
				// next, which keeps streams from running in straight lines along the grid, and is
				// crushed along a fault.
				soft := math.exp(0.8*(hash01(ix, iz, s6) - 0.5))
				weak := rock_weak(px, z) if has_faults else f32(1)
				if no_cover do soft *= weak
				u := rock_base_cached(px, z, LAND_CELL, &fold_nc, &cover_nc)
				g.base[c] = u.base
				ec_base := u.base
				if has_bodies {
					g.bodies[c] = {u.cover, u.roof, u.body, weak, u.prov}
					if u.roof != NO_ROOF {
						intrinsics.atomic_or(&rbits[c >> 6], u64(1) << uint(c & 63))
						ec_base = 1e30
					}
				}
				up := uplift_at_cached(&w_nc, &l_nc, px, z, s)
				g.uplift[c] = up
				g.ec[c] = {soft = soft, uplift = up, base = ec_base, nlen = g.d, face = 1}
				if !skip_z {
					g.sea[c] = s <= 0
					if s > 0 {
						au, av := along_range(px, z)
						g.z[c] = 0.5 + 30*s + 25*(1 + fbm3_cached(&z_nc, au*k, av*k, 900, 1, s9))
					} else {
						g.z[c] = -2 - 60*smoothstep(0, 0.2, -s) + (SEA_BED + 62)*smoothstep(0.2, 0.5, -s)   // sea bed, falling away steeply as off a real high island
					}
				}
			}
		}
	})
	grid_steps_init(g)
	grid_spans_alloc(g)
	grid_update_spans(g)
	return g
}

// Uplift at a point whose shore value is s, m/yr at the shape's full rate: everywhere inland and
// more along the range; and wherever magma rising into a vent's cone swells it from within, the
// more the more it built, most under its top or evenly across the floor of a crater and its rim.
uplift_at :: proc(x, z: f64, s: f32) -> f32 {
	return uplift_at_cached(nil, nil, x, z, s)
}

// Keep the front of the range steep. A second limb grows into the back
// slope, taking uplift from the main limb as the two separate. The bend
// decides where they meet. A small split leaves a single broad shoulder.
range_profile :: proc(u, d: f64) -> f32 {
	sh := region.shape
	width := sh.width*(1 + (sh.skew if d > 0 else -sh.skew))
	q := d/width
	if sh.fork == 0 do return f32(math.exp(-(q*q)))
	along := u/sh.bend_wave + 0.55*math.cos(sh.bend_phase)
	if sh.fork < 0 do along = -along
	open := f64(smoothstep(-0.55, 1.25, f32(along)))
	share := min(abs(sh.fork)*0.65, 1.0)
	gap := (0.65 + 0.74*abs(sh.fork))*open
	front := (q + 0.20*gap)/(1 - 0.32*share*open)
	back := (d/sh.width - 0.85*gap)/0.61
	a := math.exp(-math.pow(abs(front), 1.5))
	b := share*(0.34 + 0.67*open)*math.exp(-back*back)
	meeting := math.exp(-5*along*along - 2.4*front*front)
	return f32(max(a, b) + 0.16*min(a, b) + (1.22 - 0.42*share)*meeting)
}

uplift_at_cached :: #force_inline proc(w_nc: ^[2]Noise_Cache, l_nc: ^[3]Noise_Cache, x, z: f64, s: f32) -> f32 {
	sh, k := region.shape, REFERENCE/region.size
	lift: f32
	for vent in region.vents do if vent.swells {
		dx, dz := x - vent.at.x, z - vent.at.y
		if abs(dx) >= f64(vent.reach) || abs(dz) >= f64(vent.reach) do continue
		if r := max(f32(math.hypot(dx, dz)), vent.crater); r < vent.reach {
			lift += vent.build/1000*(1 - math.pow(r/vent.reach, max(vent.form, f32(sh.swelling))))
		}
	}
	u, v: f64
	have_uv := false
	if s > 0 {
		t := smoothstep(0, f32(sh.taper), s) if sh.taper > 0 else 1
		lift += f32(sh.floor)*t
		if sh.ridge > 0 {
			u, v = along_range(x, z)
			have_uv = true
			wander := fbm2_cached(w_nc, u*k, 0, sh.wander_wave, 1, seed + 2) if w_nc != nil else fbm(u*k, 0, sh.wander_wave, 1, 2, seed + 2)
			axis := sh.axis + sh.bend*math.sin(u*k/sh.bend_wave + sh.bend_phase) + sh.wander*f64(wander)
			lift += f32(sh.ridge)*t*range_profile(u*k, v*k - axis)
		}
	}
	if lift <= 0 do return 0
	if !have_uv do u, v = along_range(x, z)
	variation := fbm3_cached(l_nc, u*k, v*k, sh.lumps_wave, 1, seed + 3) if l_nc != nil else fbm(u*k, v*k, sh.lumps_wave, 1, 3, seed + 3)
	return f32(sh.rate)*lift*(1 + f32(sh.lumps)*variation)
}

grid_free :: proc(g: ^Grid) {
	if g.at.step > 0 {
		delete(g.block); delete(g.open); delete(g.reached); delete(g.order); delete(g.heap.items)
		delete(g.bodies); delete(g.inflows); delete(g.lake_floor)
		free(g)
		return
	}
	sparse_free(g.block); sparse_free(g.erode_block); sparse_free(g.gen_block); sparse_free(g.bodies)
	sparse_free(g.dirty_stamp); sparse_free(g.max_col_z); sparse_free(g.shore_stamp); sparse_free(g.reached); sparse_free(g.bheap)
	delete(g.face_land)
	delete(g.open); delete(g.order); delete(g.heap.items)
	delete(g.sinks); delete(g.bed); delete(g.basin)
	delete(g.erode_law); delete(g.creep_law); delete(g.land_tbl.data)
	for &gb in g.group_bufs do delete(gb)
	delete(g.shore_seeds)
	delete(g.land_lo); delete(g.land_hi); delete(g.shallow_lo); delete(g.shallow_hi)
	delete(g.roof_bits); delete(g.shore_buf)
	free(g)
}

grid_free_gen_transient :: proc(g: ^Grid) {
	if g == nil do return
	if g.gen_block != nil {
		if raw_data(g.z) != g.z_orig {
			// Restore persistent z slot inside g.block before unmapping g.gen_block.
			copy(g.fill, g.z)
			g.z, g.fill = g.fill, g.z
			if land.grid == g do land.z[0] = g.z
		}
		sparse_free(g.gen_block)
		g.gen_block = nil
	}
	sparse_free(g.bodies)
	g.bodies = nil
	delete(g.face_land)
	g.face_land = nil
	g.fill, g.jitter, g.base, g.uplift = nil, nil, nil, nil
	delete(g.heap.items)
	g.heap = {}
}

land_form :: proc() {
	started := time.now()
	history := region.history
	sea, rise: f32   // metres the sea has risen so far, and will in all
	for p in history do rise += p.sea
	g := grid_make(int(region.size)/history[0].cell)
	grid_laws_init(g)
	for p in history do g.left += p.steps*p.years*p.uplift
	for p, i in history {
		for g.d > f32(p.cell) do g = refine(g)
		n := g.n
		at :: proc(g: ^Grid, c: int) -> (x, z: f64) { return (f64(c%g.n) + 0.5)*f64(g.d) - region.size/2, (f64(c/g.n) + 0.5)*f64(g.d) - region.size/2 }
		ground :: proc(g: ^Grid, x, z: f64) -> f32 { return g.z[clamp(int((z + region.size/2)/f64(g.d)), 0, g.n - 1)*g.n + clamp(int((x + region.size/2)/f64(g.d)), 0, g.n - 1)] }
		// Where the sea moves, what lies below it now is sea bed and what it leaves is land: a
		// rise floods the valley mouths into inlets.
		if p.sea != 0 {
			for c in 0..<n*n {
				g.z[c] -= p.sea
				g.sea[c] = g.z[c] <= 0
				if g.sea[c] do g.next[c] = -1
			}
			sea += p.sea
			grid_update_spans(g)
		}
		g.lift, g.rise = p.uplift, rise - sea
		// The forms this phase's vents build, as they will stand, how much each raises the ground
		// at its top and how much rock it lays at most. They grow over the phase, burying what
		// they reach.
		form, grow, low, thick: []f32
		vx0, vy0, vx1, vy1 := 0, 0, n - 1, n - 1
		for &v in region.vents do if v.phase == i do v.top = ground(g, v.at.x, v.at.y) + v.build
		if p.vents > 0 {
			form, grow = sparse_make(f32, n*n), sparse_make(f32, n*n)
			low, thick = sparse_make(f32, n*n), sparse_make(f32, n*n)
			copy(low, g.z)
			// Compute tight bounding box of this phase's vents so open-sea cells far from any vent
			// are skipped completely during both form evaluation and per-step vent application.
			sh := region.shape
			min_lump := max(1 - f32(abs(sh.lumps)), 0.01)
			det := max(sh.xx*sh.zz - 0.25*sh.xz*sh.xz, 1e-6)
			inv_x_scale := math.sqrt(sh.zz/det)
			inv_z_scale := math.sqrt(sh.xx/det)
			d64, half := f64(g.d), region.size/2
			bx0, by0, bx1, by1 := n, n, -1, -1
			pv: [16]Vent
			pr2: [16]f64
			nv := 0
			for v in region.vents do if v.phase == i && nv < len(pv) {
				pv[nv] = v
				ratio := max(f32(1), (v.top + 350)/max(v.build, 1)) / min_lump
				max_r := f64(v.reach) * f64(math.pow(ratio, 1/max(v.form, 0.1))) + 1
				pr2[nv] = max_r*max_r
				rx := max_r*inv_x_scale + d64
				rz := max_r*inv_z_scale + d64
				bx0 = min(bx0, max(int(math.floor((v.at.x - rx + half)/d64)), 0))
				bx1 = max(bx1, min(int(math.ceil((v.at.x + rx + half)/d64)), n - 1))
				by0 = min(by0, max(int(math.floor((v.at.y - rz + half)/d64)), 0))
				by1 = max(by1, min(int(math.ceil((v.at.y + rz + half)/d64)), n - 1))
				nv += 1
			}
			vx0, vy0, vx1, vy1 = bx0, by0, bx1, by1
			Forms :: struct {
				g:                   ^Grid,
				pv:                  [16]Vent,
				pr2:                 [16]f64,
				nv:                  int,
				vx0, vx1, vy0:       int,
				form, grow, thick:   []f32,
			}
			forms := Forms{g, pv, pr2, nv, vx0, vx1, vy0, form, grow, thick}
			if vy0 <= vy1 && vx0 <= vx1 do shared(vy1 - vy0 + 1, max((vy1 - vy0 + 1)/16, 8), &forms, proc(f: ^Forms, lo, hi: int) {
				g := f.g
				n, d64, half := g.n, f64(g.d), region.size/2
				sh := region.shape
				l_nc: [3]Noise_Cache
				for &c in l_nc do noise_cache_init(&c)
				form_raw, grow_raw, thick_raw := raw_data(f.form), raw_data(f.grow), raw_data(f.thick)
				#no_bounds_check for yi in lo..<hi {
					y := f.vy0 + yi
					row := y*n
					pz := (f64(y) + 0.5)*d64 - half
					for x in f.vx0..=f.vx1 {
						c := row + x
						px := (f64(x) + 0.5)*d64 - half
						best_f := f32(-1e6)
						best_g := f32(0)
						best_th := f32(0)
						for vi in 0..<f.nv {
							v := f.pv[vi]
							dx, dz := px - v.at.x, pz - v.at.y
							r2 := dx*dx*sh.xx + dz*dz*sh.zz + dx*dz*sh.xz
							if r2 > f.pr2[vi] do continue
							if t, th := vent_top_cached(&l_nc, v, px, pz); t > best_f {
								best_f, best_g, best_th = t, v.build, th
							}
						}
						form_raw[c], grow_raw[c], thick_raw[c] = best_f, best_g, best_th
					}
				}
			})
		}
		for s in 0..<int(p.steps) {
			done := f32(s + 1)/p.steps
			if p.vents > 0 && vy0 <= vy1 && vx0 <= vx1 {
				z_raw, sea_raw, weath_raw := raw_data(g.z), raw_data(g.sea), raw_data(g.weathered)
				ec_raw := raw_data(g.ec)
				form_raw, grow_raw, low_raw, thick_raw := raw_data(form), raw_data(grow), raw_data(low), raw_data(thick)
				one_m_done := 1 - done
				#no_bounds_check for y in vy0..=vy1 {
					row := y*n
					for x in vx0..=vx1 {
						c := row + x
						if h := min(form_raw[c] - grow_raw[c]*one_m_done, low_raw[c] + thick_raw[c]*done); h > z_raw[c] {
							was_sea := sea_raw[c]
							is_sea := h <= 0
							z_raw[c], sea_raw[c], ec_raw[c].cut, weath_raw[c] = h, is_sea, 0, 0   // fresh rock the sea has yet to cut
							if was_sea != is_sea do g.shore_seeds_valid = false
							if g.spans_valid {
								if h > 0 do grid_expand_land(g, x, y)
								else if h > -WAVE_BASE do grid_expand_shallow(g, x, y)
							}
						}
					}
				}
			}
			route_erode(g, p.years)
			creep(g, p.years)
			coast(g, p.years)
			g.left -= p.years*p.uplift
			free_all(context.temp_allocator)
		}
		if p.vents > 0 {
			sparse_free(form); sparse_free(grow); sparse_free(low); sparse_free(thick)
		}
		// The tops of the vents that will fall in, fall, to a floor under the lowest point of the
		// rim, so the crater is closed.
		for &v in region.vents do if v.phase == i && v.crater > 0 {
			rim: f32 = 1e6
			for a in 0..<int(4*math.PI*v.crater/g.d) do rim = min(rim, ground(g, v.at.x + f64(v.crater)*math.cos(f64(a)*f64(g.d)/f64(2*v.crater)), v.at.y + f64(v.crater)*math.sin(f64(a)*f64(g.d)/f64(2*v.crater))))
			v.floor = rim - v.deep
			for c in 0..<n*n {
				if x, z := at(g, c); math.hypot(x - v.at.x, z - v.at.y) < f64(v.crater) {
					g.z[c], g.sea[c] = min(g.z[c], v.floor), min(g.z[c], v.floor) <= 0
					if g.sea[c] do g.next[c] = -1
				}
			}
			g.sea_dirty = true
			g.sea_dirty_y = 0
			g.shore_seeds_valid = false
			v.fallen = true
		}
	}
	route(g)
	n := g.n
	if len(g.order) == 0 {
		fmt.eprintfln("no land: the %s island's history wore it away below the sea", region.kind)
		os.exit(1)
	}

	// How long a step cut at the coast takes to climb to the head of the farthest stream
	// (landforms.md, D3): against it, the length of the last phase says how finished the land is.
	climb := make([]f32, n*n, context.temp_allocator)
	response: f32
	for ci in g.order {
		c := int(ci)
		if r := g.next[c]; r >= 0 do climb[c] = climb[r] + span(g, c, int(r))/(ERODE*g.ec[c].soft*wear(g, c, g.z[c]).erodes*math.sqrt(g.area[c]))
		if g.area[c] >= CHANNEL_AREA do response = max(response, climb[c])
	}
	last: f32   // years on the finest cells
	for p in history do if p.cell == history[len(history) - 1].cell do last += p.steps*p.years

	// Stage 1 free: coast/bay scratch no longer needed after the erosion loop.
	delete(g.open); sparse_free(g.reached)
	sparse_free(g.dirty_stamp); sparse_free(g.max_col_z); sparse_free(g.shore_stamp)
	delete(g.land_tbl.data); delete(g.bed); delete(g.shallow_lo); delete(g.shallow_hi)
	g.open, g.reached, g.dirty_stamp, g.max_col_z, g.shore_stamp = nil, nil, nil, nil, nil
	g.land_tbl, g.bed, g.shallow_lo, g.shallow_hi = {}, nil, nil, nil
	free_all(context.temp_allocator)

	land.n, land.grid, land.z[0] = n, g, g.z
	land_cell_idx_build(g)
	land_alloc_block(g)
	land_finish_pre_slide(g)   // what the slide's place is found by
	slid := slide_make(g)
	// If reporting stats on a crater island, measure the unfilled hollow while route() scratch is still alive.
	sinks_hollow: f32 = -1
	if !quiet {
		has_sinks := false
		for v in region.vents do has_sinks ||= v.fallen
		if has_sinks {
			fill_s, next_s, area_s, order_s := slice.clone(g.fill, context.temp_allocator), slice.clone(g.next, context.temp_allocator), slice.clone(g.area, context.temp_allocator), slice.clone(g.order[:], context.temp_allocator)
			for &v in region.vents do v.fallen = false
			route(g)
			sinks_hollow = 0
			for c in g.order do sinks_hollow = max(sinks_hollow, g.fill[c] - g.z[c])
			for &v in region.vents do v.fallen = v.crater > 0
			copy(g.fill, fill_s); copy(g.next, next_s); copy(g.area, area_s); copy(g.order[:], order_s)
		}
	}
	// Preserve compact land-indexed copy of ec.face for rivers_trace/falls_make before unmapping erode_block.
	g.face_land = make([]f32, len(g.order) + 1)
	#no_bounds_check for ci in g.order do g.face_land[land_idx(int(ci))] = g.ec[ci].face
	// Stage 2 free: all remaining erosion/routing scratch + erode_block BEFORE land_finish allocates Land + hydro!
	sparse_free(g.bheap)
	sparse_free(g.erode_block)
	delete(g.sinks); delete(g.basin); delete(g.erode_law); delete(g.creep_law); delete(g.roof_bits); delete(g.shore_buf)
	for &gb in g.group_bufs { delete(gb); gb = nil }
	delete(g.shore_seeds)
	g.shore_seeds = nil
	g.shore_seeds_valid = false
	g.steps, g.ec, g.bheap, g.bheap_cap = nil, nil, nil, 0
	g.erode_block, g.seen = nil, nil
	g.sinks, g.basin, g.erode_law, g.creep_law, g.roof_bits, g.shore_buf = nil, nil, nil, nil, nil, nil
	g.groups_ready, g.shore_valid, g.fill_valid = false, false, false
	// Shrink g.order to its exact land count (saves ~80% of capacity).
	if cap(g.order) > len(g.order) {
		exact := make([dynamic]i32, len(g.order), len(g.order))
		copy(exact[:], g.order[:])
		delete(g.order)
		g.order = exact
	}
	free_all(context.temp_allocator)

	highest := land_finish(g, slid)
	if rocks.full do pebbles_make(g)
	fmt.printfln("land formed in %.2f s: %d land cells, highest point %.0f m", time.duration_seconds(time.since(started)), len(g.order), highest)
	if response > 0 do fmt.printfln("a step cut at the coast climbs to the farthest stream head in %.0f kyr; the land has had %.0f kyr on its finest cells, %.2f of that", response/1000, last/1000, last/response)
	else do fmt.printfln("no stream reaches the sea, so nothing cut at the coast climbs inland; the land has had %.0f kyr on its finest cells", last/1000)
	land_stats(g, sinks_hollow)
	delete(g.land_lo); delete(g.land_hi)
	g.land_lo, g.land_hi = nil, nil
	g.spans_valid = false
	free_all(context.temp_allocator)
}

land_finish_pre_slide :: proc(g: ^Grid) {
	n := g.n
	if land.block == nil do land_alloc_block(g)
	y0, y1 := 1, n - 2
	if g.spans_valid && g.ly0 <= g.ly1 {
		y0, y1 = max(g.ly0, 1), min(g.ly1, n - 2)
	}
	Pre_Slope_Ctx :: struct { g: ^Grid, y0: int }
	if y0 <= y1 {
		psctx := Pre_Slope_Ctx{g, y0}
		cnt := y1 - y0 + 1
		shared(cnt, max(cnt/16, 8), &psctx, proc(pc: ^Pre_Slope_Ctx, lo, hi: int) {
			g := pc.g
			n, two_d := g.n, 2*g.d
			z := raw_data(g.z)
			slope := raw_data(land.slope)
			td_v := LF8(two_d)
			zero_v := LF8(0)
			#no_bounds_check for yi in lo..<hi {
				y := pc.y0 + yi
				row := y*n
				x := 1
				for x + 8 <= n - 1 {
					c := row + x
					dx := intrinsics.unaligned_load((^LF8)(&z[c + 1])) - intrinsics.unaligned_load((^LF8)(&z[c - 1]))
					dz := intrinsics.unaligned_load((^LF8)(&z[c + n])) - intrinsics.unaligned_load((^LF8)(&z[c - n]))
					d2 := dx*dx + dz*dz
					if simd.reduce_or(simd.lanes_ne(d2, zero_v)) != 0 {
						intrinsics.unaligned_store((^LF8)(&slope[c]), simd.sqrt(d2)/td_v)
					}
					x += 8
				}
				for ; x < n - 1; x += 1 {
					c := row + x
					dx, dz := z[c + 1] - z[c - 1], z[c + n] - z[c - n]
					if dx != 0 || dz != 0 do slope[c] = math.sqrt(dx*dx + dz*dz)/two_d
				}
			}
		})
	}
	land_drained(g, false, false)
}

// What the generator reads off the formed land: coarser grids, slope, wetness, livable ground
// and the local fields.
land_finish :: proc(g: ^Grid, slid := true) -> (highest: f32) {
	n := g.n
	if land.block == nil do land_alloc_block(g)
	for level in 1..<len(land.z) {
		m := n >> uint(level)
		fine := land.z[level - 1]
		delete(land.z[level])
		land.z[level] = make([]f32, m*m)
		if level == 1 {
			Mip :: struct { fine, coarse: []f32, m: int }
			mip := Mip{fine, land.z[level], m}
			shared(m, max(rows(m), 8), &mip, proc(mip: ^Mip, lo, hi: int) {
				m, fm := mip.m, mip.m*2
				f, dst := raw_data(mip.fine), raw_data(mip.coarse)
				#no_bounds_check for y in lo..<hi {
					k0 := (y*2)*fm
					drow := y*m
					for x in 0..<m {
						k := k0 + x*2
						dst[drow + x] = (f[k] + f[k + 1] + f[k + fm] + f[k + fm + 1])/4
					}
				}
			})
		} else {
			fm := m*2
			f, dst := raw_data(fine), raw_data(land.z[level])
			#no_bounds_check for y in 0..<m {
				k0 := (y*2)*fm
				drow := y*m
				for x in 0..<m {
					k := k0 + x*2
					dst[drow + x] = (f[k] + f[k + 1] + f[k + fm] + f[k + fm + 1])/4
				}
			}
		}
	}
	delete(land.live)
	row_max := make([]f32, n, context.temp_allocator)
	Finish_Ctx :: struct { g: ^Grid, row_max: []f32, slid: bool }
	fctx := Finish_Ctx{g = g, row_max = row_max, slid = slid}
	shared(n, rows(n), &fctx, proc(fc: ^Finish_Ctx, lo, hi: int) {
		g := fc.g
		n, two_d := g.n, 2*g.d
		z := raw_data(g.z)
		sea := raw_data(g.sea)
		area := raw_data(g.area)
		slope := raw_data(land.slope)
		wet := raw_data(land.wet)
		td_v := LF8(two_d)
		zero_v := LF8(0)
		slid := fc.slid
		ly0, ly1 := (g.ly0 if g.spans_valid else 1), (g.ly1 if g.spans_valid else n - 2)
		skip_land_slope := !slid && g.spans_valid && g.ly0 <= g.ly1
		eight_p :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
		#no_bounds_check for y in max(lo, 1)..<min(hi, n - 1) {
			row := y*n
			rmax_v := LF8(0)
			in_land_y := y >= ly0 && y <= ly1
			if skip_land_slope && in_land_y {
				x := 1
				for x + 8 <= n - 1 {
					c := row + x
					zv := intrinsics.unaligned_load((^LF8)(&z[c]))
					rmax_v = simd.max(rmax_v, zv)
					if eight_p(sea, c) != 0x0101010101010101 {
						for j in 0..<8 do if !sea[c + j] do wet[c + j] = clamp((math.log10(area[c + j]) - 2.6)/2.4, 0, 1)
					}
					x += 8
				}
				rmax := simd.reduce_max(rmax_v)
				for ; x < n - 1; x += 1 {
					c := row + x
					if !sea[c] do wet[c] = clamp((math.log10(area[c]) - 2.6)/2.4, 0, 1)
					rmax = max(rmax, z[c])
				}
				fc.row_max[y] = rmax
				continue
			}
			force_write := slid && in_land_y
			x := 1
			for x + 8 <= n - 1 {
				c := row + x
				dx := intrinsics.unaligned_load((^LF8)(&z[c + 1])) - intrinsics.unaligned_load((^LF8)(&z[c - 1]))
				dz := intrinsics.unaligned_load((^LF8)(&z[c + n])) - intrinsics.unaligned_load((^LF8)(&z[c - n]))
				d2 := dx*dx + dz*dz
				if force_write || simd.reduce_or(simd.lanes_ne(d2, zero_v)) != 0 {
					intrinsics.unaligned_store((^LF8)(&slope[c]), simd.sqrt(d2)/td_v)
				}
				zv := intrinsics.unaligned_load((^LF8)(&z[c]))
				rmax_v = simd.max(rmax_v, zv)
				if eight_p(sea, c) != 0x0101010101010101 {
					for j in 0..<8 do if !sea[c + j] do wet[c + j] = clamp((math.log10(area[c + j]) - 2.6)/2.4, 0, 1)
				}
				x += 8
			}
			rmax := simd.reduce_max(rmax_v)
			for ; x < n - 1; x += 1 {
				c := row + x
				dx, dz := z[c + 1] - z[c - 1], z[c + n] - z[c - n]
				if force_write || dx != 0 || dz != 0 do slope[c] = math.sqrt(dx*dx + dz*dz)/two_d
				// Wetness follows the land draining to a place: none on a ridge, full in a valley floor.
				if !sea[c] do wet[c] = clamp((math.log10(area[c]) - 2.6)/2.4, 0, 1)
				rmax = max(rmax, z[c])
			}
			fc.row_max[y] = rmax
		}
	})
	for y in 1..<n - 1 do highest = max(highest, row_max[y])
	// Spread wetness out from the channels into the ground beside them.
	// Wetness starts 0 at sea, so 3 rounds of 4-neighbour diffusion stay strictly inside land bbox + 3.
	// Use compact bbox scratch buffers (L2-hot, zero mmap/munmap) and write pass 2 straight back into land.wet.
	dy0, dy1, dx0, dx1 := 1, n - 2, 1, n - 2
	if g.spans_valid && g.ly0 <= g.ly1 {
		dy0, dy1 = max(g.ly0 - 3, 1), min(g.ly1 + 3, n - 2)
		dx0, dx1 = max(g.lx0 - 3, 1), min(g.lx1 + 3, n - 2)
	}
	if dy0 <= dy1 && dx0 <= dx1 {
		bw := (dx1 - dx0 + 1) + 2
		bh := (dy1 - dy0 + 1) + 2
		tmp1 := make([]f32, bw*bh)
		tmp2 := make([]f32, bw*bh)
		defer { delete(tmp1); delete(tmp2) }
		cnt := dy1 - dy0 + 1
		part := max(cnt/16, 8)
		Diff_In :: struct { src, dst: []f32, n, bw, y0, x0, x1: int }
		d0 := Diff_In{land.wet, tmp1, n, bw, dy0, dx0, dx1}
		shared(cnt, part, &d0, proc(df: ^Diff_In, lo, hi: int) {
			n, bw, x0, x1 := df.n, df.bw, df.x0, df.x1
			src, dst := raw_data(df.src), raw_data(df.dst)
			two, six := LF8(2), LF8(6)
			#no_bounds_check for yi in lo..<hi {
				srow := (df.y0 + yi)*n
				drow := (yi + 1)*bw + 1
				x := x0
				for x + 8 <= x1 + 1 {
					c := srow + x
					s := intrinsics.unaligned_load((^LF8)(&src[c]))*two +
						intrinsics.unaligned_load((^LF8)(&src[c - 1])) +
						intrinsics.unaligned_load((^LF8)(&src[c + 1])) +
						intrinsics.unaligned_load((^LF8)(&src[c - n])) +
						intrinsics.unaligned_load((^LF8)(&src[c + n]))
					intrinsics.unaligned_store((^LF8)(&dst[drow + (x - x0)]), s/six)
					x += 8
				}
				for ; x <= x1; x += 1 {
					c := srow + x
					dst[drow + (x - x0)] = (src[c]*2 + src[c - 1] + src[c + 1] + src[c - n] + src[c + n])/6
				}
			}
		})
		d1 := Diff_In{tmp1, tmp2, bw, bw, 1, 1, bw - 2}
		shared(cnt, part, &d1, proc(df: ^Diff_In, lo, hi: int) {
			bw, x1 := df.bw, df.x1
			src, dst := raw_data(df.src), raw_data(df.dst)
			two, six := LF8(2), LF8(6)
			#no_bounds_check for yi in lo..<hi {
				row := (yi + 1)*bw
				x := 1
				for x + 8 <= x1 + 1 {
					c := row + x
					s := intrinsics.unaligned_load((^LF8)(&src[c]))*two +
						intrinsics.unaligned_load((^LF8)(&src[c - 1])) +
						intrinsics.unaligned_load((^LF8)(&src[c + 1])) +
						intrinsics.unaligned_load((^LF8)(&src[c - bw])) +
						intrinsics.unaligned_load((^LF8)(&src[c + bw]))
					intrinsics.unaligned_store((^LF8)(&dst[c]), s/six)
					x += 8
				}
				for ; x <= x1; x += 1 {
					c := row + x
					dst[c] = (src[c]*2 + src[c - 1] + src[c + 1] + src[c - bw] + src[c + bw])/6
				}
			}
		})
		d2 := Diff_In{tmp2, land.wet, n, bw, dy0, dx0, dx1}
		shared(cnt, part, &d2, proc(df: ^Diff_In, lo, hi: int) {
			n, bw, x0, x1 := df.n, df.bw, df.x0, df.x1
			src, dst := raw_data(df.src), raw_data(df.dst)
			two, six, zero_v := LF8(2), LF8(6), LF8(0)
			#no_bounds_check for yi in lo..<hi {
				srow := (yi + 1)*bw + 1
				drow := (df.y0 + yi)*n
				x := x0
				for x + 8 <= x1 + 1 {
					k := srow + (x - x0)
					s := intrinsics.unaligned_load((^LF8)(&src[k]))*two +
						intrinsics.unaligned_load((^LF8)(&src[k - 1])) +
						intrinsics.unaligned_load((^LF8)(&src[k + 1])) +
						intrinsics.unaligned_load((^LF8)(&src[k - bw])) +
						intrinsics.unaligned_load((^LF8)(&src[k + bw]))
					if simd.reduce_or(simd.lanes_ne(s, zero_v)) != 0 {
						intrinsics.unaligned_store((^LF8)(&dst[drow + x]), s/six)
					}
					x += 8
				}
				for ; x <= x1; x += 1 {
					k := srow + (x - x0)
					if s := src[k]*2 + src[k - 1] + src[k + 1] + src[k - bw] + src[k + bw]; s != 0 do dst[drow + x] = s/6
				}
			}
		})
	}
	live := make([]bool, n*n, context.temp_allocator)
	#no_bounds_check for ci in g.order {
		c := int(ci)
		live[c] = land.lake[c] == 0 && g.z[c] >= 2 && land.slope[c] <= LIVABLE
	}
	group, sizes := patches(n, live, 1)
	land.live = make([]u64, (n*n + 63) >> 6)
	thresh := f32(10_000)/(g.d*g.d)
	#no_bounds_check for ci in g.order {
		c := int(ci)
		if group[c] >= 0 && f32(sizes[group[c]]) >= thresh do land.live[c >> 6] |= u64(1) << uint(c & 63)
	}
	free_all(context.temp_allocator)
	land_local(g, slid)
	return
}

// What each place on the land gives what grows there (foundations/climate.md, "Region rung"):
// the way it faces, whether it stands in a hollow or on a hump, how far the sea is, the sun it
// gets in a year, the wind and salt it takes, and how high it stands over its stream.
HUMP :: 6   // cells either side of the square a cell's height is set against, 208 m across
land_local :: proc(g: ^Grid, slid := true) {
	n := g.n
	dm := fast_div_make(n)
	delete(land.sun); delete(land.swell)
	land.sun, land.swell = make([]f32, len(g.order) + 1), make([]f32, len(g.order) + 1)

	// Distance to the sea, nearest first: each cell takes the sea cell nearest a neighbour
	// already reached, which is near enough the true nearest that no contour shows the grid.
	// On continental tiles, initialize from the Macro continent's true coastal distance (never 1e9)
	// and let Dijkstra refine locally from actual 16 m sea cells.
	from := make([]i32, n*n, context.temp_allocator)   // the sea cell nearest each cell
	heap_clear(&g.heap)
	{
		sea := raw_data(g.sea)
		inland := raw_data(land.inland)
		from_raw := raw_data(from)
		best_d2 := make([]i32, n*n, context.temp_allocator)
		d2_raw := raw_data(best_d2)
		eight :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
		sy0, sy1, sx0, sx1 := 0, n - 1, 0, n - 1
		if g.spans_valid && g.ly0 <= g.ly1 {
			sy0, sy1 = max(g.ly0 - 1, 0), min(g.ly1 + 1, n - 1)
			sx0, sx1 = max(g.lx0 - 1, 0), min(g.lx1 + 1, n - 1)
		}
		#no_bounds_check for y in sy0..=sy1 {
			row := y*n
			for x := sx0; x <= sx1; {
				c := row + x
				if y > 0 && y < n - 1 && x > 0 && x + 8 <= sx1 + 1 && x + 9 <= n {
					cur := eight(sea, c)
					if cur == 0 {
						for k in 0..<8 do d2_raw[c + k] = max(i32)
						x += 8
						continue
					}
					if cur == 0x0101010101010101 {
						all_sea := eight(sea, c - n - 1) & eight(sea, c - n) & eight(sea, c - n + 1) &
							eight(sea, c - 1) & eight(sea, c + 1) &
							eight(sea, c + n - 1) & eight(sea, c + n) & eight(sea, c + n + 1)
						if all_sea == 0x0101010101010101 {
							x += 8
							continue
						}
						shore_sea := cur & ~all_sea
						for ; shore_sea != 0; shore_sea &= shore_sea - 1 {
							bx := int(intrinsics.count_trailing_zeros(shore_sea)) >> 3
							sc := c + bx
							from_raw[sc] = i32((y << 16) | (x + bx))
							heap_push(&g.heap, {0, i32(sc)})
						}
						x += 8
						continue
					}
				}
				if !sea[c] {
					d2_raw[c] = max(i32)
				} else {
					for o in OFFSETS {
						nx, ny := x + o.x, y + o.y
						if nx >= 0 && ny >= 0 && nx < n && ny < n && !sea[ny*n + nx] {
							from_raw[c] = i32((y << 16) | x)
							heap_push(&g.heap, {0, i32(c)})
							break
						}
					}
				}
				x += 1
			}
		}
		d_cell := g.d
		offsets := OFFSETS
		ahead := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
		#no_bounds_check for g.heap.n > 0 {
			top := heap_pop(&g.heap)
			c := int(top.c)
			if i32(transmute(u32)top.h) > d2_raw[c] do continue   // reached nearer since
			cx, cy := fast_divmod(c, dm)
			s := from_raw[c]
			sx, sy := int(s & 0xFFFF), int(s >> 16)
			if cx > 0 && cy > 0 && cx < n - 1 && cy < n - 1 {
				for o, k in offsets {
					nb := c + ahead[k]
					if sea[nb] do continue
					dx, dy := (cx + o.x) - sx, (cy + o.y) - sy
					d2 := i32(dx*dx + dy*dy)
					if d2 >= d2_raw[nb] do continue
					d2_raw[nb], from_raw[nb] = d2, s
					heap_push(&g.heap, {transmute(f32)u32(d2), i32(nb)})
				}
			} else {
				for o in offsets {
					x, y := cx + o.x, cy + o.y
					if x < 0 || y < 0 || x >= n || y >= n do continue
					nb := y*n + x
					if sea[nb] do continue
					dx, dy := x - sx, y - sy
					d2 := i32(dx*dx + dy*dy)
					if d2 >= d2_raw[nb] do continue
					d2_raw[nb], from_raw[nb] = d2, s
					heap_push(&g.heap, {transmute(f32)u32(d2), i32(nb)})
				}
			}
		}
		#no_bounds_check for ci in g.order {
			c := int(ci)
			cx, cy := fast_divmod(c, dm)
			s := from_raw[c]
			sx, sy := int(s & 0xFFFF), int(s >> 16)
			inland[c] = d_cell*math.hypot(f32(cx - sx), f32(cy - sy))
		}
	}
	free_all(context.temp_allocator)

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

	// Height summed over the active land bounding box, the sea as its surface (0 outside land bbox).
	sum_x0, sum_y0, sum_x1, sum_y1 := 0, 0, n - 1, n - 1
	if g.spans_valid && g.ly0 <= g.ly1 {
		sum_x0, sum_y0, sum_x1, sum_y1 = g.lx0, g.ly0, g.lx1, g.ly1
	}
	sum_bw := max(sum_x1 - sum_x0 + 1, 0)
	sum_bh := max(sum_y1 - sum_y0 + 1, 0)
	sum_w := sum_bw + 1
	sums := make([]f64, (sum_bh + 1)*sum_w, context.temp_allocator)
	if sum_bw > 0 && sum_bh > 0 {
		z_raw := raw_data(g.z)
		s_raw := raw_data(sums)
		#no_bounds_check for ry in 0..<sum_bh {
			row: f64
			zrow := z_raw[(sum_y0 + ry)*n + sum_x0:]
			prev := s_raw[ry*sum_w:]
			curr := s_raw[(ry + 1)*sum_w:]
			for rx in 0..<sum_bw {
				row += f64(max(zrow[rx], 0))
				curr[rx + 1] = prev[rx + 1] + row
			}
		}
	}
	lt: Land_Table
	land_table_build(g, &lt, context.temp_allocator)
	// The wind blows from the swell's bearing, which it raised.
	Exp_Step :: struct { d, wx, wy, exp_d: f32, dx, dy, off: int }
	exp_near := make([dynamic]Exp_Step, 0, 24, context.temp_allocator)
	exp_far := make([dynamic]Exp_Step, 0, 96, context.temp_allocator)
	bearing := math.to_radians(f32(region.shape.swell))
	wind_v := [2]f32{math.sin(bearing), -math.cos(bearing)}   // toward where it comes from
	exp_step_safe :: #force_inline proc(w: f32) -> (d_int: int, ok: bool) {
		v := f32(0.5) + w
		fl := math.floor(v)
		fr := v - fl
		return int(fl), fr > 0.002 && fr < 0.998
	}
	near_int_ok, far_int_ok := true, true
	near_min_dx, near_max_dx, near_min_dy, near_max_dy := 0, 0, 0, 0
	far_min_dx, far_max_dx, far_min_dy, far_max_dy := 0, 0, 0, 0
	for d := g.d; d < 3000; d += g.d if d < 300 else 2*g.d {
		wx, wy := wind_v.x*(d/g.d), wind_v.y*(d/g.d)
		dx, okx := exp_step_safe(wx)
		dy, oky := exp_step_safe(wy)
		st := Exp_Step{d = d, wx = wx, wy = wy, exp_d = math.exp(-d/1000), dx = dx, dy = dy, off = dy*n + dx}
		if d <= 300 {
			near_int_ok &&= okx && oky
			near_min_dx, near_max_dx = min(near_min_dx, dx), max(near_max_dx, dx)
			near_min_dy, near_max_dy = min(near_min_dy, dy), max(near_max_dy, dy)
			append(&exp_near, st)
		} else {
			far_int_ok &&= okx && oky
			far_min_dx, far_max_dx = min(far_min_dx, dx), max(far_max_dx, dx)
			far_min_dy, far_max_dy = min(far_min_dy, dy), max(far_max_dy, dy)
			append(&exp_far, st)
		}
	}
	Local :: struct {
		g: ^Grid, dm: Fast_Div, sky: [][3]f32, flat: f32,
		sums: []f64, sum_x0, sum_y0, sum_x1, sum_y1, sum_w: int,
		lt: ^Land_Table, fetch: int, wind: [2]f32, ahead: [2]int, near_steps, far_steps: []Exp_Step,
		near_int_ok, far_int_ok: bool,
		near_min_dx, near_max_dx, near_min_dy, near_max_dy: int,
		far_min_dx, far_max_dx, far_min_dy, far_max_dy: int,
	}
	l := Local{
		g = g, dm = dm, sky = sky[:], flat = flat,
		sums = sums, sum_x0 = sum_x0, sum_y0 = sum_y0, sum_x1 = sum_x1, sum_y1 = sum_y1, sum_w = sum_w,
		lt = &lt, fetch = max(int(FETCH/g.d), 2), wind = wind_v, near_steps = exp_near[:], far_steps = exp_far[:],
		near_int_ok = near_int_ok, far_int_ok = far_int_ok,
		near_min_dx = near_min_dx, near_max_dx = near_max_dx, near_min_dy = near_min_dy, near_max_dy = near_max_dy,
		far_min_dx = far_min_dx, far_max_dx = far_max_dx, far_min_dy = far_min_dy, far_max_dy = far_max_dy,
	}
	l.ahead = {int(math.round(l.wind.x*f32(l.fetch))), int(math.round(l.wind.y*f32(l.fetch)))}
	// How high the wind has been lifted when it reaches each place, sea or land: the highest ground
	// it crossed in the last 400 m, less a metre for each four it has run on since, sinking and
	// drying in the lee. Cloud caps the ground where this passes the cloud base (`cloud_top`).
	Lift_Step :: struct { wx, wy, drop: f32, off: int }
	lift_steps := make([dynamic]Lift_Step, 0, 32, context.temp_allocator)
	lift_int_ok := true
	lift_min_dx, lift_max_dx, lift_min_dy, lift_max_dy := 0, 0, 0, 0
	for d := f32(0); d <= 400; d += g.d {
		step := d/g.d
		wx, wy := wind_v.x*step, wind_v.y*step
		dx, okx := exp_step_safe(wx)
		dy, oky := exp_step_safe(wy)
		lift_int_ok &&= okx && oky
		lift_min_dx, lift_max_dx = min(lift_min_dx, dx), max(lift_max_dx, dx)
		lift_min_dy, lift_max_dy = min(lift_min_dy, dy), max(lift_max_dy, dy)
		append(&lift_steps, Lift_Step{wx, wy, d/4, dy*n + dx})
	}
	n_steps := int(400/g.d)
	dx_max := int(math.ceil(abs(wind_v.x*f32(n_steps)))) + 1
	dy_max := int(math.ceil(abs(wind_v.y*f32(n_steps)))) + 1
	min_dx := -dx_max if wind_v.x < 0 else 0
	max_dx := dx_max if wind_v.x > 0 else 0
	min_dy := -dy_max if wind_v.y < 0 else 0
	max_dy := dy_max if wind_v.y > 0 else 0
	// Only cells whose upwind box [x+min_dx..x+max_dx] x [y+min_dy..y+max_dy] can intersect the land bbox
	// can ever have lifted > 0 (since all sea cells have z <= 0 and lifted starts at 0).
	ly_start, ly_end := 0, n - 1
	lx_start, lx_end := 0, n - 1
	if lt.w > 0 {
		ly_start = clamp(lt.y0 - max_dy, 0, n - 1)
		ly_end   = clamp(lt.y1 - min_dy, 0, n - 1)
		lx_start = clamp(lt.x0 - max_dx, 0, n - 1)
		lx_end   = clamp(lt.x1 - min_dx, 0, n - 1)
	}
	Lift_Ctx :: struct {
		g: ^Grid, lt: ^Land_Table, steps: []Lift_Step, y0, x0, x1, min_dx, max_dx, min_dy, max_dy: int,
		int_ok: bool, s_min_dx, s_max_dx, s_min_dy, s_max_dy: int,
	}
	lctx := Lift_Ctx{
		g = g, lt = &lt, steps = lift_steps[:], y0 = ly_start, x0 = lx_start, x1 = lx_end,
		min_dx = min_dx, max_dx = max_dx, min_dy = min_dy, max_dy = max_dy,
		int_ok = lift_int_ok, s_min_dx = lift_min_dx, s_max_dx = lift_max_dx, s_min_dy = lift_min_dy, s_max_dy = lift_max_dy,
	}
	if lt.w > 0 && ly_start <= ly_end && lx_start <= lx_end do shared(ly_end - ly_start + 1, max((ly_end - ly_start + 1)/16, 8), &lctx, proc(lc: ^Lift_Ctx, lo, hi: int) {
		g, n := lc.g, lc.g.n
		lt := lc.lt
		ltd := raw_data(lt.data)
		ltw := lt.w
		z := raw_data(g.z)
		lifted := raw_data(land.lifted)
		steps := lc.steps
		int_ok := lc.int_ok
		in_x0, in_x1 := -lc.s_min_dx, n - 1 - lc.s_max_dx
		#no_bounds_check for yi in lo..<hi {
			y := lc.y0 + yi
			row := y*n
			fy := f32(y) + 0.5
			by0 := clamp(y + lc.min_dy, 0, n)
			by1 := clamp(y + lc.max_dy + 1, 0, n)
			qy0, qy1 := max(by0, lt.y0), min(by1, lt.y1 + 1)
			if qy0 >= qy1 do continue
			r0, r1 := (qy0 - lt.y0)*ltw, (qy1 - lt.y0)*ltw
			y_in := int_ok && y + lc.s_min_dy >= 0 && y + lc.s_max_dy < n
			for x in lc.x0..=lc.x1 {
				bx0 := clamp(x + lc.min_dx, 0, n)
				bx1 := clamp(x + lc.max_dx + 1, 0, n)
				qx0, qx1 := max(bx0, lt.x0), min(bx1, lt.x1 + 1)
				if qx0 >= qx1 do continue
				rx0, rx1 := qx0 - lt.x0, qx1 - lt.x0
				if ltd[r1 + rx1] - ltd[r0 + rx1] - ltd[r1 + rx0] + ltd[r0 + rx0] == 0 do continue
				c := row + x
				best := lifted[c]
				if y_in && x >= in_x0 && x <= in_x1 {
					for st in steps do best = max(best, z[c + st.off] - st.drop)
				} else {
					fx := f32(x) + 0.5
					for st in steps {
						i, j := clamp(int(fx + st.wx), 0, n - 1), clamp(int(fy + st.wy), 0, n - 1)
						best = max(best, z[j*n + i] - st.drop)
					}
				}
				if best > 0 do lifted[c] = best
			}
		}
	})
	land_drained(g, true, !slid)
	shared(len(g.order), 2048, &l, proc(l: ^Local, lo, hi: int) {
		g, n, dm, lt, fetch, ahead := l.g, l.g.n, l.dm, l.lt, l.fetch, l.ahead
		two_d := 2*g.d
		z := raw_data(g.z)
		sea := raw_data(g.sea)
		weath := raw_data(g.weathered)
		sums_raw := raw_data(l.sums)
		sx0, sy0, sx1, sy1, sw := l.sum_x0, l.sum_y0, l.sum_x1, l.sum_y1, l.sum_w
		facing := raw_data(land.facing)
		sun := raw_data(land.sun)
		hump := raw_data(land.hump)
		exposed := raw_data(land.exposed)
		swell := raw_data(land.swell)
		soil := raw_data(land.soil)
		slope := raw_data(land.slope)
		wet := raw_data(land.wet)
		above := raw_data(land.above)
		slid := raw_data(land.slid)
		sky := l.sky
		flat := l.flat
		flat_v := LF8(flat)
		zero_v := LF8(0)
		near_steps, far_steps := l.near_steps, l.far_steps
		// Compute sun in batches of 8 cells simultaneously through the ~72-entry sky loop
		// (exact same sequential addition order per cell -> 100% bit-identical, 5-6x faster).
		idx := lo
		#no_bounds_check for idx + 8 <= hi {
			upx_a, upy_a, upz_a: [8]f32
			cs: [8]int
			for j in 0..<8 {
				c := int(g.order[idx + j])
				cs[j] = c
				dx, dz := (z[c + 1] - z[c - 1])/two_d, (z[c + n] - z[c - n])/two_d
				facing[c] = math.mod(math.to_degrees(math.atan2(-dx, dz)) + 360, 360)
				inv_len := math.sqrt(dx*dx + dz*dz + 1)
				upx_a[j], upy_a[j], upz_a[j] = -dx/inv_len, 1/inv_len, -dz/inv_len
			}
			upx := simd.from_array(upx_a)
			upy := simd.from_array(upy_a)
			upz := simd.from_array(upz_a)
			sun_v := LF8(0)
			for s in sky {
				sun_v = sun_v + simd.max(upx*LF8(s.x) + upy*LF8(s.y) + upz*LF8(s.z), zero_v)/flat_v
			}
			sun_a := simd.to_array(sun_v)
			for j in 0..<8 {
				c := cs[j]
				x, y := fast_divmod(c, dm)
				ci_idx := land_idx_xy(x, y)
				sun[ci_idx] = sun_a[j]
				x0, y0, x1, y1 := max(x - HUMP, 0), max(y - HUMP, 0), min(x + HUMP + 1, n), min(y + HUMP + 1, n)
				qx0, qy0, qx1, qy1 := max(x0, sx0), max(y0, sy0), min(x1, sx1 + 1), min(y1, sy1 + 1)
				zsum: f64 = 0
				if qx0 < qx1 && qy0 < qy1 {
					rx0, rx1, ry0, ry1 := qx0 - sx0, qx1 - sx0, qy0 - sy0, qy1 - sy0
					zsum = sums_raw[ry1*sw + rx1] - sums_raw[ry0*sw + rx1] - sums_raw[ry1*sw + rx0] + sums_raw[ry0*sw + rx0]
				}
				hump_c := z[c] - f32(zsum/f64((x1 - x0)*(y1 - y0)))
				hump[c] = hump_c
				rise, salt, hit := f32(-1), f32(0), false
				zc := z[c]
				if l.near_int_ok && x + l.near_min_dx >= 0 && x + l.near_max_dx < n && y + l.near_min_dy >= 0 && y + l.near_max_dy < n {
					for st in near_steps {
						k := c + st.off
						rise = max(rise, (max(z[k], 0) - zc)/st.d)
						if sea[k] && !hit do salt, hit = share_lt(lt, n, x + st.dx + ahead.x, y + st.dy + ahead.y, fetch)*st.exp_d, true
					}
				} else {
					fx, fy := f32(x) + 0.5, f32(y) + 0.5
					for st in near_steps {
						i, j := clamp(int(fx + st.wx), 0, n - 1), clamp(int(fy + st.wy), 0, n - 1)
						k := j*n + i
						rise = max(rise, (max(z[k], 0) - zc)/st.d)
						if sea[k] && !hit do salt, hit = share_lt(lt, n, i + ahead.x, j + ahead.y, fetch)*st.exp_d, true
					}
				}
				if !hit {
					if l.far_int_ok && x + l.far_min_dx >= 0 && x + l.far_max_dx < n && y + l.far_min_dy >= 0 && y + l.far_max_dy < n {
						for st in far_steps {
							if sea[c + st.off] {
								salt = share_lt(lt, n, x + st.dx + ahead.x, y + st.dy + ahead.y, fetch)*st.exp_d
								break
							}
						}
					} else {
						fx, fy := f32(x) + 0.5, f32(y) + 0.5
						for st in far_steps {
							i, j := clamp(int(fx + st.wx), 0, n - 1), clamp(int(fy + st.wy), 0, n - 1)
							if sea[j*n + i] {
								salt = share_lt(lt, n, i + ahead.x, j + ahead.y, fetch)*st.exp_d
								break
							}
						}
					}
				}
				exposed[c] = 1 - (1 - clamp(0.5 - 2*rise + hump_c/40, 0, 1))*(1 - salt)
				if beside_sea(g.sea, c, n) do swell[ci_idx] = exposure_lt(lt, n, x, y, fetch, ahead)
				steep := min(slope[c]/SOIL_HOLDS, 1)
				weak := 1.3 - 0.6*MATERIALS[rock_in(zc - 0.5, grid_under(g, c), ROCK_SIM)].strength
				residual := (clamp(1 - hump_c/12, 0.3, 2.5) + 1.5*wet[c])*(1 - 0.7*steep*steep)*weak*(0.55 + 0.45*weath[c])
				soil_c := min(residual + 2*max(1 - above[c]/4, 0), 4)
				if s := slid[c]; abs(s) > 0.5 do soil_c = min(soil_c, (0.3 if s > 0 else 0) + SOIL_GROWS*region.features[landslide.feature].age)
				soil[c] = soil_c
			}
			idx += 8
		}
		#no_bounds_check for ; idx < hi; idx += 1 {
			c := int(g.order[idx])
			x, y := fast_divmod(c, dm)
			ci_idx := land_idx_xy(x, y)
			dx, dz := (z[c + 1] - z[c - 1])/two_d, (z[c + n] - z[c - n])/two_d
			facing[c] = math.mod(math.to_degrees(math.atan2(-dx, dz)) + 360, 360)
			up := [3]f32{-dx, 1, -dz}/math.sqrt(dx*dx + dz*dz + 1)
			sun_c: f32
			for s in sky do sun_c += max(up.x*s.x + up.y*s.y + up.z*s.z, 0)/flat
			sun[ci_idx] = sun_c
			x0, y0, x1, y1 := max(x - HUMP, 0), max(y - HUMP, 0), min(x + HUMP + 1, n), min(y + HUMP + 1, n)
			qx0, qy0, qx1, qy1 := max(x0, sx0), max(y0, sy0), min(x1, sx1 + 1), min(y1, sy1 + 1)
			zsum: f64 = 0
			if qx0 < qx1 && qy0 < qy1 {
				rx0, rx1, ry0, ry1 := qx0 - sx0, qx1 - sx0, qy0 - sy0, qy1 - sy0
				zsum = sums_raw[ry1*sw + rx1] - sums_raw[ry0*sw + rx1] - sums_raw[ry1*sw + rx0] + sums_raw[ry0*sw + rx0]
			}
			hump_c := z[c] - f32(zsum/f64((x1 - x0)*(y1 - y0)))
			hump[c] = hump_c
			rise, salt, hit := f32(-1), f32(0), false
			fx, fy := f32(x) + 0.5, f32(y) + 0.5
			zc := z[c]
			for st in near_steps {
				i, j := clamp(int(fx + st.wx), 0, n - 1), clamp(int(fy + st.wy), 0, n - 1)
				k := j*n + i
				rise = max(rise, (max(z[k], 0) - zc)/st.d)
				if sea[k] && !hit do salt, hit = share_lt(lt, n, i + ahead.x, j + ahead.y, fetch)*st.exp_d, true
			}
			if !hit {
				for st in far_steps {
					i, j := clamp(int(fx + st.wx), 0, n - 1), clamp(int(fy + st.wy), 0, n - 1)
					if sea[j*n + i] {
						salt = share_lt(lt, n, i + ahead.x, j + ahead.y, fetch)*st.exp_d
						break
					}
				}
			}
			exposed[c] = 1 - (1 - clamp(0.5 - 2*rise + hump_c/40, 0, 1))*(1 - salt)
			if beside_sea(g.sea, c, n) do swell[ci_idx] = exposure_lt(lt, n, x, y, fetch, ahead)
			steep := min(slope[c]/SOIL_HOLDS, 1)
			weak := 1.3 - 0.6*MATERIALS[rock_in(zc - 0.5, grid_under(g, c), ROCK_SIM)].strength
			residual := (clamp(1 - hump_c/12, 0.3, 2.5) + 1.5*wet[c])*(1 - 0.7*steep*steep)*weak*(0.55 + 0.45*weath[c])
			soil_c := min(residual + 2*max(1 - above[c]/4, 0), 4)
			if s := slid[c]; abs(s) > 0.5 do soil_c = min(soil_c, (0.3 if s > 0 else 0) + SOIL_GROWS*region.features[landslide.feature].age)
			soil[c] = soil_c
		}
	})
	// The shore the waves work (step 15): each place within 48 m of it, on land or at sea, takes the
	// swell of the shore round it, the nearest the most; and each river's mouth gives the shore sand
	// for 320 m along it, as much as the square root of the km² it drains, up to 1.
	surf_w: [7][7]f32
	for j in -3..=3 do for i in -3..=3 do surf_w[j + 3][i + 3] = 1/(1 + math.hypot(f32(i), f32(j)))
	sf_y0, sf_y1, sf_x0, sf_x1 := 3, n - 4, 3, n - 4
	if lt.w > 0 {
		sf_y0, sf_y1 = max(lt.y0 - 3, 3), min(lt.y1 + 3, n - 4)
		sf_x0, sf_x1 = max(lt.x0 - 3, 3), min(lt.x1 + 3, n - 4)
	}
	Surf_Ctx :: struct { g: ^Grid, lt: ^Land_Table, weights: [7][7]f32, y0, x0, x1: int }
	sctx := Surf_Ctx{g = g, lt = &lt, weights = surf_w, y0 = sf_y0, x0 = sf_x0, x1 = sf_x1}
	if sf_y0 <= sf_y1 && sf_x0 <= sf_x1 do shared(sf_y1 - sf_y0 + 1, max((sf_y1 - sf_y0 + 1)/16, 8), &sctx, proc(sc: ^Surf_Ctx, lo, hi: int) {
		g, n := sc.g, sc.g.n
		lt := sc.lt
		ltd := raw_data(lt.data)
		ltw := lt.w
		sea := raw_data(g.sea)
		inland := raw_data(land.inland)
		swell := raw_data(land.swell)
		surf := raw_data(land.surf)
		#no_bounds_check for yi in lo..<hi {
			y := sc.y0 + yi
			row := y*n
			qy0, qy1 := max(y - 3, lt.y0), min(y + 4, lt.y1 + 1)
			r0, r1 := (qy0 - lt.y0)*ltw, (qy1 - lt.y0)*ltw
			for x in sc.x0..=sc.x1 {
				c := row + x
				if sea[c] {
					qx0, qx1 := max(x - 3, lt.x0), min(x + 4, lt.x1 + 1)
					if qx0 >= qx1 || qy0 >= qy1 do continue
					rx0, rx1 := qx0 - lt.x0, qx1 - lt.x0
					if ltd[r1 + rx1] - ltd[r0 + rx1] - ltd[r1 + rx0] + ltd[r0 + rx0] == 0 do continue
				} else if inland[c] > 48 {
					continue
				}
				sum, weight: f32
				cx0, cy0, cw, ch := land.cell_x0, land.cell_y0, land.cell_w, land.cell_h
				cidx := raw_data(land.cell_idx)
				for j in -3..=3 {
					ry := (y + j) - cy0
					if uint(ry) >= uint(ch) do continue
					idx_row := cidx[ry*cw:]
					wrow := sc.weights[j + 3]
					for i in -3..=3 {
						rx := (x + i) - cx0
						if uint(rx) >= uint(cw) do continue
						if s := swell[idx_row[rx]]; s > 0 {
							wt := wrow[i + 3]
							sum, weight = sum + wt*s, weight + wt
						}
					}
				}
				if weight > 0 do surf[c] = sum/weight
			}
		}
	})
	land_rain()
	land_flow(g)
	surf_raw := raw_data(land.surf)
	supply_raw := raw_data(land.supply)
	#no_bounds_check for ci in g.order do if g.next[ci] == -1 && g.area[ci] >= CHANNEL_AREA {
		x, y := fast_divmod(int(ci), dm)
		r := 20
		base := min(math.sqrt(g.area[ci]/1e6), 1)
		j0, j1 := max(y - r, 0), min(y + r, n - 1)
		i0, i1 := max(x - r, 0), min(x + r, n - 1)
		for j in j0..=j1 {
			krow := j*n
			for i in i0..=i1 {
				k := krow + i
				if surf_raw[k] > 0 do supply_raw[k] = max(supply_raw[k], base*(1 - math.hypot(f32(i - x), f32(j - y))/f32(r)))
			}
		}
	}
	free_all(context.temp_allocator)
}

// Where cold air pools: the height over the stream a cell drains to, or over the sea; the land the
// stream drains; and how deep the water lies in the ground, which is as deep where it runs off to a
// stream or the sea, and out of reach where it sinks into the rock or a crater's floor.
SANK :: 1e4
land_drained :: proc(g: ^Grid, want_table := true, keep_above_valley := false) #no_bounds_check {
	n := g.n
	if !keep_above_valley {
		if len(land.above) != n*n {
			sparse_free(land.above)
			land.above = sparse_make(f32, n*n)
		}
		if len(land.valley) != len(g.order) + 1 {
			delete(land.valley)
			land.valley = make([]f32, len(g.order) + 1)
		}
	}
	if want_table && len(land.table) != n*n {
		sparse_free(land.table)
		land.table = sparse_make(f32, n*n)
	}
	above := raw_data(land.above)
	valley := raw_data(land.valley)
	table := raw_data(land.table) if want_table else nil
	next := raw_data(g.next)
	area := raw_data(g.area)
	z := raw_data(g.z)
	sinks_rock := rocks.sinks
	if keep_above_valley {
		if !want_table do return
		for ci in g.order {
			c, r := int(ci), next[ci]
			table[c] = SANK if r == SINK || (r >= 0 && table[r] >= SANK) || (sinks_rock && wear(g, c, z[c] - 0.5).runs < 0.5) else above[c]
		}
		return
	}
	dm := fast_div_make(n)
	cx0, cy0, cw := land.cell_x0, land.cell_y0, land.cell_w
	cidx := raw_data(land.cell_idx)
	for ci in g.order {
		c, r := int(ci), next[ci]
		ab := f32(0) if area[c] >= CHANNEL_AREA || r == SINK else z[c] if r < 0 else z[c] - z[r] + above[r]
		above[c] = ab
		cx, cy := fast_divmod(c, dm)
		v_dst := cidx[(cy - cy0)*cw + (cx - cx0)]
		if area[c] >= CHANNEL_AREA || r < 0 {
			valley[v_dst] = area[c]
		} else {
			rx, ry := fast_divmod(int(r), dm)
			valley[v_dst] = valley[cidx[(ry - cy0)*cw + (rx - cx0)]]
		}
		if want_table {
			table[c] = SANK if r == SINK || (r >= 0 && table[r] >= SANK) || (sinks_rock && wear(g, c, z[c] - 0.5).runs < 0.5) else ab
		}
	}
}

// The value in the middle of a list once sorted, 0 for none, found without sorting it all (Hoare's
// selection): the list is left in another order.
middle :: proc(v: []f32) -> f32 #no_bounds_check {
	if len(v) == 0 do return 0
	k, lo, hi := len(v)/2, 0, len(v) - 1
	for lo < hi {
		p, i, j := v[(lo + hi)/2], lo, hi
		for i <= j {
			for v[i] < p do i += 1
			for v[j] > p do j -= 1
			if i <= j {
				v[i], v[j] = v[j], v[i]
				i, j = i + 1, j - 1
			}
		}
		if k <= j do hi = j
		else if k >= i do lo = i
		else do break
	}
	return v[k]
}

// Group marked cells lying within `reach` cells of each other: each cell's group, or -1, and
// the number of cells in each group.
patches :: proc(n: int, marked: []bool, reach: int) -> (group: []i32, sizes: [dynamic]i32) #no_bounds_check {
	dm := fast_div_make(n)
	group, sizes = make([]i32, n*n, context.temp_allocator), make([dynamic]i32, context.temp_allocator)
	stack := make([dynamic]i32, context.temp_allocator)
	mem.set(raw_data(group), 0xFF, n*n*size_of(i32))
	grp := raw_data(group)
	mrk := raw_data(marked)
	nn := n*n
	for c := 0; c < nn; {
		if c + 8 <= nn && intrinsics.unaligned_load((^u64)(&mrk[c])) == 0 {
			c += 8
			continue
		}
		if !mrk[c] || grp[c] >= 0 {
			c += 1
			continue
		}
		id := i32(len(sizes))
		append(&sizes, 0)
		grp[c] = id
		append(&stack, i32(c))
		sz := i32(0)
		for len(stack) > 0 {
			k := int(pop(&stack))
			sz += 1
			kx, ky := fast_divmod(k, dm)
			if kx >= reach && ky >= reach && kx < n - reach && ky < n - reach {
				for dy in -reach..=reach {
					yrow := (ky + dy)*n
					for dx in -reach..=reach {
						if j := yrow + kx + dx; mrk[j] && grp[j] < 0 {
							grp[j] = id
							append(&stack, i32(j))
						}
					}
				}
			} else {
				y0, y1 := max(ky - reach, 0), min(ky + reach, n - 1)
				x0, x1 := max(kx - reach, 0), min(kx + reach, n - 1)
				for y in y0..=y1 {
					yrow := y*n
					for x in x0..=x1 {
						if j := yrow + x; mrk[j] && grp[j] < 0 {
							grp[j] = id
							append(&stack, i32(j))
						}
					}
				}
			}
		}
		sizes[id] = sz
		c += 1
	}
	return
}

// Smooth value of one of the land's grids at a point in the world. The curve through each
// four values never rises past its neighbours (Steffen 1990), so the edge of a face does not
// bulge above the face's top.
land_at :: #force_inline proc(v: []f32, n: int, x, z: f64) -> f32 #no_bounds_check {
	half := region.size*0.5
	inv_d := f64(n)/region.size
	u, w := (x + half)*inv_d - 0.5, (z + half)*inv_d - 0.5
	fu, fw := math.floor(u), math.floor(w)
	iu, iw := int(fu), int(fw)
	ptr := raw_data(v)
	// Steffen's monotone spline returns v0 exactly whenever all four corners of the enclosing
	// cell equal v0 (open sea, flat lake beds, zero regions of sparse grids).
	if iu >= 0 && iu <= n - 2 && iw >= 0 && iw <= n - 2 {
		k := iw*n + iu
		v0 := ptr[k]
		if ptr[k + 1] == v0 && ptr[k + n] == v0 && ptr[k + n + 1] == v0 do return v0
	}
	tu, tw := f32(u - fu), f32(w - fw)
	curve :: #force_inline proc(p0, p1, p2, p3, t: f32) -> f32 {
		slope :: #force_inline proc(a, b: f32) -> f32 {   // at a point between rises a and b
			m := min(abs(a), abs(b), 0.25*abs(a + b))*2
			sm := transmute(f32)(transmute(u32)m | (transmute(u32)a & 0x80000000))
			return sm if a*b > 0 else 0
		}
		s0, s1, s2 := p1 - p0, p2 - p1, p3 - p2
		m1, m2 := slope(s0, s1), slope(s1, s2)
		return p1 + t*(m1 + t*(3*s1 - 2*m1 - m2 + t*(m1 + m2 - 2*s1)))
	}
	if iu >= 1 && iu <= n - 3 && iw >= 1 && iw <= n - 3 {
		slope4 :: #force_inline proc(a, b: LF4) -> LF4 {
			m := simd.min(simd.abs(a), simd.min(simd.abs(b), LF4(0.25)*simd.abs(a + b)))*LF4(2)
			sm := transmute(LF4)(transmute(LU4)m | (transmute(LU4)a & LU4(0x80000000)))
			return simd.select(simd.lanes_gt(a*b, LF4(0)), sm, LF4(0))
		}
		base := (iw - 1)*n + (iu - 1)
		r0 := intrinsics.unaligned_load((^LF4)(&ptr[base]))
		r1 := intrinsics.unaligned_load((^LF4)(&ptr[base + n]))
		r2 := intrinsics.unaligned_load((^LF4)(&ptr[base + 2*n]))
		r3 := intrinsics.unaligned_load((^LF4)(&ptr[base + 3*n]))
		t0 := simd.shuffle(r0, r1, 0, 4, 1, 5)
		t1 := simd.shuffle(r2, r3, 0, 4, 1, 5)
		t2 := simd.shuffle(r0, r1, 2, 6, 3, 7)
		t3 := simd.shuffle(r2, r3, 2, 6, 3, 7)
		p0 := simd.shuffle(t0, t1, 0, 1, 4, 5)
		p1 := simd.shuffle(t0, t1, 2, 3, 6, 7)
		p2 := simd.shuffle(t2, t3, 0, 1, 4, 5)
		p3 := simd.shuffle(t2, t3, 2, 3, 6, 7)
		tv := LF4(tu)
		s0, s1, s2 := p1 - p0, p2 - p1, p3 - p2
		m1, m2 := slope4(s0, s1), slope4(s1, s2)
		col := simd.to_array(p1 + tv*(m1 + tv*(LF4(3)*s1 - LF4(2)*m1 - m2 + tv*(m1 + m2 - LF4(2)*s1))))
		return curve(col[0], col[1], col[2], col[3], tw)
	}
	i0, i1, i2, i3 := clamp(iu - 1, 0, n - 1), clamp(iu, 0, n - 1), clamp(iu + 1, 0, n - 1), clamp(iu + 2, 0, n - 1)
	b0 := clamp(iw - 1, 0, n - 1)*n
	b1 := clamp(iw,     0, n - 1)*n
	b2 := clamp(iw + 1, 0, n - 1)*n
	b3 := clamp(iw + 2, 0, n - 1)*n
	r0 := curve(ptr[b0 + i0], ptr[b0 + i1], ptr[b0 + i2], ptr[b0 + i3], tu)
	r1 := curve(ptr[b1 + i0], ptr[b1 + i1], ptr[b1 + i2], ptr[b1 + i3], tu)
	r2 := curve(ptr[b2 + i0], ptr[b2 + i1], ptr[b2 + i2], ptr[b2 + i3], tu)
	r3 := curve(ptr[b3 + i0], ptr[b3 + i1], ptr[b3 + i2], ptr[b3 + i3], tu)
	return curve(r0, r1, r2, r3, tw)
}

// Sparse grid lookup: land_at now handles all flat/zero 2x2 cells directly.
land_at_nonzero :: #force_inline proc(v: []f32, n: int, x, z: f64) -> f32 #no_bounds_check {
	return land_at(v, n, x, z)
}

// The finest grid's cell under a point.
land_cell :: #force_inline proc(x, z: f64) -> int {
	half := region.size*0.5
	return clamp(int((z + half)*(1.0/LAND_CELL)), 0, land.n - 1)*land.n + clamp(int((x + half)*(1.0/LAND_CELL)), 0, land.n - 1)
}
