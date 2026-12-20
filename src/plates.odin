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
	turn_splat:   [MAX_PLATES][9]simd.f32x4,
	back_splat:   [MAX_PLATES][9]simd.f32x4,
	plate_quat:   [MAX_PLATES]quaternion128,
	measure_dirty_mask: [2]u64,   // bitmask of plates whose cells or cont flags changed since last measure_reduce
	q_compact_at:  int,           // adaptive q_table compaction threshold
	max_card_km:   f32,           // exact max cardinal neighbor distance + margin (for spread pruning)
	max_diag_km:   f32,           // exact max diagonal neighbor distance + margin (for spread pruning)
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
// scheduled dynamically onto min(cores, MAX_WORKERS) physical threads without heavy OS barriers.
CREW :: 10
MAX_WORKERS :: 32
CREW_WORKER_SPINS :: 4096 when ODIN_ARCH == .arm64 else 300
CREW_MAIN_SPINS   :: 8192 when ODIN_ARCH == .arm64 else 400
BOUND_SUB :: 4
BOUND_PARTS :: CREW*BOUND_SUB
DYN_PARTS :: 32
SEA_PARTS :: 16
SEA_BINS :: 1200
OCEAN_CACHE_N :: 256
HALF_INT_MAX :: 700
Ocean_Cache_Entry :: struct { key: u32, val: f32 }
half_int_depth: [HALF_INT_MAX + 1]f32
half_int_depth_ready: bool
Bound_Edge_Rec :: struct {
	torque:   [3]f32,
	pair_idx: i16,
	pa:       u8,
	flags:    u8,   // 1=border, 2=quiet, 4=contact, 8=slab, 16=tally+1, 32=tally-1
}
Bound_Sub :: struct #align(128) {
	slab_age, old_margin: [MAX_PLATES]f32,
	seeds:                [Globe_Field][dynamic]i32,
	edges:                [dynamic]Bound_Edge_Rec,
}
Account :: struct #align(128) {
	area, cont, slab, slab_age, old_margin: [MAX_PLATES]f32,
	centre, cont_centre, torque:            [MAX_PLATES][3]f32,
	drag:                                   [MAX_PLATES][6]f32,   // symmetric 3x3: d00, d01, d02, d11, d12, d22
	tally, contact, border, quiet:          [dynamic]f32,         // dense [n_alive * n_alive] pair accumulators
	seeds:                                  [Globe_Field][dynamic]i32,
	fixes:                                  [dynamic]Plate_Fix,   // rare accreted or smoothed plate-change cells for q_id update
}
Worker_Scratch :: struct #align(128) {
	mask_dirty:     bool,
	mask:           [][2]u64,
	spread_visited: [dynamic]i32,
	spread_vents:   [dynamic]i32,
	spread_buckets: [64][dynamic]i32,
	ocean_cache:    [OCEAN_CACHE_N]Ocean_Cache_Entry,
}
Dyn_Part :: struct #align(128) {
	gaps:       [dynamic]i32,
	sank:       [dynamic]i32,
	fixes:      [dynamic]Plate_Fix,
	vents:      [dynamic]i32,
	live_arc:   [dynamic]i32,
	cliffs:     [dynamic]i32,
	best_score: f32,
	best_cell:  int,
}
@(thread_local) crew_worker_id: int

crew: struct {
	job_ptr:           uintptr,
	n:                 int,
	parts:             int,
	workers:           int,
	epoch:             u32,   // even = live batch, odd = main updating batch descriptor
	_pad0:             [128]u8,
	state:             u64,   // (u64(epoch) << 32) | u64(next_part)
	_pad1:             [128]u8,
	done_count:        int,
	_pad2:             [128]u8,
	quit:              bool,
	sleeping:          int,
	mu:                sync.Mutex,
	cond:              sync.Cond,
	threads:           [MAX_WORKERS - 1]^thread.Thread,
	accounts:          [CREW]Account,
	bound_subs:        [BOUND_PARTS]Bound_Sub,
	worker:            [MAX_WORKERS]Worker_Scratch,
	// Dynamic-partition scratch buffers (DYN_PARTS > CREW eliminates straggler tails on non-f32-reduction passes).
	dyn:               [DYN_PARTS]Dyn_Part,
	sea_bins:          [SEA_PARTS][SEA_BINS]f64,
	sea_bin_lo:        [SEA_PARTS]i32,
	sea_bin_hi:        [SEA_PARTS]i32,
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
			if spins < CREW_WORKER_SPINS {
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
	crew.workers = clamp(os.get_processor_core_count(), 1, MAX_WORKERS)
	crew.epoch = 0
	crew.state = 0
	crew.done_count = 0
	crew.quit = false
	crew.sleeping = 0
	crew.sea_bins = {}
	heap := runtime.heap_allocator()
	for w in 0..<crew.workers {
		ws := &crew.worker[w]
		ws.mask_dirty = false
		ws.mask = make([][2]u64, 6*GLOBE_BN*GLOBE_BN, heap)
		for &b in ws.spread_buckets do b.allocator = heap
		ws.spread_visited.allocator = heap
		ws.spread_vents.allocator = heap
		for &e in ws.ocean_cache do e = {0xFFFFFFFF, 0}
	}
	for p in 0..<DYN_PARTS {
		d := &crew.dyn[p]
		d.gaps.allocator = heap
		d.sank.allocator = heap
		d.fixes.allocator = heap
		d.vents.allocator = heap
		d.live_arc.allocator = heap
		d.cliffs.allocator = heap
	}
	for &a in crew.accounts {
		for f in Globe_Field do a.seeds[f].allocator = heap
		a.fixes.allocator = heap
		a.tally.allocator = heap
		a.contact.allocator = heap
		a.border.allocator = heap
		a.quiet.allocator = heap
	}
	for &bs in crew.bound_subs {
		for f in Globe_Field do bs.seeds[f].allocator = heap
		bs.edges.allocator = heap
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
	for w in 0..<MAX_WORKERS {
		ws := &crew.worker[w]
		ws.mask_dirty = false
		delete(ws.mask, heap)
		ws.mask = nil
		for &b in ws.spread_buckets { delete(b); b = nil }
		delete(ws.spread_visited); ws.spread_visited = nil
		delete(ws.spread_vents); ws.spread_vents = nil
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
	for &bs in crew.bound_subs {
		for f in Globe_Field do delete(bs.seeds[f])
		delete(bs.edges)
		bs = {}
	}
	for p in 0..<DYN_PARTS {
		d := &crew.dyn[p]
		delete(d.gaps); d.gaps = nil
		delete(d.sank); d.sank = nil
		delete(d.fixes); d.fixes = nil
		delete(d.vents); d.vents = nil
		delete(d.live_arc); d.live_arc = nil
		delete(d.cliffs); d.cliffs = nil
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
		if spins < CREW_MAIN_SPINS {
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

// Match Odin's matrix*vector llvm.fmuladd contraction on FMA targets (x86 FMA, ARM64)
// while keeping separate mul+add on non-FMA targets (zero libm fmaf calls).
fmuladd4 :: #force_inline proc(a, b, c: simd.f32x4) -> simd.f32x4 {
	when intrinsics.has_target_feature("fma") || ODIN_ARCH == .arm64 {
		return simd.fused_mul_add(a, b, c)
	} else {
		return a*b + c
	}
}

// Portable unaligned memory helpers (avoids aligned-load LLVM UB on ARM64; identical codegen on x86-64).
@(private="file") uload_u64    :: #force_inline proc(p: rawptr) -> u64         { return intrinsics.unaligned_load((^u64)(p)) }
@(private="file") ustore_u64   :: #force_inline proc(p: rawptr, v: u64)        { intrinsics.unaligned_store((^u64)(p), v) }
@(private="file") uload_u32    :: #force_inline proc(p: rawptr) -> u32         { return intrinsics.unaligned_load((^u32)(p)) }
@(private="file") ustore_u32   :: #force_inline proc(p: rawptr, v: u32)        { intrinsics.unaligned_store((^u32)(p), v) }
@(private="file") uload_f4     :: #force_inline proc(p: rawptr) -> simd.f32x4  { return intrinsics.unaligned_load((^simd.f32x4)(p)) }
@(private="file") ustore_f4    :: #force_inline proc(p: rawptr, v: simd.f32x4) { intrinsics.unaligned_store((^simd.f32x4)(p), v) }
@(private="file") uload_i4     :: #force_inline proc(p: rawptr) -> simd.i32x4  { return intrinsics.unaligned_load((^simd.i32x4)(p)) }
@(private="file") ustore_i4    :: #force_inline proc(p: rawptr, v: simd.i32x4) { intrinsics.unaligned_store((^simd.i32x4)(p), v) }
@(private="file") uload_u8x16  :: #force_inline proc(p: rawptr) -> simd.u8x16  { return intrinsics.unaligned_load((^simd.u8x16)(p)) }
@(private="file") ustore_u8x16 :: #force_inline proc(p: rawptr, v: simd.u8x16) { intrinsics.unaligned_store((^simd.u8x16)(p), v) }

// Portable SIMD mask predicates: single movmskps/pmovmskb on x86-64, single uminv/umaxv on ARM64 NEON.
@(private="file")
all4 :: #force_inline proc(m: simd.u32x4) -> bool {
	when ODIN_ARCH == .arm64 {
		return simd.reduce_min(m) != 0
	} else {
		ALL4 :: bit_set[0..=3]{0, 1, 2, 3}
		return simd.extract_msbs(m) == ALL4
	}
}
@(private="file")
none4 :: #force_inline proc(m: simd.u32x4) -> bool {
	when ODIN_ARCH == .arm64 {
		return simd.reduce_max(m) == 0
	} else {
		NONE4 :: bit_set[0..=3]{}
		return simd.extract_msbs(m) == NONE4
	}
}
@(private="file")
all16 :: #force_inline proc(m: simd.u8x16) -> bool {
	when ODIN_ARCH == .arm64 {
		return simd.reduce_min(m) != 0
	} else {
		ALL16 :: bit_set[0..=15]{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
		return simd.extract_msbs(m) == ALL16
	}
}
@(private="file")
any16 :: #force_inline proc(m: simd.u8x16) -> bool {
	when ODIN_ARCH == .arm64 {
		return simd.reduce_max(m) != 0
	} else {
		NONE16 :: bit_set[0..=15]{}
		return simd.extract_msbs(m) != NONE16
	}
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

// 4-wide SIMD cube_cell on already-rotated unit vectors (100% bit-identical to cube_cell).
cube_cell_4_xyz :: #force_inline proc(px, py, pz: simd.f32x4) -> simd.i32x4 {
	ax, ay, az := simd_abs4(px), simd_abs4(py), simd_abs4(pz)
	x_dom := simd.lanes_ge(ax, ay) & simd.lanes_ge(ax, az)
	y_dom := simd.lanes_ge(ay, az)
	nu, nv, den: simd.f32x4
	f := -1
	if all4(x_dom) {
		pos := simd.lanes_gt(px, simd.f32x4(0))
		if all4(pos) { f = 0 } else if none4(pos) { f = 1 }
		nu, nv, den = py, pz, ax
	} else if none4(x_dom) && all4(y_dom) {
		pos := simd.lanes_gt(py, simd.f32x4(0))
		if all4(pos) { f = 2 } else if none4(pos) { f = 3 }
		nu, nv, den = pz, px, ay
	} else if none4(x_dom) && none4(y_dom) {
		pos := simd.lanes_gt(pz, simd.f32x4(0))
		if all4(pos) { f = 4 } else if none4(pos) { f = 5 }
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

// 4-wide SIMD rotation + continuous cube-face (f, gi, gj) for exact interval-linearity checks in advect.
cube_cell_4_splat_fg :: #force_inline proc(
	bs: ^[9]simd.f32x4,
	vx, vy, vz: simd.f32x4,
) -> (f: int, gi, gj: simd.f32x4) {
	px := fmuladd4(bs[2], vz, fmuladd4(bs[1], vy, bs[0]*vx))
	py := fmuladd4(bs[5], vz, fmuladd4(bs[4], vy, bs[3]*vx))
	pz := fmuladd4(bs[8], vz, fmuladd4(bs[7], vy, bs[6]*vx))
	ax, ay, az := simd_abs4(px), simd_abs4(py), simd_abs4(pz)
	x_dom := simd.lanes_ge(ax, ay) & simd.lanes_ge(ax, az)
	y_dom := simd.lanes_ge(ay, az)
	nu, nv, den: simd.f32x4
	f = -1
	if all4(x_dom) {
		pos := simd.lanes_gt(px, simd.f32x4(0))
		if all4(pos) { f = 0 } else if none4(pos) { f = 1 }
		nu, nv, den = py, pz, ax
	} else if none4(x_dom) && all4(y_dom) {
		pos := simd.lanes_gt(py, simd.f32x4(0))
		if all4(pos) { f = 2 } else if none4(pos) { f = 3 }
		nu, nv, den = pz, px, ay
	} else if none4(x_dom) && none4(y_dom) {
		pos := simd.lanes_gt(pz, simd.f32x4(0))
		if all4(pos) { f = 4 } else if none4(pos) { f = 5 }
		nu, nv, den = px, py, az
	}
	if f >= 0 {
		u, v := nu/den, nv/den
		one := simd.f32x4(1)
		w_c := simd.f32x4(WARP)
		half_n := simd.f32x4(0.5*GLOBE_N)
		wu := u*(one + w_c*(one - simd_abs4(u)))
		wv := v*(one + w_c*(one - simd_abs4(v)))
		gi = (wu + one)*half_n
		gj = (wv + one)*half_n
	}
	return
}

// 4-wide SIMD rotation + cube_cell using pre-splatted rotation matrix columns (100% bit-identical to cube_cell(m * centre[c])).
cube_cell_4_splat :: #force_inline proc(
	m00, m01, m02, m10, m11, m12, m20, m21, m22: simd.f32x4,
	vx, vy, vz: simd.f32x4,
) -> simd.i32x4 {
	px := fmuladd4(m02, vz, fmuladd4(m01, vy, m00*vx))
	py := fmuladd4(m12, vz, fmuladd4(m11, vy, m10*vx))
	pz := fmuladd4(m22, vz, fmuladd4(m21, vy, m20*vx))
	return cube_cell_4_xyz(px, py, pz)
}

// Portable 4-wide SIMD exp(x) for negative x in [-87, 0] (max rel error < 2e-7; SSE2 + NEON).
exp_f32x4_neg :: #force_inline proc(x: simd.f32x4) -> simd.f32x4 {
	LOG2E  :: f32(1.4426950408889634)
	LN2_HI :: f32(0.693145751953125)
	LN2_LO :: f32(1.428606765330187e-6)
	ki := simd.max(simd.i32x4(x*simd.f32x4(LOG2E) - simd.f32x4(0.5)), simd.i32x4(-126))
	kf := simd.f32x4(ki)
	r := (x - kf*simd.f32x4(LN2_HI)) - kf*simd.f32x4(LN2_LO)
	one := simd.f32x4(1.0)
	p := one + r*(one + r*(simd.f32x4(0.5) + r*(simd.f32x4(1.0/6.0) + r*(simd.f32x4(1.0/24.0) + r*(simd.f32x4(1.0/120.0) + r*simd.f32x4(1.0/720.0))))))
	pow2 := transmute(simd.f32x4)simd.shl(simd.u32x4(ki + simd.i32x4(127)), simd.u32x4(23))
	return p*pow2
}

// 4-wide SIMD rotation + cube_block using pre-splatted rotation matrix columns (100% bit-identical).
cube_block_4_splat :: #force_inline proc(ts: ^[9]simd.f32x4, vx, vy, vz: simd.f32x4) -> [4]int {
	px := fmuladd4(ts[2], vz, fmuladd4(ts[1], vy, ts[0]*vx))
	py := fmuladd4(ts[5], vz, fmuladd4(ts[4], vy, ts[3]*vx))
	pz := fmuladd4(ts[8], vz, fmuladd4(ts[7], vy, ts[6]*vx))
	ax, ay, az := simd_abs4(px), simd_abs4(py), simd_abs4(pz)
	x_dom := simd.lanes_ge(ax, ay) & simd.lanes_ge(ax, az)
	y_dom := simd.lanes_ge(ay, az)
	nu, nv, den: simd.f32x4
	f := -1
	if all4(x_dom) {
		pos := simd.lanes_gt(px, simd.f32x4(0))
		if all4(pos) { f = 0 } else if none4(pos) { f = 1 }
		nu, nv, den = py, pz, ax
	} else if none4(x_dom) && all4(y_dom) {
		pos := simd.lanes_gt(py, simd.f32x4(0))
		if all4(pos) { f = 2 } else if none4(pos) { f = 3 }
		nu, nv, den = pz, px, ay
	} else if none4(x_dom) && none4(y_dom) {
		pos := simd.lanes_gt(pz, simd.f32x4(0))
		if all4(pos) { f = 4 } else if none4(pos) { f = 5 }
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
	up8 := u64(up)*0x0101010101010101
	up16 := simd.u8x16(up)
	ALL4  :: bit_set[0..=3]{0, 1, 2, 3}
	ALL16 :: bit_set[0..=15]{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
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
	// Exact interval-linearity skip: plate rotation <= 2.9 deg, so over an 8-cell row interval
	// the warp+rotation nonlinearity is < 0.02 cells; projecting 4 endpoints (c, c+8, c+16, c+24)
	// in ONE SIMD call skips reading cx/cy/cz and computing cube_cell on all interior cells!
	for c + 25 <= end {
		vx := simd.f32x4{cx_arr[c], cx_arr[c + 8], cx_arr[c + 16], cx_arr[c + 24]}
		vy := simd.f32x4{cy_arr[c], cy_arr[c + 8], cy_arr[c + 16], cy_arr[c + 24]}
		vz := simd.f32x4{cz_arr[c], cz_arr[c + 8], cz_arr[c + 16], cz_arr[c + 24]}
		f, gi, gj := cube_cell_4_splat_fg(bs, vx, vy, vz)
		if f < 0 do break
		ii := simd.i32x4(gi)
		jj := simd.i32x4(gj)
		fi := gi - simd.f32x4(ii)
		fj := gj - simd.f32x4(jj)
		safe := simd.lanes_ge(gi, simd.f32x4(0.04)) & simd.lanes_le(gi, simd.f32x4(255.96)) &
		        simd.lanes_ge(gj, simd.f32x4(0.04)) & simd.lanes_le(gj, simd.f32x4(255.96)) &
		        simd.lanes_ge(fi, simd.f32x4(0.04)) & simd.lanes_le(fi, simd.f32x4(0.96)) &
		        simd.lanes_ge(fj, simd.f32x4(0.04)) & simd.lanes_le(fj, simd.f32x4(0.96))
		smask := simd.extract_msbs(safe)
		iia := simd.to_array(ii)
		jja := simd.to_array(jj)
		if smask == ALL4 &&
		   iia[1] == iia[0] + 8 && iia[2] == iia[0] + 16 && iia[3] == iia[0] + 24 &&
		   jja[1] == jja[0] && jja[2] == jja[0] && jja[3] == jja[0] {
			k0 := (f*GLOBE_N + int(jja[0]))*GLOBE_N + int(iia[0])
			if all16(simd.lanes_eq(uload_u8x16(&plates[k0]), up16)) && uload_u64(&plates[k0 + 16]) == up8 {
				ustore_u8x16(&nplates[c], up16)
				ustore_u64(&nplates[c + 16], up8)
				ustore_u8x16(&nconts[c], uload_u8x16(&conts[k0]))
				ustore_u64(&nconts[c + 16], uload_u64(&conts[k0 + 16]))
				ustore_f4(&nthicks[c], uload_f4(&thicks[k0]))
				ustore_f4(&nthicks[c + 4], uload_f4(&thicks[k0 + 4]))
				ustore_f4(&nthicks[c + 8], uload_f4(&thicks[k0 + 8]))
				ustore_f4(&nthicks[c + 12], uload_f4(&thicks[k0 + 12]))
				ustore_f4(&nthicks[c + 16], uload_f4(&thicks[k0 + 16]))
				ustore_f4(&nthicks[c + 20], uload_f4(&thicks[k0 + 20]))
				ustore_f4(&nborns[c], uload_f4(&borns[k0]))
				ustore_f4(&nborns[c + 4], uload_f4(&borns[k0 + 4]))
				ustore_f4(&nborns[c + 8], uload_f4(&borns[k0 + 8]))
				ustore_f4(&nborns[c + 12], uload_f4(&borns[k0 + 12]))
				ustore_f4(&nborns[c + 16], uload_f4(&borns[k0 + 16]))
				ustore_f4(&nborns[c + 20], uload_f4(&borns[k0 + 20]))
				ustore_u8x16(&nq_ids[c], uload_u8x16(&q_ids[k0]))
				ustore_u8x16(&nq_ids[c + 8], uload_u8x16(&q_ids[k0 + 8]))
				ustore_u8x16(&nq_ids[c + 16], uload_u8x16(&q_ids[k0 + 16]))
				if rec {
					srcs := raw_data(g.src)
					#unroll for q in 0..<24 do srcs[c + q] = i32(k0 + q)
				}
				c += 24
				continue
			}
		}
		// Per-8-cell interval fallback within the 24-cell chunk!
		for seg in 0..<3 {
			cs := c + seg*8
			if (seg in smask) && ((seg + 1) in smask) && iia[seg + 1] == iia[seg] + 8 && jja[seg + 1] == jja[seg] {
				k0 := (f*GLOBE_N + int(jja[seg]))*GLOBE_N + int(iia[seg])
				if uload_u64(&plates[k0]) == up8 {
					ustore_u64(&nplates[cs], up8)
					ustore_u64(&nconts[cs], uload_u64(&conts[k0]))
					ustore_f4(&nthicks[cs], uload_f4(&thicks[k0]))
					ustore_f4(&nthicks[cs + 4], uload_f4(&thicks[k0 + 4]))
					ustore_f4(&nborns[cs], uload_f4(&borns[k0]))
					ustore_f4(&nborns[cs + 4], uload_f4(&borns[k0 + 4]))
					ustore_u8x16(&nq_ids[cs], uload_u8x16(&q_ids[k0]))
					if rec {
						srcs := raw_data(g.src)
						#unroll for q in 0..<8 do srcs[cs + q] = i32(k0 + q)
					}
					continue
				}
			}
			project_tile_32(bs, cx_arr, cy_arr, cz_arr, cs, 8, &ks)
			for m := 0; m < 8; m += 4 {
				cm := cs + m
				k0, k1, k2, k3 := int(ks[m]), int(ks[m + 1]), int(ks[m + 2]), int(ks[m + 3])
				if k1 == k0 + 1 && k2 == k0 + 2 && k3 == k0 + 3 && uload_u32(&plates[k0]) == up4 {
					ustore_u32(&nplates[cm], up4)
					ustore_u32(&nconts[cm], uload_u32(&conts[k0]))
					ustore_f4(&nthicks[cm], uload_f4(&thicks[k0]))
					ustore_f4(&nborns[cm], uload_f4(&borns[k0]))
					ustore_u64(&nq_ids[cm], uload_u64(&q_ids[k0]))
					if rec { srcs := raw_data(g.src); srcs[cm], srcs[cm + 1], srcs[cm + 2], srcs[cm + 3] = i32(k0), i32(k1), i32(k2), i32(k3) }
				} else if plates[k0] == up && plates[k1] == up && plates[k2] == up && plates[k3] == up {
					ustore_u32(&nplates[cm], up4)
					nconts[cm], nconts[cm + 1], nconts[cm + 2], nconts[cm + 3] = conts[k0], conts[k1], conts[k2], conts[k3]
					nthicks[cm], nthicks[cm + 1], nthicks[cm + 2], nthicks[cm + 3] = thicks[k0], thicks[k1], thicks[k2], thicks[k3]
					nborns[cm], nborns[cm + 1], nborns[cm + 2], nborns[cm + 3] = borns[k0], borns[k1], borns[k2], borns[k3]
					nq_ids[cm], nq_ids[cm + 1], nq_ids[cm + 2], nq_ids[cm + 3] = q_ids[k0], q_ids[k1], q_ids[k2], q_ids[k3]
					if rec { srcs := raw_data(g.src); srcs[cm], srcs[cm + 1], srcs[cm + 2], srcs[cm + 3] = i32(k0), i32(k1), i32(k2), i32(k3) }
				} else {
					for q in 0..<4 {
						cq := cm + q
						kq := int(ks[m + q])
						if plates[kq] == up {
							nplates[cq] = up; nconts[cq] = conts[kq]; nthicks[cq] = thicks[kq]; nborns[cq] = borns[kq]; nq_ids[cq] = q_ids[kq]
							if rec do g.src[cq] = i32(kq)
						} else {
							nplates[cq] = 255; nconts[cq] = false; nthicks[cq] = 0; nborns[cq] = 0; nq_ids[cq] = 0
							if rec do g.src[cq] = -1
							g.fresh[cq] = 255
							append(gaps, i32(cq))
						}
					}
				}
			}
		}
		c += 24
	}
	for c + 4 <= end {
		n := min(32, (end - c) &~ 3)
		project_tile_32(bs, cx_arr, cy_arr, cz_arr, c, n, &ks)
		for m := 0; m < n; {
			cm := c + m
			if m + 16 <= n {
				v0 := uload_i4(&ks[m])
				k0 := int(simd.extract(v0, 0))
				base := simd.i32x4(i32(k0))
				eq_k := simd.lanes_eq(v0, base + simd.i32x4{0, 1, 2, 3}) &
				        simd.lanes_eq(uload_i4(&ks[m + 4]), base + simd.i32x4{4, 5, 6, 7}) &
				        simd.lanes_eq(uload_i4(&ks[m + 8]), base + simd.i32x4{8, 9, 10, 11}) &
				        simd.lanes_eq(uload_i4(&ks[m + 12]), base + simd.i32x4{12, 13, 14, 15})
				if all4(eq_k) && all16(simd.lanes_eq(uload_u8x16(&plates[k0]), up16)) {
					ustore_u8x16(&nplates[cm], up16)
					ustore_u8x16(&nconts[cm], uload_u8x16(&conts[k0]))
					ustore_f4(&nthicks[cm], uload_f4(&thicks[k0]))
					ustore_f4(&nthicks[cm + 4], uload_f4(&thicks[k0 + 4]))
					ustore_f4(&nthicks[cm + 8], uload_f4(&thicks[k0 + 8]))
					ustore_f4(&nthicks[cm + 12], uload_f4(&thicks[k0 + 12]))
					ustore_f4(&nborns[cm], uload_f4(&borns[k0]))
					ustore_f4(&nborns[cm + 4], uload_f4(&borns[k0 + 4]))
					ustore_f4(&nborns[cm + 8], uload_f4(&borns[k0 + 8]))
					ustore_f4(&nborns[cm + 12], uload_f4(&borns[k0 + 12]))
					ustore_u8x16(&nq_ids[cm], uload_u8x16(&q_ids[k0]))
					ustore_u8x16(&nq_ids[cm + 8], uload_u8x16(&q_ids[k0 + 8]))
					if rec {
						srcs := raw_data(g.src)
						#unroll for q in 0..<16 do srcs[cm + q] = i32(k0 + q)
					}
					m += 16
					continue
				}
			}
			k0, k1, k2, k3 := int(ks[m]), int(ks[m + 1]), int(ks[m + 2]), int(ks[m + 3])
			if k1 == k0 + 1 && k2 == k0 + 2 && k3 == k0 + 3 && uload_u32(&plates[k0]) == up4 {
				ustore_u32(&nplates[cm], up4)
				ustore_u32(&nconts[cm], uload_u32(&conts[k0]))
				ustore_f4(&nthicks[cm], uload_f4(&thicks[k0]))
				ustore_f4(&nborns[cm], uload_f4(&borns[k0]))
				ustore_u64(&nq_ids[cm], uload_u64(&q_ids[k0]))
				if rec {
					srcs := raw_data(g.src)
					srcs[cm], srcs[cm + 1], srcs[cm + 2], srcs[cm + 3] = i32(k0), i32(k1), i32(k2), i32(k3)
				}
			} else {
				if m + 12 <= n {
					#unroll for q in 0..<4 {
						pk := int(ks[m + 8 + q])
						intrinsics.prefetch_read_data(&plates[pk], 3)
						intrinsics.prefetch_read_data(&thicks[pk], 3)
						intrinsics.prefetch_read_data(&borns[pk], 3)
					}
				}
				if plates[k0] == up && plates[k1] == up && plates[k2] == up && plates[k3] == up {
					ustore_u32(&nplates[cm], up4)
					nconts[cm], nconts[cm + 1], nconts[cm + 2], nconts[cm + 3] = conts[k0], conts[k1], conts[k2], conts[k3]
					nthicks[cm], nthicks[cm + 1], nthicks[cm + 2], nthicks[cm + 3] = thicks[k0], thicks[k1], thicks[k2], thicks[k3]
					nborns[cm], nborns[cm + 1], nborns[cm + 2], nborns[cm + 3] = borns[k0], borns[k1], borns[k2], borns[k3]
					nq_ids[cm], nq_ids[cm + 1], nq_ids[cm + 2], nq_ids[cm + 3] = q_ids[k0], q_ids[k1], q_ids[k2], q_ids[k3]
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
			m += 4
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
		ustore_i4(&out[m], cube_cell_4_splat(m00, m01, m02, m10, m11, m12, m20, m21, m22, uload_f4(&cx_arr[cm]), uload_f4(&cy_arr[cm]), uload_f4(&cz_arr[cm])))
	}
	}
}

@(private="file")
has_byte_u64 :: #force_inline proc(x, pat: u64) -> bool {
	v := x ~ pat
	return ((v - 0x0101010101010101) &~ v & 0x8080808080808080) != 0
}

@(private="file")
advect_pair_span :: #force_no_inline proc(g: ^Globe, gaps, sank_cells: ^[dynamic]i32, fixes: ^[dynamic]Plate_Fix, p0, p1, c_start, end: int) {
	#no_bounds_check {
	up0, up1 := u8(p0), u8(p1)
	up0_4, up1_4 := u32(up0)*0x01010101, u32(up1)*0x01010101
	up0_8, up1_8 := u64(up0)*0x0101010101010101, u64(up1)*0x0101010101010101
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
	// Interval-linearity skip for 2-plate spans: ~75% of cells in a pair block belong purely
	// to one plate; projecting 4 endpoints per plate skips per-cell projections on 8-cell segments!
	for c + 25 <= end {
		vx := simd.f32x4{cx_arr[c], cx_arr[c + 8], cx_arr[c + 16], cx_arr[c + 24]}
		vy := simd.f32x4{cy_arr[c], cy_arr[c + 8], cy_arr[c + 16], cy_arr[c + 24]}
		vz := simd.f32x4{cz_arr[c], cz_arr[c + 8], cz_arr[c + 16], cz_arr[c + 24]}
		fa, gia, gja := cube_cell_4_splat_fg(bs0, vx, vy, vz)
		fb, gib, gjb := cube_cell_4_splat_fg(bs1, vx, vy, vz)
		if fa < 0 || fb < 0 do break
		iia_v, jja_v := simd.i32x4(gia), simd.i32x4(gja)
		fia, fja := gia - simd.f32x4(iia_v), gja - simd.f32x4(jja_v)
		sm_a := simd.extract_msbs(
			simd.lanes_ge(gia, simd.f32x4(0.04)) & simd.lanes_le(gia, simd.f32x4(255.96)) &
			simd.lanes_ge(gja, simd.f32x4(0.04)) & simd.lanes_le(gja, simd.f32x4(255.96)) &
			simd.lanes_ge(fia, simd.f32x4(0.04)) & simd.lanes_le(fia, simd.f32x4(0.96)) &
			simd.lanes_ge(fja, simd.f32x4(0.04)) & simd.lanes_le(fja, simd.f32x4(0.96)),
		)
		iib_v, jjb_v := simd.i32x4(gib), simd.i32x4(gjb)
		fib, fjb := gib - simd.f32x4(iib_v), gjb - simd.f32x4(jjb_v)
		sm_b := simd.extract_msbs(
			simd.lanes_ge(gib, simd.f32x4(0.04)) & simd.lanes_le(gib, simd.f32x4(255.96)) &
			simd.lanes_ge(gjb, simd.f32x4(0.04)) & simd.lanes_le(gjb, simd.f32x4(255.96)) &
			simd.lanes_ge(fib, simd.f32x4(0.04)) & simd.lanes_le(fib, simd.f32x4(0.96)) &
			simd.lanes_ge(fjb, simd.f32x4(0.04)) & simd.lanes_le(fjb, simd.f32x4(0.96)),
		)
		iia, jja := simd.to_array(iia_v), simd.to_array(jja_v)
		iib, jjb := simd.to_array(iib_v), simd.to_array(jjb_v)
		for seg in 0..<3 {
			cs := c + seg*8
			lin_a := (seg in sm_a) && ((seg + 1) in sm_a) && iia[seg + 1] == iia[seg] + 8 && jja[seg + 1] == jja[seg]
			lin_b := (seg in sm_b) && ((seg + 1) in sm_b) && iib[seg + 1] == iib[seg] + 8 && jjb[seg + 1] == jjb[seg]
			if lin_a && lin_b {
				ka := (fa*GLOBE_N + int(jja[seg]))*GLOBE_N + int(iia[seg])
				kb := (fb*GLOBE_N + int(jjb[seg]))*GLOBE_N + int(iib[seg])
				pa8 := uload_u64(&plates[ka])
				pb8 := uload_u64(&plates[kb])
				if pa8 == up0_8 && !has_byte_u64(pb8, up1_8) {
					ustore_u64(&nplates[cs], up0_8)
					ustore_u64(&nconts[cs], uload_u64(&conts[ka]))
					ustore_f4(&nthicks[cs], uload_f4(&thicks[ka]))
					ustore_f4(&nthicks[cs + 4], uload_f4(&thicks[ka + 4]))
					ustore_f4(&nborns[cs], uload_f4(&borns[ka]))
					ustore_f4(&nborns[cs + 4], uload_f4(&borns[ka + 4]))
					ustore_u8x16(&nq_ids[cs], uload_u8x16(&q_ids[ka]))
					if rec { srcs := raw_data(g.src); #unroll for q in 0..<8 do srcs[cs + q] = i32(ka + q) }
					continue
				}
				if pb8 == up1_8 && !has_byte_u64(pa8, up0_8) {
					ustore_u64(&nplates[cs], up1_8)
					ustore_u64(&nconts[cs], uload_u64(&conts[kb]))
					ustore_f4(&nthicks[cs], uload_f4(&thicks[kb]))
					ustore_f4(&nthicks[cs + 4], uload_f4(&thicks[kb + 4]))
					ustore_f4(&nborns[cs], uload_f4(&borns[kb]))
					ustore_f4(&nborns[cs + 4], uload_f4(&borns[kb + 4]))
					ustore_u8x16(&nq_ids[cs], uload_u8x16(&q_ids[kb]))
					if rec { srcs := raw_data(g.src); #unroll for q in 0..<8 do srcs[cs + q] = i32(kb + q) }
					continue
				}
			}
			project_tile_32(bs0, cx_arr, cy_arr, cz_arr, cs, 8, &ka_buf)
			project_tile_32(bs1, cx_arr, cy_arr, cz_arr, cs, 8, &kb_buf)
			for m := 0; m < 8; m += 4 {
				cm := cs + m
				a0, a1, a2, a3 := int(ka_buf[m]), int(ka_buf[m + 1]), int(ka_buf[m + 2]), int(ka_buf[m + 3])
				k0, k1, k2, k3 := int(kb_buf[m]), int(kb_buf[m + 1]), int(kb_buf[m + 2]), int(kb_buf[m + 3])
				ma := int(plates[a0] == up0) | (int(plates[a1] == up0) << 1) | (int(plates[a2] == up0) << 2) | (int(plates[a3] == up0) << 3)
				mb := int(plates[k0] == up1) | (int(plates[k1] == up1) << 1) | (int(plates[k2] == up1) << 2) | (int(plates[k3] == up1) << 3)
				if ma == 15 && mb == 0 {
					ustore_u32(&nplates[cm], up0_4)
					if a1 == a0 + 1 && a2 == a0 + 2 && a3 == a0 + 3 {
						ustore_u32(&nconts[cm], uload_u32(&conts[a0]))
						ustore_f4(&nthicks[cm], uload_f4(&thicks[a0]))
						ustore_f4(&nborns[cm], uload_f4(&borns[a0]))
						ustore_u64(&nq_ids[cm], uload_u64(&q_ids[a0]))
					} else {
						nconts[cm], nconts[cm + 1], nconts[cm + 2], nconts[cm + 3] = conts[a0], conts[a1], conts[a2], conts[a3]
						nthicks[cm], nthicks[cm + 1], nthicks[cm + 2], nthicks[cm + 3] = thicks[a0], thicks[a1], thicks[a2], thicks[a3]
						nborns[cm], nborns[cm + 1], nborns[cm + 2], nborns[cm + 3] = borns[a0], borns[a1], borns[a2], borns[a3]
						nq_ids[cm], nq_ids[cm + 1], nq_ids[cm + 2], nq_ids[cm + 3] = q_ids[a0], q_ids[a1], q_ids[a2], q_ids[a3]
					}
					if rec { srcs := raw_data(g.src); srcs[cm], srcs[cm + 1], srcs[cm + 2], srcs[cm + 3] = i32(a0), i32(a1), i32(a2), i32(a3) }
				} else if mb == 15 && ma == 0 {
					ustore_u32(&nplates[cm], up1_4)
					if k1 == k0 + 1 && k2 == k0 + 2 && k3 == k0 + 3 {
						ustore_u32(&nconts[cm], uload_u32(&conts[k0]))
						ustore_f4(&nthicks[cm], uload_f4(&thicks[k0]))
						ustore_f4(&nborns[cm], uload_f4(&borns[k0]))
						ustore_u64(&nq_ids[cm], uload_u64(&q_ids[k0]))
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
		}
		c += 24
	}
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
				ustore_u32(&nplates[cm], up0_4)
				if a1 == a0 + 1 && a2 == a0 + 2 && a3 == a0 + 3 {
					ustore_u32(&nconts[cm], uload_u32(&conts[a0]))
					ustore_f4(&nthicks[cm], uload_f4(&thicks[a0]))
					ustore_f4(&nborns[cm], uload_f4(&borns[a0]))
					ustore_u64(&nq_ids[cm], uload_u64(&q_ids[a0]))
				} else {
					if m + 12 <= n {
						#unroll for q in 0..<4 {
							pk := int(ka_buf[m + 8 + q])
							intrinsics.prefetch_read_data(&thicks[pk], 3)
							intrinsics.prefetch_read_data(&borns[pk], 3)
						}
					}
					nconts[cm], nconts[cm + 1], nconts[cm + 2], nconts[cm + 3] = conts[a0], conts[a1], conts[a2], conts[a3]
					nthicks[cm], nthicks[cm + 1], nthicks[cm + 2], nthicks[cm + 3] = thicks[a0], thicks[a1], thicks[a2], thicks[a3]
					nborns[cm], nborns[cm + 1], nborns[cm + 2], nborns[cm + 3] = borns[a0], borns[a1], borns[a2], borns[a3]
					nq_ids[cm], nq_ids[cm + 1], nq_ids[cm + 2], nq_ids[cm + 3] = q_ids[a0], q_ids[a1], q_ids[a2], q_ids[a3]
				}
				if rec { srcs := raw_data(g.src); srcs[cm], srcs[cm + 1], srcs[cm + 2], srcs[cm + 3] = i32(a0), i32(a1), i32(a2), i32(a3) }
			} else if mb == 15 && ma == 0 {
				ustore_u32(&nplates[cm], up1_4)
				if k1 == k0 + 1 && k2 == k0 + 2 && k3 == k0 + 3 {
					ustore_u32(&nconts[cm], uload_u32(&conts[k0]))
					ustore_f4(&nthicks[cm], uload_f4(&thicks[k0]))
					ustore_f4(&nborns[cm], uload_f4(&borns[k0]))
					ustore_u64(&nq_ids[cm], uload_u64(&q_ids[k0]))
				} else {
					if m + 12 <= n {
						#unroll for q in 0..<4 {
							pk := int(kb_buf[m + 8 + q])
							intrinsics.prefetch_read_data(&thicks[pk], 3)
							intrinsics.prefetch_read_data(&borns[pk], 3)
						}
					}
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

// 4-point SIMD noise3 (100% IEEE-754 bit-identical to 4 scalar noise3 calls; portable SSE2 + NEON).
noise3_4 :: proc(px, py, pz: simd.f32x4, wave: f32, octaves: int, s: u32) -> simd.f32x4 {
	sum := simd.f32x4(0)
	amp := f32(1)
	total := f32(0)
	planet4 := simd.f32x4(PLANET)
	wave4 := simd.f32x4(wave)
	qx := (px*planet4)/wave4
	qy := (py*planet4)/wave4
	qz := (pz*planet4)/wave4
	MUL_X := simd.u32x4(0x9E3779B1)
	MUL_Y := simd.u32x4(0x85EBCA77)
	MUL_1 := simd.u32x4(0x2C1B3C6D)
	MUL_2 := simd.u32x4(0x297A2D39)
	SH_15 := simd.u32x4(15)
	SH_12 := simd.u32x4(12)
	SH_8  := simd.u32x4(8)
	SCALE := simd.f32x4(1.0/16777216.0)
	ONE   := simd.f32x4(1)
	TWO   := simd.f32x4(2)
	THREE := simd.f32x4(3)
	C203  := simd.f32x4(2.03)
	C171  := simd.f32x4(17.1)
	C7919 := simd.i32x4(7919)
	U1    := simd.u32x4(1)
	U7919 := simd.u32x4(7919)
	U7920 := simd.u32x4(7920)
	floor4 :: #force_inline proc(x: simd.f32x4) -> (i: simd.i32x4, f: simd.f32x4) {
		i = simd.i32x4(x)
		f = simd.f32x4(i)
		lt := transmute(simd.i32x4)simd.lanes_lt(x, f)
		i += lt
		f = simd.f32x4(i)
		return
	}
	hash_f :: #force_inline proc(x_mix, y_mix, m1, m2, s15, s12, s8: simd.u32x4, scale: simd.f32x4) -> simd.f32x4 {
		h := x_mix ~ y_mix
		h ~= simd.shr(h, s15); h *= m1
		h ~= simd.shr(h, s12); h *= m2
		h ~= simd.shr(h, s15)
		return simd.f32x4(simd.shr(h, s8))*scale
	}
	for o in 0..<octaves {
		ix, fx := floor4(qx)
		iy, fy := floor4(qy)
		iz, fz := floor4(qz)
		tx, ty, tz := qx - fx, qy - fy, qz - fz
		tx = tx*tx*(THREE - TWO*tx)
		ty = ty*ty*(THREE - TWO*ty)
		tz = tz*tz*(THREE - TWO*tz)
		ox, oy, oz := ONE - tx, ONE - ty, ONE - tz
		bx := transmute(simd.u32x4)(ix + C7919*iz)
		smix := simd.u32x4((s + u32(o))*0xC2B2AE3D)
		uy := transmute(simd.u32x4)iy
		vy0 := (uy*MUL_Y) ~ smix
		vy1 := ((uy + U1)*MUL_Y) ~ smix
		vx00 := bx*MUL_X
		vx10 := (bx + U1)*MUL_X
		vx01 := (bx + U7919)*MUL_X
		vx11 := (bx + U7920)*MUL_X
		w00 := ox*oy
		w10 := tx*oy
		w01 := ox*ty
		w11 := tx*ty
		v := (w00*oz)*hash_f(vx00, vy0, MUL_1, MUL_2, SH_15, SH_12, SH_8, SCALE)
		v += (w10*oz)*hash_f(vx10, vy0, MUL_1, MUL_2, SH_15, SH_12, SH_8, SCALE)
		v += (w01*oz)*hash_f(vx00, vy1, MUL_1, MUL_2, SH_15, SH_12, SH_8, SCALE)
		v += (w11*oz)*hash_f(vx10, vy1, MUL_1, MUL_2, SH_15, SH_12, SH_8, SCALE)
		v += (w00*tz)*hash_f(vx01, vy0, MUL_1, MUL_2, SH_15, SH_12, SH_8, SCALE)
		v += (w10*tz)*hash_f(vx11, vy0, MUL_1, MUL_2, SH_15, SH_12, SH_8, SCALE)
		v += (w01*tz)*hash_f(vx01, vy1, MUL_1, MUL_2, SH_15, SH_12, SH_8, SCALE)
		v += (w11*tz)*hash_f(vx11, vy1, MUL_1, MUL_2, SH_15, SH_12, SH_8, SCALE)
		sum += simd.f32x4(amp)*(TWO*v - ONE)
		total += amp
		amp *= 0.5
		qx = qx*C203 + C171
		qy = qy*C203 + C171
		qz = qz*C203 + C171
	}
	return sum/simd.f32x4(total)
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

@(private="file") q_compact_remap: []i32

// Compact planet's quaternion palette when it grows past adaptive threshold (parallel remap).
@(private="file")
q_palette_compact :: proc(g: ^Globe) {
	old_n := len(g.q_table)
	remap := make([]i32, old_n, context.temp_allocator)
	slice.fill(remap, -1)
	new_n := 0
	#no_bounds_check {
	q_ids := raw_data(g.q_id)
	rm := raw_data(remap)
	for c in 0..<len(g.q_id) {
		id := q_ids[c]
		if rm[id] < 0 {
			rm[id] = i32(new_n)
			new_n += 1
		}
	}
	}
	new_q := make([]quaternion128, new_n, context.temp_allocator)
	new_o := make([]u8, new_n, context.temp_allocator)
	#no_bounds_check for old_id in 0..<old_n do if ni := remap[old_id]; ni >= 0 {
		new_q[ni] = g.q_table[old_id]
		new_o[ni] = g.q_owner[old_id]
	}
	resize_dynamic_array(&g.q_table, new_n)
	resize_dynamic_array(&g.q_owner, new_n)
	copy(g.q_table[:], new_q)
	copy(g.q_owner[:], new_o)
	q_compact_remap = remap
	crew_run_dyn(len(g.q_id), proc(id, lo, hi: int) {
		#no_bounds_check {
		q_ids := raw_data(globe.q_id)
		rm := raw_data(q_compact_remap)
		for c in lo..<hi do q_ids[c] = u16(rm[q_ids[c]])
		}
	})
	g.q_compact_at = min(max(new_n*2, 16384), 52000)
}

// Fast open-addressed lookup/insert for (old_qid, new_plate) -> new_qid (zero map overhead).
@(private="file")
q_fix_lookup_or_add :: #force_inline proc(
	g: ^Globe, keys: [^]u32, vals: [^]u16, mask: u32, old: u16, new_plate: u8,
) -> u16 {
	#no_bounds_check {
	key := (u32(old) << 8) | u32(new_plate)
	slot := (key*0x9E3779B1) & mask
	for {
		k := keys[slot]
		if k == key do return vals[slot]
		if k == 0xFFFFFFFF {
			ni := u16(len(g.q_table))
			append(&g.q_table, g.q_table[old])
			append(&g.q_owner, new_plate)
			keys[slot] = key
			vals[slot] = ni
			return ni
		}
		slot = (slot + 1) & mask
	}
	}
}

// Re-home q_ids on planet for cells that changed plate (accretion or smoothing), preserving exact q.
@(private="file")
apply_q_fixes_list :: proc(g: ^Globe, q_ids: []u16, lists: []Dyn_Part) {
	total := 0
	for &d in lists do total += len(d.fixes)
	if total == 0 do return
	if len(g.q_table) + total > 60000 do q_palette_compact(g)
	cap_n := u32(64)
	for int(cap_n) < total*2 do cap_n <<= 1
	keys := make([]u32, cap_n, context.temp_allocator)
	vals := make([]u16, cap_n, context.temp_allocator)
	slice.fill(keys, u32(0xFFFFFFFF))
	kp, vp := raw_data(keys), raw_data(vals)
	mask := cap_n - 1
	#no_bounds_check {
	qp := raw_data(q_ids)
	for &d in lists do for fix in d.fixes {
		old := qp[fix.c]
		if g.q_owner[old] == fix.new_plate do continue
		qp[fix.c] = q_fix_lookup_or_add(g, kp, vp, mask, old, fix.new_plate)
	}
	}
}
@(private="file")
apply_q_fixes :: proc(g: ^Globe, q_ids: []u16) {
	total := 0
	for &a in crew.accounts do total += len(a.fixes)
	if total == 0 do return
	if len(g.q_table) + total > 60000 do q_palette_compact(g)
	cap_n := u32(64)
	for int(cap_n) < total*2 do cap_n <<= 1
	keys := make([]u32, cap_n, context.temp_allocator)
	vals := make([]u16, cap_n, context.temp_allocator)
	slice.fill(keys, u32(0xFFFFFFFF))
	kp, vp := raw_data(keys), raw_data(vals)
	mask := cap_n - 1
	#no_bounds_check {
	qp := raw_data(q_ids)
	for &a in crew.accounts do for fix in a.fixes {
		old := qp[fix.c]
		if g.q_owner[old] == fix.new_plate do continue
		qp[fix.c] = q_fix_lookup_or_add(g, kp, vp, mask, old, fix.new_plate)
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
	if !half_int_depth_ready {
		for k in 0..=HALF_INT_MAX do half_int_depth[k] = 5651 - 2473*math.exp(-0.0278*(f32(k)*0.5))
		half_int_depth_ready = true
	}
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

	// Pass 1 (parallel): centre, unscaled area, block, setback, continent shape (4-wide SIMD noise3_4).
	crew_run_dyn(GLOBE_CELLS, proc(id, lo, hi: int) {
		#no_bounds_check {
		g := globe
		mid := init_ctx.mid
		s := init_ctx.s
		ws77 := world_seed + 77
		centres := raw_data(g.centre)
		cxs, cys, czs := raw_data(g.cx), raw_data(g.cy), raw_data(g.cz)
		areas := raw_data(g.area)
		blocks := raw_data(g.block)
		setbacks := raw_data(g.setback)
		shapes := raw_data(init_ctx.shape)
		c := lo
		for c + 4 <= hi {
			#unroll for m in 0..<4 {
				cm := c + m
				f := cm >> 16
				j := (cm >> 8) & 255
				i := cm & 255
				x := face_point(f, init_ctx.unwarp_mid[i], init_ctx.unwarp_mid[j])
				centres[cm] = x
				cxs[cm], cys[cm], czs[cm] = x.x, x.y, x.z
				c00 := face_point(f, init_ctx.unwarp_edge[i], init_ctx.unwarp_edge[j])
				c11 := face_point(f, init_ctx.unwarp_edge[i + 1], init_ctx.unwarp_edge[j + 1])
				c01 := face_point(f, init_ctx.unwarp_edge[i], init_ctx.unwarp_edge[j + 1])
				c10 := face_point(f, init_ctx.unwarp_edge[i + 1], init_ctx.unwarp_edge[j])
				areas[cm] = 0.5*linalg.length(linalg.cross(c11 - c00, c01 - c10))
				blocks[cm] = i32((f*GLOBE_BN + (j >> 2))*GLOBE_BN + (i >> 2))
			}
			px := uload_f4(&cxs[c])
			py := uload_f4(&cys[c])
			pz := uload_f4(&czs[c])
			ns := simd.to_array(noise3_4(px, py, pz, 1200, 2, ws77))
			n1 := simd.to_array(noise3_4(px, py, pz, 5000, 2, s + 1))
			n2 := simd.to_array(noise3_4(px, py, pz, 1200, 3, s + 2))
			#unroll for m in 0..<4 {
				cm := c + m
				setbacks[cm] = math.lerp(ARC_FRONT[0], ARC_FRONT[1], clamp(0.5 + 0.8*ns[m], 0, 1))
				shapes[cm] = linalg.dot(centres[cm], mid) + 0.45*n1[m] + 0.18*n2[m]
			}
			c += 4
		}
		for ; c < hi; c += 1 {
			f := c >> 16
			j := (c >> 8) & 255
			i := c & 255
			x := face_point(f, init_ctx.unwarp_mid[i], init_ctx.unwarp_mid[j])
			centres[c] = x
			cxs[c], cys[c], czs[c] = x.x, x.y, x.z
			c00 := face_point(f, init_ctx.unwarp_edge[i], init_ctx.unwarp_edge[j])
			c11 := face_point(f, init_ctx.unwarp_edge[i + 1], init_ctx.unwarp_edge[j + 1])
			c01 := face_point(f, init_ctx.unwarp_edge[i], init_ctx.unwarp_edge[j + 1])
			c10 := face_point(f, init_ctx.unwarp_edge[i + 1], init_ctx.unwarp_edge[j])
			areas[c] = 0.5*linalg.length(linalg.cross(c11 - c00, c01 - c10))
			blocks[c] = i32((f*GLOBE_BN + (j >> 2))*GLOBE_BN + (i >> 2))
			setbacks[c] = math.lerp(ARC_FRONT[0], ARC_FRONT[1], clamp(0.5 + 0.8*noise3(x, 1200, 2, ws77), 0, 1))
			shapes[c] = linalg.dot(x, mid) + 0.45*noise3(x, 5000, 2, s + 1) + 0.18*noise3(x, 1200, 3, s + 2)
		}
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

	// Pass 2 (parallel): scale area, build 8 neighbours, assign initial crust (4-wide SIMD noise3_4).
	crew_run_dyn(GLOBE_CELLS, proc(id, lo, hi: int) {
		#no_bounds_check {
		g := globe
		scale := init_ctx.area_scale
		edge := init_ctx.edge
		s := init_ctx.s
		seeds := init_ctx.seeds
		gt := g.t
		steps := [8][2]f32{{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}}
		cxs, cys, czs := raw_data(g.cx), raw_data(g.cy), raw_data(g.cz)
		centres := raw_data(g.centre)
		areas := raw_data(g.area)
		xyza := raw_data(g.cell_xyza)
		nbrs := raw_data(g.nbr)
		shapes := raw_data(init_ctx.shape)
		q_ids := raw_data(g.q_id)
		plates := raw_data(g.plate)
		conts := raw_data(g.cont)
		borns := raw_data(g.born)
		thicks := raw_data(g.thick)
		c := lo
		for c + 4 <= hi {
			px := uload_f4(&cxs[c])
			py := uload_f4(&cys[c])
			pz := uload_f4(&czs[c])
			wx := simd.to_array(noise3_4(px, py, pz, 3000, 2, s + 3))
			wy := simd.to_array(noise3_4(px, py, pz, 3000, 2, s + 4))
			wz := simd.to_array(noise3_4(px, py, pz, 3000, 2, s + 5))
			sh0, sh1, sh2, sh3 := shapes[c], shapes[c + 1], shapes[c + 2], shapes[c + 3]
			all_cont := sh0 > edge && sh1 > edge && sh2 > edge && sh3 > edge
			all_ocean := sh0 <= edge && sh1 <= edge && sh2 <= edge && sh3 <= edge
			n_extra: [4]f32
			if all_cont {
				n_extra = simd.to_array(noise3_4(px, py, pz, 600, 3, s + 6))
			} else if all_ocean {
				n_extra = simd.to_array(noise3_4(px, py, pz, 4000, 2, s + 7))
			}
			#unroll for m in 0..<4 {
				cm := c + m
				ar := areas[cm]*scale
				areas[cm] = ar
				f := cm >> 16
				j := (cm >> 8) & 255
				i := cm & 255
				x := centres[cm]
				xyza[cm] = {x.x, x.y, x.z, ar}
				if i > 0 && i < GLOBE_N - 1 && j > 0 && j < GLOBE_N - 1 {
					ci := i32(cm)
					nbrs[cm] = {ci + 1, ci - 1, ci + GLOBE_N, ci - GLOBE_N, ci + GLOBE_N + 1, ci + GLOBE_N - 1, ci - GLOBE_N + 1, ci - GLOBE_N - 1}
				} else {
					base := f*GLOBE_N*GLOBE_N
					i1, i0 := min(i + 1, GLOBE_N - 1), max(i - 1, 0)
					j1, j0 := min(j + 1, GLOBE_N - 1), max(j - 1, 0)
					eu := (centres[base + j*GLOBE_N + i1] - centres[base + j*GLOBE_N + i0])/f32(i1 - i0)
					ev := (centres[base + j1*GLOBE_N + i] - centres[base + j0*GLOBE_N + i])/f32(j1 - j0)
					for st, k in steps do nbrs[cm][k] = i32(cube_cell(linalg.normalize(x + st.x*eu + st.y*ev)))
				}
				w := linalg.normalize(x + 0.12*[3]f32{wx[m], wy[m], wz[m]})
				best, owner := f32(-2), 0
				for sp, k in seeds do if d := linalg.dot(w, sp); d > best do best, owner = d, k
				q_ids[cm] = u16(owner)
				plates[cm] = u8(owner)
				sh := shapes[cm]
				if sh > edge {
					conts[cm] = true
					borns[cm] = gt
					nv := n_extra[m] if all_cont else noise3(x, 600, 3, s + 6)
					thicks[cm] = 28 + 10*smoothstep(0, 0.12, sh - edge) + 2.5*nv
				} else {
					conts[cm] = false
					thicks[cm] = 7
					nv := n_extra[m] if all_ocean else noise3(x, 4000, 2, s + 7)
					borns[cm] = gt - (40 + 60*(0.5 + 0.5*nv))
				}
			}
			c += 4
		}
		for ; c < hi; c += 1 {
			ar := areas[c]*scale
			areas[c] = ar
			f := c >> 16
			j := (c >> 8) & 255
			i := c & 255
			x := centres[c]
			xyza[c] = {x.x, x.y, x.z, ar}
			if i > 0 && i < GLOBE_N - 1 && j > 0 && j < GLOBE_N - 1 {
				ci := i32(c)
				nbrs[c] = {ci + 1, ci - 1, ci + GLOBE_N, ci - GLOBE_N, ci + GLOBE_N + 1, ci + GLOBE_N - 1, ci - GLOBE_N + 1, ci - GLOBE_N - 1}
			} else {
				base := f*GLOBE_N*GLOBE_N
				i1, i0 := min(i + 1, GLOBE_N - 1), max(i - 1, 0)
				j1, j0 := min(j + 1, GLOBE_N - 1), max(j - 1, 0)
				eu := (centres[base + j*GLOBE_N + i1] - centres[base + j*GLOBE_N + i0])/f32(i1 - i0)
				ev := (centres[base + j1*GLOBE_N + i] - centres[base + j0*GLOBE_N + i])/f32(j1 - j0)
				for st, k in steps do nbrs[c][k] = i32(cube_cell(linalg.normalize(x + st.x*eu + st.y*ev)))
			}
			w := linalg.normalize(x + 0.12*[3]f32{noise3(x, 3000, 2, s + 3), noise3(x, 3000, 2, s + 4), noise3(x, 3000, 2, s + 5)})
			best, owner := f32(-2), 0
			for sp, k in seeds do if d := linalg.dot(w, sp); d > best do best, owner = d, k
			q_ids[c] = u16(owner)
			plates[c] = u8(owner)
			sh := shapes[c]
			if sh > edge {
				conts[c] = true
				borns[c] = gt
				thicks[c] = 28 + 10*smoothstep(0, 0.12, sh - edge) + 2.5*noise3(x, 600, 3, s + 6)
			} else {
				conts[c] = false
				thicks[c] = 7
				borns[c] = gt - (40 + 60*(0.5 + 0.5*noise3(x, 4000, 2, s + 7)))
			}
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
	// Compute exact max cardinal & diagonal neighbor chord distances (face 0 suffices by cube symmetry).
	{
		mc, md: f32
		#no_bounds_check {
		centres := raw_data(g.centre)
		nbrs := raw_data(g.nbr)
		for c in 0..<(GLOBE_N*GLOBE_N) {
			xc := centres[c]
			nb := nbrs[c]
			#unroll for k in 0..<4 do mc = max(mc, linalg.length(centres[nb[k]] - xc))
			#unroll for k in 4..<8 do md = max(md, linalg.length(centres[nb[k]] - xc))
		}
		}
		g.max_card_km = mc*PLANET + 0.5
		g.max_diag_km = md*PLANET + 0.5
		g.q_compact_at = 16384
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
	g.measure_dirty_mask = {}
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
bound_planet_edge_sub :: #force_no_inline proc(g: ^Globe, bs: ^Bound_Sub, c: int, pa: u8, n0, n1, n2, n3: i32, t, edge: f32, fr: bool, stride: int) {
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
	last_pb := u8(255)
	rel_cached: [3]f32
	speed_cached: f32
	for n in nb4 {
		pb := plates[n]
		if pb == pa do continue
		xn4 := xyza[n]
		dir := [3]f32{simd.extract(xn4, 0), simd.extract(xn4, 1), simd.extract(xn4, 2)} - x
		dir = linalg.normalize(dir - linalg.dot(dir, x)*x)
		rel: [3]f32
		speed: f32
		if pb == last_pb {
			rel, speed = rel_cached, speed_cached
		} else {
			rel = va - linalg.cross(pl_arr[pb].spin, x)*PLANET
			speed = linalg.length(rel)
			last_pb, rel_cached, speed_cached = pb, rel, speed
		}
		closing := linalg.dot(rel, dir)
		kind: u8 = 0 if speed < 3 else 1 if closing > 0.5*speed else 2 if closing < -0.5*speed else 3
		if kind != 0 && (bounds[c] == 0 || kind < bounds[c]) do bounds[c] = kind
		pair_idx := i16(-1)
		flags := u8(0)
		if pa < pb {
			pair_idx = i16(sa + int(pslot[pb]))
			flags |= 1
			if speed < 4 do flags |= 2
		}
		bcont := conts[n]
		bthick := thicks[n]
		bborn := borns[n]
		bfloats := bcont || bthick > BUOYANT
		if kind == 1 && afloats == bfloats && pa < pb {
			pos := (aborn > bborn) if !afloats else (athick >= bthick)
			flags |= 16 if pos else 32
		}
		force: [3]f32
		switch kind {
		case 1:
			if afloats && bfloats {
				force = -COLLIDE*edge*closing/50*dir
				if fr do append(&bs.seeds[.Smash], i32(c))
				if pa < pb do flags |= 4
			} else {
				b_over: bool
				if bfloats != afloats {
					b_over = bfloats
				} else {
					i, j := min(pb, pa), max(pb, pa)
					if pol := g.polarity[i][j]; pol != 0 {
						b_over = (pol > 0) == (pb == i)
					} else {
						b_over = bborn > aborn
					}
				}
				if b_over {
					force = SLAB*min(1, (t - aborn + 5)/50)*edge*dir
					append(&bs.seeds[.Slab], i32(c))
				} else {
					append(&bs.seeds[.Front], i32(c))
					force = SUCTION*edge*dir
					flags |= 8
					bs.slab_age[pa] = max(bs.slab_age[pa], t - bborn)
				}
			}
		case 2:
			force = RIDGE*edge*-dir
			if fr do append(&bs.seeds[.Ridge], i32(c))
		case 3:
			if fr do append(&bs.seeds[.Slip], i32(c))
		}
		if force != {} || flags != 0 {
			append(&bs.edges, Bound_Edge_Rec{torque = linalg.cross(x, force), pair_idx = pair_idx, pa = pa, flags = flags})
		}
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
@(private="file") pcells_pi: u8
@(private="file") founder_old_lim: f32
@(private="file") founder_oldest: [8]f32
@(private="file") founder_moved: [8]f64
@(private="file") rflow_slump: f32
@(private="file") rflow_moved: int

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
		g.back_splat[i] = {
			simd.f32x4(p.back[0, 0]), simd.f32x4(p.back[0, 1]), simd.f32x4(p.back[0, 2]),
			simd.f32x4(p.back[1, 0]), simd.f32x4(p.back[1, 1]), simd.f32x4(p.back[1, 2]),
			simd.f32x4(p.back[2, 0]), simd.f32x4(p.back[2, 1]), simd.f32x4(p.back[2, 2]),
		}
		if !g.patch {
			g.turn_splat[i] = {
				simd.f32x4(p.turn[0, 0]), simd.f32x4(p.turn[0, 1]), simd.f32x4(p.turn[0, 2]),
				simd.f32x4(p.turn[1, 0]), simd.f32x4(p.turn[1, 1]), simd.f32x4(p.turn[1, 2]),
				simd.f32x4(p.turn[2, 0]), simd.f32x4(p.turn[2, 1]), simd.f32x4(p.turn[2, 2]),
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
	// on planet, fuse parallel vol_move with coalesced-strip direct block_reach projection in ONE
	// thread dispatch (both only read g.plate, saving 175 barriers and overlapping vol_move's tail!).
	if g.patch {
		if len(g.volcanoes) >= 2048 {
			crew_run_dyn(len(g.volcanoes), proc(id, lo, hi: int) {
				#no_bounds_check {
				g := globe
				plates := raw_data(g.plate)
				vols := raw_data(g.volcanoes)
				for idx in lo..<hi {
					v := &vols[idx]
					if !v.gone {
						v.at = g.turn_mat[plates[v.cell]]*v.at
						nc := patch_cell(v.at)
						v.cell = i32(nc)
						v.gone = nc < 0
					}
				}
				}
			})
		} else {
			plates := g.plate
			for &v in g.volcanoes do if !v.gone {
				v.at = g.turn_mat[plates[v.cell]]*v.at
				nc := patch_cell(v.at)
				v.cell = i32(nc)
				v.gone = nc < 0
			}
		}
		for w in 0..<crew.workers do crew.worker[w].mask_dirty = false
		crew_run_dyn(len(g.masks), proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			w := crew_worker_id
			crew.worker[w].mask_dirty = true
			wm := raw_data(crew.worker[w].mask)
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
					if uload_u64(&plates[base + dy*REGION_N]) != splat {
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
		// Planet: fuse parallel vol_move with fast 4-corner cube_block_4_splat masks in ONE
		// thread dispatch (both only read g.plate, eliminating 175 barriers and overlapping tails!).
		mem.zero_slice(g.masks)
		MASK_PARTS :: 24
		VOL_PARTS  :: 8
		fuse_vol := len(g.volcanoes) >= 2048
		if !fuse_vol {
			plates := g.plate
			for &v in g.volcanoes do if !v.gone {
				v.at = g.turn_mat[plates[v.cell]]*v.at
				v.cell = i32(cube_cell(v.at))
			}
		}
		total_vm := MASK_PARTS + (VOL_PARTS if fuse_vol else 0)
		crew_run_parts(total_vm, total_vm, proc(id, _, _: int) {
			#no_bounds_check {
			g := globe
			if id >= MASK_PARTS {
				vid := id - MASK_PARTS
				nv := len(g.volcanoes)
				lo := nv*vid/VOL_PARTS
				hi := nv*(vid + 1)/VOL_PARTS
				plates := raw_data(g.plate)
				vols := raw_data(g.volcanoes)
				idx := lo
				for idx < hi {
					if idx + 12 <= hi {
						if pv := &vols[idx + 8]; !pv.gone do intrinsics.prefetch_read_data(&plates[pv.cell], 3)
					}
					if idx + 4 <= hi {
						v0, v1, v2, v3 := &vols[idx], &vols[idx + 1], &vols[idx + 2], &vols[idx + 3]
						if !v0.gone && !v1.gone && !v2.gone && !v3.gone {
							p0 := plates[v0.cell]
							if plates[v1.cell] == p0 && plates[v2.cell] == p0 && plates[v3.cell] == p0 {
								ts := &g.turn_splat[p0]
								vx := simd.f32x4{v0.at.x, v1.at.x, v2.at.x, v3.at.x}
								vy := simd.f32x4{v0.at.y, v1.at.y, v2.at.y, v3.at.y}
								vz := simd.f32x4{v0.at.z, v1.at.z, v2.at.z, v3.at.z}
								rx := fmuladd4(ts[2], vz, fmuladd4(ts[1], vy, ts[0]*vx))
								ry := fmuladd4(ts[5], vz, fmuladd4(ts[4], vy, ts[3]*vx))
								rz := fmuladd4(ts[8], vz, fmuladd4(ts[7], vy, ts[6]*vx))
								rxa, rya, rza := simd.to_array(rx), simd.to_array(ry), simd.to_array(rz)
								v0.at = {rxa[0], rya[0], rza[0]}
								v1.at = {rxa[1], rya[1], rza[1]}
								v2.at = {rxa[2], rya[2], rza[2]}
								v3.at = {rxa[3], rya[3], rza[3]}
								cs := simd.to_array(cube_cell_4_xyz(rx, ry, rz))
								v0.cell, v1.cell, v2.cell, v3.cell = cs[0], cs[1], cs[2], cs[3]
								idx += 4
								continue
							}
						}
					}
					v := &vols[idx]
					if !v.gone {
						v.at = g.turn_mat[plates[v.cell]]*v.at
						v.cell = i32(cube_cell(v.at))
					}
					idx += 1
				}
				return
			}
			nm := len(g.masks)
			lo := nm*id/MASK_PARTS
			hi := nm*(id + 1)/MASK_PARTS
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
				if uload_u32(&plates[base]) == splat &&
				   uload_u32(&plates[base + GLOBE_N]) == splat &&
				   uload_u32(&plates[base + 2*GLOBE_N]) == splat &&
				   uload_u32(&plates[base + 3*GLOBE_N]) == splat {
					half := p0 >> 6
					bit := u64(1) << (p0 & 63)
					b0 := cube_block_4_splat(&g.turn_splat[p0], bcx[blk], bcy[blk], bcz[blk])
					set_mask(masks, b0[0], half, bit)
					if b0[1] != b0[0] do set_mask(masks, b0[1], half, bit)
					if b0[2] != b0[0] && b0[2] != b0[1] do set_mask(masks, b0[2], half, bit)
					if b0[3] != b0[0] && b0[3] != b0[1] && b0[3] != b0[2] do set_mask(masks, b0[3], half, bit)
				} else {
					seen: [2]u64
					#unroll for dy in 0..<4 {
						row := base + dy*GLOBE_N
						#unroll for dx in 0..<4 {
							p := plates[row + dx]
							seen[p >> 6] |= u64(1) << (p & 63)
						}
					}
					vx, vy, vz := bcx[blk], bcy[blk], bcz[blk]
					for half in 0..<2 do for bits := seen[half]; bits != 0; bits &= bits - 1 {
						bit_idx := intrinsics.count_trailing_zeros(bits)
						p := half*64 + int(bit_idx)
						bit := u64(1) << bit_idx
						b0 := cube_block_4_splat(&g.turn_splat[p], vx, vy, vz)
						set_mask(masks, b0[0], u8(half), bit)
						if b0[1] != b0[0] do set_mask(masks, b0[1], u8(half), bit)
						if b0[2] != b0[0] && b0[2] != b0[1] do set_mask(masks, b0[2], u8(half), bit)
						if b0[3] != b0[0] && b0[3] != b0[1] && b0[3] != b0[2] do set_mask(masks, b0[3], u8(half), bit)
					}
				}
			}
			}
		})
	}
	n_blocks := len(g.masks)
	if g.patch {
		mem.zero_slice(g.masks)
		for w in 0..<crew.workers do if crew.worker[w].mask_dirty {
			wm := crew.worker[w].mask[:n_blocks]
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
			gaps := &crew.dyn[id].gaps
			sank_cells := &crew.dyn[id].sank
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
			cx_arr, cy_arr, cz_arr := raw_data(g.cx), raw_data(g.cy), raw_data(g.cz)
			blocks := raw_data(g.block)
			breach := raw_data(g.block_reach)
			bounds := raw_data(g.bound)
			nbrs := raw_data(g.nbr)
			win := g.window
			east := g.east
			north := g.north
			wx4, wy4, wz4 := simd.f32x4(win.x), simd.f32x4(win.y), simd.f32x4(win.z)
			ex4, ey4, ez4 := simd.f32x4(east.x), simd.f32x4(east.y), simd.f32x4(east.z)
			nx4, ny4, nz4 := simd.f32x4(north.x), simd.f32x4(north.y), simd.f32x4(north.z)
			half_side := f32(REGION_SIDE/2)
			zero4 := simd.f32x4(0)
			planet4 := simd.f32x4(PLANET)
			half4 := simd.f32x4(REGION_SIDE/2)
			rkm4 := simd.f32x4(REGION_KM)
			rn4 := simd.f32x4(REGION_N)
			rn_i4 := simd.i32x4(REGION_N)
			neg1_i4 := simd.i32x4(-1)
			ALL4 :: bit_set[0..=3]{0, 1, 2, 3}
			patch_cell_4 :: #force_inline proc(
				bs: ^[9]simd.f32x4,
				vx, vy, vz: simd.f32x4,
				wx4, wy4, wz4, ex4, ey4, ez4, nx4, ny4, nz4, zero4, planet4, half4, rkm4, rn4: simd.f32x4,
				rn_i4, neg1_i4: simd.i32x4,
			) -> [4]i32 {
				px := fmuladd4(bs[2], vz, fmuladd4(bs[1], vy, bs[0]*vx))
				py := fmuladd4(bs[5], vz, fmuladd4(bs[4], vy, bs[3]*vx))
				pz := fmuladd4(bs[8], vz, fmuladd4(bs[7], vy, bs[6]*vx))
				d := (px*wx4 + py*wy4) + pz*wz4
				if !all4(simd.lanes_gt(d, zero4)) {
					pxa, pya, pza := simd.to_array(px), simd.to_array(py), simd.to_array(pz)
					return {
						i32(patch_cell({pxa[0], pya[0], pza[0]})),
						i32(patch_cell({pxa[1], pya[1], pza[1]})),
						i32(patch_cell({pxa[2], pya[2], pza[2]})),
						i32(patch_cell({pxa[3], pya[3], pza[3]})),
					}
				}
				qx := px/d - wx4
				qy := py/d - wy4
				qz := pz/d - wz4
				u := (((qx*ex4 + qy*ey4) + qz*ez4)*planet4 + half4)/rkm4
				v := (-((qx*nx4 + qy*ny4) + qz*nz4)*planet4 + half4)/rkm4
				in_box := simd.lanes_ge(u, zero4) & simd.lanes_ge(v, zero4) & simd.lanes_lt(u, rn4) & simd.lanes_lt(v, rn4)
				k := simd.i32x4(v)*rn_i4 + simd.i32x4(u)
				return simd.to_array(simd.select(in_box, k, neg1_i4))
			}
			c := lo
			for c < hi {
				blk := blocks[c]
				reach := breach[blk]
				r0, r1 := reach[0], reach[1]
				cnt := int(intrinsics.count_ones(r0)) + int(intrinsics.count_ones(r1))
				if cnt == 1 {
					p := int(intrinsics.count_trailing_zeros(r0)) if r0 != 0 else 64 + int(intrinsics.count_trailing_zeros(r1))
					up := u8(p)
					up4 := u32(up)*0x01010101
					bs := &g.back_splat[p]
					back := g.back_mat[p]
					pq := g.plate_quat[p]
					span_end := c
					for span_end < hi && breach[blocks[span_end]] == reach do span_end += 1
					for c + 4 <= span_end {
						ks := patch_cell_4(bs, uload_f4(&cx_arr[c]), uload_f4(&cy_arr[c]), uload_f4(&cz_arr[c]),
							wx4, wy4, wz4, ex4, ey4, ez4, nx4, ny4, nz4, zero4, planet4, half4, rkm4, rn4, rn_i4, neg1_i4)
						k0, k1, k2, k3 := int(ks[0]), int(ks[1]), int(ks[2]), int(ks[3])
						if k0 >= 0 && k1 >= 0 && k2 >= 0 && k3 >= 0 &&
						   plates[k0] == up && plates[k1] == up && plates[k2] == up && plates[k3] == up {
							ustore_u32(&nplates[c], up4)
							if k1 == k0 + 1 && k2 == k0 + 2 && k3 == k0 + 3 {
								ustore_u32(&nconts[c], uload_u32(&conts[k0]))
								ustore_f4(&nthicks[c], uload_f4(&thicks[k0]))
								ustore_f4(&nborns[c], uload_f4(&borns[k0]))
								ustore_f4(&nlifts[c], uload_f4(&lifts[k0]))
								ustore_u64(&nwents[c], uload_u64(&wents[k0]))
							} else {
								nconts[c], nconts[c + 1], nconts[c + 2], nconts[c + 3] = conts[k0], conts[k1], conts[k2], conts[k3]
								nthicks[c], nthicks[c + 1], nthicks[c + 2], nthicks[c + 3] = thicks[k0], thicks[k1], thicks[k2], thicks[k3]
								nborns[c], nborns[c + 1], nborns[c + 2], nborns[c + 3] = borns[k0], borns[k1], borns[k2], borns[k3]
								nlifts[c], nlifts[c + 1], nlifts[c + 2], nlifts[c + 3] = lifts[k0], lifts[k1], lifts[k2], lifts[k3]
								nwents[c], nwents[c + 1], nwents[c + 2], nwents[c + 3] = wents[k0], wents[k1], wents[k2], wents[k3]
							}
							nqs[c], nqs[c + 1], nqs[c + 2], nqs[c + 3] = pq*qs[k0], pq*qs[k1], pq*qs[k2], pq*qs[k3]
							srcs[c], srcs[c + 1], srcs[c + 2], srcs[c + 3] = i32(k0), i32(k1), i32(k2), i32(k3)
						} else {
							for q in 0..<4 {
								cq := c + q
								kq := int(ks[q])
								if kq >= 0 && plates[kq] == up {
									nplates[cq] = up; nconts[cq] = conts[kq]; nthicks[cq] = thicks[kq]; nborns[cq] = borns[kq]
									nqs[cq] = pq*qs[kq]; nlifts[cq] = lifts[kq]; nwents[cq] = wents[kq]; srcs[cq] = i32(kq)
								} else if kq < 0 && p < MICRO {
									if cr, ok := planet_crust(inflow[p].back*centres[cq], p); ok {
										nplates[cq] = cr.plate; nconts[cq] = cr.cont; nthicks[cq] = cr.thick; nborns[cq] = cr.born
										nqs[cq] = inflow[p].q*cr.q; nlifts[cq] = 0; nwents[cq] = 0; srcs[cq] = -2
									} else {
										nplates[cq] = 255; nconts[cq] = false; nthicks[cq] = 0; nborns[cq] = 0; nqs[cq] = {}; nlifts[cq] = 0; nwents[cq] = 0
										srcs[cq] = -1; freshes[cq] = 255; append(gaps, i32(cq))
									}
								} else {
									nplates[cq] = 255; nconts[cq] = false; nthicks[cq] = 0; nborns[cq] = 0; nqs[cq] = {}; nlifts[cq] = 0; nwents[cq] = 0
									srcs[cq] = -1; freshes[cq] = 255; append(gaps, i32(cq))
								}
							}
						}
						c += 4
					}
					for c < span_end {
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
							nplates[c] = up; nconts[c] = conts[k]; nthicks[c] = thicks[k]; nborns[c] = borns[k]
							nqs[c] = pq*qs[k]; nlifts[c] = lifts[k]; nwents[c] = wents[k]; srcs[c] = i32(k)
						} else if k < 0 && p < MICRO {
							if cr, ok := planet_crust(inflow[p].back*centres[c], p); ok {
								nplates[c] = cr.plate; nconts[c] = cr.cont; nthicks[c] = cr.thick; nborns[c] = cr.born
								nqs[c] = inflow[p].q*cr.q; nlifts[c] = 0; nwents[c] = 0; srcs[c] = -2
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
					up0, up1 := u8(p0), u8(p1)
					up0_4, up1_4 := u32(up0)*0x01010101, u32(up1)*0x01010101
					bs0, bs1 := &g.back_splat[p0], &g.back_splat[p1]
					pq0, pq1 := g.plate_quat[p0], g.plate_quat[p1]
					span_end := c
					for span_end < hi && breach[blocks[span_end]] == reach do span_end += 1
					for c + 4 <= span_end {
						vx := uload_f4(&cx_arr[c])
						vy := uload_f4(&cy_arr[c])
						vz := uload_f4(&cz_arr[c])
						ka := patch_cell_4(bs0, vx, vy, vz, wx4, wy4, wz4, ex4, ey4, ez4, nx4, ny4, nz4, zero4, planet4, half4, rkm4, rn4, rn_i4, neg1_i4)
						kb := patch_cell_4(bs1, vx, vy, vz, wx4, wy4, wz4, ex4, ey4, ez4, nx4, ny4, nz4, zero4, planet4, half4, rkm4, rn4, rn_i4, neg1_i4)
						if ka[0] >= 0 && ka[1] >= 0 && ka[2] >= 0 && ka[3] >= 0 &&
						   kb[0] >= 0 && kb[1] >= 0 && kb[2] >= 0 && kb[3] >= 0 {
							a0, a1, a2, a3 := int(ka[0]), int(ka[1]), int(ka[2]), int(ka[3])
							b0, b1, b2, b3 := int(kb[0]), int(kb[1]), int(kb[2]), int(kb[3])
							ma := int(plates[a0] == up0) | (int(plates[a1] == up0) << 1) | (int(plates[a2] == up0) << 2) | (int(plates[a3] == up0) << 3)
							mb := int(plates[b0] == up1) | (int(plates[b1] == up1) << 1) | (int(plates[b2] == up1) << 2) | (int(plates[b3] == up1) << 3)
							if ma == 15 && mb == 0 {
								ustore_u32(&nplates[c], up0_4)
								if a1 == a0 + 1 && a2 == a0 + 2 && a3 == a0 + 3 {
									ustore_u32(&nconts[c], uload_u32(&conts[a0]))
									ustore_f4(&nthicks[c], uload_f4(&thicks[a0]))
									ustore_f4(&nborns[c], uload_f4(&borns[a0]))
									ustore_f4(&nlifts[c], uload_f4(&lifts[a0]))
									ustore_u64(&nwents[c], uload_u64(&wents[a0]))
								} else {
									nconts[c], nconts[c + 1], nconts[c + 2], nconts[c + 3] = conts[a0], conts[a1], conts[a2], conts[a3]
									nthicks[c], nthicks[c + 1], nthicks[c + 2], nthicks[c + 3] = thicks[a0], thicks[a1], thicks[a2], thicks[a3]
									nborns[c], nborns[c + 1], nborns[c + 2], nborns[c + 3] = borns[a0], borns[a1], borns[a2], borns[a3]
									nlifts[c], nlifts[c + 1], nlifts[c + 2], nlifts[c + 3] = lifts[a0], lifts[a1], lifts[a2], lifts[a3]
									nwents[c], nwents[c + 1], nwents[c + 2], nwents[c + 3] = wents[a0], wents[a1], wents[a2], wents[a3]
								}
								nqs[c], nqs[c + 1], nqs[c + 2], nqs[c + 3] = pq0*qs[a0], pq0*qs[a1], pq0*qs[a2], pq0*qs[a3]
								srcs[c], srcs[c + 1], srcs[c + 2], srcs[c + 3] = i32(a0), i32(a1), i32(a2), i32(a3)
								c += 4
								continue
							} else if mb == 15 && ma == 0 {
								ustore_u32(&nplates[c], up1_4)
								if b1 == b0 + 1 && b2 == b0 + 2 && b3 == b0 + 3 {
									ustore_u32(&nconts[c], uload_u32(&conts[b0]))
									ustore_f4(&nthicks[c], uload_f4(&thicks[b0]))
									ustore_f4(&nborns[c], uload_f4(&borns[b0]))
									ustore_f4(&nlifts[c], uload_f4(&lifts[b0]))
									ustore_u64(&nwents[c], uload_u64(&wents[b0]))
								} else {
									nconts[c], nconts[c + 1], nconts[c + 2], nconts[c + 3] = conts[b0], conts[b1], conts[b2], conts[b3]
									nthicks[c], nthicks[c + 1], nthicks[c + 2], nthicks[c + 3] = thicks[b0], thicks[b1], thicks[b2], thicks[b3]
									nborns[c], nborns[c + 1], nborns[c + 2], nborns[c + 3] = borns[b0], borns[b1], borns[b2], borns[b3]
									nlifts[c], nlifts[c + 1], nlifts[c + 2], nlifts[c + 3] = lifts[b0], lifts[b1], lifts[b2], lifts[b3]
									nwents[c], nwents[c + 1], nwents[c + 2], nwents[c + 3] = wents[b0], wents[b1], wents[b2], wents[b3]
								}
								nqs[c], nqs[c + 1], nqs[c + 2], nqs[c + 3] = pq1*qs[b0], pq1*qs[b1], pq1*qs[b2], pq1*qs[b3]
								srcs[c], srcs[c + 1], srcs[c + 2], srcs[c + 3] = i32(b0), i32(b1), i32(b2), i32(b3)
								c += 4
								continue
							}
						}
						// Resolve the 4 cells individually reusing precomputed ka, kb.
						ps2 := [2]int{p0, p1}
						for q in 0..<4 {
							cq := c + q
							xc := centres[cq]
							ks2 := [2]int{int(ka[q]), int(kb[q])}
							won, has, from := Crust{}, false, i32(-1)
							sank_p := u8(255)
							closing_done := false
							stack: f32
							for pi in 0..<2 {
								p := ps2[pi]
								k := ks2[pi]
								cr: Crust
								if k >= 0 {
									if int(plates[k]) != p do continue
									cr = {q = g.plate_quat[p]*qs[k], thick = thicks[k], born = borns[k], lift = lifts[k], plate = u8(p), cont = conts[k], went = wents[k]}
								} else {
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
										closing := bounds[cq] == 1
										for n in nbrs[cq][:4] do closing ||= bounds[n] == 1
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
							if sank_p != 255 { sanks[cq] = sank_p; append(sank_cells, i32(cq)) }
							srcs[cq] = from
							if has {
								nplates[cq] = won.plate; nconts[cq] = won.cont; nthicks[cq] = won.thick; nborns[cq] = won.born
								nqs[cq] = won.q; nlifts[cq] = won.lift; nwents[cq] = won.went
							} else {
								nplates[cq] = 255; nconts[cq] = false; nthicks[cq] = 0; nborns[cq] = 0; nqs[cq] = {}; nlifts[cq] = 0; nwents[cq] = 0
								freshes[cq] = 255; append(gaps, i32(cq))
							}
						}
						c += 4
					}
					if c < span_end {
						// Tail < 4 cells falls through to generic loop below.
					} else {
						continue
					}
				} else if cnt >= 3 && cnt <= 16 {
					ps: [16]int
					n_ps := 0
					for half in 0..<2 do for bits := reach[half]; bits != 0; bits &= bits - 1 {
						ps[n_ps] = half*64 + int(intrinsics.count_trailing_zeros(bits))
						n_ps += 1
					}
					span_end := c
					for span_end < hi && breach[blocks[span_end]] == reach do span_end += 1
					ks_mat: [16][4]i32
					for c + 4 <= span_end {
						vx := uload_f4(&cx_arr[c])
						vy := uload_f4(&cy_arr[c])
						vz := uload_f4(&cz_arr[c])
						for pi in 0..<n_ps {
							ks_mat[pi] = patch_cell_4(&g.back_splat[ps[pi]], vx, vy, vz, wx4, wy4, wz4, ex4, ey4, ez4, nx4, ny4, nz4, zero4, planet4, half4, rkm4, rn4, rn_i4, neg1_i4)
						}
						for q in 0..<4 {
							cq := c + q
							xc := centres[cq]
							won, has, from := Crust{}, false, i32(-1)
							sank_p := u8(255)
							closing_done := false
							stack: f32
							for pi in 0..<n_ps {
								p := ps[pi]
								k := int(ks_mat[pi][q])
								cr: Crust
								if k >= 0 {
									if int(plates[k]) != p do continue
									cr = {q = g.plate_quat[p]*qs[k], thick = thicks[k], born = borns[k], lift = lifts[k], plate = u8(p), cont = conts[k], went = wents[k]}
								} else {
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
										closing := bounds[cq] == 1
										for n in nbrs[cq][:4] do closing ||= bounds[n] == 1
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
							if sank_p != 255 { sanks[cq] = sank_p; append(sank_cells, i32(cq)) }
							srcs[cq] = from
							if has {
								nplates[cq] = won.plate; nconts[cq] = won.cont; nthicks[cq] = won.thick; nborns[cq] = won.born
								nqs[cq] = won.q; nlifts[cq] = won.lift; nwents[cq] = won.went
							} else {
								nplates[cq] = 255; nconts[cq] = false; nthicks[cq] = 0; nborns[cq] = 0; nqs[cq] = {}; nlifts[cq] = 0; nwents[cq] = 0
								freshes[cq] = 255; append(gaps, i32(cq))
							}
						}
						c += 4
					}
					if c < span_end {
						// Tail < 4 cells falls through to generic loop below.
					} else {
						continue
					}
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
			gaps := &crew.dyn[id].gaps
			sank_cells := &crew.dyn[id].sank
			fixes := &crew.dyn[id].fixes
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
		apply_q_fixes_list(g, g.next_q_id, crew.dyn[:])
	}

	// Collect gaps into active frontier list; ping-pong remaining unfilled cells across passes.
	total_gaps := 0
	for &d in crew.dyn do total_gaps += len(d.gaps)
	gaps := make([dynamic]i32, 0, total_gaps, context.temp_allocator)
	for &d in crew.dyn do append(&gaps, ..d.gaps[:])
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
				nt := &crew.dyn[id].vents
				fl := &crew.dyn[8 + id].vents
				clear(nt)
				clear(fl)
				for idx in lo..<hi {
					if idx + 4 < hi {
						nc := td[idx + 4]
						intrinsics.prefetch_read_data(&freshes[nc], 3)
						intrinsics.prefetch_read_data(&nplates[nc], 3)
						intrinsics.prefetch_read_data(&bounds[nc], 3)
					}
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
				for c in crew.dyn[8 + id].vents do freshes[c] = upass
				append(&next_todo, ..crew.dyn[id].vents[:])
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
			#no_bounds_check {
			g := globe
			a := &crew.accounts[id]
			a.area, a.cont, a.centre, a.cont_centre = {}, {}, {}, {}
			in_p := raw_data(g.next_plate)
			out_p := raw_data(g.plate)
			conts := raw_data(g.next_cont)
			xyza := raw_data(g.cell_xyza)
			cur_p := u8(255)
			ar, kr: f32
			acc_c, acc_kc: simd.f32x4
			switch_p :: #force_inline proc(a: ^Account, new_p: u8, cur_p: ^u8, ar, kr: ^f32, acc_c, acc_kc: ^simd.f32x4) {
				if new_p == cur_p^ do return
				if old := cur_p^; old != 255 {
					a.area[old], a.cont[old] = ar^, kr^
					a.centre[old] = {simd.extract(acc_c^, 0), simd.extract(acc_c^, 1), simd.extract(acc_c^, 2)}
					a.cont_centre[old] = {simd.extract(acc_kc^, 0), simd.extract(acc_kc^, 1), simd.extract(acc_kc^, 2)}
				}
				cur_p^ = new_p
				ar^, kr^ = a.area[new_p], a.cont[new_p]
				cr, kcr := a.centre[new_p], a.cont_centre[new_p]
				acc_c^ = {cr.x, cr.y, cr.z, 0}
				acc_kc^ = {kcr.x, kcr.y, kcr.z, 0}
			}
			accum_reg :: #force_inline proc(v: simd.f32x4, is_cont: bool, ar: ^f32, acc_c: ^simd.f32x4, kr: ^f32, acc_kc: ^simd.f32x4) {
				s4 := simd.swizzle(v, 3, 3, 3, 3)
				s := simd.extract(s4, 0)
				xs := v*s4
				ar^ += s
				acc_c^ += xs
				if is_cont { kr^ += s; acc_kc^ += xs }
			}
			c := lo
			for c < hi {
				j := c/REGION_N
				i := c - j*REGION_N
				if j > 0 && j < REGION_N - 1 && i >= 1 && i <= REGION_N - 17 && c + 16 <= hi {
					pc := in_p[c]
					p16 := simd.u8x16(pc)
					ALL16 :: bit_set[0..=15]{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
					eq3 := simd.lanes_eq(uload_u8x16(&in_p[c]), p16) &
					       simd.lanes_eq(uload_u8x16(&in_p[c - REGION_N]), p16) &
					       simd.lanes_eq(uload_u8x16(&in_p[c + REGION_N]), p16)
					if all16(eq3) &&
					   in_p[c - 1] == pc && in_p[c + 16] == pc &&
					   in_p[c - REGION_N - 1] == pc && in_p[c - REGION_N + 16] == pc &&
					   in_p[c + REGION_N - 1] == pc && in_p[c + REGION_N + 16] == pc {
						switch_p(a, pc, &cur_p, &ar, &kr, &acc_c, &acc_kc)
						ustore_u8x16(&out_p[c], p16)
						c_lo := uload_u64(&conts[c])
						c_hi := uload_u64(&conts[c + 8])
						if (c_lo | c_hi) == 0 {
							#unroll for k in 0..<16 do accum_reg(xyza[c + k], false, &ar, &acc_c, &kr, &acc_kc)
						} else if (c_lo & c_hi) == 0x0101010101010101 {
							#unroll for k in 0..<16 do accum_reg(xyza[c + k], true, &ar, &acc_c, &kr, &acc_kc)
						} else {
							for k in 0..<16 do accum_reg(xyza[c + k], conts[c + k], &ar, &acc_c, &kr, &acc_kc)
						}
					} else {
						for k in 0..<16 {
							ck := c + k
							pl := rounded(ck)
							out_p[ck] = pl
							switch_p(a, pl, &cur_p, &ar, &kr, &acc_c, &acc_kc)
							accum_reg(xyza[ck], conts[ck], &ar, &acc_c, &kr, &acc_kc)
						}
					}
					c += 16
					continue
				}
				pl := rounded(c)
				out_p[c] = pl
				switch_p(a, pl, &cur_p, &ar, &kr, &acc_c, &acc_kc)
				accum_reg(xyza[c], conts[c], &ar, &acc_c, &kr, &acc_kc)
				c += 1
			}
			if cur_p != 255 {
				a.area[cur_p], a.cont[cur_p] = ar, kr
				a.centre[cur_p] = {simd.extract(acc_c, 0), simd.extract(acc_c, 1), simd.extract(acc_c, 2)}
				a.cont_centre[cur_p] = {simd.extract(acc_kc, 0), simd.extract(acc_kc, 1), simd.extract(acc_kc, 2)}
			}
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
					ALL16 :: bit_set[0..=15]{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
					eq3 := simd.lanes_eq(uload_u8x16(&in_p[c]), p16) &
					       simd.lanes_eq(uload_u8x16(&in_p[c - GLOBE_N]), p16) &
					       simd.lanes_eq(uload_u8x16(&in_p[c + GLOBE_N]), p16)
					if all16(eq3) &&
					   in_p[c - 1] == pc && in_p[c + 16] == pc &&
					   in_p[c - GLOBE_N - 1] == pc && in_p[c - GLOBE_N + 16] == pc &&
					   in_p[c + GLOBE_N - 1] == pc && in_p[c + GLOBE_N + 16] == pc {
						switch_plate(a, pc, &cur_p, &ar, &kr, &acc_c, &acc_kc, &acc_d1, &acc_d2)
						ustore_u8x16(&out_p[c], p16)
						c_lo := uload_u64(&conts[c])
						c_hi := uload_u64(&conts[c + 8])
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
					} else {
						eq := eq3 &
						      simd.lanes_eq(uload_u8x16(&in_p[c - 1]), p16) &
						      simd.lanes_eq(uload_u8x16(&in_p[c + 1]), p16) &
						      simd.lanes_eq(uload_u8x16(&in_p[c - GLOBE_N - 1]), p16) &
						      simd.lanes_eq(uload_u8x16(&in_p[c - GLOBE_N + 1]), p16) &
						      simd.lanes_eq(uload_u8x16(&in_p[c + GLOBE_N - 1]), p16) &
						      simd.lanes_eq(uload_u8x16(&in_p[c + GLOBE_N + 1]), p16)
						mask := transmute(u16)simd.extract_msbs(eq)
						for k in 0..<16 {
							ck := c + k
							pl: u8
							if (mask & (u16(1) << uint(k))) != 0 {
								pl = pc
							} else {
								pck := in_p[ck]
								pl = pck
								p0, p1, p2, p3 := in_p[ck + 1], in_p[ck - 1], in_p[ck + GLOBE_N], in_p[ck - GLOBE_N]
								p4, p5, p6, p7 := in_p[ck + GLOBE_N + 1], in_p[ck + GLOBE_N - 1], in_p[ck - GLOBE_N + 1], in_p[ck - GLOBE_N - 1]
								own := int(p0 == pck) + int(p1 == pck) + int(p2 == pck) + int(p3 == pck) +
								       int(p4 == pck) + int(p5 == pck) + int(p6 == pck) + int(p7 == pck)
								if own <= 3 {
									n4 := [4]u8{p0, p1, p2, p3}
									for q in n4 {
										same := int(p0 == q) + int(p1 == q) + int(p2 == q) + int(p3 == q) +
										        int(p4 == q) + int(p5 == q) + int(p6 == q) + int(p7 == q)
										if same >= 5 { pl = q; break }
									}
								}
								if pl != pck do append(&a.fixes, Plate_Fix{i32(ck), pl})
							}
							out_p[ck] = pl
							switch_plate(a, pl, &cur_p, &ar, &kr, &acc_c, &acc_kc, &acc_d1, &acc_d2)
							measure_accum_cell(xyza[ck], conts[ck], &ar, &acc_c, &kr, &acc_kc, &acc_d1, &acc_d2)
						}
					}
					c += 16
					continue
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
		if len(g.q_table) > g.q_compact_at do q_palette_compact(g)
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
				live := &crew.dyn[id].live_arc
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
		for &d in crew.dyn do for c in d.sank do g.sank[c] = 255
		if has_sliver do plates_tidy()
	}

	// The fields every step needs, and at the final step (or while tracing) the rest, which only name settings.
	framed := t > -g.dt/2 || tracing
	step_framed = framed

	// Boundaries, by how the plates move across them, and the forces on each plate's edges.
	// Uses u16 stamp invalidation (zero g.dist fills!) and direct interior offsets.
	if g.patch {
		crew_run(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			t := g.t
			dt := g.dt
			fr := step_framed
			acc := &crew.accounts[id]
			acc.torque, acc.slab, acc.slab_age, acc.old_margin = {}, {}, {}, {}
			stride := g.n_alive
			nn := stride*stride
			resize_dynamic_array(&acc.tally, nn)
			mem.zero_slice(acc.tally[:])
			for f in Globe_Field do clear(&acc.seeds[f])
			edge := g.cell_km
			plates := raw_data(g.plate)
			conts := raw_data(g.cont)
			thicks := raw_data(g.thick)
			borns := raw_data(g.born)
			centres := raw_data(g.centre)
			nbrs := raw_data(g.nbr)
			bounds := raw_data(g.bound)
			wents := raw_data(g.went)
			setbacks := raw_data(g.setback)
			incomings := raw_data(g.incoming)
			pslot := &g.plate_slot
			ALL16 :: bit_set[0..=15]{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
			ones16 := simd.u8x16(1)
			inc1e4 := simd.f32x4(1e4)
			c := lo
			for c < hi {
				j := c/REGION_N
				i := c - j*REGION_N
				if j > 0 && j < REGION_N - 1 && i >= 1 && i <= REGION_N - 17 && c + 16 <= hi {
					pa := plates[c]
					p16 := simd.u8x16(pa)
					eq_p := simd.lanes_eq(uload_u8x16(&plates[c]), p16) &
					        simd.lanes_eq(uload_u8x16(&plates[c - REGION_N]), p16) &
					        simd.lanes_eq(uload_u8x16(&plates[c + REGION_N]), p16)
					if all16(eq_p) && plates[c - 1] == pa && plates[c + 16] == pa {
						if (uload_u64(&bounds[c]) | uload_u64(&bounds[c + 8])) != 0 {
							ustore_u64(&bounds[c], 0)
							ustore_u64(&bounds[c + 8], 0)
						}
						ustore_f4(&incomings[c], inc1e4)
						ustore_f4(&incomings[c + 4], inc1e4)
						ustore_f4(&incomings[c + 8], inc1e4)
						ustore_f4(&incomings[c + 12], inc1e4)
						if (uload_u64(&wents[c]) | uload_u64(&wents[c + 4]) | uload_u64(&wents[c + 8]) | uload_u64(&wents[c + 12])) != 0 {
							for m in 0..<16 do if wents[c + m] > 0 {
								wents[c + m] = u16(clamp(f32(wents[c + m]) - SLAB_GOES*dt, 0, 60000))
							}
						}
						c_lo := uload_u64(&conts[c])
						c_hi := uload_u64(&conts[c + 8])
						if (c_lo | c_hi) == 0 {
							c += 16
							continue
						}
						if (c_lo & c_hi) == 0x0101010101010101 {
							all_c := uload_u8x16(&conts[c - 1]) & uload_u8x16(&conts[c + 1]) &
							         uload_u8x16(&conts[c - REGION_N]) & uload_u8x16(&conts[c + REGION_N])
							if all16(simd.lanes_eq(all_c, ones16)) {
								c += 16
								continue
							}
						}
						for m in 0..<16 {
							cm := c + m
							if conts[cm] {
								if !conts[cm + 1] {
									if fr do append(&acc.seeds[.Margin], i32(cm))
									acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[cm + 1])
								} else if !conts[cm - 1] {
									if fr do append(&acc.seeds[.Margin], i32(cm))
									acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[cm - 1])
								} else if !conts[cm + REGION_N] {
									if fr do append(&acc.seeds[.Margin], i32(cm))
									acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[cm + REGION_N])
								} else if !conts[cm - REGION_N] {
									if fr do append(&acc.seeds[.Margin], i32(cm))
									acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[cm - REGION_N])
								}
							}
						}
						c += 16
						continue
					}
				}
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
					for k_idx in 0..<4 {
						n := nb[k_idx]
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
					w := u16(clamp(f32(wents[c]) + (down if down > 0 else -SLAB_GOES)*dt, 0, 60000))
					wents[c] = w
					if down > 0 && f32(w) >= setbacks[c] do append(&acc.seeds[.Front], i32(c))
				}
				if conts[c] {
					for k_idx in 0..<4 {
						n := nb[k_idx]
						if plates[n] == pa && !conts[n] {
							if fr do append(&acc.seeds[.Margin], i32(c))
							acc.old_margin[pa] = max(acc.old_margin[pa], t - borns[n])
							break
						}
					}
				}
				c += 1
			}
			}
		})
	} else {
		VOL_U_FUSED :: 6
		total_parts := BOUND_PARTS + (VOL_U_FUSED if fuse_vol_u else 0)
		if fuse_vol_u do step_vol_u_parts = VOL_U_FUSED
		crew_run_parts(total_parts, total_parts, proc(id, _, _: int) {
			g := globe
			if id >= BOUND_PARTS {
				// Fused vol_u running alongside 40-part dynamic bound (zero 10-on-8 tail!).
				#no_bounds_check {
				vid := id - BOUND_PARTS
				nv := len(g.volcanoes)
				vlo := nv*vid/VOL_U_FUSED
				vhi := nv*(vid + 1)/VOL_U_FUSED
				sanks := raw_data(g.sank)
				plates := raw_data(g.plate)
				vols := raw_data(g.volcanoes)
				live := &crew.dyn[vid].live_arc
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
			bucket := id/BOUND_SUB
			sub := id - bucket*BOUND_SUB
			b_lo := g.n_cells*bucket/CREW
			b_hi := g.n_cells*(bucket + 1)/CREW
			b_len := b_hi - b_lo
			lo := b_lo + b_len*sub/BOUND_SUB
			hi := b_lo + b_len*(sub + 1)/BOUND_SUB
			t := g.t
			fr := step_framed
			bs := &crew.bound_subs[id]
			bs.slab_age, bs.old_margin = {}, {}
			clear(&bs.edges)
			for f in Globe_Field do clear(&bs.seeds[f])
			stride := g.n_alive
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
				if cj > 0 && cj < 255 && ci >= 1 && ci <= 239 && c + 16 <= hi {
					pa := plates[c]
					p16 := simd.u8x16(pa)
					eq3 := simd.lanes_eq(uload_u8x16(&plates[c]), p16) &
					       simd.lanes_eq(uload_u8x16(&plates[c - GLOBE_N]), p16) &
					       simd.lanes_eq(uload_u8x16(&plates[c + GLOBE_N]), p16)
					if all16(eq3) && plates[c - 1] == pa && plates[c + 16] == pa {
						if (uload_u64(&bounds[c]) | uload_u64(&bounds[c + 8])) != 0 {
							ustore_u64(&bounds[c], 0)
							ustore_u64(&bounds[c + 8], 0)
						}
						c_lo := uload_u64(&conts[c])
						c_hi := uload_u64(&conts[c + 8])
						if (c_lo | c_hi) == 0 {
							c += 16
							continue
						}
						if (c_lo & c_hi) == 0x0101010101010101 {
							all_c := uload_u8x16(&conts[c - 1]) & uload_u8x16(&conts[c + 1]) &
							         uload_u8x16(&conts[c - GLOBE_N]) & uload_u8x16(&conts[c + GLOBE_N])
							if all16(simd.lanes_eq(all_c, ones16)) {
								c += 16
								continue
							}
						}
						for m in 0..<16 {
							cm := c + m
							if conts[cm] {
								if !conts[cm + 1] {
									if fr do append(&bs.seeds[.Margin], i32(cm))
									bs.old_margin[pa] = max(bs.old_margin[pa], t - borns[cm + 1])
								} else if !conts[cm - 1] {
									if fr do append(&bs.seeds[.Margin], i32(cm))
									bs.old_margin[pa] = max(bs.old_margin[pa], t - borns[cm - 1])
								} else if !conts[cm + GLOBE_N] {
									if fr do append(&bs.seeds[.Margin], i32(cm))
									bs.old_margin[pa] = max(bs.old_margin[pa], t - borns[cm + GLOBE_N])
								} else if !conts[cm - GLOBE_N] {
									if fr do append(&bs.seeds[.Margin], i32(cm))
									bs.old_margin[pa] = max(bs.old_margin[pa], t - borns[cm - GLOBE_N])
								}
							}
						}
					} else {
						if (uload_u64(&bounds[c]) | uload_u64(&bounds[c + 8])) != 0 {
							ustore_u64(&bounds[c], 0)
							ustore_u64(&bounds[c + 8], 0)
						}
						eq_p := eq3 &
						        simd.lanes_eq(uload_u8x16(&plates[c - 1]), p16) &
						        simd.lanes_eq(uload_u8x16(&plates[c + 1]), p16)
						mask := transmute(u16)simd.extract_msbs(eq_p)
						for bits := u32(~mask); bits != 0; bits &= bits - 1 {
							cm := c + int(intrinsics.count_trailing_zeros(bits))
							pm := plates[cm]
							ic := i32(cm)
							n0, n1, n2, n3 := ic + 1, ic - 1, ic + GLOBE_N, ic - GLOBE_N
							if plates[n0] != pm || plates[n1] != pm || plates[n2] != pm || plates[n3] != pm {
								bound_planet_edge_sub(g, bs, cm, pm, n0, n1, n2, n3, t, edge, fr, stride)
							}
						}
						if (uload_u64(&conts[c]) | uload_u64(&conts[c + 8])) != 0 {
							for m in 0..<16 {
								cm := c + m
								if conts[cm] {
									pm := plates[cm]
									if plates[cm + 1] == pm && !conts[cm + 1] {
										if fr do append(&bs.seeds[.Margin], i32(cm))
										bs.old_margin[pm] = max(bs.old_margin[pm], t - borns[cm + 1])
									} else if plates[cm - 1] == pm && !conts[cm - 1] {
										if fr do append(&bs.seeds[.Margin], i32(cm))
										bs.old_margin[pm] = max(bs.old_margin[pm], t - borns[cm - 1])
									} else if plates[cm + GLOBE_N] == pm && !conts[cm + GLOBE_N] {
										if fr do append(&bs.seeds[.Margin], i32(cm))
										bs.old_margin[pm] = max(bs.old_margin[pm], t - borns[cm + GLOBE_N])
									} else if plates[cm - GLOBE_N] == pm && !conts[cm - GLOBE_N] {
										if fr do append(&bs.seeds[.Margin], i32(cm))
										bs.old_margin[pm] = max(bs.old_margin[pm], t - borns[cm - GLOBE_N])
									}
								}
							}
						}
					}
					c += 16
					continue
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
					bound_planet_edge_sub(g, bs, c, pa, n0, n1, n2, n3, t, edge, fr, stride)
				}
				if conts[c] {
					if plates[n0] == pa && !conts[n0] {
						if fr do append(&bs.seeds[.Margin], i32(c))
						bs.old_margin[pa] = max(bs.old_margin[pa], t - borns[n0])
					} else if plates[n1] == pa && !conts[n1] {
						if fr do append(&bs.seeds[.Margin], i32(c))
						bs.old_margin[pa] = max(bs.old_margin[pa], t - borns[n1])
					} else if plates[n2] == pa && !conts[n2] {
						if fr do append(&bs.seeds[.Margin], i32(c))
						bs.old_margin[pa] = max(bs.old_margin[pa], t - borns[n2])
					} else if plates[n3] == pa && !conts[n3] {
						if fr do append(&bs.seeds[.Margin], i32(c))
						bs.old_margin[pa] = max(bs.old_margin[pa], t - borns[n3])
					}
				}
				c += 1
			}
			}
		})
		// Reduce each of the 10 CREW buckets from its 4 sub-parts in exact ascending order (bit-identical to CREW=10!).
		crew_run_parts(CREW, CREW, proc(bucket, _, _: int) {
			#no_bounds_check {
			g := globe
			acc := &crew.accounts[bucket]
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
			edge := g.cell_km
			base := bucket*BOUND_SUB
			tally := raw_data(acc.tally)
			contact := raw_data(acc.contact)
			border := raw_data(acc.border)
			quiet := raw_data(acc.quiet)
			for s in 0..<BOUND_SUB {
				bs := &crew.bound_subs[base + s]
				for ii in 0..<stride {
					p := g.alive_plates[ii]
					acc.slab_age[p] = max(acc.slab_age[p], bs.slab_age[p])
					acc.old_margin[p] = max(acc.old_margin[p], bs.old_margin[p])
				}
				for rec in bs.edges {
					fl := rec.flags
					pa := rec.pa
					acc.torque[pa] += rec.torque
					if fl != 0 {
						if (fl & 8) != 0 do acc.slab[pa] += edge
						if pi := int(rec.pair_idx); pi >= 0 {
							if (fl & 1) != 0 do border[pi] += edge
							if (fl & 2) != 0 do quiet[pi] += edge
							if (fl & 4) != 0 do contact[pi] += edge
							if (fl & 16) != 0 do tally[pi] += 1
							else if (fl & 32) != 0 do tally[pi] -= 1
						}
					}
				}
			}
			}
		})
		if fuse_vol_u {
			for &d in crew.dyn do for c in d.sank do g.sank[c] = 255
		}
	}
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

	// Parallelize spread across active fields AND disjoint plates (longest tasks first so big
	// .Front plates overlap with .Slab and .Spot across cores), splitting isolated .Spot hotspots
	// (> 2*reach + 100 km apart) into independent 1-seed tasks!
	reach := [Globe_Field]f32{.Slab = 150, .Front = 700 if framed else ARC_FRONT[1] + ARC_HALF + 20, .Ridge = 250, .Smash = 400, .Slip = 100, .Spot = 400, .Margin = 300, .Height = 0}
	spot_seeds := make([dynamic]i32, 0, len(g.hotspots), context.temp_allocator)
	for h in g.hotspots do if t >= h.from && t < h.until do if c := cell_of(h.at); c >= 0 do append(&spot_seeds, i32(c))
	if !g.patch {
		mem.zero_slice(g.slab_blk)
		mem.zero_slice(g.spot_blk)
	}
	for w in 0..<crew.workers do clear(&crew.worker[w].spread_vents)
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
		for idx in 0..<step_vol_u_parts do for vc in crew.dyn[idx].live_arc do astamp[vc] = agen
	} else {
		for v in g.volcanoes do if v.arc && !v.gone && t - v.last < 2*g.dt {
			astamp[v.cell] = agen
		}
	}
	clear(&spread_tasks)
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
		// Count seeds per plate directly from crew.bound_subs (planet) or crew.accounts (regional).
		counts: [MAX_PLATES]int
		total_s := 0
		if f == .Spot {
			for s in spot_seeds { counts[plates_arr[s]] += 1; total_s += 1 }
		} else if !g.patch {
			for &bs in crew.bound_subs do for s in bs.seeds[f] { counts[plates_arr[s]] += 1; total_s += 1 }
		} else {
			for &acc in crew.accounts do for s in acc.seeds[f] { counts[plates_arr[s]] += 1; total_s += 1 }
		}
		if total_s == 0 do continue
		offsets: [MAX_PLATES]int
		cur := 0
		for ii in 0..<g.n_alive {
			pl := g.alive_plates[ii]
			offsets[pl] = cur
			cur += counts[pl]
		}
		buf := make([]i32, cur, context.temp_allocator)
		pos := offsets
		if f == .Spot {
			for s in spot_seeds {
				pl := plates_arr[s]
				buf[pos[pl]] = s
				pos[pl] += 1
			}
		} else if !g.patch {
			for &bs in crew.bound_subs do for s in bs.seeds[f] {
				pl := plates_arr[s]
				buf[pos[pl]] = s
				pos[pl] += 1
			}
		} else {
			for &acc in crew.accounts do for s in acc.seeds[f] {
				pl := plates_arr[s]
				buf[pos[pl]] = s
				pos[pl] += 1
			}
		}
		// Split isolated .Spot hotspots (> 2*reach + 100 km apart) into independent 1-seed tasks
		// so they hit the fast 1-seed spread path; other fields already saturate all workers per plate!
		r_int := int(reach[f])
		if f == .Spot {
			sep_r := (2*reach[f] + 100)/PLANET
			sep2 := sep_r*sep_r
			centres := raw_data(g.centre)
			for ii in 0..<g.n_alive {
				pl := g.alive_plates[ii]
				cnt := counts[pl]
				if cnt == 0 do continue
				s_slice := buf[offsets[pl]:offsets[pl] + cnt]
				if cnt == 1 {
					append(&spread_tasks, Spread_Task{f = f, seeds = s_slice, reach = reach[f], vis = vis, score = r_int})
					continue
				}
				#no_bounds_check {
				visited_s := make([]bool, cnt, context.temp_allocator)
				queue := make([]int, cnt, context.temp_allocator)
				seed_comp := make([]int, cnt, context.temp_allocator)
				n_comp := 0
				for start in 0..<cnt {
					if visited_s[start] do continue
					visited_s[start] = true
					qh, qt := 0, 1
					queue[0] = start
					seed_comp[start] = n_comp
					for qh < qt {
						u := queue[qh]; qh += 1
						xu := centres[s_slice[u]]
						for v in 0..<cnt do if !visited_s[v] {
							d := centres[s_slice[v]] - xu
							if d.x*d.x + d.y*d.y + d.z*d.z <= sep2 {
								visited_s[v] = true
								seed_comp[v] = n_comp
								queue[qt] = v; qt += 1
							}
						}
					}
					n_comp += 1
					if qt == cnt {
						append(&spread_tasks, Spread_Task{f = f, seeds = s_slice, reach = reach[f], vis = vis, score = cnt*r_int})
						break
					}
				}
				if n_comp > 1 {
					comp_cnt := make([]int, n_comp, context.temp_allocator)
					for u in 0..<cnt do comp_cnt[seed_comp[u]] += 1
					comp_off := make([]int, n_comp, context.temp_allocator)
					c_cur := 0
					for cid in 0..<n_comp { comp_off[cid] = c_cur; c_cur += comp_cnt[cid] }
					comp_pos := make([]int, n_comp, context.temp_allocator)
					copy(comp_pos, comp_off)
					comp_buf := make([]i32, cnt, context.temp_allocator)
					for u in 0..<cnt {
						cid := seed_comp[u]
						comp_buf[comp_pos[cid]] = s_slice[u]
						comp_pos[cid] += 1
					}
					for cid in 0..<n_comp {
						c_cnt := comp_cnt[cid]
						c_st := comp_off[cid]
						append(&spread_tasks, Spread_Task{f = f, seeds = comp_buf[c_st:c_st + c_cnt], reach = reach[f], vis = vis, score = c_cnt*r_int})
					}
				}
				}
			}
		} else {
			for ii in 0..<g.n_alive {
				pl := g.alive_plates[ii]
				cnt := counts[pl]
				if cnt == 0 do continue
				s_slice := buf[offsets[pl]:offsets[pl] + cnt]
				append(&spread_tasks, Spread_Task{f = f, seeds = s_slice, reach = reach[f], vis = vis, score = cnt*r_int})
			}
		}
	}
	// Longest tasks first so all workers finish evenly.
	for i in 1..<len(spread_tasks) {
		key := spread_tasks[i]
		j := i - 1
		for j >= 0 && spread_tasks[j].score < key.score {
			spread_tasks[j + 1] = spread_tasks[j]
			j -= 1
		}
		spread_tasks[j + 1] = key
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
	for w in 0..<crew.workers do total_vents += len(crew.worker[w].spread_vents)
	all_vents := make([dynamic]i32, 0, total_vents, context.temp_allocator)
	for w in 0..<crew.workers do append(&all_vents, ..crew.worker[w].spread_vents[:])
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
			sea := g.sea
			dt := g.dt
			thicks := raw_data(g.thick)
			conts := raw_data(g.cont)
			borns := raw_data(g.born)
			sdf := raw_data(g.df[.Slab])
			pdf := raw_data(g.df[.Spot])
			fdf := raw_data(g.df[.Front])
			lifts := raw_data(g.lift)
			srcs := raw_data(g.src)
			befores := raw_data(g.before)
			roses := raw_data(g.rose)
			svis_sh := u32(g.exp_gen[.Slab]*4) << SPREAD_SHIFT
			pvis_sh := u32(g.exp_gen[.Spot]*4) << SPREAD_SHIFT
			fvis_sh := u32(g.exp_gen[.Front]*4) << SPREAD_SHIFT
			hs := raw_data(g.h)
			wid := crew_worker_id
			half_d := raw_data(half_int_depth[:])
			cache := raw_data(crew.worker[wid].ocean_cache[:])
			ocean_depth_ge20 :: #force_inline proc(a: f32, half_d: [^]f32, cache: [^]Ocean_Cache_Entry) -> f32 {
				#no_bounds_check {
				idx := i32(a*2.0)
				if u32(idx) <= HALF_INT_MAX && f32(idx)*0.5 == a do return half_d[idx]
				bits := transmute(u32)a
				slot := (bits*0x9E3779B1) >> 24
				e := &cache[slot]
				if e.key == bits do return e.val
				d := 5651 - 2473*math.exp(-0.0278*a)
				e^ = {bits, d}
				return d
				}
			}
			gt4 := simd.f32x4(gt)
			zero4 := simd.f32x4(0)
			floats4 := simd.f32x4(FLOATS)
			c152_4 := simd.f32x4(152)
			c217_4 := simd.f32x4(217)
			c7_4 := simd.f32x4(7)
			mature4 := simd.f32x4(MATURE)
			c20_4 := simd.f32x4(20)
			two4 := simd.f32x4(2.0)
			half4 := simd.f32x4(0.5)
			max_hi4 := simd.u32x4(HALF_INT_MAX)
			NONE4 :: bit_set[0..=3]{}
			ALL4 :: bit_set[0..=3]{0, 1, 2, 3}
			c := lo
			for c < hi {
				if c + 4 <= hi {
					cb4 := uload_u32(&conts[c])
					if cb4 == 0x01010101 {
						th4 := uload_f4(&thicks[c])
						ha := simd.to_array((th4 - floats4)*simd.select(simd.lanes_gt(th4, floats4), c152_4, c217_4))
						#unroll for m in 0..<4 {
							cm := c + m
							h := ha[m]
							if sv := sdf[cm]; sv.tag >= svis_sh && sv.dist < 150 do h -= 2500*(1 - sv.dist/150)
							if pv := pdf[cm]; pv.tag >= pvis_sh && pv.dist < 400 do h += 900*(1 - pv.dist/400)
							if fdf[cm].tag < fvis_sh && lifts[cm] == 0 {
								s := srcs[cm]
								roses[cm] = (h - sea - befores[s])/dt if s >= 0 else 0
								hs[cm] = h
							} else {
								hs[cm] = outer_lift(cm, h)
							}
						}
						c += 4
						continue
					} else if cb4 == 0 {
						th4 := uload_f4(&thicks[c])
						if none4(simd.lanes_gt(th4, mature4)) {
							a4 := simd.max(gt4 - uload_f4(&borns[c]), zero4)
							m_ge20 := simd.lanes_ge(a4, c20_4)
							depth4: simd.f32x4
							if all4(m_ge20) {
								aa := simd.to_array(a4)
								if aa[0] == aa[1] && aa[0] == aa[2] && aa[0] == aa[3] {
									depth4 = simd.f32x4(ocean_depth_ge20(aa[0], half_d, cache))
								} else {
									idx4 := simd.i32x4(a4*two4)
									if all4(simd.lanes_eq(simd.f32x4(idx4)*half4, a4) & simd.lanes_le(simd.u32x4(idx4), max_hi4)) {
										ia := simd.to_array(idx4)
										depth4 = {half_d[ia[0]], half_d[ia[1]], half_d[ia[2]], half_d[ia[3]]}
									} else {
										da: [4]f32
										#unroll for m in 0..<4 do da[m] = ocean_depth_ge20(aa[m], half_d, cache)
										depth4 = simd.from_array(da)
									}
								}
							} else if none4(m_ge20) {
								depth4 = simd.f32x4(2600) + simd.f32x4(365)*simd.sqrt(a4)
							} else {
								aa := simd.to_array(a4)
								da: [4]f32
								#unroll for m in 0..<4 {
									am := aa[m]
									da[m] = 2600 + 365*math.sqrt(am) if am < 20 else ocean_depth_ge20(am, half_d, cache)
								}
								depth4 = simd.from_array(da)
							}
							ha := simd.to_array(-depth4 + (th4 - c7_4)*c217_4)
							#unroll for m in 0..<4 {
								cm := c + m
								h := ha[m]
								if sv := sdf[cm]; sv.tag >= svis_sh && sv.dist < 150 do h -= 2500*(1 - sv.dist/150)
								if pv := pdf[cm]; pv.tag >= pvis_sh && pv.dist < 400 do h += 900*(1 - pv.dist/400)
								if fdf[cm].tag < fvis_sh && lifts[cm] == 0 {
									s := srcs[cm]
									roses[cm] = (h - sea - befores[s])/dt if s >= 0 else 0
									hs[cm] = h
								} else {
									hs[cm] = outer_lift(cm, h)
								}
							}
							c += 4
							continue
						}
					}
				}
				th := thicks[c]
				cn := conts[c]
				if !cn && th > MATURE { cn = true; conts[c] = true }
				h: f32
				if cn {
					h = (th - FLOATS)*(152 if th > FLOATS else 217)
				} else {
					a := max(gt - borns[c], 0)
					depth := 2600 + 365*math.sqrt(a) if a < 20 else ocean_depth_ge20(a, half_d, cache)
					h = -depth + (th - 7)*217
				}
				if sv := sdf[c]; sv.tag >= svis_sh && sv.dist < 150 do h -= 2500*(1 - sv.dist/150)
				if pv := pdf[c]; pv.tag >= pvis_sh && pv.dist < 400 do h += 900*(1 - pv.dist/400)
				if fdf[c].tag < fvis_sh && lifts[c] == 0 {
					s := srcs[c]
					roses[c] = (h - sea - befores[s])/dt if s >= 0 else 0
					hs[c] = h
				} else {
					hs[c] = outer_lift(c, h)
				}
				c += 1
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
			plates := raw_data(g.plate)
			hs := raw_data(g.h)
			areas := raw_data(g.area)
			bins := raw_data(crew.sea_bins[id][:])
			wid := crew_worker_id
			half_d := raw_data(half_int_depth[:])
			cache := raw_data(crew.worker[wid].ocean_cache[:])
			ocean_depth_ge20 :: #force_inline proc(a: f32, half_d: [^]f32, cache: [^]Ocean_Cache_Entry) -> f32 {
				#no_bounds_check {
				idx := i32(a*2.0)
				if u32(idx) <= HALF_INT_MAX && f32(idx)*0.5 == a do return half_d[idx]
				bits := transmute(u32)a
				slot := (bits*0x9E3779B1) >> 24
				e := &cache[slot]
				if e.key == bits do return e.val
				d := 5651 - 2473*math.exp(-0.0278*a)
				e^ = {bits, d}
				return d
				}
			}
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
			two4 := simd.f32x4(2.0)
			half4 := simd.f32x4(0.5)
			max_hi4 := simd.u32x4(HALF_INT_MAX)
			c5651_4 := simd.f32x4(5651)
			c2473_4 := simd.f32x4(2473)
			cexp_4 := simd.f32x4(-0.0278)
			rem_lo4 := simd.f32x4(0.002)
			rem_hi4 := simd.f32x4(19.998)
			h_deep4 := simd.f32x4(-1500.0)
			lo4 := simd.f32x4(LO)
			bin4 := simd.f32x4(BIN)
			inv20_4 := simd.f32x4(0.05)
			zero_i4 := simd.i32x4(0)
			max_b4 := simd.i32x4(SEA_BINS - 1)
			min_bv := simd.i32x4(SEA_BINS - 1)
			max_bv := simd.i32x4(0)
			min_bs := i32(SEA_BINS - 1)
			max_bs := i32(0)
			fr := step_framed
			NONE4 :: bit_set[0..=3]{}
			ALL4 :: bit_set[0..=3]{0, 1, 2, 3}
			// Exact f32 truncation int((h - LO) / 20.0) without divps: since f32(0.05) > 1/20,
			// q = trunc(x * 0.05) is either exact or 1 too high (when f32(q)*20 > x).
			div20_bin4 :: #force_inline proc(h4, lo4, inv20_4, bin4: simd.f32x4, zero_i4, max_b4: simd.i32x4) -> simd.i32x4 {
				x4 := h4 - lo4
				q4 := simd.i32x4(x4*inv20_4)
				q4 += transmute(simd.i32x4)simd.lanes_gt(simd.f32x4(q4)*bin4, x4)
				return simd.clamp(q4, zero_i4, max_b4)
			}
			c := lo
			for c < hi {
				blk_end := min((c | 63) + 1, hi)
				bi := c >> 6
				has_slab := sblk[bi] != 0
				has_spot := pblk[bi] != 0
				for c < blk_end {
					if c + 4 <= blk_end {
						cb4 := uload_u32(&conts[c])
						if cb4 == 0x01010101 {
							th4 := uload_f4(&thicks[c])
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
							ustore_f4(&hs[c], h4)
							bv := div20_bin4(h4, lo4, inv20_4, bin4, zero_i4, max_b4)
							min_bv = simd.min(min_bv, bv)
							max_bv = simd.max(max_bv, bv)
							b4 := simd.to_array(bv)
							bins[b4[0]] += f64(areas[c])
							bins[b4[1]] += f64(areas[c + 1])
							bins[b4[2]] += f64(areas[c + 2])
							bins[b4[3]] += f64(areas[c + 3])
							c += 4
							continue
						} else if cb4 == 0 {
							th4 := uload_f4(&thicks[c])
							if none4(simd.lanes_gt(th4, mature4)) {
								a4 := simd.max(gt4 - uload_f4(&borns[c]), zero4)
								m_ge20 := simd.lanes_ge(a4, c20_4)
								depth4: simd.f32x4
								used_fast_exp := false
								if all4(m_ge20) {
									a0 := simd.swizzle(a4, 0, 0, 0, 0)
									if all4(simd.lanes_eq(a4, a0)) {
										depth4 = simd.f32x4(ocean_depth_ge20(simd.extract(a4, 0), half_d, cache))
									} else {
										idx4 := simd.i32x4(a4*two4)
										if all4(simd.lanes_eq(simd.f32x4(idx4)*half4, a4) & simd.lanes_le(simd.u32x4(idx4), max_hi4)) {
											ia := simd.to_array(idx4)
											depth4 = {half_d[ia[0]], half_d[ia[1]], half_d[ia[2]], half_d[ia[3]]}
										} else if !fr {
											depth4 = c5651_4 - c2473_4*exp_f32x4_neg(cexp_4*a4)
											used_fast_exp = true
										} else {
											aa := simd.to_array(a4)
											da: [4]f32
											#unroll for m in 0..<4 do da[m] = ocean_depth_ge20(aa[m], half_d, cache)
											depth4 = simd.from_array(da)
										}
									}
								} else if none4(m_ge20) {
									depth4 = simd.f32x4(2600) + simd.f32x4(365)*simd.sqrt(a4)
								} else if !fr {
									d_lt := simd.f32x4(2600) + simd.f32x4(365)*simd.sqrt(a4)
									d_ge := c5651_4 - c2473_4*exp_f32x4_neg(cexp_4*a4)
									depth4 = simd.select(m_ge20, d_ge, d_lt)
									used_fast_exp = true
								} else {
									aa := simd.to_array(a4)
									da: [4]f32
									#unroll for m in 0..<4 {
										am := aa[m]
										da[m] = 2600 + 365*math.sqrt(am) if am < 20 else ocean_depth_ge20(am, half_d, cache)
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
								x4 := h4 - lo4
								q4 := simd.i32x4(x4*inv20_4)
								q4 += transmute(simd.i32x4)simd.lanes_gt(simd.f32x4(q4)*bin4, x4)
								if used_fast_exp {
									rem4 := x4 - simd.f32x4(q4)*bin4
									safe := simd.lanes_gt(rem4, rem_lo4) & simd.lanes_lt(rem4, rem_hi4) & simd.lanes_lt(h4, h_deep4)
									if !all4(safe) {
										smask := simd.extract_msbs(safe)
										ha := simd.to_array(h4)
										aa := simd.to_array(a4)
										tha := simd.to_array(th4)
										for m in 0..<4 do if !(m in smask) && aa[m] >= 20 {
											hm := -ocean_depth_ge20(aa[m], half_d, cache) + (tha[m] - 7)*217
											if has_slab {
												if sv := sdf[c + m]; sv.tag >= svis_sh && sv.dist < 150 do hm -= 2500*(1 - sv.dist/150)
											}
											if has_spot {
												if pv := pdf[c + m]; pv.tag >= pvis_sh && pv.dist < 400 do hm += 900*(1 - pv.dist/400)
											}
											ha[m] = hm
										}
										h4 = simd.from_array(ha)
										q4 = div20_bin4(h4, lo4, inv20_4, bin4, zero_i4, max_b4)
									}
								}
								ustore_f4(&hs[c], h4)
								bv := simd.clamp(q4, zero_i4, max_b4)
								min_bv = simd.min(min_bv, bv)
								max_bv = simd.max(max_bv, bv)
								b4 := simd.to_array(bv)
								bins[b4[0]] += f64(areas[c])
								bins[b4[1]] += f64(areas[c + 1])
								bins[b4[2]] += f64(areas[c + 2])
								bins[b4[3]] += f64(areas[c + 3])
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
						pl := plates[c]
						sync.atomic_or_explicit(&g.measure_dirty_mask[pl >> 6], u64(1) << (pl & 63), .Relaxed)
					}
					h: f32
					if cn {
						h = (th - FLOATS)*(152 if th > FLOATS else 217)
					} else {
						a := max(gt - borns[c], 0)
						depth := 2600 + 365*math.sqrt(a) if a < 20 else ocean_depth_ge20(a, half_d, cache)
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
					bi_c := i32(clamp(bi_s, 0, SEA_BINS - 1))
					min_bs = min(min_bs, bi_c)
					max_bs = max(max_bs, bi_c)
					bins[bi_c] += f64(areas[c])
					c += 1
				}
			}
			mna, mxa := simd.to_array(min_bv), simd.to_array(max_bv)
			crew.sea_bin_lo[id] = min(min_bs, min(min(mna[0], mna[1]), min(mna[2], mna[3])))
			crew.sea_bin_hi[id] = max(max_bs, max(max(mxa[0], mxa[1]), max(mxa[2], mxa[3])))
			}
		})
		total_bins: [SEA_BINS]f64
		#no_bounds_check for p in 0..<SEA_PARTS {
			blo, bhi := int(crew.sea_bin_lo[p]), int(crew.sea_bin_hi[p])
			sb := raw_data(crew.sea_bins[p][:])
			for b in blo..=bhi {
				total_bins[b] += sb[b]
				sb[b] = 0
			}
		}
		g.sea = sea_level_from_bins(&total_bins)
	}

	// Each cell over the sea loses what wears off it, high ground fast and low plains hardly at all,
	// and each cell under the sea takes its share of what its neighbours lost; thickened continent
	// spreads into its thinner neighbours. Uses regular interior offsets (zero g.nbr reads on 98.4% of cells).
	if g.patch {
		crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			sea := g.sea
			dt := g.dt
			hs := raw_data(g.h)
			thicks := raw_data(g.thick)
			conts := raw_data(g.cont)
			plates := raw_data(g.plate)
			nbrs := raw_data(g.nbr)
			worns := raw_data(g.worn)
			flows := raw_data(g.flow)
			slump := SLUMP*g.cell_km/CELL_KM
			sea4 := simd.f32x4(sea)
			low4 := simd.f32x4(LOWLAND)
			zero4 := simd.f32x4(0)
			ALL4 :: bit_set[0..=3]{0, 1, 2, 3}
			c := lo
			for c < hi {
				if c + 4 <= hi && uload_u32(&conts[c]) == 0 {
					over4 := uload_f4(&hs[c]) - sea4
					if all4(simd.lanes_le(over4, low4)) {
						ustore_f4(&worns[c], zero4)
						ustore_f4(&flows[c], zero4)
						c += 4
						continue
					}
				}
				w: f32
				if over := hs[c] - sea; over > LOWLAND do w = min((over - LOWLAND)/152*dt/WEAR*min(1, over/1500), thicks[c] - 7)
				worns[c] = w
				f: f32
				if conts[c] {
					pc := plates[c]
					tc := thicks[c]
					nb := nbrs[c]
					#unroll for j in 0..<4 {
						n := nb[j]
						if plates[n] == pc && conts[n] {
							if d := thicks[n] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) }
						}
					}
				}
				flows[c] = f
				c += 1
			}
			}
		})
		crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			sea := g.sea
			hs := raw_data(g.h)
			thicks := raw_data(g.thick)
			worns := raw_data(g.worn)
			flows := raw_data(g.flow)
			nbrs := raw_data(g.nbr)
			areas := raw_data(g.area)
			for c in lo..<hi {
				if delta := flows[c] - worns[c]; delta != 0 do thicks[c] += delta
				if hs[c] >= sea do continue
				nb := nbrs[c]
				#unroll for j in 0..<4 {
					k := nb[j]
					if wk := worns[k]; wk > 0 {
						knb := nbrs[k]
						lows := int(hs[knb[0]] < sea) + int(hs[knb[1]] < sea) + int(hs[knb[2]] < sea) + int(hs[knb[3]] < sea)
						thicks[c] += wk*areas[k]/areas[c]/f32(lows)
					}
				}
			}
			}
		})
		// A regional history's finer cells spread thickened crust as often as it takes to spread it as far.
		// Parallel 4-wide SIMD grid pass (8 parts, zero cont_cells list, early exit when converged).
		extra := int(math.round(CELL_KM*CELL_KM/DT/(g.cell_km*g.cell_km/g.dt))) - 1
		if extra > 0 {
			rflow_slump = SLUMP*g.cell_km/CELL_KM
			for _ in 0..<extra {
				rflow_moved = 0
				crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
					#no_bounds_check {
					g := globe
					slump := rflow_slump
					plates := raw_data(g.plate)
					conts := raw_data(g.cont)
					nbrs := raw_data(g.nbr)
					src := raw_data(g.thick)
					dst := raw_data(g.next_thick)
					slump4 := simd.f32x4(slump)
					neg_slump4 := simd.f32x4(-slump)
					flow4 := simd.f32x4(FLOW)
					zero4 := simd.f32x4(0)
					ALL4 :: bit_set[0..=3]{0, 1, 2, 3}
					moved := false
					c := lo
					for c < hi {
						if c + 16 <= hi && (uload_u64(&conts[c]) | uload_u64(&conts[c + 8])) == 0 {
							ustore_f4(&dst[c], uload_f4(&src[c]))
							ustore_f4(&dst[c + 4], uload_f4(&src[c + 4]))
							ustore_f4(&dst[c + 8], uload_f4(&src[c + 8]))
							ustore_f4(&dst[c + 12], uload_f4(&src[c + 12]))
							c += 16
							continue
						}
						if c + 4 <= hi {
							cb4 := uload_u32(&conts[c])
							if cb4 == 0 {
								ustore_f4(&dst[c], uload_f4(&src[c]))
								c += 4
								continue
							} else if cb4 == 0x01010101 {
								j := c/REGION_N
								i := c - j*REGION_N
								if j >= 1 && j <= REGION_N - 2 && i >= 1 && i <= REGION_N - 5 {
									tc4 := uload_f4(&src[c])
									d0 := uload_f4(&src[c + 1]) - tc4
									d1 := uload_f4(&src[c - 1]) - tc4
									d2 := uload_f4(&src[c + REGION_N]) - tc4
									d3 := uload_f4(&src[c - REGION_N]) - tc4
									flat := simd.lanes_le(simd_abs4(d0), slump4) &
									        simd.lanes_le(simd_abs4(d1), slump4) &
									        simd.lanes_le(simd_abs4(d2), slump4) &
									        simd.lanes_le(simd_abs4(d3), slump4)
									if all4(flat) {
										ustore_f4(&dst[c], tc4)
										c += 4
										continue
									}
									pc4 := u32(plates[c])*0x01010101
									if uload_u32(&plates[c]) == pc4 && uload_u32(&plates[c - 1]) == pc4 && uload_u32(&plates[c + 1]) == pc4 &&
									   uload_u32(&plates[c - REGION_N]) == pc4 && uload_u32(&plates[c + REGION_N]) == pc4 &&
									   uload_u32(&conts[c - 1]) == 0x01010101 && uload_u32(&conts[c + 1]) == 0x01010101 &&
									   uload_u32(&conts[c - REGION_N]) == 0x01010101 && uload_u32(&conts[c + REGION_N]) == 0x01010101 {
										f4 := simd.select(simd.lanes_gt(d0, slump4), flow4*(d0 - slump4), simd.select(simd.lanes_lt(d0, neg_slump4), flow4*(d0 + slump4), zero4))
										f4 += simd.select(simd.lanes_gt(d1, slump4), flow4*(d1 - slump4), simd.select(simd.lanes_lt(d1, neg_slump4), flow4*(d1 + slump4), zero4))
										f4 += simd.select(simd.lanes_gt(d2, slump4), flow4*(d2 - slump4), simd.select(simd.lanes_lt(d2, neg_slump4), flow4*(d2 + slump4), zero4))
										f4 += simd.select(simd.lanes_gt(d3, slump4), flow4*(d3 - slump4), simd.select(simd.lanes_lt(d3, neg_slump4), flow4*(d3 + slump4), zero4))
										ustore_f4(&dst[c], tc4 + f4)
										moved = true
										c += 4
										continue
									}
								}
							}
						}
						tc := src[c]
						if !conts[c] {
							dst[c] = tc
							c += 1
							continue
						}
						pc := plates[c]
						nb := nbrs[c]
						f: f32
						#unroll for j in 0..<4 {
							n := nb[j]
							if plates[n] == pc && conts[n] {
								if d := src[n] - tc; d > slump { f += FLOW*(d - slump) } else if d < -slump { f += FLOW*(d + slump) }
							}
						}
						if f != 0 {
							dst[c] = tc + f
							moved = true
						} else {
							dst[c] = tc
						}
						c += 1
					}
					if moved do sync.atomic_store_explicit(&rflow_moved, 1, .Relaxed)
					}
				})
				g.thick, g.next_thick = g.next_thick, g.thick
				if rflow_moved == 0 do break
			}
		}
	} else {
		// Pass 1 (parallel): 4-wide SIMD ocean/continent wear & flow writing directly to g.next_thick;
		// coastal cliff cells write worns[k] = w and mark 64-cell sea_bits for parallel Pass 2 deposits!
		crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
			#no_bounds_check {
			g := globe
			cliffs := &crew.dyn[id].cliffs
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
			sea_low_safe4 := simd.f32x4(sea + LOWLAND - 1.0)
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
				if c + 16 <= hi && (uload_u64(&conts[c]) | uload_u64(&conts[c + 8])) == 0 {
					m_ok := simd.lanes_le(uload_f4(&hs[c]), sea_low_safe4) &
					        simd.lanes_le(uload_f4(&hs[c + 4]), sea_low_safe4) &
					        simd.lanes_le(uload_f4(&hs[c + 8]), sea_low_safe4) &
					        simd.lanes_le(uload_f4(&hs[c + 12]), sea_low_safe4)
					if all4(m_ok) {
						ustore_f4(&nthicks[c], uload_f4(&thicks[c]))
						ustore_f4(&nthicks[c + 4], uload_f4(&thicks[c + 4]))
						ustore_f4(&nthicks[c + 8], uload_f4(&thicks[c + 8]))
						ustore_f4(&nthicks[c + 12], uload_f4(&thicks[c + 12]))
						c += 16
						continue
					}
				}
				if c + 4 <= hi {
					cb4 := uload_u32(&conts[c])
					if cb4 == 0 {
						if all4(simd.lanes_le(uload_f4(&hs[c]), sea_low_safe4)) {
							ustore_f4(&nthicks[c], uload_f4(&thicks[c]))
							c += 4
							continue
						}
					} else if cb4 == 0x01010101 {
						ci, cj := c & 255, (c >> 8) & 255
						if ci >= 1 && ci <= 251 && cj >= 1 && cj <= 254 {
							tc4 := uload_f4(&thicks[c])
							d0 := uload_f4(&thicks[c + 1]) - tc4
							d1 := uload_f4(&thicks[c - 1]) - tc4
							d2 := uload_f4(&thicks[c + GLOBE_N]) - tc4
							d3 := uload_f4(&thicks[c - GLOBE_N]) - tc4
							flat := simd.lanes_le(simd_abs4(d0), slump4) &
							        simd.lanes_le(simd_abs4(d1), slump4) &
							        simd.lanes_le(simd_abs4(d2), slump4) &
							        simd.lanes_le(simd_abs4(d3), slump4)
							is_flat := all4(flat)
							pc4 := u32(plates[c])*0x01010101
							uniform_nb := !is_flat &&
							              uload_u32(&plates[c]) == pc4 && uload_u32(&plates[c - 1]) == pc4 && uload_u32(&plates[c + 1]) == pc4 &&
							              uload_u32(&plates[c - GLOBE_N]) == pc4 && uload_u32(&plates[c + GLOBE_N]) == pc4 &&
							              uload_u32(&conts[c - 1]) == 0x01010101 && uload_u32(&conts[c + 1]) == 0x01010101 &&
							              uload_u32(&conts[c - GLOBE_N]) == 0x01010101 && uload_u32(&conts[c + GLOBE_N]) == 0x01010101
							if is_flat || uniform_nb {
								over4 := uload_f4(&hs[c]) - sea4
								mask_over := simd.lanes_gt(over4, low4)
								no_wear := none4(mask_over)
								if is_flat && no_wear {
									ustore_f4(&nthicks[c], tc4)
									c += 4
									continue
								}
								f4 := zero4
								if uniform_nb {
									f4 = simd.select(simd.lanes_gt(d0, slump4), flow4*(d0 - slump4), simd.select(simd.lanes_lt(d0, neg_slump4), flow4*(d0 + slump4), zero4))
									f4 += simd.select(simd.lanes_gt(d1, slump4), flow4*(d1 - slump4), simd.select(simd.lanes_lt(d1, neg_slump4), flow4*(d1 + slump4), zero4))
									f4 += simd.select(simd.lanes_gt(d2, slump4), flow4*(d2 - slump4), simd.select(simd.lanes_lt(d2, neg_slump4), flow4*(d2 + slump4), zero4))
									f4 += simd.select(simd.lanes_gt(d3, slump4), flow4*(d3 - slump4), simd.select(simd.lanes_lt(d3, neg_slump4), flow4*(d3 + slump4), zero4))
								}
								if no_wear {
									ustore_f4(&nthicks[c], tc4 + f4)
									c += 4
									continue
								}
								w4 := simd.min((((over4 - low4)/c152_4)*dt4)/wear4*simd.min(one4, over4/c1500_4), tc4 - c7_4)
								w4 = simd.select(mask_over, w4, zero4)
								ustore_f4(&nthicks[c], tc4 + (f4 - w4))
								wpos := simd.lanes_gt(w4, zero4)
								if !none4(wpos) {
									if ci >= 2 && ci <= 250 && cj >= 2 && cj <= 253 {
										sea_nb := simd.lanes_lt(uload_f4(&hs[c + 1]), sea4) |
										          simd.lanes_lt(uload_f4(&hs[c - 1]), sea4) |
										          simd.lanes_lt(uload_f4(&hs[c + GLOBE_N]), sea4) |
										          simd.lanes_lt(uload_f4(&hs[c - GLOBE_N]), sea4)
										c_hit := wpos & sea_nb
										if !none4(c_hit) {
											cmask := simd.extract_msbs(c_hit)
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
		// Pass 2 (parallel): coastal deposits ONLY on exact marked coastal sea cells (49 KB bitset).
		total_cliffs := 0
		for &d in crew.dyn do total_cliffs += len(d.cliffs)
		if total_cliffs > 0 {
			crew_run_parts(DYN_PARTS if total_cliffs >= 256 else 1, len(g.sea_bits), proc(id, lo, hi: int) {
				#no_bounds_check {
				g := globe
				sea_bits := raw_data(g.sea_bits)
				hs := raw_data(g.h)
				worns := raw_data(g.worn)
				thicks := raw_data(g.thick)
				conts := raw_data(g.cont)
				borns := raw_data(g.born)
				sdf := raw_data(g.df[.Slab])
				pdf := raw_data(g.df[.Spot])
				svis_sh := u32(g.exp_gen[.Slab]*4) << SPREAD_SHIFT
				pvis_sh := u32(g.exp_gen[.Spot]*4) << SPREAD_SHIFT
				gt := g.t
				areas := raw_data(g.area)
				nbrs := raw_data(g.nbr)
				sea := g.sea
				fr := step_framed
				for bi in lo..<hi {
					bits := sea_bits[bi]
					if bits == 0 do continue
					c_base := bi << 6
					for ; bits != 0; bits &= bits - 1 {
						cm := c_base + int(intrinsics.count_trailing_zeros(bits))
						if !fr && !conts[cm] && hs[cm] < -1499.0 {
							a := max(gt - borns[cm], 0)
							if a >= 20 {
								hi_idx := i32(a*2.0)
								depth := half_int_depth[hi_idx] if (u32(hi_idx) <= HALF_INT_MAX && f32(hi_idx)*0.5 == a) else (5651 - 2473*math.exp(-0.0278*a))
								h := -depth + (thicks[cm] - 7)*217
								if sv := sdf[cm]; sv.tag >= svis_sh && sv.dist < 150 do h -= 2500*(1 - sv.dist/150)
								if pv := pdf[cm]; pv.tag >= pvis_sh && pv.dist < 400 do h += 900*(1 - pv.dist/400)
								hs[cm] = h
							}
						}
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
			for &d in crew.dyn do for k in d.cliffs do worns[k] = 0
			}
		}
	}
	// Fused arc volcano build + volcano wear (1 pass over volcanoes instead of 2!).
	if len(g.volcanoes) < 2048 {
		band := ARC_HALF + 0.5*g.cell_km
		fvis_sh := u32(g.exp_gen[.Front]*4) << SPREAD_SHIFT
		fdf := g.df[.Front]
		svis_sh := u32(g.exp_gen[.Slab]*4) << SPREAD_SHIFT
		pvis_sh := u32(g.exp_gen[.Spot]*4) << SPREAD_SHIFT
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
			hc := g.h[c]
			if !g.patch && !step_framed && hc < -1499.0 && (hc - g.sea + v.built > -1.0 || t >= -22.0) && !g.cont[c] && (g.sea_bits[c >> 6] & (u64(1) << uint(c & 63))) == 0 {
				a := max(t - g.born[c], 0)
				if a >= 20 {
					hi_idx := i32(a*2.0)
					depth := half_int_depth[hi_idx] if (u32(hi_idx) <= HALF_INT_MAX && f32(hi_idx)*0.5 == a) else (5651 - 2473*math.exp(-0.0278*a))
					hc = -depth + (g.thick[c] - 7)*217
					if sv := g.df[.Slab][c]; sv.tag >= svis_sh && sv.dist < 150 do hc -= 2500*(1 - sv.dist/150)
					if pv := g.df[.Spot][c]; pv.tag >= pvis_sh && pv.dist < 400 do hc += 900*(1 - pv.dist/400)
				}
			}
			base := hc - g.sea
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
				conts := raw_data(g.cont)
				borns := raw_data(g.born)
				thicks := raw_data(g.thick)
				sdf := raw_data(g.df[.Slab])
				pdf := raw_data(g.df[.Spot])
				sea_bits := raw_data(g.sea_bits)
				svis_sh := u32(g.exp_gen[.Slab]*4) << SPREAD_SHIFT
				pvis_sh := u32(g.exp_gen[.Spot]*4) << SPREAD_SHIFT
				fr := step_framed
				for idx in lo..<hi {
					if idx + 8 < hi {
						if pv := &vols[idx + 8]; !pv.gone {
							intrinsics.prefetch_read_data(&hs[pv.cell], 3)
							if pv.arc {
								intrinsics.prefetch_read_data(&fdf[pv.cell], 3)
								intrinsics.prefetch_read_data(&plates[pv.cell], 3)
							}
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
						hc := hs[c]
						if !fr && hc < -1499.0 && (hc - sea + v.built > -1.0 || t >= -22.0) && !conts[c] && (sea_bits[c >> 6] & (u64(1) << uint(c & 63))) == 0 {
							a := max(t - borns[c], 0)
							if a >= 20 {
								hi_idx := i32(a*2.0)
								depth := half_int_depth[hi_idx] if (u32(hi_idx) <= HALF_INT_MAX && f32(hi_idx)*0.5 == a) else (5651 - 2473*math.exp(-0.0278*a))
								hc = -depth + (thicks[c] - 7)*217
								if sv := sdf[c]; sv.tag >= svis_sh && sv.dist < 150 do hc -= 2500*(1 - sv.dist/150)
								if pv := pdf[c]; pv.tag >= pvis_sh && pv.dist < 400 do hc += 900*(1 - pv.dist/400)
							}
						}
						base := hc - sea
						if top := base + v.built; top > 0 do v.built -= min(top, max(top*VOLCANO_WEAR, 40)*dt)
						v.top = base + v.built
					}
				}
			}
			}
		})
	}
	if !g.patch {
		has_cl := false
		for &d in crew.dyn do if len(d.cliffs) > 0 { has_cl = true; break }
		if has_cl do mem.zero_slice(g.sea_bits)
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

// Volcanoes sunk with their slab, or worn to nothing, are dropped (zero heap allocation).
volcanoes_compact :: proc() {
	#no_bounds_check {
	g := globe
	vols := raw_data(g.volcanoes)
	n := len(g.volcanoes)
	hotspots := raw_data(g.hotspots)
	nh := len(g.hotspots)
	gt := g.t
	keep := 0
	for i in 0..<n {
		v := vols[i]
		if v.gone || (v.built < 50 && gt - v.last > 10) {
			if !v.arc && v.spot >= 0 && int(v.spot) < nh && hotspots[v.spot].last == i {
				hotspots[v.spot].last = -1
			}
			continue
		}
		if !v.arc && v.spot >= 0 && int(v.spot) < nh && hotspots[v.spot].last == i {
			hotspots[v.spot].last = keep
		}
		if keep != i do vols[keep] = v
		keep += 1
	}
	resize_dynamic_array(&g.volcanoes, keep)
	}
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
// exact 1-seed fast path (handles all isolated hotspots & 1-seed fronts), 4-ahead software
// prefetch, single-cache-line xyza d2 filter, and 4-wide simd.sqrt over passing neighbors.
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
	buckets := &crew.worker[wid].spread_buckets
	visited := &crew.worker[wid].spread_visited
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
	max_card := g.max_card_km
	max_diag := g.max_diag_km
	div10_exact :: #force_inline proc(d: f32) -> int {
		bi := int(d*0.1)
		if f32(bi*10) > d do bi -= 1
		return bi
	}
	max_b := min(int(reach/10), len(buckets) - 1)
	for b in 1..=max_b do clear(&buckets[b])

	if n_seeds == 1 {
		src := u32(buckets[0][0])
		vis_src := vis_sh | src
		sc4 := xyza[src]
		for b in 0..=max_b {
			b_lo := f32(b*10)
			bk := &buckets[b]
			for idx := 0; idx < len(bk^); idx += 1 {
				bk_ptr := raw_data(bk^)
				c := bk_ptr[idx]
				if idx + 8 < len(bk^) {
					nc := bk_ptr[idx + 8]
					intrinsics.prefetch_read_data(&df[nc], 3)
					intrinsics.prefetch_read_data(&xyza[nc], 3)
					if nc >= GLOBE_N && nc < GLOBE_CELLS - GLOBE_N {
						intrinsics.prefetch_read_data(&df[nc + GLOBE_N], 3)
						intrinsics.prefetch_read_data(&df[nc - GLOBE_N], 3)
						intrinsics.prefetch_read_data(&xyza[nc + GLOBE_N], 3)
						intrinsics.prefetch_read_data(&xyza[nc - GLOBE_N], 3)
					}
				}
				ci, cj := int(c) & 255, (int(c) >> 8) & 255
				if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
					nb := [8]i32{c + 1, c - 1, c + GLOBE_N, c - GLOBE_N, c + GLOBE_N + 1, c + GLOBE_N - 1, c - GLOBE_N + 1, c - GLOBE_N - 1}
					#unroll for k in 0..<8 {
						n := nb[k]
						if plates[n] == pc && df[n].tag < vis_sh {
							diff := xyza[n] - sc4
							sq := diff*diff
							d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
							if d2 < reach2_hi {
								if d := math.sqrt(d2)*PLANET; d < reach {
									df[n] = {d, vis_src}
									when DO_ARC do push_i32(visited, n)
									when HAS_BLK do mark_blk(blk_mark, n)
									if b == 0 || d >= b_lo do push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
								}
							}
						}
					}
				} else {
					for n in nbrs[c] {
						if plates[n] != pc || df[n].tag >= vis_sh do continue
						diff := xyza[n] - sc4
						sq := diff*diff
						d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
						if d2 >= reach2_hi do continue
						if d := math.sqrt(d2)*PLANET; d < reach {
							df[n] = {d, vis_src}
							when DO_ARC do push_i32(visited, n)
							when HAS_BLK do mark_blk(blk_mark, n)
							if b == 0 || d >= b_lo do push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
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
				bk_ptr := raw_data(bk^)
				c := bk_ptr[idx]
				if idx + 8 < len(bk^) {
					nc := bk_ptr[idx + 8]
					intrinsics.prefetch_read_data(&df[nc], 3)
					intrinsics.prefetch_read_data(&xyza[nc], 3)
					if nc >= GLOBE_N && nc < GLOBE_CELLS - GLOBE_N {
						intrinsics.prefetch_read_data(&df[nc + GLOBE_N], 3)
						intrinsics.prefetch_read_data(&df[nc - GLOBE_N], 3)
						intrinsics.prefetch_read_data(&xyza[nc + GLOBE_N], 3)
						intrinsics.prefetch_read_data(&xyza[nc - GLOBE_N], 3)
					}
				}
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
				min_d_card := cv.dist - max_card
				min_d_diag := cv.dist - max_diag
				ci, cj := int(c) & 255, (int(c) >> 8) & 255
				if ci > 0 && ci < 255 && cj > 0 && cj < 255 {
					nb := [8]i32{c + 1, c - 1, c + GLOBE_N, c - GLOBE_N, c + GLOBE_N + 1, c + GLOBE_N - 1, c - GLOBE_N + 1, c - GLOBE_N - 1}
					#unroll for k in 0..<8 {
						n := nb[k]
						if plates[n] == pc {
							nv := df[n]
							if (nv.tag &~ DONE_BIT) != vis_src {
								if nv.tag < vis_sh {
									diff := xyza[n] - sc4
									sq := diff*diff
									d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
									if d2 < reach2_hi {
										if d := math.sqrt(d2)*PLANET; d < reach {
											df[n] = {d, vis_src}
											push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
											when DO_ARC do push_i32(visited, n)
											when HAS_BLK do mark_blk(blk_mark, n)
										}
									}
								} else if nv.tag < seed_sh && nv.dist > (min_d_card if k < 4 else min_d_diag) {
									diff := xyza[n] - sc4
									sq := diff*diff
									d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
									if d2 < nv.dist*nv.dist*dn2_scale {
										if d := math.sqrt(d2)*PLANET; d < nv.dist {
											df[n] = {d, vis_src}
											push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
										}
									}
								}
							}
						}
					}
				} else {
					nb := nbrs[c]
					for k in 0..<8 {
						n := nb[k]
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
								when DO_ARC do push_i32(visited, n)
								when HAS_BLK do mark_blk(blk_mark, n)
							}
						} else if nv.tag < seed_sh && nv.dist > (min_d_card if k < 4 else min_d_diag) {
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
		}
	}
	when DO_ARC {
		setbacks := raw_data(g.setback)
		thicks := raw_data(g.thick)
		conts := raw_data(g.cont)
		astamp := raw_data(g.active_stamp)
		agen := g.active_gen
		vents := &crew.worker[wid].spread_vents
		grow := ARC_GROWS*g.dt
		vent_band := 0.6*g.cell_km
		v_ptr := raw_data(visited^)
		v_len := len(visited^)
		for vi in 0..<v_len {
			if vi + 8 < v_len {
				pc := v_ptr[vi + 8]
				intrinsics.prefetch_read_data(&df[pc], 3)
				intrinsics.prefetch_read_data(&thicks[pc], 3)
			}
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
// spread_planet_core (zero runtime branches/spills), and handles regional patches with xyza + SIMD sqrt.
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
	buckets := &crew.worker[wid].spread_buckets
	visited := &crew.worker[wid].spread_visited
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
	if n_seeds == 1 {
		src := u32(buckets[0][0])
		vis_src := vis_sh | src
		sc4 := xyza[src]
		for b in 0..=max_b {
			b_lo := f32(b*10)
			bk := &buckets[b]
			for idx := 0; idx < len(bk^); idx += 1 {
				bk_ptr := raw_data(bk^)
				c := bk_ptr[idx]
				if idx + 4 < len(bk^) {
					nc := bk_ptr[idx + 4]
					intrinsics.prefetch_read_data(&df[nc], 3)
					intrinsics.prefetch_read_data(&plates[nc], 3)
				}
				ci, cj := int(c)%REGION_N, int(c)/REGION_N
				if ci > 0 && ci < REGION_N - 1 && cj > 0 && cj < REGION_N - 1 {
					nb := [8]i32{c + 1, c - 1, c + REGION_N, c - REGION_N, c + REGION_N + 1, c + REGION_N - 1, c - REGION_N + 1, c - REGION_N - 1}
					#unroll for k in 0..<8 {
						n := nb[k]
						if plates[n] == pc && df[n].tag < vis_sh {
							diff := xyza[n] - sc4
							sq := diff*diff
							d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
							if d2 < reach2_hi {
								if d := math.sqrt(d2)*PLANET; d < reach {
									df[n] = {d, vis_src}
									if do_arc do push_i32(visited, n)
									if b == 0 || d >= b_lo do push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
								}
							}
						}
					}
				} else {
					for n in nbrs[c] {
						if plates[n] != pc || df[n].tag >= vis_sh do continue
						diff := xyza[n] - sc4
						sq := diff*diff
						d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
						if d2 >= reach2_hi do continue
						if d := math.sqrt(d2)*PLANET; d < reach {
							df[n] = {d, vis_src}
							if do_arc do push_i32(visited, n)
							if b == 0 || d >= b_lo do push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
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
				bk_ptr := raw_data(bk^)
				c := bk_ptr[idx]
				if idx + 4 < len(bk^) {
					nc := bk_ptr[idx + 4]
					intrinsics.prefetch_read_data(&df[nc], 3)
					intrinsics.prefetch_read_data(&plates[nc], 3)
				}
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
				min_d_card := cv.dist - 7.0
				min_d_diag := cv.dist - 9.5
				ci, cj := int(c)%REGION_N, int(c)/REGION_N
				if ci > 0 && ci < REGION_N - 1 && cj > 0 && cj < REGION_N - 1 {
					nb := [8]i32{c + 1, c - 1, c + REGION_N, c - REGION_N, c + REGION_N + 1, c + REGION_N - 1, c - REGION_N + 1, c - REGION_N - 1}
					#unroll for k in 0..<8 {
						n := nb[k]
						if plates[n] == pc {
							nv := df[n]
							if nv.tag >= vis_sh {
								min_d_k := min_d_card if k < 4 else min_d_diag
								if (nv.tag &~ DONE_BIT) != vis_src && nv.tag < seed_sh && nv.dist > min_d_k {
									diff := xyza[n] - sc4
									sq := diff*diff
									d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
									if d2 < nv.dist*nv.dist*dn2_scale {
										if d := math.sqrt(d2)*PLANET; d < nv.dist {
											df[n] = {d, vis_src}
											push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
										}
									}
								}
							} else {
								diff := xyza[n] - sc4
								sq := diff*diff
								d2 := (simd.extract(sq, 0) + simd.extract(sq, 1)) + simd.extract(sq, 2)
								if d2 < reach2_hi {
									if d := math.sqrt(d2)*PLANET; d < reach {
										df[n] = {d, vis_src}
										push_i32(&buckets[clamp(div10_exact(d), b, max_b)], n)
										if do_arc do push_i32(visited, n)
									}
								}
							}
						}
					}
				} else {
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
							if nv.tag >= seed_sh || nv.dist <= min_d_diag do continue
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
		}
	}
	if do_arc {
		setbacks := raw_data(g.setback)
		thicks := raw_data(g.thick)
		conts := raw_data(g.cont)
		astamp := raw_data(g.active_stamp)
		agen := g.active_gen
		vents := &crew.worker[wid].spread_vents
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
	g.measure_dirty_mask[big >> 6] |= u64(1) << (u32(big) & 63)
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
		// Fast parallel pre-screen for .Founder on planet (skips pcells allocation on ~95% rejected rolls!).
		if !g.patch && row.line == .Founder {
			pcells_pi = pi
			founder_old_lim = 0.75*row.old
			crew_run_parts(8, g.n_cells, proc(id, lo, hi: int) {
				#no_bounds_check {
				g := globe
				pi := pcells_pi
				pi16 := simd.u8x16(pi)
				plates := raw_data(g.plate)
				conts := raw_data(g.cont)
				thicks := raw_data(g.thick)
				borns := raw_data(g.born)
				areas := raw_data(g.area)
				t := g.t
				lim := founder_old_lim
				old := f32(0)
				mov := f64(0)
				k := lo
				for ; k + 16 <= hi; k += 16 {
					eq := simd.lanes_eq(uload_u8x16(&plates[k]), pi16)
					when ODIN_ARCH == .arm64 { if !any16(eq) do continue }
					m := transmute(u16)simd.extract_msbs(eq)
					for bits := u32(m); bits != 0; bits &= bits - 1 {
						c := k + int(intrinsics.count_trailing_zeros(bits))
						age := t - borns[c]
						if age > old do old = age
						if !conts[c] && thicks[c] <= BUOYANT && age > lim do mov += f64(areas[c])
					}
				}
				for ; k < hi; k += 1 do if plates[k] == pi {
					age := t - borns[k]
					if age > old do old = age
					if !conts[k] && thicks[k] <= BUOYANT && age > lim do mov += f64(areas[k])
				}
				founder_oldest[id] = old
				founder_moved[id] = mov
				}
			})
			oldest_all := f32(0)
			moved_est := f64(0)
			for id in 0..<8 {
				oldest_all = max(oldest_all, founder_oldest[id])
				moved_est += founder_moved[id]
			}
			if oldest_all < row.old || moved_est < 0.149*f64(p.area) || moved_est > 0.851*f64(p.area) do continue
		}
		// Collect cells belonging to plate i in exact ascending order (parallel on planet!).
		pcells: []i32
		if !g.patch {
			pcells_pi = pi
			crew_run_dyn(g.n_cells, proc(id, lo, hi: int) {
				#no_bounds_check {
				g := globe
				pi := pcells_pi
				pi16 := simd.u8x16(pi)
				plates := raw_data(g.plate)
				out := &crew.dyn[id].vents
				clear(out)
				k := lo
				for ; k + 16 <= hi; k += 16 {
					eq := simd.lanes_eq(uload_u8x16(&plates[k]), pi16)
					when ODIN_ARCH == .arm64 { if !any16(eq) do continue }
					m := transmute(u16)simd.extract_msbs(eq)
					for bits := u32(m); bits != 0; bits &= bits - 1 {
						push_i32(out, i32(k + int(intrinsics.count_trailing_zeros(bits))))
					}
				}
				for ; k < hi; k += 1 do if plates[k] == pi do push_i32(out, i32(k))
				}
			})
			tot := 0
			for id in 0..<DYN_PARTS do tot += len(crew.dyn[id].vents)
			pcells = make([]i32, tot, context.temp_allocator)
			off := 0
			for id in 0..<DYN_PARTS {
				n_c := len(crew.dyn[id].vents)
				copy(pcells[off:off + n_c], crew.dyn[id].vents[:])
				off += n_c
			}
		} else {
			pcells_dyn := make([dynamic]i32, 0, g.n_cells/8, context.temp_allocator)
			#no_bounds_check {
			plates := raw_data(g.plate)
			pi16 := simd.u8x16(pi)
			k := 0
			for ; k + 16 <= g.n_cells; k += 16 {
				eq := simd.lanes_eq(uload_u8x16(&plates[k]), pi16)
				when ODIN_ARCH == .arm64 { if !any16(eq) do continue }
				m := transmute(u16)simd.extract_msbs(eq)
				for bits := u32(m); bits != 0; bits &= bits - 1 {
					append(&pcells_dyn, i32(k + int(intrinsics.count_trailing_zeros(bits))))
				}
			}
			for ; k < g.n_cells; k += 1 do if plates[k] == pi do append(&pcells_dyn, i32(k))
			}
			pcells = pcells_dyn[:]
		}
		// Compact side array indexed by pcells position (10x smaller than g.n_cells!).
		side := make([]bool, len(pcells), context.temp_allocator)
		switch row.line {
		case .Across:
			c := linalg.normalize(p.cont_centre)
			e1 := linalg.normalize(linalg.cross(c, [3]f32{0.3, 0.5, 0.8}))
			e2 := linalg.cross(c, e1)
			best: f32 = 2e9
			sd := world_seed + 602 + u32(step)
			// Compute wander ONLY on continental cells first (4-wide SIMD noise3_4); skip ocean noise3 if rift rejected!
			cont_pos := make([dynamic]i32, 0, len(pcells)/2, context.temp_allocator)
			cont_cells := make([dynamic]i32, 0, len(pcells)/2, context.temp_allocator)
			ocean_pos := make([dynamic]i32, 0, len(pcells)/2, context.temp_allocator)
			ocean_cells := make([dynamic]i32, 0, len(pcells)/2, context.temp_allocator)
			#no_bounds_check {
			conts := raw_data(g.cont)
			for k, idx in pcells {
				if conts[k] {
					append(&cont_pos, i32(idx))
					append(&cont_cells, k)
				} else {
					append(&ocean_pos, i32(idx))
					append(&ocean_cells, k)
				}
			}
			}
			compute_wander :: proc(cells: []i32, out: []f32, sd: u32) {
				split_ctx = {cells = cells, wander = out, seed = sd}
				if len(cells) >= 2048 {
					crew_run_dyn(len(cells), proc(id, lo, hi: int) {
						#no_bounds_check {
						g := globe
						cs := raw_data(split_ctx.cells)
						ws := raw_data(split_ctx.wander)
						sd := split_ctx.seed
						cxs, cys, czs := raw_data(g.cx), raw_data(g.cy), raw_data(g.cz)
						rw4 := simd.f32x4(RIFT_WANDER)
						idx := lo
						for idx + 4 <= hi {
							c0, c1, c2, c3 := cs[idx], cs[idx + 1], cs[idx + 2], cs[idx + 3]
							px := simd.f32x4{cxs[c0], cxs[c1], cxs[c2], cxs[c3]}
							py := simd.f32x4{cys[c0], cys[c1], cys[c2], cys[c3]}
							pz := simd.f32x4{czs[c0], czs[c1], czs[c2], czs[c3]}
							ustore_f4(&ws[idx], rw4*noise3_4(px, py, pz, RIFT_WAVE, 3, sd))
							idx += 4
						}
						for ; idx < hi; idx += 1 do ws[idx] = RIFT_WANDER*noise3(g.centre[cs[idx]], RIFT_WAVE, 3, sd)
						}
					})
				} else {
					#no_bounds_check {
					g := globe
					cs := raw_data(cells)
					ws := raw_data(out)
					cxs, cys, czs := raw_data(g.cx), raw_data(g.cy), raw_data(g.cz)
					rw4 := simd.f32x4(RIFT_WANDER)
					n := len(cells)
					idx := 0
					for idx + 4 <= n {
						c0, c1, c2, c3 := cs[idx], cs[idx + 1], cs[idx + 2], cs[idx + 3]
						px := simd.f32x4{cxs[c0], cxs[c1], cxs[c2], cxs[c3]}
						py := simd.f32x4{cys[c0], cys[c1], cys[c2], cys[c3]}
						pz := simd.f32x4{czs[c0], czs[c1], czs[c2], czs[c3]}
						ustore_f4(&ws[idx], rw4*noise3_4(px, py, pz, RIFT_WAVE, 3, sd))
						idx += 4
					}
					for ; idx < n; idx += 1 do ws[idx] = RIFT_WANDER*noise3(g.centre[cs[idx]], RIFT_WAVE, 3, sd)
					}
				}
			}
			cont_wander := make([]f32, len(cont_cells), context.temp_allocator)
			compute_wander(cont_cells[:], cont_wander, sd)
			Cont_Trial :: struct { x: [3]f32, w, ar: f32 }
			ctrials := make([]Cont_Trial, len(cont_cells), context.temp_allocator)
			#no_bounds_check {
			centres := raw_data(g.centre)
			areas := raw_data(g.area)
			for k, m in cont_cells do ctrials[m] = {centres[k], cont_wander[m], areas[k]}
			}
			half_cell := 0.5*g.cell_km/PLANET
			ns: [6][3]f32
			for try in 0..<6 {
				a := 2*math.PI*hash01(i32(p.serial), step*8 + i32(try), world_seed + 601)
				ns[try] = math.cos(a)*e1 + math.sin(a)*e2
			}
			lefts, cuts: [6]f32
			#no_bounds_check for ct in ctrials {
				#unroll for try in 0..<6 {
					across := linalg.dot(ct.x, ns[try]) + ct.w
					if across > 0 do lefts[try] += ct.ar
					if abs(across) < half_cell do cuts[try] += ct.ar
				}
			}
			for try in 0..<6 {
				if abs(lefts[try]/p.cont - 0.5) < 0.25 && cuts[try] < best do best, toward_v = cuts[try], ns[try]
			}
			if best > 1e9 do continue
			ocean_wander := make([]f32, len(ocean_cells), context.temp_allocator)
			compute_wander(ocean_cells[:], ocean_wander, sd)
			#no_bounds_check {
			for k, m in cont_cells {
				across := linalg.dot(g.centre[k], toward_v) + cont_wander[m]
				side[cont_pos[m]] = across > 0
				if d := abs(across)*PLANET; d < STRETCH do g.thick[k] = 7 + (g.thick[k] - 7)*(0.45 + 0.55*d/STRETCH)
			}
			for k, m in ocean_cells {
				across := linalg.dot(g.centre[k], toward_v) + ocean_wander[m]
				side[ocean_pos[m]] = across > 0
			}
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
		for &v in g.volcanoes do if !v.gone && v.plate == pi && v.cell >= 0 && g.plate[v.cell] == uk do v.plate = uk
		p.split = t
		append(&g.events, Plate_Event{t = t, what = row.name, a = p.serial, b = g.plates[k].serial, at = mid})
		g.splits += 1
		if !g.patch && (g.measure_dirty_mask[0] | g.measure_dirty_mask[1]) == 0 {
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
		crew.dyn[id].best_score = best
		crew.dyn[id].best_cell = best_c
	})
	best: f32 = -1e9
	for id in 0..<DYN_PARTS {
		if crew.dyn[id].best_cell >= 0 && crew.dyn[id].best_score > best {
			best = crew.dyn[id].best_score
			g.window = g.centre[crew.dyn[id].best_cell]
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
	capturing := false
	for globe.t < -0.01 {
		if regional_wanted && abs(globe.t + REGION_SPAN) < 0.01 {
			capturing = true
			planet_snap_push(true)
		}
		if globe.t > -DT - 0.01 {
			globe.before = make([]f32, GLOBE_CELLS)
			for c in 0..<GLOBE_CELLS do globe.before[c] = globe.h[c] - globe.sea
		}
		globe_step()
		if capturing {
			idx := len(planet_snaps) - 1
			planet_snaps[idx].changes = slice.clone(changes[:])
			planet_snaps[idx].back_mat = planet.back_mat
			if globe.t < -0.01 do planet_snap_push(false)
		}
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
regional_wanted: bool             // record compact planet snapshots over the last REGION_SPAN Myr
Planet_Snap :: struct {
	t, sea:    f32,
	plates:    [MAX_PLATES]Plate,
	plate:     []u8,
	cont:      []bool,
	thick:     []f32,
	born:      []f32,
	q_id:      []u16,
	q_table:   []quaternion128,
	// Only populated for snapshot 0 (regional_init):
	polarity:  [MAX_PLATES][MAX_PLATES]i8,
	apart:     [MAX_PLATES][MAX_PLATES]f32,
	bound:     []u8,
	volcanoes: []Volcano,   // full volcano list at snap 0; live non-arc volcanoes for snaps 1..N-1
	hotspots:  []Hotspot,
	// Step outputs recorded right after step s finishes:
	changes:   []Change,
	back_mat:  [MAX_PLATES]matrix[3, 3]f32,
}
Planet_View :: struct {
	plate:    []u8,
	cont:     []bool,
	thick:    []f32,
	born:     []f32,
	q_id:     []u16,
	q_table:  []quaternion128,
	band_map: []i32,   // nil for live planet; maps global cell -> compact [0°, 64°] band index for snapshots
}
planet_snaps: [dynamic]Planet_Snap
snap_band_cells: []i32
snap_band_map: []i32
snap_slab_plate: []u8
snap_slab_cont: []bool
snap_slab_thick: []f32
snap_slab_born: []f32
snap_slab_qid: []u16
@(private="file") snap_copy_dst: ^Planet_Snap
planet_view: Planet_View
inflow: [MAX_PLATES]struct { q: quaternion128, back: matrix[3, 3]f32 }   // each of the planet's plates' turning since its step began
past_src: [PAST][]i32             // a regional history's last steps, newest first: where each cell's crust came from,
past_rose: [PAST][]f32            // and m a Myr it rose

@(private="file")
snap_view :: #force_inline proc(s: ^Planet_Snap) -> Planet_View {
	return {plate = s.plate, cont = s.cont, thick = s.thick, born = s.born, q_id = s.q_id, q_table = s.q_table, band_map = snap_band_map}
}

@(private="file")
live_planet_view :: #force_inline proc() -> Planet_View {
	return {plate = planet.plate, cont = planet.cont, thick = planet.thick, born = planet.born, q_id = planet.q_id, q_table = planet.q_table[:]}
}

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
	pv := planet_view
	c := cube_cell(at)
	cells: [9]i32
	cells[0] = i32(c)
	nbr := planet.nbr[c]
	for i in 0..<8 do cells[i + 1] = nbr[i]
	mcells: [9]i32
	if bm := pv.band_map; bm != nil {
		for i in 0..<9 do mcells[i] = bm[cells[i]]
	} else {
		mcells = cells
	}
	// Check whether plate p is present in cells[0..8] BEFORE computing any math.exp or 9x9 loops!
	plates: [9]u8
	p0 := pv.plate[mcells[0]]
	plates[0] = p0
	has_p := p < 0 || int(p0) == p
	all_same := true
	for i in 1..<9 {
		pl := pv.plate[mcells[i]]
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
	for mk, i in mcells {
		if plates[i] != plate { kinds[i] = 255; continue }
		kd: u8 = 0 if pv.cont[mk] else 1 if pv.thick[mk] > BUOYANT else 2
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
	mk := mcells[most]
	cr = Crust{q = pv.q_table[pv.q_id[mk]], thick = pv.thick[mk], born = pv.born[mk], plate = plate, cont = pv.cont[mk]}
	win_kind := kinds[most]
	thick, born, total: f32
	for k, n in mcells do if kinds[n] == win_kind {
		thick, born, total = thick + w[n]*pv.thick[k], born + w[n]*pv.born[k], total + w[n]
	}
	cr.thick, cr.born = thick/total, born/total
	return cr, true
}

// The plate the planet's crust at a point rides, by the same vote.
planet_plate :: proc(at: [3]f32) -> u8 {
	pv := planet_view
	c := cube_cell(at)
	nbr := planet.nbr[c]
	if bm := pv.band_map; bm != nil {
		p0 := pv.plate[bm[c]]
		if pv.plate[bm[nbr[0]]] == p0 && pv.plate[bm[nbr[1]]] == p0 && pv.plate[bm[nbr[2]]] == p0 && pv.plate[bm[nbr[3]]] == p0 &&
		   pv.plate[bm[nbr[4]]] == p0 && pv.plate[bm[nbr[5]]] == p0 && pv.plate[bm[nbr[6]]] == p0 && pv.plate[bm[nbr[7]]] == p0 {
			return p0
		}
	} else {
		p0 := pv.plate[c]
		if pv.plate[nbr[0]] == p0 && pv.plate[nbr[1]] == p0 && pv.plate[nbr[2]] == p0 && pv.plate[nbr[3]] == p0 &&
		   pv.plate[nbr[4]] == p0 && pv.plate[nbr[5]] == p0 && pv.plate[nbr[6]] == p0 && pv.plate[nbr[7]] == p0 {
			return p0
		}
	}
	cr, _ := planet_crust(at)
	return cr.plate
}

// Record a compact [0°, 64°] latitude-band snapshot in parallel into pre-allocated slabs
// (window_choose strictly chooses lat in [20°, 40°], so [0°, 64°] gives > 900 km safety margin!).
planet_snap_push :: proc(full: bool) {
	n_expected := int(math.round(REGION_SPAN/DT))
	if full {
		snap_band_map = make([]i32, GLOBE_CELLS)
		band := make([dynamic]i32, 0, GLOBE_CELLS/2)
		#no_bounds_check {
		cz := raw_data(planet.cz)
		bm := raw_data(snap_band_map)
		for c in 0..<GLOBE_CELLS {
			if z := cz[c]; z >= 0.12 && z <= 0.80 {
				bm[c] = i32(len(band))
				append(&band, i32(c))
			} else {
				bm[c] = -1
			}
		}
		}
		snap_band_cells = band[:]
		nb := len(snap_band_cells)
		total := n_expected*nb
		snap_slab_plate = make([]u8, total)
		snap_slab_cont  = make([]bool, total)
		snap_slab_thick = make([]f32, total)
		snap_slab_born  = make([]f32, total)
		snap_slab_qid   = make([]u16, total)
		reserve(&planet_snaps, n_expected)
	}
	slot := len(planet_snaps)
	nb := len(snap_band_cells)
	off := slot*nb
	s := Planet_Snap{
		t       = planet.t,
		sea     = planet.sea,
		plates  = planet.plates,
		plate   = snap_slab_plate[off:off + nb],
		cont    = snap_slab_cont[off:off + nb],
		thick   = snap_slab_thick[off:off + nb],
		born    = snap_slab_born[off:off + nb],
		q_id    = snap_slab_qid[off:off + nb],
		q_table = slice.clone(planet.q_table[:]),
	}
	if full {
		s.polarity = planet.polarity
		s.apart = planet.apart
		s.bound = make([]u8, nb)
		s.volcanoes = slice.clone(planet.volcanoes[:])
		s.hotspots = slice.clone(planet.hotspots[:])
	} else {
		n_hot := 0
		for v in planet.volcanoes do if !v.gone && !v.arc do n_hot += 1
		if n_hot > 0 {
			s.volcanoes = make([]Volcano, n_hot)
			k := 0
			for v in planet.volcanoes do if !v.gone && !v.arc { s.volcanoes[k] = v; k += 1 }
		}
	}
	append(&planet_snaps, s)
	snap_copy_dst = &planet_snaps[slot]
	crew_run_dyn(nb, proc(id, lo, hi: int) {
		#no_bounds_check {
		dst := snap_copy_dst
		bc := raw_data(snap_band_cells)
		sp, sc, st, sb, sq := raw_data(planet.plate), raw_data(planet.cont), raw_data(planet.thick), raw_data(planet.born), raw_data(planet.q_id)
		dp, dc, dt, db, dq := raw_data(dst.plate), raw_data(dst.cont), raw_data(dst.thick), raw_data(dst.born), raw_data(dst.q_id)
		if dst.bound != nil {
			sbd := raw_data(planet.bound)
			dbd := raw_data(dst.bound)
			for idx in lo..<hi {
				c := bc[idx]
				dp[idx] = sp[c]; dc[idx] = sc[c]; dt[idx] = st[c]; db[idx] = sb[c]; dq[idx] = sq[c]; dbd[idx] = sbd[c]
			}
		} else {
			for idx in lo..<hi {
				c := bc[idx]
				dp[idx] = sp[c]; dc[idx] = sc[c]; dt[idx] = st[c]; db[idx] = sb[c]; dq[idx] = sq[c]
			}
		}
		}
	})
}

planet_snaps_free :: proc() {
	for &s in planet_snaps {
		delete(s.q_table); delete(s.bound); delete(s.volcanoes); delete(s.hotspots); delete(s.changes)
	}
	delete(planet_snaps); planet_snaps = nil
	delete(snap_slab_plate); snap_slab_plate = nil
	delete(snap_slab_cont);  snap_slab_cont = nil
	delete(snap_slab_thick); snap_slab_thick = nil
	delete(snap_slab_born);  snap_slab_born = nil
	delete(snap_slab_qid);   snap_slab_qid = nil
	delete(snap_band_cells); snap_band_cells = nil
	delete(snap_band_map);   snap_band_map = nil
}

// The regional history's square at its start: the planet's crust there, its thickness blended over
// the four cells round each point as the known world's map reads it, the planet's plates, and its
// volcanoes and hotspots.
regional_init :: proc(s0: ^Planet_Snap) {
	N :: REGION_N*REGION_N
	NB :: REGION_BN*REGION_BN
	planet_view = snap_view(s0)
	r := &regional
	r^ = {patch = true, dt = REGION_DT, cell_km = REGION_KM, n_cells = N, t = s0.t, sea = s0.sea, window = planet.window, east = planet.east, north = planet.north, serials = 1_000_000, plates = s0.plates, polarity = s0.polarity, apart = s0.apart}
	r.centre, r.area, r.nbr, r.block, r.setback = make([][3]f32, N), make([]f32, N), make([][8]i32, N), make([]i32, N), make([]f32, N)
	r.cx, r.cy, r.cz = make([]f32, N), make([]f32, N), make([]f32, N)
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
	// Precompute planet cells near the window once instead of scanning 393,216 cells every step.
	near := math.cos((REGION_SIDE*0.71 + TOP_SPEED*DT)/PLANET)
	for c in 0..<GLOBE_CELLS do if linalg.dot(planet.centre[c], r.window) > near do append(&r.window_cells, i32(c))
	// Seed pair_active from inherited polarity.
	for i in 0..<MAX_PLATES do for j in i + 1..<MAX_PLATES do if r.polarity[i][j] != 0 {
		r.pair_active[i >> 6] |= u64(1) << u64(i & 63)
		r.pair_active[j >> 6] |= u64(1) << u64(j & 63)
	}
	// Parallel cell initialization (4-wide SIMD noise3_4 for setback).
	globe = r
	reg_init_bound = s0.bound
	crew_run_dyn(N, proc(id, lo, hi: int) {
		#no_bounds_check {
		r := &regional
		pbound := raw_data(reg_init_bound)
		bm := raw_data(snap_band_map)
		ws77 := world_seed + 77
		steps := [8][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}}
		c := lo
		for c + 4 <= hi {
			#unroll for m in 0..<4 {
				cm := c + m
				i, j := cm%REGION_N, cm/REGION_N
				p := linalg.normalize(r.window + (((f32(i) + 0.5)*REGION_KM - REGION_SIDE/2)*r.east - ((f32(j) + 0.5)*REGION_KM - REGION_SIDE/2)*r.north)/PLANET)
				ar := REGION_KM*REGION_KM*math.pow(linalg.dot(p, r.window), 3)
				r.centre[cm], r.area[cm] = p, ar
				r.cx[cm], r.cy[cm], r.cz[cm] = p.x, p.y, p.z
				r.cell_xyza[cm] = {p.x, p.y, p.z, ar}
				r.block[cm] = i32((j/REGION_B)*REGION_BN + (i/REGION_B))
				for s, k in steps do r.nbr[cm][k] = i32(clamp(j + s.y, 0, REGION_N - 1)*REGION_N + clamp(i + s.x, 0, REGION_N - 1))
			}
			ns := simd.to_array(noise3_4(uload_f4(&r.cx[c]), uload_f4(&r.cy[c]), uload_f4(&r.cz[c]), 1200, 2, ws77))
			#unroll for m in 0..<4 {
				cm := c + m
				p := r.centre[cm]
				r.setback[cm] = math.lerp(ARC_FRONT[0], ARC_FRONT[1], clamp(0.5 + 0.8*ns[m], 0, 1))
				cr, _ := planet_crust(p)
				r.plate[cm], r.cont[cm], r.thick[cm], r.born[cm], r.q[cm] = cr.plate, cr.cont, cr.thick, cr.born, cr.q
				k := cube_cell(p)
				r.bound[cm] = pbound[bm[k]]
				near_t := pbound[bm[k]] == 1
				for n in planet.nbr[k] do near_t ||= pbound[bm[n]] == 1
				if near_t do r.went[cm] = 1000
				r.h[cm] = float_height(cr, r.t)
				r.before[cm] = r.h[cm] - r.sea
			}
			c += 4
		}
		for ; c < hi; c += 1 {
			i, j := c%REGION_N, c/REGION_N
			p := linalg.normalize(r.window + (((f32(i) + 0.5)*REGION_KM - REGION_SIDE/2)*r.east - ((f32(j) + 0.5)*REGION_KM - REGION_SIDE/2)*r.north)/PLANET)
			ar := REGION_KM*REGION_KM*math.pow(linalg.dot(p, r.window), 3)
			r.centre[c], r.area[c] = p, ar
			r.cx[c], r.cy[c], r.cz[c] = p.x, p.y, p.z
			r.cell_xyza[c] = {p.x, p.y, p.z, ar}
			r.block[c] = i32((j/REGION_B)*REGION_BN + (i/REGION_B))
			for s, k in steps do r.nbr[c][k] = i32(clamp(j + s.y, 0, REGION_N - 1)*REGION_N + clamp(i + s.x, 0, REGION_N - 1))
			r.setback[c] = math.lerp(ARC_FRONT[0], ARC_FRONT[1], clamp(0.5 + 0.8*noise3(p, 1200, 2, ws77), 0, 1))
			cr, _ := planet_crust(p)
			r.plate[c], r.cont[c], r.thick[c], r.born[c], r.q[c] = cr.plate, cr.cont, cr.thick, cr.born, cr.q
			k := cube_cell(p)
			r.bound[c] = pbound[bm[k]]
			near_t := pbound[bm[k]] == 1
			for n in planet.nbr[k] do near_t ||= pbound[bm[n]] == 1
			if near_t do r.went[c] = 1000
			r.h[c] = float_height(cr, r.t)
			r.before[c] = r.h[c] - r.sea
		}
		}
	})
	remap := make([]int, len(s0.volcanoes), context.temp_allocator)
	for v, i in s0.volcanoes {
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
	r.hotspots = slice.clone_to_dynamic(s0.hotspots)
	for &h in r.hotspots do h.last = remap[h.last] if h.last >= 0 else -1
	globe_measure()
	globe = &planet
}

@(private="file") reg_init_bound: []u8

// Before a step of the planet: the regional history's plates that are the planet's turn as they do,
// and every plate whose crust lies near enough the square to reach it in the step may.
regional_before :: proc(cur: ^Planet_Snap) {
	r := &regional
	for i in 0..<MICRO {
		p, q := cur.plates[i], &r.plates[i]
		q.alive, q.serial, q.born, q.parent, q.spin = p.alive, p.serial, p.born, p.parent, p.spin
	}
	r.reach = {}
	for c in r.window_cells {
		pl := cur.plate[snap_band_map[c]]
		r.reach[pl >> 6] |= u64(1) << (pl & 63)
	}
	for pl in r.plate do r.reach[pl >> 6] |= u64(1) << (pl & 63)
}

// Before each of its steps: its own plates move off the ones they split from, slowing to a stop,
// and each plate of the planet's has turned so far since the planet's step began.
regional_spins :: proc(cur: ^Planet_Snap, sub: int) {
	r := &regional
	for k in 0..<MAX_PLATES - MICRO {   // the oldest first, so a plate's parent has turned before it
		p := &r.plates[MAX_PLATES - 1 - k]
		if !p.alive do continue
		p.spin = r.plates[p.from].spin + p.push*clamp((p.until - r.t)/(p.until - p.split), 0, 1)
		r.reach[1] |= 1 << u64(MAX_PLATES - 1 - k - 64)
	}
	for p, i in cur.plates[:MICRO] do if p.alive {
		q := turning(p.spin, f32(sub + 1)*REGION_DT)
		inflow[i] = {q, linalg.transpose(linalg.matrix3_from_quaternion_f32(q))}
	}
	r.sea = cur.sea
}

// After a step of the planet: what joined or split there joins or splits in the square, and the
// volcanoes of the planet's hotspots its plates carried into the square come with them.
regional_after :: proc(step_changes: []Change, step_back: ^[MAX_PLATES]matrix[3, 3]f32, nxt_plates: []Plate, nxt_volcanoes: []Volcano) {
	r := &regional
	for ch in step_changes {
		if ch.joined {
			ca, cb := u8(ch.a), u8(ch.b)
			for &pl in r.plate do if pl == ca do pl = cb
			for &v in r.volcanoes do if v.plate == ca do v.plate = cb
			for &p in r.plates[MICRO:] do if p.alive && p.from == ch.a do p.from = ch.b
		} else {
			ca, cb := u8(ch.a), u8(ch.b)
			for &pl, c in r.plate do if pl == ca && planet_plate(r.centre[c]) == cb do pl = cb
			for &v in r.volcanoes do if !v.gone && v.plate == ca && planet_plate(v.at) == cb do v.plate = cb
			r.plates[ch.b].serial = nxt_plates[ch.b].serial
		}
	}
	// A plate the planet lost without a join, its last cells gone under another, may linger in the
	// square's finer cells: they take the planet's plate under them, by planet_crust's vote.
	stale: [MICRO]bool
	for p, i in nxt_plates do stale[i] = !p.alive || p.serial != r.plates[i].serial
	for &pl, c in r.plate do if int(pl) < MICRO && stale[pl] do pl = planet_plate(r.centre[c])
	for &v in r.volcanoes do if !v.gone && int(v.plate) < MICRO && stale[v.plate] do v.plate = planet_plate(v.at)
	for &p in r.plates[MICRO:] do if p.alive && stale[p.from] do p.from = int(planet_plate(linalg.normalize(p.centre)))
	globe = r
	for v in nxt_volcanoes do if !v.gone && !v.arc {
		if rc := patch_cell(v.at); rc >= 0 && patch_cell(step_back[v.plate]*v.at) < 0 {
			nv := v
			nv.cell = i32(rc)
			append(&r.volcanoes, nv)
		}
	}
	globe = &planet
}

// The regional history: driven directly from the compact planet snapshots recorded over the last
// REGION_SPAN Myr (zero replayed planet steps!), DT/REGION_DT regional steps per planet step.
regional_history :: proc() -> f64 {
	started := time.now()
	regional_init(&planet_snaps[0])
	n_steps := len(planet_snaps)
	for step in 0..<n_steps {
		cur := &planet_snaps[step]
		planet_view = snap_view(cur)
		regional_before(cur)
		for sub in 0..<int(math.round(DT/REGION_DT)) {
			regional_spins(cur, sub)
			globe = &regional
			globe_step()
			if n := int(math.round(-regional.t/REGION_DT)); n < PAST do past_src[n], past_rose[n] = slice.clone(regional.src), slice.clone(regional.rose)
			globe = &planet
			free_all(context.temp_allocator)
		}
		if step + 1 < n_steps {
			nxt := &planet_snaps[step + 1]
			planet_view = snap_view(nxt)
			regional_after(cur.changes, &cur.back_mat, nxt.plates[:MICRO], nxt.volcanoes)
		} else {
			planet_view = live_planet_view()
			regional_after(cur.changes, &cur.back_mat, planet.plates[:MICRO], planet.volcanoes[:])
		}
		free_all(context.temp_allocator)
	}
	planet_snaps_free()
	planet_view = live_planet_view()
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
