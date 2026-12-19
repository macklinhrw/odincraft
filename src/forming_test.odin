package main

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

// Seed 7, the start and its first neighbour. The original relief, wetness,
// stand ages and site hashes still reproduce 3f862441cd5f4a52 and 106915c577d2dabd.
// Include the climate mixes, routed water, water geometry and hollow spans too.
GOLDEN :: [2]u64{0x4b31a65c501cd14d, 0x42e342c3f8eab42b}

@(private="file")
land_hash :: proc() -> u64 {
	h := hash.fnv64a(slice.to_bytes(land.z[0]))
	h ~= hash.fnv64a(slice.to_bytes(land.wet))
	h ~= hash.fnv64a(slice.to_bytes(land.age))
	h ~= hash.fnv64a(land.community)
	h ~= hash.fnv64a(land.flora)
	h ~= hash.fnv64a(slice.to_bytes(land.mix[:]))
	h ~= hash.fnv64a(slice.to_bytes(land.flow))
	h ~= hash.fnv64a(slice.to_bytes(rivers.stream))
	h ~= hash.fnv64a(slice.to_bytes(rivers.ribbon[:]))
	h ~= hash.fnv64a(slice.to_bytes(rivers.falls[:]))
	for cave in hollows {
		h = h*16777619 ~ hash.fnv64a(slice.to_bytes(cave.span))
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
		_, deep, air := yield_at(&p)
		rain += f64(rain_at(&p))
		accounted += f64(air) + f64(deep)
		if r := g.next[c]; r >= 0 {
			testing.expect(t, land.flow[r] >= land.flow[c])
		} else {
			accounted += f64(land.flow[c])*1000*YEAR_SECONDS/f64(g.d*g.d)
		}
		if rivers.stream[c] do testing.expect(t, land.flow[c] > 0 && stream_flow(int(c)) == land.flow[c])
	}
	testing.expect(t, abs(rain - accounted) < 1e-5*rain)
	for f in region.features do if f.kind == .Mouth {
		c := land_cell(f.at.x, f.at.y)
		testing.expect(t, g.next[c] == -1 && g.area[c] >= HEAD_AREA && f.size == land.flow[c])
	}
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
	world_make()
	// The start island, formed on this thread.
	gen_init(home)
	bind(home)
	start := land_hash()
	check_drainage(t)
	check_cave_roofs(t)
	// A one-metre brook which used to round up to eight metres of dry grass.
	brook := ground(-240.5, 1011.5, 1)
	testing.expect(t, brook.water > math.round(brook.h) + SHOWN)
	// Its neighbour, formed on another thread and then again here: the same both times.
	pool := islands_form([]int{1}, 1, .Normal, false)
	thread.join_multiple(..pool)
	bind(&formed[1])
	there := land_hash()
	check_drainage(t)
	check_cave_roofs(t)
	@(static) again: Formed   // static: the bound names keep pointing at it after the test
	again.island = formed[1].island
	gen_init(&again)
	bind(&again)
	here := land_hash()
	fmt.printfln("land hashes: start %x, island 1 %x (another thread) %x (this thread)", start, there, here)
	testing.expect_value(t, here, there)
	testing.expect_value(t, [2]u64{start, there}, GOLDEN)
}
