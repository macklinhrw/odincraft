package main

import "core:math"

// Meshing. Every visible face is one Quad, drawn as an instanced four-vertex strip, so a
// face costs 20 bytes. Coordinates are metres from the chunk origin.

Quad :: struct {
	x, y, z: i16,   // corner the quad grows from
	a:       i16,   // extent along the face's U axis
	b:       u16,   // extent along the face's V axis
	ao:      u16,   // light reaching each corner, four bits each, corner = u + 2v
	info:    u16,   // face (3 bits), turned diagonal (1 bit), the sky it sees (4 bits); then what the cut needs to know (below)
	slope:   [2]u8, // smooth ground normal for lighting, or zero to light by the face alone
	mat:     Mat,   // what it is made of: its tiles in the atlas
	using extra: struct #raw_union {
		floor: Mat,   // far column only, the material beneath its canopy
		growth: u16,  // block volume only, four bits of moss and one of decay
	},
	}

	// What the cut needs to know of a quad (cut_corner, shaders.metal), in the high byte of its info:
	// in six bits, how many metres of a far column's top are canopy, on its top and on the leaf of its
	// sides; on a hung quad, 1 for leaf. Then whether it is hung over the far columns, a crown or its
	// trunk, and whether it is a cap, the face the cut makes through solid blocks.
	CANOPY :: 8        // the shift to those six bits
	HUNG   :: 0x4000
	CAP    :: 0x8000

// The block volume has no column canopy. Use the low five bits of its
// high byte for light instead. The upper three bits count leafy columns
// overhead (0..5), the lower two mark the material of an exposed face.
LEAF_FACE   :: 1 << 8
WET_FACE    :: 2 << 8
CROWN_SHIFT :: 10
#assert(size_of(Quad) == 20 && size_of(Mat) == 2)   // as the shader reads it (QuadIn, shaders.metal; make_pipeline, render.odin)

// Faces in the order +X -X +Y -Y +Z -Z, with axes chosen so that U x V points outward.
// The shader holds the same tables.
FACE_N := [6][3]i32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
FACE_U := [6][3]i32{{0, 1, 0}, {0, 0, 1}, {0, 0, 1}, {1, 0, 0}, {1, 0, 0}, {0, 1, 0}}
FACE_V := [6][3]i32{{0, 0, 1}, {0, 1, 0}, {1, 0, 0}, {0, 0, 1}, {0, 1, 0}, {1, 0, 0}}

OPEN :: [4]u16{15, 15, 15, 15}   // all four corners fully lit

quad :: proc(x, y, z, a, b: i32, face: int, m: Mat, corners: [4]u16, slope: [2]u8) -> Quad {
	// Split along the diagonal that joins the two brighter corners, or a single dark
	// corner smears across the whole face.
	flip := corners[1] + corners[2] < corners[0] + corners[3]
	ao := corners[0] | corners[1] << 4 | corners[2] << 8 | corners[3] << 12
	return {i16(x), i16(y), i16(z), i16(a), u16(b), ao, u16(face) | u16(flip) << 3, slope, m, {}}
}

// A chunk's quads are stored by part first, and within each part by the way they face (+X to -Z).
// Parts are the quarters of a far chunk, or at the nearest level the solid faces, the crowns'
// outer faces and the faces within them. Grouping by part first keeps all six facings of a part
// contiguous (so a leafy crown draws in a single command) while still letting face culling drop
// back-facing sides before shading.
by_face :: proc(quads: []Quad, parts: [4][2]u32) -> (ranges: [4][6][2]u32) {
	at := u32(0)
	for p in 0..<4 do for q in quads[parts[p][0]:][:parts[p][1]] do ranges[p][q.info & 7][1] += 1
	for p in 0..<4 do for f in 0..<6 {
		ranges[p][f][0] = at
		at += ranges[p][f][1]
	}
	meshed := make([]Quad, len(quads), context.temp_allocator)
	copy(meshed, quads)
	next := ranges
	for p in 0..<4 do for q in meshed[parts[p][0]:][:parts[p][1]] {
		f := q.info & 7
		quads[next[p][f][0]] = q
		next[p][f][0] += 1
	}
	return
}

// ---- near: a true block volume ------------------------------------------------------------

// Blocks are stored for the chunk and its border, in layers from the bottom up. Below the
// stored layers everything is solid and above them everything is air.
solid :: #force_inline proc(blocks: []Mat, h, x, y, z: i32) -> bool {
	if y < 0 do return true
	if y >= h do return false
	return blocks[(x + 1) + (z + 1)*P + y*P*P] != .Air
}

// The share of the sky a block of air under a roof sees (ground-and-underground.md, D4): of
// thirteen rays across the sky, weighted toward the way a face looks, those that come out above
// the ground before they meet rock, the low ones bringing the light of the lit world outside.
// The eye takes it as brighter than that share, so the face is lit by its square root. Beyond the chunk a hollow's outline answers, and elsewhere
// a ray is taken to have come out. `at` is the block (0, 0, 0) relative to the region's middle.
SKY_RAYS :: [13][3]f32{{0.99, 0.14, 0}, {0.70, 0.14, 0.70}, {0, 0.14, 0.99}, {-0.70, 0.14, 0.70}, {-0.99, 0.14, 0}, {-0.70, 0.14, -0.70}, {0, 0.14, -0.99}, {0.70, 0.14, -0.70},
	{0.45, 0.77, 0.45}, {-0.45, 0.77, 0.45}, {-0.45, 0.77, -0.45}, {0.45, 0.77, -0.45}, {0, 1, 0}}
sky_seen :: proc(blocks: []Mat, h: i32, cover: ^[P*P]i32, at: [3]i32, x, y, z: i32, n: [3]i32) -> f32 {
	seen, all: f32
	for d in SKY_RAYS {
		w := max(d.x*f32(n.x) + d.y*f32(n.y) + d.z*f32(n.z), 0) + 0.1
		all += w
		for i in 1..=40 {
			p := [3]f32{f32(x) + 0.5, f32(y) + 0.5, f32(z) + 0.5} + d*f32(i)*0.75
			u, v, t := i32(math.floor(p.x)), i32(math.floor(p.y)), i32(math.floor(p.z))
			if u >= -1 && t >= -1 && u <= CHUNK && t <= CHUNK {
				if v > cover[(u + 1) + (t + 1)*P] { seen += w; break }
				if solid(blocks, h, u, v, t) && !is(blocks[(u + 1) + (t + 1)*P + v*P*P], PLANT_BLOCKS) do break
			} else if rock, known := hollow_rock(at.x + u, at.y + v, at.z + t); rock do break
			else if !known { seen += w; break }
		}
	}
	return seen/all
}

// Bark has a grain, and which way it runs is read from the blocks round it, so a trunk the player
// cuts or lays shows it as one the world grew does. A standing trunk shows its rings on top where
// it is cut across, unless a limb leaves it there. A block of bark on the ground
// with none of its own over it lies: its ends show the rings, its sides the bark turned to run
// along it. Moss and decay depend on the site. One alone is a stump. Limbs in the air are
// bark all round.
GRAIN := #partial [Mat][2]Mat{.Wood = {.Wood_End, .Wood_Across}, .Shii_Bark = {.Shii_End, .Shii_Across}, .Grey_Bark = {.Grey_End, .Grey_Across}, .Pine_Bark = {.Pine_End, .Pine_Across}}
grain :: proc(blocks: []Mat, h, x, y, z: i32, n: [3]i32, m: Mat) -> Mat {
	same :: proc(blocks: []Mat, h, x, y, z: i32, m: Mat) -> bool {
		return y >= 0 && y < h && x >= -1 && x <= CHUNK && z >= -1 && z <= CHUNK && blocks[(x + 1) + (z + 1)*P + y*P*P] == m
	}
	beside :: proc(blocks: []Mat, h, x, y, z: i32, m: Mat) -> bool {
		return same(blocks, h, x + 1, y, z, m) || same(blocks, h, x - 1, y, z, m) || same(blocks, h, x, y, z + 1, m) || same(blocks, h, x, y, z - 1, m)
	}
	below, above, joined := same(blocks, h, x, y - 1, z, m), same(blocks, h, x, y + 1, z, m), beside(blocks, h, x, y, z, m)
	lying := !above && solid(blocks, h, x, y - 1, z) && !is(blocks[(x + 1) + (z + 1)*P + max(y - 1, 0)*P*P], PLANT_BLOCKS)   // on the ground with none of its own over it
	switch {
	case n.y > 0 && lying:                    return GRAIN[m][1] if joined else GRAIN[m][0]   // bark on a lying trunk, the rings of a stump
	case n.y > 0:                             return GRAIN[m][0] if below && !joined && !(y + 1 < h && is(blocks[(x + 1) + (z + 1)*P + (y + 1)*P*P], LEAVES)) else m   // not under leaves, where the stem goes on as twigs
	case n.y < 0:                             return m   // a limb's underside, far more often than a trunk cut from beneath
	case !lying:                              return m
	case same(blocks, h, x - n.x, y, z - n.z, m): return GRAIN[m][0]
	case same(blocks, h, x + n.z, y, z + n.x, m) || same(blocks, h, x - n.z, y, z - n.x, m): return GRAIN[m][1]
	}
	return m
}

// A column's ground plant (plants.odin) stands on the top face of its ground where that block is
// still the one the plant grows on and air is over it, so digging, building or a tree takes it away.
// Leaves are seen through: the gaps in their tiles are clear (fs_terrain), and each block of
// leaves shows behind the one in front, with the limbs among them. A crown's outer faces come
// after the solid faces in `out`, and after those the faces where two blocks of leaves meet, one
// for each pair, seen from both sides and dim, as the inside of a crown is; how many of each is
// returned, for the renderer to draw them apart.
// 2D greedy merge of 1x1 quads sharing a part (solid, outer leaves, or inner leaves).
// Uniform-AO faces merge across both U and V; 1-axis-constant-AO faces merge along their constant
// axis; varying 4-corner AO faces stay 1x1 so diagonal shading stays bit-for-bit identical.
greedy_merge_volume :: proc(src: []Quad, h: i32, dst: ^[dynamic]Quad) {
	if len(src) <= 1 {
		append(dst, ..src)
		return
	}
	// Count quads per (face, slice) and bucket them in O(N).
	slice_count := [6]i32{CHUNK + 1, CHUNK, h + 1, h, CHUNK + 1, CHUNK}
	face_off: [6]int
	total_slices := 0
	for f in 0..<6 {
		face_off[f] = total_slices
		total_slices += int(slice_count[f])
	}
	counts := make([]u32, total_slices, context.temp_allocator)
	slice_of :: #force_inline proc(q: Quad, f: u16) -> int {
		switch f {
		case 0, 1: return int(q.x)
		case 2, 3: return int(q.y)
		case:      return int(q.z)
		}
	}
	for q in src {
		f := q.info & 7
		counts[face_off[f] + slice_of(q, f)] += 1
	}
	starts := make([]u32, total_slices + 1, context.temp_allocator)
	for i in 0..<total_slices do starts[i + 1] = starts[i] + counts[i]
	buckets := make([]Quad, len(src), context.temp_allocator)
	cursor := make([]u32, total_slices, context.temp_allocator)
	copy(cursor, starts[:total_slices])
	for q in src {
		f := q.info & 7
		idx := face_off[f] + slice_of(q, f)
		buckets[cursor[idx]] = q
		cursor[idx] += 1
	}

	max_cells := int(CHUNK) * max(int(CHUNK), int(h))
	grid := make([]u32, max_cells, context.temp_allocator)
	same_face :: #force_inline proc(a, b: Quad) -> bool {
		return a.mat == b.mat && a.ao == b.ao && a.info == b.info && a.slope == b.slope && a.growth == b.growth
	}

	for f in u16(0)..<6 {
		u_dim := int(h) if (f == 0 || f == 5) else int(CHUNK)
		v_dim := int(h) if (f == 1 || f == 4) else int(CHUNK)
		fo := face_off[f]
		for s in 0..<int(slice_count[f]) {
			beg, end := starts[fo + s], starts[fo + s + 1]
			n := end - beg
			if n == 0 do continue
			if n == 1 {
				append(dst, buckets[beg])
				continue
			}
			sl := buckets[beg:end]
			u_lo, v_lo := u_dim, v_dim
			u_hi, v_hi := 0, 0
			for q, idx in sl {
				u, v: int
				switch f {
				case 0: u, v = int(q.y), int(q.z)
				case 1: u, v = int(q.z), int(q.y)
				case 2: u, v = int(q.z), int(q.x)
				case 3: u, v = int(q.x), int(q.z)
				case 4: u, v = int(q.x), int(q.y)
				case 5: u, v = int(q.y), int(q.x)
				}
				grid[v*u_dim + u] = u32(idx + 1)
				if u < u_lo do u_lo = u
				if u > u_hi do u_hi = u
				if v < v_lo do v_lo = v
				if v > v_hi do v_hi = v
			}
			for v in v_lo..=v_hi {
				row := v*u_dim
				for u := u_lo; u <= u_hi; {
					id := grid[row + u]
					if id == 0 { u += 1; continue }
					q := sl[id - 1]
					const_u := (q.ao & 0x0F0F) == ((q.ao >> 4) & 0x0F0F)
					const_v := (q.ao & 0x00FF) == (q.ao >> 8)
					du := 1
					if const_u {
						for u + du <= u_hi {
							nid := grid[row + u + du]
							if nid == 0 || !same_face(q, sl[nid - 1]) do break
							du += 1
						}
					}
					dv := 1
					if const_v {
						grow_v: for v + dv <= v_hi {
							nrow := (v + dv)*u_dim + u
							for k in 0..<du {
								nid := grid[nrow + k]
								if nid == 0 || !same_face(q, sl[nid - 1]) do break grow_v
							}
							dv += 1
						}
					}
					for j in 0..<dv {
						crow := (v + j)*u_dim + u
						for k in 0..<du do grid[crow + k] = 0
					}
					q.a = i16(du)
					q.b = u16(dv)
					append(dst, q)
					u += du
				}
			}
		}
	}
}

mesh_volume :: proc(blocks: []Mat, h: i32, c: ^Columns, out, plants: ^[dynamic]Quad, at: [3]i32) -> (outer, inner: u32) {
	leaf :: #force_inline proc(blocks: []Mat, h, x, y, z: i32) -> bool { return y >= 0 && y < h && is(blocks[(x + 1) + (z + 1)*P + y*P*P], LEAVES) }
	solids := make([dynamic]Quad, 0, 2048, context.temp_allocator)
	leaves := make([dynamic]Quad, 0, 1024, context.temp_allocator)
	within := make([dynamic]Quad, 0, 1024, context.temp_allocator)
	cover:    [P*P]i32 = ---   // the highest block in each column that is not part of a plant
	crown:    [P*P]i32 = ---
	top_any:  [P*P]i32 = ---   // highest non-air block in each column (-1 if empty)
	bot_open: [P*P]i32 = ---   // lowest layer in each column that is air or leaves (h if solid throughout)
	stride := int(P*P)
	for k in 0..<P*P {
		cov, crn, tany := i32(-1), i32(-1), i32(-1)
		for y := h - 1; y >= 0; y -= 1 {
			m := blocks[k + int(y)*stride]
			if m == .Air do continue
			if tany < 0 do tany = y
			if !is(m, PLANT_BLOCKS) {
				cov = y
				break
			}
			if crn < 0 && is(m, LEAVES) do crn = y
		}
		cover[k], crown[k], top_any[k] = cov, crn, tany
		bo := h
		for y in i32(0)..<h {
			m := blocks[k + int(y)*stride]
			if m == .Air || is(m, LEAVES) {
				bo = y
				break
			}
		}
		bot_open[k] = bo
	}
	for z in 0..<i32(CHUNK) {
		row_k := (z + 1)*P + 1
		pad_b: i32 = 4 if z == 0 else 0
		pad_f: i32 = 4 if z == CHUNK - 1 else 0
		for x in 0..<i32(CHUNK) {
			k := row_k + x
			y_hi := top_any[k]
			if y_hi < 0 do continue
			pad_l: i32 = 4 if x == 0 else 0
			pad_r: i32 = 4 if x == CHUNK - 1 else 0
			y_lo := min(bot_open[k] - 1, bot_open[k - 1] - pad_l, bot_open[k + 1] - pad_r, bot_open[k - P] - pad_b, bot_open[k + P] - pad_f)
			if y_lo < 0 do y_lo = 0
			for y := y_lo; y <= y_hi; y += 1 {
				layer := y*P*P
				m := blocks[k + layer]
				if m == .Air do continue
				is_leaf := is(m, LEAVES)
				is_plant := is_leaf || is(m, PLANT_BLOCKS)
				slope := c.slope[k] if !is_plant else {}
				if is_leaf do for f in ([3]int{0, 2, 4}) {
					n := FACE_N[f]
					if leaf(blocks, h, x + n.x, y + n.y, z + n.z) do append(&within, quad(x + n.x, y + n.y, z + n.z, 1, 1, f, m, {6, 6, 6, 6}, {}))
				}
				for f in 0..<6 {
					n := FACE_N[f]
					nx, ny, nz := x + n.x, y + n.y, z + n.z
					n_solid := solid(blocks, h, nx, ny, nz)
					if n_solid && (is_leaf || !leaf(blocks, h, nx, ny, nz)) {   // a limb shows through the leaves round it
						// A buried face on the chunk's rim is kept for four blocks below the
						// surface. The neighbour may be drawn at a coarser level whose ground
						// sits a little lower, and this closes the gap.
						rim := (f == 0 && x == CHUNK - 1) || (f == 1 && x == 0) || (f == 4 && z == CHUNK - 1) || (f == 5 && z == 0)
						if !rim || solid(blocks, h, nx, ny + 4, nz) do continue
					}
					// Corner light: count the blocks crowding each corner of the face.
					u, v := FACE_U[f], FACE_V[f]
					corners: [4]u16
					for ci in 0..<4 {
						du: i32 = 1 if ci & 1 == 1 else -1
						dv: i32 = 1 if ci >= 2 else -1
						s1 := solid(blocks, h, nx + u.x*du, ny + u.y*du, nz + u.z*du)
						s2 := solid(blocks, h, nx + v.x*dv, ny + v.y*dv, nz + v.z*dv)
						sc := solid(blocks, h, nx + u.x*du + v.x*dv, ny + u.y*du + v.y*dv, nz + u.z*du + v.z*dv)
						corners[ci] = 0 if s1 && s2 else u16(3 - int(s1) - int(s2) - int(sc))*5
					}
					// Under a roof a face is lit by its own direction and by the share of the sky it sees.
					face_slope := slope
					closed: u16
					if !n_solid && ny < cover[(nx + 1) + (nz + 1)*P] {
						closed = u16(math.round(13*(1 - math.sqrt(sky_seen(blocks, h, &cover, at, nx, ny, nz, n)))))   // light the walls throw keeps the deepest from black
						face_slope = {}
					}
					q := quad(x + max(n.x, 0), y + max(n.y, 0), z + max(n.z, 0), 1, 1, f, grain(blocks, h, x, y, z, n, m) if GRAIN[m] != {} else m, corners, face_slope)
					q.info |= closed << 4
					if c.forest != nil {
						site := c.forest[k]
						if at.y + y == c.top[k] && is(m, {.Bark}) {
							q.growth = u16(site.moss) | u16(site.decay > 36) << 4
						} else if at.y + y == c.top[k] - 1 && m == c.mat[k] && moss_ground(m, site) {
							q.growth = u16(site.moss)
						}
					}
					if is_leaf {
						q.info |= LEAF_FACE
						append(&leaves, q)
					} else {
						// Five columns fit even on a chunk edge. The cover is
						// for diffuse light only. Direct sun uses the shadow map.
						for d in ([5]i32{0, -1, 1, -P, P}) do if crown[k + d] > y do q.info += 1 << CROWN_SHIFT
						// A dark, damp rim just above a persistent waterline.
						if MATERIALS[m].strength > 0 || is(m, PEBBLES) {
							wet := c.water[(nz + 1)*P + nx + 1]
							if f == 2 do wet = max(wet, c.water[k - 1], c.water[k + 1], c.water[k - P], c.water[k + P])
							if abs(f32(at.y + y + 1) - wet) < 1 do q.info |= WET_FACE
						}
						append(&solids, q)
					}
					if f == 2 && c.plant[k] > 0 && at.y + y == c.top[k] - 1 {
						row := GROUND_PLANTS[Plant_Kind(c.plant[k] - 1)]
						if is(m, row.on) && (!row.tall || !solid(blocks, h, x, y + 2, z)) {
							append(plants, plant_quad(x, y + 1, z, Plant_Kind(c.plant[k] - 1), at.x + x, at.z + z, (corners[0] + corners[1] + corners[2] + corners[3])/4 | closed << 4 | (q.info & (7 << CROWN_SHIFT)), face_slope))
						}
					}
				}
			}
		}
	}
	greedy_merge_volume(solids[:], h, out)
	n0 := len(out)
	greedy_merge_volume(leaves[:], h, out)
	n1 := len(out)
	greedy_merge_volume(within[:], h, out)
	n2 := len(out)
	return u32(n1 - n0), u32(n2 - n1)
}

// ---- far: block columns -------------------------------------------------------------------

// One side of a box standing on a square w across with its corner at x, z: from y up h.
wall :: proc(out: ^[dynamic]Quad, x, z, w, y, h: i32, face: int, m: Mat, slope: [2]u8) {
	switch face {
	case 0: append(out, quad(x + w, y, z, h, w, 0, m, OPEN, slope))
	case 1: append(out, quad(x, y, z, w, h, 1, m, OPEN, slope))
	case 4: append(out, quad(x, y, z + w, w, h, 4, m, OPEN, slope))
	case 5: append(out, quad(x, y, z, h, w, 5, m, OPEN, slope))
	}
}

// Beyond the nearest ring the ground is drawn as columns: wide cells with heights still in
// whole metres, so a far hillside keeps the same share of tops and risers as a near one
// and takes the light the same way. Quads are grouped by quarter of the chunk, because a
// quarter is hidden when the finer chunk covering it is ready.
mesh_columns :: proc(c: ^Columns, s, y_base: i32, out: ^[dynamic]Quad, ranges: ^[4][2]u32) {
	HALF :: CHUNK/2
	inv_s := 1.0 / f32(s)
	// Light at the corners of a top face at height t: higher neighbours shade the corner they
	// stand at, in proportion to how far they rise, which matches the block rule at one metre.
	corners :: #force_inline proc(c: ^Columns, k, t: i32, inv_s: f32, crowns: bool) -> (out: [4]u16) {
		at :: #force_inline proc(c: ^Columns, idx: i32, crowns: bool) -> i32 { return c.crown[idx][1] if crowns else c.top[idx] }
		t_m1, t_p1 := at(c, k - 1, crowns) - t, at(c, k + 1, crowns) - t
		t_mP, t_pP := at(c, k - P, crowns) - t, at(c, k + P, crowns) - t
		r0 := clamp(f32(t_mP)*inv_s, 0, 1) + clamp(f32(t_m1)*inv_s, 0, 1) + clamp(f32(at(c, k - P - 1, crowns) - t)*inv_s, 0, 1)
		r1 := clamp(f32(t_pP)*inv_s, 0, 1) + clamp(f32(t_m1)*inv_s, 0, 1) + clamp(f32(at(c, k + P - 1, crowns) - t)*inv_s, 0, 1)
		r2 := clamp(f32(t_mP)*inv_s, 0, 1) + clamp(f32(t_p1)*inv_s, 0, 1) + clamp(f32(at(c, k - P + 1, crowns) - t)*inv_s, 0, 1)
		r3 := clamp(f32(t_pP)*inv_s, 0, 1) + clamp(f32(t_p1)*inv_s, 0, 1) + clamp(f32(at(c, k + P + 1, crowns) - t)*inv_s, 0, 1)
		out = {u16(15*(1 - r0*(1.0/3.0)) + 0.5), u16(15*(1 - r1*(1.0/3.0)) + 0.5), u16(15*(1 - r2*(1.0/3.0)) + 0.5), u16(15*(1 - r3*(1.0/3.0)) + 0.5)}
		return
	}
	level := rock_level(f64(s))   // which merging of the beds this cell size reads

	// 2D greedy merge of a HALF x HALF horizontal grid (face 2 tops or face 3 bottoms).
	emit_horiz_2d :: proc(grid: ^[HALF*HALF]Quad, has: ^[HALF*HALF]bool, s: i32, face: int, out: ^[dynamic]Quad) {
		same :: #force_inline proc(a, b: Quad) -> bool {
			return a.y == b.y && a.ao == b.ao && a.info == b.info && a.mat == b.mat && a.slope == b.slope && a.floor == b.floor
		}
		for lz in 0..<HALF {
			for lx := 0; lx < HALF; {
				idx := lz*HALF + lx
				if !has[idx] { lx += 1; continue }
				q := grid[idx]
				// face 2: U=+Z (a), V=+X (b). face 3: U=+X (a), V=+Z (b).
				const_x := (q.ao & 0x00FF) == (q.ao >> 8) if face == 2 else (q.ao & 0x0F0F) == ((q.ao >> 4) & 0x0F0F)
				const_z := (q.ao & 0x0F0F) == ((q.ao >> 4) & 0x0F0F) if face == 2 else (q.ao & 0x00FF) == (q.ao >> 8)
				rw := 1
				if const_x {
					for lx + rw < HALF && has[lz*HALF + lx + rw] && same(q, grid[lz*HALF + lx + rw]) do rw += 1
				}
				rh := 1
				if const_z {
					grow_z: for lz + rh < HALF {
						row := (lz + rh)*HALF + lx
						for dx in 0..<rw do if !has[row + dx] || !same(q, grid[row + dx]) do break grow_z
						rh += 1
					}
				}
				for dz in 0..<rh {
					row := (lz + dz)*HALF + lx
					for dx in 0..<rw do has[row + dx] = false
				}
				if face == 2 {
					q.a = i16(i32(rh)*s)
					q.b = u16(i32(rw)*s)
				} else {
					q.a = i16(i32(rw)*s)
					q.b = u16(i32(rh)*s)
				}
				append(out, q)
				lx += rw
			}
		}
	}

	// Active wall-quad indices from the previous column/row so runs merge across all 16 cells.
	Wall_List :: struct { idx: [16]int, n: int }
	wall_list_add :: #force_inline proc(l: ^Wall_List, id: int) {
		if l.n < len(l.idx) { l.idx[l.n] = id; l.n += 1 }
	}

	// Try to merge a wall quad with an immediately adjacent predecessor along X (faces 4, 5) or Z (faces 0, 1).
	try_merge_wall :: proc(out: ^[dynamic]Quad, prev: ^Wall_List, cur: ^Wall_List, q: Quad, s: i32) {
		f := q.info & 7
		for k in 0..<prev.n {
			id := prev.idx[k]
			p := &out[id]
			if p.info != q.info || p.mat != q.mat || p.y != q.y || p.ao != q.ao || p.slope != q.slope || p.floor != q.floor do continue
			switch f {
			case 0: // extends along +Z (b), fixed x and height a
				if p.x == q.x && p.a == q.a && i32(p.z) + i32(p.b) == i32(q.z) {
					p.b += u16(s)
					wall_list_add(cur, id)
					return
				}
			case 1: // extends along +Z (a), fixed x and height b
				if p.x == q.x && p.b == q.b && i32(p.z) + i32(p.a) == i32(q.z) {
					p.a += i16(s)
					wall_list_add(cur, id)
					return
				}
			case 4: // extends along +X (a), fixed z and height b
				if p.z == q.z && p.b == q.b && i32(p.x) + i32(p.a) == i32(q.x) {
					p.a += i16(s)
					wall_list_add(cur, id)
					return
				}
			case 5: // extends along +X (b), fixed z and height a
				if p.z == q.z && p.a == q.a && i32(p.x) + i32(p.b) == i32(q.x) {
					p.b += u16(s)
					wall_list_add(cur, id)
					return
				}
			}
		}
		id := len(out)
		append(out, q)
		wall_list_add(cur, id)
	}

	for q in 0..<4 {
		x0, z0 := i32(q & 1)*HALF, i32(q >> 1)*HALF
		start := u32(len(out))
		tops, ctops, cbots: [HALF*HALF]Quad = ---, ---, ---
		has_top, has_ctop, has_cbot: [HALF*HALF]bool
		prev_z: [HALF]Wall_List = ---
		cur_z:  [HALF]Wall_List = ---
		for li in 0..<HALF do prev_z[li].n = 0

		for lj in 0..<HALF {
			j := z0 + i32(lj)
			prev_x: Wall_List = ---
			prev_x.n = 0
			for li in 0..<HALF {
				i := x0 + i32(li)
				cell_idx := lj*HALF + li
				k := (j + 1)*P + i + 1
				cur_x: Wall_List = ---
				cur_x.n = 0
				cur_z[li].n = 0
				t := c.top[k]
				m := c.mat[k]
				slope := c.slope[k]
				if s > COARSE && t < SEA_LEVEL {
					prev_x.n = 0
					continue   // that far off nothing shows through the sea (fs_water), so open sea is no faces at all
				}

				ground := c.ground[k]
				canopy := u16(min(t - ground, 63)) << CANOPY   // none on a column with no canopy
				tq := quad(i*s, t - y_base, j*s, s, s, 2, m, corners(c, k, t, inv_s, false), slope)
				tq.info |= canopy
				if canopy != 0 do tq.floor = c.floor[k]
				tops[cell_idx] = tq
				has_top[cell_idx] = true

				// Risers down to each lower neighbour.
				sides := [4][3]i32{{1, 0, 0}, {-1, 0, 1}, {0, 1, 4}, {0, -1, 5}}
				for side in sides {
					nk := k + side.y*P + side.x
					n := c.top[nk]
					bottom := n
					edge := (side.x == 1 && i == x0 + HALF - 1) || (side.x == -1 && i == x0) ||
					        (side.y == 1 && j == z0 + HALF - 1) || (side.y == -1 && j == z0)
					if edge do bottom = min(c.ground[nk], ground) - 2*s
					bare := ground - c.ground[nk] > s + s/4 || MATERIALS[m].strength > 0
					for at := bottom; at < t; {
						wall_of, drop := m, t - at
						if bare && at < ground {
							wall_of, drop = rock_in(f32(at) + 0.5, c.under[k], level), 1
							for at + drop < ground && rock_in(f32(at + drop) + 0.5, c.under[k], level) == wall_of do drop += 1
						}
						mouth := c.hollow[k]
						if mouth[1] > mouth[0] && at < mouth[1] do drop = min(drop, mouth[0] - at if at < mouth[0] else mouth[1] - at)
						wq: Quad
						switch side.z {
						case 0: wq = quad((i + 1)*s, at - y_base, j*s, drop, s, 0, wall_of, OPEN, slope)
						case 1: wq = quad(i*s, at - y_base, j*s, s, drop, 1, wall_of, OPEN, slope)
						case 4: wq = quad(i*s, at - y_base, (j + 1)*s, s, drop, 4, wall_of, OPEN, slope)
						case 5: wq = quad(i*s, at - y_base, j*s, drop, s, 5, wall_of, OPEN, slope)
						}
						if canopy != 0 && at + drop == t do wq.info, wq.floor = wq.info | canopy, c.floor[k]
						if mouth[1] > mouth[0] && at >= mouth[0] && at < mouth[1] do wq.info |= 11 << 4
						if side.z <= 1 do try_merge_wall(out, &prev_z[li], &cur_z[li], wq, s)
						else do try_merge_wall(out, &prev_x, &cur_x, wq, s)
						at += drop
					}
				}

				// Hung tree crowns (levels 1-2).
				under, over := c.crown[k][0], c.crown[k][1]
				if over > under {
					tree := SPECIES[c.kind[k]]
					leaf_info := u16(HUNG | (1 << CANOPY))
					if c.stem[k] > 0 && under > t {
						for face in ([4]int{0, 1, 4, 5}) {
							wall(out, i*s + i32(c.stem[k] - 1)%4, j*s + i32(c.stem[k] - 1)/4, 1, t - y_base, under - t, face, tree.bark, {})
							out[len(out) - 1].info |= HUNG
						}
					}
					ct := quad(i*s, over - y_base, j*s, s, s, 2, tree.leaf, corners(c, k, over, inv_s, true), {})
					ct.info |= leaf_info
					ctops[cell_idx], has_ctop[cell_idx] = ct, true
					if under > t {
						cb := quad(i*s, under - y_base, j*s, s, s, 3, tree.leaf, OPEN, {})
						cb.info |= leaf_info
						cbots[cell_idx], has_cbot[cell_idx] = cb, true
					}
					for side in sides {
						beside := c.crown[k + side.y*P + side.x]
						edge := (side.x == 1 && i == x0 + HALF - 1) || (side.x == -1 && i == x0) ||
						        (side.y == 1 && j == z0 + HALF - 1) || (side.y == -1 && j == z0)
						if edge || beside[1] <= beside[0] do beside = {over, over}
						emit_hung_side :: proc(out: ^[dynamic]Quad, prev, cur: ^Wall_List, i, j, s, y0, h, face: i32, mat: Mat, leaf_info: u16) {
							wq: Quad
							switch face {
							case 0: wq = quad((i + 1)*s, y0, j*s, h, s, 0, mat, OPEN, {})
							case 1: wq = quad(i*s, y0, j*s, s, h, 1, mat, OPEN, {})
							case 4: wq = quad(i*s, y0, (j + 1)*s, s, h, 4, mat, OPEN, {})
							case 5: wq = quad(i*s, y0, j*s, h, s, 5, mat, OPEN, {})
							}
							wq.info |= leaf_info
							try_merge_wall(out, prev, cur, wq, s)
						}
						p_list := &prev_z[li] if side.z <= 1 else &prev_x
						c_list := &cur_z[li] if side.z <= 1 else &cur_x
						if low := min(beside[0], over); low > under do emit_hung_side(out, p_list, c_list, i, j, s, under - y_base, low - under, side.z, tree.leaf, leaf_info)
						if high := max(beside[1], under); high < over do emit_hung_side(out, p_list, c_list, i, j, s, high - y_base, over - high, side.z, tree.leaf, leaf_info)
					}
				}
				prev_x = cur_x
			}
			prev_z = cur_z
		}
		emit_horiz_2d(&tops, &has_top, s, 2, out)
		emit_horiz_2d(&ctops, &has_ctop, s, 2, out)
		emit_horiz_2d(&cbots, &has_cbot, s, 3, out)
		ranges[q] = {start, u32(len(out)) - start}
	}
}
