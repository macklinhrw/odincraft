package main

import "base:intrinsics"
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
		growth: u16,  // block volume only, four bits of moss, one of decay, one for pebbles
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
PEBBLE_FACE :: 1 << 5   // in growth, above the moss and decay fields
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

// Storage slot order for the six facings: +X, +Z, +Y, -X, -Z, -Y (cyclic compass with +Y in the
// middle and -Y last). Three of the four horizontal view/sun quadrants select contiguous slots,
// collapsing most visible chunks into a single indirect draw command.
FACE_SLOT :: [6]u8{0, 3, 2, 5, 1, 4}

// Single-pass scatter from temporary `src` into an exact-sized heap slice.
// Level 0 (`face_major = false`) stores part-major [part][slot] so lacy outer+inner leaves stay
// contiguous; levels 1..8 (`face_major = true`) store slot-major [slot][quarter] so all quarters
// of a visible facing merge into a single indirect draw.
by_face_out :: proc(src: []Quad, parts: [4][2]u32, face_major := false) -> (dst: []Quad, ranges: [4][6][2]u32) #no_bounds_check {
	if len(src) == 0 do return
	fslot := FACE_SLOT
	for p in 0..<4 do for q in src[parts[p][0]:][:parts[p][1]] do ranges[p][fslot[q.info & 7]][1] += 1
	at := u32(0)
	if face_major {
		for s in 0..<6 do for p in 0..<4 {
			ranges[p][s][0] = at
			at += ranges[p][s][1]
		}
	} else {
		for p in 0..<4 do for s in 0..<6 {
			ranges[p][s][0] = at
			at += ranges[p][s][1]
		}
	}
	dst = make([]Quad, len(src))
	next := ranges
	for p in 0..<4 do for q in src[parts[p][0]:][:parts[p][1]] {
		s := fslot[q.info & 7]
		dst[next[p][s][0]] = q
		next[p][s][0] += 1
	}
	return
}

// Read-only sentinel layers for branchless y-1 / y+1 lookups in mesh_volume.
MESH_ALL_SOLID: [P*P]u8
MESH_ALL_AIR:   [P*P]u8

@(init)
mesh_tables_init :: proc "contextless" () {
	for &v in MESH_ALL_SOLID do v = 1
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
sky_seen :: proc(blocks: []Mat, h: i32, cover: ^[P*P]i32, at: [3]i32, x, y, z: i32, n: [3]i32, box: ^Region_Box = nil) -> f32 {
	seen, all: f32
	ox, oz := region.origin.x, region.origin.y
	for d in SKY_RAYS {
		w := max(d.x*f32(n.x) + d.y*f32(n.y) + d.z*f32(n.z), 0) + 0.1
		all += w
		for i in 1..=40 {
			p := [3]f32{f32(x) + 0.5, f32(y) + 0.5, f32(z) + 0.5} + d*f32(i)*0.75
			u, v, t := i32(math.floor(p.x)), i32(math.floor(p.y)), i32(math.floor(p.z))
			if u >= -1 && t >= -1 && u <= CHUNK && t <= CHUNK {
				if v > cover[(u + 1) + (t + 1)*P] { seen += w; break }
				if solid(blocks, h, u, v, t) && !is(blocks[(u + 1) + (t + 1)*P + v*P*P], PLANT_BLOCKS) do break
			} else if box != nil {
				wx, wz := ox + at.x + u, oz + at.z + t
				if f := regions_lookup(box, f64(wx) + 0.5, f64(wz) + 0.5); f != nil {
					if rock, known := hollow_rock_in(f, wx, at.y + v, wz); rock do break
					else if !known { seen += w; break }
				} else {
					seen += w; break
				}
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
greedy_merge_volume :: proc(src: []Quad, h: i32, grid: []u32, dst: ^[dynamic]Quad, uniform_within := false) #no_bounds_check {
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
	acc := u32(0)
	for i in 0..<total_slices {
		starts[i] = acc
		acc += counts[i]
		counts[i] = starts[i]
	}
	starts[total_slices] = acc
	buckets := make([]Quad, len(src), context.temp_allocator)
	for q in src {
		f := q.info & 7
		idx := face_off[f] + slice_of(q, f)
		pos := counts[idx]
		buckets[pos] = q
		counts[idx] = pos + 1
	}

	same_face :: #force_inline proc(a, b: Quad) -> bool {
		return a.mat == b.mat && a.ao == b.ao && a.info == b.info && a.slope == b.slope && a.growth == b.growth
	}
	uv_of :: #force_inline proc(q: Quad, f: u16) -> (u, v: int) {
		switch f {
		case 0: return int(q.y), int(q.z)
		case 1: return int(q.z), int(q.y)
		case 2: return int(q.z), int(q.x)
		case 3: return int(q.x), int(q.z)
		case 4: return int(q.x), int(q.y)
		case:   return int(q.y), int(q.x)
		}
	}

	for f in u16(0)..<6 {
		if uniform_within && (f & 1) != 0 do continue   // within only emits faces 0, 2, 4
		u_dim := int(h) if (f == 0 || f == 5) else int(CHUNK)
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
			if n == 2 {
				q0, q1 := sl[0], sl[1]
				if (uniform_within && q0.mat == q1.mat) || (!uniform_within && same_face(q0, q1)) {
					u0, v0 := uv_of(q0, f)
					u1, v1 := uv_of(q1, f)
					if v0 == v1 && abs(u0 - u1) == 1 && (uniform_within || (q0.ao & 0x0F0F) == ((q0.ao >> 4) & 0x0F0F)) {
						q := q0 if u0 < u1 else q1
						q.a = 2
						append(dst, q)
						continue
					}
					if u0 == u1 && abs(v0 - v1) == 1 && (uniform_within || (q0.ao & 0x00FF) == (q0.ao >> 8)) {
						q := q0 if v0 < v1 else q1
						q.b = 2
						append(dst, q)
						continue
					}
				}
				append(dst, q0, q1)
				continue
			}

			// Every face has at least one 32-wide axis: faces 1..4 have u_dim == 32 (per-row u32 bitmask
			// jumps directly to occupied cells via count_trailing_zeros); faces 0 & 5 have v_dim == 32
			// (nonempty row bitmask + tight per-row [u_lo..u_hi] skips empty diagonal space).
			if u_dim == int(CHUNK) {
				row_mask := make([]u32, int(h) if (f == 1 || f == 4) else int(CHUNK), context.temp_allocator)
				v_lo, v_hi := len(row_mask), 0
				for q, idx in sl {
					u, v := uv_of(q, f)
					grid[v*int(CHUNK) + u] = u32(idx + 1)
					row_mask[v] |= u32(1) << uint(u)
					if v < v_lo do v_lo = v
					if v > v_hi do v_hi = v
				}
				if uniform_within {
					for v in v_lo..=v_hi {
						for row_mask[v] != 0 {
							u := int(intrinsics.count_trailing_zeros(row_mask[v]))
							row := v*int(CHUNK)
							q := sl[grid[row + u] - 1]
							qm := q.mat
							du := 1
							for u + du < int(CHUNK) {
								nid := grid[row + u + du]
								if nid == 0 || sl[nid - 1].mat != qm do break
								du += 1
							}
							dv := 1
							span_mask := u32(0xFFFFFFFF) if du == 32 else ((u32(1) << uint(du)) - 1) << uint(u)
							grow_vw1: for v + dv <= v_hi {
								if row_mask[v + dv] & span_mask != span_mask do break
								nrow := (v + dv)*int(CHUNK) + u
								for k in 0..<du {
									if sl[grid[nrow + k] - 1].mat != qm do break grow_vw1
								}
								dv += 1
							}
							for j in 0..<dv {
								row_mask[v + j] &~= span_mask
								crow := (v + j)*int(CHUNK) + u
								for k in 0..<du do grid[crow + k] = 0
							}
							q.a = i16(du)
							q.b = u16(dv)
							append(dst, q)
						}
					}
				} else {
					for v in v_lo..=v_hi {
						for row_mask[v] != 0 {
							u := int(intrinsics.count_trailing_zeros(row_mask[v]))
							row := v*int(CHUNK)
							q := sl[grid[row + u] - 1]
							const_u := (q.ao & 0x0F0F) == ((q.ao >> 4) & 0x0F0F)
							const_v := (q.ao & 0x00FF) == (q.ao >> 8)
							du := 1
							if const_u {
								for u + du < int(CHUNK) {
									nid := grid[row + u + du]
									if nid == 0 || !same_face(q, sl[nid - 1]) do break
									du += 1
								}
							}
							dv := 1
							span_mask := u32(0xFFFFFFFF) if du == 32 else ((u32(1) << uint(du)) - 1) << uint(u)
							if const_v {
								grow_v1: for v + dv <= v_hi {
									if row_mask[v + dv] & span_mask != span_mask do break
									nrow := (v + dv)*int(CHUNK) + u
									for k in 0..<du {
										if !same_face(q, sl[grid[nrow + k] - 1]) do break grow_v1
									}
									dv += 1
								}
							}
							for j in 0..<dv {
								row_mask[v + j] &~= span_mask
								crow := (v + j)*int(CHUNK) + u
								for k in 0..<du do grid[crow + k] = 0
							}
							q.a = i16(du)
							q.b = u16(dv)
							append(dst, q)
						}
					}
				}
			} else {
				// Faces 0 and 5: v_dim == 32, u_dim == h. Track active rows in a u32 bitmask and tight [u_lo..u_hi] per row.
				row_bits := u32(0)
				row_ulo: [CHUNK]int = ---
				row_uhi: [CHUNK]int = ---
				for q, idx in sl {
					u, v := uv_of(q, f)
					grid[v*u_dim + u] = u32(idx + 1)
					bit := u32(1) << uint(v)
					if row_bits & bit == 0 {
						row_bits |= bit
						row_ulo[v] = u
						row_uhi[v] = u
					} else {
						if u < row_ulo[v] do row_ulo[v] = u
						if u > row_uhi[v] do row_uhi[v] = u
					}
				}
				if uniform_within {
					for rb := row_bits; rb != 0; rb &= rb - 1 {
						v := int(intrinsics.count_trailing_zeros(rb))
						row := v*u_dim
						uhi := row_uhi[v]
						for u := row_ulo[v]; u <= uhi; {
							id := grid[row + u]
							if id == 0 { u += 1; continue }
							q := sl[id - 1]
							qm := q.mat
							du := 1
							for u + du <= uhi {
								nid := grid[row + u + du]
								if nid == 0 || sl[nid - 1].mat != qm do break
								du += 1
							}
							dv := 1
							grow_vw2: for v + dv < int(CHUNK) {
								if row_bits & (u32(1) << uint(v + dv)) == 0 do break
								if u < row_ulo[v + dv] || u + du - 1 > row_uhi[v + dv] do break
								nrow := (v + dv)*u_dim + u
								for k in 0..<du {
									nid := grid[nrow + k]
									if nid == 0 || sl[nid - 1].mat != qm do break grow_vw2
								}
								dv += 1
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
				} else {
					for rb := row_bits; rb != 0; rb &= rb - 1 {
						v := int(intrinsics.count_trailing_zeros(rb))
						row := v*u_dim
						uhi := row_uhi[v]
						for u := row_ulo[v]; u <= uhi; {
							id := grid[row + u]
							if id == 0 { u += 1; continue }
							q := sl[id - 1]
							const_u := (q.ao & 0x0F0F) == ((q.ao >> 4) & 0x0F0F)
							const_v := (q.ao & 0x00FF) == (q.ao >> 8)
							du := 1
							if const_u {
								for u + du <= uhi {
									nid := grid[row + u + du]
									if nid == 0 || !same_face(q, sl[nid - 1]) do break
									du += 1
								}
							}
							dv := 1
							if const_v {
								grow_v2: for v + dv < int(CHUNK) {
									if row_bits & (u32(1) << uint(v + dv)) == 0 do break
									if u < row_ulo[v + dv] || u + du - 1 > row_uhi[v + dv] do break
									nrow := (v + dv)*u_dim + u
									for k in 0..<du {
										nid := grid[nrow + k]
										if nid == 0 || !same_face(q, sl[nid - 1]) do break grow_v2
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
	}
}

ao_quad :: #force_inline proc(s_u0, s_u1, s_v0, s_v1, s_00, s_10, s_01, s_11: u16) -> [4]u16 {
	c :: #force_inline proc(s1, s2, sc: u16) -> u16 { return 0 if (s1 & s2) != 0 else (3 - s1 - s2 - sc)*5 }
	return {c(s_u0, s_v0, s_00), c(s_u1, s_v0, s_10), c(s_u0, s_v1, s_01), c(s_u1, s_v1, s_11)}
}

mesh_volume :: proc(blocks: []Mat, h: i32, c: ^Columns, out, plants: ^[dynamic]Quad, at: [3]i32, box: ^Region_Box = nil) -> (outer, inner: u32) #no_bounds_check {
	if h <= 0 do return 0, 0
	solids := make([dynamic]Quad, 0, 2048, context.temp_allocator)
	leaves := make([dynamic]Quad, 0, 1024, context.temp_allocator)
	within := make([dynamic]Quad, 0, 1024, context.temp_allocator)
	cover:    [P*P]i32 = ---   // the highest block in each column that is not part of a plant
	crown:    [P*P]i32 = ---
	top_any:  [P*P]i32 = ---   // highest non-air block in each column (-1 if empty)
	bot_open: [P*P]i32 = ---   // lowest layer in each column that is air or leaves (h if solid throughout)
	for k in 0..<P*P {
		cover[k], crown[k], top_any[k], bot_open[k] = -1, -1, -1, h
	}
	stride := int(P*P)
	// Compact per-block classification built in ONE cache-linear Y-outer scan:
	// 0 = Air, 1 = solid non-plant, 2 = plant non-leaf (bark/stem), 3 = leaf.
	kind_buf := make([]u8, int(h)*stride, context.temp_allocator)
	for y in i32(0)..<h {
		base := int(y)*stride
		b_row := blocks[base:base + stride]
		k_row := kind_buf[base:base + stride]
		for k in 0..<P*P {
			m := b_row[k]
			if m == .Air {
				k_row[k] = 0
				if bot_open[k] == h do bot_open[k] = y
				continue
			}
			top_any[k] = y
			tr := TRAITS[m]
			if tr & PLANT_BLOCKS == {} {
				k_row[k] = 1
				cover[k] = y
				crown[k] = -1
			} else if tr & LEAVES != {} {
				k_row[k] = 3
				crown[k] = y
				if bot_open[k] == h do bot_open[k] = y
			} else {
				k_row[k] = 2
			}
		}
	}

	col_lo: [P*P]i32 = ---
	min_y, max_y := h, i32(-1)
	for z in 0..<i32(CHUNK) {
		row_k := (z + 1)*P + 1
		pad_b: i32 = 4 if z == 0 else 0
		pad_f: i32 = 4 if z == CHUNK - 1 else 0
		for x in 0..<i32(CHUNK) {
			k := row_k + x
			y_hi := top_any[k]
			if y_hi < 0 { col_lo[k] = h; continue }
			pad_l: i32 = 4 if x == 0 else 0
			pad_r: i32 = 4 if x == CHUNK - 1 else 0
			y_lo := min(bot_open[k] - 1, bot_open[k - 1] - pad_l, bot_open[k + 1] - pad_r, bot_open[k - P] - pad_b, bot_open[k + P] - pad_f)
			if y_lo < 0 do y_lo = 0
			col_lo[k] = y_lo
			if y_lo < min_y do min_y = y_lo
			if y_hi > max_y do max_y = y_hi
		}
	}
	if min_y > max_y do return 0, 0

	// Y-outer main meshing loop: only three 1.1 KB kind layers (y-1, y, y+1) stay hot in L1 cache.
	all_solid := MESH_ALL_SOLID[:]
	all_air := MESH_ALL_AIR[:]
	for y := min_y; y <= max_y; y += 1 {
		base := int(y)*stride
		b_cur := blocks[base:base + stride]
		kd_cur := kind_buf[base:base + stride]
		kd_dn := kind_buf[base - stride:base] if y > 0 else all_solid
		kd_up := kind_buf[base + stride:base + 2*stride] if y + 1 < h else all_air
		has_y4 := y + 4 < h
		kd_y4 := kind_buf[int(y + 4)*stride:int(y + 5)*stride] if has_y4 else all_air
		has_y2 := y + 2 < h
		kd_y2 := kind_buf[int(y + 2)*stride:int(y + 3)*stride] if has_y2 else all_air

		for z in 0..<i32(CHUNK) {
			row_k := (z + 1)*P + 1
			z_rim_lo := z == 0
			z_rim_hi := z == CHUNK - 1
			for x in 0..<i32(CHUNK) {
				k := row_k + x
				ck := kd_cur[k]
				if ck == 0 || y < col_lo[k] || y > top_any[k] do continue

				n0 := kd_cur[k + 1]
				n1 := kd_cur[k - 1]
				n2 := kd_up[k]
				n3 := kd_dn[k]
				n4 := kd_cur[k + P]
				n5 := kd_cur[k - P]

				is_leaf := ck == 3
				on_rim := x == 0 || x == CHUNK - 1 || z_rim_lo || z_rim_hi
				if !is_leaf && !on_rim {
					// Fast interior cull: if all 6 neighbours are non-air, non-leaf (kind 1 or 2), skip immediately.
					if (((n0 - 1) | (n1 - 1) | (n2 - 1) | (n3 - 1) | (n4 - 1) | (n5 - 1)) & ~u8(1)) == 0 do continue
				}

				m := b_cur[k]
				slope := c.slope[k] if ck == 1 else [2]u8{}
				if is_leaf {
					if n0 == 3 do append(&within, quad(x + 1, y, z, 1, 1, 0, m, {6, 6, 6, 6}, {}))
					if n2 == 3 do append(&within, quad(x, y + 1, z, 1, 1, 2, m, {6, 6, 6, 6}, {}))
					if n4 == 3 do append(&within, quad(x, y, z + 1, 1, 1, 4, m, {6, 6, 6, 6}, {}))
				}

				// Compute visible face bitmask across all 6 faces.
				fmask: u8
				if is_leaf {
					if n0 == 0 || (x == CHUNK - 1 && kd_y4[k + 1] == 0) do fmask |= 1
					if n1 == 0 || (x == 0 && kd_y4[k - 1] == 0) do fmask |= 2
					if n2 == 0 do fmask |= 4
					if n3 == 0 do fmask |= 8
					if n4 == 0 || (z_rim_hi && kd_y4[k + P] == 0) do fmask |= 16
					if n5 == 0 || (z_rim_lo && kd_y4[k - P] == 0) do fmask |= 32
				} else {
					if n0 == 0 || n0 == 3 || (x == CHUNK - 1 && kd_y4[k + 1] == 0) do fmask |= 1
					if n1 == 0 || n1 == 3 || (x == 0 && kd_y4[k - 1] == 0) do fmask |= 2
					if n2 == 0 || n2 == 3 do fmask |= 4
					if n3 == 0 || n3 == 3 do fmask |= 8
					if n4 == 0 || n4 == 3 || (z_rim_hi && kd_y4[k + P] == 0) do fmask |= 16
					if n5 == 0 || n5 == 3 || (z_rim_lo && kd_y4[k - P] == 0) do fmask |= 32
				}
				if fmask == 0 do continue

				// Precompute per-block lighting metadata shared across all exposed faces of this block.
				crown_bits: u16
				if !is_leaf {
					cnt := u16(crown[k] > y) + u16(crown[k - 1] > y) + u16(crown[k + 1] > y) + u16(crown[k - P] > y) + u16(crown[k + P] > y)
					crown_bits = cnt << CROWN_SHIFT
				}
				has_grain := GRAIN[m] != {}
				is_wet_mat := !is_leaf && (MATERIALS[m].strength > 0 || is(m, PEBBLES))
				growth_val: u16
				if c.forest != nil {
					site := c.forest[k]
					if at.y + y == c.top[k] && is(m, {.Bark}) {
						growth_val = u16(site.moss) | u16(site.decay > 36) << 4
					} else if at.y + y == c.top[k] - 1 && m == c.mat[k] && moss_ground(m, site) {
						growth_val = u16(site.moss)
					}
				}

				nbs := [6]u8{n0, n1, n2, n3, n4, n5}
				for f in 0..<6 {
					if fmask & (1 << uint(f)) == 0 do continue
					n := FACE_N[f]
					nx, ny, nz := x + n.x, y + n.y, z + n.z
					nk := nbs[f]
					nidx := k + n.x + n.z*P

					corners: [4]u16
					switch f {
					case 0: // N=+X, U=+Y, V=+Z at nidx=k+1
						corners = ao_quad(
							u16(kd_dn[nidx] != 0), u16(kd_up[nidx] != 0),
							u16(kd_cur[nidx - P] != 0), u16(kd_cur[nidx + P] != 0),
							u16(kd_dn[nidx - P] != 0), u16(kd_up[nidx - P] != 0),
							u16(kd_dn[nidx + P] != 0), u16(kd_up[nidx + P] != 0))
					case 1: // N=-X, U=+Z, V=+Y at nidx=k-1
						corners = ao_quad(
							u16(kd_cur[nidx - P] != 0), u16(kd_cur[nidx + P] != 0),
							u16(kd_dn[nidx] != 0), u16(kd_up[nidx] != 0),
							u16(kd_dn[nidx - P] != 0), u16(kd_dn[nidx + P] != 0),
							u16(kd_up[nidx - P] != 0), u16(kd_up[nidx + P] != 0))
					case 2: // N=+Y, U=+Z, V=+X in kd_up at k
						corners = ao_quad(
							u16(kd_up[k - P] != 0), u16(kd_up[k + P] != 0),
							u16(kd_up[k - 1] != 0), u16(kd_up[k + 1] != 0),
							u16(kd_up[k - P - 1] != 0), u16(kd_up[k + P - 1] != 0),
							u16(kd_up[k - P + 1] != 0), u16(kd_up[k + P + 1] != 0))
					case 3: // N=-Y, U=+X, V=+Z in kd_dn at k
						corners = ao_quad(
							u16(kd_dn[k - 1] != 0), u16(kd_dn[k + 1] != 0),
							u16(kd_dn[k - P] != 0), u16(kd_dn[k + P] != 0),
							u16(kd_dn[k - P - 1] != 0), u16(kd_dn[k - P + 1] != 0),
							u16(kd_dn[k + P - 1] != 0), u16(kd_dn[k + P + 1] != 0))
					case 4: // N=+Z, U=+X, V=+Y at nidx=k+P
						corners = ao_quad(
							u16(kd_cur[nidx - 1] != 0), u16(kd_cur[nidx + 1] != 0),
							u16(kd_dn[nidx] != 0), u16(kd_up[nidx] != 0),
							u16(kd_dn[nidx - 1] != 0), u16(kd_dn[nidx + 1] != 0),
							u16(kd_up[nidx - 1] != 0), u16(kd_up[nidx + 1] != 0))
					case 5: // N=-Z, U=+Y, V=+X at nidx=k-P
						corners = ao_quad(
							u16(kd_dn[nidx] != 0), u16(kd_up[nidx] != 0),
							u16(kd_cur[nidx - 1] != 0), u16(kd_cur[nidx + 1] != 0),
							u16(kd_dn[nidx - 1] != 0), u16(kd_up[nidx - 1] != 0),
							u16(kd_dn[nidx + 1] != 0), u16(kd_up[nidx + 1] != 0))
					}

					// Under a roof a face is lit by its own direction and by the share of the sky it sees.
					face_slope := slope
					closed: u16
					if nk == 0 && ny < cover[nidx] {
						closed = u16(math.round(13*(1 - math.sqrt(sky_seen(blocks, h, &cover, at, nx, ny, nz, n, box)))))
						face_slope = {}
					}
					fm := grain(blocks, h, x, y, z, n, m) if has_grain else m
					q := quad(x + max(n.x, 0), y + max(n.y, 0), z + max(n.z, 0), 1, 1, f, fm, corners, face_slope)
					q.info |= closed << 4
					q.growth = growth_val
					if is(m, PEBBLES) do q.growth |= PEBBLE_FACE
					if is_leaf {
						q.info |= LEAF_FACE
						append(&leaves, q)
					} else {
						q.info |= crown_bits
						if is_wet_mat {
							wet := c.water[nidx]
							if c.stage[nidx] > 0 do wet = c.stage[nidx]
							if f == 2 do wet = max(wet, c.water[k - 1], c.water[k + 1], c.water[k - P], c.water[k + P])
							if abs(f32(at.y + y + 1) - wet) < 1 do q.info |= WET_FACE
						}
						append(&solids, q)
					}
					if f == 2 && c.plant[k] > 0 && at.y + y == c.top[k] - 1 {
						row := GROUND_PLANTS[Plant_Kind(c.plant[k] - 1)]
						if is(m, row.on) && (!row.tall || kd_y2[k] == 0) {
							append(plants, plant_quad(x, y + 1, z, Plant_Kind(c.plant[k] - 1), at.x + x, at.z + z, (corners[0] + corners[1] + corners[2] + corners[3])/4 | closed << 4 | (q.info & (7 << CROWN_SHIFT)), face_slope))
						}
					}
				}
			}
		}
	}
	grid := make([]u32, int(CHUNK)*max(int(CHUNK), int(h)), context.temp_allocator)
	greedy_merge_volume(solids[:], h, grid, out)
	n0 := len(out)
	greedy_merge_volume(leaves[:], h, grid, out)
	n1 := len(out)
	greedy_merge_volume(within[:], h, grid, out, true)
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

// A change from the eroded tile to the survey can expose a whole
// mantle of rock. At coarser levels allow for steep, filtered ridges.
column_skirt :: #force_inline proc(s: i32) -> i32 {
	return 2*s if s < DETAIL_CHUNK/CHUNK else clamp(5*s, 192, 2048)
}

// Beyond the nearest ring the ground is drawn as columns: wide cells with heights still in
// whole metres, so a far hillside keeps the same share of tops and risers as a near one
// and takes the light the same way. Quads are grouped by quarter of the chunk, because a
// quarter is hidden when the finer chunk covering it is ready.
mesh_columns :: proc(c: ^Columns, s, y_base: i32, out: ^[dynamic]Quad, ranges: ^[4][2]u32) #no_bounds_check {
	if c.mixed || s >= 8 {
		tile_mesh_columns(c, s, y_base, out, ranges)
		return
	}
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
	Wall_List :: struct { idx: [32]int, n: int }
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
		n_top, n_ctop, n_cbot := 0, 0, 0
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
				deep_dark := t <= i32(SEA_LEVEL) - DARK - 2
				canopy := u16(0) if deep_dark else u16(min(t - ground, 63)) << CANOPY   // none on a column with no canopy
				tm := Mat.Sand if deep_dark else m
				tslope := [2]u8{} if deep_dark else slope
				tao := OPEN if deep_dark else corners(c, k, t, inv_s, false)
				tq := quad(i*s, t - y_base, j*s, s, s, 2, tm, tao, tslope)
				tq.info |= canopy
				if canopy != 0 do tq.floor = c.floor[k]
				tops[cell_idx] = tq
				has_top[cell_idx] = true
				n_top += 1

				// Risers down to each lower neighbour.
				sides := [4][3]i32{{1, 0, 0}, {-1, 0, 1}, {0, 1, 4}, {0, -1, 5}}
				for side in sides {
					nk := k + side.y*P + side.x
					n := c.top[nk]
					bottom := n
					edge := (side.x == 1 && i == x0 + HALF - 1) || (side.x == -1 && i == x0) ||
					        (side.y == 1 && j == z0 + HALF - 1) || (side.y == -1 && j == z0)
					if edge && !(t <= SEA_BED && c.top[nk] <= SEA_BED) do bottom = min(c.ground[nk], ground) - 2*s
					if bottom >= t do continue
					bare := ground - c.ground[nk] > s + s/4 || MATERIALS[m].strength > 0
					// Underground quarter-edge skirts only guard LOD seams and never need bed-by-bed slicing.
					skirt_top := min(c.ground[nk], ground) - max(s/2, 2)
					for at := bottom; at < t; {
						wall_of, drop := tm, t - at
						if !deep_dark && bare && at < ground {
							if edge && at < skirt_top {
								stop := min(skirt_top, t)
								wall_of = rock_in(f32(stop) - 0.5, c.under[k], level)
								drop = stop - at
							} else {
								wall_of, drop = rock_in(f32(at) + 0.5, c.under[k], level), 1
								for at + drop < ground && rock_in(f32(at + drop) + 0.5, c.under[k], level) == wall_of do drop += 1
							}
						}
						mouth := c.hollow[k]
						if mouth[1] > mouth[0] && at < mouth[1] do drop = min(drop, mouth[0] - at if at < mouth[0] else mouth[1] - at)
						wq: Quad
						switch side.z {
						case 0: wq = quad((i + 1)*s, at - y_base, j*s, drop, s, 0, wall_of, OPEN, tslope)
						case 1: wq = quad(i*s, at - y_base, j*s, s, drop, 1, wall_of, OPEN, tslope)
						case 4: wq = quad(i*s, at - y_base, (j + 1)*s, s, drop, 4, wall_of, OPEN, tslope)
						case 5: wq = quad(i*s, at - y_base, j*s, drop, s, 5, wall_of, OPEN, tslope)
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
					n_ctop += 1
					if under > t {
						cb := quad(i*s, under - y_base, j*s, s, s, 3, tree.leaf, OPEN, {})
						cb.info |= leaf_info
						cbots[cell_idx], has_cbot[cell_idx] = cb, true
						n_cbot += 1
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
		if n_top > 0 do emit_horiz_2d(&tops, &has_top, s, 2, out)
		if n_ctop > 0 do emit_horiz_2d(&ctops, &has_ctop, s, 2, out)
		if n_cbot > 0 do emit_horiz_2d(&cbots, &has_cbot, s, 3, out)
		ranges[q] = {start, u32(len(out)) - start}
	}
}

tile_mesh_columns :: proc(c: ^Columns, s, y_base: i32, out: ^[dynamic]Quad, ranges: ^[4][2]u32) {
	HALF :: CHUNK/2
	top :: #force_inline proc(c: ^Columns, i, j: i32) -> i32 { return c.top[(j + 1)*P + i + 1] }
	// Light at the corners of a top face at height t: higher neighbours shade the corner they
	// stand at, in proportion to how far they rise, which matches the block rule at one metre.
	corners :: proc(c: ^Columns, i, j, t, s: i32, crowns: bool) -> (out: [4]u16) {
		at :: #force_inline proc(c: ^Columns, i, j: i32, crowns: bool) -> i32 { return c.crown[(j + 1)*P + i + 1][1] if crowns else c.top[(j + 1)*P + i + 1] }
		for k in 0..<4 {
			dz: i32 = 1 if k & 1 == 1 else -1
			dx: i32 = 1 if k >= 2 else -1
			rise := clamp(f32(at(c, i, j + dz, crowns) - t)/f32(s), 0, 1) +
			        clamp(f32(at(c, i + dx, j, crowns) - t)/f32(s), 0, 1) +
			        clamp(f32(at(c, i + dx, j + dz, crowns) - t)/f32(s), 0, 1)
			out[k] = u16(15*(1 - rise/3) + 0.5)
		}
		return
	}
	level := rock_level(f64(s))   // which merging of the beds this cell size reads
	// At s >= 8 (no hung trees), store horizontal coordinates & extents in cell units (0..32) so
	// 16-bit Quad coordinates never overflow even at s = 2048 m (quad_corner multiplies xz by cell).
	hs := i32(1) if s >= 8 else s
	max_run := u16(max(4096/s, 1)) if s >= 8 else u16(4096)   // cap merged top length to <= 4,096 m (ADR 0006 sagitta <= 0.28 m)
	skirt := column_skirt(s)

	for q in 0..<4 {
		x0, z0 := i32(q & 1)*HALF, i32(q >> 1)*HALF
		start := u32(len(out))
		for j in z0..<z0 + HALF {
			last := -1   // the top before this one in the row
			for i in x0..<x0 + HALF {
				t := top(c, i, j)
				m := c.mat[(j + 1)*P + i + 1]
				slope := c.slope[(j + 1)*P + i + 1]
				if s > COARSE && t < SEA_LEVEL do continue   // that far off nothing shows through the sea (fs_water), so open sea is no faces at all

				// A top level with the one before it, of the same stuff, slope and full light, lengthens that
				// one, which draws the same: open sea floor and flat ground cost a face a row, not one a cell.
				ground := c.ground[(j + 1)*P + i + 1]
				canopy := u16(min(t - ground, 63)) << CANOPY   // none on a column with no canopy
				q := quad(i*hs, t - y_base, j*hs, hs, hs, 2, m, corners(c, i, j, t, s, false), slope)
				q.info |= canopy
				if canopy != 0 do q.floor = c.floor[(j + 1)*P + i + 1]
				if l := last; l >= 0 && out[l].b < max_run && q.ao == 0xFFFF && out[l].ao == q.ao && out[l].y == q.y && out[l].info == q.info && out[l].mat == q.mat && out[l].slope == q.slope && out[l].floor == q.floor {
					out[l].b += u16(hs)
				} else {
					last = len(out)
					append(out, q)
				}

				// Risers down to each lower neighbour. On the edge of a quarter the riser runs
				// below the ground, because what lies beyond may be drawn at another
				// level: lower ground, or open air around a trunk where this level has a
				// solid crown.
				sides := [4][3]i32{{1, 0, 0}, {-1, 0, 1}, {0, 1, 4}, {0, -1, 5}}
				for side in sides {
					n := top(c, i + side.x, j + side.y)
					bottom := n
					edge := (side.x == 1 && i == x0 + HALF - 1) || (side.x == -1 && i == x0) ||
					        (side.y == 1 && j == z0 + HALF - 1) || (side.y == -1 && j == z0)
					if edge {
						base := min(c.ground[(j + side.y + 1)*P + i + side.x + 1], ground)
						bottom = base - min(2*s, 2048)
						u := c.under[(j + 1)*P + i + 1]
						if u.roof >= 1e8 {
							bottom = base - skirt
						} else if s == DETAIL_CHUNK/CHUNK && region != nil && region.on_continent {
							// One buried face instead of sampling a bed per metre.
							wall(out, i*hs, j*hs, hs, base - skirt - y_base, skirt - 2*s, int(side.z), rock_in(f32(bottom), u, level), slope)
						}
					}
					// Under opaque far sea (s > COARSE), clamp submerged wall skirts cleanly beneath sea level.
					if s > COARSE && n < SEA_LEVEL - 256 && bottom < SEA_LEVEL - 256 do bottom = SEA_LEVEL - 256
					// A riser too steep to hold soil, or cut in bare rock, shows the beds at
					// their heights, as the blocks of a face do near by. Under a canopy that is
					// the riser of the ground it stands on: a face below a wood is rock, not leaves.
					bare := ground - c.ground[(j + side.y + 1)*P + i + side.x + 1] > s + s/4 || MATERIALS[m].strength > 0
					for at := bottom; at < t; {
						wall_of, drop := m, t - at
						if bare && at < ground {
							u := c.under[(j + 1)*P + i + 1]
							if u.roof >= 1e8 && u.body != .Air {
								wall_of, drop = u.body, ground - at
							} else if rocks != nil {
								wall_of, drop = rock_in(f32(at) + 0.5, u, level), 1
								for at + drop < ground && rock_in(f32(at + drop) + 0.5, u, level) == wall_of do drop += 1
							} else {
								wall_of, drop = m, ground - at
							}
						}
						// A hollow's mouth on the face is drawn dark from afar (events.odin).
						mouth := c.hollow[(j + 1)*P + i + 1]
						if mouth[1] > mouth[0] && at < mouth[1] do drop = min(drop, mouth[0] - at if at < mouth[0] else mouth[1] - at)
						wall(out, i*hs, j*hs, hs, at - y_base, drop, int(side.z), wall_of, slope)
						if canopy != 0 && at + drop == t do out[len(out) - 1].info, out[len(out) - 1].floor = out[len(out) - 1].info | canopy, c.floor[(j + 1)*P + i + 1]   // the leaf of its side
						if mouth[1] > mouth[0] && at >= mouth[0] && at < mouth[1] do out[len(out) - 1].info |= 11 << 4
						at += drop
					}
				}

				// A single tree's crown hangs over the ground as a box of leaves, open to the air
				// beneath it, on a trunk a metre wide. Its sides show wherever the crown beside it
				// does not cover them, and whole on the edge of a quarter, where what lies beyond
				// may be drawn at another level.
				k := (j + 1)*P + i + 1
				under, over := c.crown[k][0], c.crown[k][1]
				if over <= under do continue
				leaf := c.leaf[k]
				hung := len(out)
				defer for &q in out[hung:] do q.info |= HUNG | (1 << CANOPY if q.mat == leaf else 0)
				if c.stem[k] > 0 && under > t {
					for face in ([4]int{0, 1, 4, 5}) do wall(out, i*s + i32(c.stem[k] - 1)%4, j*s + i32(c.stem[k] - 1)/4, 1, t - y_base, under - t, face, c.bark[k], {})
				}
				append(out, quad(i*s, over - y_base, j*s, s, s, 2, leaf, corners(c, i, j, over, s, true), {}))
				if under > t do append(out, quad(i*s, under - y_base, j*s, s, s, 3, leaf, OPEN, {}))
				for side in sides {
					beside := c.crown[(j + side.y + 1)*P + i + side.x + 1]
					edge := (side.x == 1 && i == x0 + HALF - 1) || (side.x == -1 && i == x0) ||
					        (side.y == 1 && j == z0 + HALF - 1) || (side.y == -1 && j == z0)
					if edge || beside[1] <= beside[0] do beside = {over, over}   // nothing beside it covers it
					if low := min(beside[0], over); low > under do wall(out, i*s, j*s, s, under - y_base, low - under, int(side.z), leaf, {})
					if high := max(beside[1], under); high < over do wall(out, i*s, j*s, s, high - y_base, over - high, int(side.z), leaf, {})
				}
			}
		}
		ranges[q] = {start, u32(len(out)) - start}
	}
}
