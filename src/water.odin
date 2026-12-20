package main

import "base:intrinsics"
import "core:math"
import "core:simd"
import "core:slice"
import sdl "vendor:sdl3"

// Water near the player. Every column of the block volume holds a depth of water standing
// on its ground. Each step, water crosses each edge from the higher surface to the lower,
// faster the bigger the drop, so it runs downhill, settles level in hollows and pours
// into anything dug beside it.
//
// The land's own water is where it comes from. A column the generator says is river is
// held at the river's level, and a sea column at sea level, both ways. So a breached bank lets the river out and the river keeps coming,
// while water with no supply behind it slowly sinks away.
//
// The columns live in a square window that wraps around: a column's place in the arrays
// is its world position modulo the window, so the window follows the player without any
// data moving. Chunks that are loaded own their part of it; the rest is wall.

WATER_N    :: 1024              // columns across the window
WATER_SPAN :: WATER_N/CHUNK     // chunks across the window
WATER_STEP :: 1.0/30            // seconds per step
RUN        :: 1.8               // metres a second water runs down a drop of one in one: a front a walker can watch come
DRY_UP     :: 0.004             // metres a second a puddle with no supply sinks away
SHOWN      :: 0.015             // water shallower than this is not drawn
CALM       :: [4]f32{0, 0, 10, 0}   // the corners of calm sea's quads (water_scan_chunk): still, deep and level
WALL       :: 1e6

#assert(WATER_N % CHUNK == 0)
#assert(CHUNK == 32)

@(private="file")
F4 :: #simd[4]f32
@(private="file")
F8 :: #simd[8]f32
@(private="file")
U8 :: #simd[8]u32
@(private="file")
B8 :: #simd[8]u8

@(private="file")
EDGE_W :: u8(1 << 0)   // -X (lx = 0)
@(private="file")
EDGE_E :: u8(1 << 1)   // +X (lx = CHUNK - 1)
@(private="file")
EDGE_N :: u8(1 << 2)   // -Z (lz = 0)
@(private="file")
EDGE_S :: u8(1 << 3)   // +Z (lz = CHUNK - 1)

// One piece of water surface: four corners, and at each corner how the water is moving,
// how deep it is and how broken it is.
Water_Quad :: struct {
	p:    [4][3]f32,   // x and z from the chunk's corner, y in the world
	more: [4][4]f32,   // flow x and z in metres a second, depth, and 0 for level water to 1 for falling
}
#assert(size_of(Water_Quad) == 112)

Water_Piece :: struct {
	chunk: ^Chunk,
	first: int,
	count: int,
}

Water :: struct {
	floor:          []f32,    // top of the ground in each column; WALL where no chunk is loaded
	depth:          []f32,
	hold:           []f32,    // level of the river or sea the generator put here, or NO_WATER
	sea:            []bool,
	still:          []bool,   // a lake or pond: it starts full and is neither topped up nor dried, so a breach drains it
	roof:           []bool,   // under a roof of rock, where the sky is not mirrored
	flow_x, flow_z: []f32,    // depth that crossed to the +x and +z neighbour in the last step
	before, shown:  []f32,    // depth a step ago, and when the surface was last built
	chunks:         [WATER_SPAN*WATER_SPAN]^Chunk,   // the chunk loaded in each square of the window
	awake:          [WATER_SPAN*WATER_SPAN]bool,     // something is still moving here
	wet:            [WATER_SPAN*WATER_SPAN]bool,     // there is water here
	wet_rows:       [WATER_SPAN*WATER_SPAN]u32,      // bit lz: row lz may have depth > 0, before != 0, or standing > 0
	flow_rows:      [WATER_SPAN*WATER_SPAN]u32,      // bit lz: row lz may have non-zero flow_x or flow_z
	shown_rows:     [WATER_SPAN*WATER_SPAN]u32,      // bit lz: row lz may have non-zero shown depth
	has_sea:        [WATER_SPAN*WATER_SPAN]bool,     // chunk contains at least one sea column
	has_still:      [WATER_SPAN*WATER_SPAN]bool,     // chunk contains at least one still (lake/pond) column
	all_sea:        [WATER_SPAN*WATER_SPAN]bool,     // every column is deep unroofed sea (candidate for all_calm)
	calm_rest:      [WATER_SPAN*WATER_SPAN]bool,     // verified all-calm sea chunk at rest, unedited since scan
	stale:          [WATER_SPAN*WATER_SPAN]bool,     // the surface no longer matches the water
	refresh:        [WATER_SPAN*WATER_SPAN]bool,     // rebuild after first solving newly opened edges
	unbuilt:        [WATER_SPAN*WATER_SPAN]bool,     // loaded, and its surface has not been built yet
	turn:           int,      // where the next round of rebuilding starts
	behind:         f64,      // seconds of stepping owed
	mask:           ^sdl.GPUTexture,   // which squares have simulated water drawn, for the far water to give way to
	mask_stale:     bool,
	ver:            int,               // incremented whenever any water/plant GPU span or calm state changes
	quad_scratch:   [dynamic]Water_Quad,
	piece_scratch:  [dynamic]Water_Piece,
	work_scratch:   [dynamic]^Chunk,
	moved_scratch:  [dynamic]u32,
	edge_scratch:   [dynamic]u8,
}

water_cell :: #force_inline proc(x, z: i32) -> int {
	return int(x & (WATER_N - 1)) + int(z & (WATER_N - 1))*WATER_N
}

water_slot :: #force_inline proc(cx, cz: i32) -> int {
	return int(cx & (WATER_SPAN - 1)) + int(cz & (WATER_SPAN - 1))*WATER_SPAN
}

@(private="file")
load_f8 :: #force_inline proc(s: []f32, idx: int) -> F8 {
	return intrinsics.unaligned_load((^F8)(&s[idx]))
}

@(private="file")
store_f8 :: #force_inline proc(s: []f32, idx: int, v: F8) {
	intrinsics.unaligned_store((^F8)(&s[idx]), v)
}

@(private="file")
load_b8_mask :: #force_inline proc(s: []bool, idx: int) -> U8 {
	b := intrinsics.unaligned_load((^B8)(&s[idx]))
	return simd.lanes_ne(cast(U8)b, U8(0))
}

@(private="file")
mask8_bits :: #force_inline proc(m: U8) -> u32 {
	when ODIN_ARCH == .arm64 {
		return simd.reduce_add_bisect(simd.bit_and(m, U8{1, 2, 4, 8, 16, 32, 64, 128}))
	} else {
		return u32(transmute(u8)simd.extract_msbs(m))
	}
}

water_init :: proc(wt: ^Water, dev: ^sdl.GPUDevice) {
	n :: WATER_N*WATER_N
	// Stagger the 4 MB arrays by 256 bytes (4 cache lines) so rows at the same
	// 4 KB page offset across arrays do not contend for the same L1 cache sets
	// or trigger 4K aliasing stalls.
	S :: 64
	fbuf := make([]f32, 7*n + 6*S)
	wt.floor  = fbuf[0*n + 0*S : 1*n + 0*S]
	wt.depth  = fbuf[1*n + 1*S : 2*n + 1*S]
	wt.hold   = fbuf[2*n + 2*S : 3*n + 2*S]
	wt.flow_x = fbuf[3*n + 3*S : 4*n + 3*S]
	wt.flow_z = fbuf[4*n + 4*S : 5*n + 4*S]
	wt.before = fbuf[5*n + 5*S : 6*n + 5*S]
	wt.shown  = fbuf[6*n + 6*S : 7*n + 6*S]
	bbuf := make([]bool, 3*n + 2*256)
	wt.sea   = bbuf[0*n + 0*256 : 1*n + 0*256]
	wt.still = bbuf[1*n + 1*256 : 2*n + 1*256]
	wt.roof  = bbuf[2*n + 2*256 : 3*n + 2*256]
	slice.fill(wt.floor, WALL)
	wt.mask = sdl.CreateGPUTexture(dev, {
		type = .D2, format = .R8_UNORM, usage = {.SAMPLER},
		width = WATER_SPAN, height = WATER_SPAN, layer_count_or_depth = 1, num_levels = 1,
	})
	wt.mask_stale = true
}

// Top of the ground in a column of a chunk's blocks: the highest block that is not part
// of a tree, or where the sea or a cave stream runs under rock, the floor beneath it. Water lies on
// this, and under any crown.
column_floor :: proc(blocks: []Mat, h, y_base, x, z: i32, supply := f32(NO_WATER)) -> (floor: f32, roofed: bool) {
	P2 :: P*P
	col := int(x + 1) + int(z + 1)*P
	level := i32(math.ceil(max(supply, SEA_SURFACE))) - 1 - y_base
	idx := col + int(h - 1)*P2
	for y := h - 1; y >= 0; y -= 1 {
		m := blocks[idx]
		idx -= P2
		if m == .Air || is(m, PLANT_BLOCKS) do continue
		if y > level && level >= 0 && blocks[col + int(level)*P2] == .Air {
			fidx := col + int(level)*P2
			for f := level; f >= 0; f -= 1 {
				if blocks[fidx] != .Air do return f32(y_base + f + 1), true
				fidx -= P2
			}
		}
		return f32(y_base + y + 1), false
	}
	return f32(y_base), false
}

water_wake :: proc(wt: ^Water, cx, cz: i32, changed := false) {
	for dz in i32(-1)..=1 do for dx in i32(-1)..=1 {
		s := water_slot(cx + dx, cz + dz)
		if wt.chunks[s] == nil do continue
		wt.awake[s] = true
		if changed {
			wt.refresh[s] = true
			wt.calm_rest[s] = false
			wt.all_sea[s] = false
		}
	}
}

@(private="file")
cell_calm_level :: #force_inline proc(wt: ^Water, j: int) -> bool {
	f, d := wt.floor[j], wt.depth[j]
	if d == 0 && f >= SEA_SURFACE do return true
	return wt.sea[j] && d > SHOWN && !wt.roof[j] && abs(f + d - SEA_SURFACE) <= 0.001 && abs(wt.flow_x[j]) <= 1e-4 && abs(wt.flow_z[j]) <= 1e-4
}

// Whether every cell on chunk (cx, cz)'s shared border or corner facing neighbour (cx+dx, cz+dz)
// satisfies cell_calm_ok (the exact halo predicate of water_scan_chunk).
@(private="file")
chunk_border_calm_ok :: proc(wt: ^Water, cx, cz, dx, dz: i32) -> bool {
	bx := int(cx & (WATER_SPAN - 1))*CHUNK
	bz := int(cz & (WATER_SPAN - 1))*CHUNK
	if dx != 0 && dz != 0 {
		lx := 0 if dx < 0 else CHUNK - 1
		lz := 0 if dz < 0 else CHUNK - 1
		return cell_calm_ok(wt, (bz + lz)*WATER_N + bx + lx)
	}
	if dx != 0 {
		lx := 0 if dx < 0 else CHUNK - 1
		for lz in 0..<CHUNK do if !cell_calm_ok(wt, (bz + lz)*WATER_N + bx + lx) do return false
		return true
	}
	lz := 0 if dz < 0 else CHUNK - 1
	row := (bz + lz)*WATER_N + bx
	for lx in 0..<CHUNK do if !cell_calm_ok(wt, row + lx) do return false
	return true
}

// Whether every cell on chunk (cx, cz)'s shared cardinal border facing (cx+dx, cz+dz)
// is calm-sea compatible AND produces zero net depth change with calm sea at SEA_SURFACE.
@(private="file")
chunk_border_calm_level :: proc(wt: ^Water, cx, cz, dx, dz: i32) -> bool {
	bx := int(cx & (WATER_SPAN - 1))*CHUNK
	bz := int(cz & (WATER_SPAN - 1))*CHUNK
	if dx != 0 {
		lx := 0 if dx < 0 else CHUNK - 1
		for lz in 0..<CHUNK do if !cell_calm_level(wt, (bz + lz)*WATER_N + bx + lx) do return false
		return true
	}
	lz := 0 if dz < 0 else CHUNK - 1
	row := (bz + lz)*WATER_N + bx
	for lx in 0..<CHUNK do if !cell_calm_level(wt, row + lx) do return false
	return true
}

// Ground moved under a column. Water standing on ground that rose is pushed out.
water_set_floor :: #force_inline proc(wt: ^Water, i: int, floor: f32) {
	if floor > wt.floor[i] do wt.depth[i] = max(wt.depth[i] - (floor - wt.floor[i]), 0)
	wt.floor[i] = floor
}

// A chunk has arrived, for the first time or rebuilt after an edit.
water_load :: proc(wt: ^Water, c: ^Chunk, b: ^Built) {
	cx, cz := c.key.x, c.key.z
	s := water_slot(cx, cz)
	fresh := wt.chunks[s] != c
	wt.chunks[s] = c
	wt.calm_rest[s] = false
	bx := int(cx & (WATER_SPAN - 1))*CHUNK
	bz := int(cz & (WATER_SPAN - 1))*CHUNK
	if fresh {
		wrows: u32
		sea_any, still_any := U8(0), U8(0)
		sea_calm_all := U8(0xFFFF_FFFF)
		deep_v := F8(1.5)
		zero := F8(0)
		for lz in 0..<CHUNK {
			row := (bz + lz)*WATER_N + bx
			k := lz*CHUNK
			copy(wt.floor[row:row + CHUNK], b.floor[k:k + CHUNK])
			copy(wt.hold[row:row + CHUNK], b.hold[k:k + CHUNK])
			copy(wt.sea[row:row + CHUNK], b.sea[k:k + CHUNK])
			copy(wt.still[row:row + CHUNK], b.still[k:k + CHUNK])
			copy(wt.roof[row:row + CHUNK], b.roof[k:k + CHUNK])
			rm := U8(0)
			for lx := 0; lx < CHUNK; lx += 8 {
				d := simd.max(load_f8(b.hold, k + lx) - load_f8(b.floor, k + lx), zero)
				rm = simd.bit_or(rm, simd.lanes_gt(d, zero))
				sm := load_b8_mask(b.sea, k + lx)
				sea_any = simd.bit_or(sea_any, sm)
				still_any = simd.bit_or(still_any, load_b8_mask(b.still, k + lx))
				roof_m := load_b8_mask(b.roof, k + lx)
				sea_calm_all = simd.bit_and(sea_calm_all, simd.bit_and_not(simd.bit_and(sm, simd.lanes_ge(d, deep_v)), roof_m))
				store_f8(wt.depth, row + lx, d)
				store_f8(wt.before, row + lx, d)
				store_f8(wt.shown, row + lx, zero)
				store_f8(wt.flow_x, row + lx, zero)
				store_f8(wt.flow_z, row + lx, zero)
			}
			if simd.reduce_or(rm) != 0 do wrows |= u32(1) << u32(lz)
		}
		wt.wet_rows[s] = wrows
		wt.wet[s] = wrows != 0
		wt.has_sea[s] = simd.reduce_or(sea_any) != 0
		wt.has_still[s] = simd.reduce_or(still_any) != 0
		wt.flow_rows[s] = 0
		wt.shown_rows[s] = 0
		wt.mask_stale = true

		all_sea_calm := simd.reduce_and(sea_calm_all) != 0
		wt.all_sea[s] = all_sea_calm
		if wrows == 0 {
			// Fresh completely dry chunk: shown is already 0 and no water surface exists.
			wt.unbuilt[s] = false
			wt.stale[s] = false
			wt.refresh[s] = false
			need_self_wake := false
			for dz in i32(-1)..=1 do for dx in i32(-1)..=1 {
				if dx == 0 && dz == 0 do continue
				ns := water_slot(cx + dx, cz + dz)
				n := wt.chunks[ns]
				if n == nil || !wt.wet[ns] do continue
				cardinal := dx == 0 || dz == 0
				if wt.calm_rest[ns] || (wt.unbuilt[ns] && wt.all_sea[ns]) {
					ok := chunk_border_calm_level(wt, cx, cz, dx, dz) if cardinal else chunk_border_calm_ok(wt, cx, cz, dx, dz)
					if ok do continue
					wt.stale[ns] = true
					wt.calm_rest[ns] = false
				}
				wt.awake[ns] = true
				wt.refresh[ns] = true
				if cardinal do need_self_wake = true
			}
			wt.awake[s] = need_self_wake
		} else {
			wt.unbuilt[s] = true
			wt.stale[s] = true
			wt.refresh[s] = false
			need_self_wake := !all_sea_calm
			for dz in i32(-1)..=1 do for dx in i32(-1)..=1 {
				if dx == 0 && dz == 0 do continue
				ns := water_slot(cx + dx, cz + dz)
				n := wt.chunks[ns]
				if n == nil do continue
				cardinal := dx == 0 || dz == 0
				if !wt.wet[ns] {
					if cardinal && (!all_sea_calm || !chunk_border_calm_level(wt, n.key.x, n.key.z, -dx, -dz)) {
						wt.awake[ns] = true
						need_self_wake = true
					}
					continue
				}
				if wt.calm_rest[ns] || (wt.unbuilt[ns] && wt.all_sea[ns]) {
					ok := chunk_border_calm_level(wt, cx, cz, dx, dz) if cardinal else chunk_border_calm_ok(wt, cx, cz, dx, dz)
					if ok do continue
					wt.stale[ns] = true
					wt.calm_rest[ns] = false
				}
				wt.awake[ns] = true
				wt.refresh[ns] = true
				if cardinal && all_sea_calm && !chunk_border_calm_level(wt, n.key.x, n.key.z, -dx, -dz) {
					need_self_wake = true
				}
			}
			wt.awake[s] = need_self_wake
		}
		return
	}

	wt.all_sea[s] = false

	for lz in 0..<CHUNK {
		row := (bz + lz)*WATER_N + bx
		k := lz*CHUNK
		copy(wt.roof[row:row + CHUNK], b.roof[k:k + CHUNK])
		for lx in 0..<CHUNK do water_set_floor(wt, row + lx, b.floor[k + lx])
	}
	wt.wet_rows[s] = 0xFFFF_FFFF
	wt.wet[s] = true   // until a step finds otherwise
	wt.shown_rows[s] = 0xFFFF_FFFF
	wt.stale[s], wt.mask_stale = true, true
	water_wake(wt, cx, cz, true)
}

// Chunks whose water has not been drawn yet.
water_backlog :: proc(wt: ^Water) -> (n: int) {
	for u in wt.unbuilt do n += int(u)
	return
}

water_unload :: proc(wt: ^Water, g: ^Gpu, c: ^Chunk) {
	arena_free(&g.water_arena, c.water_span)
	c.water_span, c.water_count = {}, 0
	s := water_slot(c.key.x, c.key.z)
	if wt.chunks[s] != c do return
	was_wet := wt.wet[s]
	was_wrows := wt.wet_rows[s]
	wt.chunks[s], wt.unbuilt[s], wt.wet[s], wt.wet_rows[s], wt.flow_rows[s] = nil, false, false, 0, 0
	wt.shown_rows[s], wt.has_sea[s], wt.has_still[s], wt.all_sea[s], wt.calm_rest[s] = 0, false, false, false, false
	wt.awake[s], wt.stale[s], wt.refresh[s] = false, false, false
	bx := int(c.key.x & (WATER_SPAN - 1))*CHUNK
	bz := int(c.key.z & (WATER_SPAN - 1))*CHUNK
	wall_v, zero_v := F8(WALL), F8(0)
	for lz in 0..<CHUNK {
		row := (bz + lz)*WATER_N + bx
		for lx := 0; lx < CHUNK; lx += 8 {
			store_f8(wt.floor, row + lx, wall_v)
			store_f8(wt.depth, row + lx, zero_v)
			store_f8(wt.flow_x, row + lx, zero_v)
			store_f8(wt.flow_z, row + lx, zero_v)
		}
	}
	// Newly opened rims only affect neighbours with water (or drained still lakes whose rim
	// reverts to standing). Calm sea chunks stay calm against WALL, and dry neighbours stay dry.
	cx, cz := c.key.x, c.key.z
	if ns := water_slot(cx, cz - 1); wt.chunks[ns] != nil && !wt.calm_rest[ns] {
		if wt.has_still[ns] {
			wt.wet_rows[ns] |= u32(1) << (CHUNK - 1)
			wt.wet[ns] = true
		} else if !wt.wet[ns] && (was_wrows & 1) != 0 && (wt.flow_rows[ns] & (u32(1) << (CHUNK - 1))) != 0 {
			nbx := int(cx & (WATER_SPAN - 1))*CHUNK
			nbz := int((cz - 1) & (WATER_SPAN - 1))*CHUNK
			nrow := (nbz + CHUNK - 1)*WATER_N + nbx
			slice.zero(wt.flow_z[nrow:nrow + CHUNK])
			wt.flow_rows[ns] &~= u32(1) << (CHUNK - 1)
		}
	}
	if ss := water_slot(cx, cz + 1); wt.chunks[ss] != nil && !wt.calm_rest[ss] {
		if wt.has_still[ss] {
			wt.wet_rows[ss] |= 1
			wt.wet[ss] = true
		}
	}
	if ws := water_slot(cx - 1, cz); wt.chunks[ws] != nil && !wt.calm_rest[ws] {
		if wt.has_still[ws] {
			wt.wet_rows[ws] = 0xFFFF_FFFF
			wt.wet[ws] = true
		} else if !wt.wet[ws] && was_wet && wt.flow_rows[ws] != 0 {
			wbx := int((cx - 1) & (WATER_SPAN - 1))*CHUNK
			wbz := int(cz & (WATER_SPAN - 1))*CHUNK
			for bits := wt.flow_rows[ws]; bits != 0; bits &= bits - 1 {
				lz := int(intrinsics.count_trailing_zeros(bits))
				wt.flow_x[(wbz + lz)*WATER_N + wbx + CHUNK - 1] = 0
			}
			wt.flow_rows[ws] = 0
		}
	}
	if es := water_slot(cx + 1, cz); wt.chunks[es] != nil && !wt.calm_rest[es] {
		if wt.has_still[es] {
			wt.wet_rows[es] = 0xFFFF_FFFF
			wt.wet[es] = true
		}
	}
	for dz in i32(-1)..=1 do for dx in i32(-1)..=1 {
		if dx == 0 && dz == 0 do continue
		ns := water_slot(cx + dx, cz + dz)
		if wt.chunks[ns] == nil || wt.calm_rest[ns] || !wt.wet[ns] do continue
		wt.awake[ns] = true
		wt.refresh[ns] = true
	}
	wt.mask_stale = true
}

// A block changed at a column: find its ground again.
water_refloor :: proc(wt: ^Water, x, z: i32) {
	cx, cz := x >> CHUNK_SHIFT, z >> CHUNK_SHIFT
	s := water_slot(cx, cz)
	c := wt.chunks[s]
	if c == nil || c.key.x != cx || c.key.z != cz do return
	i := water_cell(x, z)
	floor, roofed := column_floor(c.blocks, c.h, c.y_base, x & (CHUNK - 1), z & (CHUNK - 1), wt.hold[i])
	water_set_floor(wt, i, floor)
	wt.roof[i] = roofed
	wt.wet_rows[s] |= u32(1) << u32(z & (CHUNK - 1))
	wt.wet[s] = true
	wt.all_sea[s] = false
	wt.calm_rest[s] = false
	wt.stale[s] = true
	water_wake(wt, cx, cz, true)
}

// Depth of water crossing from column a to column b in one step; negative the other way.
// Only the water above both floors can cross, and never so much that the levels pass
// each other or a column runs dry.
water_cross :: #force_inline proc(wt: ^Water, a, b: int) -> f32 {
	fa, fb := wt.floor[a], wt.floor[b]
	ha, hb := fa + wt.depth[a], fb + wt.depth[b]
	open := max(ha, hb) - max(fa, fb)
	if open <= 0.001 do return 0
	if abs(wt.hold[a] - wt.hold[b]) > FALL_MIN && wt.hold[a] > fa && wt.hold[b] > fb do return 0   // a fall: the land holds the water above it and below, and the fall carries what crosses (falls_make)
	drop := abs(ha - hb)
	donor := wt.depth[a] if ha > hb else wt.depth[b]
	amount := min(open*min(RUN*math.sqrt(drop), 3)*WATER_STEP, drop/4, donor/4)
	return amount if ha > hb else -amount
}

@(private="file")
water_cross_f8 :: #force_inline proc(da, db, fa, fb, ha, hb, open, drop, hoa, hob: F8, active: U8) -> F8 {
	is_fall := simd.bit_and(
		simd.lanes_gt(simd.abs(hoa - hob), F8(FALL_MIN)),
		simd.bit_and(simd.lanes_gt(hoa, fa), simd.lanes_gt(hob, fb)),
	)
	act := simd.bit_and_not(active, is_fall)
	if simd.reduce_or(act) == 0 do return F8(0)
	gt := simd.lanes_gt(ha, hb)
	donor := simd.select(gt, da, db)
	rate := simd.min(F8(RUN)*simd.sqrt(drop), F8(3))
	amount := simd.min(open*rate*F8(WATER_STEP), simd.min(drop*F8(0.25), donor*F8(0.25)))
	signed := simd.select(gt, amount, -amount)
	return simd.select(act, signed, F8(0))
}

water_step :: proc(wt: ^Water) {
	// Chunks where something is moving and there is water in reach. Most of the land is
	// dry hillside and is skipped via a word-wide scan of awake flags.
	clear(&wt.work_scratch)
	in_work: [WATER_SPAN*WATER_SPAN]bool
	awake_words := (cast(^[WATER_SPAN*WATER_SPAN/8]u64)&wt.awake[0])^
	for aw, wi in awake_words {
		if aw == 0 do continue
		base := wi * 8
		for b in 0..<8 {
			s := base + b
			if !wt.awake[s] do continue
			c := wt.chunks[s]
			if c == nil {
				wt.awake[s] = false
				wt.refresh[s] = false
				continue
			}
			cx, cz := c.key.x, c.key.z
			xm := int((cx - 1) & (WATER_SPAN - 1))
			x0 := int(cx & (WATER_SPAN - 1))
			xp := int((cx + 1) & (WATER_SPAN - 1))
			zm := int((cz - 1) & (WATER_SPAN - 1))*WATER_SPAN
			z0 := int(cz & (WATER_SPAN - 1))*WATER_SPAN
			zp := int((cz + 1) & (WATER_SPAN - 1))*WATER_SPAN
			near := wt.wet[z0 + x0] ||
				wt.wet[z0 + xm] || wt.wet[z0 + xp] || wt.wet[zm + x0] || wt.wet[zp + x0] ||
				wt.flow_rows[s] != 0
			if near {
				append(&wt.work_scratch, c)
				in_work[s] = true
			} else {
				wt.awake[s] = false
				wt.refresh[s] = false
			}
		}
	}
	work := wt.work_scratch[:]
	if len(work) == 0 do return

	non_zero_resize(&wt.moved_scratch, len(work))
	non_zero_resize(&wt.edge_scratch, len(work))
	moved_rows := wt.moved_scratch[:]
	edge_masks := wt.edge_scratch[:]
	slice.zero(edge_masks)
	zero := F8(0)
	open_eps := F8(0.001)
	flow_eps := F8(1e-4)

	// Pass 1: how much crosses each edge, all from the state as it stands.
	for c, ci in work {
		cx, cz := c.key.x, c.key.z
		s := water_slot(cx, cz)
		bx := int(cx & (WATER_SPAN - 1))*CHUNK
		bz := int(cz & (WATER_SPAN - 1))*CHUNK
		east_bx := (bx + CHUNK) & (WATER_N - 1)
		south_bz := (bz + CHUNK) & (WATER_N - 1)
		old_frows := wt.flow_rows[s]

		if wt.calm_rest[s] {
			// All 1024 interior cells are sea at SEA_SURFACE; only east/south edges touching
			// a non-calm chunk can produce real flux.
			new_frows: u32
			es := water_slot(cx + 1, cz)
			if wt.chunks[es] != nil && !wt.calm_rest[es] {
				for lz in 0..<CHUNK {
					zr := (bz + lz)*WATER_N
					i := zr + bx + (CHUNK - 1)
					fx := water_cross(wt, i, zr + east_bx)
					wt.flow_x[i] = fx
					if fx != 0 {
						new_frows |= u32(1) << u32(lz)
						if abs(fx) > 1e-4 do wt.stale[s] = true
					}
				}
			} else if old_frows != 0 {
				for bits := old_frows; bits != 0; bits &= bits - 1 {
					lz := int(intrinsics.count_trailing_zeros(bits))
					wt.flow_x[(bz + lz)*WATER_N + bx + (CHUNK - 1)] = 0
				}
			}
			ss := water_slot(cx, cz + 1)
			last_row := (bz + CHUNK - 1)*WATER_N + bx
			if wt.chunks[ss] != nil && !wt.calm_rest[ss] {
				south_row := south_bz*WATER_N + bx
				fnz := U8(0)
				disturbed := U8(0)
				for lx := 0; lx < CHUNK; lx += 8 {
					da := load_f8(wt.depth, last_row + lx)
					db := load_f8(wt.depth, south_row + lx)
					fa := load_f8(wt.floor, last_row + lx)
					fb := load_f8(wt.floor, south_row + lx)
					ha := fa + da
					hb := fb + db
					diff := simd.lanes_ne(ha, hb)
					fz := zero
					if simd.reduce_or(diff) != 0 {
						open := simd.max(ha, hb) - simd.max(fa, fb)
						act := simd.bit_and(diff, simd.lanes_gt(open, open_eps))
						if simd.reduce_or(act) != 0 {
							fz = water_cross_f8(da, db, fa, fb, ha, hb, open, simd.abs(ha - hb), load_f8(wt.hold, last_row + lx), load_f8(wt.hold, south_row + lx), act)
							fnz = simd.bit_or(fnz, simd.lanes_ne(fz, zero))
							disturbed = simd.bit_or(disturbed, simd.lanes_gt(simd.abs(fz), flow_eps))
						}
					}
					store_f8(wt.flow_z, last_row + lx, fz)
				}
				if simd.reduce_or(fnz) != 0 do new_frows |= u32(1) << (CHUNK - 1)
				if simd.reduce_or(disturbed) != 0 do wt.stale[s] = true
			} else if (old_frows & (u32(1) << (CHUNK - 1))) != 0 {
				slice.zero(wt.flow_z[last_row:last_row + CHUNK])
			}
			moved_rows[ci] = new_frows
			wt.flow_rows[s] = new_frows
			continue
		}

		wrows := wt.wet_rows[s]
		east_wrows := wt.wet_rows[water_slot(cx + 1, cz)]
		south_wrows := wt.wet_rows[water_slot(cx, cz + 1)]

		// Rows where either this row, its south row, or its east neighbour cell may have water.
		south_adj := (wrows >> 1) | ((south_wrows & 1) << (CHUNK - 1))
		active_rows := wrows | east_wrows | south_adj

		// Clear stale flow on rows that became completely dry.
		for clear_bits := old_frows & ~active_rows; clear_bits != 0; clear_bits &= clear_bits - 1 {
			lz := int(intrinsics.count_trailing_zeros(clear_bits))
			row := (bz + lz)*WATER_N + bx
			slice.zero(wt.flow_x[row:row + CHUNK])
			slice.zero(wt.flow_z[row:row + CHUNK])
		}

		new_frows: u32
		for bits := active_rows; bits != 0; bits &= bits - 1 {
			lz := int(intrinsics.count_trailing_zeros(bits))
			rbit := u32(1) << u32(lz)
			row := (bz + lz)*WATER_N + bx
			south_row := (bz + lz + 1)*WATER_N + bx if lz < CHUNK - 1 else south_bz*WATER_N + bx
			east_cell := (bz + lz)*WATER_N + east_bx

			if (wrows & rbit) == 0 {
				// Row itself is completely dry; only east edge (x=31) or south edge can have flux.
				if (old_frows & rbit) != 0 {
					slice.zero(wt.flow_x[row:row + CHUNK])
					if (south_adj & rbit) == 0 do slice.zero(wt.flow_z[row:row + CHUNK])
				}
				row_nz := false
				if (east_wrows & rbit) != 0 {
					i := row + (CHUNK - 1)
					if wt.depth[east_cell] > 0 {
						fx := water_cross(wt, i, east_cell)
						wt.flow_x[i] = fx
						row_nz ||= fx != 0
					}
				}
				if (south_adj & rbit) != 0 {
					fnz := U8(0)
					for lx := 0; lx < CHUNK; lx += 8 {
						db := load_f8(wt.depth, south_row + lx)
						wet_z := simd.lanes_gt(db, zero)
						if simd.reduce_or(wet_z) == 0 {
							store_f8(wt.flow_z, row + lx, zero)
							continue
						}
						fa := load_f8(wt.floor, row + lx)
						fb := load_f8(wt.floor, south_row + lx)
						hb := fb + db
						open := simd.max(fa, hb) - simd.max(fa, fb)
						drop := simd.abs(fa - hb)
						act := simd.bit_and(wet_z, simd.bit_and(simd.lanes_gt(open, open_eps), simd.lanes_gt(drop, zero)))
						fz := zero
						if simd.reduce_or(act) != 0 {
							fz = water_cross_f8(zero, db, fa, fb, fa, hb, open, drop, load_f8(wt.hold, row + lx), load_f8(wt.hold, south_row + lx), act)
							fnz = simd.bit_or(fnz, simd.lanes_ne(fz, zero))
						}
						store_f8(wt.flow_z, row + lx, fz)
					}
					row_nz ||= simd.reduce_or(fnz) != 0
				}
				if row_nz do new_frows |= rbit
				continue
			}

			row_nz := U8(0)
			for lx := 0; lx < CHUNK - 8; lx += 8 {
				da := load_f8(wt.depth, row + lx)
				db_x := load_f8(wt.depth, row + lx + 1)
				db_z := load_f8(wt.depth, south_row + lx)
				wet_a := simd.lanes_gt(da, zero)
				wet_x := simd.bit_or(wet_a, simd.lanes_gt(db_x, zero))
				wet_z := simd.bit_or(wet_a, simd.lanes_gt(db_z, zero))
				if simd.reduce_or(simd.bit_or(wet_x, wet_z)) == 0 {
					store_f8(wt.flow_x, row + lx, zero)
					store_f8(wt.flow_z, row + lx, zero)
					continue
				}
				fa := load_f8(wt.floor, row + lx)
				ha := fa + da
				fx := zero
				if simd.reduce_or(wet_x) != 0 {
					fb_x := load_f8(wt.floor, row + lx + 1)
					hb_x := fb_x + db_x
					open_x := simd.max(ha, hb_x) - simd.max(fa, fb_x)
					drop_x := simd.abs(ha - hb_x)
					act_x := simd.bit_and(wet_x, simd.bit_and(simd.lanes_gt(open_x, open_eps), simd.lanes_gt(drop_x, zero)))
					if simd.reduce_or(act_x) != 0 {
						fx = water_cross_f8(da, db_x, fa, fb_x, ha, hb_x, open_x, drop_x, load_f8(wt.hold, row + lx), load_f8(wt.hold, row + lx + 1), act_x)
						row_nz = simd.bit_or(row_nz, simd.lanes_ne(fx, zero))
					}
				}
				store_f8(wt.flow_x, row + lx, fx)
				fz := zero
				if simd.reduce_or(wet_z) != 0 {
					fb_z := load_f8(wt.floor, south_row + lx)
					hb_z := fb_z + db_z
					open_z := simd.max(ha, hb_z) - simd.max(fa, fb_z)
					drop_z := simd.abs(ha - hb_z)
					act_z := simd.bit_and(wet_z, simd.bit_and(simd.lanes_gt(open_z, open_eps), simd.lanes_gt(drop_z, zero)))
					if simd.reduce_or(act_z) != 0 {
						fz = water_cross_f8(da, db_z, fa, fb_z, ha, hb_z, open_z, drop_z, load_f8(wt.hold, row + lx), load_f8(wt.hold, south_row + lx), act_z)
						row_nz = simd.bit_or(row_nz, simd.lanes_ne(fz, zero))
					}
				}
				store_f8(wt.flow_z, row + lx, fz)
			}
			// Final 8 columns (24..31): column 31's east neighbour may wrap across WATER_N.
			lx :: CHUNK - 8
			da := load_f8(wt.depth, row + lx)
			db_x := simd.shuffle(da, F8(wt.depth[east_cell]), 1, 2, 3, 4, 5, 6, 7, 8)
			db_z := load_f8(wt.depth, south_row + lx)
			wet_a := simd.lanes_gt(da, zero)
			wet_x := simd.bit_or(wet_a, simd.lanes_gt(db_x, zero))
			wet_z := simd.bit_or(wet_a, simd.lanes_gt(db_z, zero))
			if simd.reduce_or(simd.bit_or(wet_x, wet_z)) == 0 {
				store_f8(wt.flow_x, row + lx, zero)
				store_f8(wt.flow_z, row + lx, zero)
			} else {
				fa := load_f8(wt.floor, row + lx)
				ha := fa + da
				fx := zero
				if simd.reduce_or(wet_x) != 0 {
					fb_x := simd.shuffle(fa, F8(wt.floor[east_cell]), 1, 2, 3, 4, 5, 6, 7, 8)
					hb_x := fb_x + db_x
					open_x := simd.max(ha, hb_x) - simd.max(fa, fb_x)
					drop_x := simd.abs(ha - hb_x)
					act_x := simd.bit_and(wet_x, simd.bit_and(simd.lanes_gt(open_x, open_eps), simd.lanes_gt(drop_x, zero)))
					if simd.reduce_or(act_x) != 0 {
						hoa := load_f8(wt.hold, row + lx)
						hob_x := simd.shuffle(hoa, F8(wt.hold[east_cell]), 1, 2, 3, 4, 5, 6, 7, 8)
						fx = water_cross_f8(da, db_x, fa, fb_x, ha, hb_x, open_x, drop_x, hoa, hob_x, act_x)
						row_nz = simd.bit_or(row_nz, simd.lanes_ne(fx, zero))
					}
				}
				store_f8(wt.flow_x, row + lx, fx)
				fz := zero
				if simd.reduce_or(wet_z) != 0 {
					fb_z := load_f8(wt.floor, south_row + lx)
					hb_z := fb_z + db_z
					open_z := simd.max(ha, hb_z) - simd.max(fa, fb_z)
					drop_z := simd.abs(ha - hb_z)
					act_z := simd.bit_and(wet_z, simd.bit_and(simd.lanes_gt(open_z, open_eps), simd.lanes_gt(drop_z, zero)))
					if simd.reduce_or(act_z) != 0 {
						fz = water_cross_f8(da, db_z, fa, fb_z, ha, hb_z, open_z, drop_z, load_f8(wt.hold, row + lx), load_f8(wt.hold, south_row + lx), act_z)
						row_nz = simd.bit_or(row_nz, simd.lanes_ne(fz, zero))
					}
				}
				store_f8(wt.flow_z, row + lx, fz)
			}
			if simd.reduce_or(row_nz) != 0 do new_frows |= rbit
		}
		moved_rows[ci] = new_frows
		wt.flow_rows[s] = new_frows
	}

	// Pass 2: move the water across every row whose flux was non-zero.
	for c, ci in work {
		frows := moved_rows[ci]
		if frows == 0 do continue
		cx, cz := c.key.x, c.key.z
		s := water_slot(cx, cz)
		bx := int(cx & (WATER_SPAN - 1))*CHUNK
		bz := int(cz & (WATER_SPAN - 1))*CHUNK
		east_bx := (bx + CHUNK) & (WATER_N - 1)
		south_bz := (bz + CHUNK) & (WATER_N - 1)
		east_wrows: u32

		if wt.calm_rest[s] {
			// Calm sea chunk: internal cells are all sea (Pass 3 keeps them at standing);
			// only deliver border flux into non-sea east/south neighbours.
			for bits := frows; bits != 0; bits &= bits - 1 {
				lz := int(intrinsics.count_trailing_zeros(bits))
				zr := (bz + lz)*WATER_N
				if fx31 := wt.flow_x[zr + bx + (CHUNK - 1)]; fx31 != 0 {
					ec := zr + east_bx
					if !wt.sea[ec] {
						wt.depth[ec] += fx31
						east_wrows |= u32(1) << u32(lz)
					}
				}
			}
		} else {
			mod_rows := frows | (frows << 1)
			wt.wet_rows[s] |= mod_rows
			wt.wet[s] = true
			for bits := mod_rows; bits != 0; bits &= bits - 1 {
				lz := int(intrinsics.count_trailing_zeros(bits))
				rbit := u32(1) << u32(lz)
				row := (bz + lz)*WATER_N + bx
				has_self := (frows & rbit) != 0
				has_north := lz > 0 && (frows & (rbit >> 1)) != 0
				if has_self {
					prev_fx := zero
					if has_north {
						north_row := row - WATER_N
						for lx := 0; lx < CHUNK; lx += 8 {
							d := load_f8(wt.depth, row + lx)
							fx := load_f8(wt.flow_x, row + lx)
							fz := load_f8(wt.flow_z, row + lx)
							fz_n := load_f8(wt.flow_z, north_row + lx)
							fx_w := simd.shuffle(prev_fx, fx, 7, 8, 9, 10, 11, 12, 13, 14)
							prev_fx = fx
							store_f8(wt.depth, row + lx, ((d + fx_w) + fz_n) - fx - fz)
						}
					} else {
						for lx := 0; lx < CHUNK; lx += 8 {
							d := load_f8(wt.depth, row + lx)
							fx := load_f8(wt.flow_x, row + lx)
							fz := load_f8(wt.flow_z, row + lx)
							fx_w := simd.shuffle(prev_fx, fx, 7, 8, 9, 10, 11, 12, 13, 14)
							prev_fx = fx
							store_f8(wt.depth, row + lx, (d + fx_w) - fx - fz)
						}
					}
					if fx31 := simd.extract(prev_fx, 7); fx31 != 0 {
						ec := (bz + lz)*WATER_N + east_bx
						if !wt.sea[ec] {
							wt.depth[ec] += fx31
							east_wrows |= rbit
						}
					}
				} else {
					// Only receives vertical flow from north_row inside this chunk.
					north_row := row - WATER_N
					for lx := 0; lx < CHUNK; lx += 8 {
						store_f8(wt.depth, row + lx, load_f8(wt.depth, row + lx) + load_f8(wt.flow_z, north_row + lx))
					}
				}
			}
		}
		if east_wrows != 0 {
			es := water_slot(cx + 1, cz)
			wt.wet_rows[es] |= east_wrows
			wt.wet[es] = true
			edge_masks[ci] |= EDGE_E
			if !in_work[es] && wt.chunks[es] != nil do wt.awake[es] = true
		}
		if (frows & (u32(1) << (CHUNK - 1))) != 0 {
			last_row := (bz + CHUNK - 1)*WATER_N + bx
			south_row := south_bz*WATER_N + bx
			south_nz := U8(0)
			for lx := 0; lx < CHUNK; lx += 8 {
				fz := load_f8(wt.flow_z, last_row + lx)
				not_sea := simd.bit_not(load_b8_mask(wt.sea, south_row + lx))
				eff := simd.bit_and(simd.lanes_ne(fz, zero), not_sea)
				if simd.reduce_or(eff) != 0 {
					south_nz = simd.bit_or(south_nz, eff)
					d_s := load_f8(wt.depth, south_row + lx)
					store_f8(wt.depth, south_row + lx, simd.select(eff, d_s + fz, d_s))
				}
			}
			if simd.reduce_or(south_nz) != 0 {
				ss := water_slot(cx, cz + 1)
				wt.wet_rows[ss] |= 1
				wt.wet[ss] = true
				edge_masks[ci] |= EDGE_S
				if !in_work[ss] && wt.chunks[ss] != nil do wt.awake[ss] = true
			}
		}
	}

	// Pass 3: supply and loss, and whether anything is still changing.
	dry_step := F8(DRY_UP*WATER_STEP)
	dry_min := F8(0.002)
	redraw_eps := F8(0.004)
	all_true := U8(0xFFFF_FFFF)
	all_false := U8(0)
	for c, ci in work {
		cx, cz := c.key.x, c.key.z
		s := water_slot(cx, cz)
		if wt.calm_rest[s] {
			wt.awake[s] = false
			wt.stale[s] ||= wt.refresh[s]
			wt.refresh[s] = false
			continue
		}
		wrows := wt.wet_rows[s]
		if wrows == 0 {
			wt.awake[s] = false
			wt.wet[s] = false
			wt.refresh[s] = false
			continue
		}
		west, east := wt.chunks[water_slot(cx - 1, cz)] == nil, wt.chunks[water_slot(cx + 1, cz)] == nil
		north, south := wt.chunks[water_slot(cx, cz - 1)] == nil, wt.chunks[water_slot(cx, cz + 1)] == nil
		bx := int(cx & (WATER_SPAN - 1))*CHUNK
		bz := int(cz & (WATER_SPAN - 1))*CHUNK
		max_change := zero
		redraw_mask := all_false
		already_stale := wt.stale[s]
		redraw := false
		new_wrows: u32
		rim_mask: u8
		has_sea, has_still := wt.has_sea[s], wt.has_still[s]
		has_rim := west || east || north || south

		if !has_sea && !has_still && !has_rim {
			// Fast path for interior river/land chunks: no sea, no lakes, no unloaded rim.
			for bits := wrows; bits != 0; bits &= bits - 1 {
				lz := int(intrinsics.count_trailing_zeros(bits))
				row := (bz + lz)*WATER_N + bx
				b0, b31 := wt.before[row], wt.before[row + CHUNK - 1]
				row_edge := lz == 0 || lz == CHUNK - 1
				prev_row: [4]F8 = ---
				if row_edge {
					prev_row = {load_f8(wt.before, row), load_f8(wt.before, row + 8), load_f8(wt.before, row + 16), load_f8(wt.before, row + 24)}
				}
				row_wet := all_false
				for lx := 0; lx < CHUNK; lx += 8 {
					d := load_f8(wt.depth, row + lx)
					standing := load_f8(wt.hold, row + lx) - load_f8(wt.floor, row + lx)
					before := load_f8(wt.before, row + lx)
					if simd.reduce_or(simd.bit_or(simd.lanes_gt(d, zero), simd.bit_or(simd.lanes_gt(standing, zero), simd.lanes_ne(before, zero)))) == 0 {
						if !already_stale {
							shown := load_f8(wt.shown, row + lx)
							redraw_mask = simd.bit_or(redraw_mask, simd.lanes_gt(simd.abs(shown), redraw_eps))
						}
						continue
					}
					d_sub := d - dry_step
					d_dry := simd.select(simd.lanes_lt(d_sub, dry_min), zero, d_sub)
					res := simd.select(simd.lanes_gt(d, zero), d_dry, d)
					res = simd.select(simd.lanes_gt(standing, zero), standing, res)

					max_change = simd.max(max_change, simd.abs(res - before))
					if !already_stale {
						shown := load_f8(wt.shown, row + lx)
						redraw_mask = simd.bit_or(redraw_mask, simd.lanes_gt(simd.abs(res - shown), redraw_eps))
					}
					row_wet = simd.bit_or(row_wet, simd.lanes_gt(res, zero))
					store_f8(wt.depth, row + lx, res)
					store_f8(wt.before, row + lx, res)
				}
				if !already_stale && simd.reduce_or(redraw_mask) != 0 {
					already_stale = true
					redraw = true
				}
				if wt.before[row] != b0 do rim_mask |= EDGE_W
				if wt.before[row + CHUNK - 1] != b31 do rim_mask |= EDGE_E
				if row_edge {
					ch := simd.bit_or(
						simd.bit_or(simd.lanes_ne(load_f8(wt.before, row), prev_row[0]), simd.lanes_ne(load_f8(wt.before, row + 8), prev_row[1])),
						simd.bit_or(simd.lanes_ne(load_f8(wt.before, row + 16), prev_row[2]), simd.lanes_ne(load_f8(wt.before, row + 24), prev_row[3])),
					)
					if simd.reduce_or(ch) != 0 do rim_mask |= EDGE_N if lz == 0 else EDGE_S
				}
				if simd.reduce_or(row_wet) != 0 do new_wrows |= u32(1) << u32(lz)
			}
		} else {
			west_v := U8{0xFFFF_FFFF if west else 0, 0, 0, 0, 0, 0, 0, 0}
			east_v := U8{0, 0, 0, 0, 0, 0, 0, 0xFFFF_FFFF if east else 0}
			for bits := wrows; bits != 0; bits &= bits - 1 {
				lz := int(intrinsics.count_trailing_zeros(bits))
				row := (bz + lz)*WATER_N + bx
				b0, b31 := wt.before[row], wt.before[row + CHUNK - 1]
				row_edge := lz == 0 || lz == CHUNK - 1
				prev_row: [4]F8 = ---
				if row_edge {
					prev_row = {load_f8(wt.before, row), load_f8(wt.before, row + 8), load_f8(wt.before, row + 16), load_f8(wt.before, row + 24)}
				}
				row_rim := (north && lz == 0) || (south && lz == CHUNK - 1)
				rim_first := all_true if row_rim else west_v
				rim_mid := all_true if row_rim else all_false
				rim_last := all_true if row_rim else east_v
				row_wet := all_false
				for lx := 0; lx < CHUNK; lx += 8 {
					d := load_f8(wt.depth, row + lx)
					standing := load_f8(wt.hold, row + lx) - load_f8(wt.floor, row + lx)
					before := load_f8(wt.before, row + lx)
					if simd.reduce_or(simd.bit_or(simd.lanes_gt(d, zero), simd.bit_or(simd.lanes_gt(standing, zero), simd.lanes_ne(before, zero)))) == 0 {
						if !already_stale {
							shown := load_f8(wt.shown, row + lx)
							redraw_mask = simd.bit_or(redraw_mask, simd.lanes_gt(simd.abs(shown), redraw_eps))
						}
						continue
					}
					rim_m := rim_first if lx == 0 else (rim_last if lx == CHUNK - 8 else rim_mid)
					sea_m := load_b8_mask(wt.sea, row + lx) if has_sea else all_false
					still_m := load_b8_mask(wt.still, row + lx) if has_still else all_false

					d_sub := d - dry_step
					d_dry := simd.select(simd.lanes_lt(d_sub, dry_min), zero, d_sub)
					res := simd.select(simd.lanes_gt(d, zero), d_dry, d)
					res = simd.select(simd.lanes_gt(standing, zero), standing, res)
					if has_still do res = simd.select(still_m, d, res)
					res = simd.select(simd.bit_or(sea_m, rim_m), simd.max(standing, zero), res)

					max_change = simd.max(max_change, simd.abs(res - before))
					if !already_stale {
						shown := load_f8(wt.shown, row + lx)
						redraw_mask = simd.bit_or(redraw_mask, simd.lanes_gt(simd.abs(res - shown), redraw_eps))
					}
					row_wet = simd.bit_or(row_wet, simd.lanes_gt(res, zero))
					store_f8(wt.depth, row + lx, res)
					store_f8(wt.before, row + lx, res)
				}
				if !already_stale && simd.reduce_or(redraw_mask) != 0 {
					already_stale = true
					redraw = true
				}
				if wt.before[row] != b0 do rim_mask |= EDGE_W
				if wt.before[row + CHUNK - 1] != b31 do rim_mask |= EDGE_E
				if row_edge {
					ch := simd.bit_or(
						simd.bit_or(simd.lanes_ne(load_f8(wt.before, row), prev_row[0]), simd.lanes_ne(load_f8(wt.before, row + 8), prev_row[1])),
						simd.bit_or(simd.lanes_ne(load_f8(wt.before, row + 16), prev_row[2]), simd.lanes_ne(load_f8(wt.before, row + 24), prev_row[3])),
					)
					if simd.reduce_or(ch) != 0 do rim_mask |= EDGE_N if lz == 0 else EDGE_S
				}
				if simd.reduce_or(row_wet) != 0 do new_wrows |= u32(1) << u32(lz)
			}
		}
		change := simd.reduce_max(max_change)
		wet := new_wrows != 0
		wt.awake[s] = change > 0.0002
		wt.wet_rows[s] = new_wrows
		wt.wet[s] = wet
		// Supplied columns can have the same depth before and after a
		// neighbour loads, while their velocity changed from zero.
		wt.stale[s] ||= redraw || wt.refresh[s] && wet
		wt.refresh[s] = false
		if wt.awake[s] do edge_masks[ci] |= rim_mask
	}

	// Only wake neighbours across borders that have active flux or rim depth changes
	// (plus diagonal corners when both adjacent edges are active).
	for c, ci in work {
		cx, cz := c.key.x, c.key.z
		s := water_slot(cx, cz)
		if !wt.awake[s] do continue
		emask := edge_masks[ci]
		if (emask & EDGE_W) == 0 {
			ws := water_slot(cx - 1, cz)
			if wt.chunks[ws] != nil && wt.flow_rows[ws] != 0 {
				bx := int(cx & (WATER_SPAN - 1))*CHUNK
				bz := int(cz & (WATER_SPAN - 1))*CHUNK
				wbx := (bx - 1) & (WATER_N - 1)
				for bits := wt.flow_rows[ws]; bits != 0; bits &= bits - 1 {
					lz := int(intrinsics.count_trailing_zeros(bits))
					zr := (bz + lz)*WATER_N
					if wt.flow_x[zr + wbx] != 0 && !wt.sea[zr + bx] {
						emask |= EDGE_W
						break
					}
				}
			}
		}
		if (emask & EDGE_N) == 0 {
			ns := water_slot(cx, cz - 1)
			if wt.chunks[ns] != nil && (wt.flow_rows[ns] & (u32(1) << (CHUNK - 1))) != 0 {
				bx := int(cx & (WATER_SPAN - 1))*CHUNK
				bz := int(cz & (WATER_SPAN - 1))*CHUNK
				nrow := ((bz - 1) & (WATER_N - 1))*WATER_N + bx
				crow := bz*WATER_N + bx
				for lx := 0; lx < CHUNK; lx += 8 {
					fz := load_f8(wt.flow_z, nrow + lx)
					not_sea := simd.bit_not(load_b8_mask(wt.sea, crow + lx))
					if simd.reduce_or(simd.bit_and(simd.lanes_ne(fz, zero), not_sea)) != 0 {
						emask |= EDGE_N
						break
					}
				}
			}
		}
		if emask == 0 do continue
		if (emask & EDGE_W) != 0 do if ns := water_slot(cx - 1, cz); wt.chunks[ns] != nil do wt.awake[ns] = true
		if (emask & EDGE_E) != 0 do if ns := water_slot(cx + 1, cz); wt.chunks[ns] != nil do wt.awake[ns] = true
		if (emask & EDGE_N) != 0 do if ns := water_slot(cx, cz - 1); wt.chunks[ns] != nil do wt.awake[ns] = true
		if (emask & EDGE_S) != 0 do if ns := water_slot(cx, cz + 1); wt.chunks[ns] != nil do wt.awake[ns] = true
		if (emask & (EDGE_W | EDGE_N)) == (EDGE_W | EDGE_N) do if ns := water_slot(cx - 1, cz - 1); wt.chunks[ns] != nil do wt.awake[ns] = true
		if (emask & (EDGE_E | EDGE_N)) == (EDGE_E | EDGE_N) do if ns := water_slot(cx + 1, cz - 1); wt.chunks[ns] != nil do wt.awake[ns] = true
		if (emask & (EDGE_W | EDGE_S)) == (EDGE_W | EDGE_S) do if ns := water_slot(cx - 1, cz + 1); wt.chunks[ns] != nil do wt.awake[ns] = true
		if (emask & (EDGE_E | EDGE_S)) == (EDGE_E | EDGE_S) do if ns := water_slot(cx + 1, cz + 1); wt.chunks[ns] != nil do wt.awake[ns] = true
	}
}

@(private="file")
cell_calm_ok :: #force_inline proc(wt: ^Water, j: int) -> bool {
	f, d := wt.floor[j], wt.depth[j]
	if f == WALL || (d <= SHOWN && f >= SEA_SURFACE - 0.05) do return true
	return d > SHOWN && !wt.roof[j] && abs(f + d - SEA_SURFACE) <= 0.001 && abs(wt.flow_x[j]) <= 1e-4 && abs(wt.flow_z[j]) <= 1e-4
}

// Scan one chunk's columns once: copy depth into shown, build the wet (depth > SHOWN) bitmask,
// and compute the calm-sea bitmask via separable 3x3 erosion over the 34x34 neighbourhood.
@(private="file")
water_scan_chunk :: proc(wt: ^Water, c: ^Chunk, s: int) -> (shown_row, calm_row: [CHUNK]u32, any_shown, any_calm, all_calm: bool) {
	bx := int(c.key.x & (WATER_SPAN - 1))*CHUNK
	bz := int(c.key.z & (WATER_SPAN - 1))*CHUNK
	shown_v := F8(SHOWN)
	zero := F8(0)
	wrows := wt.wet_rows[s]
	old_srows := wt.shown_rows[s]
	any_shown_bits: u32

	// Clear shown on rows that dried up since the previous scan.
	for clear_bits := old_srows & ~wrows; clear_bits != 0; clear_bits &= clear_bits - 1 {
		lz := int(intrinsics.count_trailing_zeros(clear_bits))
		row := (bz + lz)*WATER_N + bx
		slice.zero(wt.shown[row:row + CHUNK])
	}
	if wrows == 0 {
		wt.shown_rows[s] = 0
		return {}, {}, false, false, false
	}

	if !wt.has_sea[s] {
		new_srows: u32
		for bits := wrows; bits != 0; bits &= bits - 1 {
			lz := int(intrinsics.count_trailing_zeros(bits))
			row := (bz + lz)*WATER_N + bx
			s_bits: u32
			nz := U8(0)
			for lx := 0; lx < CHUNK; lx += 8 {
				d := load_f8(wt.depth, row + lx)
				store_f8(wt.shown, row + lx, d)
				nz = simd.bit_or(nz, simd.lanes_gt(d, zero))
				s_bits |= mask8_bits(simd.lanes_gt(d, shown_v)) << u32(lx)
			}
			shown_row[lz] = s_bits
			any_shown_bits |= s_bits
			if simd.reduce_or(nz) != 0 do new_srows |= u32(1) << u32(lz)
		}
		wt.shown_rows[s] = new_srows
		return shown_row, {}, any_shown_bits != 0, false, false
	}

	deep_v := F8(1.5)
	sea_deep_row: [CHUNK]u32
	any_sea_bits: u32
	new_srows: u32
	for bits := wrows; bits != 0; bits &= bits - 1 {
		lz := int(intrinsics.count_trailing_zeros(bits))
		row := (bz + lz)*WATER_N + bx
		s_bits, d_bits: u32
		nz := U8(0)
		for lx := 0; lx < CHUNK; lx += 8 {
			d := load_f8(wt.depth, row + lx)
			store_f8(wt.shown, row + lx, d)
			nz = simd.bit_or(nz, simd.lanes_gt(d, zero))
			s_bits |= mask8_bits(simd.lanes_gt(d, shown_v)) << u32(lx)
			sea_m := load_b8_mask(wt.sea, row + lx)
			d_bits |= mask8_bits(simd.bit_and(sea_m, simd.lanes_ge(d, deep_v))) << u32(lx)
		}
		shown_row[lz] = s_bits
		sea_deep_row[lz] = d_bits
		any_shown_bits |= s_bits
		any_sea_bits |= d_bits
		if simd.reduce_or(nz) != 0 do new_srows |= u32(1) << u32(lz)
	}
	wt.shown_rows[s] = new_srows
	if any_shown_bits == 0 do return {}, {}, false, false, false
	if any_sea_bits == 0 do return shown_row, {}, true, false, false

	west_x := (bx - 1) & (WATER_N - 1)
	east_x := (bx + CHUNK) & (WATER_N - 1)
	wall_v := F8(WALL)
	sea_v := F8(SEA_SURFACE)
	bank_v := F8(SEA_SURFACE - 0.05)
	lvl_eps := F8(0.001)
	flow_eps := F8(1e-4)

	h3: [CHUNK + 2]u32
	for rz in 0..<CHUNK + 2 {
		need := (rz >= 2 && sea_deep_row[rz - 2] != 0) ||
			(rz >= 1 && rz <= CHUNK && sea_deep_row[rz - 1] != 0) ||
			(rz < CHUNK && sea_deep_row[rz] != 0)
		if !need do continue
		z_row := ((bz - 1 + rz) & (WATER_N - 1))*WATER_N
		mid: u32
		base := z_row + bx
		for lx := 0; lx < CHUNK; lx += 8 {
			f := load_f8(wt.floor, base + lx)
			d := load_f8(wt.depth, base + lx)
			dry_le := simd.lanes_le(d, shown_v)
			is_dry_ok := simd.bit_or(simd.lanes_eq(f, wall_v), simd.bit_and(dry_le, simd.lanes_ge(f, bank_v)))
			roof_m := load_b8_mask(wt.roof, base + lx)
			fx := load_f8(wt.flow_x, base + lx)
			fz := load_f8(wt.flow_z, base + lx)
			is_wet_ok := simd.bit_and_not(
				simd.bit_and(
					simd.lanes_gt(d, shown_v),
					simd.bit_and(
						simd.lanes_le(simd.abs(f + d - sea_v), lvl_eps),
						simd.bit_and(simd.lanes_le(simd.abs(fx), flow_eps), simd.lanes_le(simd.abs(fz), flow_eps)),
					),
				),
				roof_m,
			)
			ok_m := simd.bit_or(is_dry_ok, is_wet_ok)
			mid |= mask8_bits(ok_m) << u32(lx)
		}
		ok := u64(u32(cell_calm_ok(wt, z_row + west_x))) | (u64(mid) << 1) | (u64(u32(cell_calm_ok(wt, z_row + east_x))) << (CHUNK + 1))
		h3[rz] = u32(ok & (ok >> 1) & (ok >> 2))
	}

	all_bits: u32 = 0xFFFF_FFFF
	any_calm_bits: u32
	for lz in 0..<CHUNK {
		cm := h3[lz] & h3[lz + 1] & h3[lz + 2] & sea_deep_row[lz]
		calm_row[lz] = cm
		all_bits &= cm
		any_calm_bits |= cm
	}
	return shown_row, calm_row, true, any_calm_bits != 0, all_bits == 0xFFFF_FFFF
}

// Precomputed 1/n and 2*round(4*r/n) tables for corner averaging (n in 1..4, r in 0..n).
@(private="file")
INV_N := [5]f32{0, 1, 0.5, 1.0/3.0, 0.25}
@(private="file")
ROOF_PACK := [5][5]f32{
	{0, 0, 0, 0, 0},
	{0, 8, 0, 0, 0},
	{0, 4, 8, 0, 0},
	{0, 2, 6, 8, 0},
	{0, 2, 4, 6, 8},
}

@(private="file")
Cell_Cache :: struct { top, depth, lo_y, hi_y: f32, vel: [2]f32 }

// The water surface of a chunk: 2D greedy-merged quads for calm sea, a top for each active
// wet column, and a sheet down each side where the water next to it is lower.
@(private="file")
water_surface_rows :: proc(wt: ^Water, c: ^Chunk, shown_row, calm_row: [CHUNK]u32, any_calm: bool, out: ^[dynamic]Water_Quad) {
	// 1. 2D greedy merge of calm sea rectangles.
	if any_calm {
		rem := calm_row
		for lz in 0..<CHUNK {
			for rem[lz] != 0 {
				x0 := intrinsics.count_trailing_zeros(rem[lz])
				w := intrinsics.count_trailing_zeros(~(rem[lz] >> x0))
				mask := u32((u64(1) << w) - 1) << x0
				z1 := lz + 1
				for z1 < CHUNK && (rem[z1] & mask) == mask {
					rem[z1] &~= mask
					z1 += 1
				}
				rem[lz] &~= mask
				a, b, fz0, fz1 := f32(x0), f32(x0 + w), f32(lz), f32(z1)
				append(out, Water_Quad{{{a, SEA_SURFACE, fz0}, {b, SEA_SURFACE, fz0}, {a, SEA_SURFACE, fz1}, {b, SEA_SURFACE, fz1}}, {CALM, CALM, CALM, CALM}})
			}
		}
	}

	// 2. Find active (wet, non-calm) columns and the exact corners & cells they touch.
	active_row: [CHUNK]u32
	need_corner: [CHUNK + 1]u64
	any_active: u32
	active_count: u32
	for lz in 0..<CHUNK {
		act := shown_row[lz] & ~calm_row[lz]
		active_row[lz] = act
		any_active |= act
		if act != 0 {
			active_count += intrinsics.count_ones(act)
			cm := u64(act) | (u64(act) << 1)
			need_corner[lz] |= cm
			need_corner[lz + 1] |= cm
		}
	}
	if any_active == 0 do return

	need_cell: [CHUNK + 2]u64
	for vz in 0..<CHUNK + 1 {
		if cm := need_corner[vz]; cm != 0 {
			km := cm | (cm << 1)
			need_cell[vz] |= km
			need_cell[vz + 1] |= km
		}
	}

	bx := int(c.key.x & (WATER_SPAN - 1))*CHUNK
	bz := int(c.key.z & (WATER_SPAN - 1))*CHUNK
	col_x: [CHUNK + 3]int = ---
	row_z: [CHUNK + 3]int = ---
	for k in 0..<CHUNK + 3 {
		col_x[k] = (bx - 2 + k) & (WATER_N - 1)
		row_z[k] = ((bz - 2 + k) & (WATER_N - 1))*WATER_N
	}

	// 3. Precompute cell top/depth/clamp-bounds/velocity ONCE per needed cell in the 34x34 window.
	// Dry cells store top=0, depth=0, vel=0, lo_y=hi_y=floor so Steps 4 and 5 run branchlessly.
	cells: [(CHUNK + 2)*(CHUNK + 2)]Cell_Cache = ---
	cell_roof: [CHUNK + 2]u64
	any_roof := false
	HALF_INV_STEP :: f32(0.5/WATER_STEP)
	for rz in 0..<CHUNK + 2 {
		bits := need_cell[rz]
		if bits == 0 do continue
		zr := row_z[rz + 1]
		zn := row_z[rz]
		base := rz*(CHUNK + 2)
		r_mask: u64
		for bits != 0 {
			rx := int(intrinsics.count_trailing_zeros(bits))
			bits &= bits - 1
			idx := zr + col_x[rx + 1]
			d := wt.depth[idx]
			f := wt.floor[idx]
			if d <= SHOWN {
				cells[base + rx] = {0, 0, f, f, {}}
				continue
			}
			inv := HALF_INV_STEP/max(d, 0.08)
			if wt.roof[idx] do r_mask |= u64(1) << u64(rx)
			top := f + d
			cells[base + rx] = {
				top = top,
				depth = d,
				lo_y = f + 0.01,
				hi_y = top + 0.25,
				vel = {(wt.flow_x[idx] + wt.flow_x[zr + col_x[rx]])*inv, (wt.flow_z[idx] + wt.flow_z[zn + col_x[rx + 1]])*inv},
			}
		}
		if r_mask != 0 {
			cell_roof[rz] = r_mask
			any_roof = true
		}
	}

	// 4. Branchless precomputation of raw corner height, flow/depth/broken and roof_pack ONCE per 33x33 corner.
	Corner_Cache :: struct { raw_y, roof_pack: f32, more: [4]f32 }
	corners: [(CHUNK + 1)*(CHUNK + 1)]Corner_Cache = ---
	wall4 := F4(WALL)
	nwall4 := F4(-WALL)
	zero4 := F4(0)
	for vz in 0..<CHUNK + 1 {
		bits := need_corner[vz]
		if bits == 0 do continue
		cbase := vz*(CHUNK + 1)
		r0 := vz*(CHUNK + 2)
		r1 := r0 + (CHUNK + 2)
		rr0 := cell_roof[vz]
		rr1 := cell_roof[vz + 1]
		for bits != 0 {
			vx := int(intrinsics.count_trailing_zeros(bits))
			bits &= bits - 1
			p0 := &cells[r0 + vx]
			p1 := &cells[r0 + vx + 1]
			p2 := &cells[r1 + vx]
			p3 := &cells[r1 + vx + 1]

			d4 := F4{p0.depth, p1.depth, p2.depth, p3.depth}
			wet4 := simd.lanes_gt(d4, zero4)
			top4 := F4{p0.top, p1.top, p2.top, p3.top}
			lo := simd.reduce_min(simd.select(wet4, top4, wall4))
			hi := simd.reduce_max(simd.select(wet4, top4, nwall4))
			ni: u32
			when ODIN_ARCH == .arm64 {
				I4 :: #simd[4]i32
				ni = u32(-simd.reduce_add_bisect(transmute(I4)wet4))
			} else {
				ni = intrinsics.count_ones(u32(transmute(u8)simd.extract_msbs(wet4)))
			}
			inv_n := INV_N[ni]
			sum := (p0.top + p1.top) + (p2.top + p3.top)
			depth := (p0.depth + p1.depth) + (p2.depth + p3.depth)
			fx := (p0.vel.x + p1.vel.x) + (p2.vel.x + p3.vel.x)
			fz := (p0.vel.y + p1.vel.y) + (p2.vel.y + p3.vel.y)

			rpack: f32
			if any_roof {
				ri := intrinsics.count_ones((rr0 >> u64(vx)) & 3) + intrinsics.count_ones((rr1 >> u64(vx)) & 3)
				rpack = ROOF_PACK[ni][ri]
			}
			corners[cbase + vx] = {
				raw_y = sum*inv_n,
				roof_pack = rpack,
				more = {fx*inv_n, fz*inv_n, depth*0.25, clamp((hi - lo - 0.05)*(1.0/0.6), 0, 1) + rpack},
			}
		}
	}

	// 5. Emit top quads and waterfall sheets directly into `out`.
	base_len := len(out)
	non_zero_resize(out, base_len + int(active_count)*5)
	dst := raw_data(out^)
	n_out := base_len

	sides := [4][4]i32{{1, 0, 1, 3}, {-1, 0, 0, 2}, {0, 1, 2, 3}, {0, -1, 0, 1}}   // dx, dz, corner a, corner b
	Sheet :: struct { falls: bool, below: [2]f32, white: f32 }
	LEAN :: 0.12
	N_STRIDE :: CHUNK + 2

	for lz in 0..<CHUNK {
		bits := active_row[lz]
		if bits == 0 do continue
		cr0 := lz*(CHUNK + 1)
		cr1 := cr0 + (CHUNK + 1)
		cell_row := (lz + 1)*N_STRIDE + 1
		fz := f32(lz)
		for bits != 0 {
			lx := int(intrinsics.count_trailing_zeros(bits))
			bits &= bits - 1
			ci := cell_row + lx
			cc := &cells[ci]
			top_i, di := cc.top, cc.depth

			c0 := &corners[cr0 + lx]
			c1 := &corners[cr0 + lx + 1]
			c2 := &corners[cr1 + lx]
			c3 := &corners[cr1 + lx + 1]
			r0, r1, r2, r3 := c0.raw_y, c1.raw_y, c2.raw_y, c3.raw_y
			y4 := simd.clamp(F4{r0, r1, r2, r3}, F4(cc.lo_y), F4(cc.hi_y))
			y0 := simd.extract(y4, 0)
			y1 := simd.extract(y4, 1)
			y2 := simd.extract(y4, 2)
			y3 := simd.extract(y4, 3)

			fx := f32(lx)
			q := &dst[n_out]
			n_out += 1
			q.p = {{fx, y0, fz}, {fx + 1, y1, fz}, {fx, y2, fz + 1}, {fx + 1, y3, fz + 1}}
			q.more[0] = c0.more
			q.more[1] = c1.more
			q.more[2] = c2.more
			q.more[3] = c3.more
			if top_i > y0 + 0.12 do q.more[0][3] = c0.roof_pack
			if top_i > y1 + 0.12 do q.more[1][3] = c1.roof_pack
			if top_i > y2 + 0.12 do q.more[2][3] = c2.roof_pack
			if top_i > y3 + 0.12 do q.more[3][3] = c3.roof_pack

			// Branchless SIMD side-drop test across all 4 neighbours (+x, -x, +z, -z).
			np0 := &cells[ci + 1]
			np1 := &cells[ci - 1]
			np2 := &cells[ci + N_STRIDE]
			np3 := &cells[ci - N_STRIDE]
			nlo := F4{np0.lo_y, np1.lo_y, np2.lo_y, np3.lo_y}
			nhi := F4{np0.hi_y, np1.hi_y, np2.hi_y, np3.hi_y}
			ba := simd.clamp(F4{r1, r0, r2, r0}, nlo, nhi)
			bb := simd.clamp(F4{r3, r2, r3, r1}, nlo, nhi)
			drops4 := simd.max(F4{y1, y0, y2, y0} - ba, F4{y3, y2, y3, y1} - bb)
			if simd.reduce_max(drops4) < 0.06 do continue

			// Cold path: at least one side drops >= 0.06 m.
			drops := simd.to_array(drops4)
			ba_a := simd.to_array(ba)
			bb_a := simd.to_array(bb)
			sheets: [4]Sheet
			any_sheet := false
			for side, n in sides {
				drop := drops[n]
				if drop < 0.06 do continue
				if drop > FALL_MIN {
					j := row_z[lz + 2 + int(side[1])] + col_x[lx + 2 + int(side[0])]
					if wt.hold[j] > wt.floor[j] || di < 0.3 do continue   // a fall into the land's own water draws its own (falls_make), and a film makes no curtain
				}
				sheets[n] = {true, {ba_a[n], bb_a[n]}, clamp((drop - 0.06)*2.0, 0, 1)}
				any_sheet = true
			}
			if !any_sheet do continue

			// A sheet leans out from the block it falls past, so the two never share a plane. Where
			// two sheets meet at a corner of the column, both lean out along it to one line and end at
			// one height, so the corner is closed.
			y := [4]f32{y0, y1, y2, y3}
			more := [4][4]f32{c0.more, c1.more, c2.more, c3.more}
			rpack := [4]f32{c0.roof_pack, c1.roof_pack, c2.roof_pack, c3.roof_pack}
			for side, n in sides {
				if !sheets[n].falls do continue
				top, foot: [2][3]f32
				m: [2][4]f32
				for c_idx, e in ([2]i32{side[2], side[3]}) {
					lean, low := [2]f32{f32(side[0]), f32(side[1])}*LEAN, sheets[n].below[e]
					round := (2 if c_idx >> 1 == 1 else 3) if side[0] != 0 else (0 if c_idx & 1 == 1 else 1)   // the side round this corner
					if next := sheets[round]; next.falls {
						lean += [2]f32{f32(sides[round][0]), f32(sides[round][1])}*LEAN
						low = min(low, next.below[0 if sides[round][2] == c_idx else 1])
					}
					top[e] = {fx + f32(c_idx & 1), y[c_idx], fz + f32(c_idx >> 1)}
					foot[e] = {top[e].x + lean.x, min(low, y[c_idx]), top[e].z + lean.y}
					m[e] = more[c_idx]
					m[e][3] = sheets[n].white + rpack[c_idx]
				}
				sq := &dst[n_out]
				n_out += 1
				sq.p = {top[0], top[1], foot[0], foot[1]}
				sq.more = {m[0], m[1], m[0], m[1]}
			}
		}
	}
	non_zero_resize(out, n_out)
}

// Step the water for the time that has passed, then rebuild the surfaces that changed, a
// few each frame.
water_update :: proc(wt: ^Water, g: ^Gpu, dt: f64) {
	wt.behind = min(wt.behind + dt, 2*WATER_STEP)
	for wt.behind >= WATER_STEP {
		water_step(wt)
		wt.behind -= WATER_STEP
	}

	// Fast O(1) scan of the 1024-byte stale table as 128 u64s so idle frames exit in ~15 ns.
	stale_words := (cast(^[WATER_SPAN*WATER_SPAN/8]u64)&wt.stale[0])^
	any_stale := u64(0)
	for sw in stale_words do any_stale |= sw
	if any_stale == 0 && !wt.mask_stale do return

	clear(&wt.quad_scratch)
	clear(&wt.piece_scratch)
	built, looked := 0, 0
	if any_stale != 0 {
		for k in 0..<len(wt.chunks) {
			s := (wt.turn + k)%len(wt.chunks)
			c := wt.chunks[s]
			if c == nil || !wt.stale[s] do continue
			shown_row, calm_row, any_shown, any_calm, all_calm := water_scan_chunk(wt, c, s)
			if c.calm != all_calm {
				c.calm = all_calm
				wt.ver += 1
			}
			wt.calm_rest[s] = all_calm
			wt.mask_stale ||= wt.unbuilt[s]
			wt.stale[s], wt.unbuilt[s] = false, false
			looked += 1
			first := len(wt.quad_scratch)
			if !c.calm {
				if any_shown {
					if cap(wt.quad_scratch) == 0 do reserve(&wt.quad_scratch, 512)
					water_surface_rows(wt, c, shown_row, calm_row, any_calm, &wt.quad_scratch)
					built += 1
				}
				// A calm chunk beside it was judged calm beside what this was: only mark it stale
				// if our shared border/corner actually fails cell_calm_ok.
				for dz in i32(-1)..=1 do for dx in i32(-1)..=1 {
					if dx == 0 && dz == 0 do continue
					ns := water_slot(c.key.x + dx, c.key.z + dz)
					n := wt.chunks[ns]
					if n == nil || !n.calm || wt.stale[ns] do continue
					if !chunk_border_calm_ok(wt, c.key.x, c.key.z, dx, dz) {
						wt.stale[ns] = true
						wt.calm_rest[ns] = false
					}
				}
			}
			if !c.calm || c.water_span.count > 0 {   // a calm chunk's empty piece takes down what was drawn of it
				if len(wt.quad_scratch) > first || c.water_span.count > 0 {
					append(&wt.piece_scratch, Water_Piece{c, first, len(wt.quad_scratch) - first})
				}
				if any_shown || c.drowned > 0 {
					if plants_drowned(wt, c) != c.drowned {
						c.drowned = plants_upload(g, c, wt)   // the water has risen over a plant, or left it
						wt.ver += 1
					}
				}
			}
			if built == 12 || looked == 64 {
				wt.turn = s + 1
				break
			}
		}
	}
	if len(wt.piece_scratch) > 0 do wt.ver += 1
	for piece in wt.piece_scratch {
		c := piece.chunk
		arena_free(&g.water_arena, c.water_span)
		c.water_span, c.water_count = {}, u32(piece.count)
		if piece.count == 0 do continue
		c.water_span = arena_upload(&g.water_arena, g.dev, &g.uploads, &wt.quad_scratch[piece.first], u32(piece.count), {c.key.x*CHUNK, 0, c.key.z*CHUNK, 1})
	}
	if wt.mask_stale {
		mask_bytes: [WATER_SPAN*WATER_SPAN]u8
		for c, s in wt.chunks do mask_bytes[s] = 255 if c != nil && !wt.unbuilt[s] else 0   // the far water stays until a chunk's own is drawn
		upload_tex(&g.uploads, wt.mask, WATER_SPAN, WATER_SPAN, &mask_bytes[0], len(mask_bytes))
		wt.mask_stale = false
	}
}
