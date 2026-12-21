package main

import "base:builtin"
import "base:intrinsics"
import "core:hash"
import "core:math"
import "core:os"
import "core:simd"
import "core:slice"
import "core:sync"
import "core:thread"
import sdl "vendor:sdl3"

// Each loaded chunk has a static tile. Wet chunks also carry depth, momentum,
// foam and turbidity in two banks. The renderer reads one while workers step
// the other in 1/60 s ticks. Each worker gathers a one-cell halo and evaluates
// the same four faces in the same order, independent of the thread count.
// Underground water uses sparse spans in the same banks.

WATER_N              :: 1024                // columns across the toroidal window
WATER_SPAN           :: WATER_N / CHUNK     // 32 chunks across the window (1024 slots)
WATER_SLOTS          :: WATER_SPAN * WATER_SPAN
WATER_CELLS          :: CHUNK * CHUNK       // 1024 cells per chunk tile
DT_SUB               :: 1.0 / 60.0          // fixed simulation substep (seconds of world time)
WATER_MAX_CATCHUP    :: 6.0 * DT_SUB        // 6 substeps/frame max so 4x pace never drifts at 60 Hz
WATER_GRAVITY        :: f32(9.81)
WATER_H_EFF_MAX      :: f32(2.5)            // celerity cap depth (c <= 4.952 m/s, CFL <= 0.0193 s everywhere)
WATER_U_MAX          :: f32(8.0)            // horizontal velocity cap (m/s)
WATER_H_DRY          :: f32(1e-4)           // dry cell threshold (m)
MANNING_N            :: f32(0.045)          // semi-implicit Manning bed roughness
VORT_EPS             :: f32(0.15)           // mild vorticity confinement coefficient
DRY_UP               :: f32(0.004)          // isolated puddle sink rate (m/s)
SHOWN                :: f32(0.015)          // minimum visible depth (m)
FALL_DROP_MIN        :: f32(1.5)            // drops > 1.5 m trigger ballistic lip-to-pool transfer
PREISSMANN_ALPHA     :: f32(0.05)           // Preissmann virtual slot fraction for pressurized tunnels
PREISSMANN_SUBSTEPS  :: 3                   // M_p = 3 -> dt_p = 1/180 s, Cr = 0.626 < 1.0
PREISSMANN_H_EFF_MAX :: f32(2.5)
PREISSMANN_U_MAX     :: f32(6.0)
DARCY_K_PERM         :: f32(0.006)          // Darcy seepage rate (m/s per m head) on exposed .Passes rock
MAX_FLOATING         :: 500                 // max Lagrangian floating debris / supply items
MAX_IMPULSES         :: 256                 // wake / splash / fall impulse stamps per frame
TILE_PAD             :: 16                  // 64-byte inter-array padding to prevent 4 KiB L1D set aliasing
WALL                 :: f32(1e6)

// Optical water palette types matching `src/water_textures.odin` and `docs/foundations/water.md` §4.
Water_Type :: enum u8 {
	Ocean   = 0,   // Open ocean
	River   = 1,   // Clear river / coast
	Karst   = 2,   // Karst / groundwater blue pool
	Peat    = 3,   // Peat / bog / reed marsh
	Silty   = 4,   // Silty / flood river
	Glacial = 5,   // Glacial / cold melt
}

// Per-cell bit flags (exact layout for GPU `R8_UINT` `water_flags` texture).
WF_WET        :: u8(1 << 0)   // depth > SHOWN
WF_SEA        :: u8(1 << 1)   // sea column
WF_STILL      :: u8(1 << 2)   // lake / pond (finite volume)
WF_ROOF       :: u8(1 << 3)   // under rock roof
WF_TYPE_SHIFT :: u8(4)        // bits 4..6 = Water_Type (0..5)
WF_TYPE_MASK  :: u8(0x70)
WF_SPRING     :: u8(1 << 7)   // interior spring source column

// One piece of water surface: four corners, and at each corner flow, depth, and churn/roof/fall encoding.
Water_Quad :: struct {
	p:    [4][3]f32,   // x and z from the chunk's corner (or packed origin), y in the world
	more: [4][4]f32,   // flow x and z in metres a second, depth, and 0..1 churn (+2*quarters roof, or <0 falls)
}
#assert(size_of(Water_Quad) == 112)

// ---- Tier 2 Multi-Layer Underground Spans ---------------------------------------------------

SPAN_PRESSURIZED :: u8(1 << 0)
SPAN_SEEPING     :: u8(1 << 1)   // exposed .Passes rock face below local water table

Extra_Span :: struct {
	lx, lz:     u8,      // local column inside chunk (0..31)
	flags:      u8,
	water_type: u8,      // Water_Type
	y_floor:    f32,     // cavern/tunnel floor elevation (m)
	y_ceil:     f32,     // ceiling elevation (m); cavity height H_cav = y_ceil - y_floor
	h:          f32,     // water depth (m); h > H_cav => pressurized Preissmann slot
	qx, qz:     f32,     // discharge (m²/s)
	seep_head:  f32,     // max(0, y_water_table - y_face) for .Passes seepage
	foam:       f16,
	turb:       f16,
}

// ---- Coupled Waterfall Parcels & Live Discharge Tracking ------------------------------------

Fall_Parcel :: struct {
	arrive_tick:  u64,
	land_x:       i32,
	land_z:       i32,
	lip_x:        i32,
	lip_z:        i32,
	volume:       f32,
	dir_x, dir_z: f32,
	impact_speed: f32,
}

Fall_Tracker :: struct {
	lip_cx, lip_cz: i32,
	lip_x, lip_z:   i32,
	smoothed_q:     f32,   // m³/s smoothed live discharge passing this lip cell
	last_tick:      u64,
}

// ---- Floating Debris / Supplies & GPU Ripple Impulses ---------------------------------------

Floating_Item :: struct {
	active:  bool,
	kind:    u16,
	pos:     [3]f64,   // world position
	vel:     [3]f32,   // m/s
	yaw:     f32,
	ang_vel: f32,
	radius:  f32,
	draft:   f32,
}

Water_Impulse_Kind :: enum u8 {
	Wake_Dipole,
	Splash,
	Waterfall_Impact,
	Swash_Break,
}

Water_Impulse :: struct {
	pos:      [2]f32,   // world x, z
	dir:      [2]f32,   // unit travel / impact direction
	radius:   f32,      // footprint radius (m)
	strength: f32,      // wave height impulse amplitude
	kind:     Water_Impulse_Kind,
}

// ---- f64-Wrapped Shader Clock Phases (zero long-session f32 drift) --------------------------

WATER_FFT_PERIOD  :: 256.0
WATER_FLOW_PERIOD :: 1.8
WATER_FALL_PERIOD :: 64.0
GERSTNER_OMEGA    :: [8]f64{1.15, 1.48, 1.87, 2.31, 2.84, 3.45, 4.18, 5.05}

Water_Clock_Phases :: struct {
	fft_t:    f32,       // clock mod 256 s (<= 30 us ULP forever)
	flow_t:   f32,       // clock mod 1.8 s (dual-phase flow)
	fall_t:   f32,       // clock mod 64 s (waterfall strands)
	gerstner: [8]f32,    // (omega_i * clock) mod 2pi (< 1e-6 rad error forever)
}

water_clock_phases :: proc(clock_seconds: f64) -> (p: Water_Clock_Phases) {
	wrap :: #force_inline proc(x, period: f64) -> f32 {
		r := math.mod(x, period)
		if r < 0 do r += period
		return f32(r)
	}
	p.fft_t = wrap(clock_seconds, WATER_FFT_PERIOD)
	p.flow_t = wrap(clock_seconds, WATER_FLOW_PERIOD)
	p.fall_t = wrap(clock_seconds, WATER_FALL_PERIOD)
	omegas := GERSTNER_OMEGA
	for i in 0..<8 do p.gerstner[i] = wrap(clock_seconds*omegas[i], math.TAU)
	return
}

// ---- GPU Export Descriptors (Stage 2 `render-author`) ---------------------------------------

Water_Tile_Upload :: struct {
	slot:             i32,
	cx, cz:           i32,
	tx, tz:           u32,                   // toroidal texture origin: ((cx & 31)*32, (cz & 31)*32)
	floor_dirty:      bool,                  // upload R32_FLOAT `floor_data`
	dyn_dirty:        bool,                  // upload RGBA16F `dyn_data` + R8_UINT `flags_data`
	wet_mask_changed: bool,                  // true only when a cell crossed SHOWN wet/dry threshold or newly loaded
	calm:             bool,
	wet:              bool,
	wet_blocks:       u16,                   // 4x4 bitmask of 8x8 sub-blocks containing any cell with h > SHOWN
	min_floor:        f32,                   // minimum floor elevation among wet cells (for O(1) water_cap culling)
	max_top:          f32,                   // maximum surface elevation among wet cells (for O(1) water_cap culling)
	floor_data:       ^[WATER_CELLS]f32,     // exact world elevation (R32_FLOAT)
	dyn_data:         ^[WATER_CELLS][4]f16,  // (depth, vx, vz, packed_foam_turb) (RGBA16F)
	flags_data:       ^[WATER_CELLS]u8,      // bit0=wet, bit1=sea, bit2=still, bit3=roof, bits4..6=type
}

Water_Sub_Upload :: struct {
	slot:      i32,
	cx, cz:    i32,
	tx, tz:    u32,
	has_wet:   bool,
	sub_floor: [WATER_CELLS]f32,        // R32_FLOAT underground span floor near cut_level
	sub_depth: [WATER_CELLS]f16,        // R16_FLOAT underground span depth
}

// Fast branchless 4-wide SIMD IEEE-754 f32 -> f16 conversion (eliminates scalar __truncsfhf2
// compiler-rt calls on default non-F16C x86-64 builds; exact round-to-nearest-even for all normal
// values, flushes |v| < 2^-14 = 6.1e-5 to signed zero).
@(private="file")
f32x4_to_f16x4 :: #force_inline proc "contextless" (v: #simd[4]f32) -> [4]f16 {
	bits := transmute(#simd[4]u32)v
	sign := simd.shr(bits, #simd[4]u32{16, 16, 16, 16}) & #simd[4]u32{0x8000, 0x8000, 0x8000, 0x8000}
	abs_b := bits & #simd[4]u32{0x7FFF_FFFF, 0x7FFF_FFFF, 0x7FFF_FFFF, 0x7FFF_FFFF}
	is_norm := simd.lanes_ge(abs_b, #simd[4]u32{0x3880_0000, 0x3880_0000, 0x3880_0000, 0x3880_0000})
	exp := simd.shl(simd.shr(abs_b, #simd[4]u32{23, 23, 23, 23}) - #simd[4]u32{112, 112, 112, 112}, #simd[4]u32{10, 10, 10, 10})
	mant := abs_b & #simd[4]u32{0x007F_FFFF, 0x007F_FFFF, 0x007F_FFFF, 0x007F_FFFF}
	rnd := #simd[4]u32{0x0FFF, 0x0FFF, 0x0FFF, 0x0FFF} + (simd.shr(mant, #simd[4]u32{13, 13, 13, 13}) & #simd[4]u32{1, 1, 1, 1})
	norm_h := exp + simd.shr(mant + rnd, #simd[4]u32{13, 13, 13, 13})
	res := sign | simd.select(is_norm, norm_h, #simd[4]u32{0, 0, 0, 0})
	arr := simd.to_array(res)
	out := [4]u16{u16(arr[0]), u16(arr[1]), u16(arr[2]), u16(arr[3])}
	return transmute([4]f16)out
}

@(private="file")
f32_to_f16_fast :: #force_inline proc "contextless" (v: f32) -> f16 {
	bits := transmute(u32)v
	sign := u16((bits >> 16) & 0x8000)
	abs_b := bits & 0x7FFF_FFFF
	if abs_b < 0x3880_0000 do return transmute(f16)sign
	if abs_b >= 0x4780_0000 do return transmute(f16)(sign | 0x7C00)
	exp := ((abs_b >> 23) - 112) << 10
	mant := abs_b & 0x007F_FFFF
	rnd := u32(0x0FFF) + ((mant >> 13) & 1)
	return transmute(f16)(sign | u16(exp + ((mant + rnd) >> 13)))
}

// SIMD-pack a 32x32 water tile into GPU upload format (`dyn` RGBA16F + `flags` R8U).
// Runs in parallel on water/world worker threads while tile data is hot in L1 cache.
@(private="file")
water_pack_tile_gpu_simd :: proc "contextless" (st: ^Water_Static_Tile, dt: ^Water_Dyn_Tile, out: ^Water_Gpu_Scratch) #no_bounds_check {
	if dt == nil {
		out.dyn = {}
		out.flags = st.flags
		out.wet_blocks = 0
		out.min_floor = 1e9
		out.max_top = -1e9
		out.valid = true
		return
	}
	HDRY  :: #simd[4]f32{WATER_H_DRY, WATER_H_DRY, WATER_H_DRY, WATER_H_DRY}
	HMIN  :: #simd[4]f32{0.05, 0.05, 0.05, 0.05}
	UMAX  :: #simd[4]f32{WATER_U_MAX, WATER_U_MAX, WATER_U_MAX, WATER_U_MAX}
	UMIN  :: #simd[4]f32{-WATER_U_MAX, -WATER_U_MAX, -WATER_U_MAX, -WATER_U_MAX}
	ZERO  :: #simd[4]f32{0, 0, 0, 0}
	ONE   :: #simd[4]f32{1, 1, 1, 1}
	FIFTEEN :: #simd[4]f32{15, 15, 15, 15}
	HALF  :: #simd[4]f32{0.5, 0.5, 0.5, 0.5}
	TWO   :: #simd[4]f32{2, 2, 2, 2}

	has_ft := dt.has_foam
	wblocks := u16(0)
	mn_fl := f32(1e9)
	mx_top := f32(-1e9)
	for k := 0; k < WATER_CELLS; k += 4 {
		h := intrinsics.unaligned_load((^#simd[4]f32)(&dt.h[k]))
		if simd.reduce_max(h) <= WATER_H_DRY {
			out.dyn[k + 0] = {}
			out.dyn[k + 1] = {}
			out.dyn[k + 2] = {}
			out.dyn[k + 3] = {}
			out.flags[k + 0] = st.flags[k + 0] & ~WF_WET
			out.flags[k + 1] = st.flags[k + 1] & ~WF_WET
			out.flags[k + 2] = st.flags[k + 2] & ~WF_WET
			out.flags[k + 3] = st.flags[k + 3] & ~WF_WET
			continue
		}
		wet := simd.lanes_gt(h, HDRY)
		inv := ONE / simd.max(h, HMIN)
		qx := intrinsics.unaligned_load((^#simd[4]f32)(&dt.qx[k]))
		qz := intrinsics.unaligned_load((^#simd[4]f32)(&dt.qz[k]))
		vx := simd.select(wet, simd.clamp(qx * inv, UMIN, UMAX), ZERO)
		vz := simd.select(wet, simd.clamp(qz * inv, UMIN, UMAX), ZERO)
		dh := simd.select(wet, h, ZERO)

		pk := ZERO
		if has_ft {
			fm := simd.clamp(intrinsics.unaligned_load((^#simd[4]f32)(&dt.foam[k])), ZERO, ONE)
			tb := simd.clamp(intrinsics.unaligned_load((^#simd[4]f32)(&dt.turb[k])), ZERO, ONE)
			tq := simd.floor(tb * FIFTEEN + HALF)
			pk = simd.select(wet, tq * TWO + fm, ZERO)
		}

		d_h16 := f32x4_to_f16x4(dh)
		vx_h16 := f32x4_to_f16x4(vx)
		vz_h16 := f32x4_to_f16x4(vz)
		pk_h16 := f32x4_to_f16x4(pk)
		ha := simd.to_array(h)
		any_shown := false
		for lane in 0..<4 {
			idx := k + lane
			out.dyn[idx] = {d_h16[lane], vx_h16[lane], vz_h16[lane], pk_h16[lane]}
			f := st.flags[idx] & ~WF_WET
			if ha[lane] > SHOWN {
				f |= WF_WET
				any_shown = true
				fl_v := st.floor[idx]
				if fl_v < mn_fl do mn_fl = fl_v
				top_v := fl_v + ha[lane]
				if top_v > mx_top do mx_top = top_v
			}
			out.flags[idx] = f
		}
		if any_shown {
			bx := uint((k & 31) >> 3)
			bz := uint(k >> 8)
			wblocks |= u16(1) << (bz*4 + bx)
		}
	}
	out.wet_blocks = wblocks
	out.min_floor = mn_fl
	out.max_top = mx_top
	out.valid = true
}

// Pack foam [0..1] and turbidity [0..1] into one IEEE-754 f16:
//   turb_q = round(clamp(turb, 0, 1) * 15)  -> even integer 0, 2, ..., 30
//   packed = f16(turb_q * 2 + clamp(foam, 0, 1))
// When turb == 0, packed == foam directly at full 10-bit precision.
// Unpack in Metal/GLSL:
//   float turb = floor(packed * 0.5) / 15.0;
//   float foam = saturate(packed - floor(packed * 0.5) * 2.0);
water_pack_foam_turb :: #force_inline proc "contextless" (foam, turb: f32) -> f16 {
	f := clamp(foam, 0, 1)
	tq := math.round(clamp(turb, 0, 1)*15.0)
	return f32_to_f16_fast(tq*2.0 + f)
}

water_unpack_foam_turb :: #force_inline proc "contextless" (packed: f16) -> (foam, turb: f32) {
	v := max(f32(packed), 0)
	t_bucket := math.floor(v*0.5)
	turb = clamp(t_bucket/15.0, 0, 1)
	foam = clamp(v - t_bucket*2.0, 0, 1)
	return
}

// ---- Chunk-Tiled SoA Tiles & Double-Buffered Banks ------------------------------------------

Water_Drop_Mask :: struct {
	x, z, r2: f32,
}

Water_Static_Tile :: struct #align(32) {
	cx, cz:              i32,
	floor:               [WATER_CELLS]f32,
	_pad0:               [TILE_PAD]f32,
	hold:                [WATER_CELLS]f32,
	_pad1:               [TILE_PAD]f32,
	init_vx:             [WATER_CELLS]f32,
	init_vz:             [WATER_CELLS]f32,
	q_cap_f32:           [WATER_CELLS]f32,
	q_cap:               [WATER_CELLS]f16,
	flags:               [WATER_CELLS]u8,
	load_tick:           u64,
	floor_dirty:         bool,
	has_swash:           bool,
	all_deep_sea:        bool,
	has_spring_or_river: bool,
	has_steep_drop:      bool,
	n_near_drops:        u8,
	swash_rows:          [CHUNK]u32, // one bit per exposed shallow sea column
	standing_rows:       [CHUNK]u32, // one bit per column with WF_SEA or hold > floor
	near_drops:          [8]Water_Drop_Mask,
}

Water_Dyn_Tile :: struct #align(32) {
	h:          [WATER_CELLS]f32,
	_pad0:      [TILE_PAD]f32,
	qx:         [WATER_CELLS]f32,
	_pad1:      [TILE_PAD]f32,
	qz:         [WATER_CELLS]f32,
	_pad2:      [TILE_PAD]f32,
	foam:       [WATER_CELLS]f32,
	_pad3:      [TILE_PAD]f32,
	turb:       [WATER_CELLS]f32,
	has_foam:   bool,
	exact_rest: bool,
}

Water_Gpu_Scratch :: struct #align(32) {
	dyn:        [WATER_CELLS][4]f16,
	flags:      [WATER_CELLS]u8,
	wet_blocks: u16,
	min_floor:  f32,
	max_top:    f32,
	valid:      bool,
}

Water_Bank :: struct {
	tick:             u64,
	tiles:            [WATER_SLOTS]^Water_Dyn_Tile,
	gpu_tiles:        [WATER_SLOTS]^Water_Gpu_Scratch,
	extra_spans:      [WATER_SLOTS][dynamic]Extra_Span,
	extra_span_count: int,
	falls_queue:      [dynamic]Fall_Parcel,
	min_fall_tick:    u64,
	fall_trackers:    [dynamic]Fall_Tracker,
	impacts:          [dynamic]Water_Impulse,   // published with the completed batch
	floating:         [MAX_FLOATING]Floating_Item,
	floating_count:   int,
	packed_sheets:    [dynamic]Water_Quad,
	packed_sub_quads: [dynamic]Water_Quad,
	sheets_origin:    [2]i32,
	sheets_ver:       u64,
	sub_quads_ver:    u64,
	awake:            [WATER_SLOTS]bool,
	wet:              [WATER_SLOTS]bool,
	calm_flags:       [WATER_SLOTS]bool,
	wake_edges:       [WATER_SLOTS]u8,       // bit0=-x, bit1=+x, bit2=-z, bit3=+z
	slot_gpu_dirty:   [WATER_SLOTS]bool,     // true only when visual/flow state materially changed
	slot_wet_toggled: [WATER_SLOTS]bool,     // true only when a cell crossed SHOWN wet/dry threshold
	changed_slots:    [dynamic]i32,
}

// Canonical tick-boundary input event (sorted by (tick, cx, cz, cell_index, kind)).
Water_Input_Kind :: enum u8 {
	Refloor,
	Add_Span,
	Set_Depth,
}

Water_Input :: struct {
	tick:       u64,
	cx, cz:     i32,
	cell_index: i32,
	kind:       Water_Input_Kind,
	floor:      f32,
	ceil:       f32,
	depth:      f32,
	seep_head:  f32,
	water_type: u8,
	roofed:     bool,
}

// Per-worker stack-free 34x34 halo + face flux scratch (padded stride 40 for uniform 4-wide SIMD).
H_STRIDE :: 40
H_ROWS   :: 36
H_SIZE   :: H_STRIDE * H_ROWS

Water_Halo :: struct #align(32) {
	z, h, qx, qz, u, v, p: [H_SIZE]f32,
	foam, turb:            [H_SIZE]f32,
	// X-edges: 32 rows (lz = 0..31), 33 edges (ix = 0..32) padded to H_STRIDE
	fx_h, fx_qn, fx_qt:    [CHUNK * H_STRIDE]f32,
	sx_L, sx_R:            [CHUNK * H_STRIDE]f32,
	// Z-edges: 33 rows (iz = 0..32), 32 cols (lx = 0..31)
	fz_h, fz_qn, fz_qt:    [(CHUNK + 1) * CHUNK]f32,
	sz_L, sz_R:            [(CHUNK + 1) * CHUNK]f32,
}

Water_Job_Kind :: enum u8 {
	SWE,
	Geom,
}

Water_Work_Item :: struct {
	slot: i32,
	cx:   i32,
	cz:   i32,
}

Water_Worker_Arg :: struct {
	wt: ^Water,
	id: int,
}

// Heap-allocated simulation runtime (keeps `Water` small ~14 KiB on the stack for fast compilation & zero-init).
Water_Runtime :: struct {
	gpu_dirty:        [WATER_SLOTS]bool,
	gpu_dirty_slots:  [dynamic]i32,
	wet_mask_changed: [WATER_SLOTS]bool,
	unloaded_slots:   [dynamic]i32,
	unbuilt_slots:    [dynamic]i32,
	sync_dirty:       [2][WATER_SLOTS]bool,
	sync_dirty_list:  [2][dynamic]i32,
	geom_dirty:       [WATER_SLOTS]bool,
	geom_any_dirty:   bool,
	geom_nonempty:    [16]u64,
	geom_work:        [dynamic]i32,
	geom_sheets:      [WATER_SLOTS][dynamic]Water_Quad,
	geom_sub:         [WATER_SLOTS][dynamic]Water_Quad,
	sheets_ver_seq:   u64,
	sub_ver_seq:      u64,
	static_tiles:     [WATER_SLOTS]^Water_Static_Tile,
	loaded_slots:     [dynamic]i32,
	loaded_pos:       [WATER_SLOTS]i32,
	static_free:      [dynamic]^Water_Static_Tile,
	dyn_free:         [dynamic]^Water_Dyn_Tile,
	gpu_free:         [dynamic]^Water_Gpu_Scratch,
	banks:            [2]Water_Bank,
	read_idx:         int,
	scratch_tiles:    [WATER_SLOTS]^Water_Dyn_Tile,
	scratch_gpu:      [WATER_SLOTS]^Water_Gpu_Scratch,
	dry_dyn:          [WATER_CELLS][4]f16,
	gpu_scratch:      [dynamic]Water_Gpu_Scratch,

	// Wake / splash / fall impulse ring buffer (up to MAX_IMPULSES/frame for GPU 512^2 ripple PDE).
	impulse_head:  int,
	impulses:      [MAX_IMPULSES]Water_Impulse,
	impulse_count: int,

	// Async worker pool state (1-frame-pipelined stepping).
	pool_started:       bool,
	pool_quit:          bool,
	pool_mutex:         sync.Mutex,
	driver_wake:        sync.Cond,
	worker_wake:        sync.Cond,
	workers_done_cond:  sync.Cond,
	done_cond:          sync.Cond,
	threads:            [dynamic]^thread.Thread,
	worker_args:        [dynamic]Water_Worker_Arg,
	halos:              [dynamic]Water_Halo,
	async_busy:         bool,
	async_steps:        int,
	async_completed:    bool,

	// Per-tick parallel job descriptor shared across worker pool.
	job_gen:            u64,
	job_kind:           Water_Job_Kind,
	job_src:            ^Water_Bank,
	job_dst:            ^Water_Bank,
	job_work:           [dynamic]Water_Work_Item,
	job_n_work:         int,
	job_next:           int,
	job_active_workers: int,
	job_parcels:        [dynamic][dynamic]Fall_Parcel,
	job_impulses:       [dynamic][dynamic]Water_Impulse,
	job_changed:        [dynamic]bool,
	job_fast_rest:      [dynamic]bool,
	job_wet_out:        [dynamic]bool,
	job_calm_out:       [dynamic]bool,
	job_wake_out:       [dynamic]bool,
	job_wake_edges:     [dynamic]u8,
	job_gpu_dirty:      [dynamic]bool,
	job_wet_toggled:    [dynamic]bool,
}

Water :: struct {
	ver: int, // invalidate paused creature poses when the readable water changes
	// Legacy compatibility slices (kept nil = 0 B during runtime; allows existing unit tests
	// like forest_test.odin to construct synthetic `Water{depth=..., roof=...}` untouched).
	floor:      []f32,
	depth:      []f32,
	hold:       []f32,
	roof:       []bool,

	// Chunk tracking (kept compatible with render.odin, world.odin, main.odin, render_test.odin).
	chunks:     [WATER_SLOTS]^Chunk,
	awake:      [WATER_SLOTS]bool,
	wet:        [WATER_SLOTS]bool,
	wet_blocks: [WATER_SLOTS]u16,
	min_floor:  [WATER_SLOTS]f32,
	max_top:    [WATER_SLOTS]f32,
	stale:      [WATER_SLOTS]bool,
	refresh:    [WATER_SLOTS]bool,
	unbuilt:    [WATER_SLOTS]bool,
	detail:     [WATER_SLOTS]u8,
	behind:     f64,
	mask:       ^sdl.GPUTexture,
	mask_stale: bool,

	// Simulation parameters & toggles.
	initialized:           bool,
	num_threads:           int,      // configurable worker count (default up to 4)
	flood_pulse:           f32,      // seasonal flood multiplier (0..1)
	coastal_swash_enabled: bool,     // toggleable wave-forced nearshore SWE swash (owner-gated)
	swell_dir:             [2]f32,   // unit wave propagation direction
	swell_amp:             f32,      // coastal swell amplitude (m)
	swell_wavelength:      f32,      // coastal swell wavelength (m)
	swell_period:          f32,      // coastal swell period (s)

	// Canonical input queue (committed sorted at tick boundary).
	inputs: [dynamic]Water_Input,

	// Heap-allocated tiled simulation runtime (`water_init` / `water_destroy`).
	rt: ^Water_Runtime,
}

// ---- Indexing Helpers -----------------------------------------------------------------------

water_cell :: #force_inline proc "contextless" (x, z: i32) -> int {
	return int(x & (WATER_N - 1)) + int(z & (WATER_N - 1))*WATER_N
}

water_slot :: #force_inline proc "contextless" (cx, cz: i32) -> int {
	return int(cx & (WATER_SPAN - 1)) + int(cz & (WATER_SPAN - 1))*WATER_SPAN
}

water_local :: #force_inline proc "contextless" (lx, lz: i32) -> int {
	return int(lx) + int(lz)*CHUNK
}

@(private="file")
water_read_bank :: #force_inline proc(wt: ^Water) -> ^Water_Bank {
	return &wt.rt.banks[wt.rt.read_idx]
}

@(private="file")
water_write_bank :: #force_inline proc(wt: ^Water) -> ^Water_Bank {
	return &wt.rt.banks[1 - wt.rt.read_idx]
}

@(private="file")
alloc_static_tile :: proc(wt: ^Water) -> ^Water_Static_Tile {
	if n := len(wt.rt.static_free); n > 0 {
		t := wt.rt.static_free[n - 1]
		builtin.resize(&wt.rt.static_free, n - 1)
		t^ = {}
		return t
	}
	return new(Water_Static_Tile)
}

@(private="file")
free_static_tile :: proc(wt: ^Water, t: ^Water_Static_Tile) {
	if t != nil do append(&wt.rt.static_free, t)
}

@(private="file")
alloc_dyn_tile :: proc(wt: ^Water) -> ^Water_Dyn_Tile {
	if n := len(wt.rt.dyn_free); n > 0 {
		t := wt.rt.dyn_free[n - 1]
		builtin.resize(&wt.rt.dyn_free, n - 1)
		t^ = {}
		return t
	}
	return new(Water_Dyn_Tile)
}

@(private="file")
free_dyn_tile :: proc(wt: ^Water, t: ^Water_Dyn_Tile) {
	if t != nil do append(&wt.rt.dyn_free, t)
}

@(private="file")
alloc_gpu_tile :: proc(wt: ^Water) -> ^Water_Gpu_Scratch {
	if n := len(wt.rt.gpu_free); n > 0 {
		t := wt.rt.gpu_free[n - 1]
		builtin.resize(&wt.rt.gpu_free, n - 1)
		t.valid = false
		return t
	}
	return new(Water_Gpu_Scratch)
}

@(private="file")
free_gpu_tile :: proc(wt: ^Water, t: ^Water_Gpu_Scratch) {
	if t != nil {
		t.valid = false
		append(&wt.rt.gpu_free, t)
	}
}

@(private="file")
mark_gpu_dirty :: #force_inline proc(wt: ^Water, s: int) {
	if !wt.rt.gpu_dirty[s] {
		wt.rt.gpu_dirty[s] = true
		append(&wt.rt.gpu_dirty_slots, i32(s))
	}
}

@(private="file")
mark_sync_dirty :: #force_inline proc(wt: ^Water, bank_idx, s: int) {
	if !wt.rt.sync_dirty[bank_idx][s] {
		wt.rt.sync_dirty[bank_idx][s] = true
		append(&wt.rt.sync_dirty_list[bank_idx], i32(s))
	}
}

@(private="file")
add_loaded_slot :: #force_inline proc(wt: ^Water, s: int) {
	if wt.rt.loaded_pos[s] < 0 {
		wt.rt.loaded_pos[s] = i32(len(wt.rt.loaded_slots))
		append(&wt.rt.loaded_slots, i32(s))
	}
}

@(private="file")
remove_loaded_slot :: #force_inline proc(wt: ^Water, s: int) {
	pos := wt.rt.loaded_pos[s]
	if pos >= 0 {
		last_idx := len(wt.rt.loaded_slots) - 1
		if int(pos) != last_idx {
			moved := wt.rt.loaded_slots[last_idx]
			wt.rt.loaded_slots[pos] = moved
			wt.rt.loaded_pos[moved] = pos
		}
		builtin.resize(&wt.rt.loaded_slots, last_idx)
		wt.rt.loaded_pos[s] = -1
	}
}

@(private="file")
set_geom_nonempty :: #force_inline proc(wt: ^Water, s: int, nonempty: bool) {
	word := u32(s) >> 6
	bit := u64(1) << (u32(s) & 63)
	if nonempty do wt.rt.geom_nonempty[word] |= bit
	else do wt.rt.geom_nonempty[word] &~= bit
}

@(private="file")
ensure_dyn_tile :: proc(wt: ^Water, bank: ^Water_Bank, s: int) -> ^Water_Dyn_Tile {
	if bank.tiles[s] == nil do bank.tiles[s] = alloc_dyn_tile(wt)
	return bank.tiles[s]
}

// ---- Initialization & Teardown --------------------------------------------------------------

// Initialize `Water`. Pass `dev = nil` for headless / unit test initialization (zero GPU objects).
water_init :: proc(wt: ^Water, dev: ^sdl.GPUDevice) {
	if wt.rt == nil {
		wt.rt = new(Water_Runtime)
		for &p in wt.rt.loaded_pos do p = -1
	}
	wt.initialized = true
	if wt.num_threads <= 0 {
		wt.num_threads = clamp((os.get_processor_core_count() + 1)/3, 1, 4)
	}
	if wt.swell_dir == {} do wt.swell_dir = {0.7071, 0.7071}
	if wt.swell_amp == 0 do wt.swell_amp = 0.28
	if wt.swell_wavelength == 0 do wt.swell_wavelength = 24.0
	if wt.swell_period == 0 do wt.swell_period = 4.2
	if len(wt.rt.halos) == 0 {
		builtin.resize(&wt.rt.halos, max(wt.num_threads, 1) + 1)
	}
	wt.mask_stale = true

	if dev == nil do return

	wt.mask = sdl.CreateGPUTexture(dev, {
		type = .D2, format = .R8_UNORM, usage = {.SAMPLER},
		width = WATER_SPAN, height = WATER_SPAN, layer_count_or_depth = 1, num_levels = 1,
	})
}

water_destroy :: proc(wt: ^Water, dev: ^sdl.GPUDevice = nil) {
	if wt.mask != nil {
		sdl.ReleaseGPUTexture(dev, wt.mask)
		wt.mask = nil
	}
	if wt.rt == nil {
		delete(wt.inputs)
		return
	}
	water_join_async(wt)
	if wt.rt.pool_started {
		sync.lock(&wt.rt.pool_mutex)
		wt.rt.pool_quit = true
		sync.unlock(&wt.rt.pool_mutex)
		sync.cond_broadcast(&wt.rt.driver_wake)
		sync.cond_broadcast(&wt.rt.worker_wake)
		for t in wt.rt.threads do thread.join(t)
		delete(wt.rt.threads)
		delete(wt.rt.worker_args)
		wt.rt.pool_started = false
		wt.rt.pool_quit = false
	}
	for s in 0..<WATER_SLOTS {
		if wt.rt.static_tiles[s] != nil { free(wt.rt.static_tiles[s]); wt.rt.static_tiles[s] = nil }
		if wt.rt.scratch_tiles[s] != nil { free(wt.rt.scratch_tiles[s]); wt.rt.scratch_tiles[s] = nil }
		if wt.rt.scratch_gpu[s] != nil { free(wt.rt.scratch_gpu[s]); wt.rt.scratch_gpu[s] = nil }
		for b in 0..<2 {
			if wt.rt.banks[b].tiles[s] != nil { free(wt.rt.banks[b].tiles[s]); wt.rt.banks[b].tiles[s] = nil }
			if wt.rt.banks[b].gpu_tiles[s] != nil { free(wt.rt.banks[b].gpu_tiles[s]); wt.rt.banks[b].gpu_tiles[s] = nil }
			delete(wt.rt.banks[b].extra_spans[s])
		}
	}
	for t in wt.rt.static_free do free(t)
	for t in wt.rt.dyn_free do free(t)
	for t in wt.rt.gpu_free do free(t)
	delete(wt.rt.static_free)
	delete(wt.rt.dyn_free)
	delete(wt.rt.gpu_free)
	delete(wt.rt.gpu_dirty_slots)
	delete(wt.rt.unloaded_slots)
	delete(wt.rt.unbuilt_slots)
	delete(wt.rt.loaded_slots)
	delete(wt.rt.geom_work)
	delete(wt.rt.sync_dirty_list[0])
	delete(wt.rt.sync_dirty_list[1])
	for b in 0..<2 {
		delete(wt.rt.banks[b].impacts)
		delete(wt.rt.banks[b].falls_queue)
		delete(wt.rt.banks[b].fall_trackers)
		delete(wt.rt.banks[b].packed_sheets)
		delete(wt.rt.banks[b].packed_sub_quads)
		delete(wt.rt.banks[b].changed_slots)
	}
	for s in 0..<WATER_SLOTS {
		delete(wt.rt.geom_sheets[s])
		delete(wt.rt.geom_sub[s])
	}
	delete(wt.rt.gpu_scratch)
	delete(wt.inputs)
	delete(wt.rt.halos)
	delete(wt.rt.job_work)
	for &p in wt.rt.job_parcels do delete(p)
	delete(wt.rt.job_parcels)
	for &im in wt.rt.job_impulses do delete(im)
	delete(wt.rt.job_impulses)
	delete(wt.rt.job_changed)
	delete(wt.rt.job_fast_rest)
	delete(wt.rt.job_wet_out)
	delete(wt.rt.job_calm_out)
	delete(wt.rt.job_wake_out)
	delete(wt.rt.job_wake_edges)
	delete(wt.rt.job_gpu_dirty)
	delete(wt.rt.job_wet_toggled)
	free(wt.rt)
	wt.rt = nil
	wt.initialized = false
}

water_set_flood :: proc(wt: ^Water, flood: f32) {
	wt.flood_pulse = clamp(flood, 0, 2)
}

// ---- Worker Pool (1-Frame-Pipelined Async Stepping) -----------------------------------------

@(private="file")
water_ensure_pool :: proc(wt: ^Water) {
	if wt.rt.pool_started do return
	n := max(wt.num_threads, 1)
	if len(wt.rt.halos) < n + 1 do builtin.resize(&wt.rt.halos, n + 1)
	wt.rt.worker_args = make([dynamic]Water_Worker_Arg, n)
	wt.rt.threads = make([dynamic]^thread.Thread, n)
	wt.rt.pool_started = true
	for i in 0..<n {
		wt.rt.worker_args[i] = Water_Worker_Arg{wt = wt, id = i}
		if i == 0 {
			wt.rt.threads[i] = thread.create_and_start_with_poly_data(&wt.rt.worker_args[i], water_driver_thread)
		} else {
			wt.rt.threads[i] = thread.create_and_start_with_poly_data(&wt.rt.worker_args[i], water_helper_thread)
		}
	}
}

@(private="file")
water_driver_thread :: proc(arg: ^Water_Worker_Arg) {
	wt := arg.wt
	for {
		sync.lock(&wt.rt.pool_mutex)
		for !wt.rt.async_busy && !wt.rt.pool_quit do sync.cond_wait(&wt.rt.driver_wake, &wt.rt.pool_mutex)
		if wt.rt.pool_quit {
			sync.unlock(&wt.rt.pool_mutex)
			return
		}
		steps := wt.rt.async_steps
		sync.unlock(&wt.rt.pool_mutex)

		// Sync dirty tiles from immutable S_read -> S_write OFF the frame thread!
		water_sync_read_to_write(wt)
		dst := water_write_bank(wt)
		for _ in 0..<steps {
			water_exec_tick(wt, dst, true)
		}
		water_build_packed_geometry(wt, dst, true)
		free_all(context.temp_allocator)

		sync.lock(&wt.rt.pool_mutex)
		wt.rt.async_busy = false
		wt.rt.async_completed = true
		sync.unlock(&wt.rt.pool_mutex)
		sync.cond_broadcast(&wt.rt.done_cond)
	}
}

@(private="file")
water_helper_thread :: proc(arg: ^Water_Worker_Arg) {
	wt, id := arg.wt, arg.id
	seen_gen: u64 = 0
	for {
		// Brief user-space spin catches back-to-back SWE->SWE (4x pace) and SWE->Geom dispatches
		// in ~0.2 us without paying a Linux futex sleep/wake round-trip.
		if sync.atomic_load_explicit(&wt.rt.job_gen, .Acquire) == seen_gen {
			for _ in 0..<512 {
				if sync.atomic_load_explicit(&wt.rt.job_gen, .Acquire) != seen_gen || sync.atomic_load_explicit(&wt.rt.pool_quit, .Relaxed) do break
				intrinsics.cpu_relax()
			}
		}
		sync.lock(&wt.rt.pool_mutex)
		for wt.rt.job_gen == seen_gen && !wt.rt.pool_quit do sync.cond_wait(&wt.rt.worker_wake, &wt.rt.pool_mutex)
		if wt.rt.pool_quit {
			sync.unlock(&wt.rt.pool_mutex)
			return
		}
		seen_gen = wt.rt.job_gen
		kind := wt.rt.job_kind
		src, dst := wt.rt.job_src, wt.rt.job_dst
		n_work := wt.rt.job_n_work
		sync.unlock(&wt.rt.pool_mutex)

		if kind == .SWE {
			water_run_worker_chunks(wt, src, dst, n_work, id)
		} else {
			water_run_geom_workers(wt, dst, n_work)
		}
		free_all(context.temp_allocator)

		// Strict completion barrier: signal driver only after exiting worker loop!
		sync.lock(&wt.rt.pool_mutex)
		wt.rt.job_active_workers -= 1
		if wt.rt.job_active_workers == 0 do sync.cond_signal(&wt.rt.workers_done_cond)
		sync.unlock(&wt.rt.pool_mutex)
	}
}

@(private="file")
water_run_worker_chunks :: proc(wt: ^Water, src, dst: ^Water_Bank, n_work, worker_id: int) {
	halo := &wt.rt.halos[worker_id]
	for {
		idx := sync.atomic_add(&wt.rt.job_next, 1)
		if idx >= n_work do break
		water_step_chunk_simd(wt, src, dst, idx, halo)
	}
}

@(private="file")
water_wake_edges :: proc(wt: ^Water, bank: ^Water_Bank, cx, cz: i32, edges: u8, mirror_wt: bool) {
	wake_one :: #force_inline proc(wt: ^Water, bank: ^Water_Bank, ncx, ncz: i32, mirror_wt: bool) {
		ns := water_slot(ncx, ncz)
		bank.awake[ns] = true
		if mirror_wt do wt.awake[ns] = true
	}
	if edges & 1 != 0 do wake_one(wt, bank, cx - 1, cz, mirror_wt)
	if edges & 2 != 0 do wake_one(wt, bank, cx + 1, cz, mirror_wt)
	if edges & 4 != 0 do wake_one(wt, bank, cx, cz - 1, mirror_wt)
	if edges & 8 != 0 do wake_one(wt, bank, cx, cz + 1, mirror_wt)
	if (edges & 5) == 5 do wake_one(wt, bank, cx - 1, cz - 1, mirror_wt)
	if (edges & 6) == 6 do wake_one(wt, bank, cx + 1, cz - 1, mirror_wt)
	if (edges & 9) == 9 do wake_one(wt, bank, cx - 1, cz + 1, mirror_wt)
	if (edges & 10) == 10 do wake_one(wt, bank, cx + 1, cz + 1, mirror_wt)
}

@(private="file")
water_finish_batch_swap :: proc(wt: ^Water) {
	wt.ver += 1
	wt.rt.read_idx = 1 - wt.rt.read_idx
	rb := water_read_bank(wt)
	for imp in rb.impacts do water_push_impulse(wt, imp)
	for s in rb.changed_slots {
		wt.awake[s] = rb.awake[s]
		wt.wet[s] = rb.wet[s]
		if rb.slot_gpu_dirty[s] || (wt.refresh[s] && rb.wet[s]) {
			mark_gpu_dirty(wt, int(s))
			wt.stale[s] = true
		}
		if rb.slot_wet_toggled[s] {
			wt.rt.wet_mask_changed[s] = true
		}
		wt.refresh[s] = false
	}
	// Edge-only neighbor waking for still-awake chunks (keeps calm deep sea & quiet neighbors asleep).
	for s in rb.changed_slots {
		if rb.awake[s] && rb.wake_edges[s] != 0 && wt.rt.static_tiles[s] != nil {
			st := wt.rt.static_tiles[s]
			water_wake_edges(wt, rb, st.cx, st.cz, rb.wake_edges[s], true)
		}
	}
}

// Wait for any in-flight async water batch to finish.
water_join_async :: proc(wt: ^Water) {
	if wt.rt == nil || !wt.rt.pool_started do return
	sync.lock(&wt.rt.pool_mutex)
	for wt.rt.async_busy do sync.cond_wait(&wt.rt.done_cond, &wt.rt.pool_mutex)
	completed := wt.rt.async_completed
	wt.rt.async_completed = false
	sync.unlock(&wt.rt.pool_mutex)

	if completed {
		water_finish_batch_swap(wt)
	}
}

// Sync boundary at the start of frame N: joins previous async batch, commits canonically sorted
// inputs into `S_read`, advances `wt.behind` (capped at 6 * DT_SUB), and returns ticks to step.
water_begin_frame :: proc(wt: ^Water, dt: f64) -> (steps: int) {
	if !wt.initialized do water_init(wt, nil)
	water_join_async(wt)
	water_commit_inputs(wt)
	wt.behind = min(wt.behind + max(dt, 0), WATER_MAX_CATCHUP)
	steps = int(wt.behind / DT_SUB)
	wt.behind -= f64(steps) * DT_SUB
	return
}

// Launch `steps` ticks off-thread into S_write while creatures_pose and render() read immutable S_read.
// S_read -> S_write sync runs off-thread inside `water_driver_thread` (zero frame-thread memcpy!).
water_dispatch_async :: proc(wt: ^Water, steps: int) {
	if steps <= 0 do return
	if !wt.initialized do water_init(wt, nil)
	water_join_async(wt)
	if wt.num_threads <= 1 {
		// Single-threaded synchronous fallback when explicitly configured with 1 thread.
		water_sync_read_to_write(wt)
		dst := water_write_bank(wt)
		for _ in 0..<steps do water_exec_tick(wt, dst, false)
		water_build_packed_geometry(wt, dst, false)
		water_finish_batch_swap(wt)
		return
	}
	water_ensure_pool(wt)
	sync.lock(&wt.rt.pool_mutex)
	wt.rt.async_steps = steps
	wt.rt.async_busy = true
	wt.rt.async_completed = false
	sync.unlock(&wt.rt.pool_mutex)
	sync.cond_signal(&wt.rt.driver_wake)
}

// Deterministic synchronous single-tick step for headless simulation & unit tests.
// Produces bit-for-bit identical results across 1 and N threads.
water_step_sync_tick :: proc(wt: ^Water) {
	if !wt.initialized do water_init(wt, nil)
	water_join_async(wt)
	water_commit_inputs(wt)
	water_sync_read_to_write(wt)
	dst := water_write_bank(wt)
	use_pool := wt.num_threads > 1
	if use_pool do water_ensure_pool(wt)
	water_exec_tick(wt, dst, use_pool)
	water_build_packed_geometry(wt, dst, use_pool)
	water_finish_batch_swap(wt)
}

@(private="file")
water_mark_geom_dirty :: proc(wt: ^Water, cx, cz: i32) {
	wt.rt.geom_any_dirty = true
	wt.rt.geom_dirty[water_slot(cx, cz)] = true
	wt.rt.geom_dirty[water_slot(cx - 1, cz)] = true
	wt.rt.geom_dirty[water_slot(cx + 1, cz)] = true
	wt.rt.geom_dirty[water_slot(cx, cz - 1)] = true
	wt.rt.geom_dirty[water_slot(cx, cz + 1)] = true
}

@(private="file")
water_mark_geom_dirty_edges :: proc(wt: ^Water, cx, cz: i32, edges: u8) {
	wt.rt.geom_any_dirty = true
	wt.rt.geom_dirty[water_slot(cx, cz)] = true
	if edges & 1 != 0 do wt.rt.geom_dirty[water_slot(cx - 1, cz)] = true
	if edges & 2 != 0 do wt.rt.geom_dirty[water_slot(cx + 1, cz)] = true
	if edges & 4 != 0 do wt.rt.geom_dirty[water_slot(cx, cz - 1)] = true
	if edges & 8 != 0 do wt.rt.geom_dirty[water_slot(cx, cz + 1)] = true
}

@(private="file")
water_sync_read_to_write :: proc(wt: ^Water) {
	w_idx := 1 - wt.rt.read_idx
	rb, wb := water_read_bank(wt), water_write_bank(wt)
	wb.tick = rb.tick
	wb.awake = rb.awake
	wb.wet = rb.wet
	wb.calm_flags = rb.calm_flags
	wb.wake_edges = {}
	wb.slot_gpu_dirty = {}
	wb.slot_wet_toggled = {}
	wb.floating = rb.floating
	wb.floating_count = rb.floating_count
	wb.sheets_origin = rb.sheets_origin
	wb.extra_span_count = rb.extra_span_count

	clear(&wb.impacts)
	clear(&wb.falls_queue)
	append(&wb.falls_queue, ..rb.falls_queue[:])
	wb.min_fall_tick = rb.min_fall_tick
	clear(&wb.fall_trackers)
	append(&wb.fall_trackers, ..rb.fall_trackers[:])
	clear(&wb.changed_slots)

	// Incremental sync: iterate ONLY slots in sync_dirty_list (O(dirty), no 1024-slot scan!).
	dirty := &wt.rt.sync_dirty[w_idx]
	dlist := &wt.rt.sync_dirty_list[w_idx]
	for si in dlist^ {
		s := int(si)
		dirty[s] = false
		if rb.tiles[s] == nil {
			if wb.tiles[s] != nil {
				free_dyn_tile(wt, wb.tiles[s])
				wb.tiles[s] = nil
			}
			if wb.gpu_tiles[s] != nil {
				free_gpu_tile(wt, wb.gpu_tiles[s])
				wb.gpu_tiles[s] = nil
			}
		} else {
			if wb.tiles[s] == nil do wb.tiles[s] = alloc_dyn_tile(wt)
			src_t, dst_t := rb.tiles[s], wb.tiles[s]
			dst_t.h = src_t.h
			dst_t.qx = src_t.qx
			dst_t.qz = src_t.qz
			if src_t.has_foam {
				dst_t.foam = src_t.foam
				dst_t.turb = src_t.turb
			} else if dst_t.has_foam {
				dst_t.foam = {}
				dst_t.turb = {}
			}
			dst_t.has_foam = src_t.has_foam
			dst_t.exact_rest = src_t.exact_rest
			if wb.gpu_tiles[s] != nil do wb.gpu_tiles[s].valid = false
		}
		if len(rb.extra_spans[s]) > 0 {
			clear(&wb.extra_spans[s])
			append(&wb.extra_spans[s], ..rb.extra_spans[s][:])
		} else if len(wb.extra_spans[s]) > 0 {
			clear(&wb.extra_spans[s])
		}
	}
	clear(dlist)
}

// ---- Floor, Multi-Layer Spans & Chunk Lifecycle ---------------------------------------------

// Top of the ground in a column of a chunk's blocks: the highest block that is not part
// of a tree, or where the sea or a cave stream runs under rock, the floor beneath it.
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

// Current authoritative simulation tick of immutable `S_read`.
water_current_tick :: #force_inline proc(wt: ^Water) -> u64 {
	return water_read_bank(wt).tick if wt.rt != nil else 0
}

// Scan a block column for subterranean enclosed air spans (bridges, culverts, caves, mines) below
// Layer 0 and detect exposed `.Passes` permeable rock below the water table for Darcy seepage.
water_scan_column_extra_spans :: proc(blocks: []Mat, h, y_base, lx, lz: i32, layer0_floor: f32, water_table_y: f32, out: ^[dynamic]Extra_Span) {
	if len(blocks) == 0 || h <= 2 do return
	at :: #force_inline proc(blocks: []Mat, x, y, z: i32) -> Mat { return blocks[int(x + 1) + int(z + 1)*P + int(y)*P*P] }
	solid :: #force_inline proc(m: Mat) -> bool { return m != .Air && !is(m, PLANT_BLOCKS) }

	// Walk downward below the Layer 0 solid cap looking for enclosed air cavities.
	top_y := min(i32(math.floor(layer0_floor)) - 1 - y_base, h - 1)
	if top_y <= 1 do return
	y := top_y
	for y >= 1 {
		// Skip solid rock cap
		for y >= 1 && solid(at(blocks, lx, y, lz)) do y -= 1
		if y < 1 do break
		ceil_ly := y + 1
		// Walk down through air cavity
		for y >= 0 && !solid(at(blocks, lx, y, lz)) do y -= 1
		floor_ly := y + 1
		if ceil_ly - floor_ly >= 1 {
			yf := f32(y_base + floor_ly)
			yc := f32(y_base + ceil_ly)
			// Check exposed neighbor rock faces for `.Passes` permeability
			passes := false
			for yy in floor_ly..<ceil_ly {
				for o in ([4][2]i32{{-1, 0}, {1, 0}, {0, -1}, {0, 1}}) {
					m := at(blocks, lx + o[0], yy, lz + o[1])
					if is(m, PASSES) do passes = true
				}
			}
			if floor_ly > 0 && is(at(blocks, lx, floor_ly - 1, lz), PASSES) do passes = true
			if ceil_ly < h && is(at(blocks, lx, ceil_ly, lz), PASSES) do passes = true

			seep := max(water_table_y - (yf + 0.5), 0) if passes && water_table_y > yf + 0.25 else f32(0)
			flags := SPAN_SEEPING if seep > 0 else u8(0)
			append(out, Extra_Span{
				lx         = u8(lx),
				lz         = u8(lz),
				flags      = flags,
				water_type = u8(Water_Type.Karst),
				y_floor    = yf,
				y_ceil     = yc,
				h          = 0,
				seep_head  = seep,
			})
		}
	}
}

water_wake :: proc(wt: ^Water, cx, cz: i32, changed := false) {
	rb := water_read_bank(wt) if wt.rt != nil else nil
	for dz in i32(-1)..=1 do for dx in i32(-1)..=1 {
		s := water_slot(cx + dx, cz + dz)
		wt.awake[s] = true
		if rb != nil do rb.awake[s] = true
		wt.refresh[s] ||= changed
	}
}

// Classify a column's geological optical water type (0..5).
@(private="file")
classify_water_type :: proc(floor: f32, sea, roofed, spring: bool, bed_mat: Mat, flood: f32) -> Water_Type {
	if sea do return .Ocean
	if roofed || spring || bed_mat == .Limestone || bed_mat == .Reef || bed_mat == .Marble || bed_mat == .Chalk do return .Karst
	if bed_mat == .Peat do return .Peat
	if flood > 0.45 && (bed_mat == .Silt || bed_mat == .Red_Clay || bed_mat == .Mudstone_Gravel) do return .Silty
	if floor > 450 || bed_mat == .Snow do return .Glacial
	return .River
}

// Off-thread builder called from `world.odin::build` on the world worker thread.
// Pre-builds Water_Static_Tile, initial Water_Dyn_Tile, and SIMD-packed Water_Gpu_Scratch so
// frame-thread `water_load` is an O(1) pointer attach (zero 1024-cell loops on the frame thread).
water_build_chunk_tiles :: proc(b: ^Built, has_island: bool, flood: f32, swash_enabled: bool) #no_bounds_check {
	st := new(Water_Static_Tile)
	st.cx, st.cz = b.key.x, b.key.z
	st.floor_dirty = true

	has_wet := false
	for k in 0..<WATER_CELLS {
		if b.hold[k] > b.floor[k] || b.sea[k] {
			has_wet = true
			break
		}
	}
	b.pre_has_wet = has_wet
	dt: ^Water_Dyn_Tile
	if has_wet {
		dt = new(Water_Dyn_Tile)
	}

	wx0, wz0 := b.key.x*CHUNK, b.key.z*CHUNK
	// Hoist island spring features intersecting this chunk (+3 m radius) once!
	Spring_Pt :: struct { x, z, size: f32 }
	near_springs: [16]Spring_Pt
	n_springs := 0
	if has_wet && has_island && region != nil && len(region.features) > 0 {
		rx_lo := f64(wx0 - region.origin.x) - 4.0
		rx_hi := f64(wx0 + CHUNK - region.origin.x) + 4.0
		rz_lo := f64(wz0 - region.origin.y) - 4.0
		rz_hi := f64(wz0 + CHUNK - region.origin.y) + 4.0
		for feat in region.features {
			if feat.kind == .Spring && feat.at.x >= rx_lo && feat.at.x <= rx_hi && feat.at.y >= rz_lo && feat.at.y <= rz_hi {
				if n_springs < len(near_springs) {
					near_springs[n_springs] = {f32(feat.at.x), f32(feat.at.y), feat.size}
					n_springs += 1
				}
			}
		}
	}

	has_blocks := len(b.blocks) > 0 && b.h > 0
	all_calm := has_wet
	all_deep_sea := has_wet
	exact_rest := has_wet && !swash_enabled
	has_spring_or_river := false
	has_foam := false
	silty_turb := clamp(flood*0.45, 0, 0.8)

	// Cache nearby generator waterfall lips ONCE per static tile so parallel geometry workers
	// never call bind_at() or scan rivers.drops!
	if has_wet && has_island && rivers != nil && len(rivers.drops) > 0 {
		for d in rivers.drops {
			dx_w := d.lip.x + f32(region.origin.x)
			dz_w := d.lip.y + f32(region.origin.y)
			rad := d.half + 3.0
			if dx_w + rad >= f32(wx0) && dx_w - rad <= f32(wx0 + CHUNK) &&
			   dz_w + rad >= f32(wz0) && dz_w - rad <= f32(wz0 + CHUNK) {
				if int(st.n_near_drops) < len(st.near_drops) {
					st.near_drops[st.n_near_drops] = {dx_w, dz_w, rad*rad}
					st.n_near_drops += 1
				}
			}
		}
	}

	for lz in 0..<i32(CHUNK) {
		stand_row := u32(0)
		for lx in 0..<i32(CHUNK) {
			k := int(lz*CHUNK + lx)
			wx, wz := wx0 + lx, wz0 + lz
			fl := b.floor[k]
			hd := b.hold[k]
			st.floor[k] = fl
			st.hold[k] = hd

			f: u8 = 0
			sea := b.sea[k]
			still := b.still[k]
			roof := b.roof[k]
			if sea do f |= WF_SEA
			if still do f |= WF_STILL
			if roof do f |= WF_ROOF

			d0 := max(hd - fl, 0)
			if sea || hd > fl do stand_row |= u32(1) << u32(lx)
			if !sea || roof || SEA_SURFACE - fl < 4.998 do all_deep_sea = false
			if hd > fl && !sea && !still do has_spring_or_river = true
			if swash_enabled && sea && d0 >= 2 && d0 <= 6 {
				exposed := true
				if has_island && land != nil && land.n > 0 {
					rx := f64(wx - region.origin.x) + 0.5
					rz := f64(wz - region.origin.y) + 0.5
					exposed = len(land.surf) > 0 && land_at(land.surf, land.n, rx, rz) > 0.10 ||
					          len(land.swell) > 0 && land_at(land.swell, land.n, rx, rz) > 0.10
				}
				if exposed {
					st.swash_rows[lz] |= u32(1) << u32(lx)
					st.has_swash = true
				}
			}
			vx, vz := b.init_vel[k].x, b.init_vel[k].y
			q_unit := b.q_caps[k]
			spring := false
			if n_springs > 0 && d0 > 0 && !sea && !still {
				rx := f32(wx - region.origin.x) + 0.5
				rz := f32(wz - region.origin.y) + 0.5
				for si in 0..<n_springs {
					sp := near_springs[si]
					dx := rx - sp.x
					dz := rz - sp.z
					if dx*dx + dz*dz <= 9.0 {
						spring = true
						q_unit = max(q_unit, sp.size)
						break
					}
				}
			}
			if spring do f |= WF_SPRING
			bed_mat := Mat.Stone
			if has_blocks {
				ly := clamp(i32(math.floor(fl)) - 1 - b.y_base, 0, b.h - 1)
				bed_mat = b.blocks[int(lx + 1) + int(lz + 1)*P + int(ly)*P*P]
			}
			wtype := classify_water_type(fl, sea, roof, spring, bed_mat, flood)
			f |= (u8(wtype) << WF_TYPE_SHIFT) & WF_TYPE_MASK
			st.flags[k] = f
			st.init_vx[k] = vx
			st.init_vz[k] = vz
			st.q_cap_f32[k] = q_unit
			st.q_cap[k] = f32_to_f16_fast(q_unit)

			if dt != nil {
				dt.h[k] = d0
				dt.qx[k] = d0 * vx
				dt.qz[k] = d0 * vz
				dt.foam[k] = 0
				tb := silty_turb if wtype == .Silty else f32(0)
				dt.turb[k] = tb
				if tb > 0 do has_foam = true
				if all_calm {
					if !sea || roof || d0 < 5.0 || abs(fl + d0 - SEA_SURFACE) > 0.001 || vx != 0 || vz != 0 {
						all_calm = false
					}
				}
				if exact_rest {
					if !sea || roof || d0 < 5.0 || (fl + d0 != SEA_SURFACE) || vx != 0 || vz != 0 || tb != 0 {
						exact_rest = false
					}
				}
			}
		}
		st.standing_rows[lz] = stand_row
	}
	st.all_deep_sea = all_deep_sea
	st.has_spring_or_river = has_spring_or_river
	steep := false
	for lz in 0..<CHUNK {
		row := lz * CHUNK
		for lx in 0..<CHUNK - 1 {
			if abs(st.floor[row + lx] - st.floor[row + lx + 1]) > FALL_DROP_MIN {
				steep = true
				break
			}
		}
		if steep do break
		if lz < CHUNK - 1 {
			for lx in 0..<CHUNK {
				if abs(st.floor[row + lx] - st.floor[row + CHUNK + lx]) > FALL_DROP_MIN {
					steep = true
					break
				}
			}
			if steep do break
		}
	}
	st.has_steep_drop = steep
	if dt != nil {
		dt.has_foam = has_foam
		dt.exact_rest = exact_rest && all_deep_sea && !has_foam
	}
	b.pre_static = st
	b.pre_dyn = dt
	b.pre_calm = all_calm
	if has_wet {
		gpu := new(Water_Gpu_Scratch)
		water_pack_tile_gpu_simd(st, dt, gpu)
		b.pre_gpu = gpu
	}
}

// A chunk has arrived, for the first time or rebuilt after an edit.
water_load :: proc(wt: ^Water, c: ^Chunk, b: ^Built) {
	wt.ver += 1
	if !wt.initialized do water_init(wt, nil)
	water_join_async(wt)
	s := water_slot(c.key.x, c.key.z)
	fresh := wt.chunks[s] != c
	wt.chunks[s] = c
	rb := water_read_bank(wt)

	// Fast O(1) path: world worker already pre-built static, dyn, and SIMD-packed GPU tiles off-thread!
	if fresh && b.pre_static != nil {
		if wt.rt.static_tiles[s] != nil do free_static_tile(wt, wt.rt.static_tiles[s])
		st := b.pre_static
		b.pre_static = nil
		st.load_tick = rb.tick
		wt.rt.static_tiles[s] = st
		add_loaded_slot(wt, s)

		if rb.tiles[s] != nil do free_dyn_tile(wt, rb.tiles[s])
		rb.tiles[s] = b.pre_dyn
		b.pre_dyn = nil

		if rb.gpu_tiles[s] != nil do free_gpu_tile(wt, rb.gpu_tiles[s])
		rb.gpu_tiles[s] = b.pre_gpu
		b.pre_gpu = nil

		old_sp := len(rb.extra_spans[s])
		clear(&rb.extra_spans[s])
		if b.has_spans && len(b.extra_spans) > 0 {
			append(&rb.extra_spans[s], ..b.extra_spans)
		}
		rb.extra_span_count += len(rb.extra_spans[s]) - old_sp
		if len(rb.extra_spans[s]) > 0 || old_sp > 0 do wt.rt.sub_ver_seq += 1

		rb.calm_flags[s] = b.pre_calm
		rb.wet[s] = b.pre_has_wet || (rb.tiles[s] != nil)
		wt.wet[s] = rb.wet[s]
		wt.stale[s], wt.mask_stale = true, true
		mark_gpu_dirty(wt, s)
		wt.rt.wet_mask_changed[s] = true
		mark_sync_dirty(wt, 0, s)
		mark_sync_dirty(wt, 1, s)
		water_mark_geom_dirty(wt, c.key.x, c.key.z)
		if !wt.unbuilt[s] {
			wt.unbuilt[s] = true
			append(&wt.rt.unbuilt_slots, i32(s))
		}
		water_wake(wt, c.key.x, c.key.z, true)
		return
	}
	// If rebuilt after an edit, discard unused pre-built tiles (edit must preserve existing live water mass).
	if b.pre_static != nil { free(b.pre_static); b.pre_static = nil }
	if b.pre_dyn != nil { free(b.pre_dyn); b.pre_dyn = nil }
	if b.pre_gpu != nil { free(b.pre_gpu); b.pre_gpu = nil }

	st := wt.rt.static_tiles[s]
	if st == nil {
		st = alloc_static_tile(wt)
		wt.rt.static_tiles[s] = st
		add_loaded_slot(wt, s)
	}
	st.cx, st.cz = c.key.x, c.key.z
	st.floor_dirty = true
	if fresh {
		st.has_swash, st.swash_rows = false, {}
		st.standing_rows = {}
		st.all_deep_sea = false
		st.has_spring_or_river = false
		st.has_steep_drop = true
		st.n_near_drops = 0
		st.load_tick = rb.tick
	} else {
		st.all_deep_sea = false
		st.has_steep_drop = true
	}
	has_wet := false
	for k in 0..<WATER_CELLS {
		if b.hold[k] > b.floor[k] || b.sea[k] {
			has_wet = true
			break
		}
	}

	dt := rb.tiles[s]
	if has_wet && dt == nil {
		dt = alloc_dyn_tile(wt)
		rb.tiles[s] = dt
	}

	// Bind the island once for steady-state river velocity, spring & water-table queries.
	was := here
	defer bind(was)
	wx0, wz0 := c.key.x*CHUNK, c.key.z*CHUNK
	has_island := bind_at(f64(wx0 + CHUNK/2), f64(wz0 + CHUNK/2))
	if fresh && has_wet && has_island && rivers != nil && len(rivers.drops) > 0 {
		for d in rivers.drops {
			dx_w := d.lip.x + f32(region.origin.x)
			dz_w := d.lip.y + f32(region.origin.y)
			rad := d.half + 3.0
			if dx_w + rad >= f32(wx0) && dx_w - rad <= f32(wx0 + CHUNK) &&
			   dz_w + rad >= f32(wz0) && dz_w - rad <= f32(wz0 + CHUNK) {
				if int(st.n_near_drops) < len(st.near_drops) {
					st.near_drops[st.n_near_drops] = {dx_w, dz_w, rad*rad}
					st.n_near_drops += 1
				}
			}
		}
	}

	if fresh {
		old_sp := len(rb.extra_spans[s])
		clear(&rb.extra_spans[s])
		if b.has_spans && len(b.extra_spans) > 0 {
			append(&rb.extra_spans[s], ..b.extra_spans)
		}
		rb.extra_span_count += len(rb.extra_spans[s]) - old_sp
		if len(rb.extra_spans[s]) > 0 || old_sp > 0 do wt.rt.sub_ver_seq += 1
	}
	has_pre_vel := len(b.init_vel) >= WATER_CELLS
	has_pre_qcap := len(b.q_caps) >= WATER_CELLS
	has_foam := dt != nil && dt.has_foam

	for lz in 0..<i32(CHUNK) {
		for lx in 0..<i32(CHUNK) {
			k := int(lz*CHUNK + lx)
			wx, wz := wx0 + lx, wz0 + lz
			fl := b.floor[k]
			hd := b.hold[k]
			bed_mat := Mat.Stone
			if len(c.blocks) > 0 && c.h > 0 {
				ly := clamp(i32(math.floor(fl)) - 1 - c.y_base, 0, c.h - 1)
				bed_mat = c.blocks[int(lx + 1) + int(lz + 1)*P + int(ly)*P*P]
			}
			if fresh {
				st.floor[k] = fl
				st.hold[k] = hd
				f: u8 = 0
				if b.sea[k] do f |= WF_SEA
				if b.still[k] do f |= WF_STILL
				if b.roof[k] do f |= WF_ROOF

				d0 := max(hd - fl, 0)
				if b.sea[k] || hd > fl do st.standing_rows[lz] |= u32(1) << u32(lx)
				if hd > fl && !b.sea[k] && !b.still[k] do st.has_spring_or_river = true
				if wt.coastal_swash_enabled && b.sea[k] && d0 >= 2 && d0 <= 6 {
					exposed := true
					if has_island && land != nil && land.n > 0 {
						rx := f64(wx - region.origin.x) + 0.5
						rz := f64(wz - region.origin.y) + 0.5
						exposed = len(land.surf) > 0 && land_at(land.surf, land.n, rx, rz) > 0.10 ||
						          len(land.swell) > 0 && land_at(land.swell, land.n, rx, rz) > 0.10
					}
					if exposed {
						st.swash_rows[lz] |= u32(1) << u32(lx)
						st.has_swash = true
					}
				}
				vx, vz, q_unit := f32(0), f32(0), f32(0)
				if has_pre_vel do vx, vz = b.init_vel[k].x, b.init_vel[k].y
				if has_pre_qcap do q_unit = b.q_caps[k]
				spring := false
				if d0 > 0 && !b.sea[k] && !b.still[k] && has_island && rivers != nil && len(rivers.segments) > 0 {
					rx := f32(wx - region.origin.x) + 0.5
					rz := f32(wz - region.origin.y) + 0.5
					if !has_pre_vel {
						if vel, qu, ok := river_steady_velocity(rx, rz, d0, wt.flood_pulse); ok {
							vx, vz, q_unit = vel.x, vel.y, qu
						}
					}
					// Mark spring source columns near island spring features
					for feat in region.features {
						if feat.kind == .Spring {
							dx := f64(rx) - feat.at.x
							dz := f64(rz) - feat.at.y
							if dx*dx + dz*dz <= 9.0 {
								spring = true
								q_unit = max(q_unit, feat.size)
								break
							}
						}
					}
				}
				if spring do f |= WF_SPRING
				wtype := classify_water_type(fl, b.sea[k], b.roof[k], spring, bed_mat, wt.flood_pulse)
				f |= (u8(wtype) << WF_TYPE_SHIFT) & WF_TYPE_MASK
				st.flags[k] = f
				st.init_vx[k] = vx
				st.init_vz[k] = vz
				st.q_cap_f32[k] = q_unit
				st.q_cap[k] = f32_to_f16_fast(q_unit)

				if dt != nil {
					dt.h[k] = d0
					dt.qx[k] = d0 * vx
					dt.qz[k] = d0 * vz
					dt.foam[k] = 0
					tb := clamp(wt.flood_pulse*0.45, 0, 0.8) if wtype == .Silty else f32(0)
					dt.turb[k] = tb
					if tb > 0 do has_foam = true
				}
			} else {
				// Chunk rebuilt after block edit: preserve water mass, push out displaced water.
				old_fl := st.floor[k]
				if fl > old_fl && dt != nil {
					dt.h[k] = max(dt.h[k] - (fl - old_fl), 0)
					if dt.h[k] <= WATER_H_DRY do dt.qx[k], dt.qz[k] = 0, 0
				}
				st.floor[k] = fl
				if b.roof[k] do st.flags[k] |= WF_ROOF
				else do st.flags[k] &= ~WF_ROOF
			}

			// Scan for subterranean multi-layer spans (caves, bridges, mines) on fresh chunks if not pre-scanned off-thread.
			if fresh && !b.has_spans && len(c.blocks) > 0 && c.h > 2 {
				wt_y := f32(NO_WATER)
				if has_island && land != nil && len(land.table) > 0 {
					rx := f64(wx - region.origin.x) + 0.5
					rz := f64(wz - region.origin.y) + 0.5
					if tbl := land_at(land.table, land.n, rx, rz); tbl < 500 {
						wt_y = land_at(land.z[0], land.n, rx, rz) - tbl
					}
				}
				before_n := len(rb.extra_spans[s])
				water_scan_column_extra_spans(c.blocks, c.h, c.y_base, lx, lz, fl, wt_y, &rb.extra_spans[s])
				if len(rb.extra_spans[s]) > before_n {
					rb.extra_span_count += len(rb.extra_spans[s]) - before_n
					wt.rt.sub_ver_seq += 1
				}
			}
		}
	}
	if dt != nil {
		dt.has_foam = has_foam
		dt.exact_rest = false
	}
	if rb.gpu_tiles[s] != nil do rb.gpu_tiles[s].valid = false

	wt.stale[s], wt.mask_stale = true, true
	mark_gpu_dirty(wt, s)
	wt.rt.wet_mask_changed[s] = true
	mark_sync_dirty(wt, 0, s)
	mark_sync_dirty(wt, 1, s)
	water_mark_geom_dirty(wt, c.key.x, c.key.z)
	rb.wet[s] = has_wet || (dt != nil)
	wt.wet[s] = rb.wet[s]
	if fresh && !wt.unbuilt[s] {
		wt.unbuilt[s] = true
		append(&wt.rt.unbuilt_slots, i32(s))
	}
	water_wake(wt, c.key.x, c.key.z, true)
}

// Chunks whose water has not been drawn yet.
water_backlog :: proc(wt: ^Water) -> (n: int) {
	for u in wt.unbuilt do n += int(u)
	return
}

water_unload :: proc(wt: ^Water, c: ^Chunk) {
	wt.ver += 1
	if wt.rt == nil do return
	water_join_async(wt)
	s := water_slot(c.key.x, c.key.z)
	if wt.chunks[s] != c do return
	wt.chunks[s], wt.unbuilt[s], wt.stale[s], wt.wet[s], wt.awake[s] = nil, false, false, false, false
	wt.wet_blocks[s], wt.min_floor[s], wt.max_top[s] = 0, 1e9, -1e9
	mark_gpu_dirty(wt, s)
	append(&wt.rt.unloaded_slots, i32(s))
	wt.rt.wet_mask_changed[s] = true
	mark_sync_dirty(wt, 0, s)
	mark_sync_dirty(wt, 1, s)
	clear(&wt.rt.geom_sheets[s])
	clear(&wt.rt.geom_sub[s])
	set_geom_nonempty(wt, s, false)
	wt.rt.geom_dirty[s] = false
	water_mark_geom_dirty(wt, c.key.x, c.key.z)
	if wt.rt.static_tiles[s] != nil {
		free_static_tile(wt, wt.rt.static_tiles[s])
		wt.rt.static_tiles[s] = nil
		remove_loaded_slot(wt, s)
	}
	for b in 0..<2 {
		if wt.rt.banks[b].tiles[s] != nil {
			free_dyn_tile(wt, wt.rt.banks[b].tiles[s])
			wt.rt.banks[b].tiles[s] = nil
		}
		if wt.rt.banks[b].gpu_tiles[s] != nil {
			free_gpu_tile(wt, wt.rt.banks[b].gpu_tiles[s])
			wt.rt.banks[b].gpu_tiles[s] = nil
		}
		if n_sp := len(wt.rt.banks[b].extra_spans[s]); n_sp > 0 {
			wt.rt.banks[b].extra_span_count -= n_sp
			clear(&wt.rt.banks[b].extra_spans[s])
			wt.rt.sub_ver_seq += 1
		}
		wt.rt.banks[b].wet[s] = false
		wt.rt.banks[b].awake[s] = false
		wt.rt.banks[b].calm_flags[s] = false
	}
	if wt.rt.scratch_tiles[s] != nil {
		free_dyn_tile(wt, wt.rt.scratch_tiles[s])
		wt.rt.scratch_tiles[s] = nil
	}
	if wt.rt.scratch_gpu[s] != nil {
		free_gpu_tile(wt, wt.rt.scratch_gpu[s])
		wt.rt.scratch_gpu[s] = nil
	}
	wt.mask_stale = true
	water_wake(wt, c.key.x, c.key.z, true)
}

// A block changed at a column: enqueue canonical refloor input (and refresh spans if mined).
water_refloor :: proc(wt: ^Water, x, z: i32) {
	wt.ver += 1
	if wt.rt == nil do return
	water_join_async(wt)
	cx, cz := x >> CHUNK_SHIFT, z >> CHUNK_SHIFT
	s := water_slot(cx, cz)
	c := wt.chunks[s]
	st := wt.rt.static_tiles[s]
	if c == nil || st == nil || c.key.x != cx || c.key.z != cz do return
	lx, lz := x & (CHUNK - 1), z & (CHUNK - 1)
	k := water_local(lx, lz)
	floor, roofed := column_floor(c.blocks, c.h, c.y_base, lx, lz, st.hold[k])
	rb := water_read_bank(wt)
	append(&wt.inputs, Water_Input{
		tick       = rb.tick,
		cx         = cx,
		cz         = cz,
		cell_index = i32(k),
		kind       = .Refloor,
		floor      = floor,
		roofed     = roofed,
	})
	// Immediately apply so subsequent raycasts/collision/edits see updated floor right away,
	// while still preserving deterministic ordering when multiple edits arrive in one tick.
	water_commit_inputs(wt)

	// Re-scan subterranean spans for this edited column (e.g., player dug a mine or tunnel!).
	if len(c.blocks) > 0 && c.h > 2 {
		was := here
		defer bind(was)
		wt_y := f32(NO_WATER)
		if bind_at(f64(x) + 0.5, f64(z) + 0.5) && land != nil && len(land.table) > 0 {
			rx, rz := f64(x - region.origin.x) + 0.5, f64(z - region.origin.y) + 0.5
			if tbl := land_at(land.table, land.n, rx, rz); tbl < 500 {
				wt_y = land_at(land.z[0], land.n, rx, rz) - tbl
			}
		}
		// Keep existing water depth in matching spans while updating geometry.
		old_spans := make([dynamic]Extra_Span, context.temp_allocator)
		spans := &rb.extra_spans[s]
		for i := len(spans) - 1; i >= 0; i -= 1 {
			if i32(spans[i].lx) == lx && i32(spans[i].lz) == lz {
				append(&old_spans, spans[i])
				ordered_remove(spans, i)
			}
		}
		first := len(spans)
		old_total := len(spans)
		water_scan_column_extra_spans(c.blocks, c.h, c.y_base, lx, lz, floor, wt_y, spans)
		rb.extra_span_count += (len(spans) - old_total) - len(old_spans)
		if len(spans) != old_total || len(old_spans) > 0 do wt.rt.sub_ver_seq += 1
		for &ns in spans[first:] {
			for os in old_spans {
				if max(ns.y_floor, os.y_floor) < min(ns.y_ceil, os.y_ceil) {
					ns.h += os.h
					ns.qx += os.qx
					ns.qz += os.qz
				}
			}
		}
	}
	if rb.gpu_tiles[s] != nil do rb.gpu_tiles[s].valid = false
	wt.stale[s], wt.rt.wet_mask_changed[s] = true, true
	mark_gpu_dirty(wt, s)
	mark_sync_dirty(wt, 0, s)
	mark_sync_dirty(wt, 1, s)
	water_mark_geom_dirty(wt, cx, cz)
	water_wake(wt, cx, cz, true)
}

// Add or update a subterranean `Extra_Span` directly (used by gameplay, culverts, bridges & tests).
water_add_extra_span :: proc(wt: ^Water, wx, wz: i32, y_floor, y_ceil, init_h: f32, seep_head: f32 = 0, water_type: Water_Type = .Karst) {
	if !wt.initialized do water_init(wt, nil)
	water_join_async(wt)
	cx, cz := wx >> CHUNK_SHIFT, wz >> CHUNK_SHIFT
	lx, lz := wx & (CHUNK - 1), wz & (CHUNK - 1)
	rb := water_read_bank(wt)
	append(&wt.inputs, Water_Input{
		tick       = rb.tick,
		cx         = cx,
		cz         = cz,
		cell_index = i32(water_local(lx, lz)),
		kind       = .Add_Span,
		floor      = y_floor,
		ceil       = y_ceil,
		depth      = init_h,
		seep_head  = seep_head,
		water_type = u8(water_type),
	})
	water_commit_inputs(wt)
}

// Directly set depth at `(wx, wz)` through the canonical sorted input queue.
water_set_depth_queued :: proc(wt: ^Water, wx, wz: i32, depth: f32) {
	if !wt.initialized do water_init(wt, nil)
	water_join_async(wt)
	cx, cz := wx >> CHUNK_SHIFT, wz >> CHUNK_SHIFT
	lx, lz := wx & (CHUNK - 1), wz & (CHUNK - 1)
	rb := water_read_bank(wt)
	append(&wt.inputs, Water_Input{
		tick       = rb.tick,
		cx         = cx,
		cz         = cz,
		cell_index = i32(water_local(lx, lz)),
		kind       = .Set_Depth,
		depth      = max(depth, 0),
	})
}

// Commit queued inputs in canonical `(tick, cx, cz, cell_index, kind)` order (100% deterministic).
@(private="file")
water_commit_inputs :: proc(wt: ^Water) {
	if len(wt.inputs) == 0 do return
	slice.sort_by(wt.inputs[:], proc(a, b: Water_Input) -> bool {
		if a.tick != b.tick do return a.tick < b.tick
		if a.cx != b.cx do return a.cx < b.cx
		if a.cz != b.cz do return a.cz < b.cz
		if a.cell_index != b.cell_index do return a.cell_index < b.cell_index
		return a.kind < b.kind
	})
	rb := water_read_bank(wt)
	for inp in wt.inputs {
		s := water_slot(inp.cx, inp.cz)
		st := wt.rt.static_tiles[s]
		if st == nil || st.cx != inp.cx || st.cz != inp.cz do continue
		k := int(inp.cell_index)
		switch inp.kind {
		case .Refloor:
			if inp.floor > st.floor[k] && rb.tiles[s] != nil {
				rb.tiles[s].h[k] = max(rb.tiles[s].h[k] - (inp.floor - st.floor[k]), 0)
				if rb.tiles[s].h[k] <= WATER_H_DRY do rb.tiles[s].qx[k], rb.tiles[s].qz[k] = 0, 0
			}
			if rb.tiles[s] != nil do rb.tiles[s].exact_rest = false
			st.floor[k] = inp.floor
			st.floor_dirty = true
			st.all_deep_sea = false
			st.has_steep_drop = true
			if inp.roofed do st.flags[k] |= WF_ROOF
			else do st.flags[k] &= ~WF_ROOF
			if (st.flags[k] & WF_SEA) != 0 || st.hold[k] > inp.floor {
				st.standing_rows[k >> CHUNK_SHIFT] |= u32(1) << u32(k & (CHUNK - 1))
			}
			if rb.gpu_tiles[s] != nil do rb.gpu_tiles[s].valid = false
			mark_gpu_dirty(wt, s)
			wt.rt.wet_mask_changed[s] = true
			mark_sync_dirty(wt, 0, s)
			mark_sync_dirty(wt, 1, s)
			water_mark_geom_dirty(wt, inp.cx, inp.cz)
			water_wake(wt, inp.cx, inp.cz, true)
		case .Add_Span:
			lx, lz := u8(k & (CHUNK - 1)), u8(k >> CHUNK_SHIFT)
			span := Extra_Span{
				lx         = lx,
				lz         = lz,
				flags      = (SPAN_SEEPING if inp.seep_head > 0 else 0) | (SPAN_PRESSURIZED if inp.depth > max(inp.ceil - inp.floor, 0.5) else 0),
				water_type = inp.water_type,
				y_floor    = inp.floor,
				y_ceil     = inp.ceil,
				h          = max(inp.depth, 0),
				seep_head  = max(inp.seep_head, 0),
			}
			append(&rb.extra_spans[s], span)
			rb.extra_span_count += 1
			wt.rt.sub_ver_seq += 1
			// Keep spans canonically sorted by (lz, lx, y_floor)
			slice.sort_by(rb.extra_spans[s][:], proc(a, b: Extra_Span) -> bool {
				if a.lz != b.lz do return a.lz < b.lz
				if a.lx != b.lx do return a.lx < b.lx
				return a.y_floor < b.y_floor
			})
			rb.wet[s] = true
			wt.wet[s] = true
			mark_sync_dirty(wt, 0, s)
			mark_sync_dirty(wt, 1, s)
			water_mark_geom_dirty(wt, inp.cx, inp.cz)
			water_wake(wt, inp.cx, inp.cz, true)
		case .Set_Depth:
			dt := ensure_dyn_tile(wt, rb, s)
			dt.h[k] = inp.depth
			dt.exact_rest = false
			if inp.depth <= WATER_H_DRY do dt.qx[k], dt.qz[k] = 0, 0
			if inp.depth > 0 {
				rb.wet[s] = true
				wt.wet[s] = true
			}
			if rb.gpu_tiles[s] != nil do rb.gpu_tiles[s].valid = false
			mark_gpu_dirty(wt, s)
			wt.rt.wet_mask_changed[s] = true
			mark_sync_dirty(wt, 0, s)
			mark_sync_dirty(wt, 1, s)
			water_mark_geom_dirty(wt, inp.cx, inp.cz)
			water_wake(wt, inp.cx, inp.cz, true)
		}
	}
	clear(&wt.inputs)
}

// ---- SIMD 1st-Order Audusse Hydrostatic Reconstruction + HLL Riemann Solver -----------------

// Capped hydrostatic pressure potential P(h):
//   h <= 2.5: P(h) = 0.5 * g * h^2              -> c = sqrt(g * h)
//   h >  2.5: P(h) = g * 2.5 * (h - 0.5 * 2.5)  -> c = sqrt(g * 2.5) = 4.952 m/s
// Preserves EXACT Lake-at-Rest well-balancing over 20 m steps AND exact CFL stability!
@(private="file")
water_pressure_simd :: #force_inline proc "contextless" (h: #simd[4]f32) -> #simd[4]f32 {
	G    :: #simd[4]f32{WATER_GRAVITY, WATER_GRAVITY, WATER_GRAVITY, WATER_GRAVITY}
	HC   :: #simd[4]f32{WATER_H_EFF_MAX, WATER_H_EFF_MAX, WATER_H_EFF_MAX, WATER_H_EFF_MAX}
	HALF :: #simd[4]f32{0.5, 0.5, 0.5, 0.5}
	p_lo := HALF * G * h * h
	p_hi := G * HC * (h - HALF * HC)
	return simd.select(simd.lanes_le(h, HC), p_lo, p_hi)
}

@(private="file")
water_hll_face_simd :: #force_inline proc "contextless" (
	zL, hL, uL, vL, pL, zR, hR, uR, vR, pR: #simd[4]f32,
) -> (
	fh, fqn, fqt, s_mom_L, s_mom_R: #simd[4]f32,
) {
	ZERO :: #simd[4]f32{0, 0, 0, 0}
	TWO  :: #simd[4]f32{2, 2, 2, 2}
	G    :: #simd[4]f32{WATER_GRAVITY, WATER_GRAVITY, WATER_GRAVITY, WATER_GRAVITY}
	HC   :: #simd[4]f32{WATER_H_EFF_MAX, WATER_H_EFF_MAX, WATER_H_EFF_MAX, WATER_H_EFF_MAX}
	HDRY :: #simd[4]f32{WATER_H_DRY, WATER_H_DRY, WATER_H_DRY, WATER_H_DRY}
	EPS  :: #simd[4]f32{1e-6, 1e-6, 1e-6, 1e-6}
	CAP  :: #simd[4]f32{0.24 / f32(DT_SUB), 0.24 / f32(DT_SUB), 0.24 / f32(DT_SUB), 0.24 / f32(DT_SUB)}

	// Audusse (2004) Hydrostatic Reconstruction
	z_star := simd.max(zL, zR)
	hLs := simd.max(ZERO, zL + hL - z_star)
	hRs := simd.max(ZERO, zR + hR - z_star)

	wetL := simd.lanes_gt(hLs, HDRY)
	wetR := simd.lanes_gt(hRs, HDRY)
	both_dry := simd.lanes_le(simd.max(hLs, hRs), HDRY)

	// Wave celerities strictly capped via h_eff = min(h*, 2.5)
	cL := simd.sqrt(G * simd.min(hLs, HC))
	cR := simd.sqrt(G * simd.min(hRs, HC))

	// Einfeldt / Toro dry-bed wave speed bounds
	sL_ww := simd.min(uL - cL, uR - cR)
	sR_ww := simd.max(uL + cL, uR + cR)
	sL := simd.select(wetL, simd.select(wetR, sL_ww, uL - cL), uR - TWO * cR)
	sR := simd.select(wetR, simd.select(wetL, sR_ww, uR + cR), uL + TWO * cL)

	pLs := water_pressure_simd(hLs)
	pRs := water_pressure_simd(hRs)
	fhL := hLs * uL
	fhR := hRs * uR
	fqL := fhL * uL + pLs
	fqR := fhR * uR + pRs

	denom := simd.max(sR - sL, EPS)
	fh_mid := (sR * fhL - sL * fhR + sL * sR * (hRs - hLs)) / denom
	fq_mid := (sR * fqL - sL * fqR + sL * sR * (fhR - fhL)) / denom

	fh = simd.select(simd.lanes_ge(sL, ZERO), fhL, simd.select(simd.lanes_le(sR, ZERO), fhR, fh_mid))
	fqn = simd.select(simd.lanes_ge(sL, ZERO), fqL, simd.select(simd.lanes_le(sR, ZERO), fqR, fq_mid))

	// Positivity-preserving flux limiter (never drains > 24% of donor cell across one face)
	fh = simd.clamp(fh, -(hR * CAP), hL * CAP)
	fh = simd.select(both_dry, ZERO, fh)
	fqn = simd.select(both_dry, ZERO, fqn)

	// HLLC contact-wave upwind tangential momentum flux (preserves eddies cleanly)
	fqt = fh * simd.select(simd.lanes_ge(fh, ZERO), vL, vR)

	// Well-balanced bed-slope source terms (Audusse 2004): exact cancellation at Lake-at-Rest!
	s_mom_L = pLs - pL
	s_mom_R = pR - pRs
	return
}

// Execute one complete deterministic simulation tick on `bank` (reading `bank`, writing scratch,
// then swapping tiles back into `bank` in O(1) pointer swaps).
@(private="file")
water_exec_tick :: proc(wt: ^Water, bank: ^Water_Bank, use_pool: bool) {
	// 1. Collect active awake chunks with water in 3x3 reach from dense loaded_slots!
	clear(&wt.rt.job_work)
	for si in wt.rt.loaded_slots {
		s := int(si)
		if !bank.awake[s] do continue
		st := wt.rt.static_tiles[s]
		if st == nil do continue
		near := bank.wet[s] || len(bank.extra_spans[s]) > 0
		if !near {
			outer_near: for dz in i32(-1)..=1 do for dx in i32(-1)..=1 {
				ns := water_slot(st.cx + dx, st.cz + dz)
				if !bank.wet[ns] do continue
				nst := wt.rt.static_tiles[ns]
				if nst != nil && nst.cx == st.cx + dx && nst.cz == st.cz + dz {
					near = true
					break outer_near
				}
			}
		}
		if near do append(&wt.rt.job_work, Water_Work_Item{slot = si, cx = st.cx, cz = st.cz})
	}
	slice.sort_by(wt.rt.job_work[:], proc(a, b: Water_Work_Item) -> bool {
		if a.cz != b.cz do return a.cz < b.cz
		return a.cx < b.cx
	})

	// 2. Inject arriving ballistic waterfall parcels due at `bank.tick` (sorted canonically!).
	water_apply_arriving_falls(wt, bank)

	n_work := len(wt.rt.job_work)
	other_bank := 0 if bank == &wt.rt.banks[1] else 1
	if n_work > 0 {
		// Ensure scratch destination tiles exist for every work chunk (deterministically before workers run).
		if len(wt.rt.job_parcels) < n_work do builtin.resize(&wt.rt.job_parcels, n_work)
		if len(wt.rt.job_impulses) < n_work do builtin.resize(&wt.rt.job_impulses, n_work)
		builtin.resize(&wt.rt.job_changed, n_work)
		builtin.resize(&wt.rt.job_fast_rest, n_work)
		builtin.resize(&wt.rt.job_wet_out, n_work)
		builtin.resize(&wt.rt.job_calm_out, n_work)
		builtin.resize(&wt.rt.job_wake_out, n_work)
		builtin.resize(&wt.rt.job_wake_edges, n_work)
		builtin.resize(&wt.rt.job_gpu_dirty, n_work)
		builtin.resize(&wt.rt.job_wet_toggled, n_work)

		for item, idx in wt.rt.job_work {
			s := int(item.slot)
			if wt.rt.scratch_tiles[s] == nil do wt.rt.scratch_tiles[s] = alloc_dyn_tile(wt)
			if wt.rt.scratch_gpu[s] == nil do wt.rt.scratch_gpu[s] = alloc_gpu_tile(wt)
			wt.rt.scratch_gpu[s].valid = false
			clear(&wt.rt.job_parcels[idx])
			clear(&wt.rt.job_impulses[idx])
			wt.rt.job_changed[idx] = false
			wt.rt.job_fast_rest[idx] = false
			wt.rt.job_wet_out[idx] = false
			wt.rt.job_calm_out[idx] = false
			wt.rt.job_wake_out[idx] = false
			wt.rt.job_wake_edges[idx] = 0
			wt.rt.job_gpu_dirty[idx] = false
			wt.rt.job_wet_toggled[idx] = false
		}

		// 3. Parallel or single-threaded gather-only SWE pass over `job_work` with strict condvar barrier.
		if use_pool && wt.num_threads > 1 && n_work >= 4 {
			sync.lock(&wt.rt.pool_mutex)
			wt.rt.job_kind = .SWE
			wt.rt.job_src = bank
			wt.rt.job_dst = bank
			wt.rt.job_n_work = n_work
			wt.rt.job_next = 0
			wt.rt.job_active_workers = wt.num_threads - 1
			wt.rt.job_gen += 1
			sync.unlock(&wt.rt.pool_mutex)
			sync.cond_broadcast(&wt.rt.worker_wake)

			// Calling/driver thread participates as worker 0!
			water_run_worker_chunks(wt, bank, bank, n_work, 0)

			// Strict completion barrier: wait until EVERY helper has exited water_run_worker_chunks!
			sync.lock(&wt.rt.pool_mutex)
			for wt.rt.job_active_workers > 0 do sync.cond_wait(&wt.rt.workers_done_cond, &wt.rt.pool_mutex)
			sync.unlock(&wt.rt.pool_mutex)
		} else {
			halo := &wt.rt.halos[0]
			for idx in 0..<n_work {
				water_step_chunk_simd(wt, bank, bank, idx, halo)
			}
		}

		// 4. Commit scratch tiles into `bank` via O(1) pointer swap & merge parcels in canonical order!
		for item, idx in wt.rt.job_work {
			s := int(item.slot)
			if wt.rt.job_fast_rest[idx] {
				// Exact Lake-at-Rest: zero change, put tile straight to sleep without touching memory.
				bank.awake[s] = false
				bank.calm_flags[s] = true
				append(&bank.changed_slots, item.slot)
				continue
			}
			was_wet := bank.wet[s]
			if wt.rt.job_wet_out[idx] {
				old := bank.tiles[s]
				bank.tiles[s] = wt.rt.scratch_tiles[s]
				wt.rt.scratch_tiles[s] = old
				if wt.rt.scratch_gpu[s] != nil && wt.rt.scratch_gpu[s].valid {
					old_g := bank.gpu_tiles[s]
					bank.gpu_tiles[s] = wt.rt.scratch_gpu[s]
					wt.rt.scratch_gpu[s] = old_g
				} else if bank.gpu_tiles[s] != nil {
					bank.gpu_tiles[s].valid = false
				}
			} else {
				if bank.tiles[s] != nil {
					free_dyn_tile(wt, bank.tiles[s])
					bank.tiles[s] = nil
				}
				if bank.gpu_tiles[s] != nil {
					free_gpu_tile(wt, bank.gpu_tiles[s])
					bank.gpu_tiles[s] = nil
				}
			}
			bank.wet[s] = wt.rt.job_wet_out[idx]
			calm_changed := bank.calm_flags[s] != wt.rt.job_calm_out[idx]
			bank.calm_flags[s] = wt.rt.job_calm_out[idx]
			bank.awake[s] = wt.rt.job_wake_out[idx]
			bank.wake_edges[s] |= wt.rt.job_wake_edges[idx]
			if wt.rt.job_gpu_dirty[idx] || calm_changed || was_wet != bank.wet[s] {
				bank.slot_gpu_dirty[s] = true
				if calm_changed || was_wet != bank.wet[s] {
					water_mark_geom_dirty(wt, item.cx, item.cz)
				} else {
					water_mark_geom_dirty_edges(wt, item.cx, item.cz, wt.rt.job_wake_edges[idx])
				}
			}
			if wt.rt.job_wet_toggled[idx] || was_wet != bank.wet[s] {
				bank.slot_wet_toggled[s] = true
			}
			if wt.rt.job_changed[idx] || wt.rt.job_wake_out[idx] || bank.slot_gpu_dirty[s] || wt.refresh[s] || !bank.awake[s] {
				if wt.rt.job_changed[idx] || wt.rt.job_wake_out[idx] || bank.slot_gpu_dirty[s] || wt.refresh[s] {
					mark_sync_dirty(wt, other_bank, s)
				}
				append(&bank.changed_slots, item.slot)
			}
			// Merge waterfall lip parcels in canonical sorted chunk order
			for p in wt.rt.job_parcels[idx] {
				if len(bank.falls_queue) == 0 || p.arrive_tick < bank.min_fall_tick do bank.min_fall_tick = p.arrive_tick
				append(&bank.falls_queue, p)
				water_record_fall_lip_flow(bank, p.lip_x, p.lip_z, p.volume/f32(DT_SUB))
			}
			// Push wake/impact impulses
			for imp in wt.rt.job_impulses[idx] {
				append(&bank.impacts, imp)
			}
		}
		// Edge-only neighbor waking for subsequent ticks inside this batch.
		for item, idx in wt.rt.job_work {
			if wt.rt.job_wake_out[idx] && wt.rt.job_wake_edges[idx] != 0 {
				water_wake_edges(wt, bank, item.cx, item.cz, wt.rt.job_wake_edges[idx], false)
			}
		}
	}

	// 5. Decay waterfall lip trackers so dammed waterfalls visibly drop to 0 discharge!
	water_decay_fall_trackers(bank)

	// 6. Tier 2: 2.5D Multi-Layer Underground Spans & Preissmann Slot (M_p = 3 local sub-cycling) + Darcy Seepage.
	water_step_extra_spans(wt, bank)

	// 7. Tier 2: Step Lagrangian floating debris / supply particles.
	water_step_floating(wt, bank)

	// Deduplicate changed_slots in canonical sorted order
	if len(bank.changed_slots) > 1 {
		slice.sort(bank.changed_slots[:])
		w_idx := 1
		for r_idx in 1..<len(bank.changed_slots) {
			if bank.changed_slots[r_idx] != bank.changed_slots[w_idx - 1] {
				bank.changed_slots[w_idx] = bank.changed_slots[r_idx]
				w_idx += 1
			}
		}
		builtin.resize(&bank.changed_slots, w_idx)
	}

	bank.tick += 1
}

// Compute SWE update for one 32x32 chunk using its private 34x34 halo and 4-wide `#simd[4]f32`.
@(private="file")
water_step_chunk_simd :: proc(wt: ^Water, src, _dst: ^Water_Bank, work_idx: int, halo: ^Water_Halo) #no_bounds_check {
	load4 :: #force_inline proc "contextless" (p: ^f32) -> #simd[4]f32 {
		return intrinsics.unaligned_load((^#simd[4]f32)(p))
	}
	store4 :: #force_inline proc "contextless" (p: ^f32, v: #simd[4]f32) {
		intrinsics.unaligned_store((^#simd[4]f32)(p), v)
	}
	ZERO :: #simd[4]f32{0, 0, 0, 0}

	item := wt.rt.job_work[work_idx]
	s := int(item.slot)
	cx, cz := item.cx, item.cz
	st := wt.rt.static_tiles[s]
	dst_tile := wt.rt.scratch_tiles[s]

	// Hoist all 8 neighbor tile pointers once outside loops (eliminates 1,156 water_slot lookups/chunk!).
	get_nb :: #force_inline proc(wt: ^Water, src: ^Water_Bank, ncx, ncz: i32) -> (^Water_Static_Tile, ^Water_Dyn_Tile) {
		ns := water_slot(ncx, ncz)
		nst := wt.rt.static_tiles[ns]
		if nst != nil && nst.cx == ncx && nst.cz == ncz {
			return nst, src.tiles[ns]
		}
		return nil, nil
	}
	st_w, dt_w := get_nb(wt, src, cx - 1, cz)
	st_e, dt_e := get_nb(wt, src, cx + 1, cz)
	st_n, dt_n := get_nb(wt, src, cx, cz - 1)
	st_s, dt_s := get_nb(wt, src, cx, cz + 1)
	dt_self := src.tiles[s]
	swash_on := wt.coastal_swash_enabled && st.has_swash

	// Exact Lake-at-Rest 15ns fast-skip: calm deep open sea surrounded by calm deep open sea (or unloaded sea rim)
	// mathematically produces identically zero flux & zero change on every cell!
	if st.all_deep_sea && !swash_on && dt_self != nil && dt_self.exact_rest {
		nb_rest :: #force_inline proc(nst: ^Water_Static_Tile, ndt: ^Water_Dyn_Tile) -> bool {
			return nst == nil || (nst.all_deep_sea && ndt != nil && ndt.exact_rest)
		}
		if nb_rest(st_w, dt_w) && nb_rest(st_e, dt_e) && nb_rest(st_n, dt_n) && nb_rest(st_s, dt_s) {
			wt.rt.job_fast_rest[work_idx] = true
			wt.rt.job_wet_out[work_idx] = true
			wt.rt.job_calm_out[work_idx] = true
			return
		}
	}

	st_nw, dt_nw := get_nb(wt, src, cx - 1, cz - 1)
	st_ne, dt_ne := get_nb(wt, src, cx + 1, cz - 1)
	st_sw, dt_sw := get_nb(wt, src, cx - 1, cz + 1)
	st_se, dt_se := get_nb(wt, src, cx + 1, cz + 1)

	unloaded_w := st_w == nil
	unloaded_e := st_e == nil
	unloaded_n := st_n == nil
	unloaded_s := st_s == nil
	has_unloaded_rim := unloaded_w || unloaded_e || unloaded_n || unloaded_s

	// Track whether ANY cell in the 34x34 halo has non-zero foam/turbidity so foamless tiles skip foam copy & advection!
	halo_has_foam := (dt_self != nil && dt_self.has_foam) ||
	                 (dt_w != nil && dt_w.has_foam) || (dt_e != nil && dt_e.has_foam) ||
	                 (dt_n != nil && dt_n.has_foam) || (dt_s != nil && dt_s.has_foam)

	// Helper to write a single border/corner halo cell from neighbor or mirrored rim ghost.
	fill_border_cell :: #force_inline proc(
		halo: ^Water_Halo, idx: int,
		nst: ^Water_Static_Tile, ndt: ^Water_Dyn_Tile, nlk: int,
		st: ^Water_Static_Tile, ik: int, copy_ft: bool,
	) -> bool #no_bounds_check {
		if nst != nil {
			halo.z[idx] = nst.floor[nlk]
			if ndt != nil {
				hv := ndt.h[nlk]
				halo.h[idx] = hv
				halo.qx[idx] = ndt.qx[nlk]
				halo.qz[idx] = ndt.qz[nlk]
				if copy_ft {
					halo.foam[idx] = ndt.foam[nlk]
					halo.turb[idx] = ndt.turb[nlk]
				}
				return hv > WATER_H_DRY
			} else {
				halo.h[idx], halo.qx[idx], halo.qz[idx] = 0, 0, 0
				if copy_ft do halo.foam[idx], halo.turb[idx] = 0, 0
				return false
			}
		} else {
			fl := st.floor[ik]
			hd := st.hold[ik]
			f := st.flags[ik]
			if f & WF_SEA != 0 {
				h0 := max(SEA_SURFACE - fl, 0)
				halo.z[idx] = fl
				halo.h[idx] = h0
				halo.qx[idx], halo.qz[idx] = 0, 0
				if copy_ft do halo.foam[idx], halo.turb[idx] = 0, 0
				return h0 > WATER_H_DRY
			} else if hd > fl && (f & WF_STILL == 0) {
				h0 := max(hd - fl, 0)
				vx, vz := st.init_vx[ik], st.init_vz[ik]
				halo.z[idx] = fl
				halo.h[idx] = h0
				halo.qx[idx] = h0 * vx
				halo.qz[idx] = h0 * vz
				if copy_ft do halo.foam[idx], halo.turb[idx] = 0, 0
				return h0 > WATER_H_DRY
			} else {
				halo.z[idx] = WALL
				halo.h[idx], halo.qx[idx], halo.qz[idx] = 0, 0, 0
				if copy_ft do halo.foam[idx], halo.turb[idx] = 0, 0
				return false
			}
		}
	}

	// ---- Fast 34x34 Halo Copy + Per-Row 34-bit Wet Bitmask ----
	wet_mask: [CHUNK + 2]u64
	// Top border row (hz = 0)
	{
		m := u64(0)
		if fill_border_cell(halo, 0, st_nw, dt_nw, water_local(CHUNK - 1, CHUNK - 1), st, water_local(0, 0), halo_has_foam) do m |= 1
		for lx in 0..<CHUNK {
			if fill_border_cell(halo, 1 + lx, st_n, dt_n, water_local(i32(lx), CHUNK - 1), st, water_local(i32(lx), 0), halo_has_foam) {
				m |= u64(1) << u32(1 + lx)
			}
		}
		if fill_border_cell(halo, 33, st_ne, dt_ne, water_local(0, CHUNK - 1), st, water_local(CHUNK - 1, 0), halo_has_foam) do m |= u64(1) << 33
		wet_mask[0] = m
		for px in CHUNK + 2..<H_STRIDE {
			halo.z[px] = WALL
			halo.h[px], halo.qx[px], halo.qz[px], halo.u[px], halo.v[px], halo.p[px] = 0, 0, 0, 0, 0, 0
		}
	}

	// Interior 32 rows (hz = 1..32)
	for lz in 0..<CHUNK {
		row_off := (lz + 1) * H_STRIDE
		k0 := lz * CHUNK
		m := u64(0)
		if fill_border_cell(halo, row_off, st_w, dt_w, water_local(CHUNK - 1, i32(lz)), st, k0, halo_has_foam) do m |= 1
		copy(halo.z[row_off + 1:row_off + 33], st.floor[k0:k0 + CHUNK])
		if dt_self != nil {
			copy(halo.h[row_off + 1:row_off + 33], dt_self.h[k0:k0 + CHUNK])
			copy(halo.qx[row_off + 1:row_off + 33], dt_self.qx[k0:k0 + CHUNK])
			copy(halo.qz[row_off + 1:row_off + 33], dt_self.qz[k0:k0 + CHUNK])
			if halo_has_foam {
				if dt_self.has_foam {
					copy(halo.foam[row_off + 1:row_off + 33], dt_self.foam[k0:k0 + CHUNK])
					copy(halo.turb[row_off + 1:row_off + 33], dt_self.turb[k0:k0 + CHUNK])
				} else {
					slice.zero(halo.foam[row_off + 1:row_off + 33])
					slice.zero(halo.turb[row_off + 1:row_off + 33])
				}
			}
			for lx in 0..<CHUNK {
				if dt_self.h[k0 + lx] > WATER_H_DRY do m |= u64(1) << u32(1 + lx)
			}
		} else {
			slice.zero(halo.h[row_off + 1:row_off + 33])
			slice.zero(halo.qx[row_off + 1:row_off + 33])
			slice.zero(halo.qz[row_off + 1:row_off + 33])
			if halo_has_foam {
				slice.zero(halo.foam[row_off + 1:row_off + 33])
				slice.zero(halo.turb[row_off + 1:row_off + 33])
			}
		}
		if fill_border_cell(halo, row_off + 33, st_e, dt_e, water_local(0, i32(lz)), st, k0 + CHUNK - 1, halo_has_foam) do m |= u64(1) << 33
		wet_mask[lz + 1] = m
		for px in CHUNK + 2..<H_STRIDE {
			idx := row_off + px
			halo.z[idx] = WALL
			halo.h[idx], halo.qx[idx], halo.qz[idx], halo.u[idx], halo.v[idx], halo.p[idx] = 0, 0, 0, 0, 0, 0
		}
	}

	// Bottom border row (hz = 33)
	{
		bot_off := (CHUNK + 1) * H_STRIDE
		m := u64(0)
		if fill_border_cell(halo, bot_off, st_sw, dt_sw, water_local(CHUNK - 1, 0), st, water_local(0, CHUNK - 1), halo_has_foam) do m |= 1
		for lx in 0..<CHUNK {
			if fill_border_cell(halo, bot_off + 1 + lx, st_s, dt_s, water_local(i32(lx), 0), st, water_local(i32(lx), CHUNK - 1), halo_has_foam) {
				m |= u64(1) << u32(1 + lx)
			}
		}
		if fill_border_cell(halo, bot_off + 33, st_se, dt_se, water_local(0, 0), st, water_local(CHUNK - 1, CHUNK - 1), halo_has_foam) do m |= u64(1) << 33
		wet_mask[CHUNK + 1] = m
		for px in CHUNK + 2..<H_STRIDE {
			idx := bot_off + px
			halo.z[idx] = WALL
			halo.h[idx], halo.qx[idx], halo.qz[idx], halo.u[idx], halo.v[idx], halo.p[idx] = 0, 0, 0, 0, 0, 0
		}
	}

	// ---- Desingularized Velocities (u, v) + Precomputed Hydrostatic Pressure p(h) in 4-wide SIMD ----
	{
		HDRY  :: #simd[4]f32{WATER_H_DRY, WATER_H_DRY, WATER_H_DRY, WATER_H_DRY}
		HTHIN :: #simd[4]f32{0.02, 0.02, 0.02, 0.02}
		EPS2  :: #simd[4]f32{2.5e-5, 2.5e-5, 2.5e-5, 2.5e-5}
		UMAX  :: #simd[4]f32{WATER_U_MAX, WATER_U_MAX, WATER_U_MAX, WATER_U_MAX}
		UEPS  :: #simd[4]f32{1e-6, 1e-6, 1e-6, 1e-6}
		ONE   :: #simd[4]f32{1, 1, 1, 1}
		for hz in 0..<CHUNK + 2 {
			row := hz * H_STRIDE
			wm := wet_mask[hz]
			if wm == 0 {
				slice.zero(halo.u[row:row + CHUNK + 2])
				slice.zero(halo.v[row:row + CHUNK + 2])
				slice.zero(halo.p[row:row + CHUNK + 2])
				continue
			}
			for hx := 0; hx < CHUNK + 2; hx += 4 {
				off := row + hx
				if ((wm >> u32(hx)) & 0xF) == 0 {
					store4(&halo.u[off], ZERO)
					store4(&halo.v[off], ZERO)
					store4(&halo.p[off], ZERO)
					continue
				}
				h := load4(&halo.h[off])
				qx := load4(&halo.qx[off])
				qz := load4(&halo.qz[off])
				wet := simd.lanes_gt(h, HDRY)
				denom := simd.select(simd.lanes_ge(h, HTHIN), h, (h*h + EPS2) / simd.max(h, HDRY))
				u := simd.select(wet, qx / denom, ZERO)
				v := simd.select(wet, qz / denom, ZERO)
				spd := simd.sqrt(u*u + v*v)
				scale := simd.min(ONE, UMAX / simd.max(spd, UEPS))
				store4(&halo.u[off], u * scale)
				store4(&halo.v[off], v * scale)
				store4(&halo.p[off], simd.select(wet, water_pressure_simd(h), ZERO))
			}
		}
	}

	// Sparse waterfall cut bitmasks (zeroed lazily ONLY when a waterfall drop actually cuts a face!)
	has_fall_cut := false
	fall_zero_xL: [CHUNK]u64 = ---
	fall_zero_xR: [CHUNK]u64 = ---
	fall_zero_zL: [CHUNK + 1]u32 = ---
	fall_zero_zR: [CHUNK + 1]u32 = ---
	init_fall_cut :: #force_inline proc(flag: ^bool, xL, xR: ^[CHUNK]u64, zL, zR: ^[CHUNK + 1]u32) {
		if !flag^ {
			flag^ = true
			xL^, xR^, zL^, zR^ = {}, {}, {}, {}
		}
	}

	// ---- Pass 1a: X-Face HLL Fluxes (lz = 0..31, ix = 0..32 in uniform 4-wide SIMD) ----
	x_row_active: [CHUNK]u64
	for lz in 0..<CHUNK {
		ws := wet_mask[lz + 1]
		xm := ws | (ws >> 1)
		x_row_active[lz] = xm
		if xm == 0 do continue
		h_row := (lz + 1) * H_STRIDE
		f_row := lz * H_STRIDE
		for ix := 0; ix <= CHUNK; ix += 4 {
			fo := f_row + ix
			if ((xm >> u32(ix)) & 0xF) == 0 {
				store4(&halo.fx_h[fo], ZERO)
				store4(&halo.fx_qn[fo], ZERO)
				store4(&halo.fx_qt[fo], ZERO)
				store4(&halo.sx_L[fo], ZERO)
				store4(&halo.sx_R[fo], ZERO)
				continue
			}
			oL := h_row + ix
			oR := oL + 1
			zL := load4(&halo.z[oL])
			hL := load4(&halo.h[oL])
			uL := load4(&halo.u[oL])
			vL := load4(&halo.v[oL])
			pL := load4(&halo.p[oL])
			zR := load4(&halo.z[oR])
			hR := load4(&halo.h[oR])
			uR := load4(&halo.u[oR])
			vR := load4(&halo.v[oR])
			pR := load4(&halo.p[oR])

			fh, fqn, fqt, smL, smR := water_hll_face_simd(zL, hL, uL, vL, pL, zR, hR, uR, vR, pR)

			store4(&halo.fx_h[fo], fh)
			store4(&halo.fx_qn[fo], fqn)
			store4(&halo.fx_qt[fo], fqt)
			store4(&halo.sx_L[fo], smL)
			store4(&halo.sx_R[fo], smR)

			// Gate scalar waterfall lip-to-pool checks on tile steepness & SIMD max(|zL - zR|) > FALL_DROP_MIN!
			if (st.has_steep_drop || ix == 0 || ix == CHUNK) && simd.reduce_max(simd.abs(zL - zR)) > FALL_DROP_MIN {
				lanes := min(4, (CHUNK + 1) - ix)
				for lane in 0..<lanes {
					e := ix + lane
					fhv := halo.fx_h[f_row + e]
					z_l, h_l := halo.z[oL + lane], halo.h[oL + lane]
					z_r, h_r := halo.z[oR + lane], halo.h[oR + lane]
					if z_l < WALL*0.5 && z_r < WALL*0.5 {
						if z_l - z_r > FALL_DROP_MIN && (z_r + h_r) < z_l - 0.5 && h_l > WATER_H_DRY && fhv > 0 {
							init_fall_cut(&has_fall_cut, &fall_zero_xL, &fall_zero_xR, &fall_zero_zL, &fall_zero_zR)
							fall_zero_xR[lz] |= u64(1) << u32(e)
							if e >= 1 && e <= CHUNK {
								drop_h := max((z_l + h_l) - max(z_r + h_r, z_r), FALL_DROP_MIN)
								tau := math.sqrt(2*drop_h/WATER_GRAVITY)
								u_lip := clamp(max(halo.u[oL + lane], 0.5), 0.5, WATER_U_MAX)
								reach := i32(math.round(clamp(u_lip*tau, 1.0, 12.0)))
								lip_wx, lip_wz := cx*CHUNK + i32(e - 1), cz*CHUNK + i32(lz)
								ticks := max(u64(1), u64(math.round(f64(tau)/DT_SUB)))
								append(&wt.rt.job_parcels[work_idx], Fall_Parcel{
									arrive_tick  = src.tick + ticks,
									land_x       = lip_wx + reach,
									land_z       = lip_wz,
									lip_x        = lip_wx,
									lip_z        = lip_wz,
									volume       = fhv * f32(DT_SUB),
									dir_x        = 1,
									dir_z        = 0,
									impact_speed = math.sqrt(2*WATER_GRAVITY*drop_h),
								})
							}
						} else if z_r - z_l > FALL_DROP_MIN && (z_l + h_l) < z_r - 0.5 && h_r > WATER_H_DRY && fhv < 0 {
							init_fall_cut(&has_fall_cut, &fall_zero_xL, &fall_zero_xR, &fall_zero_zL, &fall_zero_zR)
							fall_zero_xL[lz] |= u64(1) << u32(e)
							if e < CHUNK {
								drop_h := max((z_r + h_r) - max(z_l + h_l, z_l), FALL_DROP_MIN)
								tau := math.sqrt(2*drop_h/WATER_GRAVITY)
								u_lip := clamp(max(-halo.u[oR + lane], 0.5), 0.5, WATER_U_MAX)
								reach := i32(math.round(clamp(u_lip*tau, 1.0, 12.0)))
								lip_wx, lip_wz := cx*CHUNK + i32(e), cz*CHUNK + i32(lz)
								ticks := max(u64(1), u64(math.round(f64(tau)/DT_SUB)))
								append(&wt.rt.job_parcels[work_idx], Fall_Parcel{
									arrive_tick  = src.tick + ticks,
									land_x       = lip_wx - reach,
									land_z       = lip_wz,
									lip_x        = lip_wx,
									lip_z        = lip_wz,
									volume       = (-fhv) * f32(DT_SUB),
									dir_x        = -1,
									dir_z        = 0,
									impact_speed = math.sqrt(2*WATER_GRAVITY*drop_h),
								})
							}
						}
					}
				}
			}
		}
	}

	// ---- Pass 1b: Z-Face HLL Fluxes (iz = 0..32, lx = 0..31 in exact 8 x 4-wide SIMD) ----
	z_row_active: [CHUNK + 1]u32
	for iz in 0..=CHUNK {
		zm := u32(((wet_mask[iz] | wet_mask[iz + 1]) >> 1) & 0xFFFF_FFFF)
		z_row_active[iz] = zm
		if zm == 0 do continue
		rL := iz * H_STRIDE + 1
		rR := (iz + 1) * H_STRIDE + 1
		f_row := iz * CHUNK
		for lx := 0; lx < CHUNK; lx += 4 {
			fo := f_row + lx
			if ((zm >> u32(lx)) & 0xF) == 0 {
				store4(&halo.fz_h[fo], ZERO)
				store4(&halo.fz_qn[fo], ZERO)
				store4(&halo.fz_qt[fo], ZERO)
				store4(&halo.sz_L[fo], ZERO)
				store4(&halo.sz_R[fo], ZERO)
				continue
			}
			oL := rL + lx
			oR := rR + lx
			zL := load4(&halo.z[oL])
			hL := load4(&halo.h[oL])
			nL := load4(&halo.v[oL])
			tL := load4(&halo.u[oL])
			pL := load4(&halo.p[oL])
			zR := load4(&halo.z[oR])
			hR := load4(&halo.h[oR])
			nR := load4(&halo.v[oR])
			tR := load4(&halo.u[oR])
			pR := load4(&halo.p[oR])

			fh, fqn, fqt, smL, smR := water_hll_face_simd(zL, hL, nL, tL, pL, zR, hR, nR, tR, pR)

			store4(&halo.fz_h[fo], fh)
			store4(&halo.fz_qn[fo], fqn)
			store4(&halo.fz_qt[fo], fqt)
			store4(&halo.sz_L[fo], smL)
			store4(&halo.sz_R[fo], smR)

			if (st.has_steep_drop || iz == 0 || iz == CHUNK) && simd.reduce_max(simd.abs(zL - zR)) > FALL_DROP_MIN {
				for lane in 0..<4 {
					col := lx + lane
					fhv := halo.fz_h[f_row + col]
					z_l, h_l := halo.z[oL + lane], halo.h[oL + lane]
					z_r, h_r := halo.z[oR + lane], halo.h[oR + lane]
					if z_l < WALL*0.5 && z_r < WALL*0.5 {
						if z_l - z_r > FALL_DROP_MIN && (z_r + h_r) < z_l - 0.5 && h_l > WATER_H_DRY && fhv > 0 {
							init_fall_cut(&has_fall_cut, &fall_zero_xL, &fall_zero_xR, &fall_zero_zL, &fall_zero_zR)
							fall_zero_zR[iz] |= u32(1) << u32(col)
							if iz >= 1 && iz <= CHUNK {
								drop_h := max((z_l + h_l) - max(z_r + h_r, z_r), FALL_DROP_MIN)
								tau := math.sqrt(2*drop_h/WATER_GRAVITY)
								u_lip := clamp(max(halo.v[oL + lane], 0.5), 0.5, WATER_U_MAX)
								reach := i32(math.round(clamp(u_lip*tau, 1.0, 12.0)))
								lip_wx, lip_wz := cx*CHUNK + i32(col), cz*CHUNK + i32(iz - 1)
								ticks := max(u64(1), u64(math.round(f64(tau)/DT_SUB)))
								append(&wt.rt.job_parcels[work_idx], Fall_Parcel{
									arrive_tick  = src.tick + ticks,
									land_x       = lip_wx,
									land_z       = lip_wz + reach,
									lip_x        = lip_wx,
									lip_z        = lip_wz,
									volume       = fhv * f32(DT_SUB),
									dir_x        = 0,
									dir_z        = 1,
									impact_speed = math.sqrt(2*WATER_GRAVITY*drop_h),
								})
							}
						} else if z_r - z_l > FALL_DROP_MIN && (z_l + h_l) < z_r - 0.5 && h_r > WATER_H_DRY && fhv < 0 {
							init_fall_cut(&has_fall_cut, &fall_zero_xL, &fall_zero_xR, &fall_zero_zL, &fall_zero_zR)
							fall_zero_zL[iz] |= u32(1) << u32(col)
							if iz < CHUNK {
								drop_h := max((z_r + h_r) - max(z_l + h_l, z_l), FALL_DROP_MIN)
								tau := math.sqrt(2*drop_h/WATER_GRAVITY)
								u_lip := clamp(max(-halo.v[oR + lane], 0.5), 0.5, WATER_U_MAX)
								reach := i32(math.round(clamp(u_lip*tau, 1.0, 12.0)))
								lip_wx, lip_wz := cx*CHUNK + i32(col), cz*CHUNK + i32(iz)
								ticks := max(u64(1), u64(math.round(f64(tau)/DT_SUB)))
								append(&wt.rt.job_parcels[work_idx], Fall_Parcel{
									arrive_tick  = src.tick + ticks,
									land_x       = lip_wx,
									land_z       = lip_wz - reach,
									lip_x        = lip_wx,
									lip_z        = lip_wz,
									volume       = (-fhv) * f32(DT_SUB),
									dir_x        = 0,
									dir_z        = -1,
									impact_speed = math.sqrt(2*WATER_GRAVITY*drop_h),
								})
							}
						}
					}
				}
			}
		}
	}

	// ---- Pass 2: Canonical `(-x, +x, -z, +z)` Reduction, Vorticity, Manning & D7 Boundaries ----
	dt_f := f32(DT_SUB)
	t_sim := f64(src.tick) * DT_SUB
	swell_k := f32(math.TAU) / max(wt.swell_wavelength, 4.0)
	swell_phase1 := f32(math.mod(t_sim * (math.TAU / max(f64(wt.swell_period), 1.0)), math.TAU))
	swell_phase2 := f32(math.mod(t_sim * (math.TAU / max(f64(wt.swell_period)*0.71, 1.0)), math.TAU))
	foam_decay := math.exp(-dt_f / 3.5)
	turb_decay := math.exp(-dt_f / 18.0)

	max_dh := f32(0)
	max_dq := f32(0)
	max_df := f32(0)
	any_wet := false
	any_foam := false
	all_calm := st.all_deep_sea
	exact_rest := st.all_deep_sea && !swash_on
	clear_ft := dst_tile.has_foam
	wake_edges: u8 = 0
	wet_toggled := false

	DT_V   :: #simd[4]f32{f32(DT_SUB), f32(DT_SUB), f32(DT_SUB), f32(DT_SUB)}
	ONE    :: #simd[4]f32{1, 1, 1, 1}
	HDRY   :: #simd[4]f32{WATER_H_DRY, WATER_H_DRY, WATER_H_DRY, WATER_H_DRY}
	HFLOOR :: #simd[4]f32{0.05, 0.05, 0.05, 0.05}
	GN2    :: #simd[4]f32{WATER_GRAVITY * MANNING_N * MANNING_N, WATER_GRAVITY * MANNING_N * MANNING_N, WATER_GRAVITY * MANNING_N * MANNING_N, WATER_GRAVITY * MANNING_N * MANNING_N}
	UMAX   :: #simd[4]f32{WATER_U_MAX, WATER_U_MAX, WATER_U_MAX, WATER_U_MAX}
	UEPS   :: #simd[4]f32{1e-6, 1e-6, 1e-6, 1e-6}

	mask4_zero :: #force_inline proc "contextless" (v: #simd[4]f32, bits: u32) -> #simd[4]f32 {
		if bits == 0 do return v
		m := #simd[4]u32{
			0xFFFF_FFFF if (bits & 1) != 0 else 0,
			0xFFFF_FFFF if (bits & 2) != 0 else 0,
			0xFFFF_FFFF if (bits & 4) != 0 else 0,
			0xFFFF_FFFF if (bits & 8) != 0 else 0,
		}
		return simd.select(m, #simd[4]f32{0, 0, 0, 0}, v)
	}

	for lz in 0..<CHUNK {
		cell_row := lz * CHUNK
		xm := x_row_active[lz]
		zmn := z_row_active[lz]
		zms := z_row_active[lz + 1]
		ws := wet_mask[lz + 1]
		p2_mask := u32(((ws | (ws >> 1) | (ws << 1) | wet_mask[lz] | wet_mask[lz + 2]) >> 1) & 0xFFFF_FFFF) | st.standing_rows[lz]
		if p2_mask == 0 {
			slice.zero(dst_tile.h[cell_row:cell_row + CHUNK])
			slice.zero(dst_tile.qx[cell_row:cell_row + CHUNK])
			slice.zero(dst_tile.qz[cell_row:cell_row + CHUNK])
			if clear_ft {
				slice.zero(dst_tile.foam[cell_row:cell_row + CHUNK])
				slice.zero(dst_tile.turb[cell_row:cell_row + CHUNK])
			}
			all_calm = false
			exact_rest = false
			continue
		}

		h_row := (lz + 1) * H_STRIDE
		fx_row := lz * H_STRIDE
		fz_n := lz * CHUNK
		fz_s := (lz + 1) * CHUNK

		d_rim_z := i32(4)
		if has_unloaded_rim {
			if unloaded_n do d_rim_z = min(d_rim_z, i32(lz))
			if unloaded_s do d_rim_z = min(d_rim_z, i32(CHUNK - 1 - lz))
		}

		for lx := 0; lx < CHUNK; lx += 4 {
			k4 := cell_row + lx
			if ((p2_mask >> u32(lx)) & 0xF) == 0 {
				store4(&dst_tile.h[k4], ZERO)
				store4(&dst_tile.qx[k4], ZERO)
				store4(&dst_tile.qz[k4], ZERO)
				if clear_ft {
					store4(&dst_tile.foam[k4], ZERO)
					store4(&dst_tile.turb[k4], ZERO)
				}
				all_calm = false
				exact_rest = false
				continue
			}

			ho := h_row + 1 + lx
			fxo := fx_row + lx
			fzn := fz_n + lx
			fzs := fz_s + lx

			h0 := load4(&halo.h[ho])
			qx0 := load4(&halo.qx[ho])
			qz0 := load4(&halo.qz[ho])

			// Exact canonical reduction order: (-x) then (+x) then (-z) then (+z)
			fh_w, fh_e, fqx_w, fqx_e, fqz_w, fqz_e := ZERO, ZERO, ZERO, ZERO, ZERO, ZERO
			if xm != 0 {
				fh_w = load4(&halo.fx_h[fxo])
				fh_e = load4(&halo.fx_h[fxo + 1])
				fxqn_w := load4(&halo.fx_qn[fxo])
				fxqn_e := load4(&halo.fx_qn[fxo + 1])
				fxqt_w := load4(&halo.fx_qt[fxo])
				fxqt_e := load4(&halo.fx_qt[fxo + 1])
				if has_fall_cut {
					bw := u32((fall_zero_xR[lz] >> u32(lx)) & 0xF)
					be := u32((fall_zero_xL[lz] >> u32(lx + 1)) & 0xF)
					if bw != 0 {
						fh_w = mask4_zero(fh_w, bw)
						fxqn_w = mask4_zero(fxqn_w, bw)
						fxqt_w = mask4_zero(fxqt_w, bw)
					}
					if be != 0 {
						fh_e = mask4_zero(fh_e, be)
						fxqn_e = mask4_zero(fxqn_e, be)
						fxqt_e = mask4_zero(fxqt_e, be)
					}
				}
				fqx_w = fxqn_w + load4(&halo.sx_R[fxo])
				fqx_e = -fxqn_e + load4(&halo.sx_L[fxo + 1])
				fqz_w = fxqt_w
				fqz_e = -fxqt_e
			}

			fh_n, fqx_n, fqz_n := ZERO, ZERO, ZERO
			if zmn != 0 {
				fh_n = load4(&halo.fz_h[fzn])
				fzqn_n := load4(&halo.fz_qn[fzn])
				fzqt_n := load4(&halo.fz_qt[fzn])
				if has_fall_cut {
					bn := (fall_zero_zR[lz] >> u32(lx)) & 0xF
					if bn != 0 {
						fh_n = mask4_zero(fh_n, bn)
						fzqn_n = mask4_zero(fzqn_n, bn)
						fzqt_n = mask4_zero(fzqt_n, bn)
					}
				}
				fqx_n = fzqt_n
				fqz_n = fzqn_n + load4(&halo.sz_R[fzn])
			}

			fh_s, fqx_s, fqz_s := ZERO, ZERO, ZERO
			if zms != 0 {
				fh_s = load4(&halo.fz_h[fzs])
				fzqn_s := load4(&halo.fz_qn[fzs])
				fzqt_s := load4(&halo.fz_qt[fzs])
				if has_fall_cut {
					bs := (fall_zero_zL[lz + 1] >> u32(lx)) & 0xF
					if bs != 0 {
						fh_s = mask4_zero(fh_s, bs)
						fzqn_s = mask4_zero(fzqn_s, bs)
						fzqt_s = mask4_zero(fzqt_s, bs)
					}
				}
				fqx_s = -fzqt_s
				fqz_s = -fzqn_s + load4(&halo.sz_L[fzs])
			}

			dh := ((fh_w - fh_e) + (fh_n - fh_s)) * DT_V
			dqx := ((fqx_w + fqx_e) + (fqx_n + fqx_s)) * DT_V
			dqz := ((fqz_w + fqz_e) + (fqz_n + fqz_s)) * DT_V

			h_new := simd.max(ZERO, h0 + dh)
			qx_new := qx0 + dqx
			qz_new := qz0 + dqz
			q_mag_post := ZERO

			// Skip Manning friction & velocity clamping SIMD math when all 4 lanes are dry!
			if simd.reduce_max(h_new) > WATER_H_DRY {
				hf := simd.max(h_new, HFLOOR)
				q_mag := simd.sqrt(qx_new*qx_new + qz_new*qz_new)
				u_mag := q_mag / hf
				hf_43 := hf * simd.sqrt(simd.sqrt(hf))
				gamma := GN2 * u_mag / hf_43
				damp := ONE / (ONE + DT_V * gamma)
				qx_new *= damp
				qz_new *= damp

				wet_m := simd.lanes_gt(h_new, HDRY)
				q_max := h_new * UMAX
				q_mag2 := simd.sqrt(qx_new*qx_new + qz_new*qz_new)
				q_scale := simd.min(ONE, q_max / simd.max(q_mag2, UEPS))
				qx_new = simd.select(wet_m, qx_new * q_scale, ZERO)
				qz_new = simd.select(wet_m, qz_new * q_scale, ZERO)
				q_mag_post = simd.select(wet_m, simd.min(q_mag2, q_max), ZERO)
			} else {
				qx_new = ZERO
				qz_new = ZERO
			}

			hn_a := simd.to_array(h_new)
			qxn_a := simd.to_array(qx_new)
			qzn_a := simd.to_array(qz_new)
			qmp_a := simd.to_array(q_mag_post)

			for lane in 0..<4 {
				col := lx + lane
				k := cell_row + col
				h_v, qx_v, qz_v := hn_a[lane], qxn_a[lane], qzn_a[lane]
				h_old := halo.h[ho + lane]
				fl := st.floor[k]
				hd := st.hold[k]
				flags := st.flags[k]
				standing := hd - fl

				// Fast dry-cell skip: untouched dry land cells skip vorticity, boundaries & foam completely!
				if h_v <= WATER_H_DRY && h_old <= WATER_H_DRY && standing <= 0 && (flags & WF_SEA) == 0 {
					dst_tile.h[k] = 0
					dst_tile.qx[k] = 0
					dst_tile.qz[k] = 0
					if clear_ft {
						dst_tile.foam[k] = 0
						dst_tile.turb[k] = 0
					}
					all_calm = false
					exact_rest = false
					continue
				}

				qx_old := halo.qx[ho + lane]
				qz_old := halo.qz[ho + lane]
				q_dirty := false

				// Mild corner-centered vorticity confinement (eddies behind boulders & outer-bend spin).
				// Strictly zero when velocity == 0 or next to dry cells (preserves exact Lake-at-Rest!).
				if h_v > 0.06 && (qx_v*qx_v + qz_v*qz_v) > 1e-4 {
					c_idx := ho + lane
					if halo.h[c_idx - 1] > 0.04 && halo.h[c_idx + 1] > 0.04 && halo.h[c_idx - H_STRIDE] > 0.04 && halo.h[c_idx + H_STRIDE] > 0.04 {
						corner_curl :: #force_inline proc(halo: ^Water_Halo, base: int) -> f32 #no_bounds_check {
							a, b := base, base + 1
							c, d := base + H_STRIDE, base + H_STRIDE + 1
							dw_dx := 0.5*((halo.v[b] + halo.v[d]) - (halo.v[a] + halo.v[c]))
							du_dz := 0.5*((halo.u[c] + halo.u[d]) - (halo.u[a] + halo.u[b]))
							return dw_dx - du_dz
						}
						w_mm := corner_curl(halo, c_idx - H_STRIDE - 1)
						w_pm := corner_curl(halo, c_idx - H_STRIDE)
						w_mp := corner_curl(halo, c_idx - 1)
						w_pp := corner_curl(halo, c_idx)
						wc := 0.25*(w_mm + w_pm + w_mp + w_pp)
						ex := 0.5*(abs(w_pm) + abs(w_pp) - abs(w_mm) - abs(w_mp))
						ez := 0.5*(abs(w_mp) + abs(w_pp) - abs(w_mm) - abs(w_pm))
						en := math.sqrt(ex*ex + ez*ez) + 1e-5
						nx, nz := ex/en, ez/en
						ws := smoothstep(0.06, 0.25, h_v)
						ax := VORT_EPS * ws * wc * nz
						az := -VORT_EPS * ws * wc * nx
						dvx := ax * dt_f * h_v
						dvz := az * dt_f * h_v
						cap_v := 0.2 * qmp_a[lane]
						dv_mag := math.sqrt(dvx*dvx + dvz*dvz)
						if dv_mag > cap_v && dv_mag > 1e-6 {
							sc := cap_v / dv_mag
							dvx *= sc
							dvz *= sc
						}
						qx_v += dvx
						qz_v += dvz
						q_dirty = true
					}
				}

				// ---- D7 River Supply, Flather Radiation/Sponge Rim & Coastal Swash ----
				d_rim := i32(4)
				n_out := [2]f32{0, 0}
				if has_unloaded_rim {
					d_rim_x := i32(4)
					if unloaded_w do d_rim_x = min(d_rim_x, i32(col))
					if unloaded_e do d_rim_x = min(d_rim_x, i32(CHUNK - 1 - col))
					d_rim = min(d_rim_x, d_rim_z)
					if d_rim < 4 {
						if unloaded_w && i32(col) == d_rim do n_out.x -= 1
						if unloaded_e && i32(CHUNK - 1 - col) == d_rim do n_out.x += 1
						if unloaded_n && i32(lz) == d_rim do n_out.y -= 1
						if unloaded_s && i32(CHUNK - 1 - lz) == d_rim do n_out.y += 1
						n_len := math.sqrt(n_out.x*n_out.x + n_out.y*n_out.y)
						if n_len > 0 do n_out /= n_len
					}
				}

				if flags & WF_SEA != 0 {
					if d_rim < 4 || swash_on {
						h0_sea := max(SEA_SURFACE - fl, 0)
						force_wave := swash_on && flags & WF_ROOF == 0 && st.swash_rows[lz] & (u32(1) << u32(col)) != 0
						if d_rim < 4 {
							frac := f32(4 - d_rim) / 4.0
							sigma := 0.35 * frac * frac
							c_eff := math.sqrt(WATER_GRAVITY * min(max(h_v, h0_sea), WATER_H_EFF_MAX))
							h_target := h0_sea
							if force_wave && h0_sea >= 2.0 && h0_sea <= 6.0 {
								wx_f, wz_f := f32(cx*CHUNK + i32(col)), f32(cz*CHUNK + i32(lz))
								proj := wx_f*wt.swell_dir.x + wz_f*wt.swell_dir.y
								h_target = max(h0_sea + wt.swell_amp*math.sin(swell_k*proj - swell_phase1), 0)
							}
							qn := qx_v*n_out.x + qz_v*n_out.y
							qn_flather := (h_v - h_target) * c_eff
							dq_n := (qn_flather - qn) * sigma
							qx_v += dq_n * n_out.x
							qz_v += dq_n * n_out.y
							h_v = math.lerp(h_v, h_target, sigma * 0.5)
							q_dirty = true
						} else if force_wave && h0_sea >= 2.5 && h0_sea <= 5.5 {
							wx_f, wz_f := f32(cx*CHUNK + i32(col)), f32(cz*CHUNK + i32(lz))
							proj := wx_f*wt.swell_dir.x + wz_f*wt.swell_dir.y
							proj2 := wx_f*(wt.swell_dir.x*0.92 - wt.swell_dir.y*0.39) + wz_f*(wt.swell_dir.x*0.39 + wt.swell_dir.y*0.92)
							eta_sw := wt.swell_amp*(math.sin(swell_k*proj - swell_phase1) + 0.3*math.sin(1.4*swell_k*proj2 - swell_phase2))
							c_sw := math.sqrt(WATER_GRAVITY * min(h0_sea, WATER_H_EFF_MAX))
							relax := f32(0.14)
							h_v = max(math.lerp(h_v, h0_sea + eta_sw, relax), 0)
							qx_v = math.lerp(qx_v, c_sw * eta_sw * wt.swell_dir.x, relax)
							qz_v = math.lerp(qz_v, c_sw * eta_sw * wt.swell_dir.y, relax)
							q_dirty = true
						}
					}
				} else if flags & WF_STILL != 0 {
					// Lake / pond: strictly finite volume, neither topped up nor dried.
				} else if standing > 0 {
					is_spring := (flags & WF_SPRING) != 0
					if d_rim < 4 || is_spring {
						vx0, vz0 := st.init_vx[k], st.init_vz[k]
						in_dot := -(vx0*n_out.x + vz0*n_out.y)
						if (d_rim == 0 && in_dot >= -0.05) || is_spring {
							q_supply := max(st.q_cap_f32[k], 0.15) * (1.0 + 0.35*wt.flood_pulse)
							if h_v < standing {
								add := min(standing - h_v, q_supply * dt_f * 2.5)
								h_v += add
								qx_v += add * vx0
								qz_v += add * vz0
								q_dirty = true
							} else if d_rim == 0 && h_v > standing + 0.75 {
								c_eff := math.sqrt(WATER_GRAVITY * min(h_v, WATER_H_EFF_MAX))
								qn := qx_v*n_out.x + qz_v*n_out.y
								qn_fl := (h_v - (standing + 0.75)) * c_eff
								qx_v += (qn_fl - qn) * 0.25 * n_out.x
								qz_v += (qn_fl - qn) * 0.25 * n_out.y
								q_dirty = true
							}
							if d_rim == 0 && h_v > 0.02 {
								qx_v = math.lerp(qx_v, h_v * vx0, f32(0.15))
								qz_v = math.lerp(qz_v, h_v * vz0, f32(0.15))
								q_dirty = true
							}
						} else if d_rim < 4 && in_dot < -0.05 {
							frac := f32(4 - d_rim) / 4.0
							sigma := 0.35 * frac * frac
							c_eff := math.sqrt(WATER_GRAVITY * min(max(h_v, 0.1), WATER_H_EFF_MAX))
							qn0 := standing * (vx0*n_out.x + vz0*n_out.y)
							qn := qx_v*n_out.x + qz_v*n_out.y
							qn_fl := qn0 + (h_v - standing) * c_eff
							dq_n := (qn_fl - qn) * sigma
							qx_v += dq_n * n_out.x
							qz_v += dq_n * n_out.y
							q_dirty = true
						}
					}
				} else if h_v > 0 {
					h_v -= DRY_UP * dt_f
					if h_v < 0.002 {
						h_v, qx_v, qz_v = 0, 0, 0
						q_dirty = true
					}
				}

				if h_v <= WATER_H_DRY {
					h_v, qx_v, qz_v = 0, 0, 0
				}

				// ---- Foam & Turbidity Advection + Turbulence Generation ----
				foam_v, turb_v := f32(0), f32(0)
				if h_v > WATER_H_DRY {
					c_idx := ho + lane
					foam_adv, turb_adv := f32(0), f32(0)
					if halo_has_foam {
						fh_w_c := halo.fx_h[fxo + lane] if xm != 0 else f32(0)
						fh_e_c := halo.fx_h[fxo + 1 + lane] if xm != 0 else f32(0)
						fh_n_c := halo.fz_h[fzn + lane] if zmn != 0 else f32(0)
						fh_s_c := halo.fz_h[fzs + lane] if zms != 0 else f32(0)
						if has_fall_cut {
							if (fall_zero_xR[lz] & (u64(1) << u32(col))) != 0 do fh_w_c = 0
							if (fall_zero_xL[lz] & (u64(1) << u32(col + 1))) != 0 do fh_e_c = 0
							if (fall_zero_zR[lz] & (u32(1) << u32(col))) != 0 do fh_n_c = 0
							if (fall_zero_zL[lz + 1] & (u32(1) << u32(col))) != 0 do fh_s_c = 0
						}
						f_in_w := max(fh_w_c, 0) * dt_f
						f_in_e := max(-fh_e_c, 0) * dt_f
						f_in_n := max(fh_n_c, 0) * dt_f
						f_in_s := max(-fh_s_c, 0) * dt_f
						inv_w := 1.0 / (h_old + f_in_w + f_in_e + f_in_n + f_in_s + 1e-6)
						foam_adv = (h_old*halo.foam[c_idx] + f_in_w*halo.foam[c_idx - 1] + f_in_e*halo.foam[c_idx + 1] +
						            f_in_n*halo.foam[c_idx - H_STRIDE] + f_in_s*halo.foam[c_idx + H_STRIDE]) * inv_w
						turb_adv = (h_old*halo.turb[c_idx] + f_in_w*halo.turb[c_idx - 1] + f_in_e*halo.turb[c_idx + 1] +
						            f_in_n*halo.turb[c_idx - H_STRIDE] + f_in_s*halo.turb[c_idx + H_STRIDE]) * inv_w
					}

					q_mag_cur := math.sqrt(qx_v*qx_v + qz_v*qz_v) if q_dirty else qmp_a[lane]
					div_u := 0.5*(halo.u[c_idx + 1] - halo.u[c_idx - 1] + halo.v[c_idx + H_STRIDE] - halo.v[c_idx - H_STRIDE])
					foam_gen := f32(0)
					turb_gen := f32(0)
					if q_mag_cur > 1e-4 {
						h_eff := max(h_v, 0.05)
						spd := q_mag_cur / h_eff
						froude := spd / math.sqrt(WATER_GRAVITY * h_eff)
						if froude > 0.65 do foam_gen += smoothstep(0.65, 1.35, froude) * 0.55
						if spd > 1.8 do turb_gen = smoothstep(1.8, 4.5, spd) * 0.08 * dt_f
					}
					if div_u < -0.25 do foam_gen += smoothstep(0.25, 1.5, -div_u) * 0.45
					foam_gen *= dt_f
					foam_v = clamp(foam_adv*foam_decay + foam_gen, 0, 1)
					turb_v = clamp(turb_adv*turb_decay + turb_gen, 0, 1)
				}

				dst_tile.h[k] = h_v
				dst_tile.qx[k] = qx_v
				dst_tile.qz[k] = qz_v
				if clear_ft || foam_v != 0 || turb_v != 0 {
					dst_tile.foam[k] = foam_v
					dst_tile.turb[k] = turb_v
				}
				if foam_v > 1e-4 || turb_v > 1e-4 do any_foam = true

				cell_dh := abs(h_v - h_old)
				cell_dq := max(abs(qx_v - qx_old), abs(qz_v - qz_old))
				cell_df := max(abs(foam_v - halo.foam[ho + lane]), abs(turb_v - halo.turb[ho + lane])) if halo_has_foam else max(foam_v, turb_v)
				max_dh = max(max_dh, cell_dh)
				max_dq = max(max_dq, cell_dq)
				max_df = max(max_df, cell_df)
				if (h_old > SHOWN) != (h_v > SHOWN) do wet_toggled = true
				if cell_dh > 0.00015 || cell_dq > 0.0008 {
					if col == 0 do wake_edges |= 1
					if col == CHUNK - 1 do wake_edges |= 2
					if lz == 0 do wake_edges |= 4
					if lz == CHUNK - 1 do wake_edges |= 8
				}
				if h_v > 0 do any_wet = true
				if all_calm {
					if h_v < 5.0 || abs(fl + h_v - SEA_SURFACE) > 0.001 || max(abs(qx_v), abs(qz_v)) > 1e-4 {
						all_calm = false
					}
				}
				if exact_rest {
					if h_v < 5.0 || (fl + h_v != SEA_SURFACE) || qx_v != 0 || qz_v != 0 || foam_v != 0 || turb_v != 0 {
						exact_rest = false
					}
				}
			}
		}
	}

	dst_tile.has_foam = any_foam
	dst_tile.exact_rest = any_wet && exact_rest
	wt.rt.job_wet_out[work_idx] = any_wet
	wt.rt.job_calm_out[work_idx] = any_wet && all_calm
	// The other bank must see even the final small change as a tile goes to sleep.
	wt.rt.job_changed[work_idx] = max_dh > 0 || max_dq > 0 || max_df > 0
	wt.rt.job_wake_out[work_idx] = max_dh > 0.00015 || max_dq > 0.0008 || max_df > 0.0005 || swash_on
	wt.rt.job_wake_edges[work_idx] = wake_edges
	// A gentle rise or fading foam may never pass a per-tick threshold. Stagger
	// refreshes of slowly changing tiles and send the last change before sleep.
	refresh := !wt.rt.job_wake_out[work_idx] || (src.tick + u64(s)) % 8 == 0
	gpu_dirty := max_dh > 0.0015 || max_dq > 0.015 || max_df > 0.015 ||
	             wet_toggled || (refresh && wt.rt.job_changed[work_idx])
	wt.rt.job_gpu_dirty[work_idx] = gpu_dirty
	wt.rt.job_wet_toggled[work_idx] = wet_toggled
	// Pack GPU RGBA16F + R8U upload buffers IN PARALLEL right here while dst_tile is hot in L1!
	if any_wet && (gpu_dirty || wt.refresh[s] || src.calm_flags[s] != wt.rt.job_calm_out[work_idx] || !src.wet[s]) {
		if sg := wt.rt.scratch_gpu[s]; sg != nil {
			water_pack_tile_gpu_simd(st, dst_tile, sg)
		}
	}
}

// ---- Coupled Ballistic Waterfall Parcel Arrival & Lip Discharge Tracking --------------------

@(private="file")
water_apply_arriving_falls :: proc(wt: ^Water, bank: ^Water_Bank) {
	if len(bank.falls_queue) == 0 || bank.tick < bank.min_fall_tick do return
	// Collect due parcels and sort canonically by (land_z, land_x, lip_z, lip_x) for bit-exact injection.
	due := make([dynamic]Fall_Parcel, context.temp_allocator)
	keep := 0
	next_min := max(u64)
	for p in bank.falls_queue {
		if p.arrive_tick <= bank.tick {
			append(&due, p)
		} else {
			if p.arrive_tick < next_min do next_min = p.arrive_tick
			bank.falls_queue[keep] = p
			keep += 1
		}
	}
	builtin.resize(&bank.falls_queue, keep)
	bank.min_fall_tick = next_min if keep > 0 else 0
	if len(due) == 0 do return

	slice.sort_by(due[:], proc(a, b: Fall_Parcel) -> bool {
		if a.land_z != b.land_z do return a.land_z < b.land_z
		if a.land_x != b.land_x do return a.land_x < b.land_x
		if a.lip_z != b.lip_z do return a.lip_z < b.lip_z
		return a.lip_x < b.lip_x
	})

	for p in due {
		// If ballistic landing overshoots onto a higher cliff wall, step back toward lip to find pool.
		tx, tz := p.land_x, p.land_z
		lip_floor := f32(WALL)
		if l_st := wt.rt.static_tiles[water_slot(p.lip_x >> CHUNK_SHIFT, p.lip_z >> CHUNK_SHIFT)]; l_st != nil {
			lip_floor = l_st.floor[water_local(p.lip_x & (CHUNK - 1), p.lip_z & (CHUNK - 1))]
		}
		dx_step := i32(math.round(p.dir_x))
		dz_step := i32(math.round(p.dir_z))
		for _ in 0..<12 {
			tcx, tcz := tx >> CHUNK_SHIFT, tz >> CHUNK_SHIFT
			ts := water_slot(tcx, tcz)
			tst := wt.rt.static_tiles[ts]
			if tst == nil || tst.cx != tcx || tst.cz != tcz do break
			tk := water_local(tx & (CHUNK - 1), tz & (CHUNK - 1))
			if tst.floor[tk] < lip_floor - 0.5 {
				// Inject mass + radial impact momentum + plunge foam!
				dt := ensure_dyn_tile(wt, bank, ts)
				dt.h[tk] += p.volume
				// Spread horizontal impact energy forward into the plunge pool
				imp_mom := p.volume * min(p.impact_speed*0.35, 3.0)
				dt.qx[tk] += imp_mom * p.dir_x
				dt.qz[tk] += imp_mom * p.dir_z
				dt.foam[tk] = min(dt.foam[tk] + 0.65, 1.0)
				dt.has_foam = true
				dt.exact_rest = false
				if bank.gpu_tiles[ts] != nil do bank.gpu_tiles[ts].valid = false
				bank.wet[ts] = true
				bank.awake[ts] = true
				bank.slot_gpu_dirty[ts] = true
				bank.wake_edges[ts] |= 15
				other_b := 0 if bank == &wt.rt.banks[1] else 1
				mark_sync_dirty(wt, other_b, ts)
				water_mark_geom_dirty(wt, tcx, tcz)
				append(&bank.changed_slots, i32(ts))
				append(&bank.impacts, Water_Impulse{
					pos      = {f32(tx) + 0.5, f32(tz) + 0.5},
					dir      = {p.dir_x, p.dir_z},
					radius   = 1.25,
					strength = clamp(p.volume*2.5, 0.02, 0.22),
					kind     = .Waterfall_Impact,
				})
				break
			}
			if tx == p.lip_x + dx_step && tz == p.lip_z + dz_step do break
			tx -= dx_step
			tz -= dz_step
		}
	}
}

@(private="file")
water_record_fall_lip_flow :: proc(bank: ^Water_Bank, lip_x, lip_z: i32, q_inst: f32) {
	for &tr in bank.fall_trackers {
		if tr.lip_x == lip_x && tr.lip_z == lip_z {
			if tr.last_tick == bank.tick {
				tr.smoothed_q += q_inst * 0.12
			} else {
				tr.smoothed_q = math.lerp(tr.smoothed_q, q_inst, f32(0.12))
				tr.last_tick = bank.tick
			}
			return
		}
	}
	append(&bank.fall_trackers, Fall_Tracker{
		lip_cx     = lip_x >> CHUNK_SHIFT,
		lip_cz     = lip_z >> CHUNK_SHIFT,
		lip_x      = lip_x,
		lip_z      = lip_z,
		smoothed_q = q_inst * 0.12,
		last_tick  = bank.tick,
	})
}

@(private="file")
water_decay_fall_trackers :: proc(bank: ^Water_Bank) {
	keep := 0
	for tr in bank.fall_trackers {
		t := tr
		if t.last_tick < bank.tick {
			t.smoothed_q *= 0.92   // decays smoothly to 0 when dammed!
		}
		if t.smoothed_q > 1e-4 {
			bank.fall_trackers[keep] = t
			keep += 1
		}
	}
	builtin.resize(&bank.fall_trackers, keep)
}

// Live waterfall discharge scale (`live_q / design_q`) for Stage 2 curved waterfall & spray scaling.
// Returns 1.0 if the fall's lip is outside the loaded 256 m ring; drops toward 0 when dammed!
water_fall_discharge_scale :: proc(wt: ^Water, drop_world_x, drop_world_z: f64, design_q: f32, search_radius: f32 = 4.5) -> f32 {
	if design_q <= 1e-5 do return 0
	if wt.rt == nil do return 1.0
	lx, lz := i32(math.floor(drop_world_x)), i32(math.floor(drop_world_z))
	cx, cz := lx >> CHUNK_SHIFT, lz >> CHUNK_SHIFT
	st := wt.rt.static_tiles[water_slot(cx, cz)]
	if st == nil || st.cx != cx || st.cz != cz do return 1.0   // outside loaded ring -> nominal design flow

	rb := water_read_bank(wt)
	// Before ballistic parcels have had ~0.75 s to populate smoothed_q (including --pace=0 / frame 0),
	// keep generator falls at full design flow so waterfalls never vanish at startup or when paused!
	if rb.tick < st.load_tick + 45 do return 1.0
	r2 := search_radius * search_radius
	sum_q := f32(0)
	for tr in rb.fall_trackers {
		dx := f32(tr.lip_x) + 0.5 - f32(drop_world_x)
		dz := f32(tr.lip_z) + 0.5 - f32(drop_world_z)
		if dx*dx + dz*dz <= r2 do sum_q += tr.smoothed_q
	}
	return clamp(sum_q / design_q, 0, 2.5)
}

// ---- Tier 2: 2.5D Multi-Layer Underground Spans + Preissmann Slot (M_p = 3) + Darcy Seepage -

// Piezometric head psi(h) with Preissmann virtual slot alpha_s = 0.05:
//   free-surface (h <= H_cav): psi = y_floor + h
//   pressurized  (h >  H_cav): psi = y_ceil + (h - H_cav) / alpha_s
preissmann_head :: #force_inline proc "contextless" (y_floor, y_ceil, h: f32) -> (psi, alpha_eff, c: f32) {
	h_cav := max(y_ceil - y_floor, 0.5)
	if h <= h_cav {
		psi = y_floor + h
		alpha_eff = 1.0
		c = math.sqrt(WATER_GRAVITY * min(max(h, 0), PREISSMANN_H_EFF_MAX))
	} else {
		psi = y_ceil + (h - h_cav) / PREISSMANN_ALPHA
		alpha_eff = PREISSMANN_ALPHA
		c = math.sqrt(WATER_GRAVITY * min(h_cav, PREISSMANN_H_EFF_MAX) / PREISSMANN_ALPHA)
	}
	return
}

// Local sub-cycling strictly over sparse underground spans and their 1-cell Layer-0 coupling neighbors.
// M_p = 3 -> dt_p = 1/180 s -> Cr = 4 * 28.15 * (1/180) = 0.626 < 1.0 (strictly CFL-stable!).
@(private="file")
water_step_extra_spans :: proc(wt: ^Water, bank: ^Water_Bank) {
	if bank.extra_span_count == 0 do return
	// Fast skip: if no span is wet, seeping, or adjacent to wet Layer-0 water, exit in O(spans) with 0 alloc!
	any_live := false
	for s in 0..<WATER_SLOTS {
		if len(bank.extra_spans[s]) == 0 do continue
		st := wt.rt.static_tiles[s]
		if st == nil do continue
		for sp in bank.extra_spans[s] {
			if sp.h > WATER_H_DRY || (sp.flags & SPAN_SEEPING) != 0 {
				any_live = true
				break
			}
		}
		if any_live do break
		if bank.wet[s] {
			any_live = true
			break
		}
		// Check 4 cardinal neighbor chunks for wet Layer-0 coupling.
		for d in ([4][2]i32{{-1, 0}, {1, 0}, {0, -1}, {0, 1}}) {
			ns := water_slot(st.cx + d[0], st.cz + d[1])
			nst := wt.rt.static_tiles[ns]
			if nst != nil && nst.cx == st.cx + d[0] && nst.cz == st.cz + d[1] && bank.wet[ns] {
				any_live = true
				break
			}
		}
		if any_live do break
	}
	if !any_live do return

	// Collect active chunks with extra_spans in canonical sorted order.
	Span_Ref :: struct {
		slot: i32,
		cx:   i32,
		cz:   i32,
		idx:  i32,
		wx:   i32,
		wz:   i32,
	}
	active := make([dynamic]Span_Ref, context.temp_allocator)
	for s in 0..<WATER_SLOTS {
		if len(bank.extra_spans[s]) == 0 do continue
		st := wt.rt.static_tiles[s]
		if st == nil do continue
		for sp, idx in bank.extra_spans[s] {
			append(&active, Span_Ref{
				slot = i32(s), cx = st.cx, cz = st.cz, idx = i32(idx),
				wx = st.cx*CHUNK + i32(sp.lx), wz = st.cz*CHUNK + i32(sp.lz),
			})
		}
	}
	if len(active) == 0 do return

	slice.sort_by(active[:], proc(a, b: Span_Ref) -> bool {
		if a.wz != b.wz do return a.wz < b.wz
		if a.wx != b.wx do return a.wx < b.wx
		return a.idx < b.idx
	})

	// Build O(1) cell -> contiguous slice range in `active` (eliminates O(N^2) neighbor span scans!).
	span_cell_key :: #force_inline proc "contextless" (wx, wz: i32) -> u64 {
		return (u64(u32(wx)) << 32) | u64(u32(wz))
	}
	span_ranges := make(map[u64][2]i32, len(active)*2, context.temp_allocator)
	for i := 0; i < len(active); {
		k := span_cell_key(active[i].wx, active[i].wz)
		j := i + 1
		for j < len(active) && active[j].wx == active[i].wx && active[j].wz == active[i].wz do j += 1
		span_ranges[k] = {i32(i), i32(j - i)}
		i = j
	}
	other_b := 0 if bank == &wt.rt.banks[1] else 1

	dt_p := f32(DT_SUB / f64(PREISSMANN_SUBSTEPS))
	dirs := [4][2]i32{{-1, 0}, {1, 0}, {0, -1}, {0, 1}}   // fixed canonical reduction order (-x, +x, -z, +z)

	Delta_Span :: struct { dh, dqx, dqz: f32 }
	L0_Delta   :: struct { slot: i32, k: i32, dh, dqx, dqz: f32 }

	deltas := make([]Delta_Span, len(active), context.temp_allocator)
	l0_deltas := make([dynamic]L0_Delta, context.temp_allocator)

	// Helper: evaluate piezometric flux from state A to overlapping aperture neighbor B along unit normal (nx, nz).
	aperture_flux :: proc(
		yA0, yA1, hA, qxA, qzA: f32,
		yB0, yB1, hB, qxB, qzB: f32,
		nx, nz: f32,
		dt_p: f32,
	) -> (fh, fqn_A, fqn_B: f32, ok: bool) {
		b_star := max(yA0, yB0)
		c_star := min(yA1, yB1)
		if b_star >= c_star - 1e-4 do return 0, 0, 0, false   // no vertical aperture overlap!

		psiA, alphaA, cA := preissmann_head(yA0, yA1, hA)
		psiB, alphaB, cB := preissmann_head(yB0, yB1, hB)
		if psiA <= b_star + WATER_H_DRY && psiB <= b_star + WATER_H_DRY do return 0, 0, 0, true

		// Open flow depth through the shared vertical aperture [b*, c*]
		openA := clamp(psiA - b_star, 0, c_star - b_star)
		openB := clamp(psiB - b_star, 0, c_star - b_star)
		h_face := max(openA, openB)
		if h_face <= WATER_H_DRY do return 0, 0, 0, true

		qnA := qxA*nx + qzA*nz
		qnB := qxB*nx + qzB*nz
		uA := clamp(qnA/max(hA, 0.05), -PREISSMANN_U_MAX, PREISSMANN_U_MAX) if hA > WATER_H_DRY else 0
		uB := clamp(qnB/max(hB, 0.05), -PREISSMANN_U_MAX, PREISSMANN_U_MAX) if hB > WATER_H_DRY else 0

		s_max := max(abs(uA) + cA, abs(uB) + cB)
		alpha_min := min(alphaA, alphaB)

		// Well-balanced piezometric Rusanov mass flux: identically 0 when psiA == psiB and qA == qB == 0!
		dpsi := psiA - psiB
		fh = 0.5*(qnA + qnB) + 0.5*s_max*alpha_min*dpsi
		// Positivity guard: never drain more than 22% of donor volume per face per substep
		fh = clamp(fh, -hB*(0.22/dt_p), hA*(0.22/dt_p))

		// Momentum acceleration driven by piezometric head difference -g * h_face * (psiB - psiA)
		// plus conservative upwind advection (leaves A as -adv, enters B as +adv); exact 0 at equilibrium!
		adv := fh * (uA if fh >= 0 else uB)
		press := 0.5*WATER_GRAVITY*h_face*dpsi
		fqn_A = press - adv
		fqn_B = press + adv
		return fh, fqn_A, fqn_B, true
	}

	for _ in 0..<PREISSMANN_SUBSTEPS {
		slice.zero(deltas)
		clear(&l0_deltas)

		// Pass 1 (gather-only): accumulate fluxes in fixed (-x, +x, -z, +z) order.
		for ref, ai in active {
			spA := bank.extra_spans[ref.slot][ref.idx]
			for d in dirs {
				nx, nz := f32(d[0]), f32(d[1])
				nwx, nwz := ref.wx + d[0], ref.wz + d[1]
				ncx, ncz := nwx >> CHUNK_SHIFT, nwz >> CHUNK_SHIFT
				ns := water_slot(ncx, ncz)
				nst := wt.rt.static_tiles[ns]
				if nst == nil || nst.cx != ncx || nst.cz != ncz do continue
				nlx, nlz := nwx & (CHUNK - 1), nwz & (CHUNK - 1)
				nk := water_local(nlx, nlz)

				// 1. Check coupling to neighbor's Layer 0 (sky-exposed column, y_ceil = +inf).
				fl0 := nst.floor[nk]
				if fl0 < WALL*0.5 {
					h0, qx0, qz0 := f32(0), f32(0), f32(0)
					if ndt := bank.tiles[ns]; ndt != nil {
						h0, qx0, qz0 = ndt.h[nk], ndt.qx[nk], ndt.qz[nk]
					}
					// If the Layer-0 neighbor is a vertical shaft backed by a solid wall on its far side,
					// horizontal flow turns vertically into pressure head rather than carrying un-reflected
					// horizontal momentum across the shaft.
					opp_wx, opp_wz := nwx + d[0], nwz + d[1]
					opp_cx, opp_cz := opp_wx >> CHUNK_SHIFT, opp_wz >> CHUNK_SHIFT
					opp_s := water_slot(opp_cx, opp_cz)
					opp_st := wt.rt.static_tiles[opp_s]
					shaft_backed := true
					if opp_st != nil && opp_st.cx == opp_cx && opp_st.cz == opp_cz {
						opp_fl := opp_st.floor[water_local(opp_wx & (CHUNK - 1), opp_wz & (CHUNK - 1))]
						shaft_backed = opp_fl >= spA.y_ceil - 0.1
					}
					if shaft_backed {
						qx0, qz0 = 0, 0
					}
					if fh, fqnA, fqnB, ok := aperture_flux(spA.y_floor, spA.y_ceil, spA.h, spA.qx, spA.qz, fl0, 1e5, h0, qx0, qz0, nx, nz, dt_p); ok {
						if fh != 0 || fqnA != 0 || fqnB != 0 {
							deltas[ai].dh -= fh * dt_p
							deltas[ai].dqx += fqnA * nx * dt_p
							deltas[ai].dqz += fqnA * nz * dt_p
							// Symmetrical exchange into coupled Layer-0 neighbor (mass always conserved;
							// horizontal momentum zeroed into dead-end vertical shafts).
							append(&l0_deltas, L0_Delta{
								slot = i32(ns), k = i32(nk),
								dh = fh * dt_p,
								dqx = 0 if shaft_backed else fqnB * nx * dt_p,
								dqz = 0 if shaft_backed else fqnB * nz * dt_p,
							})
						}
					}
				}

				// 2. O(1) lookup to neighbor's Extra_Spans with vertical aperture overlap.
				if rng, ok_r := span_ranges[span_cell_key(nwx, nwz)]; ok_r {
					for bi in rng[0]..<rng[0] + rng[1] {
						refB := active[bi]
						spB := bank.extra_spans[refB.slot][refB.idx]
						if spA.h <= WATER_H_DRY && spB.h <= WATER_H_DRY do continue
						if fh, fqnA, _, ok := aperture_flux(spA.y_floor, spA.y_ceil, spA.h, spA.qx, spA.qz, spB.y_floor, spB.y_ceil, spB.h, spB.qx, spB.qz, nx, nz, dt_p); ok {
							deltas[ai].dh -= fh * dt_p
							deltas[ai].dqx += fqnA * nx * dt_p
							deltas[ai].dqz += fqnA * nz * dt_p
						}
					}
				}
			}
		}

		// Pass 2: update Extra_Spans + semi-implicit friction + Darcy `.Passes` groundwater seepage.
		for ref, ai in active {
			sp := &bank.extra_spans[ref.slot][ref.idx]
			h_old := sp.h
			h_new := max(sp.h + deltas[ai].dh, 0)
			qx_new := sp.qx + deltas[ai].dqx
			qz_new := sp.qz + deltas[ai].dqz

			// Darcy groundwater seepage through exposed `.Passes` rock below water table!
			if (sp.flags & SPAN_SEEPING) != 0 && sp.seep_head > 0 {
				psi, _, _ := preissmann_head(sp.y_floor, sp.y_ceil, h_new)
				wt_target := sp.y_floor + 0.5 + sp.seep_head
				if dh_gw := wt_target - psi; dh_gw > 0 {
					h_new += DARCY_K_PERM * dh_gw * dt_p
				}
			}

			// Semi-implicit Manning friction + tunnel wall drag
			if h_new > WATER_H_DRY {
				hf := max(h_new, 0.05)
				u_mag := math.sqrt(qx_new*qx_new + qz_new*qz_new) / hf
				gamma := WATER_GRAVITY * (MANNING_N*1.35) * (MANNING_N*1.35) * u_mag / math.pow(hf, f32(4.0/3.0))
				damp := 1.0 / (1.0 + dt_p*gamma)
				qx_new *= damp
				qz_new *= damp
				q_max := h_new * PREISSMANN_U_MAX
				qm := math.sqrt(qx_new*qx_new + qz_new*qz_new)
				if qm > q_max && qm > 1e-6 {
					sc := q_max / qm
					qx_new *= sc
					qz_new *= sc
				}
			} else {
				h_new, qx_new, qz_new = 0, 0, 0
			}

			h_cav := max(sp.y_ceil - sp.y_floor, 0.5)
			if h_new > h_cav do sp.flags |= SPAN_PRESSURIZED
			else do sp.flags &= ~SPAN_PRESSURIZED

			sp.h, sp.qx, sp.qz = h_new, qx_new, qz_new
			if abs(h_new - h_old) > 1e-6 || abs(qx_new) > 1e-5 || abs(qz_new) > 1e-5 {
				bank.wet[ref.slot] = true
				bank.awake[ref.slot] = true
				bank.slot_gpu_dirty[ref.slot] = true
				wt.rt.sub_ver_seq += 1
				mark_sync_dirty(wt, other_b, int(ref.slot))
				water_mark_geom_dirty(wt, ref.cx, ref.cz)
				append(&bank.changed_slots, ref.slot)
			}
		}

		// Apply coupled Layer-0 boundary exchanges in canonical sorted order (slot, k).
		if len(l0_deltas) > 0 {
			slice.sort_by(l0_deltas[:], proc(a, b: L0_Delta) -> bool {
				if a.slot != b.slot do return a.slot < b.slot
				return a.k < b.k
			})
			for d in l0_deltas {
				dt := ensure_dyn_tile(wt, bank, int(d.slot))
				dt.exact_rest = false
				dt.h[d.k] = max(dt.h[d.k] + d.dh, 0)
				dt.qx[d.k] += d.dqx
				dt.qz[d.k] += d.dqz
				if dt.h[d.k] <= WATER_H_DRY {
					dt.h[d.k], dt.qx[d.k], dt.qz[d.k] = 0, 0, 0
				} else {
					q_max := dt.h[d.k] * WATER_U_MAX
					qm := math.sqrt(dt.qx[d.k]*dt.qx[d.k] + dt.qz[d.k]*dt.qz[d.k])
					if qm > q_max && qm > 1e-6 {
						sc := q_max / qm
						dt.qx[d.k] *= sc
						dt.qz[d.k] *= sc
					}
					bank.wet[d.slot] = true
				}
				if bank.gpu_tiles[d.slot] != nil do bank.gpu_tiles[d.slot].valid = false
				bank.awake[d.slot] = true
				bank.slot_gpu_dirty[d.slot] = true
				bank.wake_edges[d.slot] |= 15
				mark_sync_dirty(wt, other_b, int(d.slot))
				if st_l0 := wt.rt.static_tiles[d.slot]; st_l0 != nil do water_mark_geom_dirty(wt, st_l0.cx, st_l0.cz)
				append(&bank.changed_slots, d.slot)
			}
		}
	}
}

// ---- Tier 2: Lagrangian Floating Debris / Supply Particles (<= 500) -------------------------

water_spawn_floating :: proc(wt: ^Water, pos: [3]f64, kind: u16 = 0, radius: f32 = 0.35, draft: f32 = 0.15) -> int {
	if !wt.initialized do water_init(wt, nil)
	water_join_async(wt)
	rb := water_read_bank(wt)
	for i in 0..<MAX_FLOATING {
		if !rb.floating[i].active {
			rb.floating[i] = Floating_Item{
				active = true,
				kind   = kind,
				pos    = pos,
				radius = max(radius, 0.1),
				draft  = max(draft, 0.05),
			}
			rb.floating_count += 1
			return i
		}
	}
	return -1
}

water_remove_floating :: proc(wt: ^Water, id: int) {
	if id < 0 || id >= MAX_FLOATING do return
	water_join_async(wt)
	rb := water_read_bank(wt)
	if rb.floating[id].active {
		rb.floating[id] = {}
		rb.floating_count = max(rb.floating_count - 1, 0)
	}
}

water_floating_items :: proc(wt: ^Water) -> []Floating_Item {
	if wt.rt == nil do return nil
	return water_read_bank(wt).floating[:]
}

@(private="file")
water_sample_bank_cell :: #force_inline proc(wt: ^Water, bank: ^Water_Bank, wx, wz: i32) -> (fl, h, u, v: f32, ok: bool) {
	cx, cz := wx >> CHUNK_SHIFT, wz >> CHUNK_SHIFT
	s := water_slot(cx, cz)
	st := wt.rt.static_tiles[s]
	if st == nil || st.cx != cx || st.cz != cz do return WALL, 0, 0, 0, false
	k := water_local(wx & (CHUNK - 1), wz & (CHUNK - 1))
	fl = st.floor[k]
	if dt := bank.tiles[s]; dt != nil {
		h = dt.h[k]
		if h > WATER_H_DRY {
			inv := 1.0 / max(h, 0.05)
			u = clamp(dt.qx[k]*inv, -WATER_U_MAX, WATER_U_MAX)
			v = clamp(dt.qz[k]*inv, -WATER_U_MAX, WATER_U_MAX)
		}
	}
	return fl, h, u, v, true
}

@(private="file")
water_step_floating :: proc(wt: ^Water, bank: ^Water_Bank) {
	if bank.floating_count == 0 do return
	dt := f32(DT_SUB)
	for &it in bank.floating {
		if !it.active do continue
		wx, wz := i32(math.floor(it.pos.x)), i32(math.floor(it.pos.z))
		fl, h, uw, vw, ok := water_sample_bank_cell(wt, bank, wx, wz)
		if !ok do continue

		if h > 0.03 {
			eta := fl + h
			// Sample neighbor surface slope grad(eta) and curl
			fl_e, h_e, _, v_e, ok_e := water_sample_bank_cell(wt, bank, wx + 1, wz)
			fl_w, h_w, _, v_w, ok_w := water_sample_bank_cell(wt, bank, wx - 1, wz)
			fl_s, h_s, u_s, _, ok_s := water_sample_bank_cell(wt, bank, wx, wz + 1)
			fl_n, h_n, u_n, _, ok_n := water_sample_bank_cell(wt, bank, wx, wz - 1)

			eta_e := fl_e + h_e if ok_e && h_e > 0.02 else eta
			eta_w := fl_w + h_w if ok_w && h_w > 0.02 else eta
			eta_s := fl_s + h_s if ok_s && h_s > 0.02 else eta
			eta_n := fl_n + h_n if ok_n && h_n > 0.02 else eta
			grad_x := 0.5*(eta_e - eta_w)
			grad_z := 0.5*(eta_s - eta_n)
			curl := 0.5*((v_e - v_w) - (u_s - u_n))

			// Vertical buoyancy spring-damper toward equilibrium draft
			y_target := eta - it.draft*clamp(h/max(it.draft, 0.05), 0, 1)
			ay := 28.0*(y_target - f32(it.pos.y)) - 6.5*it.vel.y
			it.vel.y += ay * dt

			// Horizontal gravity slope pull + quadratic fluid drag
			rel_x, rel_z := uw - it.vel.x, vw - it.vel.z
			rel_mag := math.sqrt(rel_x*rel_x + rel_z*rel_z)
			drag := (1.8 + 2.4*rel_mag) / max(it.radius*2.0, 0.35)
			it.vel.x += (-WATER_GRAVITY*grad_x*0.35 + drag*rel_x) * dt
			it.vel.z += (-WATER_GRAVITY*grad_z*0.35 + drag*rel_z) * dt

			it.ang_vel += (0.5*curl - it.ang_vel) * min(3.0*dt, 1.0)
			it.yaw = math.mod(it.yaw + it.ang_vel*dt, math.TAU)
		} else {
			// Stranded on dry ground: settle & stop cleanly
			it.vel.x *= math.exp(-8.0*dt)
			it.vel.z *= math.exp(-8.0*dt)
			it.vel.y -= WATER_GRAVITY * dt
			if f32(it.pos.y) <= fl {
				it.pos.y = f64(fl)
				it.vel.y = max(it.vel.y, 0)
			}
		}

		// Advance & keep clear of higher dry banks/dams
		nx := it.pos.x + f64(it.vel.x*dt)
		nz := it.pos.z + f64(it.vel.z*dt)
		ny := it.pos.y + f64(it.vel.y*dt)
		nfl, _, _, _, nok := water_sample_bank_cell(wt, bank, i32(math.floor(nx)), i32(math.floor(nz)))
		if nok && nfl > f32(ny) + 0.25 {
			// Bounce/slide gently off bank or dam wall
			it.vel.x *= -0.25
			it.vel.z *= -0.25
		} else {
			it.pos = {nx, max(ny, f64(fl)), nz}
		}
	}
}

// ---- Impulse Ring Buffer (GPU 512^2 Ripple PDE Feed) ----------------------------------------

water_push_impulse :: proc(wt: ^Water, imp: Water_Impulse) {
	if wt == nil || wt.rt == nil || imp.strength <= 1e-5 do return
	// Only the frame thread touches the queue. On overflow displace just the oldest stamp.
	rt := wt.rt
	rt.impulses[(rt.impulse_head + rt.impulse_count) % MAX_IMPULSES] = imp
	if rt.impulse_count == MAX_IMPULSES {
		rt.impulse_head = (rt.impulse_head + 1) % MAX_IMPULSES
	} else {
		rt.impulse_count += 1
	}
}

// Convenience helper for wading player / dwarves / creatures.
water_emit_wade_impulse :: proc(wt: ^Water, pos: [2]f64, vel: [2]f32, radius: f32 = 0.45) {
	if wt == nil do return
	spd := math.sqrt(vel.x*vel.x + vel.y*vel.y)
	if spd < 0.05 do return
	_, d, _, _, _, ok := water_sample_read(wt, pos.x, pos.y)
	if !ok || d < 0.04 do return
	water_push_impulse(wt, {
		pos      = {f32(pos.x), f32(pos.y)},
		dir      = {vel.x/spd, vel.y/spd},
		radius   = radius,
		strength = clamp(spd*0.035*min(d/0.4, 1.0), 0.005, 0.14),
		kind     = .Wake_Dipole,
	})
}

// Copy & clear the accumulated impulse stamps for Stage 2's GPU ripple compute pass.
water_consume_impulses :: proc(wt: ^Water, out: ^[dynamic]Water_Impulse) {
	if wt == nil || wt.rt == nil do return
	rt := wt.rt
	for i in 0..<rt.impulse_count do append(out, rt.impulses[(rt.impulse_head + i) % MAX_IMPULSES])
	rt.impulse_head, rt.impulse_count = 0, 0
}

// ---- Read-Only Queries Against Immutable `S_read` -------------------------------------------

// Fast sample for `plants.odin` (`plant_drowned`), supporting legacy test `Water{depth=..., roof=...}`.
water_plant_sample :: #force_inline proc(wt: ^Water, wx, wz: i32) -> (depth: f32, roofed: bool) {
	if wt.rt != nil {
		cx, cz := wx >> CHUNK_SHIFT, wz >> CHUNK_SHIFT
		s := water_slot(cx, cz)
		if st := wt.rt.static_tiles[s]; st != nil && st.cx == cx && st.cz == cz {
			k := water_local(wx & (CHUNK - 1), wz & (CHUNK - 1))
			rb := water_read_bank(wt)
			d := rb.tiles[s].h[k] if rb.tiles[s] != nil else f32(0)
			return d, (st.flags[k] & WF_ROOF) != 0
		}
	}
	// Legacy fallback for synthetic unit tests (e.g., `forest_test.odin`).
	if len(wt.depth) > 0 && len(wt.roof) > 0 {
		i := water_cell(wx, wz)
		if i < len(wt.depth) && i < len(wt.roof) do return wt.depth[i], wt.roof[i]
	}
	return 0, false
}

// Full column sample from immutable `S_read` for creatures, physics, gameplay & debugging.
water_sample_read :: proc(wt: ^Water, x, z: f64) -> (floor, depth: f32, vel: [2]f32, water_type: Water_Type, roofed: bool, ok: bool) {
	wx, wz := i32(math.floor(x)), i32(math.floor(z))
	cx, cz := wx >> CHUNK_SHIFT, wz >> CHUNK_SHIFT
	s := water_slot(cx, cz)
	st := wt.rt.static_tiles[s] if wt.rt != nil else nil
	if st == nil || st.cx != cx || st.cz != cz {
		if len(wt.floor) > 0 && len(wt.depth) > 0 {
			i := water_cell(wx, wz)
			if i < len(wt.floor) && i < len(wt.depth) {
				return wt.floor[i], wt.depth[i], {}, .River, false, wt.floor[i] < WALL*0.5
			}
		}
		return WALL, 0, {}, .Ocean, false, false
	}
	k := water_local(wx & (CHUNK - 1), wz & (CHUNK - 1))
	floor = st.floor[k]
	flags := st.flags[k]
	roofed = (flags & WF_ROOF) != 0
	water_type = Water_Type((flags & WF_TYPE_MASK) >> WF_TYPE_SHIFT)
	rb := water_read_bank(wt)
	if dt := rb.tiles[s]; dt != nil {
		depth = dt.h[k]
		if depth > WATER_H_DRY {
			inv := 1.0 / max(depth, 0.05)
			vel = {clamp(dt.qx[k]*inv, -WATER_U_MAX, WATER_U_MAX), clamp(dt.qz[k]*inv, -WATER_U_MAX, WATER_U_MAX)}
		}
	}
	return floor, depth, vel, water_type, roofed, floor < WALL*0.5
}

// Probe helper replacing direct flat-array indexing in `--probe`.
water_probe :: proc(wt: ^Water, x, z: i32) -> (floor, depth, hold: f32, supplied: bool) {
	if wt.rt == nil do return WALL, 0, NO_WATER, false
	cx, cz := x >> CHUNK_SHIFT, z >> CHUNK_SHIFT
	s := water_slot(cx, cz)
	st := wt.rt.static_tiles[s]
	if st == nil || st.cx != cx || st.cz != cz do return WALL, 0, NO_WATER, false
	k := water_local(x & (CHUNK - 1), z & (CHUNK - 1))
	floor, hold = st.floor[k], st.hold[k]
	rb := water_read_bank(wt)
	if dt := rb.tiles[s]; dt != nil do depth = dt.h[k]
	return floor, depth, hold, hold > floor
}

// Query all subterranean `Extra_Span`s at column `(wx, wz)` from immutable `S_read`.
water_column_spans :: proc(wt: ^Water, wx, wz: i32, out: ^[dynamic]Extra_Span) {
	if wt.rt == nil do return
	cx, cz := wx >> CHUNK_SHIFT, wz >> CHUNK_SHIFT
	s := water_slot(cx, cz)
	st := wt.rt.static_tiles[s]
	if st == nil || st.cx != cx || st.cz != cz do return
	lx, lz := u8(wx & (CHUNK - 1)), u8(wz & (CHUNK - 1))
	rb := water_read_bank(wt)
	for sp in rb.extra_spans[s] {
		if sp.lx == lx && sp.lz == lz do append(out, sp)
	}
}

// Cut-plane water cross-section query (ADR 0007): checks BOTH Layer 0 and underground `Extra_Span`s!
// Returns true whenever `level` slices cleanly through standing or flowing water at `(x, z)`.
water_at_cut :: proc(wt: ^Water, x, z, level: i32) -> (in_water: bool, sub_depth: f32, water_type: u8, roofed: bool) {
	if wt.rt == nil do return false, 0, 0, false
	cx, cz := x >> CHUNK_SHIFT, z >> CHUNK_SHIFT
	s := water_slot(cx, cz)
	st := wt.rt.static_tiles[s]
	if st == nil || st.cx != cx || st.cz != cz do return false, 0, 0, false
	lx, lz := x & (CHUNK - 1), z & (CHUNK - 1)
	k := water_local(lx, lz)
	rb := water_read_bank(wt)
	lvl := f32(level)

	// Check Layer 0 first
	if dt := rb.tiles[s]; dt != nil && dt.h[k] > SHOWN {
		fl := st.floor[k]
		top := fl + dt.h[k]
		if fl < lvl && top >= lvl {
			flags := st.flags[k]
			return true, top - lvl, (flags & WF_TYPE_MASK) >> WF_TYPE_SHIFT, (flags & WF_ROOF) != 0
		}
	}
	// Check underground Extra_Spans
	for sp in rb.extra_spans[s] {
		if i32(sp.lx) != lx || i32(sp.lz) != lz || sp.h <= SHOWN do continue
		top := min(sp.y_floor + sp.h, sp.y_ceil)
		if sp.y_floor < lvl && top >= lvl {
			return true, top - lvl, sp.water_type, true
		}
	}
	return false, 0, 0, false
}

// Camera underwater query for Stage 2 Snell's window, TIR, and underwater Beer-Lambert fog.
water_camera_submerged :: proc(wt: ^Water, cam_pos: [3]f64) -> (depth: f32, water_type: u8) {
	wx, wz := i32(math.floor(cam_pos.x)), i32(math.floor(cam_pos.z))
	cx, cz := wx >> CHUNK_SHIFT, wz >> CHUNK_SHIFT
	s := water_slot(cx, cz)
	st := wt.rt.static_tiles[s] if wt.rt != nil else nil
	cy := f32(cam_pos.y)
	if st == nil || st.cx != cx || st.cz != cz {
		if cy < SEA_SURFACE do return SEA_SURFACE - cy, u8(Water_Type.Ocean)
		return 0, 0
	}
	lx, lz := wx & (CHUNK - 1), wz & (CHUNK - 1)
	k := water_local(lx, lz)
	rb := water_read_bank(wt)
	if dt := rb.tiles[s]; dt != nil && dt.h[k] > SHOWN {
		fl := st.floor[k]
		top := fl + dt.h[k]
		if cy >= fl - 0.25 && cy < top {
			return top - cy, (st.flags[k] & WF_TYPE_MASK) >> WF_TYPE_SHIFT
		}
	}
	for sp in rb.extra_spans[s] {
		if i32(sp.lx) != lx || i32(sp.lz) != lz || sp.h <= SHOWN do continue
		top := min(sp.y_floor + sp.h, sp.y_ceil)
		if cy >= sp.y_floor - 0.25 && cy < top {
			return top - cy, sp.water_type
		}
	}
	return 0, 0
}

// Canonical deterministic hash of immutable `S_read` (for 1-thread vs 4-thread & 1x/2x/4x verification).
water_state_hash :: proc(wt: ^Water) -> u64 {
	if wt.rt == nil do return 0
	rb := water_read_bank(wt)
	slots := make([dynamic]Water_Work_Item, context.temp_allocator)
	for s in 0..<WATER_SLOTS {
		if st := wt.rt.static_tiles[s]; st != nil {
			append(&slots, Water_Work_Item{slot = i32(s), cx = st.cx, cz = st.cz})
		}
	}
	slice.sort_by(slots[:], proc(a, b: Water_Work_Item) -> bool {
		if a.cz != b.cz do return a.cz < b.cz
		return a.cx < b.cx
	})
	h := u64(0xcbf29ce484222325)
	mix_val :: proc(h: ^u64, v: $T) {
		val := v
		h^ = h^*1099511628211 ~ hash.fnv64a(slice.bytes_from_ptr(&val, size_of(T)))
	}
	mix_val(&h, rb.tick)
	for it in slots {
		s := int(it.slot)
		st := wt.rt.static_tiles[s]
		mix_val(&h, st.cx)
		mix_val(&h, st.cz)
		h = h*1099511628211 ~ hash.fnv64a(slice.to_bytes(st.floor[:]))
		if dt := rb.tiles[s]; dt != nil {
			h = h*1099511628211 ~ hash.fnv64a(slice.to_bytes(dt.h[:]))
			h = h*1099511628211 ~ hash.fnv64a(slice.to_bytes(dt.qx[:]))
			h = h*1099511628211 ~ hash.fnv64a(slice.to_bytes(dt.qz[:]))
			h = h*1099511628211 ~ hash.fnv64a(slice.to_bytes(dt.foam[:]))
			h = h*1099511628211 ~ hash.fnv64a(slice.to_bytes(dt.turb[:]))
		}
		if len(rb.extra_spans[s]) > 0 {
			h = h*1099511628211 ~ hash.fnv64a(slice.to_bytes(rb.extra_spans[s][:]))
		}
	}
	if len(rb.falls_queue) > 0 {
		h = h*1099511628211 ~ hash.fnv64a(slice.to_bytes(rb.falls_queue[:]))
	}
	for it in rb.floating {
		if it.active do mix_val(&h, it)
	}
	return h
}

// ---- GPU Export Surfaces for Stage 2 (`render-author`) --------------------------------------

// Pack dirty 32x32 chunk tiles from immutable `S_read` into CPU staging structs ready for
// `SDL_UploadToGPUTexture` (`water_floor` R32F, `water_dyn` RGBA16F, `water_flags` R8U).
// Uses worker-prepacked `rb.gpu_tiles[s]` (zero frame-thread f16 conversion!) and dense dirty list.
water_collect_gpu_uploads :: proc(wt: ^Water, out: ^[dynamic]Water_Tile_Upload) {
	if wt.rt == nil || len(wt.rt.gpu_dirty_slots) == 0 do return
	rb := water_read_bank(wt)
	need_scratch := 0
	for si in wt.rt.gpu_dirty_slots {
		s := int(si)
		if wt.rt.static_tiles[s] == nil do continue
		if rb.tiles[s] != nil && (rb.gpu_tiles[s] == nil || !rb.gpu_tiles[s].valid) do need_scratch += 1
	}
	if need_scratch > len(wt.rt.gpu_scratch) do builtin.resize(&wt.rt.gpu_scratch, need_scratch)

	gi := 0
	for si in wt.rt.gpu_dirty_slots {
		s := int(si)
		st := wt.rt.static_tiles[s]
		if st == nil || (!st.floor_dirty && !wt.rt.gpu_dirty[s]) do continue

		dyn_ptr: ^[WATER_CELLS][4]f16
		flg_ptr: ^[WATER_CELLS]u8
		wblocks := u16(0)
		mn_fl := f32(1e9)
		mx_top := f32(-1e9)
		dt := rb.tiles[s]
		if dt == nil {
			dyn_ptr = &wt.rt.dry_dyn
			flg_ptr = &st.flags
		} else if gt := rb.gpu_tiles[s]; gt != nil && gt.valid {
			dyn_ptr = &gt.dyn
			flg_ptr = &gt.flags
			wblocks = gt.wet_blocks
			mn_fl = gt.min_floor
			mx_top = gt.max_top
		} else {
			sc := &wt.rt.gpu_scratch[gi]
			gi += 1
			water_pack_tile_gpu_simd(st, dt, sc)
			dyn_ptr = &sc.dyn
			flg_ptr = &sc.flags
			wblocks = sc.wet_blocks
			mn_fl = sc.min_floor
			mx_top = sc.max_top
		}

		append(out, Water_Tile_Upload{
			slot             = si,
			cx               = st.cx,
			cz               = st.cz,
			tx               = u32((st.cx & (WATER_SPAN - 1)) * CHUNK),
			tz               = u32((st.cz & (WATER_SPAN - 1)) * CHUNK),
			floor_dirty      = st.floor_dirty,
			dyn_dirty        = wt.rt.gpu_dirty[s] || st.floor_dirty,
			wet_mask_changed = wt.rt.wet_mask_changed[s] || st.floor_dirty,
			calm             = rb.calm_flags[s],
			wet              = rb.wet[s],
			wet_blocks       = wblocks,
			min_floor        = mn_fl,
			max_top          = mx_top,
			floor_data       = &st.floor,
			dyn_data         = dyn_ptr,
			flags_data       = flg_ptr,
		})
	}
}

// Clear GPU upload dirty flags after Stage 2 has submitted the copy pass (O(dirty), no 1024-slot scan!).
water_ack_gpu_uploads :: proc(wt: ^Water) {
	if wt.rt == nil do return
	for si in wt.rt.gpu_dirty_slots {
		s := int(si)
		wt.rt.gpu_dirty[s] = false
		wt.rt.wet_mask_changed[s] = false
		if st := wt.rt.static_tiles[s]; st != nil do st.floor_dirty = false
	}
	clear(&wt.rt.gpu_dirty_slots)
}

// Active-cut-band sparse underground span override (`water_sub_floor` R32F, `water_sub_depth` R16F)
// populated ONLY for chunks containing wet `extra_spans > 0` near `cut_level`.
water_collect_sub_uploads :: proc(wt: ^Water, cut_level: f32, out: ^[dynamic]Water_Sub_Upload) {
	if wt.rt == nil do return
	rb := water_read_bank(wt)
	if rb.extra_span_count == 0 do return
	for s in 0..<WATER_SLOTS {
		if len(rb.extra_spans[s]) == 0 do continue
		st := wt.rt.static_tiles[s]
		if st == nil do continue
		u := Water_Sub_Upload{
			slot = i32(s),
			cx   = st.cx,
			cz   = st.cz,
			tx   = u32((st.cx & (WATER_SPAN - 1)) * CHUNK),
			tz   = u32((st.cz & (WATER_SPAN - 1)) * CHUNK),
		}
		for &fl in u.sub_floor do fl = WALL
		best_dist: [WATER_CELLS]f32
		for &bd in best_dist do bd = 1e9

		for sp in rb.extra_spans[s] {
			if sp.h <= SHOWN do continue
			// Select the wet span nearest at or below cut_level (or closest below ceiling if no cut).
			if cut_level < 1e8 && sp.y_floor > cut_level + 1.0 do continue
			k := water_local(i32(sp.lx), i32(sp.lz))
			dist := abs(cut_level - (sp.y_floor + min(sp.h, sp.y_ceil - sp.y_floor))) if cut_level < 1e8 else -sp.y_floor
			if dist < best_dist[k] {
				best_dist[k] = dist
				u.sub_floor[k] = sp.y_floor
				u.sub_depth[k] = f32_to_f16_fast(min(sp.h, sp.y_ceil - sp.y_floor))
				u.has_wet = true
			}
		}
		if u.has_wet do append(out, u)
	}
}

// Read-only packed step-sheet + 3-segment parabolic drop quads built off-thread on the water worker.
water_packed_sheets :: proc(wt: ^Water) -> (quads: []Water_Quad, origin_xz: [2]i32, ver: u64) {
	if wt.rt == nil do return nil, {}, 0
	rb := water_read_bank(wt)
	return rb.packed_sheets[:], rb.sheets_origin, rb.sheets_ver
}

// Read-only compact surface quads for wet underground `Extra_Span`s built off-thread.
water_packed_sub_quads :: proc(wt: ^Water) -> (quads: []Water_Quad, origin_xz: [2]i32, ver: u64) {
	if wt.rt == nil do return nil, {}, 0
	rb := water_read_bank(wt)
	return rb.packed_sub_quads[:], rb.sheets_origin, rb.sub_quads_ver
}

// ---- Off-Thread Cached Step-Sheets, 3-Segment Parabolic Drops & Subterranean Quads ----------

@(private="file")
water_run_geom_workers :: proc(wt: ^Water, bank: ^Water_Bank, n_work: int) {
	for {
		idx := sync.atomic_add(&wt.rt.job_next, 1)
		if idx >= n_work do break
		water_rebuild_slot_geometry(wt, bank, int(wt.rt.geom_work[idx]))
	}
}

@(private="file")
water_rebuild_slot_geometry :: proc(wt: ^Water, bank: ^Water_Bank, s: int) #no_bounds_check {
	clear(&wt.rt.geom_sheets[s])
	clear(&wt.rt.geom_sub[s])
	st := wt.rt.static_tiles[s]
	if st == nil do return
	cx, cz := st.cx, st.cz

	// 1. Subterranean wet Extra_Span surface quads (chunk-local coordinates; roof = 1 -> +8.0 in more.w).
	for sp in bank.extra_spans[s] {
		if sp.h <= SHOWN do continue
		fx, fz := f32(sp.lx), f32(sp.lz)
		d_vis := min(sp.h, max(sp.y_ceil - sp.y_floor - 0.02, 0.02))
		y := sp.y_floor + d_vis
		inv := 1.0 / max(sp.h, 0.08)
		vx := clamp(sp.qx*inv, -PREISSMANN_U_MAX, PREISSMANN_U_MAX)
		vz := clamp(sp.qz*inv, -PREISSMANN_U_MAX, PREISSMANN_U_MAX)
		m := [4]f32{vx, vz, d_vis, clamp(f32(sp.foam), 0, 1) + 8.0}
		append(&wt.rt.geom_sub[s], Water_Quad{
			p    = {{fx, y, fz}, {fx + 1, y, fz}, {fx, y, fz + 1}, {fx + 1, y, fz + 1}},
			more = {m, m, m, m},
		})
	}

	// 2. Step-sheets (drop in [0.06, 0.45] m, LEAN = 0.12) & 3-segment parabolic drops (drop > 0.45 m).
	dt := bank.tiles[s]
	if dt == nil || !bank.wet[s] || bank.calm_flags[s] do return

	// Hoist all 4 cardinal neighbor tile pointers once (zero per-cell water_slot lookups!).
	get_nb :: #force_inline proc(wt: ^Water, bank: ^Water_Bank, ncx, ncz: i32) -> (^Water_Static_Tile, ^Water_Dyn_Tile) {
		ns := water_slot(ncx, ncz)
		nst := wt.rt.static_tiles[ns]
		if nst != nil && nst.cx == ncx && nst.cz == ncz do return nst, bank.tiles[ns]
		return nil, nil
	}
	st_e, dt_e := get_nb(wt, bank, cx + 1, cz)
	st_w, dt_w := get_nb(wt, bank, cx - 1, cz)
	st_s, dt_s := get_nb(wt, bank, cx, cz + 1)
	st_n, dt_n := get_nb(wt, bank, cx, cz - 1)

	wx0, wz0 := cx*CHUNK, cz*CHUNK
	n_drops := int(st.n_near_drops)

	LEAN :: f32(0.12)
	sides := [4][6]i32{{1, 0, 1, 3, 0, 0}, {-1, 0, 0, 2, 1, 1}, {0, 1, 2, 3, 0, 0}, {0, -1, 0, 1, 0, 1}}

	for lz in i32(0)..<CHUNK {
		row := int(lz) * CHUNK
		for lx in i32(0)..<CHUNK {
			k := row + int(lx)
			d_here := dt.h[k]
			if d_here <= SHOWN do continue
			fl_here := st.floor[k]
			top_here := fl_here + d_here
			interior := lx > 0 && lx < CHUNK - 1 && lz > 0 && lz < CHUNK - 1
			if interior {
				low := min(st.floor[k - 1] + dt.h[k - 1], st.floor[k + 1] + dt.h[k + 1],
				           st.floor[k - CHUNK] + dt.h[k - CHUNK], st.floor[k + CHUNK] + dt.h[k + CHUNK])
				if top_here - low < 0.04 do continue
			}

			near_gen_fall := false
			if n_drops > 0 {
				wxf, wzf := f32(wx0 + lx) + 0.5, f32(wz0 + lz) + 0.5
				for di in 0..<n_drops {
					dm := st.near_drops[di]
					dx, dz := wxf - dm.x, wzf - dm.z
					if dx*dx + dz*dz <= dm.r2 {
						near_gen_fall = true
						break
					}
				}
			}

			Sheet :: struct { kind: u8, below: f32, drop: f32 }   // 0=none, 1=lean-out, 2=parabolic
			sheets: [4]Sheet
			any_sheet := false
			for n in 0..<4 {
				nst: ^Water_Static_Tile
				ndt: ^Water_Dyn_Tile
				nk: int
				switch n {
				case 0: // +X
					if lx < CHUNK - 1 { nst, ndt, nk = st, dt, k + 1 }
					else              { nst, ndt, nk = st_e, dt_e, row }
				case 1: // -X
					if lx > 0         { nst, ndt, nk = st, dt, k - 1 }
					else              { nst, ndt, nk = st_w, dt_w, row + CHUNK - 1 }
				case 2: // +Z
					if lz < CHUNK - 1 { nst, ndt, nk = st, dt, k + CHUNK }
					else              { nst, ndt, nk = st_s, dt_s, int(lx) }
				case 3: // -Z
					if lz > 0         { nst, ndt, nk = st, dt, k - CHUNK }
					else              { nst, ndt, nk = st_n, dt_n, (CHUNK - 1)*CHUNK + int(lx) }
				}
				if nst == nil do continue
				n_fl := nst.floor[nk]
				n_d := ndt.h[nk] if ndt != nil else f32(0)
				below := n_fl + n_d if n_d > SHOWN else n_fl
				drop := top_here - below
				if drop < 0.06 do continue
				if near_gen_fall && (drop > 0.45 || fl_here - n_fl > 1.0) do continue
				if drop > FALL_MIN && nst.hold[nk] > n_fl do continue
				if drop <= 0.45 {
					sheets[n] = {1, below, drop}
					any_sheet = true
				} else if d_here >= 0.04 {
					sheets[n] = {2, below, drop}
					any_sheet = true
				}
			}
			if !any_sheet do continue

			inv_h := 1.0 / max(d_here, 0.08)
			vx := clamp(dt.qx[k]*inv_h, -WATER_U_MAX, WATER_U_MAX)
			vz := clamp(dt.qz[k]*inv_h, -WATER_U_MAX, WATER_U_MAX)
			roof_add := f32(8.0) if (st.flags[k] & WF_ROOF) != 0 else f32(0.0)
			fx, fz := f32(lx), f32(lz)

			for side, n in sides {
				sh := sheets[n]
				if sh.kind == 0 do continue
				dir := [2]f32{f32(side[0]), f32(side[1])}
				if sh.kind == 1 {
					top, foot: [2][3]f32
					white := clamp((sh.drop - 0.06)/0.40, 0, 1) + roof_add
					m := [4]f32{vx, vz, d_here, white}
					for c_idx, e in ([2]i32{side[2], side[3]}) {
						out_v, low := dir*LEAN, sh.below
						round := (2 if c_idx >> 1 == 1 else 3) if side[0] != 0 else (0 if c_idx & 1 == 1 else 1)
						if sheets[round].kind == 1 {
							out_v += [2]f32{f32(sides[round][0]), f32(sides[round][1])}*LEAN
							low = min(low, sheets[round].below)
						}
						top[e] = {fx + f32(c_idx & 1), top_here, fz + f32(c_idx >> 1)}
						foot[e] = {top[e].x + out_v.x, min(low, top_here), top[e].z + out_v.y}
					}
					append(&wt.rt.geom_sheets[s], Water_Quad{{top[0], top[1], foot[0], foot[1]}, {m, m, m, m}})
				} else {
					SEGS :: 3
					fall_t := math.sqrt(2.0*sh.drop/WATER_GRAVITY)
					v_out := clamp(max(vx*dir.x + vz*dir.y, 0.55), 0.55, 3.5)
					unit := max(d_here*v_out, 0.08)
					c0, c1 := side[2], side[3]
					p_top0 := [3]f32{fx + f32(c0 & 1), top_here, fz + f32(c0 >> 1)}
					p_top1 := [3]f32{fx + f32(c1 & 1), top_here, fz + f32(c1 >> 1)}
					prev0, prev1 := p_top0, p_top1
					prev_t := f32(0)
					for seg in 1..=SEGS {
						t := fall_t * f32(seg) / f32(SEGS)
						out_dist := LEAN + v_out*t
						y_seg := max(top_here - 0.5*WATER_GRAVITY*t*t, sh.below)
						cur0 := [3]f32{p_top0.x + dir.x*out_dist, y_seg, p_top0.z + dir.y*out_dist}
						cur1 := [3]f32{p_top1.x + dir.x*out_dist, y_seg, p_top1.z + dir.y*out_dist}
						append(&wt.rt.geom_sheets[s], Water_Quad{
							p = {prev0, prev1, cur0, cur1},
							more = {
								{-1, prev_t, 0.5, -4.0 - unit},
								{ 1, prev_t, 0.5, -4.0 - unit},
								{-1, t,      0.5, -4.0 - unit},
								{ 1, t,      0.5, -4.0 - unit},
							},
						})
						prev0, prev1, prev_t = cur0, cur1, t
					}
				}
			}
		}
	}
}

@(private="file")
water_build_packed_geometry :: proc(wt: ^Water, bank: ^Water_Bank, use_pool: bool) {
	if !wt.rt.geom_any_dirty && bank.sheets_ver == wt.rt.sheets_ver_seq && bank.sub_quads_ver == wt.rt.sheets_ver_seq {
		return
	}
	wt.rt.geom_any_dirty = false

	// Collect dirty loaded slots to rebuild (O(loaded), not 1024).
	clear(&wt.rt.geom_work)
	for si in wt.rt.loaded_slots {
		s := int(si)
		if wt.rt.geom_dirty[s] {
			wt.rt.geom_dirty[s] = false
			append(&wt.rt.geom_work, si)
		}
	}

	n_work := len(wt.rt.geom_work)
	if n_work > 0 {
		if use_pool && wt.num_threads > 1 && n_work >= 4 {
			sync.lock(&wt.rt.pool_mutex)
			wt.rt.job_kind = .Geom
			wt.rt.job_src = bank
			wt.rt.job_dst = bank
			wt.rt.job_n_work = n_work
			wt.rt.job_next = 0
			wt.rt.job_active_workers = wt.num_threads - 1
			wt.rt.job_gen += 1
			sync.unlock(&wt.rt.pool_mutex)
			sync.cond_broadcast(&wt.rt.worker_wake)

			water_run_geom_workers(wt, bank, n_work)

			sync.lock(&wt.rt.pool_mutex)
			for wt.rt.job_active_workers > 0 do sync.cond_wait(&wt.rt.workers_done_cond, &wt.rt.pool_mutex)
			sync.unlock(&wt.rt.pool_mutex)
		} else {
			for si in wt.rt.geom_work {
				water_rebuild_slot_geometry(wt, bank, int(si))
			}
		}
		for si in wt.rt.geom_work {
			s := int(si)
			set_geom_nonempty(wt, s, len(wt.rt.geom_sheets[s]) > 0 || len(wt.rt.geom_sub[s]) > 0)
		}
		wt.rt.sheets_ver_seq += 1
	}

	bank.sheets_ver = wt.rt.sheets_ver_seq
	bank.sub_quads_ver = wt.rt.sheets_ver_seq
	clear(&bank.packed_sheets)
	clear(&bank.packed_sub_quads)

	// Iterate ONLY non-empty geometry slots via 16-word bitset (canonical 0..1023 order!).
	min_cx, min_cz := max(i32), max(i32)
	has_any := false
	for word, wi in wt.rt.geom_nonempty {
		m := word
		for m != 0 {
			bit := intrinsics.count_trailing_zeros(m)
			m &= m - 1
			s := wi*64 + int(bit)
			st := wt.rt.static_tiles[s]
			if st == nil {
				set_geom_nonempty(wt, s, false)
				continue
			}
			min_cx = min(min_cx, st.cx)
			min_cz = min(min_cz, st.cz)
			has_any = true
		}
	}
	if !has_any {
		bank.sheets_origin = {}
		return
	}
	origin_x, origin_z := min_cx*CHUNK, min_cz*CHUNK
	bank.sheets_origin = {origin_x, origin_z}

	for word, wi in wt.rt.geom_nonempty {
		m := word
		for m != 0 {
			bit := intrinsics.count_trailing_zeros(m)
			m &= m - 1
			s := wi*64 + int(bit)
			st := wt.rt.static_tiles[s]
			if st == nil do continue
			ox, oz := f32(st.cx*CHUNK - origin_x), f32(st.cz*CHUNK - origin_z)
			for q in wt.rt.geom_sheets[s] {
				out_q := q
				for i in 0..<4 do out_q.p[i] += {ox, 0, oz}
				append(&bank.packed_sheets, out_q)
			}
			for q in wt.rt.geom_sub[s] {
				out_q := q
				for i in 0..<4 do out_q.p[i] += {ox, 0, oz}
				append(&bank.packed_sub_quads, out_q)
			}
		}
	}
}

water_detail :: proc(wt: ^Water, key: Key, present: bool) {
	i := water_slot(key.x, key.z)
	if wt.detail[i] == u8(present) do return
	wt.detail[i] = u8(present)
	wt.mask_stale = true
}
