package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:os"
import "core:slice"
import "core:testing"
import "core:thread"

// Forming is deterministic (ADR 0005): an island comes out bit for bit the same from its record and
// seed alone, on any thread, alone or beside others. These tests form the default world's start
// island and its nearest neighbour and hash what forming leaves. A change that alters the land on
// purpose updates GOLDEN, and says so in its commit; any other change must leave it as it is.

// Seed 7, the start and its first neighbour. Include weathering, soils, water storage,
// previous channels and the water beneath the roofs as well as the land.
// Regional plate history and the optimized island passes together determine this pair.
when ODIN_OS == .Linux && ODIN_ARCH == .amd64 && !intrinsics.has_target_feature("fma") {
	GOLDEN :: [2]u64{0x8da79525dd7a84c2, 0x85441520ea5a043e}
} else {
	GOLDEN :: [2]u64{0x9f0f87e0724ff167, 0xfa55e421c1465b8d}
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
	if len(land.talus) > 0 do h ~= hash.fnv64a(slice.to_bytes(land.talus))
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

// Reuse the expensive plate history, but keep generated islands out of
// unrelated tests. Synthetic water chunks must see an empty world at (0,0).
@(private="file")
test_world_restore :: proc(previous: ^Formed, islands: []Formed, start: ^Formed) {
	formed, home = islands, start
	bind(previous)
}

@(private="file", deferred_out=test_world_restore)
world_make :: proc() -> (previous: ^Formed, islands: []Formed, start: ^Formed) {
	previous, islands, start = here, formed, home
	@(static) cached: []Formed
	if len(cached) > 0 {
		formed, home = cached, &cached[0]
		return
	}
	// Process-lifetime world globals (known, archipelago, arrivals, formed, spread_buckets) outlive
	// individual @(test) Rollback_Stack allocators, so allocate them on the real heap once.
	context.allocator = runtime.heap_allocator()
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
	cached = formed
	return
}

@(test)
forming_is_deterministic :: proc(t: ^testing.T) {
	// Keep shared() helper-pool allocations (helping.shares) on the process heap so live
	// worker threads never reference a freed per-test Rollback_Stack allocator.
	context.allocator = runtime.heap_allocator()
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

// ---- Continental Macro & Walkable 16 m Tile Determinism and Seam Tests ----------------------

@(private="file")
ensure_continent_ready :: proc() {
	context.allocator = runtime.heap_allocator()
	continent_form()
}

@(private="file")
continent_macro_hash :: proc() -> u64 {
	w := &continent_world
	h := hash.fnv64a(slice.to_bytes(w.h))
	h = h*16777619 ~ hash.fnv64a(slice.to_bytes(w.fill))
	h = h*16777619 ~ hash.fnv64a(slice.to_bytes(w.area))
	h = h*16777619 ~ hash.fnv64a(slice.to_bytes(w.flow))
	h = h*16777619 ~ hash.fnv64a(slice.to_bytes(w.lake))
	h = h*16777619 ~ hash.fnv64a(slice.to_bytes(w.rain))
	h = h*16777619 ~ hash.fnv64a(slice.to_bytes(w.inland))
	h = h*16777619 ~ hash.fnv64a(slice.to_bytes(w.biome))
	h = h*16777619 ~ hash.fnv64a(slice.to_bytes(w.province))
	return h
}

@(test)
ice_leaves_a_graded_floor_and_steepens_the_walls :: proc(t: ^testing.T) {
	reach := Ice_Reach{{{0, 0}, 810, 1, 350}, {{0, 500}, 790, 1, 350}}
	// A lateral fracture can move the wall without moving the channel.
	testing.expect_value(t, ice_section(reach, {0, 250}, {retreat = 80}, 2000), f32(800))
	testing.expect_value(t, ice_section(reach, {0, 250}, {retreat = -80}, 2000), f32(800))
	testing.expect_value(t, ice_section(reach, {0, 250}, {}, 710), f32(710))
	testing.expect_value(t, ice_section(reach, {ICE_RADIUS, 250}, {}, 5000), f32(5000))
	foot := ice_section(reach, {300, 250}, {}, 2000)
	mid := ice_section(reach, {500, 250}, {}, 2000)
	high := ice_section(reach, {700, 250}, {}, 2000)
	testing.expect(t, foot < 810 && mid > foot + 80 && high - mid > 2*(mid - foot))
	testing.expect(t, ice_section(reach, {500, 250}, {retreat = 60}, 2000) < mid)
	reach.a.strength, reach.b.strength = 0, 0
	testing.expect_value(t, ice_section(reach, {0, 250}, {}, 2000), f32(2000))
}

@(test)
talus_below_glacial_walls :: proc(t: ^testing.T) {
	reach := Ice_Reach{{{0, 0}, 810, 1, 350}, {{0, 500}, 790, 1, 350}}
	rock := Valley_Wall{apron = 300}
	foot := ice_section(reach, {400, 250}, rock, 2500)
	mid := ice_section(reach, {500, 250}, rock, 2500)
	testing.expect(t, abs((mid - foot)/100 - REPOSE) < 0.001)
	// The face keeps its gradient above the bend, before it merges into the ridge.
	lo := ice_section(reach, {850, 250}, rock, 2500)
	hi := ice_section(reach, {950, 250}, rock, 2500)
	top := ice_section(reach, {1050, 250}, rock, 2500)
	testing.expect(t, abs((top - hi) - (hi - lo)) < 0.001 && hi - lo > 100 && hi - lo < 140)
	// A chute brings rubble to the apron and stops short of the floor.
	bare, fan: f32
	spur := ice_section(reach, {620, 250}, rock, 2500, &bare)
	rock.gully = 48
	chute := ice_section(reach, {620, 250}, rock, 2500, &fan)
	testing.expect(t, chute < spur - 30 && fan > bare && bare > 0)
	testing.expect_value(t, ice_section(reach, {400, 250}, rock, 2500), foot)
	for x in ([4]f32{0, 350, 920, ICE_RADIUS}) {
		fan = 1
		_ = ice_section(reach, {x, 250}, rock, 2500, &fan)
		testing.expect_value(t, fan, f32(0))
	}
	testing.expect_value(t, ice_section(reach, {620, 250}, rock, 710, &fan), f32(710))
	testing.expect_value(t, fan, f32(0))
	for grade in ([2]f32{0.1, 1.5}) {
		testing.expect_value(t, talus_depth(100, 80, 1, 1, grade), f32(0))
	}
	testing.expect(t, talus_depth(100, 80, 1, 1, REPOSE) > 0)
	p := Point{}
	p.steep = 1
	testing.expect(t, FIELDS[.Too_Steep].at(&p) < 0)
	p.rockfall = 0.6
	testing.expect(t, FIELDS[.Too_Steep].at(&p) > 0)
}

@(test)
upper_cliff_retreat_and_shelves :: proc(t: ^testing.T) {
	reach := Ice_Reach{{{0, 0}, 810, 1, 350}, {{0, 500}, 790, 1, 350}}
	spur := Valley_Wall{apron = 190}
	worn := Valley_Wall{apron = 190, weathered = 1}
	// The graded floor and the foot of the wall agree. The lip of
	// broken rock projects over a steeper slope, then recedes above.
	for x in ([4]f32{0, 350, 465, 540}) {
		testing.expect_value(t, ice_section(reach, {x, 250}, worn, 2900), ice_section(reach, {x, 250}, spur, 2900))
	}
	lip := ice_section(reach, {750, 250}, worn, 2900)
	rim := ice_section(reach, {1120, 250}, worn, 2900)
	testing.expect(t, lip > ice_section(reach, {750, 250}, spur, 2900))
	testing.expect(t, rim < ice_section(reach, {1120, 250}, spur, 2900))
	testing.expect(t, rim > lip && rim - lip < 350)
	// The shoulder cannot create a hollow behind an uncut divide.
	testing.expect_value(t, ice_section(reach, {1120, 250}, worn, 1100), f32(1100))
	testing.expect_value(t, ice_section(reach, {ICE_RADIUS, 250}, worn, 5100), f32(5100))

	fine := worn
	fine.slabs = 1
	deepest := f32(0)
	for x in 600..<1200 {
		p := [2]f32{f32(x), 250}
		cut := ice_section(reach, p, worn, 2900) - ice_section(reach, p, fine, 2900)
		testing.expect(t, cut >= 0 && cut < 56)
		deepest = max(deepest, cut)
	}
	testing.expect(t, deepest > 4)
	// A shelf dies out at either edge, including at negative coordinates.
	for i in -5..=5 {
		h := f32(i)*210
		testing.expect_value(t, joint_shelf(h, 210, 6680), f32(0))
		testing.expect_value(t, joint_shelf(h - 0.01, 210, 6680), f32(0))
	}
}

@(test)
ice_rim_breaks_back_above_the_wall :: proc(t: ^testing.T) {
	reach := Ice_Reach{{{0, 0}, 810, 1, 350}, {{0, 500}, 790, 1, 350}}
	worn := Valley_Wall{apron = 190, weathered = 1}
	rib := worn
	rib.spur = 75
	// A high rib changes neither the valley floor nor the lower wall.
	for x in ([3]f32{0, 480, 740}) {
		p := [2]f32{x, 250}
		testing.expect_value(t, ice_section(reach, p, worn, 2900), ice_section(reach, p, rib, 2900))
	}
	// Past the direct ice cut, the hillside still climbs. A groove
	// crosses the rim lower than the rock to either side.
	p := [2]f32{ICE_WALL_RADIUS, 250}
	rim := ice_section(reach, p, worn, 2900)
	higher := ice_section(reach, {1900, 250}, worn, 2900)
	testing.expect(t, rim > 1600 && higher > rim && higher - rim < 60)
	testing.expect(t, rim < ice_section(reach, p, rib, 2900) && ice_section(reach, p, rib, 2900) < 2900)
	groove := worn
	groove.gully = 40
	testing.expect(t, ice_section(reach, p, groove, 2900) < rim)
	// Leave lower terrain, the end of the valley and distant ridges alone.
	testing.expect_value(t, ice_section(reach, p, worn, 1500), f32(1500))
	testing.expect_value(t, ice_section(reach, {0, 2400}, worn, 2900), f32(2900))
	testing.expect_value(t, ice_section(reach, {ICE_RADIUS, 250}, worn, 2900), f32(2900))
	reach.a.strength, reach.b.strength = 0, 0
	testing.expect_value(t, ice_section(reach, p, worn, 2900), f32(2900))
}

@(test)
major_joints_cross_slate_and_fade_with_distance :: proc(t: ^testing.T) {
	deepest := f32(0)
	for i in 0..<128 {
		d := [2]f32{0.6, 0.8}
		x := f64(i)
		slate := joint_depth(x, 170, 1, d, MATERIALS[.Slate].crack)
		granite := joint_depth(x, 170, 1, d, MATERIALS[.Granite].crack)
		testing.expect(t, granite >= slate && granite <= 8)
		testing.expect_value(t, joint_depth(x, 170, 1, -d, MATERIALS[.Slate].crack), slate)
		testing.expect_value(t, joint_depth(x, 170, 8, d, MATERIALS[.Granite].crack), f32(0))
		deepest = max(deepest, slate)
	}
	testing.expect(t, deepest > 1)
}

@(test)
continent_macro_is_deterministic :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	world_make()
	cache := continent_path()
	_ = os.remove(cache)
	continent_world.ready = false
	continent_form()
	h1 := continent_macro_hash()
	testing.expect(t, continent_world.ready && !continent_world.from_cache)

	_ = os.remove(cache)
	continent_world.ready = false
	continent_form()
	h2 := continent_macro_hash()
	testing.expect(t, continent_world.ready && !continent_world.from_cache)
	fmt.printfln("continent macro hash: run1 %x, run2 %x (%.2f s)", h1, h2, continent_world.took)
	testing.expect_value(t, h1, h2)

	// A continental shelf must reach open water on every edge, including
	// where plate samples stop in a mountain range.
	w := &continent_world
	n := w.n
	for i in 0..<n {
		for c in ([4]int{i, n*(n-1)+i, i*n, i*n+n-1}) {
			testing.expect(t, w.h[c] < SEA_SURFACE && w.area[c] == 0)
		}
	}
	// Flying 2.5 km above open sea must not request local tree meshes.
	offshore := continent_corner_world() - {100_000, 100_000}
	testing.expect(t, clearance({offshore.x, 2500, offshore.y}) > 2400)
	far_rivers_init()
	uphill, gaps := 0, 0
	for s, i in far_rivers.segs {
		if s.yb > s.ya do uphill += 1
		if i == 0 do continue
		p := far_rivers.segs[i-1]
		if p.reach == s.reach && (p.b != s.a || p.yb != s.ya) do gaps += 1
	}
	testing.expect(t, len(far_rivers.segs) > 0)
	testing.expect(t, len(far_rivers.ice) > 0)
	for s, i in far_rivers.ice {
		// Even a dry trough must be found on both sides of a bucket boundary.
		for p in ([2][2]f32{s.a.p, s.b.p}) {
			found := false
			for j in reaches_at(&far_rivers.troughs, p) do if j == i32(i) do found = true
			testing.expect(t, found)
		}
	}
	testing.expect_value(t, uphill, 0)
	testing.expect_value(t, gaps, 0)
}

@(test)
mainland_water_handoff :: proc(t: ^testing.T) {
	wt: Water
	key := Key{FAR_LEVEL - 1, -1, -WATER_SPAN - 2}
	slot := water_slot(WATER_SPAN - 1, WATER_SPAN - 2)
	water_detail(&wt, key, true)
	testing.expect(t, wt.mask_stale && wt.detail[slot] == 1)
	wt.mask_stale = false
	water_detail(&wt, key, true)
	testing.expect(t, !wt.mask_stale)
	water_detail(&wt, key, false)
	testing.expect(t, wt.mask_stale && wt.detail[slot] == 0)
}

// Pick a 2×2 mainland tile cluster on seed 7 that straddles BOTH a high mountain ridge/flank
// AND a major continental river crossing a shared interior core boundary.
@(private="file")
pick_mountain_river_cluster :: proc() -> (tx0, tz0: i32, ok: bool) {
	w := &continent_world
	n := w.n
	best_score := f32(0)
	seen := make(map[[2]i32]bool, 128, context.temp_allocator)
	// Scan every 512 m cell (instant since w.flow < 6 skips >99.5% of cells) so 1-cell rivers are never missed.
	for mj := 160; mj < n - 160; mj += 1 {
		for mi := 160; mi < n - 160; mi += 1 {
			c := mj*n + mi
			mr := int(w.next[c])
			if mr < 0 || w.h[c] <= 20 || w.flow[c] < 8 || w.area[c] < 60 || w.lake[c] > NO_LAKE*0.5 || w.fill[c] - w.h[c] > 0.5 do continue
			p0 := world_of(macro_km(mi, mj, n))
			p1 := world_of(macro_km(mr%n, mr/n, n))
			// Require the macro river segment itself to cross a 4,096 m tile boundary (vertical or horizontal)!
			tx_a, tx_b := i32(math.floor(p0.x/f64(TILE_CORE))), i32(math.floor(p1.x/f64(TILE_CORE)))
			tz_a, tz_b := i32(math.floor(p0.y/f64(TILE_CORE))), i32(math.floor(p1.y/f64(TILE_CORE)))
			if tx_a == tx_b && tz_a == tz_b do continue
			cx := max(tx_a, tx_b) if tx_a != tx_b else i32(math.round(p0.x/f64(TILE_CORE)))
			cz := max(tz_a, tz_b) if tz_a != tz_b else i32(math.round(p0.y/f64(TILE_CORE)))
			// Check the 2×2 cluster {(cx-1,cz-1), (cx,cz-1), (cx-1,cz), (cx,cz)} whose shared border meets at (cx, cz)*4096.
			t0x, t0z := cx - 1, cz - 1
			if ({t0x, t0z} in seen) do continue
			seen[{t0x, t0z}] = true
			x_lo, z_lo := f64(t0x)*TILE_CORE, f64(t0z)*TILE_CORE
			// Keep the crossing comfortably inside the shared interior cross (at least 1,024 m from outer edges).
			mid := 0.5*(p0 + p1)
			if mid.x < x_lo + 1024 || mid.x > x_lo + 2*TILE_CORE - 1024 || mid.y < z_lo + 1024 || mid.y > z_lo + 2*TILE_CORE - 1024 do continue
			// Verify the full working halo (-1024..+9216 m) is lake-free and depression-free (fill - h <= 0.5),
			// while the 2×2 core is a genuine confined mountain valley (not a dead-flat floodplain) without deep D8 canyon saddles.
			a_km := known_point(x_lo - 1024, z_lo - 1024)
			b_km := known_point(x_lo + 2*TILE_CORE + 1024, z_lo + 2*TILE_CORE + 1024)
			ca_km := known_point(x_lo, z_lo)
			cb_km := known_point(x_lo + 2*TILE_CORE, z_lo + 2*TILE_CORE)
			step_km := f32(CONTINENT_SIDE/1000.0)/f32(n)
			half_km := f32(CONTINENT_SIDE/2000.0)
			xi0 := clamp(int(math.floor((min(a_km.x, b_km.x) + half_km)/step_km)), 0, n - 1)
			xi1 := clamp(int(math.floor((max(a_km.x, b_km.x) + half_km)/step_km)), 0, n - 1)
			yi0 := clamp(int(math.floor((min(a_km.y, b_km.y) + half_km)/step_km)), 0, n - 1)
			yi1 := clamp(int(math.floor((max(a_km.y, b_km.y) + half_km)/step_km)), 0, n - 1)
			cxi0 := clamp(int(math.floor((min(ca_km.x, cb_km.x) + half_km)/step_km)), 0, n - 1)
			cxi1 := clamp(int(math.floor((max(ca_km.x, cb_km.x) + half_km)/step_km)), 0, n - 1)
			cyi0 := clamp(int(math.floor((min(ca_km.y, cb_km.y) + half_km)/step_km)), 0, n - 1)
			cyi1 := clamp(int(math.floor((max(ca_km.y, cb_km.y) + half_km)/step_km)), 0, n - 1)
			lo_h, hi_h := f32(1e9), f32(-1e9)
			sl_sum := f32(0)
			sl_cnt := 0
			clean := true
			for yy in yi0..=yi1 {
				for xx in xi0..=xi1 {
					mc := yy*n + xx
					if w.lake[mc] > NO_LAKE*0.5 || w.fill[mc] - w.h[mc] > 0.5 || w.h[mc] < 15 {
						clean = false
						break
					}
					if xx >= cxi0 && xx <= cxi1 && yy >= cyi0 && yy <= cyi1 {
						lo_h = min(lo_h, w.h[mc])
						hi_h = max(hi_h, w.h[mc])
						sl_sum += w.slope[mc]
						sl_cnt += 1
						if w.flow[mc] >= 8.0 {
							if nmc := int(w.next[mc]); nmc >= 0 {
								nx, ny := nmc%n, nmc/n
								if nx != xx && ny != yy {
									saddle := 0.25*(w.h[mc] + w.h[nmc] + w.h[yy*n + nx] + w.h[ny*n + xx])
									if saddle > w.h[mc] + 45.0 {
										clean = false
										break
									}
								}
							}
						}
					}
				}
				if !clean do break
			}
			if !clean || hi_h < 400 || hi_h - lo_h < 250 || sl_sum < 0.11*f32(max(sl_cnt, 1)) do continue
			// Ensure tiles_a[0] and tiles_a[1] share the same dominant geological province (same rocks.beds).
			dom_prov :: proc(tx, tz: i32) -> Province_Kind {
				counts: [Province_Kind]int
				bx0, bz0 := f64(tx)*TILE_CORE, f64(tz)*TILE_CORE
				for jj in 0..<8 do for ii in 0..<8 {
					counts[continent_province(bx0 + (f64(ii) + 0.5)*TILE_CORE/8, bz0 + (f64(jj) + 0.5)*TILE_CORE/8)] += 1
				}
				dom, best := Province_Kind.Ocean_Floor, -1
				for cnt, pk in counts do if pk != .Ocean_Floor && cnt > best { dom, best = pk, cnt }
				return dom
			}
			if dom_prov(t0x, t0z) != dom_prov(t0x + 1, t0z) do continue
			score := 0.5*(hi_h - lo_h) + 180*math.sqrt(w.flow[c])
			if score > best_score {
				best_score = score
				tx0, tz0, ok = t0x, t0z, true
			}
		}
	}
	return
}

@(private="file")
tile_band_bytes :: proc(b: ^Tile_Band) -> int {
	total := size_of(Tile_Band)
	for lvl in b.levels do for st in lvl.strips {
		total += len(st.z)*size_of(f32) + len(st.weathered)*size_of(f32) + len(st.sea)*size_of(bool)
	}
	return total
}

@(private="file")
tile_formed_bytes :: proc(f: ^Formed) -> int {
	total := size_of(Formed)
	if f.land.grid != nil {
		g := f.land.grid
		total += len(g.block) + len(g.bodies)*size_of(Grid_Body) + len(g.lake_floor)*size_of(f32) + len(g.order)*size_of(i32) + len(g.inflows)*size_of(Tile_Inflow)
	}
	for l in 1..<len(f.land.z) do total += len(f.land.z[l])*size_of(f32)
	for sl in ([?][]f32{f.land.slope, f.land.wet, f.land.belt, f.land.belt_rise, f.land.facing, f.land.hump, f.land.inland, f.land.sun, f.land.exposed, f.land.above, f.land.table, f.land.soil, f.land.age, f.land.valley, f.land.talus, f.land.slid, f.land.swell, f.land.surf, f.land.supply, f.land.lifted, f.land.rain, f.land.flow}) {
		total += len(sl)*size_of(f32)
	}
	total += (len(f.land.flora) + len(f.land.community) + len(f.land.lake))
	total += len(f.land.pebble)*size_of(Mat) + len(f.land.mouth)*size_of(u16) + len(f.land.hydro)*size_of(Hydrology)
	total += len(f.land.live)*size_of(u64)
	total += len(f.rivers.stream) + len(f.rivers.segments)*size_of(Segment) + len(f.rivers.ribbon)*size_of([4]f32) + len(f.rivers.rise)*size_of(f32)
	for b in f.rivers.buckets do total += len(b)*size_of(i32)
	total += len(f.trails.segments)*size_of(Trail_Segment) + (len(f.trails.wade) + len(f.trails.cost))*size_of(f32)
	return total
}

// Form a 2×2 tile cluster {(tx0,tz0), (tx0+1,tz0), (tx0,tz0+1), (tx0+1,tz0+1)} in 4-color order.
// `parallel` controls whether colors 1 and 2 form concurrently on worker threads in reversed order.
@(private="file")
form_cluster :: proc(tx0, tz0: i32, parallel: bool) -> (tiles: ^[4]Formed, bands: ^[4]Tile_Band) {
	tiles = new([4]Formed)
	bands = new([4]Tile_Band)
	coords := [4][2]i32{{tx0, tz0}, {tx0 + 1, tz0}, {tx0, tz0 + 1}, {tx0 + 1, tz0 + 1}}
	// Map each 4-color 0..3 to its index 0..3 inside the 2×2 cluster.
	by_color: [4]int
	for c, i in coords do by_color[tile_color(c.x, c.y)] = i

	nb_bands_for :: proc(idx: int, coords: [4][2]i32, bands: ^[4]Tile_Band) -> (nb: [8]^Tile_Band) {
		me := coords[idx]
		for j in 0..<4 do if j != idx {
			dx, dz := int(coords[j].x - me.x), int(coords[j].y - me.y)
			for o, k in OFFSETS do if o.x == dx && o.y == dz && bands[j].ready {
				nb[k] = &bands[j]
				break
			}
		}
		return
	}

	// Color 0 (always independent).
	i0 := by_color[0]
	tile_form(coords[i0].x, coords[i0].y, {}, &tiles[i0], &bands[i0])

	i1, i2, i3 := by_color[1], by_color[2], by_color[3]
	if parallel {
		// Opposite order (color 2 + color 1 concurrently on separate threads, then color 3 on worker thread).
		Job :: struct { tx, tz: i32, nb: [8]^Tile_Band, out: ^Formed, band: ^Tile_Band }
		worker :: proc(j: ^Job) {
			alone = true
			quiet = true
			tile_form(j.tx, j.tz, j.nb, j.out, j.band)
			quiet = false
			free_all(context.temp_allocator)
		}
		j2 := Job{coords[i2].x, coords[i2].y, nb_bands_for(i2, coords, bands), &tiles[i2], &bands[i2]}
		j1 := Job{coords[i1].x, coords[i1].y, nb_bands_for(i1, coords, bands), &tiles[i1], &bands[i1]}
		t2 := thread.create_and_start_with_poly_data(&j2, worker)
		t1 := thread.create_and_start_with_poly_data(&j1, worker)
		thread.join(t2); thread.destroy(t2)
		thread.join(t1); thread.destroy(t1)
		j3 := Job{coords[i3].x, coords[i3].y, nb_bands_for(i3, coords, bands), &tiles[i3], &bands[i3]}
		t3 := thread.create_and_start_with_poly_data(&j3, worker)
		thread.join(t3); thread.destroy(t3)
	} else {
		// Serial in canonical 0 -> 1 -> 2 -> 3 order.
		tile_form(coords[i1].x, coords[i1].y, nb_bands_for(i1, coords, bands), &tiles[i1], &bands[i1])
		tile_form(coords[i2].x, coords[i2].y, nb_bands_for(i2, coords, bands), &tiles[i2], &bands[i2])
		tile_form(coords[i3].x, coords[i3].y, nb_bands_for(i3, coords, bands), &tiles[i3], &bands[i3])
	}
	return
}

@(test)
continent_tile_seams_and_determinism :: proc(t: ^testing.T) {
	// Keep shared() helper-pool allocations (helping.shares) on the process heap so live
	// worker threads outlive this test safely.
	context.allocator = runtime.heap_allocator()
	world_make()
	ensure_continent_ready()

	tx0, tz0, found := pick_mountain_river_cluster()
	testing.expect(t, found)
	if !found do return

	quiet = true
	tiles_a, bands_a := form_cluster(tx0, tz0, false)
	tiles_b, bands_b := form_cluster(tx0, tz0, true)
	quiet = false
	defer {
		for i in 0..<4 {
			tile_free(&tiles_a[i]); tile_band_free(&bands_a[i])
			tile_free(&tiles_b[i]); tile_band_free(&bands_b[i])
		}
		free(tiles_a); free(bands_a)
		free(tiles_b); free(bands_b)
	}

	// 1. Bit-exact determinism across opposite visit orders and serial vs parallel execution.
	total_sec := f64(0)
	for i in 0..<4 {
		bound(&tiles_a[i])
		ha := land_hash()
		bound(&tiles_b[i])
		hb := land_hash()
		fmt.printfln("tile (%d,%d) color %d: formed in %.2f s, RAM %.1f MB (band %.0f KB), hash serial %x vs parallel %x",
			tiles_a[i].region.tile_key.x, tiles_a[i].region.tile_key.y,
			tile_color(tiles_a[i].region.tile_key.x, tiles_a[i].region.tile_key.y),
			tiles_a[i].seconds, f64(tile_formed_bytes(&tiles_a[i]))/(1024*1024), f64(tile_band_bytes(&bands_a[i]))/1024, ha, hb)
		testing.expect_value(t, ha, hb)
		total_sec += tiles_a[i].seconds
	}

	// Optional stitched visual proof PNG (triggered via ODINCRAFT_TILE_MAP env var).
	if map_path := os.get_env("ODINCRAFT_TILE_MAP", context.temp_allocator); map_path != "" {
		ptrs := [4]^Formed{&tiles_a[0], &tiles_a[1], &tiles_a[2], &tiles_a[3]}
		tile_cluster_map(ptrs, map_path)
		fmt.printfln("wrote stitched 2×2 16 m tile map to %s", map_path)
	}

	// Stitch the 4 owned 256×256 cores into one 512×512 (8,192 m) 16 m grid for seam & hollow analysis.
	CORE_N :: TILE_CORE/LAND_CELL   // 256
	FULL_N :: 2*CORE_N              // 512
	off := TILE_CROP/LAND_CELL      // 16

	sz := make([]f32, FULL_N*FULL_N)
	sfill := make([]f32, FULL_N*FULL_N)
	sflow := make([]f32, FULL_N*FULL_N)
	sarea := make([]f32, FULL_N*FULL_N)
	ssea := make([]bool, FULL_N*FULL_N)
	defer { delete(sz); delete(sfill); delete(sflow); delete(sarea); delete(ssea) }

	z_min, z_max := f32(1e9), f32(-1e9)
	for q in 0..<4 {
		qx, qz := q%2, q/2
		f := &tiles_a[q]
		g := f.land.grid
		for y in 0..<CORE_N do for x in 0..<CORE_N {
			sc := (y + off)*g.n + (x + off)
			dc := (qz*CORE_N + y)*FULL_N + (qx*CORE_N + x)
			sz[dc] = g.z[sc]
			sfill[dc] = g.fill[sc]
			sflow[dc] = f.land.flow[sc]
			sarea[dc] = g.area[sc]
			ssea[dc] = g.sea[sc]
			if !ssea[dc] { z_min = min(z_min, sz[dc]); z_max = max(z_max, sz[dc]) }
		}
	}

	// 2. Closed hollows > 2 m within 100 m (6 cells) of any shared interior core boundary.
	pfill := make([]f32, FULL_N*FULL_N)
	pseen := make([]bool, FULL_N*FULL_N)
	defer { delete(pfill); delete(pseen) }
	copy(pfill, sz)
	hp: Heap
	defer delete(hp.items)
	for y in 0..<FULL_N do for x in 0..<FULL_N {
		c := y*FULL_N + x
		if ssea[c] || x == 0 || y == 0 || x == FULL_N - 1 || y == FULL_N - 1 {
			pseen[c] = true
			pfill[c] = max(sz[c], 0)
			heap_push(&hp, {pfill[c], i32(c)})
		}
	}
	for hp.n > 0 {
		item := heap_pop(&hp)
		c := int(item.c)
		cx, cy := c%FULL_N, c/FULL_N
		for o in OFFSETS {
			nx, ny := cx + o.x, cy + o.y
			if nx < 0 || ny < 0 || nx >= FULL_N || ny >= FULL_N do continue
			nb := ny*FULL_N + nx
			if pseen[nb] do continue
			pseen[nb] = true
			pfill[nb] = max(sz[nb], item.h)
			heap_push(&hp, {pfill[nb], i32(nb)})
		}
	}
	border_hollows_gt2 := 0
	max_border_hollow := f32(0)
	max_raw_hollow := f32(0)
	for y in 6..<FULL_N - 6 do for x in 6..<FULL_N - 6 {
		near_border := abs(x - CORE_N) <= 6 || abs(y - CORE_N) <= 6
		if !near_border do continue
		c := y*FULL_N + x
		if ssea[c] do continue
		stitched_depth := pfill[c] - sz[c]
		max_raw_hollow = max(max_raw_hollow, stitched_depth)
		// Compare against the single tile's own pre-stitch depression so natural Macro/single-tile
		// mountain bowls inside a Color-0 tile aren't miscounted as cross-tile seam dams.
		q := (y/CORE_N)*2 + (x/CORE_N)
		f := &tiles_a[q]
		lc := ((y%CORE_N) + off)*f.land.n + ((x%CORE_N) + off)
		single_depth := max(f.land.grid.fill[lc] - f.land.grid.z[lc], 0)
		seam_depth := max(stitched_depth - single_depth, 0)
		max_border_hollow = max(max_border_hollow, seam_depth)
		if seam_depth > 2.0 do border_hollows_gt2 += 1
	}
	fmt.printfln("cluster (%d,%d)..(%d,%d) elev %.0f..%.0f m (%.2f s total): border seam hollows >2 m = %d (max seam %.2f m, raw %.2f m)",
		tx0, tz0, tx0 + 1, tz0 + 1, z_min, z_max, total_sec, border_hollows_gt2, max_border_hollow, max_raw_hollow)
	testing.expect_value(t, border_hollows_gt2, 0)

	// 3. Cross-border height step p50/p95/p99/max vs interior max at the same macro slope bin.
	SLOPE_BINS :: 4
	bin_of :: proc(s: f32) -> int {
		if s < 0.05 do return 0
		if s < 0.15 do return 1
		if s < 0.30 do return 2
		return 3
	}
	border_steps: [SLOPE_BINS][dynamic]f32
	interior_max: [SLOPE_BINS]f32
	all_border: [dynamic]f32
	defer {
		for i in 0..<SLOPE_BINS do delete(border_steps[i])
		delete(all_border)
	}
	x_lo_w, z_lo_w := f64(tx0)*TILE_CORE, f64(tz0)*TILE_CORE
	for y in 0..<FULL_N do for x in 0..<FULL_N - 1 {
		c0, c1 := y*FULL_N + x, y*FULL_N + x + 1
		if ssea[c0] || ssea[c1] do continue
		dz := abs(sz[c1] - sz[c0])
		wx := x_lo_w + f64(x + 1)*LAND_CELL
		wz := z_lo_w + (f64(y) + 0.5)*LAND_CELL
		b := bin_of(continent_ground(wx, wz).slope)
		if x == CORE_N - 1 {
			append(&border_steps[b], dz)
			append(&all_border, dz)
		} else {
			interior_max[b] = max(interior_max[b], dz)
		}
	}
	for y in 0..<FULL_N - 1 do for x in 0..<FULL_N {
		c0, c1 := y*FULL_N + x, (y + 1)*FULL_N + x
		if ssea[c0] || ssea[c1] do continue
		dz := abs(sz[c1] - sz[c0])
		wx := x_lo_w + (f64(x) + 0.5)*LAND_CELL
		wz := z_lo_w + f64(y + 1)*LAND_CELL
		b := bin_of(continent_ground(wx, wz).slope)
		if y == CORE_N - 1 {
			append(&border_steps[b], dz)
			append(&all_border, dz)
		} else {
			interior_max[b] = max(interior_max[b], dz)
		}
	}
	pct :: proc(s: []f32, p: f32) -> f32 {
		if len(s) == 0 do return 0
		return s[clamp(int(f32(len(s) - 1)*p), 0, len(s) - 1)]
	}
	slice.sort(all_border[:])
	fmt.printfln("cross-border 16 m steps (n=%d): p50=%.2f m, p95=%.2f m, p99=%.2f m, max=%.2f m",
		len(all_border), pct(all_border[:], 0.50), pct(all_border[:], 0.95), pct(all_border[:], 0.99), pct(all_border[:], 1.0))
	for b in 0..<SLOPE_BINS {
		if len(border_steps[b]) == 0 do continue
		slice.sort(border_steps[b][:])
		p99, bmax := pct(border_steps[b][:], 0.99), pct(border_steps[b][:], 1.0)
		fmt.printfln("  slope bin %d (n=%d): border p50=%.2f p95=%.2f p99=%.2f max=%.2f m vs interior max=%.2f m",
			b, len(border_steps[b]), pct(border_steps[b][:], 0.50), pct(border_steps[b][:], 0.95), p99, bmax, interior_max[b])
		testing.expect(t, p99 <= interior_max[b] + 0.01)
		testing.expect(t, bmax <= interior_max[b] + 0.01)
	}

	// Also measure continuous Steffen `land_at` jump directly across the shared border line (x = border ± 0.01 m).
	steffen_jumps := make([dynamic]f32)
	defer delete(steffen_jumps)
	x_mid_w, z_mid_w := f64(tx0 + 1)*TILE_CORE, f64(tz0 + 1)*TILE_CORE
	for qz in 0..<2 {
		fa, fb := &tiles_a[qz*2 + 0], &tiles_a[qz*2 + 1]
		for k in 0..<CORE_N {
			wz := f64(tz0 + i32(qz))*TILE_CORE + (f64(k) + 0.5)*LAND_CELL
			bound(fa)
			za := land_at(land.z[0], land.n, x_mid_w - 0.01 - f64(region.origin.x), wz - f64(region.origin.y))
			bound(fb)
			zb := land_at(land.z[0], land.n, x_mid_w + 0.01 - f64(region.origin.x), wz - f64(region.origin.y))
			append(&steffen_jumps, abs(za - zb))
		}
	}
	for qx in 0..<2 {
		fa, fb := &tiles_a[qx], &tiles_a[2 + qx]
		for k in 0..<CORE_N {
			wx := f64(tx0 + i32(qx))*TILE_CORE + (f64(k) + 0.5)*LAND_CELL
			bound(fa)
			za := land_at(land.z[0], land.n, wx - f64(region.origin.x), z_mid_w - 0.01 - f64(region.origin.y))
			bound(fb)
			zb := land_at(land.z[0], land.n, wx - f64(region.origin.x), z_mid_w + 0.01 - f64(region.origin.y))
			append(&steffen_jumps, abs(za - zb))
		}
	}
	slice.sort(steffen_jumps[:])
	fmt.printfln("continuous land_at border discontinuity (n=%d): p50=%.4f m, p95=%.4f m, p99=%.4f m, max=%.4f m",
		len(steffen_jumps), pct(steffen_jumps[:], 0.50), pct(steffen_jumps[:], 0.95), pct(steffen_jumps[:], 0.99), pct(steffen_jumps[:], 1.0))

	// 4. River continuity across shared borders + zero spurious Mouth features on internal ONWARD exits.
	spurious_mouths := 0
	for i in 0..<4 {
		f := &tiles_a[i]
		g := f.land.grid
		for feat in f.region.features do if feat.kind == .Mouth {
			bound(f)
			c := land_cell(feat.at.x, feat.at.y)
			cx, cz := c%g.n, c/g.n
			has_sea := false
			for o in OFFSETS {
				nx, nz := cx + o.x, cz + o.y
				if nx >= 0 && nz >= 0 && nx < g.n && nz < g.n && g.sea[nz*g.n + nx] do has_sea = true
			}
			if !has_sea do spurious_mouths += 1
		}
	}
	testing.expect_value(t, spurious_mouths, 0)

	// Inspect major rivers crossing the shared core borders (handling 8-connected diagonal steps across the rim).
	river_crossings := 0
	max_river_flow := f32(0)
	max_stage_step := f32(0)
	max_flow_ratio_err := f32(0)
	max_area_ratio_err := f32(0)
	check_river_border :: proc(fa, fb: ^Formed, base_x, base_z: f64, vertical: bool, crossings: ^int, max_q, max_stage, max_qerr, max_aerr: ^f32) {
		CORE_N :: TILE_CORE/LAND_CELL
		for k in 0..<CORE_N {
			wx_a := base_x - 8 if vertical else base_x + (f64(k) + 0.5)*LAND_CELL
			wz_a := base_z + (f64(k) + 0.5)*LAND_CELL if vertical else base_z - 8
			bound(fa)
			ca := land_cell(wx_a - f64(region.origin.x), wz_a - f64(region.origin.y))
			qa, aa := land.flow[ca], land.grid.area[ca]
			if qa < 2.0 do continue
			// Match against the 8-connected neighbour [k-1..k+1] on the far side of the shared border.
			bound(fb)
			best_qb, best_ab := f32(0), f32(0)
			for dk in -1..=1 {
				kk := clamp(k + dk, 0, CORE_N - 1)
				wx_b := base_x + 8 if vertical else base_x + (f64(kk) + 0.5)*LAND_CELL
				wz_b := base_z + (f64(kk) + 0.5)*LAND_CELL if vertical else base_z + 8
				cb := land_cell(wx_b - f64(region.origin.x), wz_b - f64(region.origin.y))
				if land.flow[cb] > best_qb {
					best_qb, best_ab = land.flow[cb], land.grid.area[cb]
				}
			}
			if best_qb >= 2.0 {
				// Compare stage at the EXACT SAME world point on the shared border (eliminating the river's
				// own natural 16 m downhill slope on steep mountain canyons).
				wx_m := base_x if vertical else wx_a
				wz_m := wz_a if vertical else base_z
				bound(fa)
				sa_m, _, on_ba := belt_at(wx_m - f64(region.origin.x), wz_m - f64(region.origin.y))
				if !on_ba do sa_m = land_at(land.grid.fill, land.n, wx_m - f64(region.origin.x), wz_m - f64(region.origin.y)) - FREEBOARD
				bound(fb)
				sb_m, _, on_bb := belt_at(wx_m - f64(region.origin.x), wz_m - f64(region.origin.y))
				if !on_bb do sb_m = land_at(land.grid.fill, land.n, wx_m - f64(region.origin.x), wz_m - f64(region.origin.y)) - FREEBOARD
				crossings^ += 1
				max_q^ = max(max_q^, max(qa, best_qb))
				max_stage^ = max(max_stage^, abs(sa_m - sb_m))
				max_qerr^ = max(max_qerr^, abs(qa - best_qb)/max(qa, best_qb))
				max_aerr^ = max(max_aerr^, abs(aa - best_ab)/max(aa, best_ab))
			}
		}
	}
	for qz in 0..<2 {
		check_river_border(&tiles_a[qz*2 + 0], &tiles_a[qz*2 + 1], x_mid_w, f64(tz0 + i32(qz))*TILE_CORE, true, &river_crossings, &max_river_flow, &max_stage_step, &max_flow_ratio_err, &max_area_ratio_err)
	}
	for qx in 0..<2 {
		check_river_border(&tiles_a[qx], &tiles_a[2 + qx], f64(tx0 + i32(qx))*TILE_CORE, z_mid_w, false, &river_crossings, &max_river_flow, &max_stage_step, &max_flow_ratio_err, &max_area_ratio_err)
	}
	fmt.printfln("river crossings (>=2 m³/s): %d, peak flow=%.1f m³/s, max stage step=%.3f m, max rel flow diff=%.2f%%, max rel area diff=%.2f%%, spurious mouths=%d",
		river_crossings, max_river_flow, max_stage_step, 100*max_flow_ratio_err, 100*max_area_ratio_err, spurious_mouths)
	testing.expect(t, river_crossings >= 1)
	testing.expect(t, max_stage_step < 0.35)
	testing.expect(t, max_flow_ratio_err < 0.25)
	testing.expect(t, max_area_ratio_err < 0.25)

	// 5. Rock, soil, climate, and tree-count continuity across shared borders.
	rock_total, rock_match := 0, 0
	max_temp_diff, max_rain_diff := f32(0), f32(0)
	soil_diffs := make([dynamic]f32)
	defer delete(soil_diffs)
	for k := 4; k < CORE_N - 4; k += 4 {
		wz := f64(tz0)*TILE_CORE + (f64(k) + 0.5)*LAND_CELL
		fa, fb := &tiles_a[0], &tiles_a[1]
		bound(fa)
		pa := Point{x = x_mid_w - 0.5 - f64(region.origin.x), z = wz - f64(region.origin.y), cell = 1}
		za := land_at(land.z[0], land.n, pa.x, pa.z)
		ra := rock_in(za - 0.5, rock_base(pa.x, pa.z, 1), 0)
		ta, rna, sa := temperature_at(&pa), rain_at(&pa), land_at(land.soil, land.n, pa.x, pa.z)

		bound(fb)
		pb := Point{x = x_mid_w + 0.5 - f64(region.origin.x), z = wz - f64(region.origin.y), cell = 1}
		zb := land_at(land.z[0], land.n, pb.x, pb.z)
		rb := rock_in(zb - 0.5, rock_base(pb.x, pb.z, 1), 0)
		tb, rnb, sb := temperature_at(&pb), rain_at(&pb), land_at(land.soil, land.n, pb.x, pb.z)

		rock_total += 1
		if ra == rb do rock_match += 1
		max_temp_diff = max(max_temp_diff, abs(ta - tb))
		max_rain_diff = max(max_rain_diff, abs(rna - rnb))
		append(&soil_diffs, abs(sa - sb))
		if abs(sa - sb) >= 1 {
			fmt.printfln("soil discontinuity at %.0f, %.0f: %.3f vs %.3f m", x_mid_w, wz, sa, sb)
			for f in ([2]^Formed{fa, fb}) {
				bound(f)
				for dx in ([4]f64{-24, -8, 8, 24}) {
					c := land_cell(x_mid_w + dx - f64(region.origin.x), wz - f64(region.origin.y))
					fmt.printfln("  x%+.0f slope %.3f above %.2f soil %.2f deposit %.2f", dx, land.slope[c], land.above[c], land.soil[c], land.hydro[c].deposit)
				}
			}
		}
	}
	slice.sort(soil_diffs[:])
	soil_p50, soil_p95, soil_max := pct(soil_diffs[:], 0.50), pct(soil_diffs[:], 0.95), pct(soil_diffs[:], 1.0)
	// Tree-count continuity across the shared border overlap strip [x_mid - 24, x_mid + 24] × [z_lo + 128, z_lo + 3968].
	trees_a, trees_b: [dynamic]Tree
	defer { delete(trees_a); delete(trees_b) }
	bx0, bx1 := i32(x_mid_w) - 24, i32(x_mid_w) + 24
	bz0, bz1 := i32(z_lo_w) + 128, i32(z_lo_w) + TILE_CORE - 128
	bound(&tiles_a[0])
	trees_in(bx0 - region.origin.x, bz0 - region.origin.y, bx1 - region.origin.x, bz1 - region.origin.y, &trees_a)
	bound(&tiles_a[1])
	trees_in(bx0 - region.origin.x, bz0 - region.origin.y, bx1 - region.origin.x, bz1 - region.origin.y, &trees_b)
	tree_diff := abs(len(trees_a) - len(trees_b))
	tree_rel := f32(tree_diff)/f32(max(len(trees_a), len(trees_b), 1))
	fmt.printfln("border continuity: rock match=%d/%d (%.1f%%), max dTemp=%.3f °C, max dRain=%.1f mm/yr, dSoil p50=%.3f p95=%.3f max=%.3f m, trees overlap A=%d B=%d (diff %.1f%%)",
		rock_match, rock_total, 100*f32(rock_match)/f32(max(rock_total, 1)), max_temp_diff, max_rain_diff, soil_p50, soil_p95, soil_max, len(trees_a), len(trees_b), 100*tree_rel)
	testing.expect(t, rock_match*100 >= rock_total*95)
	testing.expect(t, max_temp_diff < 0.25)
	testing.expect(t, max_rain_diff < 120)
	testing.expect(t, soil_p95 < 0.40 && soil_max < 1.0)
	testing.expect(t, tree_rel < 0.15)

	// 6. Verify cropped array strides (including land.valley) and pure-ocean tile safety.
	for i in 0..<4 {
		bound(&tiles_a[i])
		n2 := land.n*land.n
		testing.expect_value(t, len(land.valley), n2)
		testing.expect(t, len(land.talus) == 0 || len(land.talus) == n2)
		testing.expect_value(t, len(land.slope), n2)
	}
	ocean_f := new(Formed)
	defer { tile_free(ocean_f); free(ocean_f) }
	quiet = true
	tile_form(-120, -120, {}, ocean_f, nil)
	quiet = false
	bound(ocean_f)
	testing.expect_value(t, len(land.slope), land.n*land.n)
	testing.expect_value(t, len(land.valley), land.n*land.n)
	testing.expect_value(t, len(land.rain), (land.n >> 2)*(land.n >> 2))
}

@(test)
continent_cross_tile_chunks :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	world_make()
	ensure_continent_ready()
	defer tiles_reset()

	tx0, tz0, found := pick_mountain_river_cluster()
	testing.expect(t, found)
	if !found do return

	x_border := f64(tx0 + 1)*TILE_CORE
	z_mid := f64(tz0)*TILE_CORE + f64(TILE_CORE)*0.5
	// The same distant chunk must be identical before and after the
	// local terrain and its catchment are cached.
	cold, hot := new(Columns), new(Columns)
	defer { free(cold); free(hot) }
	fx, fz := i32(x_border)/(CHUNK << FAR_LEVEL), i32(z_mid)/(CHUNK << FAR_LEVEL)
	gen_columns(FAR_LEVEL, fx, fz, cold)
	warmed := tiles_warm(x_border, z_mid, 1024)
	testing.expect(t, warmed >= 2)
	gen_columns(FAR_LEVEL, fx, fz, hot)
	testing.expect(t, cold.top == hot.top && cold.ground == hot.ground)
	testing.expect(t, cold.water == hot.water && cold.mat == hot.mat && cold.floor == hot.floor)

	// Local erosion must leave a mountain inside the drawing overlap.
	// Sample both sides of the border, including steep rock and channels.
	// The surface driving the erosion and the flight column must agree.
	worst := f32(0)
	for j in -8..=8 do for i in -8..=8 {
		x, z := x_border + f64(i*120), z_mid + f64(j*120)
		h := far_ground(x, z, 8)
		drawn := far_column(x, z, 8, FAR_LEVEL, hot, 0)
		testing.expect(t, abs(h - drawn) < 0.1)
		worst = max(worst, abs(height_in_world(x, z, 4) - drawn))
	}
	fmt.printfln("largest sampled change from 4 m to 8 m ground: %.1f m", worst)
	testing.expect(t, worst < f32(column_skirt(8)))

	// Verify refcounted acquisition finds both adjacent tiles across the shared boundary.
	sl := tile_acquire(x_border - 16, z_mid)
	sr := tile_acquire(x_border + 16, z_mid)
	testing.expect(t, sl != nil && sr != nil && sl != sr)
	testing.expect(t, sl != nil && sl.readers >= 1)
	// Local ground queries must use the same bed stack as the world
	// query and the erosion grid, even where the province changes.
	for slot in ([2]^Tile_Slot{sl, sr}) do if slot != nil {
		bound(&slot.formed)
		for dx in ([3]f64{-960, 0, 960}) {
			wx, wz := f64(region.origin.x) + dx, f64(region.origin.y)
			u := rock_base(dx, 0, 1)
			province, _ := world_rock_under(wx, wz, 1)
			testing.expect_value(t, u.prov, province)
			for y in ([3]f32{40, 800, 1700}) do testing.expect_value(t, rock_in(y, u, 0), rock_at_world(wx, wz, f64(y)))
		}
	}
	tile_release(sl)
	tile_release(sr)
	if sl != nil do testing.expect_value(t, sl.readers, i32(0))
	if sr != nil do testing.expect_value(t, sr.readers, i32(0))

	// Level-0 chunks on both sides of the exact x_border = (tx0+1)*4096 seam.
	// Chunk L owns [x_border - 32, x_border) with east border column i = P - 1 at x_border.
	// Chunk R owns [x_border, x_border + 32) with west border column i = 0 at x_border - 1.
	cx_l := i32(x_border)/CHUNK - 1
	cx_r := cx_l + 1
	cz_base := i32(z_mid)/CHUNK - 2

	col_mismatches, vox_mismatches, tree_voxels, quads_total := 0, 0, 0, 0
	for dz in i32(0)..<4 {
		cz := cz_base + dz
		cl := new(Columns)
		cr := new(Columns)
		defer { free(cl); free(cr) }
		box_l := regions_acquire_box(f64(cx_l*CHUNK - 33), f64(cz*CHUNK - 33), f64((cx_l + 1)*CHUNK + 33), f64((cz + 1)*CHUNK + 33), true)
		box_r := regions_acquire_box(f64(cx_r*CHUNK - 33), f64(cz*CHUNK - 33), f64((cx_r + 1)*CHUNK + 33), f64((cz + 1)*CHUNK + 33), true)
		defer { regions_release_box(&box_l); regions_release_box(&box_r) }
		testing.expect(t, box_l.count >= 2 && box_r.count >= 2)

		gen_columns(0, cx_l, cz, cl, 0, &box_l)
		blocks_l, y_base_l, h_l := gen_volume(cx_l, cz, cl, max(i32), min(i32), &box_l)
		defer delete(blocks_l)
		ql, pl: [dynamic]Quad
		defer { delete(ql); delete(pl) }
		_, _ = mesh_volume(blocks_l, h_l, cl, &ql, &pl, {cx_l*CHUNK - region.origin.x, y_base_l, cz*CHUNK - region.origin.y}, &box_l)
		quads_total += len(ql)

		gen_columns(0, cx_r, cz, cr, 0, &box_r)
		blocks_r, y_base_r, h_r := gen_volume(cx_r, cz, cr, max(i32), min(i32), &box_r)
		defer delete(blocks_r)
		qr, pr: [dynamic]Quad
		defer { delete(qr); delete(pr) }
		_, _ = mesh_volume(blocks_r, h_r, cr, &qr, &pr, {cx_r*CHUNK - region.origin.x, y_base_r, cz*CHUNK - region.origin.y}, &box_r)
		quads_total += len(qr)

		// Compare both shared overlap columns across the tile boundary:
		// pair 0: wx = x_border - 1 (chunk L i = CHUNK vs chunk R i = 0)
		// pair 1: wx = x_border     (chunk L i = P - 1 vs chunk R i = 1)
		for pair in ([2][2]i32{{CHUNK, 0}, {P - 1, 1}}) {
			il, ir := pair[0], pair[1]
			for j in i32(1)..<P - 1 {
				kl, kr := j*P + il, j*P + ir
				if cl.top[kl] != cr.top[kr] || cl.ground[kl] != cr.ground[kr] || cl.mat[kl] != cr.mat[kr] || cl.floor[kl] != cr.floor[kr] || cl.under[kl] != cr.under[kr] {
					col_mismatches += 1
				}
				y_lo := max(y_base_l, y_base_r)
				y_hi := min(y_base_l + h_l, y_base_r + h_r)
				for y in y_lo..<y_hi {
					ml := blocks_l[int(kl) + int(y - y_base_l)*P*P]
					mr := blocks_r[int(kr) + int(y - y_base_r)*P*P]
					if ml != mr do vox_mismatches += 1
					if is(ml, PLANT_BLOCKS) do tree_voxels += 1
				}
			}
		}
		free_all(context.temp_allocator)
	}

	// Level 1 (2 m) and Level 2 (4 m) cross-tile continuity & hung-tree deduplication.
	far_mismatches, far_crowns := 0, 0
	for lvl in ([2]i32{1, 2}) {
		s := i32(1) << u32(lvl)
		fx_l := i32(x_border)/(CHUNK*s) - 1
		fx_r := fx_l + 1
		fz := i32(z_mid)/(CHUNK*s)
		cl := new(Columns)
		cr := new(Columns)
		defer { free(cl); free(cr) }
		gen_columns(lvl, fx_l, fz, cl, 0)
		gen_columns(lvl, fx_r, fz, cr, 0)
		for pair in ([2][2]i32{{CHUNK, 0}, {P - 1, 1}}) {
			il, ir := pair[0], pair[1]
			for j in i32(1)..<P - 1 {
				kl, kr := j*P + il, j*P + ir
				if cl.top[kl] != cr.top[kr] || cl.ground[kl] != cr.ground[kr] || cl.mat[kl] != cr.mat[kr] || cl.crown[kl] != cr.crown[kr] || cl.stem[kl] != cr.stem[kr] || cl.leaf[kl] != cr.leaf[kr] || cl.bark[kl] != cr.bark[kr] {
					far_mismatches += 1
				}
				if cl.crown[kl][1] > cl.crown[kl][0] do far_crowns += 1
			}
		}
		free_all(context.temp_allocator)
	}

	fmt.printfln("cross-tile chunks across x=%.0f: L0 col_mismatches=%d, vox_mismatches=%d (tree voxels=%d, quads=%d), L1/L2 mismatches=%d (crowns=%d)",
		x_border, col_mismatches, vox_mismatches, tree_voxels, quads_total, far_mismatches, far_crowns)
	testing.expect_value(t, col_mismatches, 0)
	testing.expect_value(t, vox_mismatches, 0)
	testing.expect_value(t, far_mismatches, 0)
	testing.expect(t, quads_total > 0)
}
