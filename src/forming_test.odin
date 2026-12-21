package main

import "base:intrinsics"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:slice"
import "core:testing"
import "core:thread"

// Forming is deterministic (ADR 0005): an island comes out bit for bit the same from its record and
// seed alone, on any thread, alone or beside others. These tests form the default world's start
// island and its nearest neighbour and hash what forming leaves. A change that alters the land on
// purpose updates GOLDEN, and says so in its commit; any other change must leave it as it is.

// Seed 7, the start and its first neighbour. Include weathering, soils, water storage,
// previous channels and the water beneath the roofs as well as the land.
// With the default Linux x86 target the plate history starts on a cone.
// Linux ARM and this host's native x86 target start on the inlet coast.
when ODIN_OS == .Linux && ODIN_ARCH == .amd64 && !intrinsics.has_target_feature("fma") {
	GOLDEN :: [2]u64{0x0418e3ccea2ad9c6, 0x6567af14692ff793}
} else {
	GOLDEN :: [2]u64{0x3b5882fa34d02412, 0xbf216d612ab084de}
}

@(private="file")
land_hash :: proc() -> u64 {
	h := hash.fnv64a(slice.to_bytes(land.z[0]))
	h ~= hash.fnv64a(slice.to_bytes(land.wet))
	h ~= hash.fnv64a(slice.to_bytes(land.age))
	h ~= hash.fnv64a(land.community)
	h ~= hash.fnv64a(land.flora)
	h ~= hash.fnv64a(slice.to_bytes(land.mix[:]))
	h ~= hash.fnv64a(slice.to_bytes(land.flow))
	h ~= hash.fnv64a(slice.to_bytes(land.grid.weathered))
	h ~= hash.fnv64a(slice.to_bytes(land.table))
	h ~= hash.fnv64a(slice.to_bytes(land.soil))
	h ~= hash.fnv64a(slice.to_bytes(land.hydro))
	for &s in rivers.segments do if s.moved {
		h = h*16777619 ~ hash.fnv64a(slice.to_bytes(s.old_a[:]))
		h = h*16777619 ~ hash.fnv64a(slice.to_bytes(s.old_b[:]))
	}
	h ~= hash.fnv64a(slice.to_bytes(rivers.stream))
	h ~= hash.fnv64a(slice.to_bytes(rivers.ribbon[:]))
	h ~= hash.fnv64a(slice.to_bytes(rivers.falls[:]))
	for cave in hollows {
		h = h*16777619 ~ hash.fnv64a(slice.to_bytes(cave.span))
		if len(cave.stage) > 0 do h = h*16777619 ~ hash.fnv64a(slice.to_bytes(cave.stage))
	}
	return h
}

@(test)
annual_water :: proc(t: ^testing.T) {
	run, deep, air := water_yield(300, 20, 1)
	testing.expect_value(t, [3]f32{run, deep, air}, [3]f32{0, 0, 300})
	run, deep, air = water_yield(2004, 20, 0.25)
	testing.expect_value(t, [3]f32{run, deep, air}, [3]f32{250, 750, 1004})
}

// Sum every cell's rain and losses independently of routing. Count each
// outlet once, including little unchannelled slopes and the floors of craters.
@(private="file")
check_drainage :: proc(t: ^testing.T) {
	g := land.grid
	rain, accounted := f64(0), f64(0)
	for c in g.order {
		at := middle_of(g, int(c))
		p := Point{x = at.x, z = at.y, cell = LAND_CELL}
		_, _, air := yield_at(&p)
		h := land.hydro[c]
		testing.expect(t, h.through >= h.base && h.base >= h.spring && h.saturation >= 0 && h.saturation <= 1)
		rain += f64(rain_at(&p))
		accounted += f64(air)
		if r := g.next[c]; r >= 0 {
			testing.expect(t, land.flow[r] >= land.flow[c] && land.hydro[r].low >= h.low)
		} else {
			accounted += f64(land.flow[c] + (h.through - h.base))*1000*YEAR_SECONDS/f64(g.d*g.d)
		}
		if rivers.stream[c] do testing.expect(t, land.flow[c] > 0 && stream_flow(int(c)) == land.flow[c])
	}
	testing.expect(t, abs(rain - accounted) < 1e-5*rain)
	b := land.sediment
	for v, i in b.supplied do testing.expect(t, abs(v - b.stored[i] - b.exported[i]) < 1e-5*max(1, v))
	for f in region.features do if f.kind == .Mouth {
		c := land_cell(f.at.x, f.at.y)
		testing.expect(t, g.next[c] == -1 && g.area[c] >= HEAD_AREA && f.size == land.flow[c])
	}
	for s in rivers.segments {
		if s.gorge do testing.expect(t, s.rise_a == 0 && s.rise_b == 0)
		if s.drop > 0.01 do testing.expect_value(t, s.rise_b, f32(0))
	}
}

@(test)
seasonal_water :: proc(t: ^testing.T) {
	high, low, dry := season_store(1200, 180, 0.6)
	_, _, fast := season_store(1200, 35, 0.6)
	wet := 1200*1.6 - 2*(high - low)
	testing.expect(t, high > low && low > 0 && dry > fast && dry < wet)
	testing.expect(t, abs((wet + dry)/2 - 1200) < 0.001)
	testing.expect(t, flood_pulse(130) == 0 && flood_pulse(180) == 1 && flood_pulse(260) == 0)
}

@(test)
seasonal_surface :: proc(t: ^testing.T) {
	r: Rivers
	defer delete(r.ribbon)
	defer delete(r.rise)
	river_pair(&r, section_rise(4, 0.6), false, {0, 4, 0, -1}, {0, 4, 1, 1})
	river_pair(&r, section_rise(2, 0.1), true, {8, 2, 0, -1}, {8, 2, 1, 1})
	// lakes_draw joins the first lake to the last reach with two repeats.
	lake := [4]f32{9, 3, 0, 4}   // 2 m deep
	append(&r.ribbon, r.ribbon[5], lake, lake)
	for pulse in ([3]f32{0, 0.5, 1}) {
		p := river_surface(&r, pulse)
		testing.expect_value(t, p[0].y, 4 + pulse)
		testing.expect_value(t, p[1].y, p[0].y)
		testing.expect_value(t, p[2], p[1])
		testing.expect_value(t, p[3], p[4])
		testing.expect_value(t, p[5].y, 2 + 0.25*pulse)
		testing.expect_value(t, p[6], p[5])
		testing.expect_value(t, p[7], lake)
		testing.expect_value(t, p[8], lake)
	}
	testing.expect_value(t, r.ribbon[0].y, f32(4))
	testing.expect_value(t, section_rise(0, 1), f32(0))
}

@(test)
lava_contact :: proc(t: ^testing.T) {
	// Draw the real two stacks. An old fault breaks the lower one only.
	@(static) cap: Formed
	cap.region.size, cap.island.seed = REFERENCE, 14
	for &s in STORIES do if s.name == "hard cap over weak rock" do cap.region.story = &s
	testing.expect(t, cap.region.story != nil)
	if cap.region.story == nil do return
	previous := bind(&cap)
	defer bind(previous)
	rock_init(true)
	testing.expect_value(t, rocks.cover_at, math.ceil(rocks.cover_at))
	first := rocks.beds[rocks.cover_from].kind
	for i in 0..<16 {
		u := Under{cover = 84.5 - f32(i)/16, roof = NO_ROOF, crush = true}
		testing.expect(t, bed_at(83.5, u) < rocks.cover_from)
		testing.expect_value(t, bed_at(u.cover, u), rocks.cover_from)
		testing.expect_value(t, bed_at(84.5, u), rocks.cover_from)
		testing.expect_value(t, block_rock(84.5, u, 0), first)
	}
}

@(test)
sea_paths :: proc(t: ^testing.T) {
	// The shallow pocket at 17 drains over a submerged bar at 10.
	// The deeper closed hollow at 33 has no route through the dry rim.
	g := Grid{n = 7, sea = make([]bool, 49), z = make([]f32, 49)}
	cells := [4]int{3, 10, 17, 33}
	for c in cells do g.sea[c], g.z[c] = true, -5
	g.z[10] = -0.1
	cost, out := sea_routes(&g)
	testing.expect(t, cost[33] == 0 && cost[17] > cost[10] && cost[10] > cost[3])
	testing.expect(t, out[17] == 10 && out[10] == 3)
	// Even five metres down, a beach can still stand over the bar.
	g.z[10] = -5
	delete(cost); delete(out)
	cost, out = sea_routes(&g)
	testing.expect(t, cost[10] > 1 && out[10] == 3)
	delete(cost); delete(out); delete(g.heap.items); delete(g.sea); delete(g.z)
}

@(test)
island_woods :: proc(t: ^testing.T) {
	shares := #partial Shares{.Fir = 0.6, .Birch = 0.4}
	testing.expect_value(t, island_mix(shares, {.Fir}).trees[.Birch], f32(1))
	testing.expect_value(t, island_mix(shares, {.Fir, .Birch}).trees[.Scrub], f32(1))
	for f, i in FLORAS do if i > 0 {
		total: f32
		for share in f.trees do total += share
		testing.expect(t, abs(total - 1) < 1e-5)
	}
}

// Compare the rounded channel against the water it carries even at the
// corner of a cell, where a remnant of an old bed may also be present.
@(test)
river_sections :: proc(t: ^testing.T) {
	nc: [2]Noise_Cache
	for &cache in nc do noise_cache_init(&cache)
	for cell in ([4]f64{1, 2, 4, 8}) do for half in ([3]f32{0.5, 1.2, 3}) do for bend in ([3]f32{-1, 0, 1}) {
		for i in 0..<18 {
			r := River_Near{half = half, d = 0.71*f32(cell), bank = 8.1 + f32(i)/10, bed = half, inside = bend, former = 0.6, lip = i%2 == 0}
			a, b: Ground
			x := f64(i) + 0.5
			h, gravel, stage := river_section(9, x, -2.5, cell, &a, r, nil)
			fast, stones, water := river_section(9, x, -2.5, cell, &b, r, &nc)
			testing.expect(t, stage == r.bank - FREEBOARD && math.round(h) + SHOWN < stage)
			testing.expect(t, h == fast && gravel == stones && stage == water)
		}
	}
	r := River_Near{half = 3, d = 2, bank = 8, bed = 4, inside = -1}
	a, b: Ground
	outside, _, stage := river_section(11, 0, 0, 1, &a, r, nil)
	r.inside = 1
	inside, bar, water := river_section(11, 0, 0, 1, &b, r, nil)
	testing.expect(t, water == stage && bar && outside < inside)
}

// Sample both the one-metre volume's column input and the outlines the
// player and sky query, including on the island away from the origin.
@(private="file")
check_openings :: proc(t: ^testing.T) {
	for h in hollows {
		f := region.features[h.feature]
		if f.kind != .Stack && f.kind != .Fall && f.kind != .Karst && f.kind != .Tube do continue
		checked := false
		for s, k in h.span do if min(s[1], s[2]) > s[0] {
			x, z := h.x0 + i32(k)%h.w, h.z0 + i32(k)/h.w
			if f.kind == .Fall do testing.expect(t, s[0] >= 0 && s[2] - s[1] >= 3)
			if f.kind == .Stack do testing.expect(t, s[0] < 0 && (s[1] == s[2] || s[2] - s[1] >= 3))
			if s[1] >= s[2] do continue
			testing.expect(t, s[2] - s[1] >= 2)
			base, known := hollow_rock(x, i32(s[0]), z)
			cap, overhead := hollow_rock(x, i32(s[1]), z)
			testing.expect(t, known && !base && overhead && cap)
			if checked do continue
			checked = true
			wx, wz := x + region.origin.x, z + region.origin.y
			cx, cz := i32(math.floor(f64(wx)/CHUNK)), i32(math.floor(f64(wz)/CHUNK))
			c: Columns
			gen_columns(0, cx, cz, &c)
			idx := (wz - cz*CHUNK + 1)*P + wx - cx*CHUNK + 1
			testing.expect_value(t, c.hollow[idx], [2]i32{i32(s[0]), i32(s[1])})
			testing.expect_value(t, c.top[idx], i32(s[2]))
		}
		testing.expect(t, checked)
	}
}

@(private="file")
check_cave_roofs :: proc(t: ^testing.T) {
	for h in hollows do if f := region.features[h.feature]; f.kind == .Cave {
		wet := 0
		for s in h.span do if s[1] > s[0] && s[1] < s[2] {
			testing.expect(t, s[2] - s[1] >= 2)
			if s[0] < 0 && s[1] >= 3 do wet += 1
		}
		mark := hollow_at(f.at.x, f.at.y, 1)
		testing.expect(t, wet >= 12 && mark[0] < 0 && mark[1] >= 3)
	}
}

@(private="file")
world_make :: proc() {
	world_seed = 7
	seed = world_seed
	@(static) first: Formed
	first.island, first.region.origin = {origin = {0, 0}, size = REFERENCE, seed = world_seed}, {0, 0}
	bind(&first)
	region_init("")
	known_make()   // the plates' history, which places the islands near the start
	archipelago_make(false)
	arrivals_make()
	formed = make([]Formed, len(archipelago))
	for &f, i in formed do f.island = archipelago[i]
	home = &formed[0]
}

@(test)
forming_is_deterministic :: proc(t: ^testing.T) {
	// The test runner reuses this test's allocator. Later synthetic water
	// chunks at the origin must never find this world through bind_at.
	previous, islands, start_island := here, formed, home
	defer {
		formed, home = islands, start_island
		bind(previous)
	}
	world_make()
	// The start island, formed on this thread.
	gen_init(home)
	bind(home)
	start := land_hash()
	testing.expect_value(t, len(rivers.ribbon_flow), len(rivers.ribbon))
	testing.expect_value(t, len(rivers.falls_ranges), len(rivers.drops))
	if len(rivers.drops) > 0 do testing.expect(t, len(rivers.falls_curved) > len(rivers.falls))
	check_drainage(t)
	check_cave_roofs(t)
	check_openings(t)
	// Find the first metre-wide brook by its centre line. The block
	// crossed by it must still show water after rounding the bed.
	found := false
	for s in rivers.segments do if s.half_a <= 0.52 && s.bank_a > 5 && s.drop == 0 {
		brook := ground(math.floor(f64(s.a.x)) + 0.5, math.floor(f64(s.a.y)) + 0.5, 1)
		testing.expect(t, brook.water > math.round(brook.h) + SHOWN)
		found = true
		break
	}
	testing.expect(t, found)
	// Its neighbour, formed on another thread and then again here: the same both times.
	pool := islands_form([]int{1}, 1, .Normal, false)
	thread.join_multiple(..pool)
	bind(&formed[1])
	there := land_hash()
	check_drainage(t)
	check_cave_roofs(t)
	check_openings(t)
	@(static) again: Formed   // static: the bound names keep pointing at it after the test
	again.island = formed[1].island
	gen_init(&again)
	bind(&again)
	again_hash := land_hash()
	fmt.printfln("land hashes: start %x, island 1 %x (another thread) %x (this thread)", start, there, again_hash)
	testing.expect_value(t, again_hash, there)
	testing.expect(t, slice.equal(rivers.rise[:], formed[1].rivers.rise[:]))
	testing.expect_value(t, [2]u64{start, there}, GOLDEN)
}
