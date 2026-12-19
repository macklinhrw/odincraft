package main

import "core:testing"

@(test)
lake_divide :: proc(t: ^testing.T) {
	// Two hollows, one dry row between them. The higher pond used to
	// take that entire row, including the lower pond's shore.
	@(static) island: Formed
	bound(&island)
	N :: 7
	region.size = N*LAND_CELL
	landslide.box = {-56, -56, 56, 56}
	a := context.temp_allocator
	g := Grid{n = N, d = LAND_CELL, z = make([]f32, N*N, a), fill = make([]f32, N*N, a),
		sea = make([]bool, N*N, a), seen = make([]bool, N*N, a), next = make([]i32, N*N, a),
		jitter = make([][2]f32, N*N, a), area = make([]f32, N*N, a)}
	defer delete(g.order)
	defer delete(g.heap.items)
	land.n, land.grid, land.z[0], land.lake = N, &g, g.z, make([]u8, N*N, a)
	defer land.grid = nil
	for &h in g.z do h = 20
	g.z[21], g.z[22], g.z[23] = 12, 8, 6
	g.z[25], g.z[26], g.z[27] = 2, 3, 5
	route(&g, trace = 0)
	testing.expect(t, g.fill[23] == 12 && g.fill[22] == 12 && g.fill[25] == 5 && g.fill[26] == 5)
	append(&region.features, Feature{kind = .Pond, level = 11.55}, Feature{kind = .Pond, level = 4.55})
	defer delete(region.features)
	land.lake[22], land.lake[23], land.lake[25], land.lake[26] = 1, 1, 2, 2
	testing.expect(t, lake_near(-6, 0) == &region.features[0] && lake_near(6, 0) == &region.features[1])
	testing.expect(t, lake_near(-16, 17) == nil)
	lakes_draw()
	defer delete(rivers.ribbon)
	deep, dry := false, false
	for v in rivers.ribbon {
		testing.expect(t, v.x <= 0 if v.y == 11.55 else v.x >= 0)
		testing.expect(t, v.w >= 2)
		if v.x == -16 && v.z == 0 && abs(v.w - 2 - 5.55) < 1e-4 do deep = true
		if v.x == 0 && v.w == 2 do dry = true
	}
	testing.expect(t, deep && dry)
}

@(test)
lake_sediment :: proc(t: ^testing.T) {
	// A flat bed, fed from the left. The shoal uses the same supply as
	// the fines that reach the opposite shore.
	z, load := [5]f32{}, [5]f32{}
	g := Grid{n = 5, d = LAND_CELL, z = z[:], load = load[:]}
	cells := [5]i32{0, 1, 2, 3, 4}
	@(static) island: Formed
	bound(&island)
	region.size = 5*LAND_CELL
	testing.expect(t, !lake_silt(&g, cells[:], 10, 15*LAND_CELL*LAND_CELL, 0, 1e6))
	total: f32
	for h in z do total += h
	testing.expect(t, abs(total - 15) < 1e-4 && z[0] > z[1] && z[1] > z[4] && z[4] > 0)
	testing.expect(t, lake_silt(&g, cells[:], 10, 50*LAND_CELL*LAND_CELL, 0, 1e6))
	for h in z do testing.expect_value(t, h, f32(10))
}

@(test)
bay_sediment :: proc(t: ^testing.T) {
	// A sheltered pocket round the mouth, with an isolated cell beyond
	// a headland. Diagonal water takes less silt than the same row.
	N :: 9
	a := context.temp_allocator
	g := Grid{n = N, d = LAND_CELL, z = make([]f32, N*N, a), fill = make([]f32, N*N, a),
		sea = make([]bool, N*N, a), reached = make([]i32, N*N, a), jitter = make([][2]f32, N*N, a)}
	defer delete(g.heap.items)
	for c in ([5]int{41, 50, 42, 51, 44}) do g.sea[c], g.z[c] = true, -5
	g.open = sea_table(&g)
	bed := make([dynamic]Deposit, a)
	bay_fill(&g, 40, 6*LAND_CELL*LAND_CELL, 4, {}, &bed)
	testing.expect(t, g.z[41] > g.z[50] && g.z[50] > g.z[42] && g.z[42] > -5)
	testing.expect_value(t, g.z[44], f32(-5))
	total: f32
	for h, c in g.z do if g.sea[c] do total += h + 5
	testing.expect(t, abs(total - 6) < 1e-3)
}

@(test)
submerged_mouth :: proc(t: ^testing.T) {
	// The beach can close over the last stretch of a mouth. Keep a
	// channel through the beach and leave the deeper sea floor alone.
	@(static) island: Formed
	bound(&island)
	region.size = BUCKET
	rivers.side = 1
	rivers.buckets = make([][dynamic]i32, 1, context.temp_allocator)
	append(&rivers.buckets[0], 0)
	defer delete(rivers.buckets[0])
	append(&rivers.segments, Segment{a = {-8, 0}, b = {8, 0}, bank_a = MOUTH_BANK, bank_b = MOUTH_BANK,
		half_a = 2, half_b = 2, bed_a = 4, bed_b = 4})
	defer delete(rivers.segments)
	site: Ground
	shoal, _, _ := river_cut(1, 0, 0, 1, &site)
	testing.expect(t, shoal < -0.5)
	deep, gravel, _ := river_cut(-6, 0, 0, 4, &site)
	testing.expect(t, deep == -6 && !gravel)
}
