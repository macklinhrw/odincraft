package main

import "core:testing"

@(test)
leaf_cover_at_rim :: proc(t: ^testing.T) {
	c: Columns
	f: [P*P]Forest_Floor
	c.forest = &f
	b := make([]Mat, 6*P*P)
	defer delete(b)
	k :: P + 1   // the corner of the chunk looks into three neighbours
	b[3*P*P], b[4*P*P] = .Birch_Leaves, .Birch_Leaves
	b[3*P*P + k] = .Alder_Leaves
	b[3*P*P + k + 1] = .Wood
	b[2*P*P + k + P] = .Birch_Leaves
	leaf_cover(b, &c, 0)
	testing.expect_value(t, f[k].roof, u8(1 + 2))
	testing.expect_value(t, f[k + 1].roof, u8(1 + 1))
	testing.expect_value(t, f[k + 2].roof, u8(1))
}

@(test)
fallen_wood_at_rim :: proc(t: ^testing.T) {
	c: Columns
	f: [P*P]Forest_Floor
	c.forest = &f
	b := make([]Mat, 2*P*P)
	defer delete(b)
	// The stump is in the next chunk. Two metres of the log lie in
	// this one, over a rock and a hole respectively.
	c.top[P], c.top[P + 1] = 1, 1
	b[P] = .Basalt
	tree := Tree{x = -2, z = 1, base = 1, kind = .Shii, form = .Fallen, height = 2, log_y = 1, fall = {1, 0}, decay = 0.5}
	fallen_blocks(b, tree, {}, &c)
	testing.expect_value(t, b[P*P + P], SPECIES[tree.kind].bark)
	testing.expect_value(t, f[P].decay, u8(51))
	testing.expect_value(t, b[P*P + P + 1], Mat.Air)
	testing.expect_value(t, f[P + 1].decay, u8(0))
}

@(test)
wood_above_flooded_cave :: proc(t: ^testing.T) {
	chunk: Chunk
	q := plant_quad(0, 0, 0, .Bracken, 0, 0, 0, {})
	wt := Water{depth = []f32{2}, roof = []bool{true}}
	testing.expect(t, !plant_drowned(&wt, &chunk, q))
	wt.roof[0] = false
	testing.expect(t, plant_drowned(&wt, &chunk, q))
}
