package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:simd"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// The world's history: plates moving over a whole planet the size of the Earth for 250 million
// years, which makes its continents, island arcs, hotspot chains and shelves. The known world,
// 1,000 km across, is a window on it, chosen at the end where a continent's margin meets the sea
// over a sinking slab or a hotspot; each island in it is read from what happened at its place.
// The planet is the Earth's size so that the history can be measured against the real Earth's
// (docs/foundations/plates.md, docs/interesting-world/notes/real-plates.md).
//
// The sphere is cut into the six faces of a cube, GLOBE_N cells along each edge, about 39 km a
// cell. Each plate turns rigidly about a pole through the planet's middle. Each step every cell
// asks which plates' crust has moved onto it: none is a gap, filled with new ocean floor, the
// ridge; two is a convergence, where the older, denser ocean sinks under the younger or under a
// continent, or two floating crusts collide and stack. A plate's turning comes from the forces on
// its edges: slabs sinking pull it, ridges push it, collisions and the continental keels under it
// hold it. Where a slab sinks, the plate over it grows an arc of volcanoes; hotspots fixed in
// the mantle build volcanoes on whatever plate passes over them. The ground stands where its crust
// floats, and the sea lies wherever a fixed volume of water fills the hollows up to.

GLOBE_N     :: 256
GLOBE_CELLS :: 6*GLOBE_N*GLOBE_N
GLOBE_B     :: 4                                // cells along a block's edge, for finding the plates that can reach a cell
GLOBE_BN    :: GLOBE_N/GLOBE_B
PLANET      :: 6371.0                           // km
CELL_KM     :: f32(PLANET*3.5449077/(2.4494897*GLOBE_N))   // km, a cell's side on average
MAX_PLATES  :: 128
DT          :: f32(2)                           // Myr a step
SPAN        :: f32(250)                         // Myr of recorded history, ending today
SPIN_UP     :: f32(100)                         // Myr run before it, while the first continent holds together, so the ocean floor has ages
FRAME_EVERY :: 10                               // Myr between frames
WATER       :: 1.335e9                          // km³ of sea, the Earth's (Charette & Smith 2010)
BUOYANT     :: f32(18)                          // km: crust this thick floats and is not subducted
FLOATS      :: f32(31)                          // km: continental crust this thick stands at the datum
WINDOW      :: 1000.0                           // km: the known world's side

// What makes a plate split, as rows. A row's host is the plate's size, how much of it is
// continent and how long since it last split, and for an arc the length and age of the slab under
// its trench, for a margin the age of the ocean beside its continent. Once the host holds, the
// plate splits with the row's chance a Myr; the halves start moving apart at `open`.
Split_Line :: enum u8 {
	Across,   // a wandering line through the plate's continent: a rift that becomes an ocean
	Arc,      // along the back of its volcanic arc: the arc and what lies before it move off toward the trench
	Margin,   // along the edge of its continent: the old ocean beside it begins to sink under it
	Founder,  // round its oldest ocean floor, which begins to sink under the younger
}
Split :: struct {
	name:   string,
	line:   Split_Line,
	area:   f32,      // km², at least
	cont:   [2]f32,   // the continent's share of the plate, within this range
	slab:   f32,      // km of trench over sinking ocean, at least (an arc)
	old:    f32,      // Myr: the sinking slab's age (an arc), or the ocean beside the continent (a margin), at least
	rest:   f32,      // Myr since the plate last split or formed
	chance: f32,      // a Myr
	open:   f32,      // mm/yr
	lasting: f32,     // Myr a regional history's small plate moves off the one it split from, slowing to a stop
}
SPLITS := [?]Split{
	{name = "a continent rifts", line = .Across, area = 2e7, cont = {0.3, 1}, rest = 40, chance = 1.0/45, open = 30},
	{name = "an arc rifts off the plate behind it", line = .Arc, area = 4e6, cont = {0, 1}, slab = 1500, old = 50, rest = 30, chance = 1.0/80, open = 25},
	{name = "old ocean starts to sink under its continent", line = .Margin, area = 1.5e7, cont = {0.1, 0.75}, old = 100, rest = 40, chance = 1.0/80, open = 40},
	{name = "old ocean floor founders under the younger", line = .Founder, area = 3e7, cont = {0, 0.1}, old = 110, rest = 40, chance = 1.0/30, open = 30},
}

// How a plate moves: force a km of sinking slab pulls with, a km of ridge pushes with, and a km of
// colliding edge resists with at 50 mm/yr of closing; the mantle drags on continent 1 + `KEEL` times
// as hard as on ocean floor; the turning follows the forces with a lag of `LAG` Myr.
SLAB, RIDGE, COLLIDE, KEEL, LAG, TOP_SPEED :: f32(32), f32(30), f32(500), f32(0.5), f32(8), f32(160)
// The plate over a trench is drawn toward it, as the sinking slab rolls back, with SUCTION a km.
SUCTION :: f32(15)
// Where two floating crusts collide, the one under is stacked onto the one over, all but a tenth
// of it; ocean floor that arcs and the sea's sediment have thickened past MATURE km is continent.
STACK, MATURE :: f32(0.9), f32(28)
// A rifting continent is thinned within STRETCH km of the rift, to under half at the rift itself.
// The rift wanders off a great circle by RIFT_WANDER of the planet's radius (about 380 km at most)
// over waves of RIFT_WAVE km.
STRETCH, RIFT_WANDER, RIFT_WAVE :: f32(300), f32(0.06), f32(2000)
// Two plates that collide along MERGE_LENGTH km, and along MERGE_SHARE or more of the boundary they
// share, for MERGE_AFTER Myr are sutured into one: the collision has stopped the boundary, not an arc
// or a scrap of continent come to a trench that goes on swallowing ocean along the rest of it.
MERGE_LENGTH, MERGE_SHARE, MERGE_AFTER :: f32(800), f32(0.5), f32(40)
// Two plates whose shared boundary has barely moved (under 4 mm/yr along 90% of 500 km or more) for STILL_AFTER Myr are one.
STILL_AFTER :: f32(20)

// Hotspots: how many, how much each builds a Myr over its vent, how far apart its volcanoes stand.
HOTSPOT_COUNT, HOTSPOT_BUILD, HOTSPOT_SPACING, HOTSPOT_TOP :: [2]int{30, 40}, [2]f32{2500, 6000}, f32(60), [2]f32{4000, 9000}
// Arcs: how far the volcanic front lies from the trench (Syracuse et al. 2010: 240 ± 62 km), how much
// crust the arc adds a Myr over its width, and how fast and how high a vent builds over the arc.
ARC_FRONT, ARC_HALF, ARC_GROWS, ARC_BUILD, ARC_TOP :: [2]f32{170, 260}, f32(45), f32(0.35), f32(1500), [2]f32{1500, 3500}
// Volcanoes wear down where they stand over the sea, by this share of their height every Myr;
// land wears so that its crust thins by its height over the sea in `WEAR` Myr.
VOLCANO_WEAR, WEAR :: f32(0.3), f32(70)
// Land wears only down toward LOWLAND m over the sea: a plain with no relief left wears very slowly.
LOWLAND :: f32(300)
// Continental crust thicker than its neighbour on the same plate by more than SLUMP km spreads into
// it under its own weight, FLOW of the excess a step: a collision raises a belt and a plateau
// hundreds of km across, not a wall one cell wide.
SLUMP, FLOW :: f32(5), f32(0.2)
// The first continent holds together until HOLD Myr before the history begins, so its plates are
// already moving when it does.
HOLD :: f32(20)

Crust :: struct {
	q:     quaternion128,   // the turning the crust has had since it formed, or since the history began: it was then at conj(q)·x
	thick: f32,             // km
	born:  f32,             // Myr ago, as a negative time
	lift:  f32,             // m the regional history's forearc high has raised it over where it floats
	plate: u8,
	cont:  bool,            // continental: it floats, and never sinks
	went:  u16,             // a regional history: km of slab gone down under its edge, where it rides over a trench
}

Plate :: struct {
	alive:       bool,
	serial:      int,               // its number through the history
	born, split: f32,               // when it formed, and last split
	spin:        [3]f32,            // rad/Myr about the planet's middle
	turn, back:  matrix[3, 3]f32,   // this step's turning, and its undoing
	quat:        quaternion128,
	area, cont:  f32,               // km², of it and of its continent
	centre:      [3]f32,            // its area's mean position, not normalised
	cont_centre: [3]f32,
	drag:        matrix[3, 3]f32,
	torque:      [3]f32,
	slab:        f32,               // km of trench where it overrides sinking ocean
	slab_age:    f32,               // the oldest ocean sinking under it, Myr
	old_margin:  f32,               // the oldest ocean of its own beside its continent, Myr
	parent:      int,               // serial of the plate it split from, or -1
	into:        int,               // the plate it joined, once it has
	from:        int,               // a regional history's small plate: the plate it split from,
	push:        [3]f32,            // the turning it moves off it by,
	until:       f32,               // until when, fading
}

Volcano :: struct {
	at:    [3]f32,
	plate: u8,
	arc:   bool,     // over a sinking slab; otherwise over a hotspot
	spot:  i16,
	born:  f32,      // Myr, as a negative time
	last:  f32,      // when it last erupted
	built: f32,      // m it stands over the ground it was built on, less what has worn away
	most:  f32,      // m it may build
	top:   f32,      // m its top stands over the sea
	gone:  bool,     // sunk with its slab
	cell:  i32,      // cached cell_of(at) for this step
}

Hotspot :: struct {
	at:          [3]f32,
	build:       f32,   // m a Myr
	from, until: f32,
	last:        int,   // its newest volcano, or -1
	most:        f32,
}

Plate_Event :: struct {
	t:     f32,
	what:  string,
	a, b:  int,      // serials
	at:    [3]f32,
}

// Where a place stands on its plate, as ordered rows: the first whose range holds names it.
// The fields are km to the nearest boundary of a kind, measured on the same plate, and the
// crust's kind; the same names step 17's world fields use.
Globe_Field :: enum u8 { Slab, Front, Ridge, Smash, Slip, Spot, Margin, Height }
Plate_Setting :: struct {
	name:   string,
	field:  Globe_Field,
	lo, hi: f32,
	crust:  i8,    // 1 continental only, -1 oceanic only, 0 either
}
PLATE_SETTINGS := [?]Plate_Setting{
	{"trench", .Slab, 0, 120, 0},
	{"forearc", .Front, -1e6, -ARC_HALF, 0},
	{"volcanic arc", .Front, -ARC_HALF, ARC_HALF, 0},
	{"back-arc", .Front, ARC_HALF, 400, 0},
	{"collision belt", .Smash, 0, 350, 0},
	{"rift", .Ridge, 0, 200, 1},
	{"spreading ridge", .Ridge, 0, 120, -1},
	{"hotspot", .Spot, 0, 300, 0},
	{"transform fault", .Slip, 0, 80, 0},
	{"passive margin", .Margin, 0, 250, 1},
	{"continental interior", .Height, -1e6, 1e6, 1},
	{"ocean basin", .Height, -1e6, 1e6, -1},
}

SPREAD_SHIFT :: 19
SPREAD_FROM_MASK :: u32((1 << SPREAD_SHIFT) - 1)   // 524,287 >= GLOBE_CELLS (393,216)

Spread_Val :: struct {
	dist: f32,
	tag:  u32,   // (stamp << SPREAD_SHIFT) | u32(from)
}

Globe :: struct {
	patch:        bool,           // a regional history's square of the planet, not the whole sphere (regional_init)
	dt:           f32,            // Myr a step
	cell_km:      f32,            // km, a cell's side
	n_cells:      int,
	centre:       [][3]f32,
	cx, cy, cz:   []f32,          // SoA unit-sphere coordinates for 4-wide SIMD advection
	cell_xyza:    []simd.f32x4,   // aligned {x, y, z, area} per cell for fast SIMD spread & measure
	area:         []f32,          // km²
	nbr:          [][8]i32,       // east, west, north, south in the face's frame, then the diagonals
	block:        []i32,
	near:         [][9]i32,       // the blocks around each block
	block_cx:     []simd.f32x4,   // precomputed 4-corner unit vectors per planet block
	block_cy:     []simd.f32x4,
	block_cz:     []simd.f32x4,
	// SoA crust storage (hot passes touch only the arrays they need):
	plate:        []u8,
	cont:         []bool,
	thick:        []f32,
	born:         []f32,
	// Planet uses a per-plate-owned quaternion palette (2B/cell instead of 16B/cell); regional stores direct q.
	q_id:         []u16,
	next_q_id:    []u16,
	q_table:      [dynamic]quaternion128,
	q_owner:      [dynamic]u8,
	q:            []quaternion128,
	next_plate:   []u8,
	next_cont:    []bool,
	next_thick:   []f32,
	next_born:    []f32,
	next_q:       []quaternion128,
	lift:         []f32,          // regional only
	next_lift:    []f32,          // regional only
	went:         []u16,          // regional only
	next_went:    []u16,          // regional only
	crust:        []Crust,        // lazily populated AoS mirror for plates_report.odin
	next:         []Crust,
	h:            []f32,          // m over the datum, the level the sea would have with today's Earth's water and hypsometry
	sank:         []u8,           // the plate whose crust sank under a cell this step, or 255
	src:          []i32,          // the cell whose crust moved onto a cell this step, or -1 for new ocean floor
	before:       []f32,          // each cell's height over the sea before the last step, which tells how fast it rises (known_read)
	setback:      []f32,          // km from a trench at this cell back to its volcanic front (arc_front)
	bound:        []u8,           // 0, or the boundary a cell lies on: 1 converging, 2 spreading, 3 sliding
	collide:      []bool,
	df:           [Globe_Field][]Spread_Val,
	exp_gen:      [Globe_Field]u16,
	slab_blk:     []u8,           // 1 byte per 64 cells: 1 if any cell in block has active .Slab
	spot_blk:     []u8,           // 1 byte per 64 cells: 1 if any cell in block has active .Spot
	sea_bits:     []u64,          // 1 bit per cell: 1 if cell receives coastal cliff deposit
	active_stamp: []u32,
	active_gen:   u32,
	fresh:        []u8,           // the pass in which a gap cell was filled, 0 for none
	worn:         []f32,          // km of crust worn off a cell this step
	flow:         []f32,          // km of crust flowing into a cell this step
	masks:        [][2]u64,
	block_reach:  [][2]u64,       // precomputed per-block OR of masks over near[b]
	reach:        [2]u64,         // a regional history: the plates that can reach any of its cells this step
	window_cells: [dynamic]i32,   // a regional history: planet cells near the window, precomputed once
	incoming:     []f32,          // a regional history: at a trench, the age of the slab going down under it
	rose:         []f32,          // a regional history: m a Myr the crust in each cell rose over the step, rock not surface
	plates:       [MAX_PLATES]Plate,
	turn_mat:     [MAX_PLATES]matrix[3, 3]f32,
	back_mat:     [MAX_PLATES]matrix[3, 3]f32,
	back_splat:   [MAX_PLATES][9]simd.f32x4,
	plate_quat:   [MAX_PLATES]quaternion128,
	measure_dirty: u32,           // non-zero if plate_merge or crust maturation ran since last measure_reduce
	alive_plates: [MAX_PLATES]u8,
	plate_slot:   [MAX_PLATES]u8,
	n_alive:      int,
	pair_active:  [2]u64,         // plates that are alive or have non-zero polarity/smashed/stilled
	polarity:     [MAX_PLATES][MAX_PLATES]i8,   // for i < j, 1 where i overrides j, -1 where j overrides i, 0 not yet met
	tally:        [MAX_PLATES][MAX_PLATES]f32,   // this step's evidence for it, and Myr since they last converged
	apart:        [MAX_PLATES][MAX_PLATES]f32,
	contact:      [MAX_PLATES][MAX_PLATES]f32,   // km two plates collide along this step
	border, quiet: [MAX_PLATES][MAX_PLATES]f32,   // km they share, and km of it barely moving
	stilled:      [MAX_PLATES][MAX_PLATES]f32,   // Myr their shared boundary has barely moved
	smashed:      [MAX_PLATES][MAX_PLATES]f32,   // Myr they have collided along at least 400 km
	volcanoes:    [dynamic]Volcano,
	hotspots:     [dynamic]Hotspot,
	events:       [dynamic]Plate_Event,
	sea:          f32,            // m over the datum
	t:            f32,
	serials:      int,
	splits, merges: int,
	window:       [3]f32,         // the known world's middle
	east, north:  [3]f32,
}

// A place followed through the history, for --plates-why: from when its crust formed, where it is.
// It runs the history twice: first keeping, for every step, the cell each cell's crust came from
// (`recording`), from which the cells the crust now at the place lay in are walked back
// (`trace_path`, one a step, -1 before it formed); then following it along them (`tracing`).
recording, tracing: bool
trace_steps: [dynamic][]i32
trace_path: []i32
followed: [3]f32
trace_from: f32

planet:   Globe   // the whole planet
regional: Globe   // the regional history of the known world and the sea round it (regional_history)
globe := &planet  // the one a step works on

q_of :: #force_inline proc(g: ^Globe, c: int) -> quaternion128 {
	return g.q[c] if g.patch else g.q_table[g.q_id[c]]
}

// Populate the AoS mirror `g.crust` for plates_report.odin when requested.
crust_sync :: proc(g: ^Globe) {
	if len(g.crust) != g.n_cells {
		delete(g.crust)
		g.crust = make([]Crust, g.n_cells)
	}
	if g.patch {
		for c in 0..<g.n_cells {
			g.crust[c] = {q = g.q[c], thick = g.thick[c], born = g.born[c], lift = g.lift[c], plate = g.plate[c], cont = g.cont[c], went = g.went[c]}
		}
	} else {
		for c in 0..<g.n_cells {
			g.crust[c] = {q = g.q_table[g.q_id[c]], thick = g.thick[c], born = g.born[c], plate = g.plate[c], cont = g.cont[c]}
		}
	}
}

@(private="file")
Plate_Fix :: struct { c: i32, new_plate: u8 }

// A crew of threads for the passes over every cell: always CREW logical partitions (so reductions
// are added in exact 0..<CREW order and the history is bit-for-bit identical on any machine),
// scheduled dynamically onto min(cores, CREW) physical threads without heavy OS barriers.
CREW :: 10
DYN_PARTS :: 32
SEA_PARTS :: 16
SEA_BINS :: 1200
OCEAN_CACHE_N :: 2048
Account :: struct {
	area, cont, slab, slab_age, old_margin: [MAX_PLATES]f32,
	centre, cont_centre, torque:            [MAX_PLATES][3]f32,
	drag:                                   [MAX_PLATES][6]f32,   // symmetric 3x3: d00, d01, d02, d11, d12, d22
	tally, contact, border, quiet:          [dynamic]f32,         // dense [n_alive * n_alive] pair accumulators
	seeds:                                  [Globe_Field][dynamic]i32,
	fixes:                                  [dynamic]Plate_Fix,   // rare accreted or smoothed plate-change cells for q_id update
}
@(thread_local) crew_worker_id: int

crew: struct {
	job_ptr:           uintptr,
	n:                 int,
	parts:             int,
	workers:           int,
	epoch:             u32,   // even = live batch, odd = main updating batch descriptor
	state:             u64,   // (u64(epoch) << 32) | u64(next_part)
	done_count:        int,
	quit:              bool,
	sleeping:          int,
	mu:                sync.Mutex,
	cond:              sync.Cond,
	threads:           [CREW - 1]^thread.Thread,
	accounts:          [CREW]Account,
	worker_masks:      [CREW][][2]u64,
	worker_mask_dirty: [CREW]bool,
	spread_buckets:    [CREW][64][dynamic]i32,
	spread_visited:    [CREW][dynamic]i32,
	spread_vents:      [CREW][dynamic]i32,
	// Dynamic-partition scratch buffers (DYN_PARTS > CREW eliminates the 10-on-8 tail on non-f32-reduction passes).
	dyn_gaps:          [DYN_PARTS][dynamic]i32,
	dyn_sank:          [DYN_PARTS][dynamic]i32,
	dyn_fixes:         [DYN_PARTS][dynamic]Plate_Fix,
	dyn_vents:         [DYN_PARTS][dynamic]i32,
	dyn_live_arc:      [DYN_PARTS][dynamic]i32,
	dyn_cliffs:        [DYN_PARTS][dynamic]i32,
	dyn_best_score:    [DYN_PARTS]f32,
	dyn_best_cell:     [DYN_PARTS]int,
	sea_bins:          [SEA_PARTS][SEA_BINS]f64,
	ocean_cache_key:   [CREW][OCEAN_CACHE_N]u32,
	ocean_cache_val:   [CREW][OCEAN_CACHE_N]f32,
}

@(private="file")
crew_work_epoch :: proc(e: u32, job: proc(id, lo, hi: int), n, parts: int) {
	// Always use the thread-safe heap allocator inside parallel jobs (odin test's Tracking_Allocator is not thread-safe).
	context.allocator = runtime.heap_allocator()
	for {
		s := sync.atomic_load_explicit(&crew.state, .Acquire)
		if u32(s >> 32) != e do break
		id := int(u32(s))
		if id >= parts do break
		if _, ok := sync.atomic_compare_exchange_weak_explicit(&crew.state, s, (u64(e) << 32) | u64(id + 1), .Acquire, .Relaxed); !ok do continue
		job(id, n*id/parts, n*(id + 1)/parts)
		sync.atomic_add_explicit(&crew.done_count, 1, .Release)
	}
}

@(private="file")
crew_worker_proc :: proc(wid: int) {
	crew_worker_id = wid
	seen := u32(0)
	for {
		spins := 0
		e: u32
		for {
			e = sync.atomic_load_explicit(&crew.epoch, .Acquire)
			if e != seen && (e & 1) == 0 do break
			if sync.atomic_load_explicit(&crew.quit, .Acquire) do return
			if spins < 300 {
				sync.cpu_relax()
				spins += 1
			} else {
				sync.mutex_lock(&crew.mu)
				sync.atomic_add_explicit(&crew.sleeping, 1, .Seq_Cst)
				cur := sync.atomic_load_explicit(&crew.epoch, .Seq_Cst)
				if (cur == seen || (cur & 1) != 0) && !sync.atomic_load_explicit(&crew.quit, .Seq_Cst) {
					sync.cond_wait(&crew.cond, &crew.mu)
				}
				sync.atomic_sub_explicit(&crew.sleeping, 1, .Relaxed)
				sync.mutex_unlock(&crew.mu)
				spins = 0
			}
		}
		if sync.atomic_load_explicit(&crew.quit, .Acquire) do return
		job_ptr := sync.atomic_load_explicit(&crew.job_ptr, .Relaxed)
		n       := sync.atomic_load_explicit(&crew.n, .Relaxed)
		parts   := sync.atomic_load_explicit(&crew.parts, .Relaxed)
		sync.atomic_thread_fence(.Seq_Cst)
		if sync.atomic_load_explicit(&crew.epoch, .Relaxed) != e do continue
		crew_work_epoch(e, transmute(proc(id, lo, hi: int))job_ptr, n, parts)
		seen = e
	}
}

crew_init :: proc() {
	crew_worker_id = 0
	crew.workers = clamp(os.get_processor_core_count(), 1, CREW)
	crew.epoch = 0
	crew.state = 0
	crew.done_count = 0
	crew.quit = false
	crew.sleeping = 0
	crew.worker_mask_dirty = {}
	heap := runtime.heap_allocator()
	for w in 0..<crew.workers {
		crew.worker_masks[w] = make([][2]u64, 6*GLOBE_BN*GLOBE_BN, heap)
		for &b in crew.spread_buckets[w] do b.allocator = heap
		crew.spread_visited[w].allocator = heap
		crew.spread_vents[w].allocator = heap
		slice.fill(crew.ocean_cache_key[w][:], 0xFFFFFFFF)
	}
	for p in 0..<DYN_PARTS {
		crew.dyn_gaps[p].allocator = heap
		crew.dyn_sank[p].allocator = heap
		crew.dyn_fixes[p].allocator = heap
		crew.dyn_vents[p].allocator = heap
		crew.dyn_live_arc[p].allocator = heap
		crew.dyn_cliffs[p].allocator = heap
	}
	for &a in crew.accounts {
		for f in Globe_Field do a.seeds[f].allocator = heap
		a.fixes.allocator = heap
		a.tally.allocator = heap
		a.contact.allocator = heap
		a.border.allocator = heap
		a.quiet.allocator = heap
	}
	for i in 1..<crew.workers {
		crew.threads[i - 1] = thread.create_and_start_with_poly_data(i, crew_worker_proc)
	}
}

crew_end :: proc() {
	sync.atomic_store_explicit(&crew.quit, true, .Seq_Cst)
	e := sync.atomic_load_explicit(&crew.epoch, .Relaxed)
	sync.atomic_store_explicit(&crew.epoch, e + 2, .Seq_Cst)
	sync.mutex_lock(&crew.mu)
	sync.cond_broadcast(&crew.cond)
	sync.mutex_unlock(&crew.mu)
	for i in 1..<crew.workers {
		thread.destroy(crew.threads[i - 1])
		crew.threads[i - 1] = nil
	}
	heap := runtime.heap_allocator()
	for w in 0..<CREW {
		delete(crew.worker_masks[w], heap)
		crew.worker_masks[w] = nil
		for &b in crew.spread_buckets[w] { delete(b); b = nil }
		delete(crew.spread_visited[w]); crew.spread_visited[w] = nil
		delete(crew.spread_vents[w]); crew.spread_vents[w] = nil
	}
	for &a in crew.accounts {
		for f in Globe_Field do delete(a.seeds[f])
		delete(a.fixes)
		delete(a.tally)
		delete(a.contact)
		delete(a.border)
		delete(a.quiet)
		a = {}
	}
	for p in 0..<DYN_PARTS {
		delete(crew.dyn_gaps[p]); crew.dyn_gaps[p] = nil
		delete(crew.dyn_sank[p]); crew.dyn_sank[p] = nil
		delete(crew.dyn_fixes[p]); crew.dyn_fixes[p] = nil
		delete(crew.dyn_vents[p]); crew.dyn_vents[p] = nil
		delete(crew.dyn_live_arc[p]); crew.dyn_live_arc[p] = nil
		delete(crew.dyn_cliffs[p]); crew.dyn_cliffs[p] = nil
	}
	delete(spread_tasks); spread_tasks = nil
	crew.workers = 0
}

crew_run_parts :: proc(parts, n: int, job: proc(id, lo, hi: int)) {
	if crew.workers <= 1 || parts <= 1 {
		for id in 0..<parts do job(id, n*id/parts, n*(id + 1)/parts)
		return
	}
	e := sync.atomic_load_explicit(&crew.epoch, .Relaxed)
	sync.atomic_store_explicit(&crew.epoch, e + 1, .Seq_Cst)
	sync.atomic_store_explicit(&crew.job_ptr, transmute(uintptr)job, .Relaxed)
	sync.atomic_store_explicit(&crew.n, n, .Relaxed)
	sync.atomic_store_explicit(&crew.parts, parts, .Relaxed)
	next_e := e + 2
	sync.atomic_store_explicit(&crew.state, u64(next_e) << 32, .Relaxed)
	sync.atomic_store_explicit(&crew.done_count, 0, .Relaxed)
	sync.atomic_store_explicit(&crew.epoch, next_e, .Seq_Cst)
	if sync.atomic_load_explicit(&crew.sleeping, .Seq_Cst) > 0 {
		sync.mutex_lock(&crew.mu)
		sync.cond_broadcast(&crew.cond)
		sync.mutex_unlock(&crew.mu)
	}
	crew_work_epoch(next_e, job, n, parts)
	spins := 0
	for sync.atomic_load_explicit(&crew.done_count, .Acquire) < parts {
		if spins < 400 {
			sync.cpu_relax()
			spins += 1
		} else {
			thread.yield()
			spins = 0
		}
	}
}

crew_run :: proc(n: int, job: proc(id, lo, hi: int)) {
	crew_run_parts(CREW, n, job)
}

crew_run_dyn :: proc(n: int, job: proc(id, lo, hi: int)) {
	crew_run_parts(DYN_PARTS, n, job)
}

IDENTITY :: matrix[3, 3]f32{1, 0, 0, 0, 1, 0, 0, 0, 1}

// The cube-sphere: a point's cell, and each cell's middle. Coordinates along a face are stretched
// so cells near its corners are about as large as at its middle.
WARP :: f32(0.273)
warp :: #force_inline proc(u: f32) -> f32 { return u*(1 + WARP*(1 - abs(u))) }
unwarp :: proc(g: f32) -> f32 {
	a := abs(g)
	u := ((1 + WARP) - math.sqrt((1 + WARP)*(1 + WARP) - 4*WARP*a))/(2*WARP)
	return u if g >= 0 else -u
}
face_point :: proc(f: int, u, v: f32) -> [3]f32 {
	p: [3]f32
	d := f/2
	p[d] = 1 if f%2 == 0 else -1
	p[(d + 1)%3], p[(d + 2)%3] = u, v
	return linalg.normalize(p)
}
// The cell a point lies in, and its place in the face's grid, in cells.
globe_at :: #force_inline proc(p: [3]f32) -> (cell: int, gi, gj: f32) {
	ax, ay, az := abs(p.x), abs(p.y), abs(p.z)
	f: int
	u, v: f32
	if ax >= ay && ax >= az {
		f = 0 if p.x > 0 else 1
		u, v = p.y/ax, p.z/ax
	} else if ay >= az {
		f = 2 if p.y > 0 else 3
		u, v = p.z/ay, p.x/ay
	} else {
		f = 4 if p.z > 0 else 5
		u, v = p.x/az, p.y/az
	}
	gi = (warp(u) + 1)*0.5*GLOBE_N
	gj = (warp(v) + 1)*0.5*GLOBE_N
	i, j := clamp(int(gi), 0, GLOBE_N - 1), clamp(int(gj), 0, GLOBE_N - 1)
	return (f*GLOBE_N + j)*GLOBE_N + i, gi, gj
}
// Direct block index on the cube-sphere without loading g.block[].
cube_block :: #force_inline proc(p: [3]f32) -> int {
	ax, ay, az := abs(p.x), abs(p.y), abs(p.z)
	f: int
	u, v: f32
	if ax >= ay && ax >= az {
		f = 0 if p.x > 0 else 1
		u, v = p.y/ax, p.z/ax
	} else if ay >= az {
		f = 2 if p.y > 0 else 3
		u, v = p.z/ay, p.x/ay
	} else {
		f = 4 if p.z > 0 else 5
		u, v = p.x/az, p.y/az
	}
	gi := (warp(u) + 1)*0.5*GLOBE_N
	gj := (warp(v) + 1)*0.5*GLOBE_N
	i, j := clamp(int(gi), 0, GLOBE_N - 1), clamp(int(gj), 0, GLOBE_N - 1)
	return (f*GLOBE_BN + (j >> 2))*GLOBE_BN + (i >> 2)
}
cell_of :: #force_inline proc(p: [3]f32) -> int { return patch_cell(p) if globe.patch else cube_cell(p) }
cube_cell :: #force_inline proc(p: [3]f32) -> int { c, _, _ := globe_at(p); return c }

simd_abs4 :: #force_inline proc(x: simd.f32x4) -> simd.f32x4 {
	return transmute(simd.f32x4)(transmute(simd.u32x4)x & simd.u32x4(0x7FFFFFFF))
}

@(private="file")
cube_cell_4_slow :: #force_no_inline proc(px, py, pz: simd.f32x4) -> simd.i32x4 {
	pxa, pya, pza := simd.to_array(px), simd.to_array(py), simd.to_array(pz)
	return simd.i32x4{
		i32(cube_cell({pxa[0], pya[0], pza[0]})),
		i32(cube_cell({pxa[1], pya[1], pza[1]})),
		i32(cube_cell({pxa[2], pya[2], pza[2]})),
		i32(cube_cell({pxa[3], pya[3], pza[3]})),
	}
}

// 4-wide SIMD rotation + cube_cell using pre-splatted rotation matrix columns (100% bit-identical to cube_cell(m * centre[c])).
cube_cell_4_splat :: #force_inline proc(
	m00, m01, m02, m10, m11, m12, m20, m21, m22: simd.f32x4,
	vx, vy, vz: simd.f32x4,
) -> simd.i32x4 {
	ALL4  :: bit_set[0..=3]{0, 1, 2, 3}
	NONE4 :: bit_set[0..=3]{}
	px := (m00*vx + m01*vy) + m02*vz
	py := (m10*vx + m11*vy) + m12*vz
	pz := (m20*vx + m21*vy) + m22*vz
	ax, ay, az := simd_abs4(px), simd_abs4(py), simd_abs4(pz)
	x_dom := simd.extract_msbs(simd.lanes_ge(ax, ay) & simd.lanes_ge(ax, az))
	y_dom := simd.extract_msbs(simd.lanes_ge(ay, az))
	nu, nv, den: simd.f32x4
	f := -1
	if x_dom == ALL4 {
		pos := simd.extract_msbs(simd.lanes_gt(px, simd.f32x4(0)))
		if pos == ALL4 { f = 0 } else if pos == NONE4 { f = 1 }
		nu, nv, den = py, pz, ax
	} else if x_dom == NONE4 && y_dom == ALL4 {
		pos := simd.extract_msbs(simd.lanes_gt(py, simd.f32x4(0)))
		if pos == ALL4 { f = 2 } else if pos == NONE4 { f = 3 }
		nu, nv, den = pz, px, ay
	} else if x_dom == NONE4 && y_dom == NONE4 {
		pos := simd.extract_msbs(simd.lanes_gt(pz, simd.f32x4(0)))
		if pos == ALL4 { f = 4 } else if pos == NONE4 { f = 5 }
		nu, nv, den = px, py, az
	}
	if f >= 0 {
		u, v := nu/den, nv/den
		one := simd.f32x4(1)
		w_c := simd.f32x4(WARP)
		half_n := simd.f32x4(0.5*GLOBE_N)
		wu := u*(one + w_c*(one - simd_abs4(u)))
		wv := v*(one + w_c*(one - simd_abs4(v)))
		gi := (wu + one)*half_n
		gj := (wv + one)*half_n
		zero_i := simd.i32x4(0)
		max_i := simd.i32x4(GLOBE_N - 1)
		ii := simd.clamp(simd.i32x4(gi), zero_i, max_i)
		jj := simd.clamp(simd.i32x4(gj), zero_i, max_i)
		return simd.i32x4(f*GLOBE_N*GLOBE_N) + simd.shl(jj, simd.u32x4(8)) + ii
	}
	return cube_cell_4_slow(px, py, pz)
}

// 4-wide SIMD rotation + cube_block for 4 points on planet (100% bit-identical to cube_block(m * p)).
cube_block_4 :: #force_inline proc(m: matrix[3, 3]f32, vx, vy, vz: simd.f32x4) -> [4]int {
	ALL4  :: bit_set[0..=3]{0, 1, 2, 3}
	NONE4 :: bit_set[0..=3]{}
	px := (simd.f32x4(m[0, 0])*vx + simd.f32x4(m[0, 1])*vy) + simd.f32x4(m[0, 2])*vz
	py := (simd.f32x4(m[1, 0])*vx + simd.f32x4(m[1, 1])*vy) + simd.f32x4(m[1, 2])*vz
	pz := (simd.f32x4(m[2, 0])*vx + simd.f32x4(m[2, 1])*vy) + simd.f32x4(m[2, 2])*vz
	ax, ay, az := simd_abs4(px), simd_abs4(py), simd_abs4(pz)
	x_dom := simd.extract_msbs(simd.lanes_ge(ax, ay) & simd.lanes_ge(ax, az))
	y_dom := simd.extract_msbs(simd.lanes_ge(ay, az))
	nu, nv, den: simd.f32x4
	f := -1
	if x_dom == ALL4 {
		pos := simd.extract_msbs(simd.lanes_gt(px, simd.f32x4(0)))
		if pos == ALL4 { f = 0 } else if pos == NONE4 { f = 1 }
		nu, nv, den = py, pz, ax
	} else if x_dom == NONE4 && y_dom == ALL4 {
		pos := simd.extract_msbs(simd.lanes_gt(py, simd.f32x4(0)))
		if pos == ALL4 { f = 2 } else if pos == NONE4 { f = 3 }
		nu, nv, den = pz, px, ay
	} else if x_dom == NONE4 && y_dom == NONE4 {
		pos := simd.extract_msbs(simd.lanes_gt(pz, simd.f32x4(0)))
		if pos == ALL4 { f = 4 } else if pos == NONE4 { f = 5 }
		nu, nv, den = px, py, az
	}
	if f >= 0 {
		u, v := nu/den, nv/den
		one := simd.f32x4(1)
		w_c := simd.f32x4(WARP)
		half_n := simd.f32x4(0.5*GLOBE_N)
		wu := u*(one + w_c*(one - simd_abs4(u)))
		wv := v*(one + w_c*(one - simd_abs4(v)))
		gi := (wu + one)*half_n
		gj := (wv + one)*half_n
		zero_i := simd.i32x4(0)
		max_i := simd.i32x4(GLOBE_N - 1)
		ii := simd.shr(simd.u32x4(simd.clamp(simd.i32x4(gi), zero_i, max_i)), simd.u32x4(2))
		jj := simd.shr(simd.u32x4(simd.clamp(simd.i32x4(gj), zero_i, max_i)), simd.u32x4(2))
		res := simd.to_array(simd.u32x4(f*GLOBE_BN*GLOBE_BN) + simd.shl(jj, simd.u32x4(6)) + ii)
		return {int(res[0]), int(res[1]), int(res[2]), int(res[3])}
	}
	pxa, pya, pza := simd.to_array(px), simd.to_array(py), simd.to_array(pz)
	return {
		cube_block({pxa[0], pya[0], pza[0]}),
		cube_block({pxa[1], pya[1], pza[1]}),
		cube_block({pxa[2], pya[2], pza[2]}),
		cube_block({pxa[3], pya[3], pza[3]}),
	}
}

@(private="file")
advect_collide_two :: #force_no_inline proc(g: ^Globe, sank_cells: ^[dynamic]i32, fixes: ^[dynamic]Plate_Fix, c, ka: int, up0: u8, kb: int, up1: u8, rec: bool) {
	#no_bounds_check {
	conts := raw_data(g.cont)
	thicks := raw_data(g.thick)
	borns := raw_data(g.born)
	q_ids := raw_data(g.q_id)
	bounds := raw_data(g.bound)
	won := Crust{thick = thicks[ka], born = borns[ka], plate = up0, cont = conts[ka]}
	won_qid := q_ids[ka]
	from := i32(ka)
	cr := Crust{thick = thicks[kb], born = borns[kb], plate = up1, cont = conts[kb]}
	cqid := q_ids[kb]
	ci := c & 255
	cj := (c >> 8) & 255
	closing := bounds[c] == 1
	if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
		closing ||= bounds[c + 1] == 1 || bounds[c - 1] == 1 || bounds[c + GLOBE_N] == 1 || bounds[c - GLOBE_N] == 1
	} else {
		for n in g.nbr[c][:4] do closing ||= bounds[n] == 1
	}
	stack := STACK if closing else 0
	accreted := false
	sank_p := u8(255)
	if overrides(cr, won) {
		if !floats(won) do sank_p = won.plate
		if accretes(cr, won) { cr.plate = won.plate; accreted = true } else { accreted = false }
		if floats(won) do cr.thick = min(cr.thick + stack*won.thick, 75)
		won, from, won_qid = cr, i32(kb), cqid
	} else {
		if !floats(cr) do sank_p = cr.plate
		if accretes(won, cr) { won.plate = cr.plate; accreted = true }
		if floats(cr) do won.thick = min(won.thick + stack*cr.thick, 75)
	}
	if sank_p != 255 { g.sank[c] = sank_p; append(sank_cells, i32(c)) }
	if rec do g.src[c] = from
	g.next_plate[c] = won.plate
	g.next_cont[c] = won.cont
	g.next_thick[c] = won.thick
	g.next_born[c] = won.born
	g.next_q_id[c] = won_qid
	if accreted do append(fixes, Plate_Fix{i32(c), won.plate})
	}
}

@(private="file")
advect_single_span :: #force_no_inline proc(g: ^Globe, gaps: ^[dynamic]i32, p, c_start, end: int) {
	#no_bounds_check {
	up := u8(p)
	up4 := u32(up)*0x01010101
	bs := &g.back_splat[p]
	cx_arr := raw_data(g.cx)
	cy_arr := raw_data(g.cy)
	cz_arr := raw_data(g.cz)
	plates := raw_data(g.plate)
	conts := raw_data(g.cont)
	thicks := raw_data(g.thick)
	borns := raw_data(g.born)
	q_ids := raw_data(g.q_id)
	nplates := raw_data(g.next_plate)
	nconts := raw_data(g.next_cont)
	nthicks := raw_data(g.next_thick)
	nborns := raw_data(g.next_born)
	nq_ids := raw_data(g.next_q_id)
	rec := recording
	ks: [32]i32
	c := c_start
	for c + 4 <= end {
		n := min(32, (end - c) &~ 3)
		project_tile_32(bs, cx_arr, cy_arr, cz_arr, c, n, &ks)
		for m := 0; m < n; m += 4 {
			cm := c + m
			k0, k1, k2, k3 := int(ks[m]), int(ks[m + 1]), int(ks[m + 2]), int(ks[m + 3])
			if plates[k0] == up && plates[k1] == up && plates[k2] == up && plates[k3] == up {
				(^u32)(&nplates[cm])^ = up4
				if k1 == k0 + 1 && k2 == k0 + 2 && k3 == k0 + 3 {
					(^u32)(&nconts[cm])^ = (^u32)(&conts[k0])^
					(^simd.f32x4)(&nthicks[cm])^ = (^simd.f32x4)(&thicks[k0])^
					(^simd.f32x4)(&nborns[cm])^ = (^simd.f32x4)(&borns[k0])^
					(^u64)(&nq_ids[cm])^ = (^u64)(&q_ids[k0])^
				} else {
					nconts[cm], nconts[cm + 1], nconts[cm + 2], nconts[cm + 3] = conts[k0], conts[k1], conts[k2], conts[k3]
					nthicks[cm], nthicks[cm + 1], nthicks[cm + 2], nthicks[cm + 3] = thicks[k0], thicks[k1], thicks[k2], thicks[k3]
					nborns[cm], nborns[cm + 1], nborns[cm + 2], nborns[cm + 3] = borns[k0], borns[k1], borns[k2], borns[k3]
					nq_ids[cm], nq_ids[cm + 1], nq_ids[cm + 2], nq_ids[cm + 3] = q_ids[k0], q_ids[k1], q_ids[k2], q_ids[k3]
				}
				if rec {
					srcs := raw_data(g.src)
					srcs[cm], srcs[cm + 1], srcs[cm + 2], srcs[cm + 3] = i32(k0), i32(k1), i32(k2), i32(k3)
				}
			} else {
				for q in 0..<4 {
					cq := cm + q
					kq := int(ks[m + q])
					if plates[kq] == up {
						nplates[cq] = up
						nconts[cq] = conts[kq]
						nthicks[cq] = thicks[kq]
						nborns[cq] = borns[kq]
						nq_ids[cq] = q_ids[kq]
						if rec do g.src[cq] = i32(kq)
					} else {
						nplates[cq] = 255
						nconts[cq] = false
						nthicks[cq] = 0
						nborns[cq] = 0
						nq_ids[cq] = 0
						if rec do g.src[cq] = -1
						g.fresh[cq] = 255
						append(gaps, i32(cq))
					}
				}
			}
		}
		c += n
	}
	if c < end {
		back := g.back_mat[p]
		for ; c < end; c += 1 {
			k := cube_cell(back*g.centre[c])
			if plates[k] == up {
				nplates[c] = up
				nconts[c] = conts[k]
				nthicks[c] = thicks[k]
				nborns[c] = borns[k]
				nq_ids[c] = q_ids[k]
				if rec do g.src[c] = i32(k)
			} else {
				nplates[c] = 255
				nconts[c] = false
				nthicks[c] = 0
				nborns[c] = 0
				nq_ids[c] = 0
				if rec do g.src[c] = -1
				g.fresh[c] = 255
				append(gaps, i32(c))
			}
		}
	}
	}
}

@(private="file")
project_tile_32 :: #force_no_inline proc(bs: ^[9]simd.f32x4, cx_arr, cy_arr, cz_arr: [^]f32, c, n: int, out: ^[32]i32) {
	#no_bounds_check {
	m00, m01, m02 := bs[0], bs[1], bs[2]
	m10, m11, m12 := bs[3], bs[4], bs[5]
	m20, m21, m22 := bs[6], bs[7], bs[8]
	for m := 0; m < n; m += 4 {
		cm := c + m
		(^simd.i32x4)(&out[m])^ = cube_cell_4_splat(m00, m01, m02, m10, m11, m12, m20, m21, m22, (^simd.f32x4)(&cx_arr[cm])^, (^simd.f32x4)(&cy_arr[cm])^, (^simd.f32x4)(&cz_arr[cm])^)
	}
	}
}

@(private="file")
advect_pair_span :: #force_no_inline proc(g: ^Globe, gaps, sank_cells: ^[dynamic]i32, fixes: ^[dynamic]Plate_Fix, p0, p1, c_start, end: int) {
	#no_bounds_check {
	up0, up1 := u8(p0), u8(p1)
	up0_4, up1_4 := u32(up0)*0x01010101, u32(up1)*0x01010101
	bs0, bs1 := &g.back_splat[p0], &g.back_splat[p1]
	plates := raw_data(g.plate)
	conts := raw_data(g.cont)
	thicks := raw_data(g.thick)
	borns := raw_data(g.born)
	q_ids := raw_data(g.q_id)
	nplates := raw_data(g.next_plate)
	nconts := raw_data(g.next_cont)
	nthicks := raw_data(g.next_thick)
	nborns := raw_data(g.next_born)
	nq_ids := raw_data(g.next_q_id)
	cx_arr := raw_data(g.cx)
	cy_arr := raw_data(g.cy)
	cz_arr := raw_data(g.cz)
	rec := recording
	ka_buf, kb_buf: [32]i32
	c := c_start
	for c + 4 <= end {
		n := min(32, (end - c) &~ 3)
		project_tile_32(bs0, cx_arr, cy_arr, cz_arr, c, n, &ka_buf)
		project_tile_32(bs1, cx_arr, cy_arr, cz_arr, c, n, &kb_buf)
		for m := 0; m < n; m += 4 {
			cm := c + m
			a0, a1, a2, a3 := int(ka_buf[m]), int(ka_buf[m + 1]), int(ka_buf[m + 2]), int(ka_buf[m + 3])
			k0, k1, k2, k3 := int(kb_buf[m]), int(kb_buf[m + 1]), int(kb_buf[m + 2]), int(kb_buf[m + 3])
			ma := int(plates[a0] == up0) | (int(plates[a1] == up0) << 1) | (int(plates[a2] == up0) << 2) | (int(plates[a3] == up0) << 3)
			mb := int(plates[k0] == up1) | (int(plates[k1] == up1) << 1) | (int(plates[k2] == up1) << 2) | (int(plates[k3] == up1) << 3)
			if ma == 15 && mb == 0 {
				(^u32)(&nplates[cm])^ = up0_4
				if a1 == a0 + 1 && a2 == a0 + 2 && a3 == a0 + 3 {
					(^u32)(&nconts[cm])^ = (^u32)(&conts[a0])^
					(^simd.f32x4)(&nthicks[cm])^ = (^simd.f32x4)(&thicks[a0])^
					(^simd.f32x4)(&nborns[cm])^ = (^simd.f32x4)(&borns[a0])^
					(^u64)(&nq_ids[cm])^ = (^u64)(&q_ids[a0])^
				} else {
					nconts[cm], nconts[cm + 1], nconts[cm + 2], nconts[cm + 3] = conts[a0], conts[a1], conts[a2], conts[a3]
					nthicks[cm], nthicks[cm + 1], nthicks[cm + 2], nthicks[cm + 3] = thicks[a0], thicks[a1], thicks[a2], thicks[a3]
					nborns[cm], nborns[cm + 1], nborns[cm + 2], nborns[cm + 3] = borns[a0], borns[a1], borns[a2], borns[a3]
					nq_ids[cm], nq_ids[cm + 1], nq_ids[cm + 2], nq_ids[cm + 3] = q_ids[a0], q_ids[a1], q_ids[a2], q_ids[a3]
				}
				if rec { srcs := raw_data(g.src); srcs[cm], srcs[cm + 1], srcs[cm + 2], srcs[cm + 3] = i32(a0), i32(a1), i32(a2), i32(a3) }
			} else if mb == 15 && ma == 0 {
				(^u32)(&nplates[cm])^ = up1_4
				if k1 == k0 + 1 && k2 == k0 + 2 && k3 == k0 + 3 {
					(^u32)(&nconts[cm])^ = (^u32)(&conts[k0])^
					(^simd.f32x4)(&nthicks[cm])^ = (^simd.f32x4)(&thicks[k0])^
					(^simd.f32x4)(&nborns[cm])^ = (^simd.f32x4)(&borns[k0])^
					(^u64)(&nq_ids[cm])^ = (^u64)(&q_ids[k0])^
				} else {
					nconts[cm], nconts[cm + 1], nconts[cm + 2], nconts[cm + 3] = conts[k0], conts[k1], conts[k2], conts[k3]
					nthicks[cm], nthicks[cm + 1], nthicks[cm + 2], nthicks[cm + 3] = thicks[k0], thicks[k1], thicks[k2], thicks[k3]
					nborns[cm], nborns[cm + 1], nborns[cm + 2], nborns[cm + 3] = borns[k0], borns[k1], borns[k2], borns[k3]
					nq_ids[cm], nq_ids[cm + 1], nq_ids[cm + 2], nq_ids[cm + 3] = q_ids[k0], q_ids[k1], q_ids[k2], q_ids[k3]
				}
				if rec { srcs := raw_data(g.src); srcs[cm], srcs[cm + 1], srcs[cm + 2], srcs[cm + 3] = i32(k0), i32(k1), i32(k2), i32(k3) }
			} else {
				for q in 0..<4 {
					cq := cm + q
					ha := (ma & (1 << uint(q))) != 0
					hb := (mb & (1 << uint(q))) != 0
					if ha && !hb {
						k := int(ka_buf[m + q])
						nplates[cq] = up0; nconts[cq] = conts[k]; nthicks[cq] = thicks[k]; nborns[cq] = borns[k]; nq_ids[cq] = q_ids[k]
						if rec do g.src[cq] = i32(k)
					} else if !ha && hb {
						k := int(kb_buf[m + q])
						nplates[cq] = up1; nconts[cq] = conts[k]; nthicks[cq] = thicks[k]; nborns[cq] = borns[k]; nq_ids[cq] = q_ids[k]
						if rec do g.src[cq] = i32(k)
					} else if ha && hb {
						advect_collide_two(g, sank_cells, fixes, cq, int(ka_buf[m + q]), up0, int(kb_buf[m + q]), up1, rec)
					} else {
						nplates[cq] = 255; nconts[cq] = false; nthicks[cq] = 0; nborns[cq] = 0; nq_ids[cq] = 0
						if rec do g.src[cq] = -1
						g.fresh[cq] = 255
						append(gaps, i32(cq))
					}
				}
			}
		}
		c += n
	}
	if c < end {
		b0, b1 := g.back_mat[p0], g.back_mat[p1]
		for ; c < end; c += 1 {
			xc := g.centre[c]
			ka := cube_cell(b0*xc)
			kb := cube_cell(b1*xc)
			ha := plates[ka] == up0
			hb := plates[kb] == up1
			if ha && !hb {
				nplates[c] = up0; nconts[c] = conts[ka]; nthicks[c] = thicks[ka]; nborns[c] = borns[ka]; nq_ids[c] = q_ids[ka]
				if rec do g.src[c] = i32(ka)
			} else if !ha && hb {
				nplates[c] = up1; nconts[c] = conts[kb]; nthicks[c] = thicks[kb]; nborns[c] = borns[kb]; nq_ids[c] = q_ids[kb]
				if rec do g.src[c] = i32(kb)
			} else if ha && hb {
				advect_collide_two(g, sank_cells, fixes, c, ka, up0, kb, up1, rec)
			} else {
				nplates[c] = 255; nconts[c] = false; nthicks[c] = 0; nborns[c] = 0; nq_ids[c] = 0
				if rec do g.src[c] = -1
				g.fresh[c] = 255
				append(gaps, i32(c))
			}
		}
	}
	}
}

@(private="file")
advect_multi_span :: #force_no_inline proc(g: ^Globe, gaps, sank_cells: ^[dynamic]i32, fixes: ^[dynamic]Plate_Fix, reach: [2]u64, c_start, end: int) {
	#no_bounds_check {
	ps: [16]u8
	cnt := 0
	for half in 0..<2 do for bits := reach[half]; bits != 0; bits &= bits - 1 {
		if cnt < 16 {
			ps[cnt] = u8(half*64 + int(intrinsics.count_trailing_zeros(bits)))
			cnt += 1
		}
	}
	plates := raw_data(g.plate)
	conts := raw_data(g.cont)
	thicks := raw_data(g.thick)
	borns := raw_data(g.born)
	q_ids := raw_data(g.q_id)
	nplates := raw_data(g.next_plate)
	nconts := raw_data(g.next_cont)
	nthicks := raw_data(g.next_thick)
	nborns := raw_data(g.next_born)
	nq_ids := raw_data(g.next_q_id)
	cx_arr := raw_data(g.cx)
	cy_arr := raw_data(g.cy)
	cz_arr := raw_data(g.cz)
	bounds := raw_data(g.bound)
	nbrs := raw_data(g.nbr)
	srcs := raw_data(g.src)
	freshes := raw_data(g.fresh)
	sanks := raw_data(g.sank)
	rec := recording
	k_buf: [32]i32
	won_k: [32]i32
	won_p: [32]u8
	won_cnt: [32]u8
	c := c_start
	for c + 4 <= end {
		n := min(32, (end - c) &~ 3)
		for m in 0..<n do won_cnt[m] = 0
		multi_mask := u32(0)
		// First pass: SIMD-project each candidate plate, recording hits (90%+ of cells hit exactly 1 plate!).
		for pi in 0..<cnt {
			up := ps[pi]
			project_tile_32(&g.back_splat[up], cx_arr, cy_arr, cz_arr, c, n, &k_buf)
			for m in 0..<n {
				k := k_buf[m]
				if plates[k] == up {
					if won_cnt[m] == 0 {
						won_k[m] = k
						won_p[m] = up
					} else {
						multi_mask |= u32(1) << u32(m)
					}
					won_cnt[m] += 1
				}
			}
		}
		for m in 0..<n {
			cm := c + m
			wc := won_cnt[m]
			if wc == 1 {
				k := won_k[m]
				nplates[cm] = won_p[m]
				nconts[cm] = conts[k]
				nthicks[cm] = thicks[k]
				nborns[cm] = borns[k]
				nq_ids[cm] = q_ids[k]
				if rec do srcs[cm] = k
			} else if wc == 0 {
				nplates[cm] = 255; nconts[cm] = false; nthicks[cm] = 0; nborns[cm] = 0; nq_ids[cm] = 0
				if rec do srcs[cm] = -1
				freshes[cm] = 255
				append(gaps, i32(cm))
			} else {
				// Exact ascending-plate multi-plate collision resolution (bit-identical!).
				xc := g.centre[cm]
				won, has, from := Crust{}, false, i32(-1)
				won_qid := u16(0)
				accreted := false
				sank_p := u8(255)
				ci := cm & 255
				cj := (cm >> 8) & 255
				closing := bounds[cm] == 1
				if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
					closing ||= bounds[cm + 1] == 1 || bounds[cm - 1] == 1 || bounds[cm + GLOBE_N] == 1 || bounds[cm - GLOBE_N] == 1
				} else {
					for nb_c in nbrs[cm][:4] do closing ||= bounds[nb_c] == 1
				}
				stack := STACK if closing else 0
				for pi in 0..<cnt {
					p := ps[pi]
					k := cube_cell(g.back_mat[p]*xc)
					if plates[k] != p do continue
					cr := Crust{thick = thicks[k], born = borns[k], plate = p, cont = conts[k]}
					cqid := q_ids[k]
					if !has {
						won, has, from, won_qid = cr, true, i32(k), cqid
					} else if overrides(cr, won) {
						if !floats(won) do sank_p = won.plate
						if accretes(cr, won) { cr.plate = won.plate; accreted = true } else { accreted = false }
						if floats(won) do cr.thick = min(cr.thick + stack*won.thick, 75)
						won, from, won_qid = cr, i32(k), cqid
					} else {
						if !floats(cr) do sank_p = cr.plate
						if accretes(won, cr) { won.plate = cr.plate; accreted = true }
						if floats(cr) do won.thick = min(won.thick + stack*cr.thick, 75)
					}
				}
				if sank_p != 255 { sanks[cm] = sank_p; append(sank_cells, i32(cm)) }
				if rec do srcs[cm] = from
				nplates[cm] = won.plate; nconts[cm] = won.cont; nthicks[cm] = won.thick; nborns[cm] = won.born; nq_ids[cm] = won_qid
				if accreted do append(fixes, Plate_Fix{i32(cm), won.plate})
			}
		}
		_ = multi_mask
		c += n
	}
	for ; c < end; c += 1 {
		xc := g.centre[c]
		won, has, from := Crust{}, false, i32(-1)
		won_qid := u16(0)
		accreted := false
		sank_p := u8(255)
		closing_done := false
		stack: f32
		for pi in 0..<cnt {
			p := ps[pi]
			k := cube_cell(g.back_mat[p]*xc)
			if plates[k] != p do continue
			cr := Crust{thick = thicks[k], born = borns[k], plate = p, cont = conts[k]}
			cqid := q_ids[k]
			if !has {
				won, has, from, won_qid = cr, true, i32(k), cqid
			} else {
				if !closing_done {
					ci := c & 255
					cj := (c >> 8) & 255
					closing := bounds[c] == 1
					if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
						closing ||= bounds[c + 1] == 1 || bounds[c - 1] == 1 || bounds[c + GLOBE_N] == 1 || bounds[c - GLOBE_N] == 1
					} else {
						for nb_c in nbrs[c][:4] do closing ||= bounds[nb_c] == 1
					}
					stack = STACK if closing else 0
					closing_done = true
				}
				if overrides(cr, won) {
					if !floats(won) do sank_p = won.plate
					if accretes(cr, won) { cr.plate = won.plate; accreted = true } else { accreted = false }
					if floats(won) do cr.thick = min(cr.thick + stack*won.thick, 75)
					won, from, won_qid = cr, i32(k), cqid
				} else {
					if !floats(cr) do sank_p = cr.plate
					if accretes(won, cr) { won.plate = cr.plate; accreted = true }
					if floats(cr) do won.thick = min(won.thick + stack*cr.thick, 75)
				}
			}
		}
		if sank_p != 255 { sanks[c] = sank_p; append(sank_cells, i32(c)) }
		if rec do srcs[c] = from
		if has {
			nplates[c] = won.plate; nconts[c] = won.cont; nthicks[c] = won.thick; nborns[c] = won.born; nq_ids[c] = won_qid
			if accreted do append(fixes, Plate_Fix{i32(c), won.plate})
		} else {
			nplates[c] = 255; nconts[c] = false; nthicks[c] = 0; nborns[c] = 0; nq_ids[c] = 0
			freshes[c] = 255
			append(gaps, i32(c))
		}
	}
	}
}
km :: #force_inline proc(a, b: [3]f32) -> f32 { return linalg.length(a - b)*PLANET }

fast_floor :: #force_inline proc(x: f32) -> (i: i32, f: f32) {
	i = i32(x)
	f = f32(i)
	if x < f { i -= 1; f -= 1 }
	return
}

// Smooth noise on the sphere, -1 to 1, over waves of `wave` km and shorter.
// Uses native 4-wide SIMD (SSE2 & NEON) for the low/high z-planes, sharing vy hash and xy weights,
// accumulating trilinear weights in exact 0..7 order (zero spills!).
noise3 :: proc(p: [3]f32, wave: f32, octaves: int, s: u32) -> f32 {
	sum, amp, total: f32 = 0, 1, 0
	q := p*PLANET/wave
	OFF_X0 :: simd.u32x4{0, 1, 0, 1}
	OFF_X1 :: simd.u32x4{7919, 7920, 7919, 7920}
	OFF_Y  :: simd.u32x4{0, 0, 1, 1}
	MUL_X := simd.u32x4(0x9E3779B1)
	MUL_Y := simd.u32x4(0x85EBCA77)
	MUL_1 := simd.u32x4(0x2C1B3C6D)
	MUL_2 := simd.u32x4(0x297A2D39)
	SH_15 := simd.u32x4(15)
	SH_12 := simd.u32x4(12)
	SH_8  := simd.u32x4(8)
	SCALE := simd.f32x4(1.0/16777216.0)
	for o in 0..<octaves {
		ix, fx := fast_floor(q.x)
		iy, fy := fast_floor(q.y)
		iz, fz := fast_floor(q.z)
		tx, ty, tz := q.x - fx, q.y - fy, q.z - fz
		tx = tx*tx*(3 - 2*tx)
		ty = ty*ty*(3 - 2*ty)
		tz = tz*tz*(3 - 2*tz)
		ox, oy, oz := 1 - tx, 1 - ty, 1 - tz
		bx := simd.u32x4(u32(ix + 7919*iz))
		vys := ((simd.u32x4(u32(iy)) + OFF_Y)*MUL_Y) ~ simd.u32x4((s + u32(o))*0xC2B2AE3D)
		h0 := ((bx + OFF_X0)*MUL_X) ~ vys
		h0 ~= simd.shr(h0, SH_15); h0 *= MUL_1
		h0 ~= simd.shr(h0, SH_12); h0 *= MUL_2
		h0 ~= simd.shr(h0, SH_15)
		hf0 := simd.f32x4(simd.shr(h0, SH_8))*SCALE
		h1 := ((bx + OFF_X1)*MUL_X) ~ vys
		h1 ~= simd.shr(h1, SH_15); h1 *= MUL_1
		h1 ~= simd.shr(h1, SH_12); h1 *= MUL_2
		h1 ~= simd.shr(h1, SH_15)
		hf1 := simd.f32x4(simd.shr(h1, SH_8))*SCALE
		wxy := simd.f32x4{ox, tx, ox, tx}*simd.f32x4{oy, oy, ty, ty}
		p0 := simd.to_array((wxy*simd.f32x4(oz))*hf0)
		p1 := simd.to_array((wxy*simd.f32x4(tz))*hf1)
		v := ((((((p0[0] + p0[1]) + p0[2]) + p0[3]) + p1[0]) + p1[1]) + p1[2]) + p1[3]
		sum += amp*(2*v - 1)
		total += amp
		amp *= 0.5
		q = q*2.03 + 17.1
	}
	return sum/total
}

ocean_depth :: #force_inline proc(age: f32) -> f32 {   // m, of ocean floor this many Myr old (GDH1, Stein & Stein 1992)
	a := max(age, 0)
	return 2600 + 365*math.sqrt(a) if a < 20 else 5651 - 2473*math.exp(-0.0278*a)
}

// Height of crust over the datum, floating as its thickness and, for ocean floor, its age say.
float_height :: proc(c: Crust, t: f32) -> f32 {
	if c.cont do return (c.thick - FLOATS)*(152 if c.thick > FLOATS else 217)
	return -ocean_depth(t - c.born) + (c.thick - 7)*217
}
floats :: #force_inline proc(c: Crust) -> bool { return c.cont || c.thick > BUOYANT }
floats_at :: #force_inline proc(g: ^Globe, c: int) -> bool { return g.cont[c] || g.thick[c] > BUOYANT }

// Whether crust a overrides crust b where they meet: the floating one; else, between two plates,
// the plate the pair's boundary has settled on, so a whole trench sinks the same way; else the
// younger ocean, or the thicker of two floating crusts.
overrides :: #force_inline proc(a, b: Crust) -> bool {
	if floats(a) != floats(b) do return floats(a)
	if a.plate != b.plate {
		i, j := min(a.plate, b.plate), max(a.plate, b.plate)
		if pol := globe.polarity[i][j]; pol != 0 do return (pol > 0) == (a.plate == i)
	}
	if !floats(a) do return a.born > b.born
	return a.thick >= b.thick
}

// Whether floating crust that is not continent, carried on the plate that goes down where two plates
// meet, is scraped off onto the plate over it, as arcs and plateaus are, rather than ploughing on
// through it as a stray piece of the plate going down.
accretes :: #force_inline proc(floating, sinking: Crust) -> bool {
	if !floats(floating) || floats(sinking) || floating.cont || floating.plate == sinking.plate do return false
	i, j := min(floating.plate, sinking.plate), max(floating.plate, sinking.plate)
	pol := globe.polarity[i][j]
	return pol != 0 && (pol > 0) == (sinking.plate == i)
}

turning :: proc(spin: [3]f32, years: f32) -> quaternion128 {
	angle := linalg.length(spin)*years
	if angle < 1e-9 do return quaternion128(1)
	return linalg.quaternion_angle_axis_f32(angle, spin/linalg.length(spin))
}
velocity :: #force_inline proc(p: int, x: [3]f32) -> [3]f32 { return linalg.cross(globe.plates[p].spin, x)*PLANET }   // km/Myr, which is mm/yr

@(private="file")
rebuild_alive :: proc(g: ^Globe) {
	n := 0
	for i in 0..<MAX_PLATES {
		if g.plates[i].alive || g.plates[i].area > 0 {
			g.alive_plates[n] = u8(i)
			g.plate_slot[i] = u8(n)
			g.pair_active[i >> 6] |= u64(1) << u64(i & 63)
			n += 1
		}
	}
	g.n_alive = n
}

// Compact planet's quaternion palette when it grows large (keeps u16 IDs small and L1-resident).
@(private="file")
q_palette_compact :: proc(g: ^Globe) {
	old_n := len(g.q_table)
	remap := make([]i32, old_n, context.temp_allocator)
	slice.fill(remap, -1)
	new_n := 0
	q_ids := g.q_id
	for id in q_ids do if remap[id] < 0 {
		remap[id] = i32(new_n)
		new_n += 1
	}
	new_q := make([]quaternion128, new_n, context.temp_allocator)
	new_o := make([]u8, new_n, context.temp_allocator)
	for old_id in 0..<old_n do if ni := remap[old_id]; ni >= 0 {
		new_q[ni] = g.q_table[old_id]
		new_o[ni] = g.q_owner[old_id]
	}
	resize_dynamic_array(&g.q_table, new_n)
	resize_dynamic_array(&g.q_owner, new_n)
	copy(g.q_table[:], new_q)
	copy(g.q_owner[:], new_o)
	for &id in q_ids do id = u16(remap[id])
}

// Re-home q_ids on planet for cells that changed plate (accretion or smoothing), preserving exact q.
@(private="file")
apply_q_fixes_list :: proc(g: ^Globe, q_ids: []u16, lists: [][dynamic]Plate_Fix) {
	total := 0
	for l in lists do total += len(l)
	if total == 0 do return
	if len(g.q_table) + total > 50000 do q_palette_compact(g)
	remap := make(map[u32]u16, min(total*2, 1024), context.temp_allocator)
	for l in lists do for fix in l {
		old := q_ids[fix.c]
		if g.q_owner[old] == fix.new_plate do continue
		key := (u32(old) << 8) | u32(fix.new_plate)
		if ni, ok := remap[key]; ok {
			q_ids[fix.c] = ni
		} else {
			ni = u16(len(g.q_table))
			append(&g.q_table, g.q_table[old])
			append(&g.q_owner, fix.new_plate)
			remap[key] = ni
			q_ids[fix.c] = ni
		}
	}
}
@(private="file")
apply_q_fixes :: proc(g: ^Globe, q_ids: []u16) {
	total := 0
	for &a in crew.accounts do total += len(a.fixes)
	if total == 0 do return
	if len(g.q_table) + total > 50000 do q_palette_compact(g)
	remap := make(map[u32]u16, min(total*2, 1024), context.temp_allocator)
	for &a in crew.accounts do for fix in a.fixes {
		old := q_ids[fix.c]
		if g.q_owner[old] == fix.new_plate do continue
		key := (u32(old) << 8) | u32(fix.new_plate)
		if ni, ok := remap[key]; ok {
			q_ids[fix.c] = ni
		} else {
			ni = u16(len(g.q_table))
			append(&g.q_table, g.q_table[old])
			append(&g.q_owner, fix.new_plate)
			remap[key] = ni
			q_ids[fix.c] = ni
		}
	}
}

// A new plate in a free slot: the planet's below MICRO, a regional history's own small plates above it.
plate_new :: proc(spin: [3]f32, parent: int) -> int {
	for k in 0..<MAX_PLATES {
		i := MAX_PLATES - 1 - k if globe.patch else k
		if (i >= MICRO) != globe.patch do break
		if p := &globe.plates[i]; !p.alive {
			p^ = {alive = true, serial = globe.serials, born = globe.t, split = globe.t, spin = spin, parent = parent}
			globe.serials += 1
			globe.pair_active[i >> 6] |= u64(1) << u64(i & 63)
			return i
		}
	}
	return -1
}

// O(N) 3-way Hoare quickselect: returns the exact value at index `k` of sorted `a`.
@(private="file")
quickselect_f32 :: proc(a: []f32, k: int) -> f32 {
	lo, hi := 0, len(a) - 1
	for lo < hi {
		mid := (lo + hi) >> 1
		if a[mid] < a[lo] do a[lo], a[mid] = a[mid], a[lo]
		if a[hi] < a[lo] do a[lo], a[hi] = a[hi], a[lo]
		if a[hi] < a[mid] do a[mid], a[hi] = a[hi], a[mid]
		pivot := a[mid]
		lt, i, gt := lo, lo, hi
		for i <= gt {
			v := a[i]
			if v < pivot {
				a[lt], a[i] = v, a[lt]
				lt += 1
				i += 1
			} else if v > pivot {
				a[i], a[gt] = a[gt], v
				gt -= 1
			} else {
				i += 1
			}
		}
		if k < lt {
			hi = lt - 1
		} else if k > gt {
			lo = gt + 1
		} else {
			return pivot
		}
	}
	return a[lo]
}

// Scratch context for parallelized globe_init.
@(private="file")
init_ctx: struct {
	unwarp_mid:  [GLOBE_N]f32,
	unwarp_edge: [GLOBE_N + 1]f32,
	shape:       []f32,
	mid:         [3]f32,
	s:           u32,
	area_scale:  f32,
	edge:        f32,
	seeds:       [][3]f32,
}

globe_init :: proc() {
	globe = &planet
	g := globe
	g^ = {dt = DT, cell_km = CELL_KM, n_cells = GLOBE_CELLS}
	g.centre, g.area, g.nbr, g.block = make([][3]f32, GLOBE_CELLS), make([]f32, GLOBE_CELLS), make([][8]i32, GLOBE_CELLS), make([]i32, GLOBE_CELLS)
	g.cx, g.cy, g.cz = make([]f32, GLOBE_CELLS), make([]f32, GLOBE_CELLS), make([]f32, GLOBE_CELLS)
	g.cell_xyza = make([]simd.f32x4, GLOBE_CELLS)
	g.plate, g.cont, g.thick, g.born = make([]u8, GLOBE_CELLS), make([]bool, GLOBE_CELLS), make([]f32, GLOBE_CELLS), make([]f32, GLOBE_CELLS)
	g.q_id, g.next_q_id = make([]u16, GLOBE_CELLS), make([]u16, GLOBE_CELLS)
	g.next_plate, g.next_cont, g.next_thick, g.next_born = make([]u8, GLOBE_CELLS), make([]bool, GLOBE_CELLS), make([]f32, GLOBE_CELLS), make([]f32, GLOBE_CELLS)
	g.h = make([]f32, GLOBE_CELLS)
	g.sank, g.bound, g.fresh, g.worn, g.src = make([]u8, GLOBE_CELLS), make([]u8, GLOBE_CELLS), make([]u8, GLOBE_CELLS), make([]f32, GLOBE_CELLS), make([]i32, GLOBE_CELLS)
	g.active_stamp = make([]u32, GLOBE_CELLS)
	slice.fill(g.sank, 255)
	for f in Globe_Field do if f != .Height {
		g.df[f] = make([]Spread_Val, GLOBE_CELLS)
		g.exp_gen[f] = 1
	}
	g.slab_blk = make([]u8, (GLOBE_CELLS + 63)/64)
	g.spot_blk = make([]u8, (GLOBE_CELLS + 63)/64)
	g.sea_bits = make([]u64, (GLOBE_CELLS + 63)/64)
	g.near = make([][9]i32, 6*GLOBE_BN*GLOBE_BN)
	g.block_cx = make([]simd.f32x4, 6*GLOBE_BN*GLOBE_BN)
	g.block_cy = make([]simd.f32x4, 6*GLOBE_BN*GLOBE_BN)
	g.block_cz = make([]simd.f32x4, 6*GLOBE_BN*GLOBE_BN)
	g.masks = make([][2]u64, 6*GLOBE_BN*GLOBE_BN)
	g.block_reach = make([][2]u64, 6*GLOBE_BN*GLOBE_BN)
	g.setback, g.flow = make([]f32, GLOBE_CELLS), make([]f32, GLOBE_CELLS)

	// Precompute unwarp tables once (513 calls instead of ~5.5M).
	for i in 0..<GLOBE_N do init_ctx.unwarp_mid[i] = unwarp(2*(f32(i) + 0.5)/GLOBE_N - 1)
	for i in 0..=GLOBE_N do init_ctx.unwarp_edge[i] = unwarp(2*f32(i)/GLOBE_N - 1)
	s := world_seed + 9000
	init_ctx.s = s
	init_ctx.mid = linalg.normalize([3]f32{hash01(1, 0, s) - 0.5, hash01(2, 0, s) - 0.5, hash01(3, 0, s) - 0.5})
	shape := make([]f32, GLOBE_CELLS, context.temp_allocator)
	init_ctx.shape = shape

	// Pass 1 (parallel): centre, unscaled area, block, setback, continent shape.
	crew_run_dyn(GLOBE_CELLS, proc(id, lo, hi: int) {
		g := globe
		mid := init_ctx.mid
		s := init_ctx.s
		for c in lo..<hi {
			f := c >> 16
			j := (c >> 8) & 255
			i := c & 255
			x := face_point(f, init_ctx.unwarp_mid[i], init_ctx.unwarp_mid[j])
			g.centre[c] = x
			g.cx[c], g.cy[c], g.cz[c] = x.x, x.y, x.z
			c00 := face_point(f, init_ctx.unwarp_edge[i], init_ctx.unwarp_edge[j])
			c11 := face_point(f, init_ctx.unwarp_edge[i + 1], init_ctx.unwarp_edge[j + 1])
			c01 := face_point(f, init_ctx.unwarp_edge[i], init_ctx.unwarp_edge[j + 1])
			c10 := face_point(f, init_ctx.unwarp_edge[i + 1], init_ctx.unwarp_edge[j])
			g.area[c] = 0.5*linalg.length(linalg.cross(c11 - c00, c01 - c10))
			g.block[c] = i32((f*GLOBE_BN + (j >> 2))*GLOBE_BN + (i >> 2))
			g.setback[c] = math.lerp(ARC_FRONT[0], ARC_FRONT[1], clamp(0.5 + 0.8*noise3(x, 1200, 2, world_seed + 77), 0, 1))
			init_ctx.shape[c] = linalg.dot(x, mid) + 0.45*noise3(x, 5000, 2, s + 1) + 0.18*noise3(x, 1200, 3, s + 2)
		}
	})

	// Exact serial sum of g.area for bit-identical area scaling.
	total: f32
	for c in 0..<GLOBE_CELLS do total += g.area[c]
	init_ctx.area_scale = f32(4*math.PI*PLANET*PLANET)/total

	// O(N) quickselect for exact 62nd-percentile continent threshold.
	sorted := slice.clone(shape, context.temp_allocator)
	init_ctx.edge = quickselect_f32(sorted, GLOBE_CELLS*62/100)
	g.t = -(SPAN + SPIN_UP)

	// Plates: a few large ones cut as warped cells round points drawn from the seed.
	count := 12 + int(4*hash01(4, 0, s))
	seeds := make([][3]f32, count, context.temp_allocator)
	for &p, k in seeds {
		p = linalg.normalize([3]f32{hash01(i32(k), 1, s) - 0.5, hash01(i32(k), 2, s) - 0.5, hash01(i32(k), 3, s) - 0.5})
		axis := linalg.normalize([3]f32{hash01(i32(k), 4, s) - 0.5, hash01(i32(k), 5, s) - 0.5, hash01(i32(k), 6, s) - 0.5})
		plate_new(axis*(20 + 40*hash01(i32(k), 7, s))/PLANET, -1)
		append(&g.q_table, quaternion128(1))
		append(&g.q_owner, u8(k))
	}
	init_ctx.seeds = seeds

	// Pass 2 (parallel): scale area, build 8 neighbours (direct for face interior, projected on face edges), assign initial crust, init dist.
	crew_run_dyn(GLOBE_CELLS, proc(id, lo, hi: int) {
		g := globe
		scale := init_ctx.area_scale
		edge := init_ctx.edge
		s := init_ctx.s
		seeds := init_ctx.seeds
		gt := g.t
		steps := [8][2]f32{{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}}
		for c in lo..<hi {
			ar := g.area[c]*scale
			g.area[c] = ar
			f := c >> 16
			j := (c >> 8) & 255
			i := c & 255
			x := g.centre[c]
			g.cell_xyza[c] = {x.x, x.y, x.z, ar}
			if i > 0 && i < GLOBE_N - 1 && j > 0 && j < GLOBE_N - 1 {
				ci := i32(c)
				g.nbr[c] = {ci + 1, ci - 1, ci + GLOBE_N, ci - GLOBE_N, ci + GLOBE_N + 1, ci + GLOBE_N - 1, ci - GLOBE_N + 1, ci - GLOBE_N - 1}
			} else {
				base := f*GLOBE_N*GLOBE_N
				i1, i0 := min(i + 1, GLOBE_N - 1), max(i - 1, 0)
				j1, j0 := min(j + 1, GLOBE_N - 1), max(j - 1, 0)
				eu := (g.centre[base + j*GLOBE_N + i1] - g.centre[base + j*GLOBE_N + i0])/f32(i1 - i0)
				ev := (g.centre[base + j1*GLOBE_N + i] - g.centre[base + j0*GLOBE_N + i])/f32(j1 - j0)
				for st, k in steps do g.nbr[c][k] = i32(cube_cell(linalg.normalize(x + st.x*eu + st.y*ev)))
			}

			w := linalg.normalize(x + 0.12*[3]f32{noise3(x, 3000, 2, s + 3), noise3(x, 3000, 2, s + 4), noise3(x, 3000, 2, s + 5)})
			best, owner := f32(-2), 0
			for sp, k in seeds do if d := linalg.dot(w, sp); d > best do best, owner = d, k
			g.q_id[c] = u16(owner)
			g.plate[c] = u8(owner)
			sh := init_ctx.shape[c]
			if sh > edge {
				g.cont[c] = true
				g.born[c] = gt
				g.thick[c] = 28 + 10*smoothstep(0, 0.12, sh - edge) + 2.5*noise3(x, 600, 3, s + 6)
			} else {
				g.cont[c] = false
				g.thick[c] = 7
				g.born[c] = gt - (40 + 60*(0.5 + 0.5*noise3(x, 4000, 2, s + 7)))
			}
		}
	})

	// Pass 3 (parallel): neighbouring blocks and precomputed 4-corner unit vectors for each block.
	crew_run_dyn(len(g.near), proc(id, lo, hi: int) {
		g := globe
		cx_arr := g.cx
		cy_arr := g.cy
		cz_arr := g.cz
		for b in lo..<hi {
			g.near[b] = -1
			g.near[b][0] = i32(b)
			f, bj, bi := b/(GLOBE_BN*GLOBE_BN), (b/GLOBE_BN)%GLOBE_BN, b%GLOBE_BN
			base := (f*GLOBE_N + bj*4)*GLOBE_N + bi*4
			i0, i1, i2, i3 := base, base + 3, base + 3*GLOBE_N, base + 3*GLOBE_N + 3
			g.block_cx[b] = {cx_arr[i0], cx_arr[i1], cx_arr[i2], cx_arr[i3]}
			g.block_cy[b] = {cy_arr[i0], cy_arr[i1], cy_arr[i2], cy_arr[i3]}
			g.block_cz[b] = {cz_arr[i0], cz_arr[i1], cz_arr[i2], cz_arr[i3]}
			cnt := 1
			for j in bj*GLOBE_B..<(bj + 1)*GLOBE_B do for i in bi*GLOBE_B..<(bi + 1)*GLOBE_B {
				if i != bi*GLOBE_B && j != bj*GLOBE_B && i != (bi + 1)*GLOBE_B - 1 && j != (bj + 1)*GLOBE_B - 1 do continue
				for n in g.nbr[(f*GLOBE_N + j)*GLOBE_N + i] {
					nb := g.block[n]
					if !slice.contains(g.near[b][:cnt], nb) && cnt < 9 { g.near[b][cnt] = nb; cnt += 1 }
				}
			}
		}
	})

	// Hotspots, fixed in the mantle, each alive for a stretch of the history.
	n := HOTSPOT_COUNT[0] + int(f32(HOTSPOT_COUNT[1] - HOTSPOT_COUNT[0])*hash01(5, 0, s))
	for k in 0..<n {
		at := linalg.normalize([3]f32{hash01(i32(k), 11, s) - 0.5, hash01(i32(k), 12, s) - 0.5, hash01(i32(k), 13, s) - 0.5})
		from := g.t + (SPAN + SPIN_UP)*0.8*hash01(i32(k), 14, s)
		life := 60 + 260*hash01(i32(k), 15, s)
		mix := hash01(i32(k), 16, s)
		append(&g.hotspots, Hotspot{at = at, build = math.lerp(HOTSPOT_BUILD[0], HOTSPOT_BUILD[1], mix), from = from, until = from + life, last = -1, most = math.lerp(HOTSPOT_TOP[0], HOTSPOT_TOP[1], mix)})
	}
	globe_measure()
	g.sea = sea_level()
}

// Reduce per-partition measure accounts into g.plates in exact 0..<CREW order.
@(private="file")
measure_reduce :: proc(g: ^Globe) {
	for &p, i in g.plates {
		p.area, p.cont, p.centre, p.cont_centre, p.drag, p.torque, p.slab, p.slab_age, p.old_margin = 0, 0, 0, 0, 0, 0, 0, 0, 0
		if g.patch {
			for &a in crew.accounts {
				p.area += a.area[i]; p.cont += a.cont[i]; p.centre += a.centre[i]; p.cont_centre += a.cont_centre[i]
			}
		} else {
			d: [6]f32
			for &a in crew.accounts {
				p.area += a.area[i]; p.cont += a.cont[i]; p.centre += a.centre[i]; p.cont_centre += a.cont_centre[i]
				d += a.drag[i]
			}
			p.drag = matrix[3, 3]f32{
				d[0], d[1], d[2],
				d[1], d[3], d[4],
				d[2], d[4], d[5],
			}
			if p.alive && p.area == 0 do p.alive = false
		}
	}
	g.measure_dirty = 0
	rebuild_alive(g)
}

// Vertical-SIMD cell accumulator: exact left-to-right f32 order, zero simd.to_array spills, single 16B load per cell.
@(private="file")
measure_accum_cell :: #force_inline proc(
	v: simd.f32x4,
	is_cont: bool,
	ar: ^f32,
	acc_c: ^simd.f32x4,
	kr: ^f32,
	acc_kc: ^simd.f32x4,
	acc_d1: ^simd.f32x4,
	acc_d2: ^simd.f32x4,
) {
	C_1001 :: simd.f32x4{1.05, 0, 0, 1.05}
	C_0100 :: simd.f32x4{0, 1.05, 0, 0}
	s := simd.extract(v, 3)
	s4 := simd.swizzle(v, 3, 3, 3, 3)
	xs := v*s4
	ar^ += s
	acc_c^ += xs
	w4 := s4
	if is_cont {
		kr^ += s
		acc_kc^ += xs
		w4 = s4*simd.f32x4(1 + KEEL)
	}
	v_xxxy := simd.swizzle(v, 0, 0, 0, 1)
	v_xyzy := simd.swizzle(v, 0, 1, 2, 1)
	acc_d1^ += w4*(C_1001 - v_xxxy*v_xyzy)
	v_yz := simd.swizzle(v, 1, 2, 3, 3)
	v_zz := simd.swizzle(v, 2, 2, 3, 3)
	acc_d2^ += w4*(C_0100 - v_yz*v_zz)
}

// Each step's measure of the plates: their areas, continents, middles and the drag on them.
globe_measure :: proc() {
	g := globe
	if g.patch {
		crew_run(g.n_cells, proc(id, lo, hi: int) {
			g := globe
			a := &crew.accounts[id]
			a.area, a.cont, a.centre, a.cont_centre = {}, {}, {}, {}
			plates := g.plate
			conts := g.cont
			centres := g.centre
			areas := g.area
			for c in lo..<hi {
				pl := plates[c]
				x, s := centres[c], areas[c]
				a.area[pl] += s
				a.centre[pl] += x*s
				if conts[c] { a.cont[pl] += s; a.cont_centre[pl] += x*s }
			}
		})
	} else {
		crew_run(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			a := &crew.accounts[id]
			a.area, a.cont, a.centre, a.cont_centre, a.drag = {}, {}, {}, {}, {}
			plates := raw_data(g.plate)
			conts := raw_data(g.cont)
			xyza := raw_data(g.cell_xyza)
			c := lo
			for c < hi {
				pc := plates[c]
				ar, kr := a.area[pc], a.cont[pc]
				cr, kcr := a.centre[pc], a.cont_centre[pc]
				dp := a.drag[pc]
				acc_c := simd.f32x4{cr.x, cr.y, cr.z, 0}
				acc_kc := simd.f32x4{kcr.x, kcr.y, kcr.z, 0}
				acc_d1 := simd.f32x4{dp[0], dp[1], dp[2], dp[3]}
				acc_d2 := simd.f32x4{dp[4], dp[5], 0, 0}
				for c < hi && plates[c] == pc {
					measure_accum_cell(xyza[c], conts[c], &ar, &acc_c, &kr, &acc_kc, &acc_d1, &acc_d2)
					c += 1
				}
				a.area[pc], a.cont[pc] = ar, kr
				a.centre[pc] = {simd.extract(acc_c, 0), simd.extract(acc_c, 1), simd.extract(acc_c, 2)}
				a.cont_centre[pc] = {simd.extract(acc_kc, 0), simd.extract(acc_kc, 1), simd.extract(acc_kc, 2)}
				a.drag[pc] = {simd.extract(acc_d1, 0), simd.extract(acc_d1, 1), simd.extract(acc_d1, 2), simd.extract(acc_d1, 3), simd.extract(acc_d2, 0), simd.extract(acc_d2, 1)}
			}
			}
		})
	}
	measure_reduce(g)
}

@(private="file")
sea_level_from_bins :: proc(bins: ^[SEA_BINS]f64) -> f32 {
	BIN :: 20
	LO :: -12000
	below, volume: f64
	for b in 0..<SEA_BINS {
		level := f64(LO + b*BIN)
		if volume + below*BIN/1000 >= WATER {
			return f32(level - BIN + (WATER - volume)/max(below, 1)*1000)
		}
		volume += below*BIN/1000
		below += bins[b]
	}
	return 0
}

// The sea's level over the datum: where the planet's water fills the ground up to.
sea_level :: proc() -> f32 {
	g := globe
	BIN :: 20
	LO :: -12000
	bins: [SEA_BINS]f64
	hs := g.h
	areas := g.area
	for c in 0..<g.n_cells do bins[clamp(int((hs[c] - LO)/BIN), 0, SEA_BINS - 1)] += f64(areas[c])
	return sea_level_from_bins(&bins)
}

@(private="file")
bound_planet_edge :: #force_no_inline proc(g: ^Globe, acc: ^Account, c: int, pa: u8, n0, n1, n2, n3: i32, t, edge: f32, fr: bool, stride: int) {
	#no_bounds_check {
	plates := raw_data(g.plate)
	conts := raw_data(g.cont)
	thicks := raw_data(g.thick)
	borns := raw_data(g.born)
	xyza := raw_data(g.cell_xyza)
	bounds := raw_data(g.bound)
	pslot := &g.plate_slot
	pl_arr := &g.plates
	nb4 := [4]i32{n0, n1, n2, n3}
	acont := conts[c]
	athick := thicks[c]
	aborn := borns[c]
	afloats := acont || athick > BUOYANT
	xc4 := xyza[c]
	x := [3]f32{simd.extract(xc4, 0), simd.extract(xc4, 1), simd.extract(xc4, 2)}
	va := linalg.cross(pl_arr[pa].spin, x)*PLANET
	sa := int(pslot[pa])*stride
	for n in nb4 {
		pb := plates[n]
		if pb == pa do continue
		xn4 := xyza[n]
		dir := [3]f32{simd.extract(xn4, 0), simd.extract(xn4, 1), simd.extract(xn4, 2)} - x
		dir = linalg.normalize(dir - linalg.dot(dir, x)*x)
		rel := va - linalg.cross(pl_arr[pb].spin, x)*PLANET
		speed := linalg.length(rel)
		closing := linalg.dot(rel, dir)
		kind: u8 = 0 if speed < 3 else 1 if closing > 0.5*speed else 2 if closing < -0.5*speed else 3
		if kind != 0 && (bounds[c] == 0 || kind < bounds[c]) do bounds[c] = kind
		pair_idx := sa + int(pslot[pb])
		if pa < pb {
			acc.border[pair_idx] += edge
			if speed < 4 do acc.quiet[pair_idx] += edge
		}
		bcont := conts[n]
		bthick := thicks[n]
		bborn := borns[n]
		bfloats := bcont || bthick > BUOYANT
		if kind == 1 && afloats == bfloats && pa < pb {
			acc.tally[pair_idx] += (1 if aborn > bborn else -1) if !afloats else (1 if athick >= bthick else -1)
		}
		force: [3]f32
		switch kind {
		case 1:
			if afloats && bfloats {
				force = -COLLIDE*edge*closing/50*dir
				if fr do append(&acc.seeds[.Smash], i32(c))
				if pa < pb do acc.contact[pair_idx] += edge
			} else {
				a_cr := Crust{thick = athick, born = aborn, plate = pa, cont = acont}
				b_cr := Crust{thick = bthick, born = bborn, plate = pb, cont = bcont}
				if overrides(b_cr, a_cr) {
					force = SLAB*min(1, (t - aborn + 5)/50)*edge*dir
					append(&acc.seeds[.Slab], i32(c))
				} else {
					append(&acc.seeds[.Front], i32(c))
					force = SUCTION*edge*dir
					acc.slab[pa] += edge
					acc.slab_age[pa] = max(acc.slab_age[pa], t - bborn)
				}
			}
		case 2:
			force = RIDGE*edge*-dir
			if fr do append(&acc.seeds[.Ridge], i32(c))
		case 3:
			if fr do append(&acc.seeds[.Slip], i32(c))
		}
		acc.torque[pa] += linalg.cross(x, force)
	}
	}
}

@(private="file")
arc_ctx: struct {
	accepted: []i32,
	base:     int,
	t:        f32,
}

@(private="file")
gap_ctx: struct {
	todo:      []i32,
	fresh_qid: [MAX_PLATES]u16,
	born_val:  f32,
	upass:     u8,
	rec:       bool,
}

// Module-level flags for specialized step passes.
@(private="file") step_framed: bool
@(private="file") step_vol_u_parts: int
@(private="file")
Spread_Task :: struct {
	f:     Globe_Field,
	seeds: []i32,
	reach: f32,
	vis:   u16,
	score: int,
}
@(private="file") spread_tasks: [dynamic]Spread_Task

// One step of the history.
globe_step :: proc() {
	g := globe
	t := g.t + g.dt
	for &p, i in g.plates do if p.alive {
		p.quat = turning(p.spin, g.dt)
		p.turn = linalg.matrix3_from_quaternion_f32(p.quat)
		p.back = linalg.transpose(p.turn)
		g.turn_mat[i] = p.turn
		g.back_mat[i] = p.back
		g.plate_quat[i] = p.quat
		if !g.patch {
			g.back_splat[i] = {
				simd.f32x4(p.back[0, 0]), simd.f32x4(p.back[0, 1]), simd.f32x4(p.back[0, 2]),
				simd.f32x4(p.back[1, 0]), simd.f32x4(p.back[1, 1]), simd.f32x4(p.back[1, 2]),
				simd.f32x4(p.back[2, 0]), simd.f32x4(p.back[2, 1]), simd.f32x4(p.back[2, 2]),
			}
		}
	}
	// Advance planet's quaternion palette once per step (only ~500-2000 entries instead of 393,216 cells).
	if !g.patch {
		clear(&changes)
		for &qv, id in g.q_table {
			ow := g.q_owner[id]
			if g.plates[ow].alive do qv = g.plate_quat[ow]*qv
		}
	}
	// Volcanoes, hotspot tracks and the followed place ride the plate of the ground under them;
	// those carried out of a regional history leave it.
	if len(g.volcanoes) >= 2048 {
		crew_run_dyn(len(g.volcanoes), proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			plates := raw_data(g.plate)
			vols := raw_data(g.volcanoes)
			if g.patch {
				for idx in lo..<hi {
					v := &vols[idx]
					if !v.gone {
						v.at = g.turn_mat[plates[v.cell]]*v.at
						nc := patch_cell(v.at)
						v.cell = i32(nc)
						v.gone = nc < 0
					}
				}
			} else {
				for idx in lo..<hi {
					if idx + 8 < hi {
						if pv := &vols[idx + 8]; !pv.gone do intrinsics.prefetch_read_data(&plates[pv.cell], 3)
					}
					v := &vols[idx]
					if !v.gone {
						v.at = g.turn_mat[plates[v.cell]]*v.at
						v.cell = i32(cube_cell(v.at))
					}
				}
			}
			}
		})
	} else {
		plates := g.plate
		if g.patch {
			for &v in g.volcanoes do if !v.gone {
				v.at = g.turn_mat[plates[v.cell]]*v.at
				nc := patch_cell(v.at)
				v.cell = i32(nc)
				v.gone = nc < 0
			}
		} else {
			for &v in g.volcanoes do if !v.gone {
				v.at = g.turn_mat[plates[v.cell]]*v.at
				v.cell = i32(cube_cell(v.at))
			}
		}
	}

	// Which plates can reach each block, from where their cells move to.
	// Uniform 4x4 blocks on planet project their 4 corners in a single 4-wide SIMD cube_block_4 call,
	// and uniform 8x8 blocks on regional project 9 sample points (g.near[] provides a full block margin).
	crew.worker_mask_dirty = {}
	if g.patch {
		crew_run_dyn(len(g.masks), proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			w := crew_worker_id
			crew.worker_mask_dirty[w] = true
			wm := raw_data(crew.worker_masks[w])
			plates := raw_data(g.plate)
			centres := raw_data(g.centre)
			blocks := raw_data(g.block)
			for blk in lo..<hi {
				bj := blk/REGION_BN
				bi := blk%REGION_BN
				base := bj*REGION_B*REGION_N + bi*REGION_B
				p0 := plates[base]
				splat := u64(p0)*0x0101010101010101
				uniform := true
				for dy in 0..<8 {
					if (^u64)(&plates[base + dy*REGION_N])^ != splat {
						uniform = false
						break
					}
				}
				if uniform {
					tm := g.turn_mat[p0]
					half := p0 >> 6
					bit := u64(1) << (p0 & 63)
					pts := [9]int{
						base + 0*REGION_N + 0, base + 0*REGION_N + 4, base + 0*REGION_N + 7,
						base + 4*REGION_N + 0, base + 4*REGION_N + 4, base + 4*REGION_N + 7,
						base + 7*REGION_N + 0, base + 7*REGION_N + 4, base + 7*REGION_N + 7,
					}
					for pt in pts do if k := patch_cell(tm*centres[pt]); k >= 0 {
						wm[blocks[k]][half] |= bit
					}
				} else {
					for dy in 0..<8 {
						row := base + dy*REGION_N
						for dx in 0..<8 {
							c := row + dx
							p := plates[c]
							if k := patch_cell(g.turn_mat[p]*centres[c]); k >= 0 {
								wm[blocks[k]][p >> 6] |= u64(1) << (p & 63)
							}
						}
					}
				}
			}
			}
		})
	} else {
		mem.zero_slice(g.masks)
		crew_run_dyn(len(g.masks), proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			masks := raw_data(g.masks)
			plates := raw_data(g.plate)
			bcx := raw_data(g.block_cx)
			bcy := raw_data(g.block_cy)
			bcz := raw_data(g.block_cz)
			set_mask :: #force_inline proc(masks: [^][2]u64, b: int, half: u8, bit: u64) {
				#no_bounds_check {
				if (sync.atomic_load_explicit(&masks[b][half], .Relaxed) & bit) == 0 {
					sync.atomic_or_explicit(&masks[b][half], bit, .Relaxed)
				}
				}
			}
			for blk in lo..<hi {
				f := blk >> 12
				bj := (blk >> 6) & 63
				bi := blk & 63
				base := (f*GLOBE_N + bj*4)*GLOBE_N + bi*4
				p0 := plates[base]
				splat := u32(p0)*0x01010101
				if (^u32)(&plates[base])^ == splat &&
				   (^u32)(&plates[base + GLOBE_N])^ == splat &&
				   (^u32)(&plates[base + 2*GLOBE_N])^ == splat &&
				   (^u32)(&plates[base + 3*GLOBE_N])^ == splat {
					tm := g.turn_mat[p0]
					half := p0 >> 6
					bit := u64(1) << (p0 & 63)
					b0 := cube_block_4(tm, bcx[blk], bcy[blk], bcz[blk])
					set_mask(masks, b0[0], half, bit)
					if b0[1] != b0[0] do set_mask(masks, b0[1], half, bit)
					if b0[2] != b0[0] && b0[2] != b0[1] do set_mask(masks, b0[2], half, bit)
					if b0[3] != b0[0] && b0[3] != b0[1] && b0[3] != b0[2] do set_mask(masks, b0[3], half, bit)
				} else {
					// Collect distinct plates in this 4x4 boundary block (typically 2) and project
					// the block's 4 precomputed corners once per plate instead of 16 scalar projections!
					seen: [16]u8
					ns := 0
					for dy in 0..<4 {
						row := base + dy*GLOBE_N
						for dx in 0..<4 {
							p := plates[row + dx]
							found := false
							for m in 0..<ns do if seen[m] == p { found = true; break }
							if !found { seen[ns] = p; ns += 1 }
						}
					}
					vx, vy, vz := bcx[blk], bcy[blk], bcz[blk]
					for m in 0..<ns {
						p := seen[m]
						half := p >> 6
						bit := u64(1) << (p & 63)
						b0 := cube_block_4(g.turn_mat[p], vx, vy, vz)
						set_mask(masks, b0[0], half, bit)
						if b0[1] != b0[0] do set_mask(masks, b0[1], half, bit)
						if b0[2] != b0[0] && b0[2] != b0[1] do set_mask(masks, b0[2], half, bit)
						if b0[3] != b0[0] && b0[3] != b0[1] && b0[3] != b0[2] do set_mask(masks, b0[3], half, bit)
					}
				}
			}
			}
		})
	}
	n_blocks := len(g.masks)
	if g.patch {
		mem.zero_slice(g.masks)
		for w in 0..<crew.workers do if crew.worker_mask_dirty[w] {
			wm := crew.worker_masks[w][:n_blocks]
			for b in 0..<n_blocks {
				v := wm[b]
				if (v[0] | v[1]) != 0 {
					g.masks[b] |= v
					wm[b] = {}
				}
			}
		}
		for bj in 0..<REGION_BN do for bi in 0..<REGION_BN {
			b := bj*REGION_BN + bi
			// Max plate travel in REGION_DT=0.5 Myr is 160*0.5=80 km < 2 blocks (96 km).
			if bi <= 1 || bi >= REGION_BN - 2 || bj <= 1 || bj >= REGION_BN - 2 {
				g.block_reach[b] = g.reach
			} else {
				r: [2]u64
				for nb in g.near[b] do if nb >= 0 do r |= g.masks[nb]
				g.block_reach[b] = r
			}
		}
	} else {
		crew_run_dyn(n_blocks, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			masks := raw_data(g.masks)
			near := raw_data(g.near)
			breach := raw_data(g.block_reach)
			b := lo
			for b < hi {
				bi := b & 63
				bj := (b >> 6) & 63
				if bj > 0 && bj < 63 && bi > 0 && bi < 63 {
					run_end := min(b | 63, hi)
					vl := masks[b - 65] | masks[b - 1] | masks[b + 63]
					vm := masks[b - 64] | masks[b]     | masks[b + 64]
					for b < run_end {
						vr := masks[b - 63] | masks[b + 1] | masks[b + 65]
						breach[b] = vl | vm | vr
						vl, vm = vm, vr
						b += 1
					}
					continue
				}
				r: [2]u64
				for nb in near[b] do if nb >= 0 do r |= masks[nb]
				breach[b] = r
				b += 1
			}
			}
		})
	}

	// Each cell takes the crust that moved onto it.
	if g.patch {
		crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			gaps := &crew.dyn_gaps[id]
			sank_cells := &crew.dyn_sank[id]
			clear(gaps)
			clear(sank_cells)
			plates := raw_data(g.plate)
			conts := raw_data(g.cont)
			thicks := raw_data(g.thick)
			borns := raw_data(g.born)
			qs := raw_data(g.q)
			lifts := raw_data(g.lift)
			wents := raw_data(g.went)
			nplates := raw_data(g.next_plate)
			nconts := raw_data(g.next_cont)
			nthicks := raw_data(g.next_thick)
			nborns := raw_data(g.next_born)
			nqs := raw_data(g.next_q)
			nlifts := raw_data(g.next_lift)
			nwents := raw_data(g.next_went)
			srcs := raw_data(g.src)
			freshes := raw_data(g.fresh)
			sanks := raw_data(g.sank)
			centres := raw_data(g.centre)
			blocks := raw_data(g.block)
			breach := raw_data(g.block_reach)
			bounds := raw_data(g.bound)
			nbrs := raw_data(g.nbr)
			win := g.window
			east := g.east
			north := g.north
			half_side := f32(REGION_SIDE/2)
			c := lo
			for c < hi {
				blk := blocks[c]
				reach := breach[blk]
				r0, r1 := reach[0], reach[1]
				if (r1 == 0 && r0 != 0 && (r0 & (r0 - 1)) == 0) || (r0 == 0 && r1 != 0 && (r1 & (r1 - 1)) == 0) {
					p := int(intrinsics.count_trailing_zeros(r0)) if r0 != 0 else 64 + int(intrinsics.count_trailing_zeros(r1))
					up := u8(p)
					back := g.back_mat[p]
					pq := g.plate_quat[p]
					// Coalesce consecutive cells with the same single-plate block_reach.
					for c < hi && breach[blocks[c]] == reach {
						pt := back*centres[c]
						d := linalg.dot(pt, win)
						k := -1
						if d > 0 {
							q := pt/d - win
							u := (linalg.dot(q, east)*PLANET + half_side)/REGION_KM
							v := (-linalg.dot(q, north)*PLANET + half_side)/REGION_KM
							if u >= 0 && v >= 0 && u < REGION_N && v < REGION_N do k = int(v)*REGION_N + int(u)
						}
						if k >= 0 && plates[k] == up {
							nplates[c] = up
							nconts[c] = conts[k]
							nthicks[c] = thicks[k]
							nborns[c] = borns[k]
							nqs[c] = pq*qs[k]
							nlifts[c] = lifts[k]
							nwents[c] = wents[k]
							srcs[c] = i32(k)
						} else if k < 0 && p < MICRO {
							if cr, ok := planet_crust(inflow[p].back*centres[c], p); ok {
								nplates[c] = cr.plate
								nconts[c] = cr.cont
								nthicks[c] = cr.thick
								nborns[c] = cr.born
								nqs[c] = inflow[p].q*cr.q
								nlifts[c] = 0
								nwents[c] = 0
								srcs[c] = -2
							} else {
								nplates[c] = 255; nconts[c] = false; nthicks[c] = 0; nborns[c] = 0; nqs[c] = {}; nlifts[c] = 0; nwents[c] = 0
								srcs[c] = -1; freshes[c] = 255; append(gaps, i32(c))
							}
						} else {
							nplates[c] = 255; nconts[c] = false; nthicks[c] = 0; nborns[c] = 0; nqs[c] = {}; nlifts[c] = 0; nwents[c] = 0
							srcs[c] = -1; freshes[c] = 255; append(gaps, i32(c))
						}
						c += 1
					}
					continue
				}
				xc := centres[c]
				won, has, from := Crust{}, false, i32(-1)
				sank_p := u8(255)
				closing_done := false
				stack: f32
				for half in 0..<2 do for bits := reach[half]; bits != 0; bits &= bits - 1 {
					p := half*64 + int(intrinsics.count_trailing_zeros(bits))
					k := patch_cell(g.back_mat[p]*xc)
					cr: Crust
					if k >= 0 {
						if int(plates[k]) != p do continue
						cr = {q = g.plate_quat[p]*qs[k], thick = thicks[k], born = borns[k], lift = lifts[k], plate = u8(p), cont = conts[k], went = wents[k]}
					} else {   // into a regional history from the planet round it, as the planet stood when the planet's step began
						if p >= MICRO do continue
						ok: bool
						if cr, ok = planet_crust(inflow[p].back*xc, p); !ok do continue
						cr.q = inflow[p].q*cr.q
						k = -2
					}
					if !has {
						won, has, from = cr, true, i32(k)
					} else {
						if !closing_done {
							closing := bounds[c] == 1
							for n in nbrs[c][:4] do closing ||= bounds[n] == 1
							stack = STACK if closing else 0
							closing_done = true
						}
						if overrides(cr, won) {
							if !floats(won) do sank_p = won.plate
							if accretes(cr, won) do cr.plate = won.plate
							if floats(won) do cr.thick = min(cr.thick + stack*won.thick, 75)
							won, from = cr, i32(k)
						} else {
							if !floats(cr) do sank_p = cr.plate
							if accretes(won, cr) do won.plate = cr.plate
							if floats(cr) do won.thick = min(won.thick + stack*cr.thick, 75)
						}
					}
				}
				if sank_p != 255 { sanks[c] = sank_p; append(sank_cells, i32(c)) }
				srcs[c] = from
				if has {
					nplates[c] = won.plate
					nconts[c] = won.cont
					nthicks[c] = won.thick
					nborns[c] = won.born
					nqs[c] = won.q
					nlifts[c] = won.lift
					nwents[c] = won.went
				} else {
					nplates[c] = 255; nconts[c] = false; nthicks[c] = 0; nborns[c] = 0; nqs[c] = {}; nlifts[c] = 0; nwents[c] = 0
					freshes[c] = 255
					append(gaps, i32(c))
				}
				c += 1
			}
			}
		})
	} else {
		crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			gaps := &crew.dyn_gaps[id]
			sank_cells := &crew.dyn_sank[id]
			fixes := &crew.dyn_fixes[id]
			clear(gaps)
			clear(sank_cells)
			clear(fixes)
			rec := recording
			plates := raw_data(g.plate)
			conts := raw_data(g.cont)
			thicks := raw_data(g.thick)
			borns := raw_data(g.born)
			q_ids := raw_data(g.q_id)
			nplates := raw_data(g.next_plate)
			nconts := raw_data(g.next_cont)
			nthicks := raw_data(g.next_thick)
			nborns := raw_data(g.next_born)
			nq_ids := raw_data(g.next_q_id)
			centres := raw_data(g.centre)
			breach := raw_data(g.block_reach)
			bounds := raw_data(g.bound)
			nbrs := raw_data(g.nbr)
			srcs := raw_data(g.src)
			freshes := raw_data(g.fresh)
			sanks := raw_data(g.sank)
			// Coalesce consecutive 4x4 blocks on a row with identical block_reach and dispatch
			// 1-plate and 2-plate spans (~97% of planet) to zero-spill 4-wide SIMD handlers!
			c := lo
			for c < hi {
				f := c >> 16
				j := (c >> 8) & 255
				i := c & 255
				blk := (f*GLOBE_BN + (j >> 2))*GLOBE_BN + (i >> 2)
				row_end := min((c | 255) + 1, hi)
				end := min((c | 3) + 1, row_end)
				reach := breach[blk]
				nb := blk + 1
				for end < row_end && breach[nb] == reach {
					end = min(end + 4, row_end)
					nb += 1
				}
				r0, r1 := reach[0], reach[1]
				cnt := int(intrinsics.count_ones(r0)) + int(intrinsics.count_ones(r1))
				if cnt == 1 {
					p := int(intrinsics.count_trailing_zeros(r0)) if r0 != 0 else 64 + int(intrinsics.count_trailing_zeros(r1))
					advect_single_span(g, gaps, p, c, end)
					c = end
					continue
				} else if cnt == 2 {
					p0, p1: int
					if r0 != 0 && r1 == 0 {
						p0 = int(intrinsics.count_trailing_zeros(r0))
						p1 = int(intrinsics.count_trailing_zeros(r0 & (r0 - 1)))
					} else if r0 == 0 {
						p0 = 64 + int(intrinsics.count_trailing_zeros(r1))
						p1 = 64 + int(intrinsics.count_trailing_zeros(r1 & (r1 - 1)))
					} else {
						p0 = int(intrinsics.count_trailing_zeros(r0))
						p1 = 64 + int(intrinsics.count_trailing_zeros(r1))
					}
					advect_pair_span(g, gaps, sank_cells, fixes, p0, p1, c, end)
					c = end
					continue
				} else if cnt >= 3 && cnt <= 16 {
					advect_multi_span(g, gaps, sank_cells, fixes, reach, c, end)
					c = end
					continue
				}
				for ; c < end; c += 1 {
					xc := centres[c]
					won, has, from := Crust{}, false, i32(-1)
					won_qid := u16(0)
					accreted := false
					sank_p := u8(255)
					closing_done := false
					stack: f32
					for half in 0..<2 do for bits := reach[half]; bits != 0; bits &= bits - 1 {
						p := half*64 + int(intrinsics.count_trailing_zeros(bits))
						k := cube_cell(g.back_mat[p]*xc)
						if int(plates[k]) != p do continue
						cr := Crust{thick = thicks[k], born = borns[k], plate = u8(p), cont = conts[k]}
						cqid := q_ids[k]
						if !has {
							won, has, from, won_qid = cr, true, i32(k), cqid
						} else {
							if !closing_done {
								ci := c & 255
								cj := (c >> 8) & 255
								closing := bounds[c] == 1
								if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
									closing ||= bounds[c + 1] == 1 || bounds[c - 1] == 1 || bounds[c + GLOBE_N] == 1 || bounds[c - GLOBE_N] == 1
								} else {
									for n in nbrs[c][:4] do closing ||= bounds[n] == 1
								}
								stack = STACK if closing else 0
								closing_done = true
							}
							if overrides(cr, won) {
								if !floats(won) do sank_p = won.plate
								if accretes(cr, won) { cr.plate = won.plate; accreted = true } else { accreted = false }
								if floats(won) do cr.thick = min(cr.thick + stack*won.thick, 75)
								won, from, won_qid = cr, i32(k), cqid
							} else {
								if !floats(cr) do sank_p = cr.plate
								if accretes(won, cr) { won.plate = cr.plate; accreted = true }
								if floats(cr) do won.thick = min(won.thick + stack*cr.thick, 75)
							}
						}
					}
					if sank_p != 255 { sanks[c] = sank_p; append(sank_cells, i32(c)) }
					if rec do srcs[c] = from
					if has {
						nplates[c] = won.plate
						nconts[c] = won.cont
						nthicks[c] = won.thick
						nborns[c] = won.born
						nq_ids[c] = won_qid
						if accreted do append(fixes, Plate_Fix{i32(c), won.plate})
					} else {
						nplates[c] = 255
						nconts[c] = false
						nthicks[c] = 0
						nborns[c] = 0
						nq_ids[c] = 0
						freshes[c] = 255
						append(gaps, i32(c))
					}
				}
			}
			}
		})
		apply_q_fixes_list(g, g.next_q_id, crew.dyn_fixes[:])
	}

	// Collect gaps into active frontier list; ping-pong remaining unfilled cells across passes.
	total_gaps := 0
	for gs in crew.dyn_gaps do total_gaps += len(gs)
	gaps := make([dynamic]i32, 0, total_gaps, context.temp_allocator)
	for gs in crew.dyn_gaps do append(&gaps, ..gs[:])
	todo := make([dynamic]i32, 0, total_gaps, context.temp_allocator)
	next_todo := make([dynamic]i32, 0, total_gaps/2, context.temp_allocator)
	append(&todo, ..gaps[:])

	fresh_qid: [MAX_PLATES]i32 = -1
	if !g.patch && total_gaps > 0 {
		for ii in 0..<g.n_alive {
			pl := g.alive_plates[ii]
			qid := i32(len(g.q_table))
			append(&g.q_table, quaternion128(1))
			append(&g.q_owner, pl)
			fresh_qid[pl] = qid
			gap_ctx.fresh_qid[pl] = u16(qid)
		}
	}
	// Gaps fill with new ocean floor, from their edges inward, taking the plate most of their
	// neighbours have; the last filled, in the middle, is the ridge, and youngest. A gap of one cell
	// away from a spreading boundary is a hole the grid left, and takes its neighbour's crust.
	#no_bounds_check {
	freshes := raw_data(g.fresh)
	nplates := raw_data(g.next_plate)
	nconts := raw_data(g.next_cont)
	nthicks := raw_data(g.next_thick)
	nborns := raw_data(g.next_born)
	bounds := raw_data(g.bound)
	nbrs := raw_data(g.nbr)
	is_patch := g.patch
	rec := recording
	for pass in 1..<32 {
		clear(&next_todo)
		upass := u8(pass)
		born_val := t - g.dt*max(0.1, 1 - 0.25*f32(pass - 1))
		if !is_patch && len(todo) >= 512 {
			gap_ctx.todo = todo[:]
			gap_ctx.born_val = born_val
			gap_ctx.upass = upass
			gap_ctx.rec = rec
			crew_run_parts(8, len(todo), proc(id, lo, hi: int) {
				#no_bounds_check {
				g := globe
				td := raw_data(gap_ctx.todo)
				upass := gap_ctx.upass
				born_val := gap_ctx.born_val
				rec := gap_ctx.rec
				freshes := raw_data(g.fresh)
				nplates := raw_data(g.next_plate)
				nconts := raw_data(g.next_cont)
				nthicks := raw_data(g.next_thick)
				nborns := raw_data(g.next_born)
				nq_ids := raw_data(g.next_q_id)
				bounds := raw_data(g.bound)
				nbrs := raw_data(g.nbr)
				nt := &crew.dyn_vents[id]
				fl := &crew.dyn_vents[8 + id]
				clear(nt)
				clear(fl)
				for idx in lo..<hi {
					c := td[idx]
					votes: [4]u8
					counts: [4]u8
					n := 0
					nb4: [4]i32
					ci, cj := int(c) & 255, (int(c) >> 8) & 255
					nb8_reg := ci > 0 && ci < 255 && cj > 0 && cj < 255
					if nb8_reg {
						nb4 = {c + 1, c - 1, c + GLOBE_N, c - GLOBE_N}
					} else {
						nb := nbrs[c]
						nb4 = {nb[0], nb[1], nb[2], nb[3]}
					}
					for k in nb4 do if freshes[k] < upass {
						p := nplates[k]
						found := false
						for i in 0..<n do if votes[i] == p { counts[i] += 1; found = true }
						if !found { votes[n], counts[n] = p, 1; n += 1 }
					}
					if n == 0 { append(nt, c); continue }
					best := 0
					for i in 1..<n do if counts[i] > counts[best] || counts[i] == counts[best] && votes[i] < votes[best] do best = i
					bp := votes[best]
					nthicks[c] = 7
					nborns[c] = born_val
					nplates[c] = bp
					nconts[c] = false
					nq_ids[c] = gap_ctx.fresh_qid[bp]
					append(fl, c)
					spreading := upass > 1 || bounds[c] == 2
					if !spreading {
						if nb8_reg {
							spreading = bounds[c + 1] == 2 || bounds[c - 1] == 2 || bounds[c + GLOBE_N] == 2 || bounds[c - GLOBE_N] == 2 ||
							            bounds[c + GLOBE_N + 1] == 2 || bounds[c + GLOBE_N - 1] == 2 || bounds[c - GLOBE_N + 1] == 2 || bounds[c - GLOBE_N - 1] == 2
						} else {
							for nb in nbrs[c] do spreading ||= bounds[nb] == 2
						}
					}
					if !spreading do for k in nb4 do if freshes[k] == 0 && nplates[k] == bp {
						nthicks[c] = nthicks[k]
						nborns[c] = nborns[k]
						nplates[c] = nplates[k]
						nconts[c] = nconts[k]
						nq_ids[c] = nq_ids[k]
						if rec do g.src[c] = g.src[k]
						break
					}
				}
				}
			})
			for id in 0..<8 {
				for c in crew.dyn_vents[8 + id] do freshes[c] = upass
				append(&next_todo, ..crew.dyn_vents[id][:])
			}
			if len(next_todo) == 0 do break
			todo, next_todo = next_todo, todo
			continue
		}
		for c in todo {
			votes: [4]u8
			counts: [4]u8
			n := 0
			nb4: [4]i32
			nb8_reg := false
			if !is_patch {
				ci, cj := int(c) & 255, (int(c) >> 8) & 255
				if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
					nb4 = {c + 1, c - 1, c + GLOBE_N, c - GLOBE_N}
					nb8_reg = true
				} else {
					nb := nbrs[c]
					nb4 = {nb[0], nb[1], nb[2], nb[3]}
				}
			} else {
				nb := nbrs[c]
				nb4 = {nb[0], nb[1], nb[2], nb[3]}
			}
			for k in nb4 do if freshes[k] < upass {
				p := nplates[k]
				found := false
				for i in 0..<n do if votes[i] == p { counts[i] += 1; found = true }
				if !found { votes[n], counts[n] = p, 1; n += 1 }
			}
			if n == 0 { append(&next_todo, c); continue }
			best := 0
			for i in 1..<n do if counts[i] > counts[best] || counts[i] == counts[best] && votes[i] < votes[best] do best = i
			bp := votes[best]
			nthicks[c] = 7
			nborns[c] = born_val
			nplates[c] = bp
			nconts[c] = false
			if is_patch {
				g.next_q[c] = quaternion128(1)
				g.next_lift[c] = 0
				g.next_went[c] = 0
			} else {
				qid := fresh_qid[bp]
				if qid < 0 {
					qid = i32(len(g.q_table))
					append(&g.q_table, quaternion128(1))
					append(&g.q_owner, bp)
					fresh_qid[bp] = qid
				}
				g.next_q_id[c] = u16(qid)
			}
			freshes[c] = upass
			spreading := pass > 1 || bounds[c] == 2
			if !spreading {
				if nb8_reg {
					spreading = bounds[c + 1] == 2 || bounds[c - 1] == 2 || bounds[c + GLOBE_N] == 2 || bounds[c - GLOBE_N] == 2 ||
					            bounds[c + GLOBE_N + 1] == 2 || bounds[c + GLOBE_N - 1] == 2 || bounds[c - GLOBE_N + 1] == 2 || bounds[c - GLOBE_N - 1] == 2
				} else {
					for nb in nbrs[c] do spreading ||= bounds[nb] == 2
				}
			}
			if !spreading do for k in nb4 do if freshes[k] == 0 && nplates[k] == bp {
				nthicks[c] = nthicks[k]
				nborns[c] = nborns[k]
				nplates[c] = nplates[k]
				nconts[c] = nconts[k]
				if is_patch {
					g.next_q[c] = g.next_q[k]
					g.next_lift[c] = g.next_lift[k]
					g.next_went[c] = g.next_went[k]
					g.src[c] = g.src[k]
				} else {
					g.next_q_id[c] = g.next_q_id[k]
					if rec do g.src[c] = g.src[k]
				}
				break
			}
		}
		if len(next_todo) == 0 do break
		todo, next_todo = next_todo, todo
	}
	// Reset g.fresh back to 0 only for the gap cells we dirtied (~1% of grid).
	for c in gaps do freshes[c] = 0
	}

	// A cell whose neighbours nearly all ride another plate joins it: the grid's ragged edges and
	// stray single cells would otherwise lengthen every boundary.
	// Fused with globe_measure (accumulates area, centre, cont, drag into accounts[id] in exact order).
	if g.patch {
		crew_run(g.n_cells, proc(id, lo, hi: int) {
			g := globe
			a := &crew.accounts[id]
			a.area, a.cont, a.centre, a.cont_centre = {}, {}, {}, {}
			out_p := g.plate
			conts := g.next_cont
			centres := g.centre
			areas := g.area
			for c in lo..<hi {
				pl := rounded(c)
				out_p[c] = pl
				x, s := centres[c], areas[c]
				a.area[pl] += s
				a.centre[pl] += x*s
				if conts[c] { a.cont[pl] += s; a.cont_centre[pl] += x*s }
			}
		})
	} else {
		crew_run(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			a := &crew.accounts[id]
			a.area, a.cont, a.centre, a.cont_centre, a.drag = {}, {}, {}, {}, {}
			clear(&a.fixes)
			in_p := raw_data(g.next_plate)
			out_p := raw_data(g.plate)
			conts := raw_data(g.next_cont)
			xyza := raw_data(g.cell_xyza)
			nbrs := raw_data(g.nbr)
			ALL16 :: bit_set[0..=15]{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
			cur_p := u8(255)
			ar, kr: f32
			acc_c, acc_kc, acc_d1, acc_d2: simd.f32x4
			switch_plate :: #force_inline proc(a: ^Account, new_p: u8, cur_p: ^u8, ar, kr: ^f32, acc_c, acc_kc, acc_d1, acc_d2: ^simd.f32x4) {
				if new_p == cur_p^ do return
				if old := cur_p^; old != 255 {
					a.area[old], a.cont[old] = ar^, kr^
					a.centre[old] = {simd.extract(acc_c^, 0), simd.extract(acc_c^, 1), simd.extract(acc_c^, 2)}
					a.cont_centre[old] = {simd.extract(acc_kc^, 0), simd.extract(acc_kc^, 1), simd.extract(acc_kc^, 2)}
					a.drag[old] = {simd.extract(acc_d1^, 0), simd.extract(acc_d1^, 1), simd.extract(acc_d1^, 2), simd.extract(acc_d1^, 3), simd.extract(acc_d2^, 0), simd.extract(acc_d2^, 1)}
				}
				cur_p^ = new_p
				ar^, kr^ = a.area[new_p], a.cont[new_p]
				cr, kcr := a.centre[new_p], a.cont_centre[new_p]
				dp := a.drag[new_p]
				acc_c^ = simd.f32x4{cr.x, cr.y, cr.z, 0}
				acc_kc^ = simd.f32x4{kcr.x, kcr.y, kcr.z, 0}
				acc_d1^ = simd.f32x4{dp[0], dp[1], dp[2], dp[3]}
				acc_d2^ = simd.f32x4{dp[4], dp[5], 0, 0}
			}
			c := lo
			for c < hi {
				i := c & 255
				j := (c >> 8) & 255
				if j > 0 && j < 255 && i >= 1 && i <= 239 && c + 16 <= hi {
					pc := in_p[c]
					p16 := simd.u8x16(pc)
					eq := simd.lanes_eq((^simd.u8x16)(&in_p[c - 1])^, p16) &
					      simd.lanes_eq((^simd.u8x16)(&in_p[c + 1])^, p16) &
					      simd.lanes_eq((^simd.u8x16)(&in_p[c - GLOBE_N - 1])^, p16) &
					      simd.lanes_eq((^simd.u8x16)(&in_p[c - GLOBE_N + 1])^, p16) &
					      simd.lanes_eq((^simd.u8x16)(&in_p[c + GLOBE_N - 1])^, p16) &
					      simd.lanes_eq((^simd.u8x16)(&in_p[c + GLOBE_N + 1])^, p16)
					if simd.extract_msbs(eq) == ALL16 {
						switch_plate(a, pc, &cur_p, &ar, &kr, &acc_c, &acc_kc, &acc_d1, &acc_d2)
						(^simd.u8x16)(&out_p[c])^ = p16
						c_lo := (^u64)(&conts[c])^
						c_hi := (^u64)(&conts[c + 8])^
						if (c_lo | c_hi) == 0 {
							#unroll for k in 0..<16 {
								measure_accum_cell(xyza[c + k], false, &ar, &acc_c, &kr, &acc_kc, &acc_d1, &acc_d2)
							}
						} else if (c_lo & c_hi) == 0x0101010101010101 {
							#unroll for k in 0..<16 {
								measure_accum_cell(xyza[c + k], true, &ar, &acc_c, &kr, &acc_kc, &acc_d1, &acc_d2)
							}
						} else {
							for k in 0..<16 {
								measure_accum_cell(xyza[c + k], conts[c + k], &ar, &acc_c, &kr, &acc_kc, &acc_d1, &acc_d2)
							}
						}
						c += 16
						continue
					}
				}
				if j > 0 && j < 255 && i >= 1 && i <= 247 && c + 8 <= hi {
					pc := in_p[c]
					splat := u64(pc)*0x0101010101010101
					if (^u64)(&in_p[c - 1])^ == splat && (^u64)(&in_p[c + 1])^ == splat &&
					   (^u64)(&in_p[c - GLOBE_N - 1])^ == splat && (^u64)(&in_p[c - GLOBE_N + 1])^ == splat &&
					   (^u64)(&in_p[c + GLOBE_N - 1])^ == splat && (^u64)(&in_p[c + GLOBE_N + 1])^ == splat {
						switch_plate(a, pc, &cur_p, &ar, &kr, &acc_c, &acc_kc, &acc_d1, &acc_d2)
						(^u64)(&out_p[c])^ = splat
						c_bits := (^u64)(&conts[c])^
						if c_bits == 0 {
							#unroll for k in 0..<8 {
								measure_accum_cell(xyza[c + k], false, &ar, &acc_c, &kr, &acc_kc, &acc_d1, &acc_d2)
							}
						} else if c_bits == 0x0101010101010101 {
							#unroll for k in 0..<8 {
								measure_accum_cell(xyza[c + k], true, &ar, &acc_c, &kr, &acc_kc, &acc_d1, &acc_d2)
							}
						} else {
							for k in 0..<8 {
								measure_accum_cell(xyza[c + k], conts[c + k], &ar, &acc_c, &kr, &acc_kc, &acc_d1, &acc_d2)
							}
						}
						c += 8
						continue
					}
				}
				pc := in_p[c]
				pl := pc
				if i > 0 && i < 255 && j > 0 && j < 255 {
					p0, p1, p2, p3 := in_p[c + 1], in_p[c - 1], in_p[c + GLOBE_N], in_p[c - GLOBE_N]
					p4, p5, p6, p7 := in_p[c + GLOBE_N + 1], in_p[c + GLOBE_N - 1], in_p[c - GLOBE_N + 1], in_p[c - GLOBE_N - 1]
					own := int(p0 == pc) + int(p1 == pc) + int(p2 == pc) + int(p3 == pc) +
					       int(p4 == pc) + int(p5 == pc) + int(p6 == pc) + int(p7 == pc)
					if own <= 3 {
						n4 := [4]u8{p0, p1, p2, p3}
						for q in n4 {
							same := int(p0 == q) + int(p1 == q) + int(p2 == q) + int(p3 == q) +
							        int(p4 == q) + int(p5 == q) + int(p6 == q) + int(p7 == q)
							if same >= 5 { pl = q; break }
						}
					}
				} else {
					nb := nbrs[c]
					own := int(in_p[nb[0]] == pc) + int(in_p[nb[1]] == pc) + int(in_p[nb[2]] == pc) + int(in_p[nb[3]] == pc) +
					       int(in_p[nb[4]] == pc) + int(in_p[nb[5]] == pc) + int(in_p[nb[6]] == pc) + int(in_p[nb[7]] == pc)
					if own <= 3 {
						for m in 0..<4 {
							q := in_p[nb[m]]
							same := int(in_p[nb[0]] == q) + int(in_p[nb[1]] == q) + int(in_p[nb[2]] == q) + int(in_p[nb[3]] == q) +
							        int(in_p[nb[4]] == q) + int(in_p[nb[5]] == q) + int(in_p[nb[6]] == q) + int(in_p[nb[7]] == q)
							if same >= 5 { pl = q; break }
						}
					}
				}
				out_p[c] = pl
				if pl != pc do append(&a.fixes, Plate_Fix{i32(c), pl})
				switch_plate(a, pl, &cur_p, &ar, &kr, &acc_c, &acc_kc, &acc_d1, &acc_d2)
				measure_accum_cell(xyza[c], conts[c], &ar, &acc_c, &kr, &acc_kc, &acc_d1, &acc_d2)
				c += 1
			}
			if cur_p != 255 {
				a.area[cur_p], a.cont[cur_p] = ar, kr
				a.centre[cur_p] = {simd.extract(acc_c, 0), simd.extract(acc_c, 1), simd.extract(acc_c, 2)}
				a.cont_centre[cur_p] = {simd.extract(acc_kc, 0), simd.extract(acc_kc, 1), simd.extract(acc_kc, 2)}
				a.drag[cur_p] = {simd.extract(acc_d1, 0), simd.extract(acc_d1, 1), simd.extract(acc_d1, 2), simd.extract(acc_d1, 3), simd.extract(acc_d2, 0), simd.extract(acc_d2, 1)}
			}
			}
		})
	}
	// Swap SoA crust buffers (g.plate already holds the smoothed new plates!).
	g.cont, g.next_cont = g.next_cont, g.cont
	g.thick, g.next_thick = g.next_thick, g.thick
	g.born, g.next_born = g.next_born, g.born
	if g.patch {
		g.q, g.next_q = g.next_q, g.q
		g.lift, g.next_lift = g.next_lift, g.lift
		g.went, g.next_went = g.next_went, g.went
	} else {
		g.q_id, g.next_q_id = g.next_q_id, g.q_id
		apply_q_fixes(g, g.q_id)
		if len(g.q_table) > 8192 do q_palette_compact(g)
	}
	g.t = t
	// --plates-why: keep where each cell's crust came from, or follow the crust along what was kept.
	if recording do append(&trace_steps, slice.clone(g.src))
	if tracing {
		append(&trace_steps, nil)
		if c := trace_path[len(trace_steps)]; c >= 0 do followed = g.centre[c]
	}
	measure_reduce(g)
	has_sliver := false
	if !g.patch {
		min_area := 30*g.area[0]
		for &p in g.plates do if p.alive && p.area < min_area { has_sliver = true; break }
	}
	// When no sliver plate needs plates_tidy() and we have >= 2048 volcanoes on planet,
	// fuse vol_u into bound's idle Wave-2 threads (10 bound parts + 6 vol_u parts = 16 parts) for 0 ms wall cost!
	fuse_vol_u := !g.patch && !has_sliver && len(g.volcanoes) >= 2048
	step_vol_u_parts = 0
	if !fuse_vol_u {
		if len(g.volcanoes) >= 2048 {
			step_vol_u_parts = DYN_PARTS
			crew_run_dyn(len(g.volcanoes), proc(id, lo, hi: int) {
				#no_bounds_check {
				g := globe
				sanks := raw_data(g.sank)
				plates := raw_data(g.plate)
				vols := raw_data(g.volcanoes)
				live := &crew.dyn_live_arc[id]
				clear(live)
				gt := g.t
				dt2 := 2*g.dt
				for idx in lo..<hi {
					if idx + 8 < hi {
						if pv := &vols[idx + 8]; !pv.gone {
							intrinsics.prefetch_read_data(&sanks[pv.cell], 3)
							intrinsics.prefetch_read_data(&plates[pv.cell], 3)
						}
					}
					v := &vols[idx]
					if !v.gone {
						c := v.cell
						if sanks[c] == v.plate {
							v.gone = true
						} else {
							v.plate = plates[c]
							if v.arc && gt - v.last < dt2 do append(live, c)
						}
					}
				}
				}
			})
		} else {
			for &v in g.volcanoes do if !v.gone {
				c := v.cell
				if g.sank[c] == v.plate { v.gone = true } else { v.plate = g.plate[c] }
			}
		}
		for scs in crew.dyn_sank do for c in scs do g.sank[c] = 255
		if has_sliver do plates_tidy()
	}

	// The fields every step needs, and at the final step (or while tracing) the rest, which only name settings.
	framed := t > -g.dt/2 || tracing
	step_framed = framed

	// Boundaries, by how the plates move across them, and the forces on each plate's edges.
	// Uses u16 stamp invalidation (zero g.dist fills!) and direct interior offsets.
	if g.patch {
		crew_run(g.n_cells, proc(id, lo, hi: int) {
			g := globe
			t := g.t
			fr := step_framed
			acc := &crew.accounts[id]
			acc.torque, acc.slab, acc.slab_age, acc.old_margin = {}, {}, {}, {}
			stride := g.n_alive
			nn := stride*stride
			resize_dynamic_array(&acc.tally, nn)
			mem.zero_slice(acc.tally[:])
			for f in Globe_Field do clear(&acc.seeds[f])
			edge := g.cell_km
			plates := g.plate
			conts := g.cont
			thicks := g.thick
			borns := g.born
			centres := g.centre
			nbrs := g.nbr
			bounds := g.bound
			wents := g.went
			setbacks := g.setback
			incomings := g.incoming
			pslot := g.plate_slot
			for c in lo..<hi {
				pa := plates[c]
				nb := nbrs[c]
				was := bounds[c]
				bounds[c] = 0
				inc := f32(1e4)
				down: f32
				if plates[nb[0]] != pa || plates[nb[1]] != pa || plates[nb[2]] != pa || plates[nb[3]] != pa {
					acont := conts[c]
					athick := thicks[c]
					aborn := borns[c]
					afloats := acont || athick > BUOYANT
					x := centres[c]
					va := velocity(int(pa), x)
					for j in 0..<4 {
						n := nb[j]
						pb := plates[n]
						if pb == pa do continue
						dir := toward(c, pb)
						dir = linalg.normalize(dir - linalg.dot(dir, x)*x)
						rel := va - velocity(int(pb), x)
						speed := linalg.length(rel)
						closing := linalg.dot(rel, dir)
						kind: u8 = 0 if speed < 3 else 1 if closing > (0.2 if was == 1 else 0.5)*speed else 2 if closing < -0.5*speed else 3
						if kind != 0 && (bounds[c] == 0 || kind < bounds[c]) do bounds[c] = kind
						bcont := conts[n]
						bthick := thicks[n]
						bborn := borns[n]
						bfloats := bcont || bthick > BUOYANT
						if kind == 1 && afloats == bfloats && pa < pb {
							acc.tally[int(pslot[pa])*stride + int(pslot[pb])] += (1 if aborn > bborn else -1) if !afloats else (1 if athick >= bthick else -1)
						}
						force: [3]f32
						switch kind {
						case 1:
							if afloats && bfloats {
								force = -COLLIDE*edge*closing/50*dir
								if fr do append(&acc.seeds[.Smash], i32(c))
							} else {
								a_cr := Crust{thick = athick, born = aborn, plate = pa, cont = acont}
								b_cr := Crust{thick = bthick, born = bborn, plate = pb, cont = bcont}
								if overrides(b_cr, a_cr) {
									force = SLAB*min(1, (t - aborn + 5)/50)*edge*dir
									append(&acc.seeds[.Slab], i32(c))
								} else {
									inc, down = min(inc, t - bborn), max(down, closing)
									force = SUCTION*edge*dir
									acc.slab[pa] += edge
									acc.slab_age[pa] = max(acc.slab_age[pa], t - bborn)
								}
							}
						case 2:
							force = RIDGE*edge*-dir
							if fr do append(&acc.seeds[.Ridge], i32(c))
						case 3:
							if fr do append(&acc.seeds[.Slip], i32(c))
						}
						acc.torque[pa] += linalg.cross(x, force)
					}
				}
				incomings[c] = inc
				if down > 0 || wents[c] > 0 {
					w := u16(clamp(f32(wents[c]) + (down if down > 0 else -SLAB_GOES)*g.dt, 0, 60000))
					wents[c] = w
					if down > 0 && f32(w) >= setbacks[c] do append(&acc.seeds[.Front], i32(c))
				}
				if conts[c] {
					for j in 0..<4 {
						n := nb[j]
						if plates[n] == pa && !conts[n] {
							if fr do append(&acc.seeds[.Margin], i32(c))
							acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[n])
							break
						}
					}
				}
			}
		})
	} else {
		VOL_U_FUSED :: 6
		total_parts := CREW + (VOL_U_FUSED if fuse_vol_u else 0)
		if fuse_vol_u do step_vol_u_parts = VOL_U_FUSED
		crew_run_parts(total_parts, total_parts, proc(id, _, _: int) {
			g := globe
			if id >= CREW {
				// Fused vol_u running on idle Wave-2 threads while bound chunks 8..9 finish!
				#no_bounds_check {
				vid := id - CREW
				nv := len(g.volcanoes)
				vlo := nv*vid/VOL_U_FUSED
				vhi := nv*(vid + 1)/VOL_U_FUSED
				sanks := raw_data(g.sank)
				plates := raw_data(g.plate)
				vols := raw_data(g.volcanoes)
				live := &crew.dyn_live_arc[vid]
				clear(live)
				gt := g.t
				dt2 := 2*g.dt
				for idx in vlo..<vhi {
					if idx + 8 < vhi {
						if pv := &vols[idx + 8]; !pv.gone {
							intrinsics.prefetch_read_data(&sanks[pv.cell], 3)
							intrinsics.prefetch_read_data(&plates[pv.cell], 3)
						}
					}
					v := &vols[idx]
					if !v.gone {
						c := v.cell
						if sanks[c] == v.plate {
							v.gone = true
						} else {
							v.plate = plates[c]
							if v.arc && gt - v.last < dt2 do append(live, c)
						}
					}
				}
				}
				return
			}
			lo := g.n_cells*id/CREW
			hi := g.n_cells*(id + 1)/CREW
			t := g.t
			fr := step_framed
			acc := &crew.accounts[id]
			acc.torque, acc.slab, acc.slab_age, acc.old_margin = {}, {}, {}, {}
			stride := g.n_alive
			nn := stride*stride
			resize_dynamic_array(&acc.tally, nn)
			resize_dynamic_array(&acc.contact, nn)
			resize_dynamic_array(&acc.border, nn)
			resize_dynamic_array(&acc.quiet, nn)
			mem.zero_slice(acc.tally[:])
			mem.zero_slice(acc.contact[:])
			mem.zero_slice(acc.border[:])
			mem.zero_slice(acc.quiet[:])
			for f in Globe_Field do clear(&acc.seeds[f])
			edge := g.cell_km
			plates := raw_data(g.plate)
			conts := raw_data(g.cont)
			borns := raw_data(g.born)
			nbrs := raw_data(g.nbr)
			bounds := raw_data(g.bound)
			ALL16 :: bit_set[0..=15]{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
			ones16 := simd.u8x16(1)
			#no_bounds_check {
			c := lo
			for c < hi {
				ci, cj := c & 255, (c >> 8) & 255
				// Fast 16-cell interior skip: separate plate uniformity from continent coast check!
				if cj > 0 && cj < 255 && ci >= 1 && ci <= 239 && c + 16 <= hi {
					pa := plates[c]
					p16 := simd.u8x16(pa)
					eq_p := simd.lanes_eq((^simd.u8x16)(&plates[c - 1])^, p16) &
					        simd.lanes_eq((^simd.u8x16)(&plates[c + 1])^, p16) &
					        simd.lanes_eq((^simd.u8x16)(&plates[c - GLOBE_N])^, p16) &
					        simd.lanes_eq((^simd.u8x16)(&plates[c + GLOBE_N])^, p16)
					if simd.extract_msbs(eq_p) == ALL16 {
						if ((^u64)(&bounds[c])^ | (^u64)(&bounds[c + 8])^) != 0 {
							(^u64)(&bounds[c])^ = 0
							(^u64)(&bounds[c + 8])^ = 0
						}
						c_lo := (^u64)(&conts[c])^
						c_hi := (^u64)(&conts[c + 8])^
						if (c_lo | c_hi) == 0 {
							c += 16
							continue
						}
						if (c_lo & c_hi) == 0x0101010101010101 {
							all_c := (^simd.u8x16)(&conts[c - 1])^ & (^simd.u8x16)(&conts[c + 1])^ &
							         (^simd.u8x16)(&conts[c - GLOBE_N])^ & (^simd.u8x16)(&conts[c + GLOBE_N])^
							if simd.extract_msbs(simd.lanes_eq(all_c, ones16)) == ALL16 {
								c += 16
								continue
							}
						}
						// Interior plate coast: only check margin on continental cells (plates already proven == pa!).
						for m in 0..<16 {
							cm := c + m
							if conts[cm] {
								if !conts[cm + 1] {
									if fr do append(&acc.seeds[.Margin], i32(cm))
									acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[cm + 1])
								} else if !conts[cm - 1] {
									if fr do append(&acc.seeds[.Margin], i32(cm))
									acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[cm - 1])
								} else if !conts[cm + GLOBE_N] {
									if fr do append(&acc.seeds[.Margin], i32(cm))
									acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[cm + GLOBE_N])
								} else if !conts[cm - GLOBE_N] {
									if fr do append(&acc.seeds[.Margin], i32(cm))
									acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[cm - GLOBE_N])
								}
							}
						}
						c += 16
						continue
					}
				}
				pa := plates[c]
				if bounds[c] != 0 do bounds[c] = 0
				n0, n1, n2, n3: i32
				if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
					ic := i32(c)
					n0, n1, n2, n3 = ic + 1, ic - 1, ic + GLOBE_N, ic - GLOBE_N
				} else {
					nb := nbrs[c]
					n0, n1, n2, n3 = nb[0], nb[1], nb[2], nb[3]
				}
				if plates[n0] != pa || plates[n1] != pa || plates[n2] != pa || plates[n3] != pa {
					bound_planet_edge(g, acc, c, pa, n0, n1, n2, n3, t, edge, fr, stride)
				}
				if conts[c] {
					if plates[n0] == pa && !conts[n0] {
						if fr do append(&acc.seeds[.Margin], i32(c))
						acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[n0])
					} else if plates[n1] == pa && !conts[n1] {
						if fr do append(&acc.seeds[.Margin], i32(c))
						acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[n1])
					} else if plates[n2] == pa && !conts[n2] {
						if fr do append(&acc.seeds[.Margin], i32(c))
						acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[n2])
					} else if plates[n3] == pa && !conts[n3] {
						if fr do append(&acc.seeds[.Margin], i32(c))
						acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[n3])
					}
				}
				c += 1
			}
			}
		})
		if fuse_vol_u {
			for scs in crew.dyn_sank do for c in scs do g.sank[c] = 255
		}
	}
	seeds: [Globe_Field][dynamic]i32
	for f in Globe_Field do if f != .Height && (framed || f == .Slab || f == .Front || f == .Spot) do seeds[f] = make([dynamic]i32, context.temp_allocator)
	n_alive := g.n_alive
	for &acc in crew.accounts {
		for ii in 0..<n_alive {
			i := int(g.alive_plates[ii])
			p := &g.plates[i]
			p.torque += acc.torque[i]
			p.slab += acc.slab[i]
			p.slab_age, p.old_margin = max(p.slab_age, acc.slab_age[i]), max(p.old_margin, acc.old_margin[i])
		}
		if g.patch {
			for ii in 0..<n_alive {
				i := int(g.alive_plates[ii])
				row := ii*n_alive
				for jj in ii + 1..<n_alive {
					j := int(g.alive_plates[jj])
					g.tally[i][j] += acc.tally[row + jj]
				}
			}
		} else {
			for ii in 0..<n_alive {
				i := int(g.alive_plates[ii])
				row := ii*n_alive
				for jj in ii + 1..<n_alive {
					j := int(g.alive_plates[jj])
					idx := row + jj
					g.tally[i][j] += acc.tally[idx]
					g.contact[i][j] += acc.contact[idx]
					g.border[i][j] += acc.border[idx]
					g.quiet[i][j] += acc.quiet[idx]
				}
			}
		}
		for f in Globe_Field do if f != .Height && (framed || f == .Slab || f == .Front || f == .Spot) do append(&seeds[f], ..acc.seeds[f][:])
	}
	// Collisions that last become sutures: the smaller plate joins the larger.
	pair_list: [MAX_PLATES]u8
	n_pair := 0
	for half in 0..<2 do for bits := g.pair_active[half]; bits != 0; bits &= bits - 1 {
		pair_list[n_pair] = u8(half*64 + int(intrinsics.count_trailing_zeros(bits)))
		n_pair += 1
	}
	next_pair_active: [2]u64
	for ii in 0..<n_pair {
		i := int(pair_list[ii])
		if g.plates[i].alive do next_pair_active[i >> 6] |= u64(1) << u64(i & 63)
	}
	merged_suture := false
	for ii in 0..<n_pair {
		i := int(pair_list[ii])
		for jj in ii + 1..<n_pair {
			j := int(pair_list[jj])
			if g.tally[i][j] != 0 {
				if g.polarity[i][j] == 0 do g.polarity[i][j] = 1 if g.tally[i][j] > 0 else -1
				g.apart[i][j] = 0
			} else if g.apart[i][j] += g.dt; g.apart[i][j] >= 10 {
				g.polarity[i][j] = 0
			}
			g.tally[i][j] = 0
			if !g.patch {
				g.smashed[i][j] = g.smashed[i][j] + g.dt if g.contact[i][j] >= MERGE_LENGTH && g.contact[i][j] >= MERGE_SHARE*g.border[i][j] else 0
				g.stilled[i][j] = g.stilled[i][j] + g.dt if g.border[i][j] >= 500 && g.quiet[i][j] >= 0.9*g.border[i][j] else 0
				g.contact[i][j], g.border[i][j], g.quiet[i][j] = 0, 0, 0
				if g.stilled[i][j] >= STILL_AFTER && g.plates[i].alive && g.plates[j].alive {
					if g.plates[i].area >= g.plates[j].area { plate_merge(j, i, "a boundary stops moving and two plates become one") } else { plate_merge(i, j, "a boundary stops moving and two plates become one") }
					merged_suture = true
					continue
				}
				if g.smashed[i][j] >= MERGE_AFTER && g.plates[i].alive && g.plates[j].alive {
					if g.plates[i].area >= g.plates[j].area { plate_merge(j, i, "two plates collide and join") } else { plate_merge(i, j, "two plates collide and join") }
					merged_suture = true
					continue
				}
			}
			if g.polarity[i][j] != 0 || g.smashed[i][j] != 0 || g.stilled[i][j] != 0 {
				next_pair_active[i >> 6] |= u64(1) << u64(i & 63)
				next_pair_active[j >> 6] |= u64(1) << u64(j & 63)
			}
		}
	}
	g.pair_active = next_pair_active
	if merged_suture do rebuild_alive(g)

	// Parallelize spread across BOTH active fields AND disjoint plates (since spread never crosses a plate boundary!).
	reach := [Globe_Field]f32{.Slab = 150, .Front = 700 if framed else ARC_FRONT[1] + ARC_HALF + 20, .Ridge = 250, .Smash = 400, .Slip = 100, .Spot = 400, .Margin = 300, .Height = 0}
	for h in g.hotspots do if t >= h.from && t < h.until do if c := cell_of(h.at); c >= 0 do append(&seeds[.Spot], i32(c))
	clear(&spread_tasks)
	if !g.patch {
		mem.zero_slice(g.slab_blk)
		mem.zero_slice(g.spot_blk)
	}
	for w in 0..<crew.workers do clear(&crew.spread_vents[w])
	all_fields := [7]Globe_Field{.Front, .Spot, .Slab, .Smash, .Margin, .Ridge, .Slip}
	active_fields := all_fields[:7 if framed else 3]
	plates_arr := g.plate
	for f in active_fields {
		if g.exp_gen[f] >= 2000 {
			mem.zero_slice(g.df[f])
			g.exp_gen[f] = 0
		}
		g.exp_gen[f] += 1
		vis := g.exp_gen[f]*4
		fseeds := seeds[f][:]
		if len(fseeds) == 0 do continue
		// Count seeds per plate to partition into disjoint per-plate slices in exact order.
		counts: [MAX_PLATES]int
		for s in fseeds do counts[plates_arr[s]] += 1
		offsets: [MAX_PLATES]int
		cur := 0
		for ii in 0..<g.n_alive {
			pl := g.alive_plates[ii]
			offsets[pl] = cur
			cur += counts[pl]
		}
		buf := make([]i32, cur, context.temp_allocator)
		pos := offsets
		for s in fseeds {
			pl := plates_arr[s]
			buf[pos[pl]] = s
			pos[pl] += 1
		}
		r_int := int(reach[f])
		for ii in 0..<g.n_alive {
			pl := g.alive_plates[ii]
			if cnt := counts[pl]; cnt > 0 {
				append(&spread_tasks, Spread_Task{f = f, seeds = buf[offsets[pl]:offsets[pl] + cnt], reach = reach[f], vis = vis, score = cnt*r_int})
			}
		}
	}
	// Longest tasks first so all 8 workers finish evenly.
	for i in 1..<len(spread_tasks) {
		key := spread_tasks[i]
		j := i - 1
		for j >= 0 && spread_tasks[j].score < key.score {
			spread_tasks[j + 1] = spread_tasks[j]
			j -= 1
		}
		spread_tasks[j + 1] = key
	}
	// Pre-stamp existing live arc volcanoes into active_stamp BEFORE spread_plate so .Front spread
	// can filter out ~98% of already-covered vent cells in parallel!
	g.active_gen += 1
	agen := g.active_gen
	astamp := g.active_stamp
	live: [dynamic][3]f32
	if g.patch {
		live = make([dynamic][3]f32, context.temp_allocator)
		for v in g.volcanoes do if v.arc && !v.gone && t - v.last < 2*g.dt {
			astamp[v.cell] = agen
			append(&live, v.at)
		}
	} else if step_vol_u_parts > 0 {
		for idx in 0..<step_vol_u_parts do for vc in crew.dyn_live_arc[idx] do astamp[vc] = agen
	} else {
		for v in g.volcanoes do if v.arc && !v.gone && t - v.last < 2*g.dt {
			astamp[v.cell] = agen
		}
	}
	if len(spread_tasks) > 0 {
		crew_run_parts(len(spread_tasks), len(spread_tasks), proc(id, lo, hi: int) {
			task := spread_tasks[id]
			spread_plate(task.f, task.seeds, task.reach, task.vis, task.f == .Front)
		})
	}

	// Arcs: Front offset, thickening, and live-vent pre-filtering were fused into .Front spread_plate!
	// Only candidate vent cells remain; sort them to preserve exact ascending cell order.
	total_vents := 0
	for w in 0..<crew.workers do total_vents += len(crew.spread_vents[w])
	all_vents := make([dynamic]i32, 0, total_vents, context.temp_allocator)
	for w in 0..<crew.workers do append(&all_vents, ..crew.spread_vents[w][:])
	bucket_sort_i32(all_vents[:])
	if g.patch {
		for ci in all_vents {
			c := int(ci)
			near := astamp[c] == agen
			apart := math.lerp(VENT_APART[0], VENT_APART[1], hash01(ci, 4, world_seed + 78))
			apart_r := apart/PLANET
			apart2 := apart_r*apart_r*1.00001
			xc := g.centre[c]
			for v in live {
				diff := v - xc
				if diff.x*diff.x + diff.y*diff.y + diff.z*diff.z < apart2 && km(v, xc) < apart {
					near = true
					break
				}
			}
			if !near {
				jitter := linalg.normalize(g.centre[c] + (g.cell_km/PLANET)*0.4*[3]f32{hash01(ci, 1, world_seed) - 0.5, hash01(ci, 2, world_seed) - 0.5, hash01(ci, 3, world_seed) - 0.5})
				vc := cell_of(jitter)
				append(&g.volcanoes, Volcano{at = jitter, plate = g.plate[c], arc = true, spot = -1, born = t, last = t, most = math.lerp(ARC_TOP[0], ARC_TOP[1], hash01(ci, i32(t), world_seed + 41)), cell = i32(vc)})
				astamp[c] = agen
				append(&live, jitter)
			}
		}
	} else {
		accepted := make([dynamic]i32, 0, len(all_vents), context.temp_allocator)
		#no_bounds_check {
		ast := raw_data(astamp)
		nbrs := raw_data(g.nbr)
		for ci in all_vents {
			c := int(ci)
			if ast[c] == agen do continue
			i, j := c & 255, (c >> 8) & 255
			near: bool
			if i > 0 && i < 255 && j > 0 && j < 255 {
				near = ast[c + 1] == agen || ast[c - 1] == agen || ast[c + GLOBE_N] == agen || ast[c - GLOBE_N] == agen ||
				       ast[c + GLOBE_N + 1] == agen || ast[c + GLOBE_N - 1] == agen || ast[c - GLOBE_N + 1] == agen || ast[c - GLOBE_N - 1] == agen
			} else {
				for n in nbrs[c] do near ||= ast[n] == agen
			}
			if !near {
				ast[c] = agen
				append(&accepted, ci)
			}
		}
		}
		if len(accepted) > 0 {
			base := len(g.volcanoes)
			resize_dynamic_array(&g.volcanoes, base + len(accepted))
			if len(accepted) >= 128 {
				arc_ctx = {accepted = accepted[:], base = base, t = t}
				parts := min(crew.workers, len(accepted)/32)
				crew_run_parts(parts, len(accepted), proc(id, lo, hi: int) {
					#no_bounds_check {
					g := globe
					acc := raw_data(arc_ctx.accepted)
					base := arc_ctx.base
					t := arc_ctx.t
					vols := raw_data(g.volcanoes)
					centres := raw_data(g.centre)
					plates := raw_data(g.plate)
					scale := (g.cell_km/PLANET)*0.4
					ws := world_seed
					it := i32(t)
					for idx in lo..<hi {
						ci := acc[idx]
						c := int(ci)
						jitter := linalg.normalize(centres[c] + scale*[3]f32{hash01(ci, 1, ws) - 0.5, hash01(ci, 2, ws) - 0.5, hash01(ci, 3, ws) - 0.5})
						vc := cube_cell(jitter)
						vols[base + idx] = Volcano{at = jitter, plate = plates[c], arc = true, spot = -1, born = t, last = t, most = math.lerp(ARC_TOP[0], ARC_TOP[1], hash01(ci, it, ws + 41)), cell = i32(vc)}
					}
					}
				})
			} else {
				#no_bounds_check {
				vols := raw_data(g.volcanoes)
				centres := raw_data(g.centre)
				plates := raw_data(g.plate)
				scale := (g.cell_km/PLANET)*0.4
				ws := world_seed
				it := i32(t)
				for ci, idx in accepted {
					c := int(ci)
					jitter := linalg.normalize(centres[c] + scale*[3]f32{hash01(ci, 1, ws) - 0.5, hash01(ci, 2, ws) - 0.5, hash01(ci, 3, ws) - 0.5})
					vc := cube_cell(jitter)
					vols[base + idx] = Volcano{at = jitter, plate = plates[c], arc = true, spot = -1, born = t, last = t, most = math.lerp(ARC_TOP[0], ARC_TOP[1], hash01(ci, it, ws + 41)), cell = i32(vc)}
				}
				}
			}
		}
	}
	// Hotspots build a volcano wherever the plate over them has carried the last one a spacing away.
	for &h, k in g.hotspots do if t >= h.from && t < h.until {
		if h.last >= 0 && !g.volcanoes[h.last].gone && km(g.volcanoes[h.last].at, h.at) < HOTSPOT_SPACING {
			v := &g.volcanoes[h.last]
			v.built, v.last = min(v.built + h.build*g.dt, v.most), t
			continue
		}
		c := cell_of(h.at)
		if c < 0 do continue   // outside a regional history
		p := g.plate[c]
		path := km(g.turn_mat[p]*h.at, h.at)
		n := clamp(int(path/HOTSPOT_SPACING), 1, 6)
		for i in 0..<n {   // spaced along the path the plate moved over it this step, the oldest carried farthest
			share := f32(n - i)/f32(n)
			at := linalg.normalize(linalg.lerp(h.at, g.turn_mat[p]*h.at, share))
			vc := cell_of(at)
			append(&g.volcanoes, Volcano{at = at, plate = p, spot = i16(k), born = t - g.dt*share, last = t, built = min(h.build*g.dt/f32(n), h.most), most = h.most, gone = vc < 0, cell = i32(vc)})
		}
		h.last = len(g.volcanoes) - 1
	}

	// The ground: crust floating, a trench pressed down before each overriding plate, a swell over
	// each hotspot; also folds sea_level() f64 histogram binning into the same parallel pass on planet!
	if g.patch {
		crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			gt := g.t
			thicks := raw_data(g.thick)
			conts := raw_data(g.cont)
			borns := raw_data(g.born)
			sdf := raw_data(g.df[.Slab])
			pdf := raw_data(g.df[.Spot])
			svis_sh := u32(g.exp_gen[.Slab]*4) << SPREAD_SHIFT
			pvis_sh := u32(g.exp_gen[.Spot]*4) << SPREAD_SHIFT
			hs := raw_data(g.h)
			CACHE_N :: 1024
			cache_key: [CACHE_N]u32 = 0xFFFFFFFF
			cache_val: [CACHE_N]f32
			for c in lo..<hi {
				th := thicks[c]
				cn := conts[c]
				if !cn && th > MATURE { cn = true; conts[c] = true }
				h: f32
				if cn {
					h = (th - FLOATS)*(152 if th > FLOATS else 217)
				} else {
					a := max(gt - borns[c], 0)
					depth: f32
					if a < 20 {
						depth = 2600 + 365*math.sqrt(a)
					} else {
						bits := transmute(u32)a
						slot := (bits*0x9E3779B1) >> 22
						if cache_key[slot] == bits {
							depth = cache_val[slot]
						} else {
							depth = 5651 - 2473*math.exp(-0.0278*a)
							cache_key[slot] = bits
							cache_val[slot] = depth
						}
					}
					h = -depth + (th - 7)*217
				}
				if sv := sdf[c]; sv.tag >= svis_sh && sv.dist < 150 do h -= 2500*(1 - sv.dist/150)
				if pv := pdf[c]; pv.tag >= pvis_sh && pv.dist < 400 do h += 900*(1 - pv.dist/400)
				hs[c] = outer_lift(c, h)
			}
			}
		})
	} else {
		crew_run_parts(SEA_PARTS, g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			gt := g.t
			thicks := raw_data(g.thick)
			conts := raw_data(g.cont)
			borns := raw_data(g.born)
			sdf := raw_data(g.df[.Slab])
			pdf := raw_data(g.df[.Spot])
			sblk := raw_data(g.slab_blk)
			pblk := raw_data(g.spot_blk)
			svis_sh := u32(g.exp_gen[.Slab]*4) << SPREAD_SHIFT
			pvis_sh := u32(g.exp_gen[.Spot]*4) << SPREAD_SHIFT
			hs := raw_data(g.h)
			areas := raw_data(g.area)
			crew.sea_bins[id] = {}
			bins := raw_data(crew.sea_bins[id][:])
			wid := crew_worker_id
			cache_key := raw_data(crew.ocean_cache_key[wid][:])
			cache_val := raw_data(crew.ocean_cache_val[wid][:])
			BIN :: 20
			LO :: -12000
			gt4 := simd.f32x4(gt)
			zero4 := simd.f32x4(0)
			floats4 := simd.f32x4(FLOATS)
			c152_4 := simd.f32x4(152)
			c217_4 := simd.f32x4(217)
			c7_4 := simd.f32x4(7)
			mature4 := simd.f32x4(MATURE)
			c20_4 := simd.f32x4(20)
			lo4 := simd.f32x4(LO)
			bin4 := simd.f32x4(BIN)
			inv20_4 := simd.f32x4(0.05)
			zero_i4 := simd.i32x4(0)
			max_b4 := simd.i32x4(SEA_BINS - 1)
			NONE4 :: bit_set[0..=3]{}
			ALL4 :: bit_set[0..=3]{0, 1, 2, 3}
			// Exact f32 truncation int((h - LO) / 20.0) without divps: since f32(0.05) > 1/20,
			// q = trunc(x * 0.05) is either exact or 1 too high (when f32(q)*20 > x).
			div20_bin4 :: #force_inline proc(h4, lo4, inv20_4, bin4: simd.f32x4, zero_i4, max_b4: simd.i32x4) -> [4]i32 {
				x4 := h4 - lo4
				q4 := simd.i32x4(x4*inv20_4)
				q4 += transmute(simd.i32x4)simd.lanes_gt(simd.f32x4(q4)*bin4, x4)
				return simd.to_array(simd.clamp(q4, zero_i4, max_b4))
			}
			c := lo
			for c < hi {
				blk_end := min((c | 63) + 1, hi)
				bi := c >> 6
				has_slab := sblk[bi] != 0
				has_spot := pblk[bi] != 0
				for c < blk_end {
					if c + 4 <= blk_end {
						cb4 := (^u32)(&conts[c])^
						if cb4 == 0x01010101 {
							th4 := (^simd.f32x4)(&thicks[c])^
							h4 := (th4 - floats4)*simd.select(simd.lanes_gt(th4, floats4), c152_4, c217_4)
							if has_slab || has_spot {
								ha := simd.to_array(h4)
								if has_slab {
									#unroll for m in 0..<4 do if sv := sdf[c + m]; sv.tag >= svis_sh && sv.dist < 150 do ha[m] -= 2500*(1 - sv.dist/150)
								}
								if has_spot {
									#unroll for m in 0..<4 do if pv := pdf[c + m]; pv.tag >= pvis_sh && pv.dist < 400 do ha[m] += 900*(1 - pv.dist/400)
								}
								h4 = simd.from_array(ha)
							}
							(^simd.f32x4)(&hs[c])^ = h4
							b4 := div20_bin4(h4, lo4, inv20_4, bin4, zero_i4, max_b4)
							if b4[0] == b4[1] && b4[0] == b4[2] && b4[0] == b4[3] {
								bins[b4[0]] += ((f64(areas[c]) + f64(areas[c + 1])) + f64(areas[c + 2])) + f64(areas[c + 3])
							} else {
								bins[b4[0]] += f64(areas[c])
								bins[b4[1]] += f64(areas[c + 1])
								bins[b4[2]] += f64(areas[c + 2])
								bins[b4[3]] += f64(areas[c + 3])
							}
							c += 4
							continue
						} else if cb4 == 0 {
							th4 := (^simd.f32x4)(&thicks[c])^
							if simd.extract_msbs(simd.lanes_gt(th4, mature4)) == NONE4 {
								a4 := simd.max(gt4 - (^simd.f32x4)(&borns[c])^, zero4)
								ge20 := simd.extract_msbs(simd.lanes_ge(a4, c20_4))
								depth4: simd.f32x4
								if ge20 == ALL4 {
									aa := simd.to_array(a4)
									if aa[0] == aa[1] && aa[0] == aa[2] && aa[0] == aa[3] {
										a0 := aa[0]
										bits := transmute(u32)a0
										slot := (bits*0x9E3779B1) >> 21
										d0: f32
										if cache_key[slot] == bits {
											d0 = cache_val[slot]
										} else {
											d0 = 5651 - 2473*math.exp(-0.0278*a0)
											cache_key[slot] = bits
											cache_val[slot] = d0
										}
										depth4 = simd.f32x4(d0)
									} else {
										da: [4]f32
										#unroll for m in 0..<4 {
											am := aa[m]
											bits := transmute(u32)am
											slot := (bits*0x9E3779B1) >> 21
											if cache_key[slot] == bits {
												da[m] = cache_val[slot]
											} else {
												d := 5651 - 2473*math.exp(-0.0278*am)
												cache_key[slot] = bits
												cache_val[slot] = d
												da[m] = d
											}
										}
										depth4 = simd.from_array(da)
									}
								} else if ge20 == NONE4 {
									depth4 = simd.f32x4(2600) + simd.f32x4(365)*simd.sqrt(a4)
								} else {
									aa := simd.to_array(a4)
									da: [4]f32
									#unroll for m in 0..<4 {
										am := aa[m]
										if am < 20 {
											da[m] = 2600 + 365*math.sqrt(am)
										} else {
											bits := transmute(u32)am
											slot := (bits*0x9E3779B1) >> 21
											if cache_key[slot] == bits {
												da[m] = cache_val[slot]
											} else {
												d := 5651 - 2473*math.exp(-0.0278*am)
												cache_key[slot] = bits
												cache_val[slot] = d
												da[m] = d
											}
										}
									}
									depth4 = simd.from_array(da)
								}
								h4 := -depth4 + (th4 - c7_4)*c217_4
								if has_slab || has_spot {
									ha := simd.to_array(h4)
									if has_slab {
										#unroll for m in 0..<4 do if sv := sdf[c + m]; sv.tag >= svis_sh && sv.dist < 150 do ha[m] -= 2500*(1 - sv.dist/150)
									}
									if has_spot {
										#unroll for m in 0..<4 do if pv := pdf[c + m]; pv.tag >= pvis_sh && pv.dist < 400 do ha[m] += 900*(1 - pv.dist/400)
									}
									h4 = simd.from_array(ha)
								}
								(^simd.f32x4)(&hs[c])^ = h4
								b4 := div20_bin4(h4, lo4, inv20_4, bin4, zero_i4, max_b4)
								if b4[0] == b4[1] && b4[0] == b4[2] && b4[0] == b4[3] {
									bins[b4[0]] += ((f64(areas[c]) + f64(areas[c + 1])) + f64(areas[c + 2])) + f64(areas[c + 3])
								} else {
									bins[b4[0]] += f64(areas[c])
									bins[b4[1]] += f64(areas[c + 1])
									bins[b4[2]] += f64(areas[c + 2])
									bins[b4[3]] += f64(areas[c + 3])
								}
								c += 4
								continue
							}
						}
					}
					th := thicks[c]
					cn := conts[c]
					if !cn && th > MATURE {
						cn = true
						conts[c] = true
						sync.atomic_store_explicit(&g.measure_dirty, 1, .Relaxed)
					}
					h: f32
					if cn {
						h = (th - FLOATS)*(152 if th > FLOATS else 217)
					} else {
						a := max(gt - borns[c], 0)
						depth: f32
						if a < 20 {
							depth = 2600 + 365*math.sqrt(a)
						} else {
							bits := transmute(u32)a
							slot := (bits*0x9E3779B1) >> 21
							if cache_key[slot] == bits {
								depth = cache_val[slot]
							} else {
								depth = 5651 - 2473*math.exp(-0.0278*a)
								cache_key[slot] = bits
								cache_val[slot] = depth
							}
						}
						h = -depth + (th - 7)*217
					}
					if has_slab {
						if sv := sdf[c]; sv.tag >= svis_sh && sv.dist < 150 do h -= 2500*(1 - sv.dist/150)
					}
					if has_spot {
						if pv := pdf[c]; pv.tag >= pvis_sh && pv.dist < 400 do h += 900*(1 - pv.dist/400)
					}
					hs[c] = h
					x := h - LO
					bi_s := int(x*0.05)
					if f32(bi_s*BIN) > x do bi_s -= 1
					bins[clamp(bi_s, 0, SEA_BINS - 1)] += f64(areas[c])
					c += 1
				}
			}
			}
		})
		total_bins: [SEA_BINS]f64
		for p in 0..<SEA_PARTS do for b in 0..<SEA_BINS do total_bins[b] += crew.sea_bins[p][b]
		g.sea = sea_level_from_bins(&total_bins)
	}

	// Each cell over the sea loses what wears off it, high ground fast and low plains hardly at all,
	// and each cell under the sea takes its share of what its neighbours lost; thickened continent
	// spreads into its thinner neighbours. Uses regular interior offsets (zero g.nbr reads on 98.4% of cells).
	if g.patch {
		crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
			g := globe
			sea := g.sea
			dt := g.dt
			hs := g.h
			thicks := g.thick
			worns := g.worn
			flows := g.flow
			for c in lo..<hi {
				worns[c] = 0
				if over := hs[c] - sea; over > 0 do worns[c] = min(max(over - LOWLAND, 0)/152*dt/WEAR*min(1, over/1500), thicks[c] - 7)
				flows[c] = flow(c)
			}
		})
		crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
			g := globe
			sea := g.sea
			hs := g.h
			thicks := g.thick
			worns := g.worn
			flows := g.flow
			nbrs := g.nbr
			areas := g.area
			for c in lo..<hi {
				thicks[c] += flows[c] - worns[c]
				if hs[c] >= sea do continue
				for k in nbrs[c][:4] do if worns[k] > 0 {
					lows := 0
					for n in nbrs[k][:4] do lows += int(hs[n] < sea)
					thicks[c] += worns[k]*areas[k]/areas[c]/f32(lows)
				}
			}
		})
		// A regional history's finer cells spread thickened crust as often as it takes to spread it as far.
		// Precompute compact neighbor list for continental cells once, then double-buffer across parallel passes!
		extra := int(math.round(CELL_KM*CELL_KM/DT/(g.cell_km*g.cell_km/g.dt))) - 1
		if extra > 0 {
			cont_cells := make([dynamic]Region_Flow_Cell, 0, g.n_cells/2, context.temp_allocator)
			#no_bounds_check {
			plates := raw_data(g.plate)
			conts := raw_data(g.cont)
			nbrs := raw_data(g.nbr)
			for c in 0..<g.n_cells do if conts[c] {
				pc := plates[c]
				nb := nbrs[c]
				fc := Region_Flow_Cell{c = i32(c)}
				for j in 0..<4 {
					n := nb[j]
					if plates[n] == pc && conts[n] {
						fc.nb[fc.cnt] = n
						fc.cnt += 1
					}
				}
				if fc.cnt > 0 do append(&cont_cells, fc)
			}
			}
			if len(cont_cells) > 0 {
				copy(g.next_thick, g.thick)
				rflow_ctx = {cells = cont_cells[:], slump = SLUMP*g.cell_km/CELL_KM}
				for _ in 0..<extra {
					crew_run_dyn(len(cont_cells), proc(id, lo, hi: int) {
						#no_bounds_check {
						g := globe
						ccs := raw_data(rflow_ctx.cells)
						slump := rflow_ctx.slump
						src := raw_data(g.thick)
						dst := raw_data(g.next_thick)
						for idx in lo..<hi {
							fc := ccs[idx]
							tc := src[fc.c]
							f: f32
							if fc.cnt == 4 {
								if d := src[fc.nb[0]] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) }
								if d := src[fc.nb[1]] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) }
								if d := src[fc.nb[2]] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) }
								if d := src[fc.nb[3]] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) }
							} else {
								for j in 0..<fc.cnt {
									if d := src[fc.nb[j]] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) }
								}
							}
							dst[fc.c] = tc + f if f != 0 else tc
						}
						}
					})
					g.thick, g.next_thick = g.next_thick, g.thick
				}
			}
		}
	} else {
		// Pass 1 (parallel): 4-wide SIMD ocean/continent wear & flow writing directly to g.next_thick;
		// coastal cliff cells write worns[k] = w and mark 64-cell sea_blk for parallel Pass 2 deposits!
		crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			cliffs := &crew.dyn_cliffs[id]
			clear(cliffs)
			sea := g.sea
			dt := g.dt
			hs := raw_data(g.h)
			thicks := raw_data(g.thick)
			nthicks := raw_data(g.next_thick)
			worns := raw_data(g.worn)
			sea_bits := raw_data(g.sea_bits)
			plates := raw_data(g.plate)
			conts := raw_data(g.cont)
			nbrs := raw_data(g.nbr)
			slump := SLUMP*g.cell_km/CELL_KM
			sea4 := simd.f32x4(sea)
			low4 := simd.f32x4(LOWLAND)
			slump4 := simd.f32x4(slump)
			neg_slump4 := simd.f32x4(-slump)
			flow4 := simd.f32x4(FLOW)
			zero4 := simd.f32x4(0)
			one4 := simd.f32x4(1)
			dt4 := simd.f32x4(dt)
			c152_4 := simd.f32x4(152)
			wear4 := simd.f32x4(WEAR)
			c1500_4 := simd.f32x4(1500)
			c7_4 := simd.f32x4(7)
			ALL4 :: bit_set[0..=3]{0, 1, 2, 3}
			NONE4 :: bit_set[0..=3]{}
			c := lo
			for c < hi {
				if c + 8 <= hi && (^u64)(&conts[c])^ == 0 {
					o0 := (^simd.f32x4)(&hs[c])^ - sea4
					o1 := (^simd.f32x4)(&hs[c + 4])^ - sea4
					if simd.extract_msbs(simd.lanes_le(o0, low4) & simd.lanes_le(o1, low4)) == ALL4 {
						(^simd.f32x4)(&nthicks[c])^ = (^simd.f32x4)(&thicks[c])^
						(^simd.f32x4)(&nthicks[c + 4])^ = (^simd.f32x4)(&thicks[c + 4])^
						c += 8
						continue
					}
				}
				if c + 4 <= hi {
					cb4 := (^u32)(&conts[c])^
					if cb4 == 0 {
						over4 := (^simd.f32x4)(&hs[c])^ - sea4
						if simd.extract_msbs(simd.lanes_le(over4, low4)) == ALL4 {
							(^simd.f32x4)(&nthicks[c])^ = (^simd.f32x4)(&thicks[c])^
							c += 4
							continue
						}
					} else if cb4 == 0x01010101 {
						ci, cj := c & 255, (c >> 8) & 255
						if ci >= 1 && ci <= 251 && cj >= 1 && cj <= 254 {
							tc4 := (^simd.f32x4)(&thicks[c])^
							d0 := (^simd.f32x4)(&thicks[c + 1])^ - tc4
							d1 := (^simd.f32x4)(&thicks[c - 1])^ - tc4
							d2 := (^simd.f32x4)(&thicks[c + GLOBE_N])^ - tc4
							d3 := (^simd.f32x4)(&thicks[c - GLOBE_N])^ - tc4
							flat := simd.lanes_le(simd_abs4(d0), slump4) &
							        simd.lanes_le(simd_abs4(d1), slump4) &
							        simd.lanes_le(simd_abs4(d2), slump4) &
							        simd.lanes_le(simd_abs4(d3), slump4)
							is_flat := simd.extract_msbs(flat) == ALL4
							pc4 := u32(plates[c])*0x01010101
							uniform_nb := !is_flat &&
							              (^u32)(&plates[c])^ == pc4 && (^u32)(&plates[c - 1])^ == pc4 && (^u32)(&plates[c + 1])^ == pc4 &&
							              (^u32)(&plates[c - GLOBE_N])^ == pc4 && (^u32)(&plates[c + GLOBE_N])^ == pc4 &&
							              (^u32)(&conts[c - 1])^ == 0x01010101 && (^u32)(&conts[c + 1])^ == 0x01010101 &&
							              (^u32)(&conts[c - GLOBE_N])^ == 0x01010101 && (^u32)(&conts[c + GLOBE_N])^ == 0x01010101
							if is_flat || uniform_nb {
								f4 := zero4
								if uniform_nb {
									f4 = simd.select(simd.lanes_gt(d0, slump4), flow4*(d0 - slump4), simd.select(simd.lanes_lt(d0, neg_slump4), flow4*(d0 + slump4), zero4))
									f4 += simd.select(simd.lanes_gt(d1, slump4), flow4*(d1 - slump4), simd.select(simd.lanes_lt(d1, neg_slump4), flow4*(d1 + slump4), zero4))
									f4 += simd.select(simd.lanes_gt(d2, slump4), flow4*(d2 - slump4), simd.select(simd.lanes_lt(d2, neg_slump4), flow4*(d2 + slump4), zero4))
									f4 += simd.select(simd.lanes_gt(d3, slump4), flow4*(d3 - slump4), simd.select(simd.lanes_lt(d3, neg_slump4), flow4*(d3 + slump4), zero4))
								}
								over4 := (^simd.f32x4)(&hs[c])^ - sea4
								mask_over := simd.lanes_gt(over4, low4)
								if simd.extract_msbs(mask_over) == NONE4 {
									(^simd.f32x4)(&nthicks[c])^ = tc4 + f4
									c += 4
									continue
								}
								w4 := simd.min((((over4 - low4)/c152_4)*dt4)/wear4*simd.min(one4, over4/c1500_4), tc4 - c7_4)
								w4 = simd.select(mask_over, w4, zero4)
								(^simd.f32x4)(&nthicks[c])^ = tc4 + (f4 - w4)
								wpos := simd.lanes_gt(w4, zero4)
								if simd.extract_msbs(wpos) != NONE4 {
									if ci >= 2 && ci <= 250 && cj >= 2 && cj <= 253 {
										sea_nb := simd.lanes_lt((^simd.f32x4)(&hs[c + 1])^, sea4) |
										          simd.lanes_lt((^simd.f32x4)(&hs[c - 1])^, sea4) |
										          simd.lanes_lt((^simd.f32x4)(&hs[c + GLOBE_N])^, sea4) |
										          simd.lanes_lt((^simd.f32x4)(&hs[c - GLOBE_N])^, sea4)
										cmask := simd.extract_msbs(wpos & sea_nb)
										if cmask != NONE4 {
											wa := simd.to_array(w4)
											for m in 0..<4 do if m in cmask {
												cm := c + m
												worns[cm] = wa[m]
												append(cliffs, i32(cm))
												if hs[cm + 1] < sea do mark_bit(sea_bits, i32(cm + 1))
												if hs[cm - 1] < sea do mark_bit(sea_bits, i32(cm - 1))
												if hs[cm + GLOBE_N] < sea do mark_bit(sea_bits, i32(cm + GLOBE_N))
												if hs[cm - GLOBE_N] < sea do mark_bit(sea_bits, i32(cm - GLOBE_N))
											}
										}
									} else {
										wa := simd.to_array(w4)
										for m in 0..<4 do if wa[m] > 0 {
											cm := c + m
											has_sea := false
											for n in nbrs[cm] do if hs[n] < sea { has_sea = true; mark_bit(sea_bits, n) }
											if has_sea { worns[cm] = wa[m]; append(cliffs, i32(cm)) }
										}
									}
								}
								c += 4
								continue
							}
						}
					}
				}
				tc := thicks[c]
				w: f32
				if over := hs[c] - sea; over > LOWLAND {
					w = min((over - LOWLAND)/152*dt/WEAR*min(1, over/1500), tc - 7)
				}
				f: f32
				ci, cj := c & 255, (c >> 8) & 255
				interior := ci > 0 && ci < 255 && cj > 0 && cj < 255
				if conts[c] {
					pc := plates[c]
					if interior {
						if n := c + 1;       plates[n] == pc && conts[n] { if d := thicks[n] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) } }
						if n := c - 1;       plates[n] == pc && conts[n] { if d := thicks[n] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) } }
						if n := c + GLOBE_N; plates[n] == pc && conts[n] { if d := thicks[n] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) } }
						if n := c - GLOBE_N; plates[n] == pc && conts[n] { if d := thicks[n] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) } }
					} else {
						for n in nbrs[c][:4] do if plates[n] == pc && conts[n] {
							if d := thicks[n] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) }
						}
					}
				}
				delta := f - w
				nthicks[c] = tc + delta if delta != 0 else tc
				if w > 0 {
					has_sea := false
					if ci > 1 && ci < 254 && cj > 1 && cj < 254 {
						if hs[c + 1] < sea { has_sea = true; mark_bit(sea_bits, i32(c + 1)) }
						if hs[c - 1] < sea { has_sea = true; mark_bit(sea_bits, i32(c - 1)) }
						if hs[c + GLOBE_N] < sea { has_sea = true; mark_bit(sea_bits, i32(c + GLOBE_N)) }
						if hs[c - GLOBE_N] < sea { has_sea = true; mark_bit(sea_bits, i32(c - GLOBE_N)) }
					} else {
						for n in nbrs[c] do if hs[n] < sea { has_sea = true; mark_bit(sea_bits, n) }
					}
					if has_sea { worns[c] = w; append(cliffs, i32(c)) }
				}
				c += 1
			}
			}
		})
		g.thick, g.next_thick = g.next_thick, g.thick
		// Pass 2 (parallel): coastal deposits ONLY on exact marked coastal sea cells (49 KB bitset, self-clearing!).
		crew_run_dyn(len(g.sea_bits), proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			sea_bits := raw_data(g.sea_bits)
			hs := raw_data(g.h)
			worns := raw_data(g.worn)
			thicks := raw_data(g.thick)
			areas := raw_data(g.area)
			nbrs := raw_data(g.nbr)
			sea := g.sea
			for bi in lo..<hi {
				bits := sea_bits[bi]
				if bits == 0 do continue
				sea_bits[bi] = 0
				c_base := bi << 6
				for ; bits != 0; bits &= bits - 1 {
					cm := c_base + int(intrinsics.count_trailing_zeros(bits))
					ci, cj := cm & 255, (cm >> 8) & 255
					nb4: [4]i32
					if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
						ic := i32(cm)
						nb4 = {ic + 1, ic - 1, ic + GLOBE_N, ic - GLOBE_N}
					} else {
						nb := nbrs[cm]
						nb4 = {nb[0], nb[1], nb[2], nb[3]}
					}
					for k in nb4 do if wk := worns[k]; wk > 0 {
						ki, kj := int(k) & 255, (int(k) >> 8) & 255
						lows := 0
						if ki > 0 && ki < 255 && kj > 0 && kj < 255 {
							lows = int(hs[k + 1] < sea) + int(hs[k - 1] < sea) + int(hs[k + GLOBE_N] < sea) + int(hs[k - GLOBE_N] < sea)
						} else {
							for n in nbrs[k][:4] do lows += int(hs[n] < sea)
						}
						thicks[cm] += wk*areas[k]/areas[cm]/f32(lows)
					}
				}
			}
			}
		})
		#no_bounds_check {
		worns := raw_data(g.worn)
		for cl_list in crew.dyn_cliffs do for k in cl_list do worns[k] = 0
		}
	}
	// Fused arc volcano build + volcano wear (1 pass over volcanoes instead of 2!).
	if len(g.volcanoes) < 2048 {
		band := ARC_HALF + 0.5*g.cell_km
		fvis_sh := u32(g.exp_gen[.Front]*4) << SPREAD_SHIFT
		fdf := g.df[.Front]
		for &v in g.volcanoes do if !v.gone {
			c := v.cell
			if v.arc {
				if !g.patch || t - v.born <= math.lerp(VENT_LIFE[0], VENT_LIFE[1], (v.most - ARC_TOP[0])/(ARC_TOP[1] - ARC_TOP[0])) {
					if sv := fdf[c]; sv.tag >= fvis_sh && abs(sv.dist) < band && g.plate[c] == v.plate {
						v.last = t
						v.built = min(v.built + (v.most/REGION_DT if g.patch else ARC_BUILD)*g.dt, v.most)
					}
				}
			}
			base := g.h[c] - g.sea
			if top := base + v.built; top > 0 do v.built -= min(top, max(top*VOLCANO_WEAR, 40)*g.dt)
			v.top = base + v.built
		}
	} else {
		crew_run_dyn(len(g.volcanoes), proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			t := g.t
			band := ARC_HALF + 0.5*g.cell_km
			fdf := raw_data(g.df[.Front])
			fvis_sh := u32(g.exp_gen[.Front]*4) << SPREAD_SHIFT
			plates := raw_data(g.plate)
			hs := raw_data(g.h)
			vols := raw_data(g.volcanoes)
			sea := g.sea
			dt := g.dt
			if g.patch {
				for idx in lo..<hi {
					v := &vols[idx]
					if !v.gone {
						c := v.cell
						if v.arc && t - v.born <= math.lerp(VENT_LIFE[0], VENT_LIFE[1], (v.most - ARC_TOP[0])/(ARC_TOP[1] - ARC_TOP[0])) {
							if sv := fdf[c]; sv.tag >= fvis_sh && abs(sv.dist) < band && plates[c] == v.plate {
								v.last = t
								v.built = min(v.built + (v.most/REGION_DT)*dt, v.most)
							}
						}
						base := hs[c] - sea
						if top := base + v.built; top > 0 do v.built -= min(top, max(top*VOLCANO_WEAR, 40)*dt)
						v.top = base + v.built
					}
				}
			} else {
				add := ARC_BUILD*dt
				for idx in lo..<hi {
					if idx + 8 < hi {
						if pv := &vols[idx + 8]; !pv.gone {
							intrinsics.prefetch_read_data(&hs[pv.cell], 3)
							if pv.arc do intrinsics.prefetch_read_data(&fdf[pv.cell], 3)
						}
					}
					v := &vols[idx]
					if !v.gone {
						c := v.cell
						if v.arc {
							if sv := fdf[c]; sv.tag >= fvis_sh && abs(sv.dist) < band && plates[c] == v.plate {
								v.last = t
								v.built = min(v.built + add, v.most)
							}
						}
						base := hs[c] - sea
						if top := base + v.built; top > 0 do v.built -= min(top, max(top*VOLCANO_WEAR, 40)*dt)
						v.top = base + v.built
					}
				}
			}
			}
		})
	}

	if g.patch {   // a regional history's plates turn as the planet's do, or move off them (regional_spins)
		for c in 0..<g.n_cells do g.before[c] = g.h[c] - g.lift[c] - g.sea
		plates_split()
		if int(math.round(-t))%FRAME_EVERY == 0 do volcanoes_compact()
		return
	}
	// Each plate turns as the forces on it say, lagging, with no net turning of the whole surface.
	whole: matrix[3, 3]f32
	net: [3]f32
	for &p in g.plates do if p.alive {
		target := linalg.inverse(p.drag)*p.torque
		if s := linalg.length(target)*PLANET; s > TOP_SPEED do target *= TOP_SPEED/s
		p.spin += (target - p.spin)*(1 - math.exp(-g.dt/LAG))
		if t <= -SPAN - HOLD && p.cont > 0.3*p.area do p.spin *= 0.5   // the first continent holds together
		whole += p.drag
		net += p.drag*p.spin
	}
	net = linalg.inverse(whole)*net
	for &p in g.plates do if p.alive do p.spin -= net

	plates_split()
	if int(math.round(-t))%FRAME_EVERY == 0 do volcanoes_compact()
}

// Continental crust thicker than its neighbour on the same plate by more than SLUMP km over a cell of
// the planet's size spreads into it, FLOW of the excess a step: km it takes from its neighbours.
flow :: #force_inline proc(c: int) -> (f: f32) {
	g := globe
	if !g.cont[c] do return
	slump := SLUMP*g.cell_km/CELL_KM
	pc := g.plate[c]
	tc := g.thick[c]
	for n in g.nbr[c][:4] {
		if g.plate[n] == pc && g.cont[n] {
			if d := g.thick[n] - tc; abs(d) > slump do f += FLOW*(d - math.sign(d)*slump)
		}
	}
	return
}

// Circle half-widths for R = AROUND = 3 where dx*dx + dy*dy <= R*R + R (= 12).
@(private="file")
AROUND_DX := [2*AROUND + 1]int{1, 2, 3, 3, 3, 2, 1}

// The plate a boundary cell of a regional history takes: the one most of the cells within 18 km
// ride, where they are three in five and its own fewer than two in five, which rounds the steps of
// the planet's cells it came in with.
rounded :: proc(c: int) -> u8 {
	g := globe
	in_p := g.next_plate
	own := in_p[c]
	nb := g.nbr[c]
	if in_p[nb[0]] == own && in_p[nb[1]] == own && in_p[nb[2]] == own && in_p[nb[3]] == own &&
	   in_p[nb[4]] == own && in_p[nb[5]] == own && in_p[nb[6]] == own && in_p[nb[7]] == own {
		return own
	}
	R :: AROUND
	seen_p: [37]u8
	seen_c: [37]u16
	ns := 0
	own_c := u16(0)
	i, j, n := c%REGION_N, c/REGION_N, 0
	y0, y1 := max(j - R, 0), min(j + R, REGION_N - 1)
	for y := y0; y <= y1; y += 1 {
		dx_lim := AROUND_DX[y - j + R]
		x0, x1 := max(i - dx_lim, 0), min(i + dx_lim, REGION_N - 1)
		row := y*REGION_N
		for x := x0; x <= x1; x += 1 {
			pl := in_p[row + x]
			n += 1
			if pl == own do own_c += 1
			if pl >= MAX_PLATES do continue
			found := false
			for m in 0..<ns do if seen_p[m] == pl { seen_c[m] += 1; found = true; break }
			if !found { seen_p[ns] = pl; seen_c[ns] = 1; ns += 1 }
		}
	}
	if ns == 0 do return own
	best_p, best_c := seen_p[0], seen_c[0]
	for m in 1..<ns {
		if seen_c[m] > best_c || (seen_c[m] == best_c && seen_p[m] < best_p) {
			best_p, best_c = seen_p[m], seen_c[m]
		}
	}
	return best_p if 5*int(best_c) >= 3*n && 5*int(own_c) < 2*n else own
}

// Volcanoes sunk with their slab, or worn to nothing, are dropped.
volcanoes_compact :: proc() {
	g := globe
	keep := 0
	remap := make([]int, len(g.volcanoes), context.temp_allocator)
	for v, i in g.volcanoes {
		remap[i] = -1
		if v.gone || v.built < 50 && globe.t - v.last > 10 do continue
		remap[i] = keep
		g.volcanoes[keep] = v
		keep += 1
	}
	resize_dynamic_array(&g.volcanoes, keep)
	for &h in g.hotspots do if h.last >= 0 do h.last = remap[h.last]
}

// Fast O(N) counting-bucket sort for cell indices in [0, GLOBE_CELLS): 384 buckets of 1024 cells,
// followed by insertion sort on each small bucket (average ~6 elements, zero branch-heavy quicksort!).
@(private="file")
bucket_sort_i32 :: proc(a: []i32) {
	#no_bounds_check {
	n := len(a)
	if n <= 16 {
		p := raw_data(a)
		for i in 1..<n {
			v := p[i]
			j := i - 1
			for j >= 0 && p[j] > v { p[j + 1] = p[j]; j -= 1 }
			p[j + 1] = v
		}
		return
	}
	NB :: (GLOBE_CELLS + 1023) >> 10
	counts: [NB]u32
	p := raw_data(a)
	for i in 0..<n do counts[u32(p[i]) >> 10] += 1
	offsets: [NB]u32
	cur := u32(0)
	for b in 0..<NB {
		offsets[b] = cur
		cur += counts[b]
	}
	tmp := make([]i32, n, context.temp_allocator)
	tp := raw_data(tmp)
	pos := offsets
	for i in 0..<n {
		v := p[i]
		b := u32(v) >> 10
		idx := pos[b]
		tp[idx] = v
		pos[b] = idx + 1
	}
	for b in 0..<NB {
		cnt := int(counts[b])
		if cnt == 0 do continue
		lo := int(offsets[b])
		if cnt == 1 {
			p[lo] = tp[lo]
		} else {
			for i in 0..<cnt do p[lo + i] = tp[lo + i]
			for i in lo + 1..<lo + cnt {
				v := p[i]
				j := i - 1
				for j >= lo && p[j] > v { p[j + 1] = p[j]; j -= 1 }
				p[j + 1] = v
			}
		}
	}
	}
}

@(private="file")
grow_i32 :: #force_no_inline proc(arr: ^[dynamic]i32, v: i32) {
	append(arr, v)
}

@(private="file")
push_i32 :: #force_inline proc(arr: ^[dynamic]i32, v: i32) {
	#no_bounds_check {
	n := len(arr)
	if n < cap(arr) {
		raw_data(arr^)[n] = v
		(^runtime.Raw_Dynamic_Array)(arr).len = n + 1
		return
	}
	grow_i32(arr, v)
	}
}

@(private="file")
mark_blk :: #force_inline proc(blk: [^]u8, c: i32) {
	#no_bounds_check {
	bi := int(c) >> 6
	if sync.atomic_load_explicit(&blk[bi], .Relaxed) == 0 {
		sync.atomic_store_explicit(&blk[bi], 1, .Relaxed)
	}
	}
}

@(private="file")
mark_bit :: #force_inline proc(bits: [^]u64, c: i32) {
	#no_bounds_check {
	bi := int(c) >> 6
	mask := u64(1) << u64(c & 63)
	if (sync.atomic_load_explicit(&bits[bi], .Relaxed) & mask) == 0 {
		sync.atomic_or_explicit(&bits[bi], mask, .Relaxed)
	}
	}
}

// Compile-time specialized planet spread worker: zero runtime do_arc/blk_mark/patch branches,
// exact 1-seed fast path (handles all hotspots with constant sc4 & zero re-expansion checks),
// 1-instruction same-source skip via 2-bit tag encoding, and row + bucket prefetching.
@(private="file")
spread_planet_core :: #force_no_inline proc(
	$DO_ARC: bool,
	$HAS_BLK: bool,
	f: Globe_Field,
	seeds: []i32,
	reach: f32,
	vis: u16,
	blk_mark: [^]u8,
) {
	#no_bounds_check {
	g := globe
	wid := crew_worker_id
	buckets := &crew.spread_buckets[wid]
	visited := &crew.spread_visited[wid]
	when DO_ARC do clear(visited)
	else do _ = visited
	df := raw_data(g.df[f])
	plates := raw_data(g.plate)
	xyza := raw_data(g.cell_xyza)
	nbrs := raw_data(g.nbr)
	vis_sh := u32(vis) << SPREAD_SHIFT
	done_sh := u32(vis + 1) << SPREAD_SHIFT
	seed_sh := u32(vis + 2) << SPREAD_SHIFT
	DONE_BIT :: u32(1) << SPREAD_SHIFT
	clear(&buckets[0])
	for s in seeds {
		if df[s].tag >= vis_sh do continue
		df[s] = {0, seed_sh | u32(s)}
		push_i32(&buckets[0], s)
		when DO_ARC do push_i32(visited, s)
		when HAS_BLK do mark_blk(blk_mark, s)
	}
	n_seeds := len(buckets[0])
	if n_seeds == 0 do return
	pc := plates[buckets[0][0]]
	inv_planet := f32(1.0/PLANET)
	reach_r := reach*inv_planet
	reach2_hi := reach_r*reach_r*1.00001
	dn2_scale := inv_planet*inv_planet*1.00001
	div10_exact :: #force_inline proc(d: f32) -> int {
		bi := int(d*0.1)
		if f32(bi*10) > d do bi -= 1
		return bi
	}
	max_b := min(int(reach/10), len(buckets) - 1)
	for b in 1..=max_b do clear(&buckets[b])

	if n_seeds == 1 {
		// Exact 1-seed fast path (all hotspots & 1-seed fronts): single constant sc4,
		// every cell is written at most once; skipping push when b > 0 && d < b_lo matches
		// general Dial's b_lo pop filter 100% bit-for-bit even on concave plate bays!
		src := u32(buckets[0][0])
		vis_src := vis_sh | src
		sc4 := xyza[src]
		for b in 0..=max_b {
			b_lo := f32(b*10)
			bk := &buckets[b]
			for idx := 0; idx < len(bk^); idx += 1 {
				c := raw_data(bk^)[idx]
				ci, cj := int(c) & 255, (int(c) >> 8) & 255
				nb: [8]i32
				if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
					nb = {c + 1, c - 1, c + GLOBE_N, c - GLOBE_N, c + GLOBE_N + 1, c + GLOBE_N - 1, c - GLOBE_N + 1, c - GLOBE_N - 1}
				} else {
					nb = nbrs[c]
				}
				for n in nb {
					if plates[n] != pc || df[n].tag >= vis_sh do continue
					diff := xyza[n] - sc4
					sq := diff*diff
					d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
					if d2 >= reach2_hi do continue
					if d := math.sqrt(d2)*PLANET; d < reach {
						df[n] = {d, vis_src}
						when DO_ARC do push_i32(visited, n)
						when HAS_BLK do mark_blk(blk_mark, n)
						if b == 0 || d >= b_lo {
							push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
						}
					}
				}
			}
		}
	} else {
		last_src := u32(0xFFFFFFFF)
		sc4: simd.f32x4
		for b in 0..=max_b {
			b_lo := f32(b*10)
			bk := &buckets[b]
			for idx := 0; idx < len(bk^); idx += 1 {
				c := raw_data(bk^)[idx]
				cv := df[c]
				if cv.tag >= done_sh && cv.tag < seed_sh do continue
				if b > 0 && cv.dist < b_lo do continue
				src := cv.tag & SPREAD_FROM_MASK
				if cv.tag < seed_sh do df[c].tag = done_sh | src
				if src != last_src {
					last_src = src
					sc4 = xyza[src]
				}
				vis_src := vis_sh | src
				min_d := cv.dist - 75
				ci, cj := int(c) & 255, (int(c) >> 8) & 255
				nb: [8]i32
				if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
					nb = {c + 1, c - 1, c + GLOBE_N, c - GLOBE_N, c + GLOBE_N + 1, c + GLOBE_N - 1, c - GLOBE_N + 1, c - GLOBE_N - 1}
				} else {
					nb = nbrs[c]
				}
				for n in nb {
					if plates[n] != pc do continue
					nv := df[n]
					if nv.tag >= vis_sh {
						if (nv.tag &~ DONE_BIT) == vis_src || nv.tag >= seed_sh || nv.dist <= min_d do continue
						diff := xyza[n] - sc4
						sq := diff*diff
						d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
						if d2 >= nv.dist*nv.dist*dn2_scale do continue
						if d := math.sqrt(d2)*PLANET; d < nv.dist {
							df[n] = {d, vis_src}
							push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
						}
					} else {
						diff := xyza[n] - sc4
						sq := diff*diff
						d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
						if d2 >= reach2_hi do continue
						if d := math.sqrt(d2)*PLANET; d < reach {
							df[n] = {d, vis_src}
							push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
							when DO_ARC do push_i32(visited, n)
							when HAS_BLK do mark_blk(blk_mark, n)
						}
					}
				}
			}
		}
	}
	when DO_ARC {
		setbacks := raw_data(g.setback)
		thicks := raw_data(g.thick)
		conts := raw_data(g.cont)
		astamp := raw_data(g.active_stamp)
		agen := g.active_gen
		vents := &crew.spread_vents[wid]
		grow := ARC_GROWS*g.dt
		vent_band := 0.6*g.cell_km
		v_ptr := raw_data(visited^)
		v_len := len(visited^)
		for vi in 0..<v_len {
			if vi + 8 < v_len do intrinsics.prefetch_read_data(&df[v_ptr[vi + 8]], 3)
			c := v_ptr[vi]
			sv := df[c]
			off := sv.dist - setbacks[sv.tag & SPREAD_FROM_MASK]
			df[c].dist = off
			aoff := abs(off)
			if aoff < ARC_HALF do thicks[c] = min(thicks[c] + grow, 45 if conts[c] else 32)
			if aoff < vent_band {
				if astamp[c] == agen do continue
				ci, cj := int(c) & 255, (int(c) >> 8) & 255
				near: bool
				if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
					near = astamp[c + 1] == agen || astamp[c - 1] == agen || astamp[c + GLOBE_N] == agen || astamp[c - GLOBE_N] == agen ||
					       astamp[c + GLOBE_N + 1] == agen || astamp[c + GLOBE_N - 1] == agen || astamp[c - GLOBE_N + 1] == agen || astamp[c - GLOBE_N - 1] == agen
				} else {
					for n in nbrs[c] do near ||= astamp[n] == agen
				}
				if !near do push_i32(vents, c)
			}
		}
	}
	}
}

// Per-plate parallel worker for spread(): dispatches planet fields to compile-time specialized
// spread_planet_core (zero runtime branches/spills), and handles regional patches directly.
@(private="file")
spread_plate :: proc(f: Globe_Field, seeds: []i32, reach: f32, vis: u16, do_arc := false) {
	g := globe
	if !g.patch {
		if do_arc {
			spread_planet_core(true, false, f, seeds, reach, vis, nil)
		} else if f == .Slab {
			spread_planet_core(false, true, f, seeds, reach, vis, raw_data(g.slab_blk))
		} else if f == .Spot {
			spread_planet_core(false, true, f, seeds, reach, vis, raw_data(g.spot_blk))
		} else {
			spread_planet_core(false, false, f, seeds, reach, vis, nil)
		}
		return
	}
	#no_bounds_check {
	wid := crew_worker_id
	buckets := &crew.spread_buckets[wid]
	visited := &crew.spread_visited[wid]
	clear(visited)
	df := raw_data(g.df[f])
	plates := raw_data(g.plate)
	xyza := raw_data(g.cell_xyza)
	nbrs := raw_data(g.nbr)
	vis_sh := u32(vis) << SPREAD_SHIFT
	done_sh := u32(vis + 1) << SPREAD_SHIFT
	seed_sh := u32(vis + 2) << SPREAD_SHIFT
	DONE_BIT :: u32(1) << SPREAD_SHIFT
	clear(&buckets[0])
	for s in seeds {
		if df[s].tag >= vis_sh do continue
		df[s] = {0, seed_sh | u32(s)}
		push_i32(&buckets[0], s)
		if do_arc do push_i32(visited, s)
	}
	n_seeds := len(buckets[0])
	if n_seeds == 0 do return
	pc := plates[buckets[0][0]]
	inv_planet := f32(1.0/PLANET)
	reach_r := reach*inv_planet
	reach2_hi := reach_r*reach_r*1.00001
	dn2_scale := inv_planet*inv_planet*1.00001
	div10_exact :: #force_inline proc(d: f32) -> int {
		bi := int(d*0.1)
		if f32(bi*10) > d do bi -= 1
		return bi
	}
	max_b := min(int(reach/10), len(buckets) - 1)
	for b in 1..=max_b do clear(&buckets[b])
	last_src := u32(0xFFFFFFFF)
	sc4: simd.f32x4
	for b in 0..=max_b {
		b_lo := f32(b*10)
		bk := &buckets[b]
		for idx := 0; idx < len(bk^); idx += 1 {
			c := raw_data(bk^)[idx]
			cv := df[c]
			if cv.tag >= done_sh && cv.tag < seed_sh do continue
			if b > 0 && cv.dist < b_lo do continue
			src := cv.tag & SPREAD_FROM_MASK
			if cv.tag < seed_sh do df[c].tag = done_sh | src
			if src != last_src {
				last_src = src
				sc4 = xyza[src]
			}
			vis_src := vis_sh | src
			min_d := cv.dist - 12
			for n in nbrs[c] {
				if plates[n] != pc do continue
				nv := df[n]
				if (nv.tag &~ DONE_BIT) == vis_src do continue
				if nv.tag < vis_sh {
					diff := xyza[n] - sc4
					sq := diff*diff
					d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
					if d2 >= reach2_hi do continue
					if d := math.sqrt(d2)*PLANET; d < reach {
						df[n] = {d, vis_src}
						push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
						if do_arc do push_i32(visited, n)
					}
				} else {
					if nv.tag >= seed_sh || nv.dist <= min_d do continue
					diff := xyza[n] - sc4
					sq := diff*diff
					d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
					if d2 >= nv.dist*nv.dist*dn2_scale do continue
					if d := math.sqrt(d2)*PLANET; d < nv.dist {
						df[n] = {d, vis_src}
						push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
					}
				}
			}
		}
	}
	if do_arc {
		setbacks := raw_data(g.setback)
		thicks := raw_data(g.thick)
		conts := raw_data(g.cont)
		astamp := raw_data(g.active_stamp)
		agen := g.active_gen
		vents := &crew.spread_vents[wid]
		grow := ARC_GROWS*g.dt
		vent_band := 0.6*g.cell_km
		for c in visited {
			sv := df[c]
			off := sv.dist - setbacks[sv.tag & SPREAD_FROM_MASK]
			df[c].dist = off
			aoff := abs(off)
			if aoff < ARC_HALF do thicks[c] = min(thicks[c] + grow, 45 if conts[c] else 32)
			if aoff < vent_band && astamp[c] != agen do push_i32(vents, c)
		}
	}
	}
}

spread :: proc(f: Globe_Field, seeds: []i32, reach: f32) {
	if globe.exp_gen[f] >= 2000 {
		mem.zero_slice(globe.df[f])
		globe.exp_gen[f] = 0
	}
	globe.exp_gen[f] += 1
	spread_plate(f, seeds, reach, globe.exp_gen[f]*4, false)
}

// How far behind a trench cell its volcanic front lies, varying smoothly along the trench over a
// few hundred kilometres, as it does between real arcs (Syracuse et al. 2010).
arc_front :: proc(c: i32) -> f32 { return globe.setback[c] }

plate_merge :: proc(small, big: int, why: string) {
	g := globe
	sb, bb := u8(small), u8(big)
	for &pl in g.plate do if pl == sb do pl = bb
	if !g.patch do for &ow in g.q_owner do if ow == sb do ow = bb
	for &v in g.volcanoes do if v.plate == sb do v.plate = bb
	append(&g.events, Plate_Event{t = g.t, what = why, a = g.plates[small].serial, b = g.plates[big].serial, at = linalg.normalize(g.plates[small].centre)})
	g.plates[big].area += g.plates[small].area
	g.plates[small].area = 0
	g.plates[small].alive = false
	append(&changes, Change{true, small, big})
	for k in 0..<MAX_PLATES do g.smashed[min(k, small)][max(k, small)], g.polarity[min(k, small)][max(k, small)], g.stilled[min(k, small)][max(k, small)] = 0, 0, 0
	g.merges += 1
	g.measure_dirty = 1
}

// Slivers left by the grid join the neighbour they share the most edge with.
plates_tidy :: proc() {
	g := globe
	merged := false
	for &p, i in g.plates do if p.alive && p.area < 30*g.area[0] {
		shared: [MAX_PLATES]int
		pi := u8(i)
		plates := g.plate
		nbrs := g.nbr
		for c in 0..<g.n_cells do if plates[c] == pi do for n in nbrs[c][:4] do if k := plates[n]; k != pi do shared[k] += 1
		best := 0
		for k in 1..<MAX_PLATES do if shared[k] > shared[best] do best = k
		if shared[best] > 0 { plate_merge(i, best, "a sliver of plate joins its neighbour"); merged = true }
	}
	if merged do rebuild_alive(g)
}

@(private="file")
Region_Flow_Cell :: struct { c: i32, nb: [4]i32, cnt: i32 }
@(private="file")
rflow_ctx: struct {
	cells: []Region_Flow_Cell,
	slump: f32,
}

@(private="file")
split_ctx: struct {
	cells:  []i32,
	wander: []f32,
	seed:   u32,
}

// Exact bit-identical replacement for globe_measure() after splitting plate i into (i, k) on planet
// when no other plate's cells or cont flags changed since the last measure_reduce().
@(private="file")
globe_measure_split_exact :: proc(g: ^Globe, i, k: int, pcells: []i32) {
	#no_bounds_check {
	for &p in g.plates {
		p.torque, p.slab, p.slab_age, p.old_margin = 0, 0, 0, 0
	}
	g.plates[i].area, g.plates[i].cont, g.plates[i].centre, g.plates[i].cont_centre, g.plates[i].drag = 0, 0, 0, 0, 0
	g.plates[k].area, g.plates[k].cont, g.plates[k].centre, g.plates[k].cont_centre, g.plates[k].drag = 0, 0, 0, 0, 0
	N := g.n_cells
	ui := u8(i)
	plates := raw_data(g.plate)
	conts := raw_data(g.cont)
	xyza := raw_data(g.cell_xyza)
	pc := raw_data(pcells)
	n_pc := len(pcells)
	di, dk: [6]f32
	idx := 0
	for id in 0..<CREW {
		hi := N*(id + 1)/CREW
		ari, kri, ark, krk: f32
		aci, akci, ad1i, ad2i: simd.f32x4
		ack, akck, ad1k, ad2k: simd.f32x4
		for idx < n_pc {
			c := int(pc[idx])
			if c >= hi do break
			if plates[c] == ui {
				measure_accum_cell(xyza[c], conts[c], &ari, &aci, &kri, &akci, &ad1i, &ad2i)
			} else {
				measure_accum_cell(xyza[c], conts[c], &ark, &ack, &krk, &akck, &ad1k, &ad2k)
			}
			idx += 1
		}
		g.plates[i].area += ari; g.plates[i].cont += kri
		g.plates[i].centre += {simd.extract(aci, 0), simd.extract(aci, 1), simd.extract(aci, 2)}
		g.plates[i].cont_centre += {simd.extract(akci, 0), simd.extract(akci, 1), simd.extract(akci, 2)}
		di += {simd.extract(ad1i, 0), simd.extract(ad1i, 1), simd.extract(ad1i, 2), simd.extract(ad1i, 3), simd.extract(ad2i, 0), simd.extract(ad2i, 1)}
		g.plates[k].area += ark; g.plates[k].cont += krk
		g.plates[k].centre += {simd.extract(ack, 0), simd.extract(ack, 1), simd.extract(ack, 2)}
		g.plates[k].cont_centre += {simd.extract(akck, 0), simd.extract(akck, 1), simd.extract(akck, 2)}
		dk += {simd.extract(ad1k, 0), simd.extract(ad1k, 1), simd.extract(ad1k, 2), simd.extract(ad1k, 3), simd.extract(ad2k, 0), simd.extract(ad2k, 1)}
	}
	g.plates[i].drag = matrix[3, 3]f32{di[0], di[1], di[2], di[1], di[3], di[4], di[2], di[4], di[5]}
	g.plates[k].drag = matrix[3, 3]f32{dk[0], dk[1], dk[2], dk[1], dk[3], dk[4], dk[2], dk[4], dk[5]}
	if g.plates[i].alive && g.plates[i].area == 0 do g.plates[i].alive = false
	if g.plates[k].alive && g.plates[k].area == 0 do g.plates[k].alive = false
	rebuild_alive(g)
	}
}

// The rows of SPLITS, tried on every plate.
plates_split :: proc() {
	g := globe
	t := g.t
	step := i32((t + SPAN + SPIN_UP)/g.dt)
	for i in 0..<MAX_PLATES do if g.plates[i].alive do for row, r in (REGION_SPLITS[:] if g.patch else SPLITS[:]) {
		p := &g.plates[i]
		if t <= -SPAN && row.line == .Across do continue
		share := p.cont/max(p.area, 1)
		if p.area < row.area || share < row.cont[0] || share > row.cont[1] || t - p.split < row.rest do continue
		if row.line == .Arc && (p.slab < row.slab || p.slab_age < row.old) do continue
		if row.line == .Margin && p.old_margin < row.old do continue
		if hash01(i32(p.serial), step*8 + i32(r), world_seed + (610 if g.patch else 600)) >= row.chance*g.dt do continue
		mid: [3]f32
		toward_v: [3]f32
		pi := u8(i)
		// Collect cells belonging to plate i once so all loops touch only plate i's cells!
		pcells := make([dynamic]i32, 0, g.n_cells/8, context.temp_allocator)
		#no_bounds_check {
		plates := raw_data(g.plate)
		pi16 := simd.u8x16(pi)
		k := 0
		for ; k + 16 <= g.n_cells; k += 16 {
			m := transmute(u16)simd.extract_msbs(simd.lanes_eq((^simd.u8x16)(&plates[k])^, pi16))
			for bits := u32(m); bits != 0; bits &= bits - 1 {
				append(&pcells, i32(k + int(intrinsics.count_trailing_zeros(bits))))
			}
		}
		for ; k < g.n_cells; k += 1 do if plates[k] == pi do append(&pcells, i32(k))
		}
		// Compact side array indexed by pcells position (10x smaller than g.n_cells!).
		side := make([]bool, len(pcells), context.temp_allocator)
		switch row.line {
		case .Across:
			c := linalg.normalize(p.cont_centre)
			e1 := linalg.normalize(linalg.cross(c, [3]f32{0.3, 0.5, 0.8}))
			e2 := linalg.cross(c, e1)
			best: f32 = 2e9
			wander := make([]f32, len(pcells), context.temp_allocator)
			split_ctx = {cells = pcells[:], wander = wander, seed = world_seed + 602 + u32(step)}
			if len(pcells) >= 4096 {
				crew_run_dyn(len(pcells), proc(id, lo, hi: int) {
					g := globe
					cs := split_ctx.cells
					ws := split_ctx.wander
					sd := split_ctx.seed
					for idx in lo..<hi do ws[idx] = RIFT_WANDER*noise3(g.centre[cs[idx]], RIFT_WAVE, 3, sd)
				})
			} else {
				for k, idx in pcells do wander[idx] = RIFT_WANDER*noise3(g.centre[k], RIFT_WAVE, 3, split_ctx.seed)
			}
			// Pre-extract continental cells once so the 6 rift trials skip ocean cells & random gathers!
			Cont_Trial :: struct { x: [3]f32, w, ar: f32 }
			ctrials := make([dynamic]Cont_Trial, 0, len(pcells)/2, context.temp_allocator)
			#no_bounds_check {
			conts := raw_data(g.cont)
			centres := raw_data(g.centre)
			areas := raw_data(g.area)
			for k, idx in pcells do if conts[k] do append(&ctrials, Cont_Trial{centres[k], wander[idx], areas[k]})
			}
			half_cell := 0.5*g.cell_km/PLANET
			for try in 0..<6 {
				a := 2*math.PI*hash01(i32(p.serial), step*8 + i32(try), world_seed + 601)
				n := math.cos(a)*e1 + math.sin(a)*e2
				left, cut: f32
				for ct in ctrials {
					across := linalg.dot(ct.x, n) + ct.w
					if across > 0 do left += ct.ar
					if abs(across) < half_cell do cut += ct.ar
				}
				if abs(left/p.cont - 0.5) < 0.25 && cut < best do best, toward_v = cut, n
			}
			if best > 1e9 do continue
			for k, idx in pcells {
				across := linalg.dot(g.centre[k], toward_v) + wander[idx]
				side[idx] = across > 0
				// The continent is stretched thin either side of the rift: its margins sink to shelves.
				if d := abs(across)*PLANET; g.cont[k] && d < STRETCH do g.thick[k] = 7 + (g.thick[k] - 7)*(0.45 + 0.55*d/STRETCH)
			}
			mid = c
		case .Arc:
			fvis_sh := u32(g.exp_gen[.Front]*4) << SPREAD_SHIFT
			fdf := g.df[.Front]
			for k, idx in pcells do if sv := fdf[k]; sv.tag >= fvis_sh && sv.dist < 25 && sv.dist > -1e8 {
				side[idx] = true
				mid += g.centre[k]
				toward_v += g.centre[sv.tag & SPREAD_FROM_MASK] - g.centre[k]
			}
		case .Margin:
			cc := linalg.normalize(p.cont_centre)
			oldest: f32 = -1
			at: [3]f32
			for k in pcells do if g.cont[k] do for n in g.nbr[k][:4] {
				if g.plate[n] == pi && !g.cont[n] && t - g.born[n] > oldest do oldest, at = t - g.born[n], g.centre[n]
			}
			for k, idx in pcells do if !floats_at(g, int(k)) && linalg.dot(g.centre[k] - cc, at - cc) > 0 {
				side[idx] = true
				mid += g.centre[k]
			}
			toward_v = linalg.normalize(p.cont_centre) - linalg.normalize(mid)
		case .Founder:
			rest: [3]f32
			oldest: f32
			for k in pcells do oldest = max(oldest, t - g.born[k])
			if oldest < row.old do continue
			for k, idx in pcells {
				s_flag := !floats_at(g, int(k)) && t - g.born[k] > 0.75*row.old
				side[idx] = s_flag
				if s_flag { mid += g.centre[k] } else { rest += g.centre[k] }
			}
			toward_v = linalg.normalize(rest) - linalg.normalize(mid)
		}
		moved: f32
		for k, idx in pcells do if side[idx] do moved += g.area[k]
		if keep := f32(0.1 if g.patch else 0.15); moved < keep*p.area || moved > (1 - keep)*p.area do continue
		mid = linalg.normalize(mid)
		toward_v = linalg.normalize(toward_v - linalg.dot(toward_v, mid)*mid)
		push := linalg.cross(mid, toward_v)*row.open/PLANET   // turns the moved part toward `toward` at `open`
		k := plate_new(p.spin + push*(0.5 if row.line == .Across else 1), p.serial)
		if k < 0 do continue
		if row.line == .Across do p.spin -= push*0.5
		if g.patch do g.plates[k].from, g.plates[k].push, g.plates[k].until = i, push, t + row.lasting
		else do append(&changes, Change{false, i, k})
		if g.patch {
			for c, idx in pcells do if side[idx] do g.plate[c] = u8(k)
		} else {
			q_remap := make([]i32, len(g.q_table), context.temp_allocator)
			slice.fill(q_remap, -1)
			for c, idx in pcells do if side[idx] {
				g.plate[c] = u8(k)
				old := g.q_id[c]
				ni := q_remap[old]
				if ni < 0 {
					ni = i32(len(g.q_table))
					append(&g.q_table, g.q_table[old])
					append(&g.q_owner, u8(k))
					q_remap[old] = ni
				}
				g.q_id[c] = u16(ni)
			}
		}
		uk := u8(k)
		for &v in g.volcanoes do if !v.gone && v.cell >= 0 && g.plate[v.cell] == uk do v.plate = uk
		p.split = t
		append(&g.events, Plate_Event{t = t, what = row.name, a = p.serial, b = g.plates[k].serial, at = mid})
		g.splits += 1
		if !g.patch && g.measure_dirty == 0 {
			globe_measure_split_exact(g, i, k, pcells[:])
		} else {
			globe_measure()
		}
		break
	}
}

// The setting of a cell: the first row of PLATE_SETTINGS whose range holds.
setting_of :: proc(c: int) -> string { return PLATE_SETTINGS[setting_row(c)].name }
setting_row :: proc(c: int) -> int {
	g := globe
	is_cont := g.cont[c]
	for s, i in PLATE_SETTINGS {
		if s.crust == 1 && !is_cont || s.crust == -1 && is_cont do continue
		v: f32
		if s.field == .Height {
			v = g.h[c]
		} else if sv := g.df[s.field][c]; sv.tag >= (u32(g.exp_gen[s.field]*4) << SPREAD_SHIFT) {
			v = sv.dist
		} else {
			v = 1e9
		}
		if s.field == .Front && v > 1e8 do continue
		if v >= s.lo && v < s.hi do return i
	}
	return len(PLATE_SETTINGS) - 1
}

// The directions east and north along the ground at a point on the planet.
east_north :: proc(p: [3]f32) -> (e, n: [3]f32) {
	e = linalg.normalize(linalg.cross([3]f32{0, 0, 1}, p) + [3]f32{1e-6, 0, 0})
	return e, linalg.cross(p, e)
}

// A point of the known world, km east and south of its middle, on the planet.
window_point :: proc(east, south: f32) -> [3]f32 {
	g := globe
	return linalg.normalize(g.window + (east*g.east - south*g.north)/PLANET)
}

// The ground at a point at a finer scale than the cells: the cells' heights blended, relief that
// moves with the crust, and the volcanoes standing on it. Metres over the sea.
Cone :: struct { at: [3]f32, built, radius: f32 }
fine_height :: proc(p: [3]f32, cones: []Cone) -> f32 {
	g := globe
	// Each of the four cells round the point gives its height and its relief, read where its crust
	// formed so the relief moves with it, and the four are blended.
	cells, share := corners(warped(p))
	h := -g.sea
	qs: [4]quaternion128
	ns: [4]f32
	n_cached := 0
	for k, i in cells {
		cq := q_of(g, int(k))
		nv: f32
		hit := false
		for m in 0..<n_cached do if qs[m] == cq { nv, hit = ns[m], true; break }
		if !hit {
			nv = noise3(linalg.quaternion_mul_vector3(conj(cq), p), 160, 6, world_seed + 31)
			qs[n_cached], ns[n_cached] = cq, nv
			n_cached += 1
		}
		amp: f32 = 350 if g.cont[k] else 260 if g.thick[k] > 12 else 150
		h += share[i]*(g.h[k] + amp*nv)
	}
	for v in cones do if r := km(p, v.at); r < v.radius do h += v.built*math.pow(1 - r/v.radius, 1.4)
	return h
}
// A point moved up to 40 km, so coasts and ranges read at it do not follow the cells' edges.
warped :: proc(p: [3]f32) -> [3]f32 {
	return linalg.normalize(p + 40/PLANET*[3]f32{noise3(p, 300, 3, world_seed + 32), noise3(p, 300, 3, world_seed + 33), noise3(p, 300, 3, world_seed + 34)})
}
// The four cells round a point and their shares, blended smoothly so that slopes do not change at
// the cells' edges. Neighbours carry across a face's edge.
corners :: proc(p: [3]f32) -> (cells: [4]i32, share: [4]f32) {
	c, gi, gj := globe_at(p)
	dx, dy := gi - math.floor(gi) - 0.5, gj - math.floor(gj) - 0.5
	n := planet.nbr[c]
	fx, fy := smoothstep(0, 1, abs(dx)), smoothstep(0, 1, abs(dy))
	return {i32(c), n[0] if dx > 0 else n[1], n[2] if dy > 0 else n[3], n[4 + int(dx <= 0) + 2*int(dy <= 0)]}, {(1 - fx)*(1 - fy), fx*(1 - fy), (1 - fx)*fy, fx*fy}
}

LON_BINS :: 36
@(private="file") window_top_bins: [LON_BINS][][3]f32

// Choose the known world: a window 1,000 km across between 20° and 40° north, where land is
// about a third of it, a continent reaches into it, and islands stand off its coast over a
// sinking slab or a hotspot.
window_choose :: proc() {
	g := globe
	// Filter active island tops to latitude band [14.5°, 46°] (covers 20..40° ± 500 km) and bin by longitude (10° slices).
	lon_bin :: #force_inline proc(v: [3]f32) -> int {
		a := math.atan2(v.y, v.x) + math.PI
		return clamp(int(a*(LON_BINS/(2*math.PI))), 0, LON_BINS - 1)
	}
	bins: [LON_BINS][dynamic][3]f32
	for &b in bins do b = make([dynamic][3]f32, context.temp_allocator)
	for v in g.volcanoes do if !v.gone && v.top > 0 && v.at.z >= 0.25 && v.at.z <= 0.72 {
		append(&bins[lon_bin(v.at)], v.at)
	}
	for b in 0..<LON_BINS do window_top_bins[b] = bins[b][:]
	n_cands := (GLOBE_CELLS + 2)/3
	crew_run_dyn(n_cands, proc(id, lo, hi: int) {
		g := globe
		best: f32 = -1e9
		best_c := -1
		rad_r := f32(WINDOW/2/PLANET)
		rad2_hi := rad_r*rad_r*1.00001
		lon_bin :: #force_inline proc(v: [3]f32) -> int {
			a := math.atan2(v.y, v.x) + math.PI
			return clamp(int(a*(LON_BINS/(2*math.PI))), 0, LON_BINS - 1)
		}
		for idx in lo..<hi {
			c := idx*3
			x := g.centre[c]
			if x.z < 0.342 || x.z > 0.643 do continue
			lat := math.to_degrees(math.asin(x.z))
			if lat < 20 || lat > 40 do continue
			e, n := east_north(x)
			land, cont, arc, spot: f32
			fvis_sh := u32(g.exp_gen[.Front]*4) << SPREAD_SHIFT
			svis_sh := u32(g.exp_gen[.Spot]*4) << SPREAD_SHIFT
			fdf := g.df[.Front]
			sdf := g.df[.Spot]
			for j in 0..<7 do for i in 0..<7 {
				p := linalg.normalize(x + ((f32(i) - 3)*e - (f32(j) - 3)*n)*f32(WINDOW/6/PLANET))
				k := cube_cell(p)
				if g.h[k] > g.sea do land += 1.0/49
				if g.cont[k] do cont += 1.0/49
				if fv := fdf[k]; fv.tag >= fvis_sh && abs(fv.dist) < 100 do arc = 1
				if sv := sdf[k]; sv.tag >= svis_sh && sv.dist < 300 do spot = 1
			}
			islands: f32
			lb := lon_bin(x)
			for db in -1..=1 {
				b := (lb + db + LON_BINS)%LON_BINS
				for v in window_top_bins[b] {
					diff := v - x
					if diff.x*diff.x + diff.y*diff.y + diff.z*diff.z < rad2_hi && km(v, x) < WINDOW/2 do islands += 1
				}
			}
			score := -4*abs(land - 0.3) + min(islands, 20)/4 + 2*arc + 0.5*spot + (1 if cont > 0.1 else 0)
			if score > best do best, best_c = score, c
		}
		crew.dyn_best_score[id] = best
		crew.dyn_best_cell[id] = best_c
	})
	best: f32 = -1e9
	for id in 0..<DYN_PARTS {
		if crew.dyn_best_cell[id] >= 0 && crew.dyn_best_score[id] > best {
			best = crew.dyn_best_score[id]
			g.window = g.centre[crew.dyn_best_cell[id]]
		}
	}
	g.east, g.north = east_north(g.window)
}

// The history, from the first continent to today: frames kept every FRAME_EVERY Myr, and a line
// of figures for each in history.csv.
plates_history :: proc(snaps: ^[dynamic]Snap, raw_dir: string) -> f64 {
	started := time.now()
	globe_init()
	table := strings.builder_make()
	defer strings.builder_destroy(&table)
	strings.write_string(&table, "myr_ago,plates,continental_crust,land,sea_m,splits,joins,volcanoes\n")
	for globe.t < -0.01 {
		if regional_wanted && abs(globe.t + REGION_SPAN) < 0.01 do planet_save()
		if globe.t > -DT - 0.01 {
			globe.before = make([]f32, GLOBE_CELLS)
			for c in 0..<GLOBE_CELLS do globe.before[c] = globe.h[c] - globe.sea
		}
		globe_step()
		free_all(context.temp_allocator)
		if snaps != nil && globe.t >= -SPAN - 0.01 && int(math.round(-globe.t))%FRAME_EVERY == 0 {
			crust_sync(globe)
			if raw_dir != "" do raw_write(fmt.tprintf("%s/frame-%03d.raw", raw_dir, int(math.round(-globe.t))))
			append(snaps, snap_take())
			g := globe
			alive: int
			cont, land: f32
			for p in g.plates do if p.alive { alive += 1; cont += p.cont }
			for c in 0..<GLOBE_CELLS do if g.h[c] > g.sea do land += g.area[c]
			whole := f32(4*math.PI*PLANET*PLANET)
			fmt.sbprintf(&table, "%.0f,%d,%.4f,%.4f,%.0f,%d,%d,%d\n", -g.t, alive, cont/whole, land/whole, g.sea, g.splits, g.merges, len(g.volcanoes))
		}
		if tracing { crust_sync(globe); trace_note() }
	}
	if !regional_wanted do crust_sync(globe)
	if raw_dir != "" do _ = os.write_entire_file(fmt.tprintf("%s/history.csv", raw_dir), transmute([]u8)strings.to_string(table))
	return time.duration_seconds(time.since(started))
}

// The regional history (step 32's second half; foundations/plates.md, D1's alternative (c)): the
// planet's last REGION_SPAN Myr run again, and beside it, a square of the planet round the known
// world on cells of REGION_KM and steps of REGION_DT, worked by the same steps (`patch`). Its plates
// are the planet's, turning as the planet's turn and joining and splitting as theirs do, and crust
// comes into it from the planet round it; its own are the small plates rows split off them
// (REGION_SPLITS), each moving off the one it split from for a while. It holds what 36 km cells and
// 2 Myr steps cannot: an arc's front a few km wide with each vent living its life, a basin opening
// behind an arc, and a forearc's outer high rising.
REGION_N    :: 200
REGION_B    :: 8
REGION_BN   :: REGION_N/REGION_B         // 25x25 blocks for fast regional advection
REGION_KM   :: f32(6)
REGION_SIDE :: f32(REGION_N)*REGION_KM   // km: the known world and 100 km round it
REGION_SPAN :: f32(20)                   // Myr
REGION_DT   :: f32(0.5)                  // Myr
MICRO       :: 112                       // plates in this slot and above are a regional history's own
AROUND      :: 3                         // cells, 18 km: how far a regional history's cell looks to tell which way a boundary runs
PAST        :: 8                         // a regional history's steps each place keeps of how fast its crust rose: its last 4 Myr

REGION_SPLITS := [?]Split{
	// Behind 400 km or more of trench over slab 60 Myr old or more, as the Japan Sea opened behind
	// Japan in about 10 Myr, and the Shikoku and Parece Vela basins behind the Izu-Bonin arc in 10 to
	// 15 (from memory); the Mariana trough opens at 15 to 45 mm/yr today (from memory).
	{name = "an arc rifts off the plate behind it, and a basin opens between", line = .Arc, area = 1e5, cont = {0, 1}, slab = 400, old = 60, rest = 15, chance = 1.0/20, open = 40, lasting = 10},
}

// The forearc's outer high, OUTER.at of the way back from the trench to the volcanic front, rises
// over a young slab, which is light and pushes against the plate over it, and stands still over an
// old one, which sinks steeply and rolls back (Uyeda & Kanamori 1979, from memory): OUTER.rise m a
// Myr at most, as Kikaijima's 2.1 to 2.3 mm/yr (IUGS), fading from slabs OUTER.young Myr old to
// OUTER.old. What it lifts nearer the sea than OUTER.top m, the waves plane as fast as it rises: its
// islands, regions of their own, stand on a bank that goes on rising under them, and the straits
// between them are deeper than any kind's sea ever fell (115 to 120 m), as the reading's guessed high
// kept them (open-decisions.md, 2026-11-16).
OUTER :: struct { at, width, rise, young, old, top: f32 }{at = 0.4, width = 0.2, rise = 2300, young = 20, old = 100, top = -200}

// On a regional history's front a vent opens where no live vent stands within 20 to 60 km (the Izu
// arc's volcanic islands stand 10 to 75 km apart; real arcs have a centre every 40 km, Syracuse &
// Abers 2006) and erupts for 0.3 to 2 Myr, the longer the higher it may build (a guess: an arc's
// stratovolcanoes live some hundreds of thousands of years, from memory), then dies where it stands.
VENT_APART, VENT_LIFE :: [2]f32{20, 60}, [2]f32{0.3, 2}
// A regional history's arc grows over a trench once as much slab has gone down under it as the
// volcanic front lies behind it, so that it reaches the depth where it melts (about 100 km, at a dip
// of about 30°, from memory), not over a step of a boundary that happens to close; where the slab
// stops going down it breaks off at SLAB_GOES km a Myr (a guess) and the arc dies.
SLAB_GOES :: f32(40)

// What a step of the planet did to its plates that a regional history follows: a plate joined
// another (a into b), or split (b off a).
Change :: struct { joined: bool, a, b: int }
changes: [dynamic]Change
regional_wanted: bool             // keep the planet at the regional history's start (planet_save)
saved: Globe
inflow: [MAX_PLATES]struct { q: quaternion128, back: matrix[3, 3]f32 }   // each of the planet's plates' turning since its step began
past_src: [PAST][]i32             // a regional history's last steps, newest first: where each cell's crust came from,
past_rose: [PAST][]f32            // and m a Myr it rose

// From a cell of a regional history toward a plate beside it: the way to the plate's cells within
// 16 km, so that a boundary is told by the way it runs over 36 km, not by the steps of its cells.
toward :: proc(c: int, plate: u8) -> (d: [3]f32) {
	g := globe
	i, j := c%REGION_N, c/REGION_N
	R :: AROUND
	plates := g.plate
	centres := g.centre
	xc := centres[c]
	y0, y1 := max(j - R, 0), min(j + R, REGION_N - 1)
	for y := y0; y <= y1; y += 1 {
		dx_lim := AROUND_DX[y - j + R]
		x0, x1 := max(i - dx_lim, 0), min(i + dx_lim, REGION_N - 1)
		row := y*REGION_N
		for x := x0; x <= x1; x += 1 {
			if k := row + x; plates[k] == plate do d += centres[k] - xc
		}
	}
	return
}

// The cell of a regional history's square a point lies in, or -1 outside it.
patch_cell :: #force_inline proc(p: [3]f32) -> int {
	g := globe
	d := linalg.dot(p, g.window)
	if d <= 0 do return -1
	q := p/d - g.window
	u := (linalg.dot(q, g.east)*PLANET + REGION_SIDE/2)/REGION_KM
	v := (-linalg.dot(q, g.north)*PLANET + REGION_SIDE/2)/REGION_KM
	if !(u >= 0 && v >= 0 && u < REGION_N && v < REGION_N) do return -1
	return int(v)*REGION_N + int(u)
}

// The forearc's outer high (OUTER) in a cell of a regional history this step: how fast it lifts the
// crust, which goes into how fast the crust rose (`rose`), and the ground the crust stands at, `h`
// being where it floats.
outer_lift :: #force_inline proc(c: int, h: f32) -> f32 {
	g := globe
	rate: f32
	if sv := g.df[.Front][c]; sv.tag >= (u32(g.exp_gen[.Front]*4) << SPREAD_SHIFT) {
		if off := sv.dist; off < 0 {
			trench := i32(sv.tag & SPREAD_FROM_MASK)
			back := arc_front(trench)
			rate = OUTER.rise*math.exp(-math.pow(((off + back)/back - OUTER.at)/OUTER.width, 2))*smoothstep(OUTER.old, OUTER.young, g.incoming[trench])
		}
	}
	lf := g.lift[c] + rate*g.dt
	if over := h + lf - g.sea - OUTER.top; over > 0 do lf = max(lf - over, 0)
	g.lift[c] = lf
	s := g.src[c]
	g.rose[c] = rate + ((h - g.sea - g.before[s])/g.dt if s >= 0 else 0)
	return h + lf
}

// The planet's crust at a point, of plate p if p is not -1 (or false): of the plate most of the nine
// cells round the point ride, each counted by a bell of its distance from the point (SMOOTH), and of
// its crust the kind most of them have (continent, ocean floor that floats, ocean floor that sinks),
// its thickness and age blended over those cells. So a regional history takes on boundaries, coasts
// and the ocean floor's depth as they run over many of the planet's cells, not along their edges: a
// vote of the four cells at the point's corners, by their bilinear shares, still stepped them every
// 36 km.
SMOOTH :: f32(0.6)   // the bell's width, in the planet's cells: a cell beside the nearest counts a quarter as much, one at its corner a sixteenth
planet_crust :: proc(at: [3]f32, p := -1) -> (cr: Crust, ok: bool) {
	c := cube_cell(at)
	cells: [9]i32
	cells[0] = i32(c)
	nbr := planet.nbr[c]
	for i in 0..<8 do cells[i + 1] = nbr[i]
	// Check whether plate p is present in cells[0..8] BEFORE computing any math.exp or 9x9 loops!
	plates: [9]u8
	p0 := planet.plate[cells[0]]
	plates[0] = p0
	has_p := p < 0 || int(p0) == p
	all_same := true
	for i in 1..<9 {
		pl := planet.plate[cells[i]]
		plates[i] = pl
		if int(pl) == p do has_p = true
		if pl != p0 do all_same = false
	}
	if !has_p do return {}, false
	w: [9]f32
	for k, i in cells {
		u := km(at, planet.centre[k])/(SMOOTH*CELL_KM)
		w[i] = math.exp(-0.5*(u*u))
	}
	most := 0
	plate: u8
	if all_same {
		plate = p0
		for i in 1..<9 do if w[i] > w[most] do most = i
	} else {
		by: [9]f32
		for i in 0..<9 {
			pi := plates[i]
			s: f32
			for j in 0..<9 do if pi == plates[j] do s += w[j]
			by[i] = s
		}
		for i in 1..<9 do if by[i] > by[most] || by[i] == by[most] && w[i] > w[most] do most = i
		plate = plates[most]
		if p >= 0 && int(plate) != p do return {}, false
	}
	kinds: [9]u8
	first_kind := u8(255)
	same_kind := true
	for k, i in cells {
		if plates[i] != plate { kinds[i] = 255; continue }
		kd: u8 = 0 if planet.cont[k] else 1 if planet.thick[k] > BUOYANT else 2
		kinds[i] = kd
		if first_kind == 255 { first_kind = kd } else if kd != first_kind { same_kind = false }
	}
	if !same_kind {
		by: [9]f32
		for i in 0..<9 {
			ki := kinds[i]
			if ki == 255 do continue
			s: f32
			for j in 0..<9 do if kinds[j] == ki do s += w[j]
			by[i] = s
		}
		for i in 0..<9 do if by[i] > by[most] || by[i] == by[most] && w[i] > w[most] do most = i
	}
	mk := cells[most]
	cr = Crust{q = planet.q_table[planet.q_id[mk]], thick = planet.thick[mk], born = planet.born[mk], plate = plate, cont = planet.cont[mk]}
	win_kind := kinds[most]
	thick, born, total: f32
	for k, n in cells do if kinds[n] == win_kind {
		thick, born, total = thick + w[n]*planet.thick[k], born + w[n]*planet.born[k], total + w[n]
	}
	cr.thick, cr.born = thick/total, born/total
	return cr, true
}

// The plate the planet's crust at a point rides, by the same vote.
planet_plate :: proc(at: [3]f32) -> u8 {
	c := cube_cell(at)
	p0 := planet.plate[c]
	nbr := planet.nbr[c]
	if planet.plate[nbr[0]] == p0 && planet.plate[nbr[1]] == p0 && planet.plate[nbr[2]] == p0 && planet.plate[nbr[3]] == p0 &&
	   planet.plate[nbr[4]] == p0 && planet.plate[nbr[5]] == p0 && planet.plate[nbr[6]] == p0 && planet.plate[nbr[7]] == p0 {
		return p0
	}
	cr, _ := planet_crust(at)
	return cr.plate
}

// Keep the planet as it stands, to run it again from here with the regional history beside it.
planet_save :: proc() {
	saved = planet
	saved.plate = slice.clone(planet.plate)
	saved.cont  = slice.clone(planet.cont)
	saved.thick = slice.clone(planet.thick)
	saved.born  = slice.clone(planet.born)
	saved.q_id  = slice.clone(planet.q_id)
	saved.q_table = slice.clone_to_dynamic(planet.q_table[:])
	saved.q_owner = slice.clone_to_dynamic(planet.q_owner[:])
	saved.h     = slice.clone(planet.h)
	saved.bound = slice.clone(planet.bound)
	saved.volcanoes = slice.clone_to_dynamic(planet.volcanoes[:])
	saved.hotspots  = slice.clone_to_dynamic(planet.hotspots[:])
	saved.events    = slice.clone_to_dynamic(planet.events[:])
}
planet_restore :: proc() {
	pl, cn, th, bn, qi := planet.plate, planet.cont, planet.thick, planet.born, planet.q_id
	npl, ncn, nth, nbn, nqi := planet.next_plate, planet.next_cont, planet.next_thick, planet.next_born, planet.next_q_id
	h, bound, cr := planet.h, planet.bound, planet.crust
	exp_g := planet.exp_gen
	act_st := planet.active_stamp
	act_g := planet.active_gen
	window, east, north := planet.window, planet.east, planet.north   // chosen at the end
	delete(planet.volcanoes); delete(planet.hotspots); delete(planet.events); delete(planet.before)
	delete(planet.q_table); delete(planet.q_owner)
	planet = saved
	planet.window, planet.east, planet.north = window, east, north
	copy(pl, saved.plate); copy(cn, saved.cont); copy(th, saved.thick); copy(bn, saved.born); copy(qi, saved.q_id)
	copy(h, saved.h); copy(bound, saved.bound)
	delete(saved.plate); delete(saved.cont); delete(saved.thick); delete(saved.born); delete(saved.q_id)
	delete(saved.h); delete(saved.bound)
	planet.plate, planet.cont, planet.thick, planet.born, planet.q_id = pl, cn, th, bn, qi
	planet.next_plate, planet.next_cont, planet.next_thick, planet.next_born, planet.next_q_id = npl, ncn, nth, nbn, nqi
	planet.h, planet.bound, planet.crust = h, bound, cr
	planet.exp_gen = exp_g
	planet.active_stamp, planet.active_gen = act_st, act_g
	saved = {}
}

// The regional history's square at its start: the planet's crust there, its thickness blended over
// the four cells round each point as the known world's map reads it, the planet's plates, and its
// volcanoes and hotspots.
regional_init :: proc() {
	N :: REGION_N*REGION_N
	NB :: REGION_BN*REGION_BN
	r := &regional
	r^ = {patch = true, dt = REGION_DT, cell_km = REGION_KM, n_cells = N, t = planet.t, sea = planet.sea, window = planet.window, east = planet.east, north = planet.north, serials = 1_000_000, plates = planet.plates, polarity = planet.polarity, apart = planet.apart}
	r.centre, r.area, r.nbr, r.block, r.setback = make([][3]f32, N), make([]f32, N), make([][8]i32, N), make([]i32, N), make([]f32, N)
	r.cell_xyza = make([]simd.f32x4, N)
	r.plate, r.cont, r.thick, r.born, r.q = make([]u8, N), make([]bool, N), make([]f32, N), make([]f32, N), make([]quaternion128, N)
	r.next_plate, r.next_cont, r.next_thick, r.next_born, r.next_q = make([]u8, N), make([]bool, N), make([]f32, N), make([]f32, N), make([]quaternion128, N)
	r.lift, r.next_lift, r.went, r.next_went = make([]f32, N), make([]f32, N), make([]u16, N), make([]u16, N)
	r.h, r.before, r.rose, r.incoming = make([]f32, N), make([]f32, N), make([]f32, N), make([]f32, N)
	r.sank, r.bound, r.fresh, r.src, r.worn, r.flow = make([]u8, N), make([]u8, N), make([]u8, N), make([]i32, N), make([]f32, N), make([]f32, N)
	r.active_stamp = make([]u32, N)
	slice.fill(r.sank, 255)
	r.near = make([][9]i32, NB)
	r.masks = make([][2]u64, NB)
	r.block_reach = make([][2]u64, NB)
	for f in Globe_Field do if f != .Height {
		r.df[f] = make([]Spread_Val, N)
		r.exp_gen[f] = 1
	}
	// Build 25x25 block neighborhood table.
	for bj in 0..<REGION_BN do for bi in 0..<REGION_BN {
		b := bj*REGION_BN + bi
		r.near[b] = -1
		cnt := 0
		for dy in -1..=1 do for dx in -1..=1 {
			nx, ny := bi + dx, bj + dy
			if nx >= 0 && ny >= 0 && nx < REGION_BN && ny < REGION_BN {
				r.near[b][cnt] = i32(ny*REGION_BN + nx)
				cnt += 1
			}
		}
	}
	// Precompute planet cells near the window once instead of scanning 393,216 cells every replay step.
	near := math.cos((REGION_SIDE*0.71 + TOP_SPEED*DT)/PLANET)
	for c in 0..<GLOBE_CELLS do if linalg.dot(planet.centre[c], r.window) > near do append(&r.window_cells, i32(c))
	// Seed pair_active from inherited polarity.
	for i in 0..<MAX_PLATES do for j in i + 1..<MAX_PLATES do if r.polarity[i][j] != 0 {
		r.pair_active[i >> 6] |= u64(1) << u64(i & 63)
		r.pair_active[j >> 6] |= u64(1) << u64(j & 63)
	}
	// Parallel cell initialization.
	globe = r
	crew_run_dyn(N, proc(id, lo, hi: int) {
		r := &regional
		steps := [8][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}}
		for c in lo..<hi {
			i, j := c%REGION_N, c/REGION_N
			p := linalg.normalize(r.window + (((f32(i) + 0.5)*REGION_KM - REGION_SIDE/2)*r.east - ((f32(j) + 0.5)*REGION_KM - REGION_SIDE/2)*r.north)/PLANET)
			ar := REGION_KM*REGION_KM*math.pow(linalg.dot(p, r.window), 3)
			r.centre[c], r.area[c] = p, ar
			r.cell_xyza[c] = {p.x, p.y, p.z, ar}
			r.block[c] = i32((j/REGION_B)*REGION_BN + (i/REGION_B))
			for s, k in steps do r.nbr[c][k] = i32(clamp(j + s.y, 0, REGION_N - 1)*REGION_N + clamp(i + s.x, 0, REGION_N - 1))   // at the edge, itself
			r.setback[c] = math.lerp(ARC_FRONT[0], ARC_FRONT[1], clamp(0.5 + 0.8*noise3(p, 1200, 2, world_seed + 77), 0, 1))
			cr, _ := planet_crust(p)
			r.plate[c], r.cont[c], r.thick[c], r.born[c], r.q[c] = cr.plate, cr.cont, cr.thick, cr.born, cr.q
			k := cube_cell(p)
			r.bound[c] = planet.bound[k]
			near_t := planet.bound[k] == 1   // beside a trench at work on the planet, the slab has long gone down
			for n in planet.nbr[k] do near_t ||= planet.bound[n] == 1
			if near_t do r.went[c] = 1000
			r.h[c] = float_height(cr, r.t)
			r.before[c] = r.h[c] - r.sea
		}
	})
	remap := make([]int, len(planet.volcanoes), context.temp_allocator)
	for v, i in planet.volcanoes {
		remap[i] = -1
		if !v.gone {
			if rc := patch_cell(v.at); rc >= 0 {
				remap[i] = len(r.volcanoes)
				nv := v
				nv.cell = i32(rc)
				append(&r.volcanoes, nv)
			}
		}
	}
	r.hotspots = slice.clone_to_dynamic(planet.hotspots[:])
	for &h in r.hotspots do h.last = remap[h.last] if h.last >= 0 else -1
	globe_measure()
	globe = &planet
}

// Before a step of the planet: the regional history's plates that are the planet's turn as they do,
// and every plate whose crust lies near enough the square to reach it in the step may.
regional_before :: proc() {
	r := &regional
	for i in 0..<MICRO {
		p, q := planet.plates[i], &r.plates[i]
		q.alive, q.serial, q.born, q.parent, q.spin = p.alive, p.serial, p.born, p.parent, p.spin
	}
	r.reach = {}
	for c in r.window_cells {
		pl := planet.plate[c]
		r.reach[pl >> 6] |= u64(1) << (pl & 63)
	}
	for pl in r.plate do r.reach[pl >> 6] |= u64(1) << (pl & 63)
}

// Before each of its steps: its own plates move off the ones they split from, slowing to a stop,
// and each plate of the planet's has turned so far since the planet's step began.
regional_spins :: proc(sub: int) {
	r := &regional
	for k in 0..<MAX_PLATES - MICRO {   // the oldest first, so a plate's parent has turned before it
		p := &r.plates[MAX_PLATES - 1 - k]
		if !p.alive do continue
		p.spin = r.plates[p.from].spin + p.push*clamp((p.until - r.t)/(p.until - p.split), 0, 1)
		r.reach[1] |= 1 << u64(MAX_PLATES - 1 - k - 64)
	}
	for p, i in planet.plates[:MICRO] do if p.alive {
		q := turning(p.spin, f32(sub + 1)*REGION_DT)
		inflow[i] = {q, linalg.transpose(linalg.matrix3_from_quaternion_f32(q))}
	}
	r.sea = planet.sea
}

// After a step of the planet: what joined or split there joins or splits in the square, and the
// volcanoes of the planet's hotspots its plates carried into the square come with them.
regional_after :: proc() {
	r := &regional
	for ch in changes {
		if ch.joined {
			ca, cb := u8(ch.a), u8(ch.b)
			for &pl in r.plate do if pl == ca do pl = cb
			for &v in r.volcanoes do if v.plate == ca do v.plate = cb
			for &p in r.plates[MICRO:] do if p.alive && p.from == ch.a do p.from = ch.b
		} else {
			ca, cb := u8(ch.a), u8(ch.b)
			for &pl, c in r.plate do if pl == ca && planet_plate(r.centre[c]) == cb do pl = cb
			for &v in r.volcanoes do if !v.gone && v.plate == ca && planet_plate(v.at) == cb do v.plate = cb
			r.plates[ch.b].serial = planet.plates[ch.b].serial
		}
	}
	// A plate the planet lost without a join, its last cells gone under another, may linger in the
	// square's finer cells: they take the planet's plate under them, by planet_crust's vote.
	stale: [MICRO]bool
	for p, i in planet.plates[:MICRO] do stale[i] = !p.alive || p.serial != r.plates[i].serial
	for &pl, c in r.plate do if int(pl) < MICRO && stale[pl] do pl = planet_plate(r.centre[c])
	for &v in r.volcanoes do if !v.gone && int(v.plate) < MICRO && stale[v.plate] do v.plate = planet_plate(v.at)
	for &p in r.plates[MICRO:] do if p.alive && stale[p.from] do p.from = int(planet_plate(linalg.normalize(p.centre)))
	globe = r
	for v in planet.volcanoes do if !v.gone && !v.arc {
		if rc := patch_cell(v.at); rc >= 0 && patch_cell(planet.back_mat[v.plate]*v.at) < 0 {
			nv := v
			nv.cell = i32(rc)
			append(&r.volcanoes, nv)
		}
	}
	globe = &planet
}

// The regional history: the planet run again from where it was kept (planet_save), and its square
// beside it, DT/REGION_DT steps for each of the planet's. Seconds it took.
regional_history :: proc() -> f64 {
	started := time.now()
	planet_restore()
	regional_init()
	for planet.t < -0.01 {
		regional_before()
		for sub in 0..<int(math.round(DT/REGION_DT)) {
			regional_spins(sub)
			globe = &regional
			globe_step()
			if n := int(math.round(-regional.t/REGION_DT)); n < PAST do past_src[n], past_rose[n] = slice.clone(regional.src), slice.clone(regional.rose)
			globe = &planet
			free_all(context.temp_allocator)
		}
		globe_step()
		regional_after()
		free_all(context.temp_allocator)
	}
	return time.duration_seconds(time.since(started))
}

// How fast the crust now in each cell of the regional history rose over each of its last PAST
// steps, newest first, followed back along where it came from; mm/yr. Before crust was new, or came
// in from the planet round the square, the oldest rate known.
regional_past :: proc() -> [][PAST]f32 {
	r := &regional
	out := make([][PAST]f32, r.n_cells)
	for c in 0..<r.n_cells {
		k := i32(c)
		for n in 0..<PAST {
			out[c][n] = past_rose[n][k]/1000 if k >= 0 else out[c][n - 1]
			if k >= 0 do k = past_src[n][k]
		}
	}
	for n in 0..<PAST { delete(past_src[n]); delete(past_rose[n]); past_src[n], past_rose[n] = nil, nil }
	return out
}


// What the regional history made in the known world, as its first run says: its plates, the
// length of their boundaries against the planet's in the same square (each a count of the edges
// between cells of two plates, times a cell and π/4 for lines at any angle), and the basins opened.
regional_say :: proc() {
	r := &regional
	inside :: proc(p: [3]f32) -> bool { w := window_of(p); return abs(w.x) < WINDOW/2 && abs(w.y) < WINDOW/2 }
	plates: [MAX_PLATES]bool
	edges, coarse: int
	for c in 0..<r.n_cells do if inside(r.centre[c]) {
		pc := r.plate[c]
		plates[pc] = true
		for n in ([2]i32{r.nbr[c][0], r.nbr[c][2]}) do edges += int(r.plate[n] != pc)   // east and south
	}
	for c in r.window_cells do if inside(planet.centre[c]) {
		pc := planet.plate[c]
		for n in ([2]i32{planet.nbr[c][0], planet.nbr[c][2]}) do coarse += int(planet.plate[n] != pc)
	}
	n, own := 0, 0
	for p, i in plates do if p { n += 1; own += int(i >= MICRO) }
	fmt.printfln("the regional history: %d plates in the known world, %d of them its own; %.0f km of boundary between them, against %.0f km on the planet's cells; %d basins opened behind arcs in %.0f Myr",
		n, own, f32(edges)*REGION_KM*math.PI/4, f32(coarse)*CELL_KM*math.PI/4, r.splits, REGION_SPAN)
}
