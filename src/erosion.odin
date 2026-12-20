package main

import "base:builtin"
import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:mem"
import "core:sync"

// The forming's simulation on one grid (land_form in land.odin runs it coarse to fine): where
// water goes from each cell (route), uplift and the cutting of rivers through rock of each strength
// (erode), creep on slopes, the sea cutting the coast back and coral building reef up to it
// (coast), and the step to a finer grid (refine). See docs/adr/0003 and docs/foundations/landforms.md.

OFFSETS :: [8][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {1, -1}, {-1, 1}, {-1, -1}}

// Maps (dy + 1)*3 + (dx + 1) for dx, dy in {-1, 0, 1} to the index in OFFSETS.
@(rodata)
OFFSET_DIR := [9]u8{7, 3, 5, 1, 0, 0, 6, 2, 4}

// Fast exact division and remainder by any grid side n in [1, 10000] for 0 <= c < n*n.
Fast_Div :: struct { n: int, mul: u64 }

fast_div_make :: #force_inline proc(n: int) -> Fast_Div {
	return {n, ((u64(1) << 40) + u64(n) - 1) / u64(n)}
}

fast_divmod :: #force_inline proc(c: int, d: Fast_Div) -> (x, y: int) {
	y = int((u64(c) * d.mul) >> 40)
	x = c - y * d.n
	return
}

// Compute edge distance directly when precomputed g.steps is absent (e.g. unit tests).
step_calc :: #force_inline proc(g: ^Grid, a: int, o: [2]int) -> f32 #no_bounds_check {
	b := a + o.y*g.n + o.x
	dx := f32(o.x) + g.jitter[b].x - g.jitter[a].x
	dz := f32(o.y) + g.jitter[b].y - g.jitter[a].y
	return g.d*math.sqrt(dx*dx + dz*dz)
}

// Distance between the nodes of a cell and a neighbour: every caller's is the cell it drains to or
// the next on a path. The neighbour's row is told from how far on it lies, as a grid is at least
// three cells across, which is faster than dividing for it.
span :: #force_inline proc(g: ^Grid, a, b: int) -> f32 #no_bounds_check {
	d := b - a
	y := int(d > 1) - int(d < -1)
	x := d - y*g.n
	if g.steps != nil do return g.steps[a][OFFSET_DIR[(y + 1)*3 + (x + 1)]]
	return step_calc(g, a, {x, y})
}

// The same to the neighbour an offset away, which the grid holds.
step :: #force_inline proc(g: ^Grid, a: int, o: [2]int) -> f32 #no_bounds_check {
	if g.steps != nil do return g.steps[a][OFFSET_DIR[(o.y + 1)*3 + (o.x + 1)]]
	return step_calc(g, a, o)
}

// Precompute exact edge lengths for all 8 OFFSETS directions from g.jitter once per grid.
grid_steps_init :: proc(g: ^Grid, skip_deep: []bool = nil, skip_deep_ok := false) {
	n := g.n
	g.steps = make([][8]f32, n*n)
	g.next_len = make([]f32, n*n)
	Steps_Ctx :: struct { g: ^Grid, skip_deep: []bool, skip_deep_ok: bool }
	sctx := Steps_Ctx{g, skip_deep, skip_deep_ok}
	shared(n, rows(n), &sctx, proc(sc: ^Steps_Ctx, lo, hi: int) {
		g := sc.g
		n, d := g.n, g.d
		jit := raw_data(g.jitter)
		st := raw_data(g.steps)
		z_raw := raw_data(g.z)
		fc_raw := raw_data(sc.skip_deep)
		skip_ok := sc.skip_deep_ok && fc_raw != nil
		m := n >> 1
		ahead := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
		offsets := OFFSETS
		#no_bounds_check for y in lo..<hi {
			row := y*n
			interior_y := y > 0 && y < n - 1
			cy_row := (y >> 1)*m
			for x in 0..<n {
				c := row + x
				if skip_ok && fc_raw[cy_row + (x >> 1)] && z_raw[c] <= -150 do continue
				ja := jit[c]
				dst := &st[c]
				if interior_y && x > 0 && x < n - 1 {
					#unroll for k in 0..<8 {
						jb := jit[c + ahead[k]]
						dx := f32(offsets[k].x) + jb.x - ja.x
						dz := f32(offsets[k].y) + jb.y - ja.y
						dst[k] = d*math.sqrt(dx*dx + dz*dz)
					}
				} else {
					for o, k in offsets {
						nx, ny := x + o.x, y + o.y
						if nx >= 0 && ny >= 0 && nx < n && ny < n {
							jb := jit[c + ahead[k]]
							dx := f32(o.x) + jb.x - ja.x
							dz := f32(o.y) + jb.y - ja.y
							dst[k] = d*math.sqrt(dx*dx + dz*dz)
						}
					}
				}
			}
		}
	})
}

// Whether a cell off the grid's edge has the sea beside it.
beside_sea :: #force_inline proc(sea: []bool, c, n: int) -> bool #no_bounds_check {
	return bool(u8(sea[c - n - 1]) | u8(sea[c - n]) | u8(sea[c - n + 1]) | u8(sea[c - 1]) | u8(sea[c + 1]) | u8(sea[c + n - 1]) | u8(sea[c + n]) | u8(sea[c + n + 1]))
}

// A binary heap of cells, the lowest first: the flood's, the tracer's and the distance to the sea's.
// The items are kept from 1 to n, so a node's children share a pair of slots, and the slot after
// the last holds HIGHEST, so a missing right child is never the smaller. Every height and cost put
// in is a float no lower than +0, and such floats stand in the order of their bits read as
// integers, which are compared faster: the heap pops what comparing them as floats did.
Heap_Item :: struct { h: f32, c: i32 }
Heap :: struct { items: [dynamic]Heap_Item, n: int }
HIGHEST :: Heap_Item{max(f32), -1}

@(private="file")
bits :: #force_inline proc(h: f32) -> u32 { return transmute(u32)h }

heap_clear :: #force_inline proc(heap: ^Heap) { heap.n = 0 }

heap_grow :: proc(heap: ^Heap, need: int) {
	old := len(heap.items)
	target := max(old*2, need, 1024)
	builtin.resize(&heap.items, target)
	for i in old..<target do heap.items[i] = HIGHEST
}

heap_push :: #force_inline proc(heap: ^Heap, item: Heap_Item) #no_bounds_check {
	n := heap.n + 1
	heap.n = n
	if len(heap.items) < n + 2 do heap_grow(heap, n + 2)
	h := raw_data(heap.items)
	h[n + 1] = HIGHEST
	ib := bits(item.h)
	i := uint(n)
	for i > 1 {
		parent := i >> 1
		if bits(h[parent].h) <= ib do break
		h[i] = h[parent]
		i = parent
	}
	h[i] = item
}

// The lowest item out. The hole it leaves is passed down the smaller child, the left on a tie, to
// the bottom, and the last item is put back up that path past every item no lower than it: the
// heap comes out as sifting the last item down from the top would leave it, item for item, which
// the order of the land's cells depends on, with no branch on which child is smaller.
heap_pop :: #force_inline proc(heap: ^Heap) -> Heap_Item #no_bounds_check {
	h := raw_data(heap.items)
	n := heap.n
	top, last := h[1], h[n]
	h[n] = HIGHEST
	n -= 1
	heap.n = n
	if n == 0 do return top
	i := uint(1)
	un := uint(n)
	for child := uint(2); child <= un; child = i << 1 {
		child += uint(bits(h[child + 1].h) < bits(h[child].h))
		h[i] = h[child]
		i = child
	}
	lb := bits(last.h)
	for i > 1 && bits(h[i >> 1].h) >= lb {
		h[i] = h[i >> 1]
		i >>= 1
	}
	h[i] = last
	return top
}

// Decide where water goes. The land is flooded from the shore upward, lowest ground
// first, so every cell is reached along a path that never climbs and hollows fill to
// their rims. The one exception is a fallen crater: its floor is broken rock and ash that
// the water sinks into, as on Aogashima's, so the flood starts again from its lowest point
// and the crater stays a closed, dry hollow. Then each cell drains to its steepest lower
// neighbour, and the land above each cell is added up.
SINK :: -2   // in `next`: the water sinks into the ground here
REV_DIR :: [8]u8{1, 0, 3, 2, 7, 6, 5, 4}

route :: proc(g: ^Grid, trace: f32 = 0.001) #no_bounds_check {
	n := g.n
	dm := fast_div_make(n)
	clear(&g.order)
	if cap(g.order) < n*n do reserve(&g.order, n*n)
	heap_clear(&g.heap)
	// Reuse g.seen as a u8 flood-parent table during route():
	//   0       = unvisited land
	//   1..8    = visited land, reached from neighbour in direction (val - 1)
	//   9       = visited shore / crater sink (flood parent is -1)
	//   sea     = initialized to 1 by copy(g.seen, g.sea), never visited as land
	// This eliminates all random g.next writes inside the flood loop and copy(g.fill, g.z)!
	copy(g.seen, g.sea)
	if g.block == nil do mem.set(raw_data(g.next), 0xFF, n*n*size_of(i32))   // unit tests without grid_make
	pdir := transmute([^]u8)raw_data(g.seen)
	sea_raw := raw_data(g.sea)
	// Check whether any border cell is land (false for all formed islands, true in small unit tests).
	no_border_land := true
	for x in 0..<n {
		if !sea_raw[x] || !sea_raw[(n - 1)*n + x] { no_border_land = false; break }
	}
	if no_border_land {
		for y in 1..<n - 1 {
			if !sea_raw[y*n] || !sea_raw[y*n + n - 1] { no_border_land = false; break }
		}
	}
	// The flood starts from the land beside the sea or the grid's edge, row by row. Away from the edge
	// eight cells are read at once, a byte each in one word, so open sea and the land away from the
	// shore are passed eight at a time.
	seed_cell :: #force_inline proc(g: ^Grid, pdir: [^]u8, c: int) #no_bounds_check {
		fh := max(g.z[c], 0.05)
		g.fill[c] = fh
		pdir[c] = 9
		heap_push(&g.heap, {fh, i32(c)})
	}
	eight :: #force_inline proc(sea: []bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&sea[c])) }
	for y in 0..<n {
		row := y*n
		for x := 0; x < n; {
			c := row + x
			if y > 0 && y < n - 1 && x > 0 && x + 9 <= n {
				shore := ~eight(g.sea, c) & 0x0101010101010101 & (eight(g.sea, c - n - 1) | eight(g.sea, c - n) | eight(g.sea, c - n + 1) | eight(g.sea, c - 1) |
					eight(g.sea, c + 1) | eight(g.sea, c + n - 1) | eight(g.sea, c + n) | eight(g.sea, c + n + 1))
				for ; shore != 0; shore &= shore - 1 do seed_cell(g, pdir, c + int(intrinsics.count_trailing_zeros(shore)) >> 3)
				x += 8
				continue
			}
			if !sea_raw[c] && (x == 0 || y == 0 || x == n - 1 || y == n - 1 || beside_sea(g.sea, c, n)) do seed_cell(g, pdir, c)
			x += 1
		}
	}
	clear(&g.sinks)
	for v in region.vents do if v.fallen {
		lowest := -1
		x0, y0, r := int((v.at.x + region.size/2)/f64(g.d)), int((v.at.y + region.size/2)/f64(g.d)), int(v.crater/g.d)
		for y in max(y0 - r, 0)..=min(y0 + r, n - 1) do for x in max(x0 - r, 0)..=min(x0 + r, n - 1) {
			if c := y*n + x; (x - x0)*(x - x0) + (y - y0)*(y - y0) <= r*r && pdir[c] == 0 && (lowest < 0 || g.z[c] < g.z[lowest]) do lowest = c
		}
		if lowest < 0 do continue
		fh := g.z[lowest]
		g.fill[lowest] = fh
		pdir[lowest] = 9
		heap_push(&g.heap, {fh, i32(lowest)})
		append(&g.sinks, i32(lowest))
	}
	offsets := OFFSETS
	rev_dir := REV_DIR
	ahead := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
	order_raw := raw_data(g.order)
	order_len := 0
	z_raw := raw_data(g.z)
	fill_raw := raw_data(g.fill)
	next_raw := raw_data(g.next)
	steps_raw := raw_data(g.steps)
	// Maximum possible edge length is < 2.8*d (|jitter| <= 0.45 -> sqrt(1.9^2 + 1.9^2) = 2.687).
	// On ~97% of hillside cells z[nb] >= item.h + max_trace, so we skip reading g.steps completely!
	max_trace := trace*(2.8*g.d)
	// Ensure heap capacity once so push inside the flood loop needs zero capacity checks.
	if len(g.heap.items) < n*n + 4 do heap_grow(&g.heap, n*n + 4)
	h_raw := raw_data(g.heap.items)
	hn := g.heap.n
	if no_border_land {
		for hn > 0 {
			// Exact register-local binary heap_pop preserving tie-breaking item-for-item.
			item := h_raw[1]
			last := h_raw[hn]
			h_raw[hn] = HIGHEST
			hn -= 1
			if hn > 0 {
				i := uint(1)
				un := uint(hn)
				for child := uint(2); child <= un; child = i << 1 {
					child += uint(bits(h_raw[child + 1].h) < bits(h_raw[child].h))
					h_raw[i] = h_raw[child]
					i = child
				}
				lb := bits(last.h)
				for i > 1 && bits(h_raw[i >> 1].h) >= lb {
					h_raw[i] = h_raw[i >> 1]
					i >>= 1
				}
				h_raw[i] = last
			}
			c := int(item.c)
			order_raw[order_len] = item.c
			order_len += 1
			open := u32(pdir[c + 1] == 0) |
				(u32(pdir[c - 1] == 0) << 1) |
				(u32(pdir[c + n] == 0) << 2) |
				(u32(pdir[c - n] == 0) << 3) |
				(u32(pdir[c + n + 1] == 0) << 4) |
				(u32(pdir[c - n + 1] == 0) << 5) |
				(u32(pdir[c + n - 1] == 0) << 6) |
				(u32(pdir[c - n - 1] == 0) << 7)
			if open == 0 do continue
			thresh := item.h + max_trace
			for ; open != 0; open &= open - 1 {
				k := int(intrinsics.count_trailing_zeros(open))
				nb := c + ahead[k]
				pdir[nb] = 1 + rev_dir[k]
				zn := z_raw[nb]
				fh := zn
				if zn < thresh {
					st_k := steps_raw[c][k] if steps_raw != nil else step_calc(g, c, offsets[k])
					fh = max(zn, item.h + trace*st_k)   // a filled hollow keeps a trace of slope
				}
				fill_raw[nb] = fh
				// Inlined register-local heap_push.
				hn += 1
				h_raw[hn + 1] = HIGHEST
				ib := bits(fh)
				pi := uint(hn)
				for pi > 1 {
					parent := pi >> 1
					if bits(h_raw[parent].h) <= ib do break
					h_raw[pi] = h_raw[parent]
					pi = parent
				}
				h_raw[pi] = {fh, i32(nb)}
			}
		}
	} else {
		for hn > 0 {
			item := h_raw[1]
			last := h_raw[hn]
			h_raw[hn] = HIGHEST
			hn -= 1
			if hn > 0 {
				i := uint(1)
				un := uint(hn)
				for child := uint(2); child <= un; child = i << 1 {
					child += uint(bits(h_raw[child + 1].h) < bits(h_raw[child].h))
					h_raw[i] = h_raw[child]
					i = child
				}
				lb := bits(last.h)
				for i > 1 && bits(h_raw[i >> 1].h) >= lb {
					h_raw[i] = h_raw[i >> 1]
					i >>= 1
				}
				h_raw[i] = last
			}
			c := int(item.c)
			order_raw[order_len] = item.c
			order_len += 1
			x, y := fast_divmod(c, dm)
			open: u32
			if x > 0 && y > 0 && x < n - 1 && y < n - 1 {
				open = u32(pdir[c + 1] == 0) |
					(u32(pdir[c - 1] == 0) << 1) |
					(u32(pdir[c + n] == 0) << 2) |
					(u32(pdir[c - n] == 0) << 3) |
					(u32(pdir[c + n + 1] == 0) << 4) |
					(u32(pdir[c - n + 1] == 0) << 5) |
					(u32(pdir[c + n - 1] == 0) << 6) |
					(u32(pdir[c - n - 1] == 0) << 7)
			} else {
				for o, k in offsets do if x + o.x >= 0 && y + o.y >= 0 && x + o.x < n && y + o.y < n do open |= u32(pdir[c + ahead[k]] == 0) << u32(k)
			}
			if open == 0 do continue
			thresh := item.h + max_trace
			for ; open != 0; open &= open - 1 {
				k := int(intrinsics.count_trailing_zeros(open))
				nb := c + ahead[k]
				pdir[nb] = 1 + rev_dir[k]
				zn := z_raw[nb]
				fh := zn
				if zn < thresh {
					st_k := steps_raw[c][k] if steps_raw != nil else step_calc(g, c, offsets[k])
					fh = max(zn, item.h + trace*st_k)
				}
				fill_raw[nb] = fh
				hn += 1
				h_raw[hn + 1] = HIGHEST
				ib := bits(fh)
				pi := uint(hn)
				for pi > 1 {
					parent := pi >> 1
					if bits(h_raw[parent].h) <= ib do break
					h_raw[pi] = h_raw[parent]
					pi = parent
				}
				h_raw[pi] = {fh, i32(nb)}
			}
		}
	}
	g.heap.n = hn
	(^runtime.Raw_Dynamic_Array)(&g.order).len = order_len
	// Every cell flooded is land, and each finds its own way down, whatever the order.
	shared(n, rows(n), g, proc(g: ^Grid, lo, hi: int) {
		n, d := g.n, g.d
		d2 := d*d
		sinks_rock := rocks.sinks
		sea_raw := raw_data(g.sea)
		pdir := transmute([^]u8)raw_data(g.seen)
		fill_raw := raw_data(g.fill)
		next_raw := raw_data(g.next)
		area_raw := raw_data(g.area)
		z_raw := raw_data(g.z)
		steps_raw := raw_data(g.steps)
		nlen_raw := raw_data(g.next_len)
		ahead := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
		offsets := OFFSETS
		eight_p :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
		#no_bounds_check for y in lo..<hi {
			row := y*n
			interior_y := y > 0 && y < n - 1
			for x := 0; x < n; {
				c := row + x
				if x + 8 <= n && eight_p(sea_raw, c) == 0x0101010101010101 {
					x += 8
					continue
				}
				if sea_raw[c] {
					x += 1
					continue
				}
				fc := fill_raw[c]
				pd := pdir[c]
				best: i32
				best_len, steepest: f32
				if interior_y && x > 0 && x < n - 1 && steps_raw != nil {
					st := steps_raw[c]
					if pd >= 1 && pd <= 8 {
						bk := int(pd - 1)
						best = i32(c + ahead[bk])
						best_len = st[bk]
						steepest = (fc - fill_raw[best])/best_len
					} else {
						best = -1
						best_len = d
						steepest = fc/d
					}
					steep_guard := steepest*0.999999
					for k in 0..<8 {
						nb := c + ahead[k]
						sea := sea_raw[nb]
						diff := fc if sea else fc - fill_raw[nb]
						if diff <= 0 do continue
						l := st[k]
						if diff <= steep_guard*l do continue
						if s := diff/l; s > steepest {
							steepest = s
							steep_guard = s*0.999999
							best = -1 if sea else i32(nb)
							best_len = d if sea else l
						}
					}
				} else {
					if pd >= 1 && pd <= 8 {
						bk := int(pd - 1)
						best = i32(c + ahead[bk])
						best_len = steps_raw[c][bk] if steps_raw != nil else step_calc(g, c, offsets[bk])
						steepest = (fc - fill_raw[best])/best_len
					} else {
						best = -1
						best_len = d
						steepest = fc/d
					}
					steep_guard := steepest*0.999999
					for o, k in offsets {
						if x + o.x < 0 || y + o.y < 0 || x + o.x >= n || y + o.y >= n do continue
						nb := c + ahead[k]
						sea := sea_raw[nb]
						diff := fc if sea else fc - fill_raw[nb]
						if diff <= 0 do continue
						l := steps_raw[c][k] if steps_raw != nil else step_calc(g, c, o)
						if diff <= steep_guard*l do continue
						if s := diff/l; s > steepest {
							steepest = s
							steep_guard = s*0.999999
							best = -1 if sea else i32(nb)
							best_len = d if sea else l
						}
					}
				}
				next_raw[c] = best
				if nlen_raw != nil do nlen_raw[c] = best_len
				area_raw[c] = d2*(wear(g, c, z_raw[c] - 0.5).runs if sinks_rock else 1)   // what sinks into the rock runs on under the ground, and cuts nothing
				x += 1
			}
		}
	})
	for c in g.sinks do if g.next[c] < 0 do g.next[c] = SINK
	area_raw := raw_data(g.area)
	#reverse for c in g.order {
		if r := next_raw[c]; r >= 0 do area_raw[r] += area_raw[c]
	}
}

// How the rock at height z in a cell wears. The rock is read where it will stand in the
// finished world, once the uplift still to come and the sea's rise have moved it, so the
// beds cut here are the beds the blocks show.
wear :: #force_inline proc(g: ^Grid, c: int, z: f32) -> Rock_Law #no_bounds_check {
	y, u := z + g.uplift[c]*g.left - g.rise, grid_under(g, c)
	law := rocks.law[rock_in(y, u, ROCK_SIM)]
	if rocks.cover != nil && y < u.cover do law.erodes *= g.bodies[c].weak
	if g.keep && land.slid[c] > 0.5 do law.erodes, law.creep = landslide.law.erodes, landslide.law.creep   // the debris wears as its blocks do
	return law
}

// The weathered fraction of the upper two metres. Fresh rock weathers at
// the soil growth rate, faster on weak beds. Cutting replaces weathered
// material with fresh rock. Solve both rates implicitly over long steps.
weathered_share :: #force_inline proc(old, cut, years, weakness: f32) -> f32 {
	grown := years*SOIL_GROWS*(0.75 + 0.25*weakness)
	return (2*old + grown)/(2 + grown + cut)
}

@(private="file")
erode_slice :: proc(g: ^Grid, cells: []i32, dt: f32) #no_bounds_check {
	z_arr := raw_data(g.z)
	fill_arr := raw_data(g.fill)
	next_arr := raw_data(g.next)
	area_arr := raw_data(g.area)
	uplift_arr := raw_data(g.uplift)
	soft_arr := raw_data(g.soft)
	face_arr := raw_data(g.face)
	load_arr := raw_data(g.load)
	weath_arr := raw_data(g.weathered)
	nlen_arr := raw_data(g.next_len)
	d, lift, keep := g.d, g.lift, g.keep
	need_load := !keep && region.shape.silt != 0
	for ci in cells {
		c := int(ci)
		r := next_arr[c]
		if r == SINK || (keep && fill_arr[c] > z_arr[c] + 0.01) {   // nothing runs on from a sink to cut it, and a lake's floor is still
			z_arr[c] += uplift_arr[c]*lift*dt
			if need_load do load_arr[c] = 0
			if !keep do weath_arr[c] = weathered_share(weath_arr[c], 0, dt, 1)
			continue
		}
		below, run: f32 = 0, d
		if r >= 0 {
			ri := int(r)
			below = z_arr[ri]
			run = nlen_arr[c] if nlen_arr != nil else span(g, c, ri)
			fr := face_arr[ri]
			if fr != 1 do face_arr[c] = 1 + (fr - 1)*math.exp(-run/100)   // a cliff the sea undercuts eases over 100 m inland
			else do face_arr[c] = 1   // as that gives where it has eased to nothing, without the exp
		}
		zc := z_arr[c]
		law := wear(g, c, zc)
		f := ERODE*soft_arr[c]*law.erodes*math.sqrt(area_arr[c])*dt/run
		up := uplift_arr[c]*lift*dt
		z := (fill_arr[c] + up + f*below)/(1 + f)
		was := zc + up
		new_z := clamp(z, below + 0.001*run, below + law.limit*run*face_arr[c])
		z_arr[c] = new_z
		cut := max(was - new_z, 0)
		if need_load do load_arr[c] = cut*d*d
		if !keep do weath_arr[c] = weathered_share(weath_arr[c], cut, dt, law.erodes)
	}
	if need_load {
		#reverse for ci in cells {
			if r := next_arr[ci]; r >= 0 do load_arr[r] += load_arr[ci]
		}
	}
}

// One step of uplift and cutting, worked from the shore upward so each cell knows where
// the cell below it has ended up. Solving for the new height rather than stepping toward
// it keeps the result steady however long the step. Weak rock is cut faster and holds a
// gentler slope. Disjoint coastal drainage basins are worked in parallel while keeping each
// basin's cells in the exact relative order of g.order so load sums stay bit-identical.
ERODE_GROUPS :: 16
erode :: proc(g: ^Grid, dt: f32) #no_bounds_check {
	m := len(g.order)
	if alone || m < 16384 || (helping.cores > 0 && sync.atomic_load(&helping.active_islands) >= helping.cores) {
		erode_slice(g, g.order[:], dt)
		return
	}
	if len(g.basin) < g.n*g.n do g.basin = make([]u8, g.n*g.n)
	if len(g.grouped) < g.n*g.n do g.grouped = make([]i32, g.n*g.n)
	basin := raw_data(g.basin)
	next_arr := raw_data(g.next)
	area_arr := raw_data(g.area)
	order_arr := g.order[:]
	grp_area: [ERODE_GROUPS]f32
	counts: [ERODE_GROUPS]int
	for ci in order_arr {
		c := int(ci)
		r := next_arr[c]
		grp: u8
		if r < 0 {
			best_g := 0
			best_a := grp_area[0]
			for k in 1..<ERODE_GROUPS {
				if grp_area[k] < best_a {
					best_a = grp_area[k]
					best_g = k
				}
			}
			grp = u8(best_g)
			grp_area[best_g] += area_arr[c]
		} else {
			grp = basin[r]
		}
		basin[c] = grp
		counts[grp] += 1
	}
	starts, pos: [ERODE_GROUPS]int
	off := 0
	for k in 0..<ERODE_GROUPS {
		starts[k] = off
		pos[k] = off
		off += counts[k]
	}
	grouped := raw_data(g.grouped)
	for ci in order_arr {
		grp := basin[ci]
		grouped[pos[grp]] = ci
		pos[grp] += 1
	}
	Erode_Task :: struct {
		g:      ^Grid,
		dt:     f32,
		ranges: [ERODE_GROUPS][2]int,
	}
	task := Erode_Task{g = g, dt = dt}
	n_tasks := 0
	for k in 0..<ERODE_GROUPS {
		if counts[k] > 0 {
			task.ranges[n_tasks] = {starts[k], starts[k] + counts[k]}
			n_tasks += 1
		}
	}
	for i in 1..<n_tasks {
		key := task.ranges[i]
		kl := key[1] - key[0]
		j := i - 1
		for j >= 0 && (task.ranges[j][1] - task.ranges[j][0]) < kl {
			task.ranges[j + 1] = task.ranges[j]
			j -= 1
		}
		task.ranges[j + 1] = key
	}
	shared(n_tasks, 1, &task, proc(t: ^Erode_Task, lo, hi: int) {
		for k in lo..<hi {
			r := t.ranges[k]
			erode_slice(t.g, t.g.grouped[r[0]:r[1]], t.dt)
		}
	})
}

creep :: proc(g: ^Grid, dt: f32) {
	Creep :: struct { g: ^Grid, k: f32 }
	rounds := int(math.ceil(CREEP*dt/(0.2*g.d*g.d)))
	cr := Creep{g, CREEP*dt/(f32(rounds)*g.d*g.d)}
	for _ in 0..<rounds {
		// Write the next height directly into g.fill (free until the next route) and swap,
		// halving shared() barriers and memory traffic.
		shared(g.n, rows(g.n), &cr, proc(cr: ^Creep, lo, hi: int) {
			g, n := cr.g, cr.g.n
			src := raw_data(g.z)
			dst := raw_data(g.fill)
			sea := raw_data(g.sea)
			weath := raw_data(g.weathered)
			base_mantle := region.story.mantle
			has_mantle := region.shape.skew > 0 || base_mantle > 0
			two_d := 2*g.d
			k := cr.k
			eight_p :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
			#no_bounds_check for y in lo..<hi {
				row := y*n
				if y == 0 || y == n - 1 {
					for x in 0..<n do dst[row + x] = src[row + x]
					continue
				}
				dst[row] = src[row]
				dst[row + n - 1] = src[row + n - 1]
				for x := 1; x < n - 1; {
					c := row + x
					if x + 8 < n && eight_p(sea, c) == 0x0101010101010101 {
						for j in 0..<8 do dst[c + j] = src[c + j]
						x += 8
						continue
					}
					if sea[c] {
						dst[c] = src[c]
						x += 1
						continue
					}
					// Ash on volcanoes and weathered debris on the ranges creep
					// where they can collect. Bare faces follow the rock alone.
					oc := max(src[c], 0)
					ol := max(src[c - 1], 0)
					or_ := max(src[c + 1], 0)
					ou := max(src[c - n], 0)
					od := max(src[c + n], 0)
					rate := wear(g, c, oc).creep
					mantle := base_mantle
					if has_mantle do mantle += 0.14*weath[c]
					if mantle > rate do rate = math.lerp(mantle, rate, smoothstep(0.7, 1.2, math.hypot(or_ - ol, od - ou)/two_d))
					dst[c] = max(oc + k*rate*(ol + or_ + ou + od - 4*oc), 0.02)
					x += 1
				}
			}
		})
		g.z, g.fill = g.fill, g.z
		if land.grid == g do land.z[0] = g.z
	}
}

// The sea cuts its shore back to a platform just under the water, and the land behind, which
// goes on rising, stands over it as a cliff at the steepest its rock holds. The waves wear away
// rock by how much open sea lies around a shore and toward the swell, so headlands and shores
// facing the swell give way, bays and lee shores are spared, and weak rock gives way faster
// than strong. What they wear away is the whole cliff, so a low shore is cut back quickly and a
// high one slowly; and they break on the platform they leave, so a coast that has cut a wide
// shallow one retreats only as fast as the platform is worn deeper.
WAVES     :: 0.3    // m² of a rock that erodes at 1 worn from each metre of shore a year, open to the swell all round
FETCH     :: 500    // metres around a shore cell, and toward the swell, over which the sea is counted
PLATFORM  :: 2      // metres under the sea that a cut shore is left,
ABRADE    :: 1e-5   // and m/yr the waves wear it lower, slowing to nothing at
WAVE_BASE :: 20     // this depth, so a platform deepens away from its cliff
SHELTER   :: 0.07   // exposure below which the waves neither undercut a shore nor carry silt off
// What a stream brings settles out of the still water of a sheltered bay up to its surface, and the
// tides and floods lay it a little higher by the mouth: a flat of silt that falls gently away from
// the mouth under the water to a foot, under which its front falls steeply to the bay's floor. (Every
// figure a guess; mud flats fall about 1 in 1,000 on wide tidal coasts, more steeply in a small bay.)
FLAT      :: 1      // metres over the sea it is built to by the mouth,
FLAT_FALL :: 0.005  // falling this many metres for each metre out from the mouth,
FLAT_FOOT :: -1.5   // to this far under the sea at most
REEF_DEPTH :: 30    // metres: coral grows up toward the sea from water no deeper than this,
REEF_TOP   :: 1.5   // and to this far under it: the reef's flat, just under the lowest tides

// The sea cells above and to the left of each corner of the grid, so that the share of sea in
// any square is four reads.
sea_table :: proc(g: ^Grid, allocator := context.temp_allocator, into: []i32 = nil) -> []i32 #no_bounds_check {
	n := g.n
	w := n + 1
	open := into if into != nil else make([]i32, w*w, allocator)
	sea := raw_data(g.sea)
	op := raw_data(open)
	for y in 0..<n {
		row: i32
		srow := sea[y*n:]
		prev := op[y*w:]
		curr := op[(y + 1)*w:]
		for x in 0..<n {
			row += i32(srow[x])
			curr[x + 1] = prev[x + 1] + row
		}
	}
	return open
}

// The share of sea in a square r cells either side of a cell.
share :: #force_inline proc(open: []i32, n, x, y, r: int) -> f32 #no_bounds_check {
	x0, y0, x1, y1 := clamp(x - r, 0, n), clamp(y - r, 0, n), clamp(x + r + 1, 0, n), clamp(y + r + 1, 0, n)
	w := n + 1
	return f32(open[y1*w + x1] - open[y0*w + x1] - open[y1*w + x0] + open[y0*w + x0])/f32(max((x1 - x0)*(y1 - y0), 1))
}

coast :: proc(g: ^Grid, dt: f32) #no_bounds_check {
	n := g.n
	dm := fast_div_make(n)
	if g.open == nil do g.open = make([]i32, (n + 1)*(n + 1))
	// Where the sea floor rises with the island, and in a warm sea coral builds a reef up from it to
	// just under the sea wherever the water is shallow enough, which grows out as a flat at the sea's
	// level while the sea stands, so that each stand of the sea leaves a terrace as the island rises.
	if sh := region.shape; sh.bank > 0 || sh.reef > 0 do for c in 0..<n*n do if g.sea[c] {
		g.z[c] += f32(sh.bank)*g.uplift[c]*g.lift*dt
		if g.z[c] > -REEF_DEPTH && g.z[c] < -REEF_TOP do g.z[c] = min(g.z[c] + f32(sh.reef)*dt, -REEF_TOP)
		if g.z[c] > 0 do g.sea[c], g.cut[c] = false, 0
	}
	open := sea_table(g, into = g.open)
	// Each cell on its own, shared among threads: the platform wears deeper, and each land cell beside
	// the sea is marked in `seen`, which is free to use, since route rebuilds it.
	Wear :: struct { g: ^Grid, dt: f32 }
	w := Wear{g, dt}
	shared(n, n if n <= 320 else max(n/8, 32), &w, proc(w: ^Wear, lo, hi: int) {
		g, n, dt := w.g, w.g.n, w.dt
		sea := raw_data(g.sea)
		z := raw_data(g.z)
		seen := raw_data(g.seen)
		eight_p :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
		#no_bounds_check for y in lo..<hi {
			row := y*n
			interior_y := y > 0 && y < n - 1
			for x := 0; x < n; {
				c := row + x
				if interior_y && x > 0 && x + 9 <= n {
					cur := eight_p(sea, c)
					if cur == 0x0101010101010101 {
						#unroll for j in 0..<8 {
							zj := z[c + j]
							if zj > -WAVE_BASE do z[c + j] = zj - ABRADE*dt*(1 + zj/WAVE_BASE)
						}
						x += 8
						continue
					}
					if cur == 0 {
						shore := 0x0101010101010101 & (eight_p(sea, c - n - 1) | eight_p(sea, c - n) | eight_p(sea, c - n + 1) |
							eight_p(sea, c - 1) | eight_p(sea, c + 1) |
							eight_p(sea, c + n - 1) | eight_p(sea, c + n) | eight_p(sea, c + n + 1))
						intrinsics.unaligned_store((^u64)(&seen[c]), shore)
						x += 8
						continue
					}
				}
				if sea[c] {
					if z[c] > -WAVE_BASE do z[c] -= ABRADE*dt*(1 + z[c]/WAVE_BASE)
				} else {
					seen[c] = beside_sea(g.sea, c, n)
				}
				x += 1
			}
		}
	})
	r := max(int(FETCH/g.d), 2)
	bearing := math.to_radians(f32(region.shape.swell))
	ahead := [2]int{int(math.round(math.sin(bearing)*f32(r))), int(math.round(-math.cos(bearing)*f32(r)))}
	back := max(int(100/g.d), 1)   // the cliff is the highest ground this many cells inland
	seen := raw_data(g.seen)
	z_raw := raw_data(g.z)
	sea_raw := raw_data(g.sea)
	next_raw := raw_data(g.next)
	cut_raw := raw_data(g.cut)
	face_raw := raw_data(g.face)
	weath_raw := raw_data(g.weathered)
	// Collect initial shore cells and compute their exposure/cliff/deep in parallel on medium/large grids.
	// Any cell whose 100 m box intersects an earlier collapse on this step recomputes fresh sequentially.
	Shore_Info :: struct { exposed, cut_add: f32 }
	shore_cells := make([dynamic]i32, 0, min(len(g.order), 8192), context.temp_allocator)
	for ci in g.order do if seen[ci] do append(&shore_cells, ci)
	shore_info := make([]Shore_Info, len(shore_cells), context.temp_allocator)
	if len(shore_cells) > 0 {
		Cliff_Ctx :: struct {
			g:      ^Grid,
			open:   []i32,
			cells:  []i32,
			info:   []Shore_Info,
			dm:     Fast_Div,
			r, back: int,
			ahead:  [2]int,
			dt:     f32,
		}
		cctx := Cliff_Ctx{g, open, shore_cells[:], shore_info, dm, r, back, ahead, dt}
		part := len(shore_cells) if n <= 160 || len(shore_cells) < 512 else max(len(shore_cells)/16, 64)
		shared(len(shore_cells), part, &cctx, proc(cc: ^Cliff_Ctx, lo, hi: int) {
			g, n, back, dt := cc.g, cc.g.n, cc.back, cc.dt
			z_raw := raw_data(g.z)
			#no_bounds_check for idx in lo..<hi {
				c := int(cc.cells[idx])
				x, y := fast_divmod(c, cc.dm)
				exposed := exposure(cc.open, n, x, y, cc.r, cc.ahead)
				cut_add: f32
				if exposed >= SHELTER {
					hi_z, lo_z := f32(0), f32(0)
					j0, j1 := max(y - back, 0), min(y + back, n - 1)
					i0, i1 := max(x - back, 0), min(x + back, n - 1)
					for j in j0..=j1 {
						zrow := z_raw[j*n:]
						for i in i0..=i1 {
							zv := zrow[i]
							hi_z = max(hi_z, zv)
							lo_z = min(lo_z, zv)
						}
					}
					law := wear(g, c, 0.5)
					cut_add = WAVES*dt*exposed*law.erodes*min(-lo_z/WAVE_BASE, 1)/(hi_z + PLATFORM)
				}
				cc.info[idx] = {exposed, cut_add}
			}
		})
	}
	if len(g.dirty_stamp) < n*n do g.dirty_stamp = make([]i32, n*n)
	g.dirty_seq += 1
	stamp := g.dirty_seq
	dstamp := raw_data(g.dirty_stamp)
	any_collapsed := false
	si := 0
	for ci in g.order {
		c := int(ci)
		if !seen[c] do continue
		from_pre := si < len(shore_cells) && shore_cells[si] == ci
		if from_pre do si += 1
		x, y := fast_divmod(c, dm)
		dirty := !from_pre || (any_collapsed && dstamp[c] == stamp)
		exposed: f32
		if !dirty {
			inf := shore_info[si - 1]
			exposed = inf.exposed
			if exposed >= SHELTER do cut_raw[c] += inf.cut_add
		} else {
			exposed = exposure(open, n, x, y, r, ahead)
			if exposed >= SHELTER {
				hi_z, lo_z := f32(0), f32(0)   // the highest ground and the deepest water within 100 m
				j0, j1 := max(y - back, 0), min(y + back, n - 1)
				i0, i1 := max(x - back, 0), min(x + back, n - 1)
				for j in j0..=j1 {
					zrow := z_raw[j*n:]
					for i in i0..=i1 {
						zv := zrow[i]
						hi_z = max(hi_z, zv)
						lo_z = min(lo_z, zv)
					}
				}
				law := wear(g, c, 0.5)
				cut_raw[c] += WAVES*dt*exposed*law.erodes*min(-lo_z/WAVE_BASE, 1)/(hi_z + PLATFORM)
			}
		}
		if cut_raw[c] >= g.d {
			z_raw[c], sea_raw[c], weath_raw[c], next_raw[c] = -PLATFORM, true, 0, -1
			for o in OFFSETS do seen[c + o.y*n + o.x] = true   // the cells after it beside it now lie beside the sea
			any_collapsed = true
			j0, j1 := max(y - back, 0), min(y + back, n - 1)
			i0, i1 := max(x - back, 0), min(x + back, n - 1)
			for j in j0..=j1 {
				drow := dstamp[j*n:]
				for i in i0..=i1 do drow[i] = stamp
			}
		}
		// A face the waves undercut stands steeper than the rock holds on a hillside: up to twice
		// as steep where the shore is open, and no steeper than a hillside where it is sheltered.
		face_raw[c] = 1 + smoothstep(SHELTER, 0.2, exposed)
	}

	// Follow each stream's load through the connected, sheltered water of its bay.
	if region.shape.silt == 0 do return
	if g.reached == nil do g.reached = make([]i32, n*n)
	for ci in g.order do if g.next[ci] == -1 && g.area[ci] >= CHANNEL_AREA && g.load[ci] > 0 {
		bay_fill(g, ci, g.load[ci]*f32(region.shape.silt), r, ahead, &g.bed)
	}
}

Deposit :: struct { c: int, distance, thickness: f32 }

// Distance by water round headlands, in metres between the same nodes the stream ran down.
// Counting steps made a diagonal as short as a straight and left the bays full of squares.
// The flood's heap and fill are free until the next route.
bay_fill :: proc(g: ^Grid, mouth: i32, load: f32, r: int, ahead: [2]int, bed: ^[dynamic]Deposit) #no_bounds_check {
	n := g.n
	dm := fast_div_make(n)
	clear(bed)
	g.mouths += 1
	mouths := g.mouths
	heap_clear(&g.heap)
	heap_push(&g.heap, {0, mouth})
	FRONT :: 80   // width in metres over which the deposit thins out into the deeper bay
	need, room, edge := load/(g.d*g.d), f32(0), f32(1e9)
	sea_raw := raw_data(g.sea)
	z_raw := raw_data(g.z)
	fill_raw := raw_data(g.fill)
	reached_raw := raw_data(g.reached)
	steps_raw := raw_data(g.steps)
	offsets := OFFSETS
	for g.heap.n > 0 {
		item := heap_pop(&g.heap)
		k := int(item.c)
		if item.h > edge + FRONT do break
		kx, ky := fast_divmod(k, dm)
		if item.c != mouth {
			if item.h > fill_raw[k] do continue
			waves := exposure(g.open, n, kx, ky, r, ahead)
			if waves >= SHELTER do continue
			// As the water opens to the swell, only the deeper bed keeps its silt.
			top := max(FLAT - FLAT_FALL*item.h, FLAT_FOOT) - WAVE_BASE*smoothstep(0.8*SHELTER, SHELTER, waves)
			if thick := top - z_raw[k]; thick > 0 {
				append(bed, Deposit{k, item.h, thick})
				room += thick
				if room >= need do edge = min(edge, item.h)
			}
		}
		if steps_raw != nil {
			st := steps_raw[k]
			for o, dir in offsets {
				x, y := kx + o.x, ky + o.y
				if x < 0 || y < 0 || x >= n || y >= n do continue
				c := y*n + x
				if !sea_raw[c] || i32(c) == mouth do continue
				d := item.h + st[dir]
				if reached_raw[c] == mouths && fill_raw[c] <= d do continue
				reached_raw[c], fill_raw[c] = mouths, d
				heap_push(&g.heap, {d, i32(c)})
			}
		} else {
			for o in offsets {
				x, y := kx + o.x, ky + o.y
				if x < 0 || y < 0 || x >= n || y >= n do continue
				c := y*n + x
				if !sea_raw[c] || i32(c) == mouth do continue
				d := item.h + step_calc(g, k, o)
				if reached_raw[c] == mouths && fill_raw[c] <= d do continue
				reached_raw[c], fill_raw[c] = mouths, d
				heap_push(&g.heap, {d, i32(c)})
			}
		}
	}
	// The front ends between the first distance that could take the whole load if filled
	// to the brim, and one front-width farther. Share the last of the silt over that slope.
	lo, hi := edge, edge + FRONT
	if room >= need do for _ in 0..<20 {
		end, sum := (lo + hi)/2, f32(0)
		for p in bed^ do sum += p.thickness*smoothstep(0, FRONT, end - p.distance)
		if sum > need do hi = end
		else do lo = end
	}
	for p in bed^ {
		z_raw[p.c] += p.thickness*smoothstep(0, FRONT, lo - p.distance)
		if z_raw[p.c] > 0 do sea_raw[p.c] = false
	}
}

// How open a shore is to the waves: the share of open sea around it, squared, and more where
// the sea toward the swell is open too.
exposure :: #force_inline proc(open: []i32, n, x, y, r: int, ahead: [2]int) -> f32 #no_bounds_check {
	around := share(open, n, x, y, r)
	return around*around*(0.3 + 0.7*share(open, n, x + ahead.x, y + ahead.y, r))
}

// The same land and sea bed at twice the detail: land and sea are where the coarse grid has
// them, with the coast the waves cut and the sea bed they wore. Fused with grid initialization
// so deep open-sea cells skip unnecessary rock/uplift/noise work cleanly.
refine :: proc(coarse: ^Grid) -> ^Grid {
	n := coarse.n*2
	g := new(Grid)
	g.n, g.d, g.left = n, f32(region.size)/f32(n), coarse.left
	g.block = make([]u8, 10*room(n, f32) + room(n, i32) + room(n, [2]f32) + 2*room(n, bool))
	b, at := g.block, 0
	g.z, g.fill, g.area = carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32)
	g.uplift, g.soft, g.base, g.cut, g.face, g.load = carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32), carve(b, &at, n, f32)
	g.weathered = carve(b, &at, n, f32)
	if rocks_held() do g.bodies = make([]Grid_Body, n*n)
	g.next, g.jitter, g.seen, g.sea = carve(b, &at, n, i32), carve(b, &at, n, [2]f32), carve(b, &at, n, bool), carve(b, &at, n, bool)
	mem.set(raw_data(g.next), 0xFF, n*n*size_of(i32))

	has_faults := false
	for body in rocks.bodies do if body.what == .Fault { has_faults = true; break }
	// Deep open-sea cells (<= -150 m in the coarse 3x3 neighbourhood) can skip rock_base/uplift/soft
	// whenever no bank uplift, reef growth, or late vent can raise them above sea level.
	can_skip_deep := region.shape.bank == 0 && region.shape.reef == 0
	if can_skip_deep {
		for p in region.history do if p.vents > 0 && f32(p.cell) <= g.d {
			can_skip_deep = false
			break
		}
	}
	// Precompute coarse cells whose 5x5 neighbourhood holds identical z <= 0 so refine() can
	// skip noise() + bilinear lerp with 100% bit-identical results (warp is in [-0.8, +0.8], so
	// fine cells at 2*cx..2*cx+1 only ever sample coarse cells in cx-2..cx+2).
	m := coarse.n
	flat_coarse := make([]bool, m*m, context.temp_allocator)
	{
		cz := raw_data(coarse.z)
		fc := raw_data(flat_coarse)
		#no_bounds_check for cy in 2..<m - 2 {
			crow := cy*m
			for cx in 2..<m - 2 {
				z0 := cz[crow + cx]
				if z0 > 0 do continue
				same := true
				check: for dy in -2..=2 {
					r := (cy + dy)*m + cx
					for dx in -2..=2 do if cz[r + dx] != z0 {
						same = false
						break check
					}
				}
				fc[crow + cx] = same
			}
		}
	}
	Ref_Ctx :: struct { g, coarse: ^Grid, flat_coarse: []bool, has_faults, can_skip_deep: bool }
	rctx := Ref_Ctx{g, coarse, flat_coarse, has_faults, can_skip_deep}
	shared(g.n, rows(g.n), &rctx, proc(rc: ^Ref_Ctx, lo, hi: int) {
		g, coarse := rc.g, rc.coarse
		n, m := g.n, coarse.n
		cz := raw_data(coarse.z)
		cface := raw_data(coarse.face)
		cweath := raw_data(coarse.weathered)
		fc_raw := raw_data(rc.flat_coarse)
		gz := raw_data(g.z)
		gsea := raw_data(g.sea)
		gface := raw_data(g.face)
		gweath := raw_data(g.weathered)
		gjit := raw_data(g.jitter)
		gsoft := raw_data(g.soft)
		gbase := raw_data(g.base)
		guplift := raw_data(g.uplift)
		gbodies := raw_data(g.bodies)
		d, d64, half := g.d, f64(g.d), region.size/2
		s6, s7, s8 := seed + 6 + u32(n), seed + 7 + u32(n), seed + 8 + u32(n)
		s11, s12, s10 := seed + 11 + u32(n), seed + 12 + u32(n), seed + 10
		no_cover := rocks.cover == nil
		has_bodies := g.bodies != nil
		has_faults := rc.has_faults
		can_skip_deep := rc.can_skip_deep
		#no_bounds_check for y in lo..<hi {
			row := y*n
			fy9 := f64(y)/9
			fv0 := (f32(y) + 0.5)/2 - 0.5
			iy := i32(y)
			pz := (f64(y) + 0.5)*d64 - half
			cy := y >> 1
			cy_row := cy*m
			for x in 0..<n {
				c := row + x
				ix := i32(x)
				gjit[c] = [2]f32{hash01(ix, iy, s7) - 0.5, hash01(ix, iy, s8) - 0.5}*0.9
				cx := x >> 1
				z: f32
				k_ref: int
				if fc_raw[cy_row + cx] {
					z = cz[cy_row + cx]
				} else {
					// Read the coarse land through a gentle warp, so a valley that ran straight along the
					// coarse grid comes out winding. The steps that follow settle it.
					fx9 := f64(x)/9
					wx, _, _ := noise(fx9, fy9, s11)
					wz, _, _ := noise(fx9, fy9, s12)
					u, v := (f32(x) + 0.5)/2 - 0.5 + 1.6*(wx - 0.5), fv0 + 1.6*(wz - 0.5)
					x0, y0 := clamp(int(math.floor(u)), 0, m - 2), clamp(int(math.floor(v)), 0, m - 2)
					tu, tv := clamp(u - f32(x0), 0, 1), clamp(v - f32(y0), 0, 1)
					k_ref = y0*m + x0
					z = math.lerp(math.lerp(cz[k_ref], cz[k_ref + 1], tu), math.lerp(cz[k_ref + m], cz[k_ref + m + 1], tu), tv)
				}
				if z <= 0 {
					gsea[c] = true
					gz[c] = z
					gface[c] = 1
					if can_skip_deep && z <= -150 do continue
				} else {
					gsea[c] = false
					gface[c] = cface[k_ref]
					gweath[c] = cweath[k_ref]
					// A little roughness, so the finer streams have something to start from.
					gz[c] = max(z, 0.3) + 0.03*d*(hash01(ix, iy, s10) - 0.5)
				}
				px := (f64(x) + 0.5)*d64 - half
				s := shore(px, pz, true)
				soft := math.exp(0.8*(hash01(ix, iy, s6) - 0.5))
				weak := rock_weak(px, pz) if has_faults else f32(1)
				if no_cover do soft *= weak
				gsoft[c] = soft
				u := rock_base(px, pz, LAND_CELL)
				gbase[c] = u.base
				if has_bodies do gbodies[c] = {u.cover, u.roof, u.body, weak}
				guplift[c] = uplift_at(px, pz, s)
			}
		}
	})
	grid_steps_init(g, flat_coarse, can_skip_deep && n >= 320)
	grid_free(coarse)
	return g
}
