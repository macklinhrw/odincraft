package main

import "core:testing"

// A stream must reach its junction by faces. A dry path alongside it
// must not make two disconnected pools pass that test. The opening has
// a step out on the far bank, with only one metre of ground taken off.
@(test)
passage_junction :: proc(t: ^testing.T) {
	N :: 22
	h := Hollow{w = N, span = make([][3]i16, N*N), stage = make([]f32, N*N)}
	defer { delete(h.span); delete(h.stage) }
	for &s in h.span do s[2] = 12
	for z in 2..=18 do for x in 2..=18 {
		i := z*N + x
		h.span[i] = {5, 9, 12}
		if z == 8 || x == 10 && z > 8 do h.stage[i] = 5.5
		if z == 2 && x <= 11 do h.span[i] = {5, 6, 6}
	}
	h.span[N + 5][2] = 6
	path := [3]Section{{p = {2,8}}, {p = {18,8}}, {p = {10,18}}}
	index, ok := passage_check(h, path[:])
	testing.expect(t, ok)
	testing.expect_value(t, index, 2*N + 5)
	h.stage[9*N + 10] = 0
	_, connected := passage_check(h, path[:])
	testing.expect(t, !connected)
	h.stage[9*N + 10] = 5.5
	h.span[N + 5][2] = 7
	_, reachable := passage_check(h, path[:])
	testing.expect(t, !reachable)
}

// A dry roof over the same bed still carries surface water normally.
// At an exact metre of stage, the top wet block lies just below it.
@(test)
passage_water_floor :: proc(t: ^testing.T) {
	blocks := make([]Mat, 11*P*P)
	defer delete(blocks)
	for y in 0..<10 do if y < 4 || y >= 8 do blocks[P + 1 + y*P*P] = .Limestone
	dry, over := column_floor(blocks, 11, 0, 0, 0)
	testing.expect_value(t, dry, f32(10))
	testing.expect(t, !over)
	for supply in ([3]f32{4.6, 5, 8}) {
		wet, roof := column_floor(blocks, 11, 0, 0, 0, supply)
		testing.expect_value(t, wet, f32(4))
		testing.expect(t, roof)
	}
	blocks[P + 1 + 4*P*P] = .Limestone
	sealed, _ := column_floor(blocks, 11, 0, 0, 0, 4.6)
	testing.expect_value(t, sealed, f32(10))
}
