package main

import "core:math"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"

// The world the player is standing in: rings of chunks around the camera, one ring per
// level of detail. A chunk at level L has cells of 2^L metres, so each ring reaches twice
// as far as the one inside it with the same number of chunks. Chunks are built on worker
// threads from the generator and the player's edits; the frame thread only uploads them.
// The rings reach about 256 m at the nearest level and 524 km at the farthest, where the round
// world has taken distant continental peaks under the horizon (drawn, shaders.metal).

LEVELS    :: 12  // cells of 1 m to 2,048 m (524 km reach)
RADIUS    :: 8   // chunks kept on each side of the camera, per level
// Keep the last detailed ring wholly inside the keeper's one-tile margin.
// Coarser rings always read the continent, never a patchwork of cached tiles.
FAR_LEVEL :: 3
DETAIL_CHUNK :: CHUNK << (FAR_LEVEL - 1)
#assert(DETAIL_CHUNK == 128 && (RADIUS + 2)*DETAIL_CHUNK < TILE_CORE)

Key :: struct { level, x, z: i32 }

Edit :: struct { x, y, z: i32, mat: Mat }

Chunk :: struct {
	key:                Key,
	ready:              bool,          // has a mesh, possibly empty
	building, dirty:    bool,
	child_mask:         u8,            // quarters not covered by a ready finer chunk (1 for level 0)
	ready_idx:          int,           // index in World.ready_list / cull_list, or -1
	l0_idx:             int,           // index in World.l0_list (level 0 only), or -1
	quad_span:          Page_Span,     // pages in Gpu.terrain_arena
	ranges:             [4][6][2]u32,  // first quad and count for each part and facing slot (by_face_out, mesh.odin)
	nonempty:           [4]u8,         // level 0: per-part bitmask of non-empty facing slots
	part_first:         [4]u32,        // level 0: first quad offset of each part (relative to chunk base)
	part_count:         [4]u32,        // level 0: total quad count of each part
	face_first:         [6]u32,        // level 1..8: first quad offset of each facing slot (slot-major)
	face_count:         [6]u32,        // level 1..8: total quad count across quarters in each slot
	face_qmask:         [6]u8,         // level 1..8: 4-bit mask of non-empty quarters in each slot
	leaf_first:         u32,           // contiguous start of outer + inner leaves (parts 1 & 2, level 0)
	leaf_count:         u32,           // total leaf quads (parts 1 & 2, level 0)
	y_base, y_lo, y_hi: i32,           // mesh origin and vertical extent, metres
	blocks:             []Mat,         // level 0 only: the block volume, for collision and edits
	h:                  i32,           // layers in blocks
	under:              []Under,       // level 0 only: what lies under each column, for the rock below the layers kept (under_rock)
	island:             ^Formed,       // level 0 only: cached island owning this chunk's centre (or nil for open sea)
	calm:               bool,          // level 0 only: its water is calm open sea, drawn on a coarser grid
	plants:             []Quad,        // level 0 only: the ground plants (plants.odin), all of them
	plant_span:         Page_Span,     // pages in Gpu.plant_arena for undrowned plants
	plant_count:        u32,
	plant_y_lo:         i32,           // lowest plant world Y in metres (for cut-plane skip)
	drowned:            int,
	cap_quads:          [dynamic]Quad, // level 0 only: reusable cut-cap quads at (cap_level, cap_bare, cap_built)
	cap_level:          i32,           // cut level last built for this chunk (min(i32) = unbuilt)
	cap_bare:           bool,
	cap_ver, cap_built: int,           // incremented whenever blocks change, so caps rebuild incrementally
}

// Compact cache-line-packed culling metadata kept in lockstep with World.ready_list (32 bytes).
Cull_Entry :: struct {
	wx, wz:     i32,   // world origin in metres
	size:       i32,   // chunk width in metres (CHUNK << level)
	y_lo, y_hi: i32,   // vertical bounds in metres
	quad_base:  u32,   // base quad index in Gpu.terrain_arena
	quad_count: u32,   // number of arena pages (>0 means has geometry)
	level:      u8,
	child_mask: u8,
	_pad:       u16,
}

Shadow_Dirty_Box :: struct {
	cx, cy, cz: f64,   // centre of changed chunk in world metres
	half_xz:    f64,   // half-extent in X and Z (and generous diagonal radius)
	half_y:     f64,
	level:      u8,
	mask_only:  bool,  // true when only child_mask changed (ignored by cascade where level == min_level)
}

Job :: struct { key: Key, edits: []Edit, urgent: bool, flood: f32, swash: bool }

Built_Water :: struct {
	floor, hold:      [CHUNK*CHUNK]f32,
	sea, still, roof: [CHUNK*CHUNK]bool,
	init_vel:         [CHUNK*CHUNK][2]f32,
	q_caps:           [CHUNK*CHUNK]f32,
}

Built :: struct {
	mainland: bool,
	key:                Key,
	quads, plants:      []Quad,
	ranges:             [4][6][2]u32,
	y_base, y_lo, y_hi: i32,
	plant_y_lo:         i32,
	blocks:             []Mat,
	h:                  i32,
	under:              []Under,
	water_buf:          ^Built_Water,  // single allocation backing floor/hold/sea/still/roof
	floor, hold:        []f32,         // level 0 only, per column: top of the ground, and the land's water level
	sea, still, roof:   []bool,        // the sea; a lake or pond, whose water is all there is of it; under a roof
	init_vel:           [][2]f32,      // level 0 only: steady-state river velocity computed on worker (zero-surge panning)
	q_caps:             []f32,         // level 0 only: unit discharge caps from river_steady_velocity
	extra_spans:        []Extra_Span,  // level 0 only: pre-scanned subterranean spans for roofed/cave/bridge chunks
	has_spans:          bool,
	pre_static:         ^Water_Static_Tile, // level 0 only: pre-built off-thread for O(1) water_load
	pre_dyn:            ^Water_Dyn_Tile,    // level 0 only: pre-built off-thread if has_wet
	pre_gpu:            ^Water_Gpu_Scratch, // level 0 only: pre-packed SIMD GPU tile off-thread
	pre_has_wet:        bool,
	pre_calm:           bool,
}

World :: struct {
	tile_generation: u64,
	waiting: bool,
	flood: f32, // fraction of seasonal rise on the selected day
	chunks:       map[Key]^Chunk,
	ready_list:   [dynamic]^Chunk,          // dense list of ready chunks (for fast render iteration)
	cull_list:    [dynamic]Cull_Entry,      // 32-byte cache-packed mirror of ready_list
	l0_list:      [dynamic]^Chunk,          // dense list of ready level-0 chunks (for caps/water/plants)
	shadow_dirty: [dynamic]Shadow_Dirty_Box, // world boxes changed since last shadow check
	volume_hi:    i32,                      // upper bound on y_hi across loaded level-0 chunks
	all_formed:   bool,                     // true once every island in `formed` is ready
	edits:      map[Key][dynamic]Edit,   // by level-0 chunk
	dirty:   [dynamic]Key,
	center:  [LEVELS][2]i32,          // chunk under the camera at each level
	finest:  i32,                     // the finest level any ground is near enough to need
	sited:   [3]f64,                  // where the camera was when that was last worked out
	started:        bool,
	initial_loaded: bool,             // true once the initial ring burst has drained, enabling smooth streaming caps
	islands:        int,              // islands formed when the rings were last filled: a chunk over one not yet formed waits for it
	behind:  bool,                    // the rings moved while a worker held the queue: they are filled next frame
	backlog: int,                     // work queued, building or waiting for upload, when last counted
	meshes:  int,                     // every mesh arrival, replacement or removal, at every level (sun shadows)
	volume:  int,                     // counts every change to the block volume: a chunk of it come or gone, a block set
	water:   Water,

	// The frame thread only tries this lock: a worker holds it for moments, but a worker that other
	// programs' threads hold off the processor while it has it must not hold up a frame. What finds
	// it held waits for the next frame.
	mutex:   sync.Mutex,              // guards everything below
	wake:    sync.Cond,
	pending: [dynamic]Job,
	done:    [dynamic]Built,
	focus:        [LEVELS][2]i32,
	active:       int,                     // jobs being built right now
	idle_workers: int,                     // workers currently sleeping on w.wake
	quit:         bool,
	threads: [dynamic]^thread.Thread,
}

world_init :: proc(w: ^World) {
	w.volume_hi = min(i32)
	// Keep chunk streaming at low priority and leave headroom for the frame and water threads
	// so background chunk building never preempts frame submission on 4-8 core CPUs.
	cores := max(os.get_processor_core_count(), 2)
	n_water := clamp((cores + 1)/3, 1, 4)
	n_workers := max(2, min(cores - 1 - n_water, cores*5/8))
	for _ in 0..<n_workers {
		append(&w.threads, thread.create_and_start_with_poly_data(w, worker, priority = .Low))
	}
}

world_destroy :: proc(w: ^World) {
	sync.lock(&w.mutex)
	w.quit = true
	sync.unlock(&w.mutex)
	sync.cond_broadcast(&w.wake)
	for t in w.threads do thread.join(t)
}

// ---- building, on worker threads ----------------------------------------------------------

worker :: proc(w: ^World) {
	thread_set_background(10)
	bind(home)   // so a chunk at the open sea has an island to ask, which answers nothing there
	cols := new(Columns)
	defer free(cols)
	for {
		sync.lock(&w.mutex)
		for len(w.pending) == 0 && !w.quit {
			w.idle_workers += 1
			sync.cond_wait(&w.wake, &w.mutex)
			w.idle_workers -= 1
		}
		if w.quit {
			sync.unlock(&w.mutex)
			return
		}
		// Pending jobs are kept sorted descending by cost, with urgent edits at the back,
		// so popping the nearest job is O(1) under the lock.
		job := pop(&w.pending)
		w.active += 1
		sync.unlock(&w.mutex)

		built := build(job, cols)

		sync.lock(&w.mutex)
		append(&w.done, built)
		w.active -= 1
		sync.unlock(&w.mutex)
	}
}

build :: proc(job: Job, c: ^Columns) -> (b: Built) {
	defer delete(job.edits)
	b.key = job.key
	if open_sea(job.key) do return   // no faces to make
	c^ = {}
	defer free_all(context.temp_allocator)

	s := i32(1) << u32(job.key.level)
	cell := f64(s)
	pad := f64(32) if job.key.level == 0 else f64(TREE_REACH)
	lo_x, lo_z := f64(job.key.x*CHUNK - 1)*cell - pad, f64(job.key.z*CHUNK - 1)*cell - pad
	hi_x, hi_z := f64(job.key.x*CHUNK - 1 + P)*cell + pad, f64(job.key.z*CHUNK - 1 + P)*cell + pad
	box := regions_acquire_box(lo_x, lo_z, hi_x, hi_z, job.key.level < FAR_LEVEL)
	defer regions_release_box(&box)
	defer if home != nil do bind(home)   // never leave thread-local pointers on a released tile slot

	gen_columns(job.key.level, job.key.x, job.key.z, c, job.flood, &box)

	quads := make([dynamic]Quad, 0, 4096, context.temp_allocator)
	plants: [dynamic]Quad
	parts: [4][2]u32
	if job.key.level == 0 {
		b.blocks, b.y_base, b.h = build_volume(job.key, c, job.edits, &box)
		b.under = make([]Under, P*P)
		copy(b.under, c.under[:])
		outer, inner := mesh_volume(b.blocks, b.h, c, &quads, &plants, {job.key.x*CHUNK - region.origin.x, b.y_base, job.key.z*CHUNK - region.origin.y}, &box)
		all := u32(len(quads))
		parts[0], parts[1], parts[2] = {0, all - outer - inner}, {all - outer - inner, outer}, {all - inner, inner}   // at this level: the solid faces, the crowns' outer faces, the faces within them
		b.y_lo, b.y_hi = b.y_base, b.y_base + b.h
		// What the water needs to know about each column (single backing allocation).
		wb := new(Built_Water)
		b.water_buf = wb
		b.floor, b.hold, b.sea, b.still, b.roof = wb.floor[:], wb.hold[:], wb.sea[:], wb.still[:], wb.roof[:]
		b.init_vel, b.q_caps = wb.init_vel[:], wb.q_caps[:]
		spans := make([dynamic]Extra_Span, 0, 0)
		wx0, wz0 := job.key.x*CHUNK, job.key.z*CHUNK
		was_island := here
		defer bind(was_island)
		has_island := bind_at(f64(wx0 + CHUNK/2), f64(wz0 + CHUNK/2))
		has_edits := len(job.edits) > 0
		for z in 0..<i32(CHUNK) {
			for x in 0..<i32(CHUNK) {
				i, k := z*CHUNK + x, (z + 1)*P + x + 1
				b.floor[i], b.roof[i] = column_floor(b.blocks, b.h, b.y_base, x, z, c.stage[k])
				b.sea[i] = f32(c.top[k]) < SEA_SURFACE || (c.hollow[k][1] > c.hollow[k][0] && f32(c.hollow[k][0]) < SEA_SURFACE)   // judged on the land as generated, so digging inland does not make sea; it reaches under a roof
				// The land supplies water only to columns it made wet. A dry bank beside the
				// river stays dry when it is dug, until something lets the water in.
				b.hold[i] = SEA_SURFACE if b.sea[i] else c.stage[k] if c.stage[k] > 0 else c.water[k] if f32(c.top[k]) < c.water[k] else NO_WATER
				b.still[i] = c.still[k] && !b.sea[i] && c.stage[k] <= 0 && b.hold[i] != NO_WATER
				b.y_hi = max(b.y_hi, i32(math.ceil(b.hold[i])))   // so the chunk is drawn, and its water, wherever its water is in view

				// Steady-state river velocity computed off-thread for zero-surge 120 m/s panning.
				d0 := max(b.hold[i] - b.floor[i], 0)
				if d0 > 0 && !b.sea[i] && !b.still[i] && has_island && rivers != nil && len(rivers.segments) > 0 {
					rx := f32(wx0 + x - region.origin.x) + 0.5
					rz := f32(wz0 + z - region.origin.y) + 0.5
					if vel, qu, ok := river_steady_velocity(rx, rz, d0, job.flood); ok {
						b.init_vel[i] = vel
						b.q_caps[i] = qu
					}
				}
				// Scan subterranean multi-layer air spans for roofed/cave/bridge/edited columns off-thread.
				if b.h > 2 && (b.roof[i] || c.hollow[k][1] > c.hollow[k][0] || has_edits) {
					wt_y := f32(NO_WATER)
					if has_island && land != nil && len(land.table) > 0 {
						rx := f64(wx0 + x - region.origin.x) + 0.5
						rz := f64(wz0 + z - region.origin.y) + 0.5
						if tbl := land_at(land.table, land.n, rx, rz); tbl < 500 {
							wt_y = land_at(land.z[0], land.n, rx, rz) - tbl
						}
					}
					water_scan_column_extra_spans(b.blocks, b.h, b.y_base, x, z, b.floor[i], wt_y, &spans)
				}
			}
		}
		b.extra_spans = spans[:]
		b.has_spans = true
		// Pre-build Water_Static_Tile, Water_Dyn_Tile & SIMD GPU tile off-thread so frame-thread
		// water_load is an O(1) pointer attach with zero 1024-cell loops or spring scans.
		water_build_chunk_tiles(&b, has_island, job.flood, job.swash)
		b.plant_y_lo = max(i32)
		for pq in plants do b.plant_y_lo = min(b.plant_y_lo, b.y_base + i32(pq.y))
	} else {
		if cf := regions_lookup(&box, f64((job.key.x*CHUNK + CHUNK/2)*s), f64((job.key.z*CHUNK + CHUNK/2)*s)); cf != nil {
			bind(cf)
			b.mainland = cf.region.on_continent
		} else if home != nil do bind(home)
		skirt := column_skirt(s)
		b.y_base = c.lo - skirt - 1
		mesh_columns(c, s, b.y_base, &quads, &parts)
		b.y_lo, b.y_hi = b.y_base, c.hi
	}
	b.quads, b.ranges = by_face_out(quads[:], parts, job.key.level > 0)
	b.plants = plants[:]
	return
}

// The block volume for a nearest-level chunk: the generated world, then the player's edits.
build_volume :: proc(key: Key, c: ^Columns, edits: []Edit, box: ^Region_Box = nil) -> (blocks: []Mat, y_base, h: i32) {
	lo, hi := max(i32), min(i32)
	for e in edits {
		lo = min(lo, e.y)
		hi = max(hi, e.y + 1)
	}
	blocks, y_base, h = gen_volume(key.x, key.z, c, lo, hi, box)
	ox, oz := key.x*CHUNK - 1, key.z*CHUNK - 1
	for e in edits {
		blocks[int(e.x - ox) + int(e.z - oz)*P + int(e.y - y_base)*P*P] = e.mat
	}
	return
}

// ---- streaming, on the frame thread ---------------------------------------------------------

in_ring :: proc(w: ^World, key: Key, radius: i32) -> bool {
	c := w.center[key.level]
	return abs(key.x - c.x) <= radius && abs(key.z - c.y) <= radius
}

// Coarse height lookup directly from the formed land mip pyramid for clearance checks.
clearance_height :: proc(wx, wz: f64, mip: int) -> f32 {
	f := island_at(wx, wz)
	if f == nil || !is_formed(f) do return SEA_BED
	m := f.land.n >> uint(mip)
	d := f.region.size/f64(m)
	ix := clamp(int((wx - f64(f.region.origin.x) + f.region.size/2)/d), 0, m - 1)
	iz := clamp(int((wz - f64(f.region.origin.y) + f.region.size/2)/d), 0, m - 1)
	return f.land.z[mip][iz*m + ix]
}

// How far it is from a point to the nearest ground or sea, crowns and all: the land tried at eighty-one
// points round it at each of eight spacings (out to 32 km), the wider ones allowed more relief between points.
clearance :: proc(p: [3]f64) -> (clear: f64) {
	clear = max(f64)
	max_l := 8 if p.y >= 2000 else 5
	// Acquire overlapping regions/tiles once for the 4 km near box instead of locking 405 times per check.
	box := regions_acquire_box(p.x - 4096, p.z - 4096, p.x + 4096, p.z + 4096)
	was := here
	defer {
		bind(was)
		regions_release_box(&box)
	}
	last_f: ^Formed
	for l in 0..<max_l {
		step := f64(i32(CHUNK*2) << u32(l))
		for j in -4..=4 do for i in -4..=4 {
			// The previous grid has already measured the central 5×5,
			// with a smaller margin. At 8 km spacing rechecking the
			// point below the eye would invent 2 km of extra relief.
			if l > 0 && abs(i) <= 2 && abs(j) <= 2 do continue
			d := [2]f64{f64(i), f64(j)}*step
			wx, wz := p.x + d.x, p.z + d.y
			h: f32
			if l < 5 {
				f := regions_lookup(&box, wx, wz)
				if f != nil {
					if f != last_f { bind(f); last_f = f }
					h = height_at(wx - f64(region.origin.x), wz - f64(region.origin.y), step)
				} else if continent_world.ready {
					h = far_ground(wx, wz, step)
				} else {
					h = SEA_BED
				}
			} else {
				h = height_in_world(wx, wz, step)
				last_f = nil
			}
			top := f64(max(h, SEA_SURFACE)) + 30 + step/4
			clear = min(clear, math.sqrt(d.x*d.x + d.y*d.y + math.pow(max(p.y - top, 0), 2)))
		}
	}
	return
}

// Sort pending jobs descending by cost (nearest and urgent edits at the back for O(1) pop).
pending_sort :: proc(w: ^World) {
	if len(w.pending) <= 1 do return
	// Store focus in a thread-local for the comparator.
	@(thread_local) sort_focus: [LEVELS][2]i32
	sort_focus = w.focus
	cost_of :: proc(job: Job) -> i32 {
		if job.urgent do return -1
		f := sort_focus[job.key.level]
		return max(abs(job.key.x - f.x), abs(job.key.z - f.y))*LEVELS - job.key.level
	}
	slice.sort_by(w.pending[:], proc(a, b: Job) -> bool { return cost_of(a) > cost_of(b) })
}

chunk_cull_entry :: #force_inline proc(c: ^Chunk) -> Cull_Entry {
	s := i32(1) << u32(c.key.level)
	size := CHUNK*s
	return {
		wx = c.key.x*size, wz = c.key.z*size, size = size,
		y_lo = c.y_lo, y_hi = c.y_hi,
		quad_base = c.quad_span.start*QUAD_PAGE,
		quad_count = c.quad_span.count,
		level = u8(c.key.level),
		child_mask = c.child_mask,
	}
}

shadow_mark_chunk :: #force_inline proc(w: ^World, c: ^Chunk, mask_only := false) {
	s := i32(1) << u32(c.key.level)
	size := f64(CHUNK*s)
	half := size*0.5
	cy := 0.5*f64(c.y_lo + c.y_hi)
	hy := 0.5*f64(c.y_hi - c.y_lo)
	append(&w.shadow_dirty, Shadow_Dirty_Box{
		cx = f64(c.key.x)*size + half, cy = cy, cz = f64(c.key.z)*size + half,
		half_xz = half, half_y = max(hy, 1),
		level = u8(c.key.level), mask_only = mask_only,
	})
}

// Keep a parent's child_mask synchronized when a finer chunk becomes ready or is evicted.
parent_mask_update :: proc(w: ^World, key: Key, covered: bool) {
	if key.level >= LEVELS - 1 do return
	if parent := w.chunks[Key{key.level + 1, key.x >> 1, key.z >> 1}] or_else nil; parent != nil {
		bit := u8(1) << uint((key.x & 1) | ((key.z & 1) << 1))
		if covered do parent.child_mask &~= bit
		else do parent.child_mask |= bit
		if parent.ready_idx >= 0 {
			w.cull_list[parent.ready_idx].child_mask = parent.child_mask
			shadow_mark_chunk(w, parent, true)
		}
	}
}

ready_list_remove :: proc(w: ^World, c: ^Chunk) {
	idx := c.ready_idx
	if idx >= 0 {
		last := len(w.ready_list) - 1
		if idx != last {
			moved := w.ready_list[last]
			w.ready_list[idx] = moved
			w.cull_list[idx] = w.cull_list[last]
			moved.ready_idx = idx
		}
		pop(&w.ready_list)
		pop(&w.cull_list)
		c.ready_idx = -1
	}
	if l0 := c.l0_idx; l0 >= 0 {
		last := len(w.l0_list) - 1
		if l0 != last {
			moved := w.l0_list[last]
			w.l0_list[l0] = moved
			moved.l0_idx = l0
		}
		pop(&w.l0_list)
		c.l0_idx = -1
	}
}

// Enqueue initial rings around `cam` before GPU initialization so worker threads build the start
// view in parallel with Vulkan/Metal device and pipeline creation.
world_enqueue_initial :: proc(w: ^World, cam: [3]f64) {
	w.sited = cam
	clear := clearance(cam)
	finest := w.finest
	for finest < LEVELS - 2 && clear > f64(i32(RADIUS*CHUNK) << u32(finest))*1.2 do finest += 1
	for finest > 0 && clear < f64(i32(RADIUS*CHUNK) << u32(finest - 1)) do finest -= 1
	w.finest = finest
	for l in 0..<LEVELS {
		size := f64(i32(CHUNK) << u32(l))
		w.center[l] = {i32(math.floor(cam.x/size)), i32(math.floor(cam.z/size))}
	}
	islands := 0
	for &f in formed do islands += int(is_formed(&f))
	w.islands = islands
	w.all_formed = islands == len(formed)
	w.started = true

	new_jobs := make([dynamic]Job, context.temp_allocator)
	for l in w.finest..<i32(LEVELS) {
		for dz in -i32(RADIUS)..=RADIUS {
			for dx in -i32(RADIUS)..=RADIUS {
				key := Key{l, w.center[l].x + dx, w.center[l].y + dz}

				if key in w.chunks do continue
				if (!w.all_formed || key.level < FAR_LEVEL) && waits(key) {
					w.waiting = true
					continue
				}
				c := new(Chunk)
				c.key = key
				c.building = true
				c.ready_idx = -1
				c.l0_idx = -1
				c.cap_level = min(i32)
				c.child_mask = 1 if l == 0 else 0xF
				if l == 0 do c.island = island_at(f64(key.x*CHUNK + CHUNK/2), f64(key.z*CHUNK + CHUNK/2))
				w.chunks[key] = c
				append(&new_jobs, Job{key = key, flood = w.flood, swash = w.water.coastal_swash_enabled, edits = edits_near(w, key)})
			}
		}
	}
	sync.lock(&w.mutex)
	w.focus = w.center
	append(&w.pending, ..new_jobs[:])
	pending_sort(w)
	sync.unlock(&w.mutex)
	sync.cond_broadcast(&w.wake)
}

world_update :: proc(w: ^World, g: ^Gpu, cam: [3]f64) {
	global_moved := !w.started || w.behind
	moved := global_moved
	level_moved: [LEVELS]bool
	// A level's ring reaches RADIUS chunks from the camera, and beyond that the next level is fine
	// enough. From high in the air no ground is that near, so the level is not built or drawn at all;
	// it comes back a fifth of its reach sooner than it went, so hovering at the height costs nothing.
	if !w.started || abs(cam.x - w.sited.x) + abs(cam.y - w.sited.y) + abs(cam.z - w.sited.z) > 8 {
		w.sited = cam
		clear := clearance(cam)
		finest := w.finest
		for finest < LEVELS - 2 && clear > f64(i32(RADIUS*CHUNK) << u32(finest))*1.2 do finest += 1
		for finest > 0 && clear < f64(i32(RADIUS*CHUNK) << u32(finest - 1)) do finest -= 1
		if finest != w.finest {
			global_moved = true
			moved = true
		}
		w.finest = finest
	}
	for l in 0..<LEVELS {
		size := f64(i32(CHUNK) << u32(l))
		c := [2]i32{i32(math.floor(cam.x/size)), i32(math.floor(cam.z/size))}
		if c != w.center[l] {
			level_moved[l] = true
			moved = true
		}
		w.center[l] = c
	}
	islands := w.islands
	if !w.all_formed {
		islands = 0
		for &f in formed do islands += int(is_formed(&f))
		if islands == len(formed) do w.all_formed = true
	}
	if islands != w.islands {
		global_moved = true
		moved = true
	}
	w.islands = islands

	// While the local simulation catches up the parent remains visible,
	// with its own river. Only missing children need to be queued on arrival.
	if w.finest < FAR_LEVEL {
		tiles_update(cam.x, cam.z)
		generation := sync.atomic_load_explicit(&tile_pool.ready_gen, .Acquire)
		if generation != w.tile_generation do moved, global_moved = true, true
		w.tile_generation = generation
	}

	if moved {
		w.started = true
		// Chunks get one chunk of slack before they are dropped, so pacing back and forth
		// across a boundary costs nothing.
		gone := make([dynamic]Key, context.temp_allocator)
		for key in w.chunks do if !in_ring(w, key, RADIUS + 1) || key.level < w.finest do append(&gone, key)
		vol_evicted := false
		for key in gone {
			if key.level == FAR_LEVEL - 1 do water_detail(&w.water, key, false)
			c := w.chunks[key]
			if c.ready {
				if c.quad_span.count > 0 || len(c.cap_quads) > 0 do shadow_mark_chunk(w, c)
				ready_list_remove(w, c)
				parent_mask_update(w, key, false)
			}
			arena_free(&g.terrain_arena, c.quad_span)
			if key.level == 0 {
				water_unload(&w.water, c)
				arena_free(&g.plant_arena, c.plant_span)
				delete(c.cap_quads)
			}
			delete(c.plants)
			delete(c.blocks)
			delete(c.under)
			if key.level == 0 {
				w.volume += 1
				if c.y_hi >= w.volume_hi do vol_evicted = true
			}
			free(c)
			delete_key(&w.chunks, key)
			w.meshes += 1
		}
		if vol_evicted {
			hi := min(i32)
			for c in w.l0_list do hi = max(hi, c.y_hi)
			w.volume_hi = hi
		}

		// Prepare new jobs outside the mutex so workers are never stalled during map lookups.
		// Only scan levels whose centre changed (or all levels on finest/island/startup changes).
		if global_moved do w.waiting = false
		new_jobs := make([dynamic]Job, context.temp_allocator)
		for l in w.finest..<i32(LEVELS) {
			if !global_moved && !level_moved[l] do continue
			for dz in -i32(RADIUS)..=RADIUS {
				for dx in -i32(RADIUS)..=RADIUS {
					key := Key{l, w.center[l].x + dx, w.center[l].y + dz}

					if key in w.chunks do continue
					if (!w.all_formed || key.level < FAR_LEVEL) && waits(key) {
						w.waiting = true
						continue
					}
					c := new(Chunk)
					c.key = key
					c.building = true
					c.ready_idx = -1
					c.l0_idx = -1
					c.cap_level = min(i32)
					if l == 0 {
						c.child_mask = 1
						c.island = island_at(f64(key.x*CHUNK + CHUNK/2), f64(key.z*CHUNK + CHUNK/2))
					} else {
						mask: u8
						for q in 0..<4 {
							child := w.chunks[Key{l - 1, key.x*2 + i32(q & 1), key.z*2 + i32(q >> 1)}] or_else nil
							if child == nil || !child.ready do mask |= 1 << uint(q)
						}
						c.child_mask = mask
					}
					w.chunks[key] = c
					append(&new_jobs, Job{key = key, flood = w.flood, swash = w.water.coastal_swash_enabled, edits = edits_near(w, key)})
				}
			}
		}

		// The queue: what has left the rings leaves it, and what has come into them joins it.
		if w.behind = !sync.try_lock(&w.mutex); !w.behind {
			w.focus = w.center
			for i := len(w.pending) - 1; i >= 0; i -= 1 {
				if !in_ring(w, w.pending[i].key, RADIUS + 1) || w.pending[i].key.level < w.finest {
					delete(w.pending[i].edits)
					unordered_remove(&w.pending, i)
				}
			}
			append(&w.pending, ..new_jobs[:])
			pending_sort(w)
			wake_n := min(len(new_jobs), w.idle_workers)
			sync.unlock(&w.mutex)
			if wake_n == 1 do sync.cond_signal(&w.wake)
			else if wake_n > 1 do sync.cond_broadcast(&w.wake)
		} else {
			// Roll back chunks we couldn't enqueue yet; they will be picked up next frame.
			for job in new_jobs {
				delete(job.edits)
				if c, ok := w.chunks[job.key]; ok {
					free(c)
					delete_key(&w.chunks, job.key)
				}
			}
		}
	}

	// Rebuild chunks the player has changed.
	// The old mesh stays up until the new one lands.
	for i := len(w.dirty) - 1; i >= 0; i -= 1 {
		c := w.chunks[w.dirty[i]] or_else nil
		if c != nil && c.building do continue
		if c != nil {
			if !sync.try_lock(&w.mutex) do continue
			c.building, c.dirty = true, false
			append(&w.pending, Job{key = c.key, flood = w.flood, swash = w.water.coastal_swash_enabled, edits = edits_near(w, c.key), urgent = true})
			sync.unlock(&w.mutex)
			sync.cond_signal(&w.wake)
		}
		unordered_remove(&w.dirty, i)
	}

	// Take finished chunks, a bounded amount per frame so a burst cannot cost a frame.
	// During initial loading drain quickly (3 MB/frame); during steady play cap both bytes and
	// chunk count so 120 Hz frames never stall on a burst of uploads + frees + water loads.
	budget := (768 << 10) if w.initial_loaded else (3 << 20)
	max_chunks := 6 if w.initial_loaded else max(int)
	batch := make([dynamic]Built, context.temp_allocator)
	bytes := 0
	if !sync.try_lock(&w.mutex) do return
	taken := 0
	for taken < len(w.done) && taken < max_chunks && bytes < budget {
		b := w.done[taken]
		taken += 1
		append(&batch, b)
		bytes += (len(b.quads) + len(b.plants))*size_of(Quad)
	}
	if taken > 0 do remove_range(&w.done, 0, taken)
	if !w.initial_loaded && w.started && len(w.pending) == 0 && w.active == 0 && len(w.done) == 0 {
		w.initial_loaded = true
	}
	sync.unlock(&w.mutex)
	if len(batch) == 0 do return

	// Coalesce all terrain and plant arena uploads across the batch into contiguous page runs,
	// avoiding per-chunk Vulkan transfer pipeline barriers during loading and fast flight.
	n_batch := len(batch)
	dst_chunks := make([]^Chunk, n_batch, context.temp_allocator)
	t_items := make([]Arena_Item, n_batch, context.temp_allocator)
	p_items := make([]Arena_Item, n_batch, context.temp_allocator)
	for &b, bi in batch {
		c := w.chunks[b.key] or_else nil
		dst_chunks[bi] = c
		if c == nil do continue
		arena_free(&g.terrain_arena, c.quad_span)
		if b.key.level == 0 do arena_free(&g.plant_arena, c.plant_span)
		s := i32(1) << u32(b.key.level)
		if len(b.quads) > 0 {
			t_items[bi] = {data = raw_data(b.quads), elem_count = u32(len(b.quads)), origin = {b.key.x*CHUNK*s, b.y_base, b.key.z*CHUNK*s, s}}
		}
		if b.key.level == 0 && len(b.plants) > 0 {
			p_items[bi] = {data = raw_data(b.plants), elem_count = u32(len(b.plants)), origin = {b.key.x*CHUNK, b.y_base, b.key.z*CHUNK, 1}}
		}
	}
	arena_upload_batch(&g.terrain_arena, g.dev, &g.uploads, t_items)
	arena_upload_batch(&g.plant_arena, g.dev, &g.uploads, p_items)

	for &b, bi in batch {
		c := dst_chunks[bi]
		defer {
			free(b.water_buf)
			delete(b.extra_spans)
			delete(b.quads)
		}
		if c == nil {   // left the ring while it was being built
			if b.pre_static != nil do free(b.pre_static)
			if b.pre_dyn != nil do free(b.pre_dyn)
			if b.pre_gpu != nil do free(b.pre_gpu)
			delete(b.blocks)
			delete(b.under)
			delete(b.plants)
			continue
		}
		delete(c.blocks)
		delete(c.under)
		if b.key.level == FAR_LEVEL - 1 do water_detail(&w.water, b.key, b.mainland)
		c.under = b.under
		if b.key.level == 0 {
			w.volume += 1
			c.cap_ver += 1
			if c.island == nil do c.island = island_at(f64(b.key.x*CHUNK + CHUNK/2), f64(b.key.z*CHUNK + CHUNK/2))
		}
		c.quad_span = t_items[bi].span
		c.ranges, c.y_base, c.y_lo, c.y_hi = b.ranges, b.y_base, b.y_lo, b.y_hi
		if b.key.level == 0 {
			for p in 0..<4 {
				mask: u8
				cnt: u32
				for slot in 0..<6 {
					if n := c.ranges[p][slot][1]; n > 0 {
						mask |= u8(1) << u8(slot)
						cnt += n
					}
				}
				c.nonempty[p] = mask
				c.part_first[p] = c.ranges[p][0][0]
				c.part_count[p] = cnt
			}
			c.leaf_first = c.quad_span.start*QUAD_PAGE + c.part_first[1]
			c.leaf_count = c.part_count[1] + c.part_count[2]
		} else {
			for slot in 0..<6 {
				qmask: u8
				cnt: u32
				for q in 0..<4 {
					if n := c.ranges[q][slot][1]; n > 0 {
						qmask |= u8(1) << u8(q)
						cnt += n
					}
				}
				c.face_first[slot] = c.ranges[0][slot][0]
				c.face_count[slot] = cnt
				c.face_qmask[slot] = qmask
			}
			c.leaf_first, c.leaf_count = 0, 0
		}
		c.blocks, c.h = b.blocks, b.h
		was_ready := c.ready
		c.ready, c.building = true, false
		if !was_ready {
			c.ready_idx = len(w.ready_list)
			append(&w.ready_list, c)
			append(&w.cull_list, chunk_cull_entry(c))
			if b.key.level == 0 {
				c.l0_idx = len(w.l0_list)
				append(&w.l0_list, c)
			}
			parent_mask_update(w, b.key, true)
		} else {
			w.cull_list[c.ready_idx] = chunk_cull_entry(c)
		}
		if c.quad_span.count > 0 || b.key.level == 0 do shadow_mark_chunk(w, c)
		if b.key.level == 0 {
			w.volume_hi = max(w.volume_hi, c.y_hi)
			// All its plants, as the generator left them clear of its water. If the simulated water
			// has risen over any, the next rebuild of its surface takes them out (plants_drowned).
			water_load(&w.water, c, &b)
			delete(c.plants)
			c.plants, c.plant_span, c.plant_count, c.plant_y_lo, c.drowned = b.plants, p_items[bi].span, u32(len(b.plants)), b.plant_y_lo, 0
		}
		w.meshes += 1
	}
}

// Whether a chunk, with its border and the trees reaching into it, lies over an island not yet
// formed, or (at fine levels `< FAR_LEVEL`) an active-ring continental tile still forming.
waits :: proc(key: Key) -> bool {
	s := f64(i32(CHUNK) << u32(key.level))
	lo, hi := [2]f64{f64(key.x), f64(key.z)}*s - s/CHUNK - TREE_REACH, [2]f64{f64(key.x + 1), f64(key.z + 1)}*s + s/CHUNK + TREE_REACH
	for &f in formed {
		o, h := [2]f64{f64(f.island.origin.x), f64(f.island.origin.y)}, f.island.size/2
		if !is_formed(&f) && lo.x < o.x + h && hi.x > o.x - h && lo.y < o.y + h && hi.y > o.y - h do return true
	}
	if key.level < FAR_LEVEL && tiles_waiting_box(lo.x, lo.y, hi.x, hi.y) do return true
	return false
}

// Work still queued, building or waiting for upload; at least one while a worker holds the queue.
world_backlog :: proc(w: ^World) -> int {
	if !sync.try_lock(&w.mutex) do return max(w.backlog, 1)
	w.backlog = len(w.pending) + w.active + len(w.done) + int(w.waiting || w.behind)
	sync.unlock(&w.mutex)
	return w.backlog
}

// ---- blocks ---------------------------------------------------------------------------------

// The block at a world position. `known` is false where the near volume is not loaded yet.
world_block :: proc(w: ^World, x, y, z: i32) -> (m: Mat, known: bool) {
	c := w.chunks[Key{0, x >> CHUNK_SHIFT, z >> CHUNK_SHIFT}] or_else nil
	if c == nil || !c.ready do return .Stone, false
	ly := y - c.y_base
	if ly < 0 do return .Stone, true
	if ly >= c.h do return .Air, true
	lx, lz := x & (CHUNK - 1), z & (CHUNK - 1)
	return c.blocks[int(lx + 1) + int(lz + 1)*P + int(ly)*P*P], true
}

// The rock a column of a nearest-level chunk holds at a height under the layers it keeps, where all
// is solid: what gen_volume would have put there. The chunk's island must be bound; the open sea,
// where there is none, is sand to the bottom.
under_rock :: #force_inline proc(c: ^Chunk, k: int, y: i32, sea: bool) -> Mat #no_bounds_check {
	return .Sand if sea else block_rock(f32(y) + 0.5, c.under[k], 0)
}

// Change one block. The edit is remembered for as long as the program runs.
world_set :: proc(w: ^World, x, y, z: i32, m: Mat) {
	key := Key{0, x >> CHUNK_SHIFT, z >> CHUNK_SHIFT}
	if key not_in w.edits do w.edits[key] = make([dynamic]Edit)
	list := &w.edits[key]
	replaced := false
	for &e in list {
		if e.x == x && e.y == y && e.z == z {
			e.mat = m
			replaced = true
		}
	}
	if !replaced do append(list, Edit{x, y, z, m})

	// Collision should not wait for the rebuild.
	if c := w.chunks[key] or_else nil; c != nil && c.ready {
		if ly := y - c.y_base; ly >= 0 && ly < c.h {
			c.blocks[int(x & (CHUNK - 1) + 1) + int(z & (CHUNK - 1) + 1)*P + int(ly)*P*P] = m
			w.volume += 1
			c.cap_ver += 1
			shadow_mark_chunk(w, c)
			water_refloor(&w.water, x, z)
		}
	}
	// This chunk, and any neighbour whose border includes the block.
	for dz in i32(-1)..=1 {
		for dx in i32(-1)..=1 {
			k := Key{0, (x + dx) >> CHUNK_SHIFT, (z + dz) >> CHUNK_SHIFT}
			if c := w.chunks[k] or_else nil; c != nil && !c.dirty {
				c.dirty = true
				append(&w.dirty, k)
			}
		}
	}
}

// The edits that fall inside a level-0 chunk or its border. The caller owns the copy.
edits_near :: proc(w: ^World, key: Key) -> []Edit {
	if key.level != 0 || len(w.edits) == 0 do return nil
	out: [dynamic]Edit
	x0, z0 := key.x*CHUNK - 1, key.z*CHUNK - 1
	for dz in i32(-1)..=1 {
		for dx in i32(-1)..=1 {
			list := w.edits[Key{0, key.x + dx, key.z + dz}] or_else nil
			for e in list {
				if e.x >= x0 && e.x < x0 + P && e.z >= z0 && e.z < z0 + P do append(&out, e)
			}
		}
	}
	return out[:]
}
