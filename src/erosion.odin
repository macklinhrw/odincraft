package main

import "base:builtin"
import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:mem"
import "core:simd"
import "core:sync"

@(private="file") F4 :: #simd[4]f32
@(private="file") F8 :: #simd[8]f32
@(private="file") U8 :: #simd[8]u32
@(private="file") I8 :: #simd[8]i32
@(private="file") B8 :: #simd[8]u8

Erode_Law :: struct { erodes, limit: f32 }

grid_laws_init :: proc(g: ^Grid) #no_bounds_check {
	if len(g.erode_law) == STACK_LEN do return
	g.erode_law = make([]Erode_Law, STACK_LEN)
	g.creep_law = make([]f32, STACK_LEN)
	tbl := &rocks.table[ROCK_SIM]
	elaw := raw_data(g.erode_law)
	claw := raw_data(g.creep_law)
	for i in 0..<STACK_LEN {
		law := rocks.law[tbl[i]]
		elaw[i] = {law.erodes, law.limit}
		claw[i] = law.creep
	}
}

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
grid_steps_init :: proc(g: ^Grid, skip_deep: []bool = nil, skip_deep_ok := false, skip_z: f32 = -150, vx0 := 0, vy0 := 0, vx1 := -1, vy1 := -1) {
	n := g.n
	if len(g.steps) != n*n do g.steps = sparse_make([8]f32, n*n)
	Steps_Ctx :: struct { g: ^Grid, skip_deep: []bool, skip_deep_ok: bool, skip_z: f32, vx0, vy0, vx1, vy1: int }
	sctx := Steps_Ctx{g, skip_deep, skip_deep_ok, skip_z, vx0, vy0, vx1, vy1}
	shared(n, rows(n), &sctx, proc(sc: ^Steps_Ctx, lo, hi: int) {
		g := sc.g
		n, d := g.n, g.d
		jit := raw_data(g.jitter)
		st := raw_data(g.steps)
		z_raw := raw_data(g.z)
		fc_raw := raw_data(sc.skip_deep)
		skip_ok := sc.skip_deep_ok && fc_raw != nil
		skip_z := sc.skip_z
		any_z_skip := sc.skip_deep_ok && skip_z > -150
		m := n >> 1
		ahead := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
		offsets := OFFSETS
		vx0, vy0, vx1, vy1 := sc.vx0, sc.vy0, sc.vx1, sc.vy1
		ox := F8{1, -1, 0, 0, 1, 1, -1, -1}
		oz := F8{0, 0, 1, -1, 1, -1, 1, -1}
		dv := F8(d)
		#no_bounds_check for y in lo..<hi {
			row := y*n
			interior_y := y > 0 && y < n - 1
			cy_row := (y >> 1)*m
			in_vy := y >= vy0 && y <= vy1
			for x in 0..<n {
				c := row + x
				if skip_ok && !(in_vy && x >= vx0 && x <= vx1) && z_raw[c] <= skip_z && (any_z_skip || fc_raw[cy_row + (x >> 1)]) do continue
				ja := jit[c]
				dst := &st[c]
				if interior_y && x > 0 && x < n - 1 {
					j0, j1, j2, j3 := jit[c + 1], jit[c - 1], jit[c + n], jit[c - n]
					j4, j5, j6, j7 := jit[c + n + 1], jit[c - n + 1], jit[c + n - 1], jit[c - n - 1]
					dx := ox + F8{j0.x, j1.x, j2.x, j3.x, j4.x, j5.x, j6.x, j7.x} - F8(ja.x)
					dz := oz + F8{j0.y, j1.y, j2.y, j3.y, j4.y, j5.y, j6.y, j7.y} - F8(ja.y)
					intrinsics.unaligned_store((^F8)(&dst[0]), dv*simd.sqrt(dx*dx + dz*dz))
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

grid_spans_alloc :: proc(g: ^Grid) {
	n := g.n
	if len(g.land_lo) != n {
		delete(g.land_lo); delete(g.land_hi); delete(g.shallow_lo); delete(g.shallow_hi)
		g.land_lo = make([]i32, n)
		g.land_hi = make([]i32, n)
		g.shallow_lo = make([]i32, n)
		g.shallow_hi = make([]i32, n)
	}
}

grid_expand_land :: #force_inline proc(g: ^Grid, x, y: int) #no_bounds_check {
	ix := i32(x)
	if ix < g.land_lo[y] do g.land_lo[y] = ix
	if ix > g.land_hi[y] do g.land_hi[y] = ix
	if ix < g.shallow_lo[y] do g.shallow_lo[y] = ix
	if ix > g.shallow_hi[y] do g.shallow_hi[y] = ix
	if y < g.ly0 do g.ly0 = y
	if y > g.ly1 do g.ly1 = y
	if x < g.lx0 do g.lx0 = x
	if x > g.lx1 do g.lx1 = x
	if y < g.sy0 do g.sy0 = y
	if y > g.sy1 do g.sy1 = y
	g.sea_dirty = true
	if y < g.sea_dirty_y do g.sea_dirty_y = y
}

grid_expand_shallow :: #force_inline proc(g: ^Grid, x, y: int) #no_bounds_check {
	ix := i32(x)
	if ix < g.shallow_lo[y] do g.shallow_lo[y] = ix
	if ix > g.shallow_hi[y] do g.shallow_hi[y] = ix
	if y < g.sy0 do g.sy0 = y
	if y > g.sy1 do g.sy1 = y
	g.sea_dirty = true
	if y < g.sea_dirty_y do g.sea_dirty_y = y
}

grid_update_spans :: proc(g: ^Grid) #no_bounds_check {
	n := g.n
	grid_spans_alloc(g)
	sea := raw_data(g.sea)
	z := raw_data(g.z)
	llo, lhi := raw_data(g.land_lo), raw_data(g.land_hi)
	slo, shi := raw_data(g.shallow_lo), raw_data(g.shallow_hi)
	eight_p :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
	ly0, ly1, lx0, lx1 := n, -1, n, -1
	sy0, sy1 := n, -1
	wb_v := F8(-WAVE_BASE)
	for y in 0..<n {
		row := y*n
		lo_l, hi_l := n, -1
		lo_s, hi_s := n, -1
		x := 0
		for x + 8 <= n {
			c := row + x
			s8 := eight_p(sea, c)
			if s8 == 0x0101010101010101 {
				zv := intrinsics.unaligned_load((^F8)(&z[c]))
				if simd.reduce_or(simd.lanes_gt(zv, wb_v)) != 0 {
					for j in 0..<8 {
						if z[c + j] > -WAVE_BASE {
							if lo_s > x + j do lo_s = x + j
							hi_s = x + j
						}
					}
				}
			} else {
				for j in 0..<8 {
					if !sea[c + j] {
						if lo_l > x + j do lo_l = x + j
						hi_l = x + j
						if lo_s > x + j do lo_s = x + j
						hi_s = x + j
					} else if z[c + j] > -WAVE_BASE {
						if lo_s > x + j do lo_s = x + j
						hi_s = x + j
					}
				}
			}
			x += 8
		}
		for ; x < n; x += 1 {
			c := row + x
			if !sea[c] {
				if lo_l > x do lo_l = x
				hi_l = x
				if lo_s > x do lo_s = x
				hi_s = x
			} else if z[c] > -WAVE_BASE {
				if lo_s > x do lo_s = x
				hi_s = x
			}
		}
		llo[y], lhi[y] = i32(lo_l), i32(hi_l)
		slo[y], shi[y] = i32(lo_s), i32(hi_s)
		if lo_l <= hi_l {
			if y < ly0 do ly0 = y
			ly1 = y
			if lo_l < lx0 do lx0 = lo_l
			if hi_l > lx1 do lx1 = hi_l
		}
		if lo_s <= hi_s {
			if y < sy0 do sy0 = y
			sy1 = y
		}
	}
	g.ly0, g.ly1, g.lx0, g.lx1 = ly0, ly1, lx0, lx1
	g.sy0, g.sy1 = sy0, sy1
	g.spans_valid = true
	g.seen_halo = false
	g.sea_dirty = true
	g.sea_dirty_y = 0
	g.shore_seeds_valid = false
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

@(private="file") SHORE_TAG :: i32(-0x8000_0000)

// SoA (hk: [^]u32, hc: [^]i32) exact binary heap Priority Flood.
// Splitting keys (4 B) from cell indices (4 B) keeps hk inside 32 KB L1D even at peak frontier
// (5500 items = 22 KB), and takes hc loads off the sift-down critical path. Bit 31 of hc tags
// initial shore seeds so shore_buf is emitted in exact g.order order with exact oi.
// Preserves exact binary-heap tie-breaking item-for-item.
@(private="file")
route_flood_soa :: #force_no_inline proc "contextless" (
	hk:         [^]u32,
	hc:         [^]i32,
	hn_in:      int,
	max_hn:     int,
	order_in:   int,
	shore_in:   int,
	pdir:       [^]u8,
	z_raw:      [^]f32,
	fill_raw:   [^]f32,
	order_raw:  [^]i32,
	shore_raw:  [^]Shore_Entry,
	steps_raw:  [^][8]f32,
	n:          int,
	trace:      f32,
	max_trace:  f32,
) -> (order_len: int, shore_len: int, hn_out: int) #no_bounds_check {
	HIGHEST_K :: u32(0x7F7FFFFF)
	opp_p1 := [8]u8{2, 1, 4, 3, 8, 7, 6, 5}
	ahead := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
	hn := hn_in
	order_len = order_in
	shore_len = shore_in
	hk[0] = 0
	for hn > 0 {
		if hn + 8 >= max_hn do break
		ih_u := hk[1]
		raw_c := hc[1]
		c := int(raw_c & 0x7FFF_FFFF)
		r_up := intrinsics.unaligned_load((^u32)(&pdir[c - n - 1]))
		r_md := intrinsics.unaligned_load((^u32)(&pdir[c - 1]))
		r_dn := intrinsics.unaligned_load((^u32)(&pdir[c + n - 1]))
		z_up := ~((r_up + 0x7F7F7F7F) | r_up) & 0x00808080
		z_md := ~((r_md + 0x7F7F7F7F) | r_md) & 0x00800080
		z_dn := ~((r_dn + 0x7F7F7F7F) | r_dn) & 0x00808080
		has_open := (z_up | z_md | z_dn) != 0
		if has_open {
			intrinsics.prefetch_read_data(&z_raw[c - n], 3)
			intrinsics.prefetch_read_data(&z_raw[c], 3)
			intrinsics.prefetch_read_data(&z_raw[c + n], 3)
		}
		last_k := hk[hn]
		last_c := hc[hn]
		hk[hn] = HIGHEST_K
		hn -= 1
		if hn > 0 {
			// Prefetch next root candidate's pdir rows while executing the pop sift-down.
			nc := int((hc[3] if hk[3] < hk[2] else hc[2]) & 0x7FFF_FFFF)
			intrinsics.prefetch_read_data(&pdir[nc - n], 3)
			intrinsics.prefetch_read_data(&pdir[nc], 3)
			intrinsics.prefetch_read_data(&pdir[nc + n], 3)
			i := uint(1)
			un := uint(hn)
			for (i << 2) + 2 <= un {
				cL := i << 1
				g0 := i << 2
				vL := hk[cL]
				vR := hk[cL + 1]
				v0 := hk[g0]
				v1 := hk[g0 + 1]
				v2 := hk[g0 + 2]
				v3 := hk[g0 + 3]
				r0 := vR < vL
				rL := v1 < v0
				rR := v3 < v2
				ch := cL + uint(r0)
				off := (uint(rR) + 2) if r0 else uint(rL)
				ni := g0 + off
				hk[i] = vR if r0 else vL
				mL := v1 if rL else v0
				mR := v3 if rR else v2
				hk[ch] = mR if r0 else mL
				hc[i] = hc[ch]
				hc[ch] = hc[ni]
				i = ni
			}
			for child := i << 1; child <= un; child = i << 1 {
				lv := hk[child]
				rv := hk[child + 1]
				use_r := rv < lv
				ni := child + uint(use_r)
				hk[i] = rv if use_r else lv
				hc[i] = hc[ni]
				i = ni
			}
			for i > 1 {
				parent := i >> 1
				pk := hk[parent]
				if pk < last_k do break
				hk[i] = pk
				hc[i] = hc[parent]
				i = parent
			}
			hk[i] = last_k
			hc[i] = last_c
		}
		order_raw[order_len] = i32(c)
		if raw_c < 0 {
			shore_raw[shore_len] = {i32(c), i32(order_len)}
			shore_len += 1
		}
		order_len += 1
		if !has_open do continue
		open := ((((z_up << 1) | z_dn) * 0x00800820) | (z_md * 0x00040002)) >> 24
		ih := transmute(f32)ih_u
		thresh := ih + max_trace
		for ; open != 0; open &= open - 1 {
			k := int(intrinsics.count_trailing_zeros(open))
			nb := c + ahead[k]
			pdir[nb] = opp_p1[k]
			zn := z_raw[nb]
			fh := zn
			if zn < thresh {
				t_fh := ih + trace*steps_raw[c][k]
				if t_fh > fh do fh = t_fh
			}
			fill_raw[nb] = fh
			hn += 1
			ib := transmute(u32)fh
			pi := uint(hn)
			parent := pi >> 1
			pk := hk[parent]
			if pk > ib {
				for {
					hk[pi] = pk
					hc[pi] = hc[parent]
					pi = parent
					parent = pi >> 1
					pk = hk[parent]
					if pk <= ib do break
				}
			}
			hk[pi] = ib
			hc[pi] = i32(nb)
		}
	}
	hn_out = hn
	return
}

@(private="file")
bheap_ensure :: proc(g: ^Grid, want_cap, max_cap, live_hn: int) -> (hk: [^]u32, hc: [^]i32) #no_bounds_check {
	if g.bheap_cap >= want_cap {
		hk = transmute([^]u32)raw_data(g.bheap)
		hc = transmute([^]i32)(&hk[g.bheap_cap + 320])
		return
	}
	new_cap := min(max(want_cap, g.bheap_cap*2, 16384), max_cap)
	new_stride := new_cap + 320
	new_u64 := (new_stride + new_cap + 32) / 2
	new_buf := sparse_make(u64, new_u64)
	new_hk := transmute([^]u32)raw_data(new_buf)
	new_hc := transmute([^]i32)(&new_hk[new_stride])
	if live_hn > 0 && g.bheap != nil {
		old_hk := transmute([^]u32)raw_data(g.bheap)
		old_hc := transmute([^]i32)(&old_hk[g.bheap_cap + 320])
		mem.copy(&new_hk[1], &old_hk[1], live_hn*size_of(u32))
		mem.copy(&new_hc[1], &old_hc[1], live_hn*size_of(i32))
	}
	for idx := live_hn + 1; idx < new_cap + 16; idx += 1 do new_hk[idx] = 0x7F7FFFFF
	new_hk[0] = 0
	sparse_free(g.bheap)
	g.bheap = new_buf
	g.bheap_cap = new_cap
	return new_hk, new_hc
}

route :: proc(g: ^Grid, trace: f32 = 0.001) #no_bounds_check {
	route_impl(g, trace, false, 0)
}

route_erode :: proc(g: ^Grid, dt: f32) #no_bounds_check {
	route_impl(g, 0.001, true, dt)
}

@(private="file")
route_impl :: proc(g: ^Grid, trace: f32, do_erode: bool, dt: f32) #no_bounds_check {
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
	pdir := transmute([^]u8)raw_data(g.seen)
	sea_raw := raw_data(g.sea)
	if g.spans_valid && g.seen_halo {
		if g.ly0 <= g.ly1 {
			hy0, hy1 := max(g.ly0 - 1, 0), min(g.ly1 + 1, n - 1)
			hx0, hx1 := max(g.lx0 - 1, 0), min(g.lx1 + 1, n - 1)
			span_w := hx1 - hx0 + 1
			for y in hy0..=hy1 {
				off := y*n + hx0
				mem.copy(&pdir[off], &sea_raw[off], span_w)
			}
		}
	} else {
		copy(g.seen, g.sea)
		if g.spans_valid do g.seen_halo = true
	}
	if g.block == nil do mem.set(raw_data(g.next), 0xFF, n*n*size_of(i32))   // unit tests without grid_make
	// Check whether any border cell is land (false for all formed islands, true in small unit tests).
	no_border_land := true
	if g.spans_valid {
		no_border_land = g.ly0 > 0 && g.ly1 < n - 1 && g.lx0 > 0 && g.lx1 < n - 1
	} else {
		for x in 0..<n {
			if !sea_raw[x] || !sea_raw[(n - 1)*n + x] { no_border_land = false; break }
		}
		if no_border_land {
			for y in 1..<n - 1 {
				if !sea_raw[y*n] || !sea_raw[y*n + n - 1] { no_border_land = false; break }
			}
		}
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
	clear(&g.shore_buf)
	clear(&g.sinks)
	eight :: #force_inline proc(sea: []bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&sea[c])) }

	if no_border_land && g.block != nil && steps_raw != nil {
		// Direct SoA seeding into hk/hc: eliminates g.heap copy AND reuses g.shore_seeds when g.sea is unchanged.
		max_cap := n*n + 32
		init_cap := min(max(16384, 8*n), max_cap)
		hk, hc := bheap_ensure(g, init_cap, max_cap, 0)
		hk[0] = 0
		hn := 0
		seed_soa :: #force_inline proc(
			g: ^Grid, hk: ^[^]u32, hc: ^[^]i32, hn: ^int, max_cap: int,
			pdir: [^]u8, z_raw, fill_raw: [^]f32, c: int, tag: i32,
		) #no_bounds_check {
			fh := max(z_raw[c], 0.05) if tag != 0 else z_raw[c]
			fill_raw[c] = fh
			pdir[c] = 9
			n_now := hn^ + 1
			if n_now + 8 >= g.bheap_cap {
				hk^, hc^ = bheap_ensure(g, g.bheap_cap*2, max_cap, hn^)
			}
			hn^ = n_now
			ib := transmute(u32)fh
			pi := uint(n_now)
			parent := pi >> 1
			hkp, hcp := hk^, hc^
			pk := hkp[parent]
			if pk > ib {
				for {
					hkp[pi] = pk
					hcp[pi] = hcp[parent]
					pi = parent
					parent = pi >> 1
					pk = hkp[parent]
					if pk <= ib do break
				}
			}
			hkp[pi] = ib
			hcp[pi] = i32(c) | tag
		}
		if g.shore_seeds_valid {
			for ci in g.shore_seeds do seed_soa(g, &hk, &hc, &hn, max_cap, pdir, z_raw, fill_raw, int(ci), SHORE_TAG)
		} else {
			clear(&g.shore_seeds)
			if g.spans_valid {
				if g.ly0 <= g.ly1 {
					llo, lhi := raw_data(g.land_lo), raw_data(g.land_hi)
					for y in g.ly0..=g.ly1 {
						x0, x1 := int(llo[y]), int(lhi[y])
						if x0 > x1 do continue
						row := y*n
						for x := x0; x <= x1; {
							c := row + x
							if x + 8 <= x1 + 1 {
								shore := ~eight(g.sea, c) & 0x0101010101010101 & (eight(g.sea, c - n - 1) | eight(g.sea, c - n) | eight(g.sea, c - n + 1) | eight(g.sea, c - 1) |
									eight(g.sea, c + 1) | eight(g.sea, c + n - 1) | eight(g.sea, c + n) | eight(g.sea, c + n + 1))
								for ; shore != 0; shore &= shore - 1 {
									sc := c + int(intrinsics.count_trailing_zeros(shore)) >> 3
									append(&g.shore_seeds, i32(sc))
									seed_soa(g, &hk, &hc, &hn, max_cap, pdir, z_raw, fill_raw, sc, SHORE_TAG)
								}
								x += 8
								continue
							}
							if !sea_raw[c] && beside_sea(g.sea, c, n) {
								append(&g.shore_seeds, i32(c))
								seed_soa(g, &hk, &hc, &hn, max_cap, pdir, z_raw, fill_raw, c, SHORE_TAG)
							}
							x += 1
						}
					}
				}
			} else {
				for y in 1..<n - 1 {
					row := y*n
					for x := 1; x < n - 1; {
						c := row + x
						if x + 9 <= n {
							shore := ~eight(g.sea, c) & 0x0101010101010101 & (eight(g.sea, c - n - 1) | eight(g.sea, c - n) | eight(g.sea, c - n + 1) | eight(g.sea, c - 1) |
								eight(g.sea, c + 1) | eight(g.sea, c + n - 1) | eight(g.sea, c + n) | eight(g.sea, c + n + 1))
							for ; shore != 0; shore &= shore - 1 {
								sc := c + int(intrinsics.count_trailing_zeros(shore)) >> 3
								append(&g.shore_seeds, i32(sc))
								seed_soa(g, &hk, &hc, &hn, max_cap, pdir, z_raw, fill_raw, sc, SHORE_TAG)
							}
							x += 8
							continue
						}
						if !sea_raw[c] && beside_sea(g.sea, c, n) {
							append(&g.shore_seeds, i32(c))
							seed_soa(g, &hk, &hc, &hn, max_cap, pdir, z_raw, fill_raw, c, SHORE_TAG)
						}
						x += 1
					}
				}
			}
			g.shore_seeds_valid = true
		}
		seed_count := len(g.shore_seeds)
		for v in region.vents do if v.fallen {
			lowest := -1
			x0, y0, r := int((v.at.x + region.size/2)/f64(g.d)), int((v.at.y + region.size/2)/f64(g.d)), int(v.crater/g.d)
			for y in max(y0 - r, 0)..=min(y0 + r, n - 1) do for x in max(x0 - r, 0)..=min(x0 + r, n - 1) {
				if c := y*n + x; (x - x0)*(x - x0) + (y - y0)*(y - y0) <= r*r && pdir[c] == 0 && (lowest < 0 || z_raw[c] < z_raw[lowest]) do lowest = c
			}
			if lowest < 0 do continue
			seed_soa(g, &hk, &hc, &hn, max_cap, pdir, z_raw, fill_raw, lowest, 0)
			append(&g.sinks, i32(lowest))
		}
		if hn > 0 {
			if cap(g.shore_buf) < seed_count do reserve(&g.shore_buf, seed_count)
			shore_raw := raw_data(g.shore_buf)
			shore_len := 0
			hk[hn + 1] = 0x7F7FFFFF
			hk[hn + 2] = 0x7F7FFFFF
			for hn > 0 {
				order_len, shore_len, hn = route_flood_soa(hk, hc, hn, g.bheap_cap - 16, order_len, shore_len, pdir, z_raw, fill_raw, order_raw, shore_raw, steps_raw, n, trace, max_trace)
				if hn > 0 {
					hk, hc = bheap_ensure(g, g.bheap_cap*2, max_cap, hn)
				}
			}
			(^runtime.Raw_Dynamic_Array)(&g.shore_buf).len = shore_len
		}
		g.heap.n = hn
	} else {
		seed_cell :: #force_inline proc(g: ^Grid, pdir: [^]u8, c: int) #no_bounds_check {
			fh := max(g.z[c], 0.05)
			g.fill[c] = fh
			pdir[c] = 9
			heap_push(&g.heap, {fh, i32(c) | SHORE_TAG})
		}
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
		for v in region.vents do if v.fallen {
			lowest := -1
			x0, y0, r := int((v.at.x + region.size/2)/f64(g.d)), int((v.at.y + region.size/2)/f64(g.d)), int(v.crater/g.d)
			for y in max(y0 - r, 0)..=min(y0 + r, n - 1) do for x in max(x0 - r, 0)..=min(x0 + r, n - 1) {
				if c := y*n + x; (x - x0)*(x - x0) + (y - y0)*(y - y0) <= r*r && pdir[c] == 0 && (lowest < 0 || z_raw[c] < z_raw[lowest]) do lowest = c
			}
			if lowest < 0 do continue
			fh := z_raw[lowest]
			fill_raw[lowest] = fh
			pdir[lowest] = 9
			heap_push(&g.heap, {fh, i32(lowest)})
			append(&g.sinks, i32(lowest))
		}
		hn := g.heap.n
		// Ensure heap capacity once so push inside the fallback flood loop needs zero capacity checks.
		if len(g.heap.items) < n*n + 4 do heap_grow(&g.heap, n*n + 4)
		h_raw := raw_data(g.heap.items)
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
			c := int(item.c & 0x7FFF_FFFF)
			order_raw[order_len] = i32(c)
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
		g.heap.n = hn
	}
	(^runtime.Raw_Dynamic_Array)(&g.order).len = order_len
	// Every cell flooded is land, and each finds its own way down, whatever the order.
	Steep_Ctx :: struct { g: ^Grid, y0: int }
	st_y0, st_cnt := 0, n
	if g.spans_valid {
		if g.ly0 <= g.ly1 {
			st_y0, st_cnt = g.ly0, g.ly1 - g.ly0 + 1
		} else {
			st_cnt = 0
		}
	}
	stctx := Steep_Ctx{g, st_y0}
	st_part := st_cnt if st_cnt < 48 else max(st_cnt/16, 12)
	if st_cnt > 0 do shared(st_cnt, st_part, &stctx, proc(sc: ^Steep_Ctx, lo, hi: int) {
		g := sc.g
		n, d := g.n, g.d
		sea_raw := raw_data(g.sea)
		pdir := transmute([^]u8)raw_data(g.seen)
		fill_raw := raw_data(g.fill)
		next_raw := raw_data(g.next)
		steps_raw := raw_data(g.steps)
		ec_raw := raw_data(g.ec)
		has_block := g.block != nil
		llo := raw_data(g.land_lo)
		lhi := raw_data(g.land_hi)
		has_spans := g.spans_valid
		ahead := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
		offsets := OFFSETS
		eight_p :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
		#no_bounds_check for yi in lo..<hi {
			y := sc.y0 + yi
			x_start, x_end := 0, n
			if has_spans {
				x_start, x_end = int(llo[y]), int(lhi[y]) + 1
				if x_start >= x_end do continue
			}
			row := y*n
			interior_y := y > 0 && y < n - 1
			if interior_y && steps_raw != nil && has_block && ec_raw != nil {
				x_in_lo := max(x_start, 1)
				x_in_hi := min(x_end, n - 1)
				if x_start == 0 && !sea_raw[row] {
					c := row
					fc, pd := fill_raw[c], pdir[c]
					steepest: f32
					best, best_len := i32(-1), d
					if pd >= 1 && pd <= 8 {
						bk := int(pd - 1)
						best = i32(c + ahead[bk])
						best_len = steps_raw[c][bk]
						steepest = (fc - fill_raw[best])/best_len
					} else {
						steepest = fc/d
					}
					steep_guard := steepest*0.999999
					for o, k in offsets {
						if o.x < 0 do continue
						nb := c + ahead[k]
						sea := sea_raw[nb]
						diff := fc if sea else fc - fill_raw[nb]
						if diff <= 0 do continue
						l := steps_raw[c][k]
						if diff <= steep_guard*l do continue
						if s := diff/l; s > steepest {
							steepest, steep_guard = s, s*0.999999
							best = -1 if sea else i32(nb)
							best_len = d if sea else l
						}
					}
					if next_raw[c] != best || best < 0 {
						next_raw[c] = best
						ec_raw[c].nlen = best_len
						ec_raw[c].ndecay = math.exp(-best_len/100) if best >= 0 else 0
					}
				}
				for x := x_in_lo; x < x_in_hi; {
					c := row + x
					if x + 8 <= x_in_hi && eight_p(sea_raw, c) == 0x0101010101010101 {
						x += 8
						continue
					}
					if sea_raw[c] {
						x += 1
						continue
					}
					fc := fill_raw[c]
					pd := pdir[c]
					up4 := intrinsics.unaligned_load((^F4)(&fill_raw[c - n - 1]))
					md4 := intrinsics.unaligned_load((^F4)(&fill_raw[c - 1]))
					dn4 := intrinsics.unaligned_load((^F4)(&fill_raw[c + n - 1]))
					lo4 := simd.shuffle(md4, simd.shuffle(dn4, up4, 1, 5, 0, 0), 2, 0, 4, 5)
					hi4 := simd.shuffle(dn4, up4, 2, 6, 0, 4)
					st_lo := intrinsics.unaligned_load((^F4)(&steps_raw[c][0]))
					st_hi := intrinsics.unaligned_load((^F4)(&steps_raw[c][4]))
					fc4 := F4(fc)
					if pd >= 1 && pd <= 8 {
						bk := uint(pd - 1)
						s_lo := (fc4 - lo4)/st_lo
						s_hi := (fc4 - hi4)/st_hi
						max_s := simd.reduce_max(simd.max(s_lo, s_hi))
						win_k: int
						when ODIN_ARCH == .arm64 {
							s_bk := simd.to_array(s_lo)[bk] if bk < 4 else simd.to_array(s_hi)[bk - 4]
							if s_bk == max_s {
								win_k = int(bk)
							} else {
								U4 :: #simd[4]u32
								idx_lo := simd.select(simd.lanes_eq(s_lo, F4(max_s)), U4{0, 1, 2, 3}, U4(8))
								idx_hi := simd.select(simd.lanes_eq(s_hi, F4(max_s)), U4{4, 5, 6, 7}, U4(8))
								win_k = int(simd.reduce_min(simd.min(idx_lo, idx_hi)))
							}
						} else {
							m_lo := u32(transmute(u8)simd.extract_msbs(simd.lanes_eq(s_lo, F4(max_s))))
							m_hi := u32(transmute(u8)simd.extract_msbs(simd.lanes_eq(s_hi, F4(max_s))))
							eq_mask := m_lo | (m_hi << 4)
							win_k = int(bk) if (eq_mask & (u32(1) << bk)) != 0 else int(intrinsics.count_trailing_zeros(eq_mask))
						}
						best := i32(c + ahead[win_k])
						if next_raw[c] != best {
							best_len := steps_raw[c][win_k]
							next_raw[c] = best
							ec_raw[c].nlen = best_len
							ec_raw[c].ndecay = math.exp(-best_len/100)
						}
					} else {
						best := i32(-1)
						win_k := -1
						steepest := fc/d
						U4 :: #simd[4]u32
						sea_lo := simd.lanes_ne(U4{u32(sea_raw[c + 1]), u32(sea_raw[c - 1]), u32(sea_raw[c + n]), u32(sea_raw[c - n])}, U4(0))
						sea_hi := simd.lanes_ne(U4{u32(sea_raw[c + n + 1]), u32(sea_raw[c - n + 1]), u32(sea_raw[c + n - 1]), u32(sea_raw[c - n - 1])}, U4(0))
						s_lo := (fc4 - simd.select(sea_lo, F4(0), lo4))/st_lo
						s_hi := (fc4 - simd.select(sea_hi, F4(0), hi4))/st_hi
						max_s := simd.reduce_max(simd.max(s_lo, s_hi))
						if max_s > steepest {
							k: int
							when ODIN_ARCH == .arm64 {
								idx_lo := simd.select(simd.lanes_eq(s_lo, F4(max_s)), U4{0, 1, 2, 3}, U4(8))
								idx_hi := simd.select(simd.lanes_eq(s_hi, F4(max_s)), U4{4, 5, 6, 7}, U4(8))
								k = int(simd.reduce_min(simd.min(idx_lo, idx_hi)))
							} else {
								m_lo := u32(transmute(u8)simd.extract_msbs(simd.lanes_eq(s_lo, F4(max_s))))
								m_hi := u32(transmute(u8)simd.extract_msbs(simd.lanes_eq(s_hi, F4(max_s))))
								k = int(intrinsics.count_trailing_zeros(m_lo | (m_hi << 4)))
							}
							nb := c + ahead[k]
							if !sea_raw[nb] {
								best = i32(nb)
								win_k = k
							}
						}
						if next_raw[c] != best || best < 0 {
							next_raw[c] = best
							if win_k >= 0 {
								best_len := steps_raw[c][win_k]
								ec_raw[c].nlen = best_len
								ec_raw[c].ndecay = math.exp(-best_len/100)
							} else {
								ec_raw[c].nlen = d
								ec_raw[c].ndecay = 0
							}
						}
					}
					x += 1
				}
				if x_end == n && !sea_raw[row + n - 1] {
					c := row + n - 1
					fc, pd := fill_raw[c], pdir[c]
					steepest: f32
					best, best_len := i32(-1), d
					if pd >= 1 && pd <= 8 {
						bk := int(pd - 1)
						best = i32(c + ahead[bk])
						best_len = steps_raw[c][bk]
						steepest = (fc - fill_raw[best])/best_len
					} else {
						steepest = fc/d
					}
					steep_guard := steepest*0.999999
					for o, k in offsets {
						if o.x > 0 do continue
						nb := c + ahead[k]
						sea := sea_raw[nb]
						diff := fc if sea else fc - fill_raw[nb]
						if diff <= 0 do continue
						l := steps_raw[c][k]
						if diff <= steep_guard*l do continue
						if s := diff/l; s > steepest {
							steepest, steep_guard = s, s*0.999999
							best = -1 if sea else i32(nb)
							best_len = d if sea else l
						}
					}
					if next_raw[c] != best || best < 0 {
						next_raw[c] = best
						ec_raw[c].nlen = best_len
						ec_raw[c].ndecay = math.exp(-best_len/100) if best >= 0 else 0
					}
				}
				continue
			}
			for x := x_start; x < x_end; {
				c := row + x
				if x + 8 <= x_end && eight_p(sea_raw, c) == 0x0101010101010101 {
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
				best_len: f32
				if interior_y && x > 0 && x < n - 1 && steps_raw != nil && has_block {
					up4 := intrinsics.unaligned_load((^F4)(&fill_raw[c - n - 1]))
					md4 := intrinsics.unaligned_load((^F4)(&fill_raw[c - 1]))
					dn4 := intrinsics.unaligned_load((^F4)(&fill_raw[c + n - 1]))
					lo4 := simd.shuffle(md4, simd.shuffle(dn4, up4, 1, 5, 0, 0), 2, 0, 4, 5)
					hi4 := simd.shuffle(dn4, up4, 2, 6, 0, 4)
					st_lo := intrinsics.unaligned_load((^F4)(&steps_raw[c][0]))
					st_hi := intrinsics.unaligned_load((^F4)(&steps_raw[c][4]))
					fc4 := F4(fc)
					if pd >= 1 && pd <= 8 {
						bk := uint(pd - 1)
						s_lo := (fc4 - lo4)/st_lo
						s_hi := (fc4 - hi4)/st_hi
						max_s := simd.reduce_max(simd.max(s_lo, s_hi))
						win_k: int
						when ODIN_ARCH == .arm64 {
							s_bk := simd.to_array(s_lo)[bk] if bk < 4 else simd.to_array(s_hi)[bk - 4]
							if s_bk == max_s {
								win_k = int(bk)
							} else {
								U4 :: #simd[4]u32
								idx_lo := simd.select(simd.lanes_eq(s_lo, F4(max_s)), U4{0, 1, 2, 3}, U4(8))
								idx_hi := simd.select(simd.lanes_eq(s_hi, F4(max_s)), U4{4, 5, 6, 7}, U4(8))
								win_k = int(simd.reduce_min(simd.min(idx_lo, idx_hi)))
							}
						} else {
							m_lo := u32(transmute(u8)simd.extract_msbs(simd.lanes_eq(s_lo, F4(max_s))))
							m_hi := u32(transmute(u8)simd.extract_msbs(simd.lanes_eq(s_hi, F4(max_s))))
							eq_mask := m_lo | (m_hi << 4)
							win_k = int(bk) if (eq_mask & (u32(1) << bk)) != 0 else int(intrinsics.count_trailing_zeros(eq_mask))
						}
						best = i32(c + ahead[win_k])
						best_len = steps_raw[c][win_k]
					} else {
						best = -1
						best_len = d
						steepest := fc/d
						U4 :: #simd[4]u32
						sea_lo := simd.lanes_ne(U4{u32(sea_raw[c + 1]), u32(sea_raw[c - 1]), u32(sea_raw[c + n]), u32(sea_raw[c - n])}, U4(0))
						sea_hi := simd.lanes_ne(U4{u32(sea_raw[c + n + 1]), u32(sea_raw[c - n + 1]), u32(sea_raw[c + n - 1]), u32(sea_raw[c - n - 1])}, U4(0))
						s_lo := (fc4 - simd.select(sea_lo, F4(0), lo4))/st_lo
						s_hi := (fc4 - simd.select(sea_hi, F4(0), hi4))/st_hi
						max_s := simd.reduce_max(simd.max(s_lo, s_hi))
						if max_s > steepest {
							k: int
							when ODIN_ARCH == .arm64 {
								idx_lo := simd.select(simd.lanes_eq(s_lo, F4(max_s)), U4{0, 1, 2, 3}, U4(8))
								idx_hi := simd.select(simd.lanes_eq(s_hi, F4(max_s)), U4{4, 5, 6, 7}, U4(8))
								k = int(simd.reduce_min(simd.min(idx_lo, idx_hi)))
							} else {
								m_lo := u32(transmute(u8)simd.extract_msbs(simd.lanes_eq(s_lo, F4(max_s))))
								m_hi := u32(transmute(u8)simd.extract_msbs(simd.lanes_eq(s_hi, F4(max_s))))
								k = int(intrinsics.count_trailing_zeros(m_lo | (m_hi << 4)))
							}
							nb := c + ahead[k]
							if sea_raw[nb] {
								best = -1
								best_len = d
							} else {
								best = i32(nb)
								best_len = steps_raw[c][k]
							}
						}
					}
				} else {
					steepest: f32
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
				if ec_raw != nil {
					if next_raw[c] != best || best < 0 {
						next_raw[c] = best
						ec_raw[c].nlen = best_len
						ec_raw[c].ndecay = math.exp(-best_len/100) if best >= 0 else 0
					}
				} else {
					next_raw[c] = best
				}
				x += 1
			}
		}
	})
	for c in g.sinks do if g.next[c] < 0 do g.next[c] = SINK
	g.shore_valid = no_border_land
	g.fill_valid = true
	area_raw := raw_data(g.area)
	olen := len(g.order)
	g.groups_ready = false
	d2 := g.d*g.d
	sinks_rock := rocks.sinks
	hcores := sync.atomic_load_explicit(&helping.cores, .Relaxed)
	if !alone && olen >= 6144 && (hcores == 0 || sync.atomic_load(&helping.active_islands) < hcores) {
		// Partition land cells into ERODE_GROUPS disjoint drainage basins ONCE using g.seen (already
		// hot in L2 from route_steep) and previous step's mouth drainage areas (still in g.area!)
		// for near-perfect load balancing across cores. Then initialize + accumulate area (and
		// erode immediately when fused!) in one shared() pass while each basin stays hot in L2!
		basin := transmute([^]u8)raw_data(g.seen)
		grp_area: [ERODE_GROUPS]f32
		bptr: [ERODE_GROUPS][^]i32
		blen: [ERODE_GROUPS]int
		bcap: [ERODE_GROUPS]int
		init_cap := max(olen/ERODE_GROUPS*2, 256)
		for k in 0..<ERODE_GROUPS {
			if cap(g.group_bufs[k]) < init_cap do reserve(&g.group_bufs[k], init_cap)
			clear(&g.group_bufs[k])
			bptr[k] = raw_data(g.group_bufs[k])
			bcap[k] = cap(g.group_bufs[k])
		}
		for oi in 0..<olen {
			if oi + 24 < olen {
				c24 := order_raw[oi + 24]
				intrinsics.prefetch_read_data(&next_raw[c24], 3)
				intrinsics.prefetch_write_data(&basin[c24], 3)
			}
			if oi + 12 < olen {
				if r12 := next_raw[order_raw[oi + 12]]; r12 >= 0 {
					intrinsics.prefetch_read_data(&basin[r12], 3)
				}
			}
			ci := order_raw[oi]
			r := next_raw[ci]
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
				// Add max(prev_area, d2) so step 0 (where area == 0) still balances mouths evenly!
				grp_area[best_g] += max(area_raw[ci], d2)
			} else {
				grp = basin[r]
			}
			basin[ci] = grp
			gl := blen[grp]
			if gl == bcap[grp] {
				(^runtime.Raw_Dynamic_Array)(&g.group_bufs[grp]).len = gl
				reserve(&g.group_bufs[grp], gl*2)
				bptr[grp] = raw_data(g.group_bufs[grp])
				bcap[grp] = cap(g.group_bufs[grp])
			}
			bptr[grp][gl] = ci
			blen[grp] = gl + 1
		}
		n_groups := 0
		for k in 0..<ERODE_GROUPS {
			(^runtime.Raw_Dynamic_Array)(&g.group_bufs[k]).len = blen[k]
			if blen[k] > 0 {
				g.group_order[n_groups] = k
				n_groups += 1
			}
		}
		for i in 1..<n_groups {
			key := g.group_order[i]
			kl := blen[key]
			j := i - 1
			for j >= 0 && blen[g.group_order[j]] < kl {
				g.group_order[j + 1] = g.group_order[j]
				j -= 1
			}
			g.group_order[j + 1] = key
		}
		g.groups_n = n_groups
		g.groups_len = olen
		g.groups_ready = true
		Area_Ctx :: struct { g: ^Grid, d2, dt: f32, sinks_rock, do_erode: bool }
		actx := Area_Ctx{g, d2, dt, sinks_rock, do_erode}
		shared(n_groups, 1, &actx, proc(ac: ^Area_Ctx, lo, hi: int) {
			g, d2, dt, sr, de := ac.g, ac.d2, ac.dt, ac.sinks_rock, ac.do_erode
			next_arr := raw_data(g.next)
			area_arr := raw_data(g.area)
			z_arr := raw_data(g.z)
			#no_bounds_check for k in lo..<hi {
				cells := g.group_bufs[g.group_order[k]][:]
				if !sr {
					for ci in cells do area_arr[ci] = d2
				} else {
					for ci in cells do area_arr[ci] = d2*wear(g, int(ci), z_arr[ci] - 0.5).runs
				}
				nc := len(cells)
				cp := raw_data(cells)
				for idx := nc - 1; idx >= 0; idx -= 1 {
					if idx >= 16 {
						c16 := cp[idx - 16]
						intrinsics.prefetch_read_data(&next_arr[c16], 3)
						intrinsics.prefetch_read_data(&area_arr[c16], 3)
					}
					if idx >= 8 {
						if r8 := next_arr[cp[idx - 8]]; r8 >= 0 do intrinsics.prefetch_write_data(&area_arr[r8], 3)
					}
					ci := cp[idx]
					if r := next_arr[ci]; r >= 0 do area_arr[r] += area_arr[ci]
				}
				if de do erode_slice(g, cells, dt)
			}
		})
	} else {
		if !sinks_rock {
			for ci in g.order do area_raw[ci] = d2
		} else {
			for ci in g.order do area_raw[ci] = d2*wear(g, int(ci), z_raw[ci] - 0.5).runs
		}
		for idx := olen - 1; idx >= 0; idx -= 1 {
			if idx >= 16 {
				c16 := order_raw[idx - 16]
				intrinsics.prefetch_read_data(&next_raw[c16], 3)
				intrinsics.prefetch_read_data(&area_raw[c16], 3)
			}
			if idx >= 8 {
				if r8 := next_raw[order_raw[idx - 8]]; r8 >= 0 do intrinsics.prefetch_write_data(&area_raw[r8], 3)
			}
			c := order_raw[idx]
			if r := next_raw[c]; r >= 0 do area_raw[r] += area_raw[c]
		}
		if do_erode do erode_slice(g, g.order[:], dt)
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
erode_slice_fwd :: proc(g: ^Grid, cells: []i32, dt: f32) #no_bounds_check {
	z_arr := raw_data(g.z)
	fill_arr := raw_data(g.fill)
	next_arr := raw_data(g.next)
	area_arr := raw_data(g.area)
	ec_arr := raw_data(g.ec)
	weath_arr := raw_data(g.weathered)
	elaw := raw_data(g.erode_law)
	d, lift, left, rise, keep := g.d, g.lift, g.left, g.rise, g.keep
	d2 := d*d
	ys := dt*SOIL_GROWS
	need_load := !keep && region.shape.silt != 0
	has_cover := rocks.cover != nil
	if !keep && !has_cover && ec_arr != nil && elaw != nil {
		ncells := len(cells)
		cells_raw := raw_data(cells)
		erode_v := F4(ERODE)
		dt_v := F4(dt)
		lift_v := F4(lift)
		left_v := F4(left)
		rise_v := F4(rise)
		slo_v := F4(STACK_LO)
		smax_v := F4(STACK_LEN - 1)
		zero_v := F4(0)
		one_v := F4(1)
		two_v := F4(2)
		ys_v := F4(ys)
		c001_v := F4(0.001)
		c075_v := F4(0.75)
		c025_v := F4(0.25)
		d2_v := F4(d2)
		idx := 0
		for idx < ncells {
			if idx + 4 <= ncells {
				if idx + 12 < ncells {
					cp := cells_raw[idx + 12]
					intrinsics.prefetch_read_data(&next_arr[cp], 3)
					if need_load do intrinsics.prefetch_write_data(&ec_arr[cp], 3)
					else do intrinsics.prefetch_read_data(&ec_arr[cp], 3)
					intrinsics.prefetch_write_data(&z_arr[cp], 3)
					intrinsics.prefetch_read_data(&fill_arr[cp], 3)
					intrinsics.prefetch_read_data(&area_arr[cp], 3)
					intrinsics.prefetch_write_data(&weath_arr[cp], 3)
				}
				if idx + 8 < ncells {
					if r8 := next_arr[cells_raw[idx + 8]]; r8 >= 0 {
						intrinsics.prefetch_read_data(&z_arr[r8], 3)
						intrinsics.prefetch_read_data(&ec_arr[r8], 3)
					}
				}
				c0, c1, c2, c3 := int(cells_raw[idx]), int(cells_raw[idx + 1]), int(cells_raw[idx + 2]), int(cells_raw[idx + 3])
				r0, r1, r2, r3 := int(next_arr[c0]), int(next_arr[c1]), int(next_arr[c2]), int(next_arr[c3])
				ec0, ec1, ec2, ec3 := &ec_arr[c0], &ec_arr[c1], &ec_arr[c2], &ec_arr[c3]
				if r0 >= 0 && r1 >= 0 && r2 >= 0 && r3 >= 0 &&
				   r1 != c0 && r2 != c0 && r2 != c1 && r3 != c0 && r3 != c1 && r3 != c2 &&
				   ec0.base < 1e20 && ec1.base < 1e20 && ec2.base < 1e20 && ec3.base < 1e20 {
					fr0, fr1, fr2, fr3 := ec_arr[r0].face, ec_arr[r1].face, ec_arr[r2].face, ec_arr[r3].face
					fc0 := f32(1) if fr0 == 1 else 1 + (fr0 - 1)*ec0.ndecay
					fc1 := f32(1) if fr1 == 1 else 1 + (fr1 - 1)*ec1.ndecay
					fc2 := f32(1) if fr2 == 1 else 1 + (fr2 - 1)*ec2.ndecay
					fc3 := f32(1) if fr3 == 1 else 1 + (fr3 - 1)*ec3.ndecay
					if ec0.face != fc0 do ec0.face = fc0
					if ec1.face != fc1 do ec1.face = fc1
					if ec2.face != fc2 do ec2.face = fc2
					if ec3.face != fc3 do ec3.face = fc3
					zc4 := F4{z_arr[c0], z_arr[c1], z_arr[c2], z_arr[c3]}
					up_rate4 := F4{ec0.uplift, ec1.uplift, ec2.uplift, ec3.uplift}
					base4 := F4{ec0.base, ec1.base, ec2.base, ec3.base}
					y4 := zc4 + up_rate4*left_v - rise_v
					li4 := simd.to_array(cast(#simd[4]i32)simd.clamp(y4 - base4 - slo_v, zero_v, smax_v))
					l0, l1, l2, l3 := elaw[li4[0]], elaw[li4[1]], elaw[li4[2]], elaw[li4[3]]
					erodes4 := F4{l0.erodes, l1.erodes, l2.erodes, l3.erodes}
					limit4 := F4{l0.limit, l1.limit, l2.limit, l3.limit}
					soft4 := F4{ec0.soft, ec1.soft, ec2.soft, ec3.soft}
					area4 := F4{area_arr[c0], area_arr[c1], area_arr[c2], area_arr[c3]}
					run4 := F4{ec0.nlen, ec1.nlen, ec2.nlen, ec3.nlen}
					below4 := F4{z_arr[r0], z_arr[r1], z_arr[r2], z_arr[r3]}
					fill4 := F4{fill_arr[c0], fill_arr[c1], fill_arr[c2], fill_arr[c3]}
					fc4 := F4{fc0, fc1, fc2, fc3}
					f4 := ((((erode_v*soft4)*erodes4)*simd.sqrt(area4))*dt_v)/run4
					up4 := (up_rate4*lift_v)*dt_v
					z4 := ((fill4 + up4) + f4*below4)/(one_v + f4)
					was4 := zc4 + up4
					lo_z4 := below4 + c001_v*run4
					hi_z4 := below4 + (limit4*run4)*fc4
					new_z4 := simd.min(simd.max(z4, lo_z4), hi_z4)
					nz := simd.to_array(new_z4)
					z_arr[c0], z_arr[c1], z_arr[c2], z_arr[c3] = nz[0], nz[1], nz[2], nz[3]
					cut4 := simd.max(was4 - new_z4, zero_v)
					if need_load {
						ld := simd.to_array(cut4*d2_v)
						ec0.load, ec1.load, ec2.load, ec3.load = ld[0], ld[1], ld[2], ld[3]
					}
					weath4 := F4{weath_arr[c0], weath_arr[c1], weath_arr[c2], weath_arr[c3]}
					grown4 := ys_v*(c075_v + c025_v*erodes4)
					nw := simd.to_array((two_v*weath4 + grown4)/((two_v + grown4) + cut4))
					weath_arr[c0], weath_arr[c1], weath_arr[c2], weath_arr[c3] = nw[0], nw[1], nw[2], nw[3]
					idx += 4
					continue
				}
			}
			end_s := min(idx + 4, ncells)
			for ; idx < end_s; idx += 1 {
				if idx + 12 < ncells {
					cp := cells_raw[idx + 12]
					intrinsics.prefetch_read_data(&ec_arr[cp], 3)
					intrinsics.prefetch_write_data(&z_arr[cp], 3)
					intrinsics.prefetch_read_data(&fill_arr[cp], 3)
					intrinsics.prefetch_read_data(&area_arr[cp], 3)
				}
				c := int(cells_raw[idx])
				r := next_arr[c]
				ec := &ec_arr[c]
				below, run, fc: f32 = 0, d, ec.face
				if r >= 0 {
					ri := int(r)
					below = z_arr[ri]
					run = ec.nlen
					fr := ec_arr[ri].face
					if fr == 1 {
						fc = 1
						if ec.face != 1 do ec.face = 1
					} else {
						fc = 1 + (fr - 1)*ec.ndecay
						ec.face = fc
					}
				} else if r == SINK {
					z_arr[c] += ec.uplift*lift*dt
					if need_load do ec.load = 0
					weath_arr[c] = weathered_share(weath_arr[c], 0, dt, 1)
					continue
				}
				zc := z_arr[c]
				up_rate := ec.uplift
				law_erodes, law_limit: f32
				if ec.base < 1e20 {
					y := zc + up_rate*left - rise
					li := int(y - ec.base - STACK_LO)
					if li < 0 do li = 0
					else if li >= STACK_LEN do li = STACK_LEN - 1
					law := elaw[li]
					law_erodes, law_limit = law.erodes, law.limit
				} else {
					law := wear(g, c, zc)
					law_erodes, law_limit = law.erodes, law.limit
				}
				f := ERODE*ec.soft*law_erodes*math.sqrt(area_arr[c])*dt/run
				up := up_rate*lift*dt
				z := (fill_arr[c] + up + f*below)/(1 + f)
				was := zc + up
				lo_z := below + 0.001*run
				hi_z := below + law_limit*run*fc
				new_z := z
				if new_z < lo_z do new_z = lo_z
				else if new_z > hi_z do new_z = hi_z
				z_arr[c] = new_z
				cut := was - new_z
				if cut < 0 do cut = 0
				if need_load do ec.load = cut*d2
				grown := ys*(0.75 + 0.25*law_erodes)
				weath_arr[c] = (2*weath_arr[c] + grown)/(2 + grown + cut)
			}
		}
	} else {
		slid_arr := raw_data(land.slid)
		fast_keep := keep && !has_cover && ec_arr != nil && elaw != nil
		for ci in cells {
			c := int(ci)
			r := next_arr[c]
			ec := &ec_arr[c]
			if r == SINK || (keep && fill_arr[c] > z_arr[c] + 0.01) {   // nothing runs on from a sink to cut it, and a lake's floor is still
				z_arr[c] += ec.uplift*lift*dt
				if need_load do ec.load = 0
				if !keep do weath_arr[c] = weathered_share(weath_arr[c], 0, dt, 1)
				continue
			}
			below, run: f32 = 0, d
			if r >= 0 {
				ri := int(r)
				below = z_arr[ri]
				run = ec.nlen
				fr := ec_arr[ri].face
				if fr == 1 {
					if ec.face != 1 do ec.face = 1
				} else {
					ec.face = 1 + (fr - 1)*ec.ndecay
				}
			}
			zc := z_arr[c]
			law_erodes, law_limit: f32
			if fast_keep && ec.base < 1e20 {
				y := zc + ec.uplift*left - rise
				li := int(y - ec.base - STACK_LO)
				if li < 0 do li = 0
				else if li >= STACK_LEN do li = STACK_LEN - 1
				law := elaw[li]
				law_erodes = landslide.law.erodes if slid_arr[c] > 0.5 else law.erodes
				law_limit = law.limit
			} else {
				law := wear(g, c, zc)
				law_erodes, law_limit = law.erodes, law.limit
			}
			f := ERODE*ec.soft*law_erodes*math.sqrt(area_arr[c])*dt/run
			up := ec.uplift*lift*dt
			z := (fill_arr[c] + up + f*below)/(1 + f)
			was := zc + up
			new_z := clamp(z, below + 0.001*run, below + law_limit*run*ec.face)
			z_arr[c] = new_z
			cut := max(was - new_z, 0)
			if need_load do ec.load = cut*d2
			if !keep do weath_arr[c] = weathered_share(weath_arr[c], cut, dt, law_erodes)
		}
	}
}

@(private="file")
erode_slice :: proc(g: ^Grid, cells: []i32, dt: f32) #no_bounds_check {
	erode_slice_fwd(g, cells, dt)
	if !g.keep && region.shape.silt != 0 {
		next_arr := raw_data(g.next)
		ec_arr := raw_data(g.ec)
		nc := len(cells)
		cp := raw_data(cells)
		for idx := nc - 1; idx >= 0; idx -= 1 {
			if idx >= 16 {
				c16 := cp[idx - 16]
				intrinsics.prefetch_read_data(&next_arr[c16], 3)
				intrinsics.prefetch_read_data(&ec_arr[c16], 3)
			}
			if idx >= 8 {
				if r8 := next_arr[cp[idx - 8]]; r8 >= 0 do intrinsics.prefetch_write_data(&ec_arr[r8], 3)
			}
			ci := cp[idx]
			if r := next_arr[ci]; r >= 0 do ec_arr[r].load += ec_arr[ci].load
		}
	}
}

// One step of uplift and cutting, worked from the shore upward so each cell knows where
// the cell below it has ended up. Solving for the new height rather than stepping toward
// it keeps the result steady however long the step. Weak rock is cut faster and holds a
// gentler slope. Disjoint coastal drainage basins (built once in route()) are worked in
// parallel (or one L2-hot basin at a time on background islands) while keeping each basin's
// cells in exact g.order order.
ERODE_GROUPS :: 16
erode :: proc(g: ^Grid, dt: f32) #no_bounds_check {
	m := len(g.order)
	hcores := sync.atomic_load_explicit(&helping.cores, .Relaxed)
	if alone || m < 6144 || (hcores > 0 && sync.atomic_load(&helping.active_islands) >= hcores) {
		erode_slice(g, g.order[:], dt)
		return
	}
	if !g.groups_ready || g.groups_len != m {
		if len(g.basin) < g.n*g.n do g.basin = make([]u8, g.n*g.n)
		basin := raw_data(g.basin)
		next_arr := raw_data(g.next)
		area_arr := raw_data(g.area)
		order_arr := g.order[:]
		grp_area: [ERODE_GROUPS]f32
		bptr: [ERODE_GROUPS][^]i32
		blen: [ERODE_GROUPS]int
		bcap: [ERODE_GROUPS]int
		init_cap := max(m/ERODE_GROUPS*2, 256)
		for k in 0..<ERODE_GROUPS {
			if cap(g.group_bufs[k]) < init_cap do reserve(&g.group_bufs[k], init_cap)
			clear(&g.group_bufs[k])
			bptr[k] = raw_data(g.group_bufs[k])
			bcap[k] = cap(g.group_bufs[k])
		}
		for ci in order_arr {
			r := next_arr[ci]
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
				grp_area[best_g] += area_arr[ci]
			} else {
				grp = basin[r]
			}
			basin[ci] = grp
			gl := blen[grp]
			if gl == bcap[grp] {
				(^runtime.Raw_Dynamic_Array)(&g.group_bufs[grp]).len = gl
				reserve(&g.group_bufs[grp], gl*2)
				bptr[grp] = raw_data(g.group_bufs[grp])
				bcap[grp] = cap(g.group_bufs[grp])
			}
			bptr[grp][gl] = ci
			blen[grp] = gl + 1
		}
		n_groups := 0
		for k in 0..<ERODE_GROUPS {
			(^runtime.Raw_Dynamic_Array)(&g.group_bufs[k]).len = blen[k]
			if blen[k] > 0 {
				g.group_order[n_groups] = k
				n_groups += 1
			}
		}
		for i in 1..<n_groups {
			key := g.group_order[i]
			kl := blen[key]
			j := i - 1
			for j >= 0 && blen[g.group_order[j]] < kl {
				g.group_order[j + 1] = g.group_order[j]
				j -= 1
			}
			g.group_order[j + 1] = key
		}
		g.groups_n = n_groups
		g.groups_len = m
		g.groups_ready = true
	}
	Erode_Task :: struct { g: ^Grid, dt: f32 }
	task := Erode_Task{g = g, dt = dt}
	shared(g.groups_n, 1, &task, proc(t: ^Erode_Task, lo, hi: int) {
		g := t.g
		for k in lo..<hi {
			erode_slice(g, g.group_bufs[g.group_order[k]][:], t.dt)
		}
	})
}

creep :: proc(g: ^Grid, dt: f32) {
	rounds := int(math.ceil(CREEP*dt/(0.2*g.d*g.d)))
	k_val := CREEP*dt/(f32(rounds)*g.d*g.d)
	use_spans := g.spans_valid && rounds == 1
	if use_spans {
		if g.ly0 > g.ly1 do return
		n := g.n
		y0 := max(g.ly0, 1)
		y1 := min(g.ly1, n - 2)
		if y0 > y1 do return
		rx0 := max(g.lx0 - 1, 0)
		rx1 := min(g.lx1 + 1, n - 1)
		rw := rx1 - rx0 + 1
		cnt := y1 - y0 + 1
		part := cnt if cnt < 64 else max(cnt/16, 12)
		n_parts := (cnt + part - 1)/part
		// Save only the 2 halo rows (sy0-1 and sy1+1) per strip so workers update g.z in-place
		// using 2 L1-hot rolling row buffers, eliminating g.creep_tmp and keeping g.fill sorted!
		halos := make([]f32, 2*n_parts*rw, context.temp_allocator)
		z_raw := raw_data(g.z)
		h_raw := raw_data(halos)
		#no_bounds_check for p in 0..<n_parts {
			sy0 := y0 + p*part
			sy1 := min(sy0 + part, y1 + 1) - 1
			mem.copy(&h_raw[(2*p)*rw],     &z_raw[(sy0 - 1)*n + rx0], rw*size_of(f32))
			mem.copy(&h_raw[(2*p + 1)*rw], &z_raw[(sy1 + 1)*n + rx0], rw*size_of(f32))
		}
		Creep_Inplace :: struct { g: ^Grid, k: f32, y0, y1, part, rx0, rw: int, halos: []f32 }
		cr := Creep_Inplace{g, k_val, y0, y1, part, rx0, rw, halos}
		shared(n_parts, 1, &cr, proc(cr: ^Creep_Inplace, lo, hi: int) {
			g, n := cr.g, cr.g.n
			rx0, rw := cr.rx0, cr.rw
			z := raw_data(g.z)
			halos := raw_data(cr.halos)
			sea := raw_data(g.sea)
			weath := raw_data(g.weathered)
			uplift := raw_data(g.uplift)
			base := raw_data(g.base)
			bodies := raw_data(g.bodies)
			rbits := raw_data(g.roof_bits)
			claw := raw_data(g.creep_law)
			llo, lhi := raw_data(g.land_lo), raw_data(g.land_hi)
			base_mantle := region.story.mantle
			has_mantle := region.shape.skew > 0 || base_mantle > 0
			has_cover := rocks.cover != nil
			keep := g.keep
			slid_arr := raw_data(land.slid)
			slid_creep := F8(landslide.law.creep)
			left, rise := g.left, g.rise
			two_d := 2*g.d
			k := cr.k
			fast_no_bodies := bodies == nil && claw != nil
			fast_bodies := bodies != nil && rbits != nil && !has_cover && claw != nil
			zero := F8(0)
			one := F8(1)
			inv_span := F8(f32(1.2) - f32(0.7))
			eight_p :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
			stack_a, stack_b: [2048]f32
			up, cur: [^]f32
			heap_buf: []f32
			if rw <= len(stack_a) {
				up, cur = &stack_a[0], &stack_b[0]
			} else {
				heap_buf = make([]f32, 2*rw)
				up, cur = &heap_buf[0], &heap_buf[rw]
			}
			defer delete(heap_buf)
			#no_bounds_check for p in lo..<hi {
				sy0 := cr.y0 + p*cr.part
				sy1 := min(sy0 + cr.part, cr.y1 + 1) - 1
				mem.copy(up,  &halos[(2*p)*rw],   rw*size_of(f32))
				mem.copy(cur, &z[sy0*n + rx0],    rw*size_of(f32))
				bot_halo := ([^]f32)(&halos[(2*p + 1)*rw])
				for y := sy0; y <= sy1; y += 1 {
					dn := bot_halo if y == sy1 else ([^]f32)(&z[(y + 1)*n + rx0])
					x_start := max(int(llo[y]), 1)
					x_end := min(int(lhi[y]) + 1, n - 1)
					if x_start < x_end {
						row := y*n
						x := x_start
						for x + 8 <= x_end {
							c := row + x
							s8 := eight_p(sea, c)
							if s8 == 0x0101010101010101 {
								x += 8
								continue
							}
							lx := x - rx0
							z_raw_v := intrinsics.unaligned_load((^F8)(&cur[lx]))
							oc := simd.max(z_raw_v, zero)
							ol := simd.max(intrinsics.unaligned_load((^F8)(&cur[lx - 1])), zero)
							or_ := simd.max(intrinsics.unaligned_load((^F8)(&cur[lx + 1])), zero)
							ou := simd.max(intrinsics.unaligned_load((^F8)(&up[lx])), zero)
							od := simd.max(intrinsics.unaligned_load((^F8)(&dn[lx])), zero)
							rate_a: [8]f32
							if fast_no_bodies {
								pos := (oc + intrinsics.unaligned_load((^F8)(&uplift[c]))*F8(left) - F8(rise)) - intrinsics.unaligned_load((^F8)(&base[c])) - F8(STACK_LO)
								idx_a := simd.to_array(cast(I8)simd.clamp(pos, zero, F8(STACK_LEN - 1)))
								#unroll for j in 0..<8 do rate_a[j] = claw[idx_a[j]]
							} else if fast_bodies {
								pos := (oc + intrinsics.unaligned_load((^F8)(&uplift[c]))*F8(left) - F8(rise)) - intrinsics.unaligned_load((^F8)(&base[c])) - F8(STACK_LO)
								idx_a := simd.to_array(cast(I8)simd.clamp(pos, zero, F8(STACK_LEN - 1)))
								w := c >> 6
								sh := uint(c & 63)
								rmask := (rbits[w] >> sh) & 0xFF
								if sh > 56 do rmask |= (rbits[w + 1] << (64 - sh)) & 0xFF
								if rmask == 0 {
									#unroll for j in 0..<8 do rate_a[j] = claw[idx_a[j]]
								} else {
									oc_a := simd.to_array(oc)
									#unroll for j in 0..<8 {
										rate_a[j] = claw[idx_a[j]] if (rmask & (u64(1) << uint(j))) == 0 else wear(g, c + j, oc_a[j]).creep
									}
								}
							} else {
								oc_a := simd.to_array(oc)
								#unroll for j in 0..<8 do rate_a[j] = wear(g, c + j, oc_a[j]).creep
							}
							rate := simd.from_array(rate_a)
							if keep {
								slid_v := intrinsics.unaligned_load((^F8)(&slid_arr[c]))
								rate = simd.select(simd.lanes_gt(slid_v, F8(0.5)), slid_creep, rate)
							}
							mantle := F8(base_mantle)
							if has_mantle do mantle = mantle + F8(0.14)*intrinsics.unaligned_load((^F8)(&weath[c]))
							need_blend := simd.lanes_gt(mantle, rate)
							if simd.reduce_or(need_blend) != 0 {
								ax := simd.abs(or_ - ol)
								ay := simd.abs(od - ou)
								p_v := simd.max(ax, ay)
								q_v := simd.min(ax, ay)
								p_nz := simd.lanes_ne(p_v, zero)
								r := q_v/simd.select(p_nz, p_v, one)
								hyp := simd.select(p_nz, p_v*simd.sqrt(one + r*r), zero)
								t := simd.clamp((hyp/F8(two_d) - F8(0.7))/inv_span, zero, one)
								ss := t*t*(F8(3) - F8(2)*t)
								rate = simd.select(need_blend, mantle*(one - ss) + rate*ss, rate)
							}
							res := simd.max(oc + F8(k)*rate*(ol + or_ + ou + od - F8(4)*oc), F8(0.02))
							if s8 == 0 {
								intrinsics.unaligned_store((^F8)(&z[c]), res)
							} else {
								sea_mask := simd.lanes_ne(cast(U8)intrinsics.unaligned_load((^B8)(&sea[c])), U8(0))
								intrinsics.unaligned_store((^F8)(&z[c]), simd.select(sea_mask, z_raw_v, res))
							}
							x += 8
						}
						for ; x < x_end; x += 1 {
							c := row + x
							if sea[c] do continue
							lx := x - rx0
							oc := max(cur[lx], 0)
							ol := max(cur[lx - 1], 0)
							or_ := max(cur[lx + 1], 0)
							ou := max(up[lx], 0)
							od := max(dn[lx], 0)
							rate := wear(g, c, oc).creep
							mantle := base_mantle
							if has_mantle do mantle += 0.14*weath[c]
							if mantle > rate do rate = math.lerp(mantle, rate, smoothstep(0.7, 1.2, math.hypot(or_ - ol, od - ou)/two_d))
							z[c] = max(oc + k*rate*(ol + or_ + ou + od - 4*oc), 0.02)
						}
					}
					if y < sy1 {
						up, cur = cur, up
						mem.copy(cur, &z[(y + 1)*n + rx0], rw*size_of(f32))
					}
				}
			}
		})
		return
	}
	Creep :: struct { g: ^Grid, k: f32, y0: int, active_only: bool }
	g.fill_valid = false
	cr := Creep{g, k_val, 0, false}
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

// Tight bounding-box 2D prefix sum of land (!g.sea) cells. Fits in L2 cache (5-6x smaller than
// full sea_table) and gives bit-identical sea share via (area - land_count)/area.
Land_Table :: struct {
	data:           []i32,
	x0, y0, x1, y1: int,
	w:              int,
}

land_table_build :: proc(g: ^Grid, lt: ^Land_Table, allocator := context.allocator, min_dirty_y := 0) #no_bounds_check {
	n := g.n
	x0, y0, x1, y1 := 0, 0, n - 1, n - 1
	has_spans := g.spans_valid
	if has_spans {
		x0, y0, x1, y1 = g.lx0, g.ly0, g.lx1, g.ly1
	}
	if x0 > x1 || y0 > y1 {
		lt.x0, lt.y0, lt.x1, lt.y1, lt.w = x0, y0, x1, y1, 0
		return
	}
	bw := x1 - x0 + 1
	bh := y1 - y0 + 1
	w := bw + 1
	need := (bh + 1)*w
	same_box := lt.w == w && lt.x0 == x0 && lt.y0 == y0 && lt.x1 == x1 && lt.y1 == y1 && len(lt.data) >= need
	lt.x0, lt.y0, lt.x1, lt.y1, lt.w = x0, y0, x1, y1, w
	ry_start := 0
	if same_box && min_dirty_y > y0 {
		ry_start = min(min_dirty_y - y0, bh)
		if ry_start >= bh do return
	} else {
		if len(lt.data) < need {
			if allocator == context.allocator do delete(lt.data)
			lt.data = make([]i32, need, allocator)
		}
		mem.zero(raw_data(lt.data), w*size_of(i32))
	}
	d := raw_data(lt.data)
	sea := raw_data(g.sea)
	has_row_spans := has_spans && g.land_lo != nil
	llo := raw_data(g.land_lo)
	lhi := raw_data(g.land_hi)
	for ry in ry_start..<bh {
		y := y0 + ry
		prev := d[ry*w:]
		curr := d[(ry + 1)*w:]
		curr[0] = 0
		lx_a, lx_b := 0, bw - 1
		if has_row_spans {
			lx_a = max(int(llo[y]) - x0, 0)
			lx_b = min(int(lhi[y]) - x0, bw - 1)
		}
		if lx_a > lx_b {
			mem.copy(&curr[1], &prev[1], bw*size_of(i32))
			continue
		}
		if lx_a > 0 {
			mem.copy(&curr[1], &prev[1], lx_a*size_of(i32))
		}
		srow := sea[y*n + x0:]
		row: i32 = 0
		for rx in lx_a..=lx_b {
			row += i32(!srow[rx])
			curr[rx + 1] = prev[rx + 1] + row
		}
		rx := lx_b + 1
		if rx < bw {
			rv := I8(row)
			for rx + 8 <= bw {
				pv := intrinsics.unaligned_load((^I8)(&prev[rx + 1]))
				intrinsics.unaligned_store((^I8)(&curr[rx + 1]), pv + rv)
				rx += 8
			}
			for ; rx < bw; rx += 1 do curr[rx + 1] = prev[rx + 1] + row
		}
	}
}

share_lt :: #force_inline proc(lt: ^Land_Table, n, x, y, r: int) -> f32 #no_bounds_check {
	x0, y0 := clamp(x - r, 0, n), clamp(y - r, 0, n)
	x1, y1 := clamp(x + r + 1, 0, n), clamp(y + r + 1, 0, n)
	area := (x1 - x0)*(y1 - y0)
	if area <= 0 do return 0
	if lt.w == 0 do return 1
	qx0, qy0 := max(x0, lt.x0), max(y0, lt.y0)
	qx1, qy1 := min(x1, lt.x1 + 1), min(y1, lt.y1 + 1)
	land_cnt: i32 = 0
	if qx0 < qx1 && qy0 < qy1 {
		rx0, rx1 := qx0 - lt.x0, qx1 - lt.x0
		ry0, ry1 := qy0 - lt.y0, qy1 - lt.y0
		d := raw_data(lt.data)
		w := lt.w
		land_cnt = d[ry1*w + rx1] - d[ry0*w + rx1] - d[ry1*w + rx0] + d[ry0*w + rx0]
	}
	return f32(i32(area) - land_cnt)/f32(area)
}

exposure_lt :: #force_inline proc(lt: ^Land_Table, n, x, y, r: int, ahead: [2]int) -> f32 #no_bounds_check {
	around := share_lt(lt, n, x, y, r)
	return around*around*(0.3 + 0.7*share_lt(lt, n, x + ahead.x, y + ahead.y, r))
}

// Fast 2D box max/min over [x-back..x+back] x [y-back..y+back] clamped to [0..n-1], initialized at 0.
// Overlapping SIMD loads cover width 4..16 with zero scalar tail (min/max are idempotent).
box_hi_lo :: #force_inline proc(z_raw: [^]f32, n, x, y, back: int) -> (hi_z, lo_z: f32) #no_bounds_check {
	j0, j1 := max(y - back, 0), min(y + back, n - 1)
	i0, i1 := max(x - back, 0), min(x + back, n - 1)
	w := i1 - i0 + 1
	if w >= 8 && w <= 16 {
		vhi, vlo := F8(0), F8(0)
		i0_b := i1 - 7
		for j in j0..=j1 {
			zrow := z_raw[j*n:]
			a := intrinsics.unaligned_load((^F8)(&zrow[i0]))
			b := intrinsics.unaligned_load((^F8)(&zrow[i0_b]))
			vhi = simd.max(vhi, simd.max(a, b))
			vlo = simd.min(vlo, simd.min(a, b))
		}
		return simd.reduce_max(vhi), simd.reduce_min(vlo)
	}
	if w >= 4 && w <= 8 {
		vhi, vlo := F4(0), F4(0)
		i0_b := i1 - 3
		for j in j0..=j1 {
			zrow := z_raw[j*n:]
			a := intrinsics.unaligned_load((^F4)(&zrow[i0]))
			b := intrinsics.unaligned_load((^F4)(&zrow[i0_b]))
			vhi = simd.max(vhi, simd.max(a, b))
			vlo = simd.min(vlo, simd.min(a, b))
		}
		return simd.reduce_max(vhi), simd.reduce_min(vlo)
	}
	hi_z, lo_z = 0, 0
	for j in j0..=j1 {
		zrow := z_raw[j*n:]
		for i in i0..=i1 {
			zv := zrow[i]
			hi_z = max(hi_z, zv)
			lo_z = min(lo_z, zv)
		}
	}
	return hi_z, lo_z
}

// Locate cell c's exact index in g.order using O(log n) binary search on monotonically non-decreasing g.fill.
@(private="file")
order_find_oi :: #force_inline proc(order: [^]i32, fill: [^]f32, olen: int, c: i32) -> i32 #no_bounds_check {
	target := fill[c]
	lo, hi := 0, olen
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
		if fill[order[mid]] < target {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for lo < olen && fill[order[lo]] == target {
		if order[lo] == c do return i32(lo)
		lo += 1
	}
	return -1
}

coast :: proc(g: ^Grid, dt: f32) #no_bounds_check {
	n := g.n
	dm := fast_div_make(n)
	// Where the sea floor rises with the island, and in a warm sea coral builds a reef up from it to
	// just under the sea wherever the water is shallow enough, which grows out as a flat at the sea's
	// level while the sea stands, so that each stand of the sea leaves a terrace as the island rises.
	if sh := region.shape; sh.bank > 0 || sh.reef > 0 {
		for c in 0..<n*n do if g.sea[c] {
			g.z[c] += f32(sh.bank)*g.uplift[c]*g.lift*dt
			if g.z[c] > -REEF_DEPTH && g.z[c] < -REEF_TOP do g.z[c] = min(g.z[c] + f32(sh.reef)*dt, -REEF_TOP)
			if g.z[c] > 0 do g.sea[c], g.ec[c].cut = false, 0
		}
		if g.spans_valid do grid_update_spans(g)
		g.shore_valid = false
	}
	if g.sea_dirty || g.land_tbl.w == 0 {
		land_table_build(g, &g.land_tbl, context.allocator, g.sea_dirty_y)
		g.sea_dirty = false
		g.sea_dirty_y = n
	}
	lt := &g.land_tbl
	fast_shore := g.shore_valid && g.fill_valid && g.spans_valid && g.ly0 > 0 && g.ly1 < n - 1 && g.lx0 > 0 && g.lx1 < n - 1
	// Each cell on its own, shared among threads: the platform wears deeper. When fast_shore holds,
	// route_seed() already collected the exact shore list so land cells are skipped in 1 cycle!
	Wear :: struct { g: ^Grid, dt: f32, y0: int, fast_shore: bool }
	wy0, wcnt := 0, n
	if g.spans_valid {
		if g.sy0 <= g.sy1 {
			wy0, wcnt = g.sy0, g.sy1 - g.sy0 + 1
		} else {
			wcnt = 0
		}
	}
	w := Wear{g, dt, wy0, fast_shore}
	if wcnt > 0 do shared(wcnt, wcnt if n <= 160 else max(wcnt/16, 16), &w, proc(w: ^Wear, lo, hi: int) {
		g, n, dt, fs := w.g, w.g.n, w.dt, w.fast_shore
		sea := raw_data(g.sea)
		z := raw_data(g.z)
		seen := raw_data(g.seen)
		slo, shi := raw_data(g.shallow_lo), raw_data(g.shallow_hi)
		has_spans := g.spans_valid
		wb_neg := F8(-WAVE_BASE)
		wb_pos := F8(WAVE_BASE)
		ab_dt := F8(ABRADE*dt)
		one := F8(1)
		eight_p :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
		#no_bounds_check for yi in lo..<hi {
			y := w.y0 + yi
			x_start, x_end := 0, n
			if has_spans {
				x_start, x_end = int(slo[y]), int(shi[y]) + 1
				if x_start >= x_end do continue
			}
			row := y*n
			interior_y := y > 0 && y < n - 1
			for x := x_start; x < x_end; {
				c := row + x
				if interior_y && x > 0 && x + 8 <= x_end && x + 9 <= n {
					cur := eight_p(sea, c)
					if cur == 0x0101010101010101 {
						zv := intrinsics.unaligned_load((^F8)(&z[c]))
						mask := simd.lanes_gt(zv, wb_neg)
						if simd.reduce_or(mask) != 0 {
							nv := zv - ab_dt*(one + zv/wb_pos)
							intrinsics.unaligned_store((^F8)(&z[c]), simd.select(mask, nv, zv))
						}
						x += 8
						continue
					}
					if cur == 0 {
						if !fs {
							shore := 0x0101010101010101 & (eight_p(sea, c - n - 1) | eight_p(sea, c - n) | eight_p(sea, c - n + 1) |
								eight_p(sea, c - 1) | eight_p(sea, c + 1) |
								eight_p(sea, c + n - 1) | eight_p(sea, c + n) | eight_p(sea, c + n + 1))
							intrinsics.unaligned_store((^u64)(&seen[c]), shore)
						}
						x += 8
						continue
					}
				}
				if sea[c] {
					if z[c] > -WAVE_BASE do z[c] -= ABRADE*dt*(1 + z[c]/WAVE_BASE)
				} else if !fs {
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
	ec_raw := raw_data(g.ec)
	weath_raw := raw_data(g.weathered)
	if len(g.dirty_stamp) < n*n {
		sparse_free(g.dirty_stamp); sparse_free(g.max_col_z)
		g.dirty_stamp = sparse_make(i32, n*n)
		g.max_col_z = sparse_make(f32, n*n)
	}
	Shore_Info  :: struct { exposed, cut_add, hi_z, lo_z, erodes: f32 }
	need_silt := region.shape.silt != 0
	mouth_list := make([dynamic]i32, 0, 256, context.temp_allocator)
	area_raw := raw_data(g.area)
	g.dirty_seq += 1
	stamp := g.dirty_seq
	dstamp := raw_data(g.dirty_stamp)
	mcolz := raw_data(g.max_col_z)
	any_collapsed := false

	if fast_shore {
		// Zero-g.order-scan & zero-sort path: route_flood_soa already emitted g.shore_buf in exact
		// g.order order with exact oi! Only rare newly-exposed collapse neighbours use pending heap.
		if len(g.shore_stamp) < n*n {
			sparse_free(g.shore_stamp)
			g.shore_stamp = sparse_make(i32, n*n)
		}
		g.shore_seq += 1
		sstamp := g.shore_seq
		m_sh := len(g.shore_buf)
		shore_info := make([]Shore_Info, m_sh, context.temp_allocator)
		if m_sh > 0 {
			Fast_Cliff_Ctx :: struct {
				g:       ^Grid,
				lt:      ^Land_Table,
				sbuf:    [^]Shore_Entry,
				info:    [^]Shore_Info,
				sstamp:  i32,
				dm:      Fast_Div,
				r, back: int,
				ahead:   [2]int,
				dt:      f32,
			}
			fctx := Fast_Cliff_Ctx{g, lt, raw_data(g.shore_buf), raw_data(shore_info), sstamp, dm, r, back, ahead, dt}
			part := m_sh if m_sh < 512 else max(m_sh/16, 64)
			shared(m_sh, part, &fctx, proc(cc: ^Fast_Cliff_Ctx, lo, hi: int) {
				g, n, back, dt := cc.g, cc.g.n, cc.back, cc.dt
				z_raw := raw_data(g.z)
				uplift_raw := raw_data(g.uplift)
				base_raw := raw_data(g.base)
				bodies_raw := raw_data(g.bodies)
				rbits := raw_data(g.roof_bits)
				elaw := raw_data(g.erode_law)
				ss_raw := raw_data(g.shore_stamp)
				sstamp := cc.sstamp
				left, rise := g.left, g.rise
				fast_no_bodies := bodies_raw == nil && !g.keep && elaw != nil
				fast_bodies := bodies_raw != nil && rbits != nil && rocks.cover == nil && !g.keep && elaw != nil
				#no_bounds_check for idx in lo..<hi {
					c := int(cc.sbuf[idx].c)
					ss_raw[c] = sstamp
					x, y := fast_divmod(c, cc.dm)
					exposed := exposure_lt(cc.lt, n, x, y, cc.r, cc.ahead)
					cut_add, hi_z, lo_z, erodes: f32
					if exposed >= SHELTER {
						hi_z, lo_z = box_hi_lo(z_raw, n, x, y, back)
						if fast_no_bodies || (fast_bodies && (rbits[c >> 6] & (u64(1) << uint(c & 63))) == 0) {
							yv := 0.5 + uplift_raw[c]*left - rise
							erodes = elaw[clamp(int(yv - base_raw[c] - STACK_LO), 0, STACK_LEN - 1)].erodes
						} else {
							erodes = wear(g, c, 0.5).erodes
						}
						cut_add = WAVES*dt*exposed*erodes*min(-lo_z/WAVE_BASE, 1)/(hi_z + PLATFORM)
					}
					cc.info[idx] = {exposed, cut_add, hi_z, lo_z, erodes}
				}
			})
		}
		sbuf := raw_data(g.shore_buf)
		ss_raw := raw_data(g.shore_stamp)
		order_raw := raw_data(g.order)
		fill_raw := raw_data(g.fill)
		olen := len(g.order)
		elaw_c := raw_data(g.erode_law)
		uplift_c := raw_data(g.uplift)
		base_c := raw_data(g.base)
		bodies_c := raw_data(g.bodies)
		rbits_c := raw_data(g.roof_bits)
		fast_no_bodies_c := bodies_c == nil && !g.keep && elaw_c != nil
		fast_bodies_c := bodies_c != nil && rbits_c != nil && rocks.cover == nil && !g.keep && elaw_c != nil
		left_c, rise_c := g.left, g.rise
		pending := make([dynamic]Shore_Entry, 0, 64, context.temp_allocator)
		pend_push :: #force_inline proc(p: ^[dynamic]Shore_Entry, e: Shore_Entry) #no_bounds_check {
			append(p, e)
			i := len(p) - 1
			for i > 0 {
				parent := (i - 1) >> 1
				if p[parent].oi <= e.oi do break
				p[i] = p[parent]
				i = parent
			}
			p[i] = e
		}
		pend_pop :: #force_inline proc(p: ^[dynamic]Shore_Entry) -> Shore_Entry #no_bounds_check {
			top := p[0]
			last := pop(p)
			pn := len(p)
			if pn > 0 {
				i := 0
				for {
					ch := i*2 + 1
					if ch >= pn do break
					if ch + 1 < pn && p[ch + 1].oi < p[ch].oi do ch += 1
					if last.oi <= p[ch].oi do break
					p[i] = p[ch]
					i = ch
				}
				p[i] = last
			}
			return top
		}
		si := 0
		for si < m_sh || len(pending) > 0 {
			c: int
			oi: i32
			exposed: f32
			if len(pending) == 0 || (si < m_sh && sbuf[si].oi < pending[0].oi) {
				se := sbuf[si]
				inf := shore_info[si]
				si += 1
				oi = se.oi
				c = int(se.c)
				exposed = inf.exposed
				if exposed >= SHELTER {
					if !any_collapsed || dstamp[c] != stamp {
						ec_raw[c].cut += inf.cut_add
					} else {
						new_lo := min(inf.lo_z, f32(-PLATFORM))
						if mcolz[c] < inf.hi_z {
							if new_lo == inf.lo_z {
								ec_raw[c].cut += inf.cut_add
							} else {
								ec_raw[c].cut += WAVES*dt*exposed*inf.erodes*min(-new_lo/WAVE_BASE, 1)/(inf.hi_z + PLATFORM)
							}
						} else {
							x, y := fast_divmod(c, dm)
							hi_z, lo_z := box_hi_lo(z_raw, n, x, y, back)
							ec_raw[c].cut += WAVES*dt*exposed*inf.erodes*min(-lo_z/WAVE_BASE, 1)/(hi_z + PLATFORM)
						}
					}
				}
			} else {
				pe := pend_pop(&pending)
				c = int(pe.c)
				oi = pe.oi
				x, y := fast_divmod(c, dm)
				exposed = exposure_lt(lt, n, x, y, r, ahead)
				if exposed >= SHELTER {
					hi_z, lo_z := box_hi_lo(z_raw, n, x, y, back)
					erodes: f32
					if fast_no_bodies_c || (fast_bodies_c && (rbits_c[c >> 6] & (u64(1) << uint(c & 63))) == 0) {
						yv := 0.5 + uplift_c[c]*left_c - rise_c
						erodes = elaw_c[clamp(int(yv - base_c[c] - STACK_LO), 0, STACK_LEN - 1)].erodes
					} else {
						erodes = wear(g, c, 0.5).erodes
					}
					ec_raw[c].cut += WAVES*dt*exposed*erodes*min(-lo_z/WAVE_BASE, 1)/(hi_z + PLATFORM)
				}
			}
			if ec_raw[c].cut >= g.d {
				x, y := fast_divmod(c, dm)
				if y < g.sea_dirty_y do g.sea_dirty_y = y
				old_z := z_raw[c]
				z_raw[c], sea_raw[c], weath_raw[c], next_raw[c] = -PLATFORM, true, 0, -1
				for o in OFFSETS {
					nb := c + o.y*n + o.x
					if !sea_raw[nb] && ss_raw[nb] != sstamp {
						ss_raw[nb] = sstamp
						nb_oi := order_find_oi(order_raw, fill_raw, olen, i32(nb))
						if nb_oi > oi do pend_push(&pending, {i32(nb), nb_oi})
					}
				}
				j0, j1 := max(y - back, 0), min(y + back, n - 1)
				i0, i1 := max(x - back, 0), min(x + back, n - 1)
				for j in j0..=j1 {
					off := j*n
					drow := dstamp[off:]
					mrow := mcolz[off:]
					for i in i0..=i1 {
						if drow[i] != stamp {
							drow[i] = stamp
							mrow[i] = old_z
						} else if old_z > mrow[i] {
							mrow[i] = old_z
						}
					}
				}
				any_collapsed = true
			}
			ec_raw[c].face = 1 + smoothstep(SHELTER, 0.2, exposed)
			if need_silt && next_raw[c] == -1 && area_raw[c] >= CHANNEL_AREA && ec_raw[c].load > 0 {
				append(&mouth_list, i32(c))
			}
		}
		if any_collapsed {
			g.sea_dirty = true
			g.shore_valid = false
			g.shore_seeds_valid = false
		}
	} else {
	// Fallback path (reef/bank steps or border land): collect shore cells from g.order.
	shore_cells := make([dynamic]Shore_Entry, 0, min(len(g.order), 8192), context.temp_allocator)
	for ci, oi in g.order do if seen[ci] do append(&shore_cells, Shore_Entry{ci, i32(oi)})
	shore_info := make([]Shore_Info, len(shore_cells), context.temp_allocator)
	if len(shore_cells) > 0 {
		Cliff_Ctx :: struct {
			g:       ^Grid,
			lt:      ^Land_Table,
			cells:   []Shore_Entry,
			info:    []Shore_Info,
			dm:      Fast_Div,
			r, back: int,
			ahead:   [2]int,
			dt:      f32,
		}
		cctx := Cliff_Ctx{g, lt, shore_cells[:], shore_info, dm, r, back, ahead, dt}
		part := len(shore_cells) if len(shore_cells) < 512 else max(len(shore_cells)/16, 64)
		shared(len(shore_cells), part, &cctx, proc(cc: ^Cliff_Ctx, lo, hi: int) {
			g, n, back, dt := cc.g, cc.g.n, cc.back, cc.dt
			z_raw := raw_data(g.z)
			uplift_raw := raw_data(g.uplift)
			base_raw := raw_data(g.base)
			bodies_raw := raw_data(g.bodies)
			elaw := raw_data(g.erode_law)
			left, rise := g.left, g.rise
			fast_no_bodies := bodies_raw == nil && !g.keep && elaw != nil
			fast_bodies := bodies_raw != nil && rocks.cover == nil && !g.keep && elaw != nil
			#no_bounds_check for idx in lo..<hi {
				c := int(cc.cells[idx].c)
				x, y := fast_divmod(c, cc.dm)
				exposed := exposure_lt(cc.lt, n, x, y, cc.r, cc.ahead)
				cut_add, hi_z, lo_z, erodes: f32
				if exposed >= SHELTER {
					hi_z, lo_z = box_hi_lo(z_raw, n, x, y, back)
					if fast_no_bodies {
						yv := 0.5 + uplift_raw[c]*left - rise
						erodes = elaw[clamp(int(yv - base_raw[c] - STACK_LO), 0, STACK_LEN - 1)].erodes
					} else if fast_bodies && bodies_raw[c].roof == NO_ROOF {
						yv := 0.5 + uplift_raw[c]*left - rise
						erodes = elaw[clamp(int(yv - base_raw[c] - STACK_LO), 0, STACK_LEN - 1)].erodes
					} else {
						erodes = wear(g, c, 0.5).erodes
					}
					cut_add = WAVES*dt*exposed*erodes*min(-lo_z/WAVE_BASE, 1)/(hi_z + PLATFORM)
				}
				cc.info[idx] = {exposed, cut_add, hi_z, lo_z, erodes}
			}
		})
	}
	new_shore := false
	collapse_cell :: #force_inline proc(
		c, x, y, n, back: int, stamp: i32,
		z_raw: [^]f32, sea_raw: [^]bool, weath_raw: [^]f32, next_raw: [^]i32, seen: [^]bool,
		dstamp: [^]i32, mcolz: [^]f32, new_shore: ^bool,
	) #no_bounds_check {
		old_z := z_raw[c]
		z_raw[c], sea_raw[c], weath_raw[c], next_raw[c] = -PLATFORM, true, 0, -1
		for o in OFFSETS {
			nb := c + o.y*n + o.x
			if !seen[nb] {
				seen[nb] = true
				if !sea_raw[nb] do new_shore^ = true
			}
		}
		j0, j1 := max(y - back, 0), min(y + back, n - 1)
		i0, i1 := max(x - back, 0), min(x + back, n - 1)
		for j in j0..=j1 {
			off := j*n
			drow := dstamp[off:]
			mrow := mcolz[off:]
			for i in i0..=i1 {
				if drow[i] != stamp {
					drow[i] = stamp
					mrow[i] = old_z
				} else if old_z > mrow[i] {
					mrow[i] = old_z
				}
			}
		}
	}

	resume_oi := len(g.order)
	si := 0
	for sc_idx := 0; sc_idx < len(shore_cells); sc_idx += 1 {
		se := shore_cells[sc_idx]
		c := int(se.c)
		inf := shore_info[sc_idx]
		exposed := inf.exposed
		if exposed >= SHELTER {
			if !any_collapsed || dstamp[c] != stamp {
				ec_raw[c].cut += inf.cut_add
			} else {
				new_lo := min(inf.lo_z, f32(-PLATFORM))
				if mcolz[c] < inf.hi_z {
					if new_lo == inf.lo_z {
						ec_raw[c].cut += inf.cut_add
					} else {
						ec_raw[c].cut += WAVES*dt*exposed*inf.erodes*min(-new_lo/WAVE_BASE, 1)/(inf.hi_z + PLATFORM)
					}
				} else {
					x, y := fast_divmod(c, dm)
					hi_z, lo_z := box_hi_lo(z_raw, n, x, y, back)
					ec_raw[c].cut += WAVES*dt*exposed*inf.erodes*min(-lo_z/WAVE_BASE, 1)/(hi_z + PLATFORM)
				}
			}
		}
		if ec_raw[c].cut >= g.d {
			x, y := fast_divmod(c, dm)
			if y < g.sea_dirty_y do g.sea_dirty_y = y
			collapse_cell(c, x, y, n, back, stamp, z_raw, sea_raw, weath_raw, next_raw, seen, dstamp, mcolz, &new_shore)
			any_collapsed = true
		}
		ec_raw[c].face = 1 + smoothstep(SHELTER, 0.2, exposed)
		if need_silt && next_raw[c] == -1 && area_raw[c] >= CHANNEL_AREA && ec_raw[c].load > 0 {
			append(&mouth_list, se.c)
		}
		if new_shore {
			si = sc_idx + 1
			resume_oi = int(se.oi) + 1
			break
		}
	}
	if resume_oi < len(g.order) {
		elaw_c := raw_data(g.erode_law)
		uplift_c := raw_data(g.uplift)
		base_c := raw_data(g.base)
		bodies_c := raw_data(g.bodies)
		fast_no_bodies_c := bodies_c == nil && !g.keep && elaw_c != nil
		fast_bodies_c := bodies_c != nil && rocks.cover == nil && !g.keep && elaw_c != nil
		left_c, rise_c := g.left, g.rise
		for ci in g.order[resume_oi:] {
			c := int(ci)
			if !seen[c] do continue
			from_pre := si < len(shore_cells) && shore_cells[si].c == ci
			if from_pre do si += 1
			exposed: f32
			if from_pre {
				inf := shore_info[si - 1]
				exposed = inf.exposed
				if exposed >= SHELTER {
					if dstamp[c] != stamp {
						ec_raw[c].cut += inf.cut_add
					} else {
						new_lo := min(inf.lo_z, f32(-PLATFORM))
						if mcolz[c] < inf.hi_z {
							if new_lo == inf.lo_z {
								ec_raw[c].cut += inf.cut_add
							} else {
								ec_raw[c].cut += WAVES*dt*exposed*inf.erodes*min(-new_lo/WAVE_BASE, 1)/(inf.hi_z + PLATFORM)
							}
						} else {
							x, y := fast_divmod(c, dm)
							hi_z, lo_z := box_hi_lo(z_raw, n, x, y, back)
							ec_raw[c].cut += WAVES*dt*exposed*inf.erodes*min(-lo_z/WAVE_BASE, 1)/(hi_z + PLATFORM)
						}
					}
				}
			} else {
				x, y := fast_divmod(c, dm)
				exposed = exposure_lt(lt, n, x, y, r, ahead)
				if exposed >= SHELTER {
					hi_z, lo_z := box_hi_lo(z_raw, n, x, y, back)
					erodes: f32
					if fast_no_bodies_c || (fast_bodies_c && bodies_c[c].roof == NO_ROOF) {
						yv := 0.5 + uplift_c[c]*left_c - rise_c
						erodes = elaw_c[clamp(int(yv - base_c[c] - STACK_LO), 0, STACK_LEN - 1)].erodes
					} else {
						erodes = wear(g, c, 0.5).erodes
					}
					ec_raw[c].cut += WAVES*dt*exposed*erodes*min(-lo_z/WAVE_BASE, 1)/(hi_z + PLATFORM)
				}
			}
			if ec_raw[c].cut >= g.d {
				x, y := fast_divmod(c, dm)
				if y < g.sea_dirty_y do g.sea_dirty_y = y
				collapse_cell(c, x, y, n, back, stamp, z_raw, sea_raw, weath_raw, next_raw, seen, dstamp, mcolz, &new_shore)
				any_collapsed = true
			}
			ec_raw[c].face = 1 + smoothstep(SHELTER, 0.2, exposed)
			if need_silt && next_raw[c] == -1 && area_raw[c] >= CHANNEL_AREA && ec_raw[c].load > 0 {
				append(&mouth_list, ci)
			}
		}
	}
	if any_collapsed {
		g.sea_dirty = true
		g.shore_valid = false
		g.shore_seeds_valid = false
	}
	}

	// Follow each stream's load through the connected, sheltered water of its bay.
	if !need_silt do return
	if g.reached == nil do g.reached = sparse_make(i32, n*n)
	silt_f := f32(region.shape.silt)
	// Note: if any non-shore border cell could have next == -1 (only in non-island tests), fall back.
	if g.spans_valid && g.ly0 > 0 && g.ly1 < n - 1 && g.lx0 > 0 && g.lx1 < n - 1 {
		for ci in mouth_list {
			bay_fill_lt(g, lt, ci, ec_raw[ci].load*silt_f, r, ahead, &g.bed)
		}
	} else {
		for ci in g.order do if next_raw[ci] == -1 && area_raw[ci] >= CHANNEL_AREA && ec_raw[ci].load > 0 {
			bay_fill_lt(g, lt, ci, ec_raw[ci].load*silt_f, r, ahead, &g.bed)
		}
	}
}

Deposit :: struct { c: int, distance, thickness: f32 }

bay_fill_lt :: proc(g: ^Grid, lt: ^Land_Table, mouth: i32, load: f32, r: int, ahead: [2]int, bed: ^[dynamic]Deposit) #no_bounds_check {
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
	ahead_off := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
	offsets := OFFSETS
	for g.heap.n > 0 {
		item := heap_pop(&g.heap)
		k := int(item.c)
		if item.h > edge + FRONT do break
		kx, ky := fast_divmod(k, dm)
		if item.c != mouth {
			if item.h > fill_raw[k] do continue
			waves := exposure_lt(lt, n, kx, ky, r, ahead)
			if waves >= SHELTER do continue
			// As the water opens to the swell, only the deeper bed keeps its silt.
			top := max(FLAT - FLAT_FALL*item.h, FLAT_FOOT) - WAVE_BASE*smoothstep(0.8*SHELTER, SHELTER, waves)
			if thick := top - z_raw[k]; thick > 0 {
				append(bed, Deposit{k, item.h, thick})
				room += thick
				if room >= need do edge = min(edge, item.h)
			}
		}
		if steps_raw != nil && kx > 0 && ky > 0 && kx < n - 1 && ky < n - 1 {
			st := steps_raw[k]
			for dir in 0..<8 {
				c := k + ahead_off[dir]
				if !sea_raw[c] || i32(c) == mouth do continue
				d := item.h + st[dir]
				if reached_raw[c] == mouths && fill_raw[c] <= d do continue
				reached_raw[c], fill_raw[c] = mouths, d
				heap_push(&g.heap, {d, i32(c)})
			}
		} else if steps_raw != nil {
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
	lo, hi := edge, edge + FRONT
	if room >= need do for _ in 0..<20 {
		end, sum := (lo + hi)/2, f32(0)
		for p in bed^ do sum += p.thickness*smoothstep(0, FRONT, end - p.distance)
		if sum > need do hi = end
		else do lo = end
	}
	ec_raw := raw_data(g.ec)
	for p in bed^ {
		z_raw[p.c] += p.thickness*smoothstep(0, FRONT, lo - p.distance)
		if z_raw[p.c] > 0 {
			sea_raw[p.c] = false
			g.shore_seeds_valid = false
			px, py := fast_divmod(p.c, dm)
			if ec_raw != nil && ec_raw[p.c].soft == 0 {
				grid_init_cell(g, p.c, px, py)
			}
			if g.spans_valid do grid_expand_land(g, px, py)
		} else if z_raw[p.c] > -WAVE_BASE && g.spans_valid {
			px, py := fast_divmod(p.c, dm)
			grid_expand_shallow(g, px, py)
		}
	}
}

// Lazily initialize rock/uplift/soft/ec for a deep sea cell skipped during refine() if bay silt raises it to land.
@(private="file")
grid_init_cell :: proc(g: ^Grid, c, x, y: int) #no_bounds_check {
	n := g.n
	d64, half := f64(g.d), region.size/2
	px, pz := (f64(x) + 0.5)*d64 - half, (f64(y) + 0.5)*d64 - half
	s := shore(px, pz, true)
	soft := math.exp(0.8*(hash01(i32(x), i32(y), seed + 6 + u32(n)) - 0.5))
	has_faults := false
	for body in rocks.bodies do if body.what == .Fault { has_faults = true; break }
	weak := rock_weak(px, pz) if has_faults else f32(1)
	if rocks.cover == nil do soft *= weak
	u := rock_base(px, pz, LAND_CELL)
	g.base[c] = u.base
	ec_base := u.base
	if g.bodies != nil {
		g.bodies[c] = {u.cover, u.roof, u.body, weak, u.prov}
		if u.roof != NO_ROOF {
			if g.roof_bits != nil do g.roof_bits[c >> 6] |= u64(1) << uint(c & 63)
			ec_base = 1e30
		}
	}
	up := uplift_at(px, pz, s)
	g.uplift[c] = up
	g.ec[c] = {soft = soft, uplift = up, base = ec_base, nlen = g.d, face = 1}
}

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
	ec_raw := raw_data(g.ec)
	for p in bed^ {
		z_raw[p.c] += p.thickness*smoothstep(0, FRONT, lo - p.distance)
		if z_raw[p.c] > 0 {
			sea_raw[p.c] = false
			g.shore_seeds_valid = false
			px, py := fast_divmod(p.c, dm)
			if ec_raw != nil && ec_raw[p.c].soft == 0 {
				grid_init_cell(g, p.c, px, py)
			}
			if g.spans_valid do grid_expand_land(g, px, py)
		} else if z_raw[p.c] > -WAVE_BASE && g.spans_valid {
			px, py := fast_divmod(p.c, dm)
			grid_expand_shallow(g, px, py)
		}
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
	grid_alloc_blocks(g)

	has_faults := false
	for body in rocks.bodies do if body.what == .Fault { has_faults = true; break }
	// Deep open-sea cells can skip rock_base/uplift/soft/ec at -25 m whenever no bank uplift,
	// reef growth, or future sea drop applies (even with silt != 0: bay_fill_lt lazily initializes
	// any rare cell that silt raises above 0, while jitter/steps stay initialized to -150 m).
	can_skip_deep := region.shape.bank == 0 && region.shape.reef == 0
	cum_sea, min_future_sea := f32(0), f32(0)
	for p in region.history do if f32(p.cell) <= g.d {
		cum_sea += p.sea
		min_future_sea = min(min_future_sea, cum_sea)
	}
	skip_z_rock := f32(0) if (can_skip_deep && min_future_sea >= 0) else f32(-150)
	skip_z_steps := f32(-25) if (can_skip_deep && min_future_sea >= 0 && region.shape.silt == 0) else f32(-150)
	vx0, vy0, vx1, vy1 := n, n, -1, -1
	if can_skip_deep {
		sh := region.shape
		min_lump := max(1 - f32(abs(sh.lumps)), 0.01)
		det := max(sh.xx*sh.zz - 0.25*sh.xz*sh.xz, 1e-6)
		inv_x := math.sqrt(sh.zz/det)
		inv_z := math.sqrt(sh.xx/det)
		d64, half := f64(g.d), region.size/2
		for p, pi in region.history do if p.vents > 0 && f32(p.cell) <= g.d {
			for v in region.vents do if v.phase == pi {
				// Conservative upper bound on vent reach (v.top can be at most ~2000 m over sea bed).
				ratio := max(f32(1), (v.top + 800)/max(v.build, 1))/min_lump
				max_r := f64(v.reach)*f64(math.pow(ratio, 1/max(v.form, 0.1))) + 2*d64
				rx, rz := max_r*inv_x + 4*d64, max_r*inv_z + 4*d64
				vx0 = min(vx0, max(int(math.floor((v.at.x - rx + half)/d64)), 0))
				vx1 = max(vx1, min(int(math.ceil((v.at.x + rx + half)/d64)), n - 1))
				vy0 = min(vy0, max(int(math.floor((v.at.y - rz + half)/d64)), 0))
				vy1 = max(vy1, min(int(math.ceil((v.at.y + rz + half)/d64)), n - 1))
			}
		}
	}
	// Precompute coarse cells whose 5x5 neighbourhood holds identical z <= 0 so refine() can
	// skip noise() + bilinear lerp with 100% bit-identical results (warp is in [-0.8, +0.8], so
	// fine cells at 2*cx..2*cx+1 only ever sample coarse cells in cx-2..cx+2).
	m := coarse.n
	flat_coarse := make([]bool, m*m)
	defer delete(flat_coarse)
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
	Ref_Ctx :: struct { g, coarse: ^Grid, flat_coarse: []bool, has_faults, can_skip_deep: bool, skip_z_rock, skip_z_steps: f32, vx0, vy0, vx1, vy1: int }
	rctx := Ref_Ctx{g, coarse, flat_coarse, has_faults, can_skip_deep, skip_z_rock, skip_z_steps, vx0, vy0, vx1, vy1}
	shared(g.n, rows(g.n), &rctx, proc(rc: ^Ref_Ctx, lo, hi: int) {
		g, coarse := rc.g, rc.coarse
		n, m := g.n, coarse.n
		cz := raw_data(coarse.z)
		cec := raw_data(coarse.ec)
		cweath := raw_data(coarse.weathered)
		fc_raw := raw_data(rc.flat_coarse)
		gz := raw_data(g.z)
		gsea := raw_data(g.sea)
		gec := raw_data(g.ec)
		gweath := raw_data(g.weathered)
		gjit := raw_data(g.jitter)
		gbase := raw_data(g.base)
		guplift := raw_data(g.uplift)
		gbodies := raw_data(g.bodies)
		rbits := raw_data(g.roof_bits)
		d, d64, half := g.d, f64(g.d), region.size/2
		s6, s7, s8 := seed + 6 + u32(n), seed + 7 + u32(n), seed + 8 + u32(n)
		s11, s12, s10 := seed + 11 + u32(n), seed + 12 + u32(n), seed + 10
		no_cover := rocks.cover == nil
		has_bodies := g.bodies != nil
		has_faults := rc.has_faults
		can_skip_deep := rc.can_skip_deep
		skip_z_rock := rc.skip_z_rock
		skip_z_steps := rc.skip_z_steps
		vx0, vy0, vx1, vy1 := rc.vx0, rc.vy0, rc.vx1, rc.vy1
		wx_nc, wz_nc: Noise_Cache
		sh_nc: [4]Noise_Cache
		w_nc, fold_nc, cover_nc: [2]Noise_Cache
		l_nc: [3]Noise_Cache
		noise_cache_init(&wx_nc); noise_cache_init(&wz_nc)
		for &c in sh_nc do noise_cache_init(&c)
		for &c in w_nc do noise_cache_init(&c)
		for &c in fold_nc do noise_cache_init(&c)
		for &c in cover_nc do noise_cache_init(&c)
		for &c in l_nc do noise_cache_init(&c)
		z_min := (f64(lo) + 0.5)*d64 - half
		z_max := (f64(hi - 1) + 0.5)*d64 - half
		prev_cull := rock_cull_begin(-half, z_min, half, z_max, LAND_CELL)
		defer rock_cull_end(prev_cull)
		fast_floor_f32 :: #force_inline proc "contextless" (v: f32) -> int {
			i := int(v)
			if v < f32(i) do i -= 1
			return i
		}
		#no_bounds_check for y in lo..<hi {
			row := y*n
			fy9 := f64(y)/9
			fv0 := (f32(y) + 0.5)/2 - 0.5
			iy := i32(y)
			pz := (f64(y) + 0.5)*d64 - half
			cy := y >> 1
			cy_row := cy*m
			in_vy := y >= vy0 && y <= vy1
			for x in 0..<n {
				c := row + x
				ix := i32(x)
				cx := x >> 1
				z: f32
				k_ref: int
				in_vent := in_vy && x >= vx0 && x <= vx1
				if fc_raw[cy_row + cx] {
					z = cz[cy_row + cx]
					if can_skip_deep && !in_vent && z <= skip_z_rock {
						gsea[c] = true
						gz[c] = z
						if z > skip_z_steps {
							gjit[c] = [2]f32{hash01(ix, iy, s7) - 0.5, hash01(ix, iy, s8) - 0.5}*0.9
						} else {
							near_vent := y >= vy0 - 1 && y <= vy1 + 1 && x >= vx0 - 1 && x <= vx1 + 1
							if near_vent || !(fc_raw[cy_row + cx - 1] && fc_raw[cy_row + cx + 1] &&
								fc_raw[cy_row - m + cx - 1] && fc_raw[cy_row - m + cx] && fc_raw[cy_row - m + cx + 1] &&
								fc_raw[cy_row + m + cx - 1] && fc_raw[cy_row + m + cx] && fc_raw[cy_row + m + cx + 1]) {
								gjit[c] = [2]f32{hash01(ix, iy, s7) - 0.5, hash01(ix, iy, s8) - 0.5}*0.9
							}
						}
						continue
					}
					gjit[c] = [2]f32{hash01(ix, iy, s7) - 0.5, hash01(ix, iy, s8) - 0.5}*0.9
				} else {
					gjit[c] = [2]f32{hash01(ix, iy, s7) - 0.5, hash01(ix, iy, s8) - 0.5}*0.9
					fx9 := f64(x)/9
					wx := noise1_cached(&wx_nc, fx9, fy9, s11)
					wz := noise1_cached(&wz_nc, fx9, fy9, s12)
					u, v := (f32(x) + 0.5)/2 - 0.5 + 1.6*(wx - 0.5), fv0 + 1.6*(wz - 0.5)
					x0, y0 := clamp(fast_floor_f32(u), 0, m - 2), clamp(fast_floor_f32(v), 0, m - 2)
					tu, tv := clamp(u - f32(x0), 0, 1), clamp(v - f32(y0), 0, 1)
					k_ref = y0*m + x0
					z = math.lerp(math.lerp(cz[k_ref], cz[k_ref + 1], tu), math.lerp(cz[k_ref + m], cz[k_ref + m + 1], tu), tv)
				}
				fc: f32
				if z <= 0 {
					gsea[c] = true
					gz[c] = z
					if can_skip_deep && !in_vent && z <= skip_z_rock do continue
					fc = 1
				} else {
					gsea[c] = false
					fc = max(cec[k_ref].face, 1)
					gweath[c] = cweath[k_ref]
					// A little roughness, so the finer streams have something to start from.
					gz[c] = max(z, 0.3) + 0.03*d*(hash01(ix, iy, s10) - 0.5)
				}
				px := (f64(x) + 0.5)*d64 - half
				s := shore_cached(&sh_nc, px, pz, true)
				soft := math.exp(0.8*(hash01(ix, iy, s6) - 0.5))
				weak := rock_weak(px, pz) if has_faults else f32(1)
				if no_cover do soft *= weak
				u := rock_base_cached(px, pz, LAND_CELL, &fold_nc, &cover_nc)
				gbase[c] = u.base
				ec_base := u.base
				if has_bodies {
					gbodies[c] = {u.cover, u.roof, u.body, weak, u.prov}
					if u.roof != NO_ROOF {
						intrinsics.atomic_or(&rbits[c >> 6], u64(1) << uint(c & 63))
						ec_base = 1e30
					}
				}
				up := uplift_at_cached(&w_nc, &l_nc, px, pz, s)
				guplift[c] = up
				gec[c] = {soft = soft, uplift = up, base = ec_base, nlen = d, face = fc}
			}
		}
	})
	grid_steps_init(g, flat_coarse, can_skip_deep && n >= 320, skip_z_steps, vx0, vy0, vx1, vy1)
	grid_spans_alloc(g)
	grid_update_spans(g)
	// Reuse precomputed rock law tables across refine() without rebuilding or double-freeing.
	g.erode_law, g.creep_law = coarse.erode_law, coarse.creep_law
	coarse.erode_law, coarse.creep_law = nil, nil
	grid_free(coarse)
	return g
}
