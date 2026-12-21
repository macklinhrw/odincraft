package main

import "core:math"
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
CALM       :: [4]f32{0, 0, 10, 0}   // the corners of calm sea's quads (calm_at): still, deep and level
WALL       :: 1e6

// One piece of water surface: four corners, and at each corner how the water is moving,
// how deep it is and how broken it is.
Water_Quad :: struct {
	p:    [4][3]f32,   // x and z from the chunk's corner, y in the world
	more: [4][4]f32,   // flow x and z in metres a second, depth, and 0 for level water to 1 for falling
}
#assert(size_of(Water_Quad) == 112)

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
	stale:          [WATER_SPAN*WATER_SPAN]bool,     // the surface no longer matches the water
	refresh:        [WATER_SPAN*WATER_SPAN]bool,     // rebuild after first solving newly opened edges
	unbuilt:        [WATER_SPAN*WATER_SPAN]bool,     // loaded, and its surface has not been built yet
	turn:           int,      // where the next round of rebuilding starts
	behind:         f64,      // seconds of stepping owed
	mask:           ^sdl.GPUTexture,   // which squares have simulated water drawn, for the far water to give way to
	calm:           ^sdl.GPUBuffer,    // the surface of every calm chunk (water_calm)
	mask_stale:     bool,
	detail:         [WATER_SPAN*WATER_SPAN]u8, // bit 0 for each visible mainland DETAIL_CHUNK
}

water_cell :: #force_inline proc(x, z: i32) -> int {
	return int(x & (WATER_N - 1)) + int(z & (WATER_N - 1))*WATER_N
}

water_slot :: #force_inline proc(cx, cz: i32) -> int {
	return int(cx & (WATER_SPAN - 1)) + int(cz & (WATER_SPAN - 1))*WATER_SPAN
}

// Each ring is smaller than WATER_SPAN. The two wrapping maps share
// one texture but have separate coordinates (32 m and 128 m chunks).
water_detail :: proc(wt: ^Water, key: Key, present: bool) {
	i := water_slot(key.x, key.z)
	if wt.detail[i] == u8(present) do return
	wt.detail[i] = u8(present)
	wt.mask_stale = true
}

water_init :: proc(wt: ^Water, dev: ^sdl.GPUDevice) {
	n := WATER_N*WATER_N
	wt.floor, wt.depth, wt.hold = make([]f32, n), make([]f32, n), make([]f32, n)
	wt.flow_x, wt.flow_z = make([]f32, n), make([]f32, n)
	wt.before, wt.shown, wt.sea, wt.still, wt.roof = make([]f32, n), make([]f32, n), make([]bool, n), make([]bool, n), make([]bool, n)
	for &f in wt.floor do f = WALL
	wt.mask = sdl.CreateGPUTexture(dev, {
		type = .D2, format = .R8_UNORM, usage = {.SAMPLER},
		width = WATER_SPAN, height = WATER_SPAN, layer_count_or_depth = 1, num_levels = 1,
	})
	wt.mask_stale = true

	// One quad over a whole chunk at the sea's level: the surface of every calm chunk.
	q := Water_Quad{{{0, SEA_SURFACE, 0}, {CHUNK, SEA_SURFACE, 0}, {0, SEA_SURFACE, CHUNK}, {CHUNK, SEA_SURFACE, CHUNK}}, {CALM, CALM, CALM, CALM}}
	wt.calm = sdl.CreateGPUBuffer(dev, {usage = {.VERTEX}, size = size_of(Water_Quad)})
	staging := sdl.CreateGPUTransferBuffer(dev, {usage = .UPLOAD, size = size_of(Water_Quad)})
	(cast(^Water_Quad)sdl.MapGPUTransferBuffer(dev, staging, false))^ = q
	sdl.UnmapGPUTransferBuffer(dev, staging)
	cmd := sdl.AcquireGPUCommandBuffer(dev)
	pass := sdl.BeginGPUCopyPass(cmd)
	sdl.UploadToGPUBuffer(pass, {staging, 0}, {wt.calm, 0, size_of(Water_Quad)}, false)
	sdl.EndGPUCopyPass(pass)
	_ = sdl.SubmitGPUCommandBuffer(cmd)
	sdl.ReleaseGPUTransferBuffer(dev, staging)
}

// Top of the ground in a column of a chunk's blocks: the highest block that is not part
// of a tree, or where the sea or a cave stream runs under rock, the floor beneath it. Water lies on
// this, and under any crown.
column_floor :: proc(blocks: []Mat, h, y_base, x, z: i32, supply := f32(NO_WATER)) -> (floor: f32, roofed: bool) {
	at :: proc(blocks: []Mat, x, y, z: i32) -> Mat { return blocks[int(x + 1) + int(z + 1)*P + int(y)*P*P] }
	level := i32(math.ceil(max(supply, SEA_SURFACE))) - 1 - y_base
	for y := h - 1; y >= 0; y -= 1 {
		m := at(blocks, x, y, z)
		if m == .Air || is(m, PLANT_BLOCKS) do continue
		if y > level && level >= 0 && at(blocks, x, level, z) == .Air do for f := level; f >= 0; f -= 1 do if at(blocks, x, f, z) != .Air do return f32(y_base + f + 1), true
		return f32(y_base + y + 1), false
	}
	return f32(y_base), false
}

water_wake :: proc(wt: ^Water, cx, cz: i32, changed := false) {
	for dz in i32(-1)..=1 do for dx in i32(-1)..=1 {
		s := water_slot(cx + dx, cz + dz)
		wt.awake[s] = true
		wt.refresh[s] ||= changed
	}
}

// Ground moved under a column. Water standing on ground that rose is pushed out.
water_set_floor :: proc(wt: ^Water, i: int, floor: f32) {
	if floor > wt.floor[i] do wt.depth[i] = max(wt.depth[i] - (floor - wt.floor[i]), 0)
	wt.floor[i] = floor
}

// A chunk has arrived, for the first time or rebuilt after an edit.
water_load :: proc(wt: ^Water, c: ^Chunk, b: ^Built) {
	s := water_slot(c.key.x, c.key.z)
	fresh := wt.chunks[s] != c
	wt.chunks[s] = c
	for z in 0..<i32(CHUNK) {
		for x in 0..<i32(CHUNK) {
			i, k := water_cell(c.key.x*CHUNK + x, c.key.z*CHUNK + z), z*CHUNK + x
			if fresh {
				wt.floor[i], wt.hold[i], wt.sea[i], wt.still[i], wt.roof[i] = b.floor[k], b.hold[k], b.sea[k], b.still[k], b.roof[k]
				wt.depth[i] = max(b.hold[k] - b.floor[k], 0)
				wt.before[i], wt.shown[i] = wt.depth[i], -1
				wt.flow_x[i], wt.flow_z[i] = 0, 0
			} else {
				water_set_floor(wt, i, b.floor[k])
				wt.roof[i] = b.roof[k]
			}
		}
	}
	wt.stale[s], wt.mask_stale = true, true
	wt.wet[s] = true   // until a step finds otherwise
	if fresh do wt.unbuilt[s] = true
	water_wake(wt, c.key.x, c.key.z, true)
}

// Chunks whose water has not been drawn yet.
water_backlog :: proc(wt: ^Water) -> (n: int) {
	for u in wt.unbuilt do n += int(u)
	return
}

water_unload :: proc(wt: ^Water, dev: ^sdl.GPUDevice, c: ^Chunk) {
	if c.water != nil do sdl.ReleaseGPUBuffer(dev, c.water)
	s := water_slot(c.key.x, c.key.z)
	if wt.chunks[s] != c do return
	wt.chunks[s], wt.unbuilt[s] = nil, false
	for z in 0..<i32(CHUNK) {
		for x in 0..<i32(CHUNK) {
			i := water_cell(c.key.x*CHUNK + x, c.key.z*CHUNK + z)
			wt.floor[i], wt.depth[i] = WALL, 0
			wt.flow_x[i], wt.flow_z[i] = 0, 0
		}
	}
	wt.mask_stale = true
	water_wake(wt, c.key.x, c.key.z, true)
}

// A block changed at a column: find its ground again.
water_refloor :: proc(wt: ^Water, x, z: i32) {
	cx, cz := x >> CHUNK_SHIFT, z >> CHUNK_SHIFT
	s := water_slot(cx, cz)
	c := wt.chunks[s]
	if c == nil || c.key.x != cx || c.key.z != cz do return
	floor, roofed := column_floor(c.blocks, c.h, c.y_base, x & (CHUNK - 1), z & (CHUNK - 1), wt.hold[water_cell(x, z)])
	water_set_floor(wt, water_cell(x, z), floor)
	wt.roof[water_cell(x, z)] = roofed
	wt.stale[s] = true
	water_wake(wt, cx, cz, true)
}

// Depth of water crossing from column a to column b in one step; negative the other way.
// Only the water above both floors can cross, and never so much that the levels pass
// each other or a column runs dry.
water_cross :: proc(wt: ^Water, a, b: int) -> f32 {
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

water_step :: proc(wt: ^Water) {
	// Chunks where something is moving and there is water in reach. Most of the land is
	// dry hillside and is skipped.
	work := make([dynamic]^Chunk, context.temp_allocator)
	for c, s in wt.chunks {
		if c == nil || !wt.awake[s] do continue
		near := false
		for dz in i32(-1)..=1 do for dx in i32(-1)..=1 do near ||= wt.wet[water_slot(c.key.x + dx, c.key.z + dz)]
		if near do append(&work, c)
	}

	// How much crosses each edge, all from the state as it stands; then move it.
	for c in work {
		for z in c.key.z*CHUNK..<(c.key.z + 1)*CHUNK {
			for x in c.key.x*CHUNK..<(c.key.x + 1)*CHUNK {
				i, east, south := water_cell(x, z), water_cell(x + 1, z), water_cell(x, z + 1)
				wet := wt.depth[i] > 0
				wt.flow_x[i] = water_cross(wt, i, east) if wet || wt.depth[east] > 0 else 0
				wt.flow_z[i] = water_cross(wt, i, south) if wet || wt.depth[south] > 0 else 0
			}
		}
	}
	for c in work {
		for z in c.key.z*CHUNK..<(c.key.z + 1)*CHUNK {
			for x in c.key.x*CHUNK..<(c.key.x + 1)*CHUNK {
				i := water_cell(x, z)
				if fx := wt.flow_x[i]; fx != 0 {
					wt.depth[i] -= fx
					wt.depth[water_cell(x + 1, z)] += fx
				}
				if fz := wt.flow_z[i]; fz != 0 {
					wt.depth[i] -= fz
					wt.depth[water_cell(x, z + 1)] += fz
				}
			}
		}
	}

	// Supply and loss, and whether anything is still changing.
	for c in work {
		cx, cz := c.key.x, c.key.z
		west, east := wt.chunks[water_slot(cx - 1, cz)] == nil, wt.chunks[water_slot(cx + 1, cz)] == nil
		north, south := wt.chunks[water_slot(cx, cz - 1)] == nil, wt.chunks[water_slot(cx, cz + 1)] == nil
		change: f32
		redraw, wet := false, false
		for z in i32(0)..<CHUNK {
			for x in i32(0)..<CHUNK {
				i := water_cell(cx*CHUNK + x, cz*CHUNK + z)
				d := wt.depth[i]
				standing := wt.hold[i] - wt.floor[i]   // depth of the land's own water here
				// On the rim of what is loaded, water is whatever the land says: rivers
				// arrive and leave there, and spills drain away.
				rim := (west && x == 0) || (east && x == CHUNK - 1) || (north && z == 0) || (south && z == CHUNK - 1)
				switch {
				case wt.sea[i] || rim: d = max(standing, 0)
				case wt.still[i]:
				case standing > 0:     d = standing   // the land's river, held at its level both ways: what runs into a lip goes over the fall
				case standing <= 0 && d > 0:
					d -= DRY_UP*WATER_STEP
					if d < 0.002 do d = 0
				}
				change = max(change, abs(d - wt.before[i]))
				redraw ||= abs(d - wt.shown[i]) > 0.004
				wet ||= d > 0
				wt.depth[i], wt.before[i] = d, d
			}
		}
		s := water_slot(cx, cz)
		wt.awake[s] = change > 0.0002
		wt.wet[s] = wet
		// Supplied columns can have the same depth before and after a
		// neighbour loads, while their velocity changed from zero.
		wt.stale[s] ||= redraw || wt.refresh[s] && wet
		wt.refresh[s] = false
	}
	for c in work do if wt.awake[water_slot(c.key.x, c.key.z)] do water_wake(wt, c.key.x, c.key.z)
}

// How fast the water in a column is moving, metres a second.
water_velocity :: proc(wt: ^Water, x, z: i32) -> [2]f32 {
	i := water_cell(x, z)
	across := max(wt.depth[i], 0.08)*WATER_STEP
	return [2]f32{wt.flow_x[i] + wt.flow_x[water_cell(x - 1, z)], wt.flow_z[i] + wt.flow_z[water_cell(x, z - 1)]}/(2*across)
}

// The water at one corner of a column, taken over the four columns that share the corner
// so that neighbouring quads agree and the surface, its movement and its depth all vary
// smoothly. The height is kept clear of this column's own floor. `more` is the flow, the
// depth, and how broken the water is: 0 where the columns stand level, 1 where one falls
// to the next.
water_corner :: proc(wt: ^Water, x, z, u, v: i32) -> (y: f32, more: [4]f32) {
	i := water_cell(x, z)
	sum, n, depth, roofed: f32
	lo, hi: f32 = WALL, -WALL
	flow: [2]f32
	for dz in v - 1..=v {
		for dx in u - 1..=u {
			j := water_cell(x + dx, z + dz)
			if wt.depth[j] <= SHOWN do continue
			top := wt.floor[j] + wt.depth[j]
			sum += top
			n += 1
			lo, hi = min(lo, top), max(hi, top)
			depth += wt.depth[j]
			roofed += f32(int(wt.roof[j]))
			flow += water_velocity(wt, x + dx, z + dz)
		}
	}
	y = clamp(sum/n, wt.floor[i] + 0.01, wt.floor[i] + wt.depth[i] + 0.25)
	return y, {flow.x/n, flow.y/n, depth/4, clamp((hi - lo - 0.05)/0.6, 0, 1) + 2*math.round(4*roofed/n)}   // and in whole twos, quarters of it under a roof
}

// Whether a column's water is the open sea at rest, whose quad would lie level with the sea, deep
// and still, its corners too: the column sea, deep enough that its depth does not show (fs_water),
// at the sea's level, unroofed and still, and each column round it the same (as shallow as it
// likes), unloaded, or ground no lower than the sea, so no sheet falls from it. Calm columns side
// by side along a row are drawn as one quad, and a chunk of nothing else as the one quad all such
// chunks share (`calm`).
calm_at :: proc(wt: ^Water, x, z: i32) -> bool {
	i := water_cell(x, z)
	if !wt.sea[i] || wt.depth[i] < 1.5 do return false
	for dz in i32(-1)..=1 do for dx in i32(-1)..=1 {
		j := water_cell(x + dx, z + dz)
		if wt.floor[j] == WALL || wt.depth[j] <= SHOWN && wt.floor[j] >= SEA_SURFACE - 0.05 do continue
		if wt.depth[j] <= SHOWN || wt.roof[j] || abs(wt.floor[j] + wt.depth[j] - SEA_SURFACE) > 0.001 || max(abs(wt.flow_x[j]), abs(wt.flow_z[j])) > 1e-4 do return false
	}
	return true
}

water_calm :: proc(wt: ^Water, c: ^Chunk) -> bool {
	for z in c.key.z*CHUNK..<(c.key.z + 1)*CHUNK do for x in c.key.x*CHUNK..<(c.key.x + 1)*CHUNK do if !calm_at(wt, x, z) do return false
	return true
}

// The water surface of a chunk: a top for each wet column, and a sheet down each side
// where the water next to it is lower.
water_surface :: proc(wt: ^Water, c: ^Chunk, out: ^[dynamic]Water_Quad) {
	for lz in i32(0)..<CHUNK {
		run := i32(-1)   // where a row of calm columns began
		for lx in i32(0)..=CHUNK {
			x, z := c.key.x*CHUNK + lx, c.key.z*CHUNK + lz
			at_rest := lx < CHUNK && calm_at(wt, x, z)
			if at_rest && run < 0 do run = lx
			if !at_rest && run >= 0 {
				a, b, fz := f32(run), f32(lx), f32(lz)
				append(out, Water_Quad{{{a, SEA_SURFACE, fz}, {b, SEA_SURFACE, fz}, {a, SEA_SURFACE, fz + 1}, {b, SEA_SURFACE, fz + 1}}, {CALM, CALM, CALM, CALM}})
				run = -1
			}
			if lx == CHUNK do break
			i := water_cell(x, z)
			wt.shown[i] = wt.depth[i]
			if at_rest || wt.depth[i] <= SHOWN do continue
			y: [4]f32
			more: [4][4]f32
			for k in i32(0)..<4 do y[k], more[k] = water_corner(wt, x, z, k & 1, k >> 1)
			fx, fz := f32(lx), f32(lz)
			calm := more   // the water above a step runs smooth to its lip: the white is on the sheet and below it
			for &m, k in calm do if wt.floor[i] + wt.depth[i] > y[k] + 0.12 do m[3] -= math.mod(m[3], 2)
			append(out, Water_Quad{{{fx, y[0], fz}, {fx + 1, y[1], fz}, {fx, y[2], fz + 1}, {fx + 1, y[3], fz + 1}}, calm})

			// Each side: the two corners along it, and the column beyond.
			sides := [4][6]i32{{1, 0, 1, 3, 0, 0}, {-1, 0, 0, 2, 1, 1}, {0, 1, 2, 3, 0, 0}, {0, -1, 0, 1, 0, 1}}   // dx, dz, corner a, corner b, the neighbour's u or v on this side
			Sheet :: struct { falls: bool, below: [2]f32, white: f32 }
			sheets: [4]Sheet
			for side, n in sides {
				nx, nz := x + side[0], z + side[1]
				j := water_cell(nx, nz)
				below: [2]f32
				if wt.depth[j] > SHOWN {
					if side[0] != 0 {
						below[0], _ = water_corner(wt, nx, nz, side[4], 0)
						below[1], _ = water_corner(wt, nx, nz, side[4], 1)
					} else {
						below[0], _ = water_corner(wt, nx, nz, 0, side[5])
						below[1], _ = water_corner(wt, nx, nz, 1, side[5])
					}
				} else {
					below = wt.floor[j]
				}
				drop := max(y[side[2]] - below[0], y[side[3]] - below[1])
				if drop < 0.06 || drop > FALL_MIN && (wt.hold[j] > wt.floor[j] || wt.depth[i] < 0.3) do continue   // a fall into the land's own water draws its own (falls_make), and a film makes no curtain
				sheets[n] = {true, below, clamp((drop - 0.06)/0.5, 0, 1)}
			}
			// A sheet leans out from the block it falls past, so the two never share a plane. Where
			// two sheets meet at a corner of the column, both lean out along it to one line and end at
			// one height, so the corner is closed.
			LEAN :: 0.12
			for side, n in sides {
				if !sheets[n].falls do continue
				top, foot: [2][3]f32
				m: [2][4]f32
				for c, e in ([2]i32{side[2], side[3]}) {
					out, low := [2]f32{f32(side[0]), f32(side[1])}*LEAN, sheets[n].below[e]
					round := (2 if c >> 1 == 1 else 3) if side[0] != 0 else (0 if c & 1 == 1 else 1)   // the side round this corner
					if next := sheets[round]; next.falls {
						out += [2]f32{f32(sides[round][0]), f32(sides[round][1])}*LEAN
						low = min(low, next.below[0 if sides[round][2] == c else 1])
					}
					top[e] = {fx + f32(c & 1), y[c], fz + f32(c >> 1)}
					foot[e] = {top[e].x + out.x, min(low, y[c]), top[e].z + out.y}
					m[e] = more[c]
					m[e][3] = sheets[n].white + m[e][3] - math.mod(m[e][3], 2)
				}
				append(out, Water_Quad{{top[0], top[1], foot[0], foot[1]}, {m[0], m[1], m[0], m[1]}})
			}
		}
	}
}

// Step the water for the time that has passed, then rebuild the surfaces that changed, a
// few each frame.
water_update :: proc(wt: ^Water, dev: ^sdl.GPUDevice, dt: f64) {
	wt.behind = min(wt.behind + dt, 2*WATER_STEP)
	for wt.behind >= WATER_STEP {
		water_step(wt)
		wt.behind -= WATER_STEP
	}

	Piece :: struct { chunk: ^Chunk, first, count: int }
	quads := make([dynamic]Water_Quad, context.temp_allocator)
	pieces := make([dynamic]Piece, context.temp_allocator)
	built, looked := 0, 0
	for k in 0..<len(wt.chunks) {
		s := (wt.turn + k)%len(wt.chunks)
		c := wt.chunks[s]
		if c == nil || !wt.stale[s] do continue
		c.calm = water_calm(wt, c)
		wt.mask_stale ||= wt.unbuilt[s]
		wt.stale[s], wt.unbuilt[s] = false, false
		looked += 1
		first := len(quads)
		if c.calm {
			for z in c.key.z*CHUNK..<(c.key.z + 1)*CHUNK do for x in c.key.x*CHUNK..<(c.key.x + 1)*CHUNK do wt.shown[water_cell(x, z)] = wt.depth[water_cell(x, z)]
		} else {
			water_surface(wt, c, &quads)
			built += 1
			// A calm chunk beside it was judged calm beside what this was: it looks again.
			for dz in i32(-1)..=1 do for dx in i32(-1)..=1 do if n := wt.chunks[water_slot(c.key.x + dx, c.key.z + dz)]; n != nil && n.calm do wt.stale[water_slot(n.key.x, n.key.z)] = true
		}
		if !c.calm || c.water != nil {   // a calm chunk's empty piece takes down what was drawn of it
			append(&pieces, Piece{c, first, len(quads) - first})
			if plants_drowned(wt, c) != c.drowned do c.drowned = plants_upload(dev, c, wt)   // the water has risen over a plant, or left it
		}
		if built == 12 || looked == 64 {
			wt.turn = s + 1
			break
		}
	}
	if len(pieces) == 0 && !wt.mask_stale do return

	MASK :: WATER_SPAN*WATER_SPAN
	bytes := u32(len(quads)*size_of(Water_Quad))
	staging := sdl.CreateGPUTransferBuffer(dev, {usage = .UPLOAD, size = bytes + MASK})
	mapped := cast([^]u8)sdl.MapGPUTransferBuffer(dev, staging, false)
	if bytes > 0 do copy(mapped[:bytes], (cast([^]u8)raw_data(quads))[:bytes])
	// Bit 7 selects the live solver. Bit 0 selects the local river mesh.
	for c, s in wt.chunks do mapped[int(bytes) + s] = wt.detail[s] | (128 if c != nil && !wt.unbuilt[s] else 0)
	sdl.UnmapGPUTransferBuffer(dev, staging)

	cmd := sdl.AcquireGPUCommandBuffer(dev)
	pass := sdl.BeginGPUCopyPass(cmd)
	for piece in pieces {
		c := piece.chunk
		if c.water != nil do sdl.ReleaseGPUBuffer(dev, c.water)
		c.water, c.water_count = nil, u32(piece.count)
		if piece.count == 0 do continue
		size := u32(piece.count*size_of(Water_Quad))
		c.water = sdl.CreateGPUBuffer(dev, {usage = {.VERTEX}, size = size})
		sdl.UploadToGPUBuffer(pass, {staging, u32(piece.first*size_of(Water_Quad))}, {c.water, 0, size}, false)
	}
	if wt.mask_stale {
		sdl.UploadToGPUTexture(pass,
			{transfer_buffer = staging, offset = bytes, pixels_per_row = WATER_SPAN, rows_per_layer = WATER_SPAN},
			{texture = wt.mask, w = WATER_SPAN, h = WATER_SPAN, d = 1}, false)
		wt.mask_stale = false
	}
	sdl.EndGPUCopyPass(pass)
	_ = sdl.SubmitGPUCommandBuffer(cmd)
	sdl.ReleaseGPUTransferBuffer(dev, staging)
}
