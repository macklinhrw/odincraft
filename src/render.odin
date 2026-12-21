package main

import "base:intrinsics"
import "core:encoding/endian"
import "core:fmt"
import "core:bytes"
import "core:hash"
import "core:image/png"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "core:sync"
import sdl "vendor:sdl3"

// Drawing. A frame is:
//   1. One batched GPU copy pass from persistent staging buffers (dirty toroidal water
//      tiles, underground cut-band overrides, drowned plants, cut caps, live curved waterfalls,
//      packed step sheets/sub-quads, creatures/floating debris, compute impulses & emitters).
//   2. Tier 2 GPU compute hydrodynamics (3-cascade 256^2 Horvath TMA Stockham 2D IFFT ocean,
//      512^2 0.25 m flow-advected local ripple PDE, 512^2 advected foam/turbidity/wetness,
//      and 16K ballistic waterfall spray & plunge mist particles).
//   3. Four cached sun shadow cascades and a half-size cloud layer (skipped from above).
//   4. Single-pass 4x MSAA linear HDR (R16G16B16A16_FLOAT) scene pass resolving to g.scene
//      (depth D32_FLOAT DONT_CARE): terrain, solid caps, leaves, plants, boxes, sky, then
//      split premultiplied-alpha water pipelines in strict order:
//        g.pool -> g.river -> g.water -> g.water_cap -> g.falls -> g.mist.
//   5. Final fs_present (ACES tone map + gamma 1/2.2 + dither) to swapchain or g.sdr
//      (for --shot and --video).

SHADERS    :: #load("shaders.metal", string)
BLOCKS     :: #load("../assets/blocks.png")   // the faces of every block, drawn by tools/blocks.py: a row for each material, its top then its side
PLANTS     :: #load("../assets/plants.png")   // the ground plants' pictures, by tools/blocks.py: a row for each, its lower picture then any upper one
TILE       :: 16
TILE_LEVELS :: 5     // 16, 8, 4, 2, 1. SDL clamps sampling to level zero unless max_lod is set.
SHADOW_RES    :: 2048
CLOUD_MAP_RES :: 512
CLOUD_MAP_R   :: f32(12288.0)   // half-extent in metres of the pre-baked 2D cloud_top(fine=0) map (48 m/texel)
LEAF_FAR      :: 72             // metres within which leaves are seen through
EARTH      :: 7.4e6  // metres: the world is drawn round (drawn, shaders.metal), on the Earth's radius lengthened for refraction
SEA_GRID    :: 128      // high nearshore density to eliminate drawn() chord mismatch at 256 m
FFT_N       :: 256
RIPPLE_N    :: 512
PARTICLE_MAX :: 16384
EMITTER_MAX :: 64
HDR_FORMAT  :: sdl.GPUTextureFormat.R16G16B16A16_FLOAT
BOX_MAX    :: 8192   // creatures' boxes drawn a frame at most
FOV        :: 70.0   // vertical, degrees, in first person
NO_CUT     :: 1e9    // the cut's level when the world is not cut (above.odin)
NEAR       :: 0.1
DARK       :: 150    // metres under the sea past which the ground is drawn black, so casts no shadow worth drawing; as in shaders.metal

// Shadow cascades: how far each reaches from the camera, the finest level of detail drawn
// into it, and how many frames pass between redraws. A far cascade cannot resolve single
// blocks, so it does not draw them, and it covers so much ground that the camera barely
// moves across it in a few frames. The second and third take turns, a frame each: between them
// they draw every tree in a kilometre, which is most of what a wooded view costs. Each draws
// only the chunks that can shade ground in view (see the shadow pass in `render`).
CASCADE_RADIUS    :: [4]f32{64, 256, 1024, 4096}
CASCADE_MIN_LEVEL :: [4]i32{0, 0, 1, 3}
CASCADE_INTERVAL  :: [4]int{1, 2, 2, 4}

// Casters are culled against the view as well as the sun. Even a turn in
// place or a resize can expose ground missing from the previous map.
Shadow_View :: struct {
	eye, focus: [3]f64,
	sun:        [3]f32,
	yaw, pitch, tan_x, tan_y: f32,
	level:      f64,
	bare:       bool,
	meshes, volume: int,
}

Cascade_Stamp :: struct {
	eye, focus:   [3]f64,
	sun:          [3]f32,
	yaw, pitch, tan_x, tan_y: f32,
	level:        f64,
	bare:         bool,
}

Shadow_Cache :: struct {
	view:    Shadow_View,
	current: [4]bool,
	day:     bool,
	stamps:  [4]Cascade_Stamp,
}

// A moving view keeps the staggered schedule. After motion stops, each
// layer gets its last turn. At first light every layer needs valid depth.
shadow_updates :: proc(cache: ^Shadow_Cache, view: Shadow_View, frame: int) -> (draw: [4]bool) {
	if view.sun.y <= -0.04 {   // daylight_colours and shadow_at
		cache^ = {}
		return
	}
	if view != cache.view {
		cache.view = view
		cache.current = {}
	}
	for interval, i in CASCADE_INTERVAL {
		draw[i] = !cache.day || !cache.current[i] && frame % interval == i % interval
		cache.current[i] ||= draw[i]
	}
	cache.day = true
	return
}

// Per-cascade geometric validity check: a rendered cascade remains exact across translations
// strictly inside both the 0.10*r lookup margin and the 0.07*r caster frustum margin, small
// turns inside WIDE=1.4, and sub-texel sun shifts, unless an overlapping chunk changed.
shadow_updates_spatial :: proc(cache: ^Shadow_Cache, view: Shadow_View, frame: int,
                               l_right, l_up, light: [3]f32, dirty: []Shadow_Dirty_Box, force_all := false) -> (draw: [4]bool) {
	if view.sun.y <= -0.04 {
		cache^ = {}
		return
	}
	if !cache.day {
		cache.view = view
		cache.current = {true, true, true, true}
		cache.day = true
		stamp := Cascade_Stamp{
			eye = view.eye, focus = view.focus, sun = view.sun,
			yaw = view.yaw, pitch = view.pitch, tan_x = view.tan_x, tan_y = view.tan_y,
			level = view.level, bare = view.bare,
		}
		for i in 0..<4 do cache.stamps[i] = stamp
		return {true, true, true, true}
	}
	cache.view = view
	radius := CASCADE_RADIUS
	min_level := CASCADE_MIN_LEVEL
	abs_r := [3]f64{abs(f64(l_right.x)), abs(f64(l_right.y)), abs(f64(l_right.z))}
	abs_u := [3]f64{abs(f64(l_up.x)), abs(f64(l_up.y)), abs(f64(l_up.z))}
	abs_l := [3]f64{abs(f64(light.x)), abs(f64(light.y)), abs(f64(light.z))}
	// Mark only cascades whose ortho shadow volume overlaps a chunk drawn at or above that
	// cascade's minimum level (mask-only updates at min_level are ignored since force_all draws all quarters).
	if len(dirty) > 0 {
		for i in 0..<4 {
			if !cache.current[i] do continue
			r := f64(radius[i])
			ml := min_level[i]
			cf := cache.stamps[i].focus
			for b in dirty {
				bl := i32(b.level)
				if bl < ml || (b.mask_only && bl == ml) do continue
				dx, dy, dz := b.cx - cf.x, b.cy - cf.y, b.cz - cf.z
				pr := abs(dx*f64(l_right.x) + dy*f64(l_right.y) + dz*f64(l_right.z))
				er := b.half_xz*(abs_r.x + abs_r.z) + b.half_y*abs_r.y
				if pr > r + er do continue
				pu := abs(dx*f64(l_up.x) + dy*f64(l_up.y) + dz*f64(l_up.z))
				eu := b.half_xz*(abs_u.x + abs_u.z) + b.half_y*abs_u.y
				if pu > r + eu do continue
				pl := dx*f64(light.x) + dy*f64(light.y) + dz*f64(light.z)
				el := b.half_xz*(abs_l.x + abs_l.z) + b.half_y*abs_l.y
				if pl > 2*r + el do continue
				cache.current[i] = false
				break
			}
		}
	}
	level_soft := [4]f64{0.5, 0.5, 1.0, 4.0}
	urgent: [4]bool
	for i in 0..<4 {
		s := cache.stamps[i]
		r := f64(radius[i])
		if s.bare != view.bare || s.tan_x != view.tan_x || s.tan_y != view.tan_y || (s.level < NO_CUT) != (view.level < NO_CUT) {
			cache.current[i] = false
			urgent[i] = true
			continue
		}
		if s.level != view.level {
			dl := abs(view.level - s.level)
			if dl >= level_soft[i] || force_all {
				cache.current[i] = false
				if force_all do urgent[i] = true
			}
		}
		ds := view.sun - s.sun
		if ds.x*ds.x + ds.y*ds.y + ds.z*ds.z > 0.0006*0.0006 {
			cache.current[i] = false
		}
		dyaw := abs(view.yaw - s.yaw)
		if dyaw > math.PI do dyaw = abs(dyaw - 2*math.PI)
		if dyaw > 0.08 || abs(view.pitch - s.pitch) > 0.08 {
			cache.current[i] = false
			if dyaw > 0.16 || abs(view.pitch - s.pitch) > 0.16 do urgent[i] = true
		}
		df := view.focus - s.focus
		de := view.eye - s.eye
		dm_sq := max(df.x*df.x + df.y*df.y + df.z*df.z, de.x*de.x + de.y*de.y + de.z*de.z)
		soft := 0.045 * r
		hard := 0.065 * r
		if dm_sq > soft*soft {
			cache.current[i] = false
			if dm_sq > hard*hard do urgent[i] = true
		}
	}
	picked := false
	for i in 0..<4 {
		if cache.current[i] do continue
		if urgent[i] || force_all {
			draw[i] = true
			picked = true
		} else if !picked {
			draw[i] = true
			picked = true
		}
	}
	stamp := Cascade_Stamp{
		eye = view.eye, focus = view.focus, sun = view.sun,
		yaw = view.yaw, pitch = view.pitch, tan_x = view.tan_x, tan_y = view.tan_y,
		level = view.level, bare = view.bare,
	}
	for i in 0..<4 {
		if draw[i] {
			cache.current[i] = true
			cache.stamps[i] = stamp
		}
	}
	_ = frame
	return
}

Cmd_Cache_Key :: struct {
	eye, focus:   [3]f64,
	yaw, pitch, tan_x, tan_y: f32,
	level:        f64,
	bare, above:  bool,
	meshes, volume, cap_ver, island_ver: int,
}

Cmd_Cache :: struct {
	valid:           bool,
	key:             Cmd_Cache_Key,
	terrain_range:   Cmd_Range,
	scene_cap_range: Cmd_Range,
	leaf_pre_range:  Cmd_Range,
	leaf_range:      Cmd_Range,
	plant_range:     Cmd_Range,
	visible_l0:      [dynamic]^Chunk, // visible level-0 chunks, including calm sea and cut water
	quads_drawn:     int,
	plants_drawn:    int,
	sea_visible:     bool,
	far_sea_visible: bool,
	vis_islands:     [dynamic]int,
}

Cloud_Cache_Key :: struct {
	cam_y:        f32,
	cam_r, cam_u, cam_f, cloud, weather, sky_zenith, sky_horizon, sky_misc: [4]f32,
	sun:          [3]f32,
	sunlight, skylight: [3]f32,
	w, h:         u32,
	lifted:       ^sdl.GPUTexture,
}

// GPU compute uniform/storage structs (exact mirrors of shaders.metal).
Fft_U :: struct {
	patch_wind: [4]f32,
	time_param: [4]f32,
	band:       [4]f32,
}
#assert(size_of(Fft_U) == 48)

Ripple_U :: struct {
	origin_shift: [4]f32,
	params:       [4]f32,
	eye_mod:      [4]f32,
}
#assert(size_of(Ripple_U) == 48)

Gpu_Impulse :: struct {
	pos_rad_str: [4]f32,
	dir_kind:    [4]f32,
}
#assert(size_of(Gpu_Impulse) == 32)

Spray_U :: struct {
	origin_dt: [4]f32,
	wind_time: [4]f32,
	counts:    [4]u32,
}
#assert(size_of(Spray_U) == 48)

Gpu_Spray_Emitter :: struct {
	lip_half:  [4]f32,
	land_h:    [4]f32,
	dir_speed: [4]f32,
}
#assert(size_of(Gpu_Spray_Emitter) == 48)

Gpu_Particle :: struct {
	pos_life: [4]f32,
	vel_size: [4]f32,
}
#assert(size_of(Gpu_Particle) == 32)

Gpu :: struct {
	dev:            ^sdl.GPUDevice,
	window:         ^sdl.Window,
	format:         sdl.GPUTextureFormat,
	w, h:           u32,
	color, depth:   ^sdl.GPUTexture,   // multisampled
	scene:          ^sdl.GPUTexture,   // 1x resolved linear HDR RGBA16F
	sdr:            ^sdl.GPUTexture,   // 1x tone-mapped 8-bit SDR target for --shot and --video
	clouds:         ^sdl.GPUTexture,   // the cloud layer along each line of sight, at half size
	cloud_map:      ^sdl.GPUTexture,   // pre-baked 512x512 R16F 2D cloud_top(fine=0) map around camera
	shadow:         ^sdl.GPUTexture,   // one layer per cascade
	shadow_sampler: ^sdl.GPUSampler,
	blocks:         ^sdl.GPUTexture,   // one layer per tile of the atlas
	plant_pics:     ^sdl.GPUTexture,   // the same for the ground plants
	plant_sampler:  ^sdl.GPUSampler,
	block_sampler:  ^sdl.GPUSampler,
	linear:         ^sdl.GPUSampler,
	nearest:        ^sdl.GPUSampler,
	repeat_linear:  ^sdl.GPUSampler,
	repeat_nomip:   ^sdl.GPUSampler,
	clamp_nomip:    ^sdl.GPUSampler,

	// Startup optical water atlases & LUTs (`water_textures_build`).
	wave_atlas:     ^sdl.GPUTexture,
	caustic_tex:    ^sdl.GPUTexture,
	foam_atlas:     ^sdl.GPUTexture,
	porosity_lut:   ^sdl.GPUTexture,

	// Shared toroidal 1024x1024 GPU water simulation textures.
	water_floor:     ^sdl.GPUTexture,  // R32_FLOAT exact world bed elevation
	water_dyn:       ^sdl.GPUTexture,  // RGBA16F: depth, vx, vz, packed_foam_turb
	water_flags:     ^sdl.GPUTexture,  // R8_UINT: WF_* bitmask + Water_Type
	water_sub_floor: ^sdl.GPUTexture,  // R32_FLOAT active-cut-band underground floor
	water_sub_depth: ^sdl.GPUTexture,  // R16_FLOAT active-cut-band underground depth
	slot_loaded:     [WATER_SLOTS]bool,
	slot_has_sub:    [WATER_SLOTS]bool,
	clear_floor:     []f32,            // 1024 floats filled with WALL
	clear_dyn:       [][4]f16,         // 1024 zeros
	clear_flags:     []u8,             // 1024 zeros
	clear_sub_depth: []f16,            // 1024 zeros

	// Tier 2 GPU compute resources (persistent ping-pong textures; NEVER cycled!).
	fft_spec0, fft_spec1:     ^sdl.GPUTexture, // 768x256 RGBA32F static H0 & wavevector/dispersion atlas
	fft_tmp0, fft_tmp1:       ^sdl.GPUTexture, // 768x256 RGBA16F horizontal IFFT output atlas
	fft_disp_2d, fft_grad_2d: ^sdl.GPUTexture, // 768x256 RGBA16F scratch storage write (Metal-safe!)
	fft_disp, fft_grad:       ^sdl.GPUTexture, // D2_ARRAY (3 layers) RGBA16F sampled only
	fft_ready:                bool,
	fft_h0_ready:             bool,
	fft_h0_wind:              f32,
	fft_h0_dir:               [2]f32,
	fft_last_t:               f32,
	fft_last_casc:            u32,
	ripple:                   [2]^sdl.GPUTexture, // 512^2 RG16F ping-pong
	ripple_idx:               int,
	ripple_origin:            [2]i32,
	ripple_inited:            bool,
	ripple_pde_inited:        bool,
	ripple_active:            bool,
	ripple_live_sec:          f32,
	ripple_live:              bool,
	sec_live_sec:             f32,
	shadow_has_water_casters: [2]bool,
	secondary:                [2]^sdl.GPUTexture, // 512^2 RGBA16F ping-pong
	sec_idx:                  int,
	particles:                ^sdl.GPUBuffer,     // 16K Gpu_Particle RW SSBO
	impulses_buf:             ^sdl.GPUBuffer,     // <= 256 Gpu_Impulse RO SSBO
	emitters_buf:             ^sdl.GPUBuffer,     // <= 64 Gpu_Spray_Emitter RO SSBO
	mist_origin:              [2]i32,
	mist_inited:              bool,
	mist_active:              u32,
	mist_live_sec:            f32,

	pool, river, water, water_cap, falls, mist:                       ^sdl.GPUGraphicsPipeline,

	// Compute pipelines.
	cs_fft_spectrum, cs_fft_horiz, cs_fft_vert:              ^sdl.GPUComputePipeline,
	cs_ripple_step, cs_secondary_advect, cs_spray_particles: ^sdl.GPUComputePipeline,

	// Persistent cycled staging transfer buffer & reusable dynamic GPU vertex buffers.
	stage_buf:       ^sdl.GPUTransferBuffer,
	stage_room:      u32,
	shot_staging:    ^sdl.GPUTransferBuffer,
	shot_room:       u32,

	sheets_buf:         ^sdl.GPUBuffer,
	sheets_room:        int,
	sheets_count:       u32,
	sheets_origin:      [2]i32,
	uploaded_sheets_ver: u64,

	sub_quads_buf:       ^sdl.GPUBuffer,
	sub_quads_room:      int,
	sub_quads_count:     u32,
	sub_quads_origin:    [2]i32,
	uploaded_subq_ver:   u64,
	uploaded_sub_ver:    u64,
	uploaded_sub_cut:    f32,
	has_any_sub_cached:  bool,

	falls_live_buf:    ^sdl.GPUBuffer,
	falls_live_room:   int,
	falls_live_count:  u32,
	falls_live_island: ^Formed,
	pool_draws_buf:    ^sdl.GPUBuffer,
	pool_draws_room:   int,

	terrain, terrain_nocut:   ^sdl.GPUGraphicsPipeline,
	leaf_pre, leaf_pre_nocut: ^sdl.GPUGraphicsPipeline,
	leaf, leaf_nocut:         ^sdl.GPUGraphicsPipeline,
	plant, plant_nocut:       ^sdl.GPUGraphicsPipeline,
	shadow_pipe, shadow_nocut: ^sdl.GPUGraphicsPipeline,
	sky, present, cloud_pipe, cloud_map_pipe, box: ^sdl.GPUGraphicsPipeline,
	uploads:        Upload_Batch,
	terrain_arena:  Gpu_Arena,
	plant_arena:    Gpu_Arena,
	cap_buf:        ^sdl.GPUBuffer,
	cap_origins:    ^sdl.GPUBuffer,
	cap_cap:        int,   // capacity in QUAD_PAGE pages
	cap_cache_lvl:  i32,
	cap_cache_bare: bool,
	cap_cache_hash: u64,
	idx_indirect:   ^sdl.GPUBuffer,
	idx_ind_cap:    int,
	quad_indices:   ^sdl.GPUBuffer,
	old_dyn:        [RETIRE_FRAMES][dynamic]^sdl.GPUBuffer,
	dyn_slot:       int,
	cap_ver:        int,
	island_ver:     int,
	island_max_lifted: [dynamic]f32,
	cmd_cache:      Cmd_Cache,
	cloud_valid:    bool,
	cloud_key:      Cloud_Cache_Key,
	cmap_valid:     bool,
	cmap_eye:       [2]f64,
	cmap_drift:     f64,
	cmap_weather:   [2]f32,
	cmap_lifted:    ^sdl.GPUTexture,
	boxes:          ^sdl.GPUBuffer,    // the creatures' boxes, written each frame
	boxes_drawn:    int,
	quads_drawn:    int,
	plants_drawn:   int,
	water_drawn:    int,   // quads of the simulated water
	frame:          int,
	shadows:        Shadow_Cache,
	shadow_layers, shadow_quads: int,   // work submitted this frame
	cascade_vp:     [4]matrix[4, 4]f32,   // each shadow map's view as it was last drawn
	cascade_eye:    [4][3]f64,            // and the eye it was drawn round
	waited:         f64,   // seconds the last frame spent waiting for the display
	unseen:         bool,  // no window is shown: frames are drawn in full and paced as a 120 Hz display would
	uncapped:       bool,  // with unseen: do not sleep to 120 Hz, run flat out for benchmarking
	shown_at:       u64,   // the refresh the last unseen frame was shown at
	drawing:        ^sdl.GPUFence,   // the unseen frame the GPU may still be drawing
	continent_ribbon:       ^sdl.GPUBuffer,
	continent_ribbon_count: u32,
	continent_lifted:       ^sdl.GPUTexture,
	continent_uploaded:     bool,
}

// What to draw.
View :: struct {
	eye:        [3]f64,
	yaw, pitch: f32,
	hour:       f32,    // time of day, 0..24, by the sun
	day:        f32,    // of the year, 0 on 1 January
	weather:    [2]f32, // cover and cloud base forced by --weather, where they are 0 or more
	seconds:    f32,
	clock_seconds: f64,     // authoritative f64 clock for drift-free phase wrapping
	dt:            f32,     // world clock delta this frame
	water_steps:   int,     // number of fixed water ticks this frame, zero when paused
	surf:          bool,    // coastal swash/surf toggle (--surf / --no-surf)
	target:     [3]i32, // block being aimed at, or under the pointer
	has_target: bool,
	crosshair:  bool,
	boxes:      []Box,  // the creatures near enough to see (creatures.odin)
	fov:        f32,    // vertical, degrees
	focus:      [3]f64, // what the shadow maps and the ground plants are centred on: the eye, or from above the ground under the view's middle
	above:      bool,   // the view from above (above.odin): the cloud layer is not drawn, and leaves are drawn whole
	level:      f64,    // the cut: nothing above this height is drawn; NO_CUT for none
	bare:       bool,   // leaves are not drawn
	mark:       [2][3]i32,   // the box of blocks marked, its low corner and its high one
	has_mark:   bool,
}

// Mirrors `Frame` in shaders.metal.
Frame :: struct {
	view_proj: matrix[4, 4]f32,
	shadow_m:  [12][4]f32,
	cascade_r, sun, cam, target, cam_r, cam_u, cam_f, screen, cloud, cloud_map, weather, focus, cut, mark, mark_size: [4]f32,
	sunlight, skylight, bounce: [4]f32,
	eye_i: [4]i32,
	eye_f: [4]f32,
	sky_zenith, sky_horizon, sky_misc: [4]f32,
	cam_world:   [4]f32,
	water_phase: [4]f32,
	gerstner0:   [4]f32,
	gerstner1:   [4]f32,
	water_win:   [4]f32,
	submerged:   [4]f32,
	optics:      [WATER_OPTICS_COUNT]Water_Optics,
	outcrop:     [4]f32,
}
#assert(size_of(Frame) == 928)

// Mirrors `ShadowU` in shaders.metal.
Shadow_U :: struct { vp: matrix[4, 4]f32, cut: [4]f32, eye_i: [4]i32, eye_f: [4]f32 }

Cmd_Range :: struct { first, count: u32 }

// Advance deferred GPU resource retirement rings once per frame.
gpu_tick :: proc(g: ^Gpu) {
	upload_tick(&g.uploads, g.dev)
	arena_tick(&g.terrain_arena, g.dev)
	arena_tick(&g.plant_arena, g.dev)
	g.dyn_slot = (g.dyn_slot + 1) % RETIRE_FRAMES
	for b in g.old_dyn[g.dyn_slot] do sdl.ReleaseGPUBuffer(g.dev, b)
	clear(&g.old_dyn[g.dyn_slot])
}

// Flush pending uploads on their own command buffer only when a frame skips render() (e.g. video preroll).
gpu_flush_standalone :: proc(g: ^Gpu) {
	if len(g.uploads.ops) == 0 do return
	cmd := sdl.AcquireGPUCommandBuffer(g.dev)
	upload_flush(&g.uploads, g.dev, cmd)
	_ = sdl.SubmitGPUCommandBuffer(cmd)
}

// Precomputed material LUTs for cap_build_chunk (1-byte lookup instead of TRAITS + GRAIN lookups).
cap_lut_inited: bool
cap_grain_lut:  [Mat]Mat
cap_is_leaf:    [Mat]bool

cap_init_luts :: proc() {
	if cap_lut_inited do return
	for m in Mat {
		cap_grain_lut[m] = GRAIN[m][0] if GRAIN[m] != {} else m
		cap_is_leaf[m] = is(m, LEAVES)
	}
	cap_lut_inited = true
}

// Build the 2D greedy-merged cut-cap mesh for a single visible level-0 chunk at (level, bare).
// Reuses c.cap_quads capacity and cached c.island to avoid per-level heap/lookup churn.
cap_build_chunk :: proc(c: ^Chunk, level: i32, bare: bool) #no_bounds_check {
	clear(&c.cap_quads)
	c.cap_level, c.cap_bare, c.cap_built = level, bare, c.cap_ver
	ly := level - 1 - c.y_base   // the layer under the level
	if ly >= c.h do return       // the level passes over everything here
	if !cap_lut_inited do cap_init_luts()
	mats: [CHUNK*CHUNK]Mat = ---
	row_mask: [CHUNK]u32
	any_solid := false
	all_full := true
	if ly < 0 {
		isl := c.island
		if isl == nil || !is_formed(isl) {
			q := quad(0, level - c.y_base, 0, CHUNK, CHUNK, 2, .Sand, OPEN, {})
			q.info |= CAP
			append(&c.cap_quads, q)
			return
		}
		was := here
		if was != isl do bind(isl)
		defer if was != isl do bind(was)
		has_over := ly + 1 >= 0 && ly + 1 < c.h
		fy := f32(level - 1) + 0.5
		if !has_over && ly + 1 < 0 {
			// Pure bedrock slice strictly below the block volume: hoist stack table and skip
			// aureole/crush lookups on the 99% normal-rock fast path; emit 1 quad when uniform!
			under := raw_data(c.under)
			table0 := raw_data(rocks.table[0][:])
			cover_at := rocks.cover_at
			first_m := Mat.Air
			uniform := true
			for z in 0..<i32(CHUNK) {
				row_k := int(z + 1)*P + 1
				row_m := int(z)*CHUNK
				for x in 0..<i32(CHUNK) {
					u := under[row_k + int(x)]
					m: Mat
					if fy >= u.roof + AUREOLE && !u.crush {
						pos := (fy - u.base - STACK_LO) if fy < u.cover else ((fy - u.cover) + cover_at)
						idx := int(pos)
						if idx < 0 do idx = 0
						else if idx >= STACK_LEN do idx = STACK_LEN - 1
						m = table0[idx]
					} else {
						m = block_rock(fy, u, 0)
					}
					mats[row_m + int(x)] = m
					if z == 0 && x == 0 do first_m = m
					else if m != first_m do uniform = false
				}
				row_mask[z] = 0xFFFF_FFFF
			}
			if uniform {
				q := quad(0, level - c.y_base, 0, CHUNK, CHUNK, 2, first_m, OPEN, {})
				q.info |= CAP
				append(&c.cap_quads, q)
				return
			}
			any_solid = true
		} else {
			layer1 := raw_data(c.blocks[int(ly + 1)*P*P:]) if has_over else nil
			for z in 0..<i32(CHUNK) {
				row_k := int(z + 1)*P + 1
				row_m := int(z)*CHUNK
				mask := u32(0)
				for x in 0..<i32(CHUNK) {
					k := row_k + int(x)
					over := layer1[k] if has_over else (Mat.Air if ly + 1 >= c.h else Mat.Stone)
					if over == .Air || cap_is_leaf[over] {
						mats[row_m + int(x)] = .Air
						continue
					}
					m := under_rock(c, k, level - 1, false)
					if m == .Air || (bare && cap_is_leaf[m]) {
						mats[row_m + int(x)] = .Air
					} else {
						mats[row_m + int(x)] = cap_grain_lut[m]
						mask |= u32(1) << uint(x)
					}
				}
				row_mask[z] = mask
				if mask != 0 do any_solid = true
				if mask != 0xFFFF_FFFF do all_full = false
			}
		}
	} else {
		layer0 := raw_data(c.blocks[int(ly)*P*P:])
		has_over := ly + 1 < c.h
		if !has_over do return
		layer1 := raw_data(c.blocks[int(ly + 1)*P*P:])
		for z in 0..<i32(CHUNK) {
			row_k := int(z + 1)*P + 1
			row_m := int(z)*CHUNK
			mask := u32(0)
			for x in 0..<i32(CHUNK) {
				k := row_k + int(x)
				m := layer0[k]
				if m == .Air do continue
				over := layer1[k]
				if over == .Air do continue
				m_leaf := cap_is_leaf[m]
				if (cap_is_leaf[over] && !m_leaf) || (bare && m_leaf) do continue
				mats[row_m + int(x)] = cap_grain_lut[m]
				mask |= u32(1) << uint(x)
			}
			row_mask[z] = mask
			if mask != 0 do any_solid = true
			if mask != 0xFFFF_FFFF do all_full = false
		}
	}
	if !any_solid do return
	if all_full {
		first_m := mats[0]
		uniform := true
		for k in 1..<CHUNK*CHUNK {
			if mats[k] != first_m { uniform = false; break }
		}
		if uniform {
			q := quad(0, level - c.y_base, 0, CHUNK, CHUNK, 2, first_m, OPEN, {})
			q.info |= CAP
			append(&c.cap_quads, q)
			return
		}
	}
	for z in 0..<i32(CHUNK) {
		for row_mask[z] != 0 {
			x := i32(intrinsics.count_trailing_zeros(row_mask[z]))
			m := mats[z*CHUNK + x]
			rw := i32(1)
			for x + rw < CHUNK && (row_mask[z] & (u32(1) << uint(x + rw))) != 0 && mats[z*CHUNK + x + rw] == m do rw += 1
			bits := (u32(0xFFFF_FFFF) if rw == 32 else ((u32(1) << uint(rw)) - 1)) << uint(x)
			rh := i32(1)
			grow_z: for z + rh < CHUNK {
				if (row_mask[z + rh] & bits) != bits do break
				row := (z + rh)*CHUNK + x
				for dx in 0..<rw do if mats[row + dx] != m do break grow_z
				rh += 1
			}
			for dz in 0..<rh do row_mask[z + dz] &~= bits
			// FACE_U[2] = +Z (a = rh), FACE_V[2] = +X (b = rw).
			q := quad(x, level - c.y_base, z, rh, rw, 2, m, OPEN, {})
			q.info |= CAP
			append(&c.cap_quads, q)
		}
	}
}

// Fast material-agnostic cut-cap builder for off-screen shadow-only L0 chunks.
// vs_shadow ignores material, so pure bedrock emits 1 quad (0 block_rock calls) and in-volume
// slices greedy-merge purely via 32-bit row bitmasks.
cap_build_shadow_only :: proc(c: ^Chunk, level: i32, bare: bool, out: ^[dynamic]Quad) #no_bounds_check {
	ly := level - 1 - c.y_base
	if ly >= c.h do return
	if ly + 1 < 0 {
		q := quad(0, level - c.y_base, 0, CHUNK, CHUNK, 2, .Stone, OPEN, {})
		q.info |= CAP
		append(out, q)
		return
	}
	row_mask: [CHUNK]u32
	if ly < 0 {
		has_over := ly + 1 >= 0 && ly + 1 < c.h
		if !has_over {
			q := quad(0, level - c.y_base, 0, CHUNK, CHUNK, 2, .Stone, OPEN, {})
			q.info |= CAP
			append(out, q)
			return
		}
		layer1 := c.blocks[int(ly + 1)*P*P:]
		for z in 0..<i32(CHUNK) {
			row_k := int(z + 1)*P + 1
			mask := u32(0)
			for x in 0..<i32(CHUNK) {
				over := layer1[row_k + int(x)]
				if over != .Air && !is(over, LEAVES) do mask |= u32(1) << uint(x)
			}
			row_mask[z] = mask
		}
	} else {
		layer0 := c.blocks[int(ly)*P*P:]
		has_over := ly + 1 < c.h
		layer1 := c.blocks[int(ly + 1)*P*P:] if has_over else nil
		for z in 0..<i32(CHUNK) {
			row_k := int(z + 1)*P + 1
			mask := u32(0)
			for x in 0..<i32(CHUNK) {
				m := layer0[row_k + int(x)]
				over := layer1[row_k + int(x)] if has_over else Mat.Air
				if m != .Air && over != .Air && !(is(over, LEAVES) && !is(m, LEAVES)) && !(bare && is(m, LEAVES)) {
					mask |= u32(1) << uint(x)
				}
			}
			row_mask[z] = mask
		}
	}
	for z in 0..<i32(CHUNK) {
		for row_mask[z] != 0 {
			m := row_mask[z]
			x := i32(intrinsics.count_trailing_zeros(m))
			shifted := m >> uint(x)
			rw := i32(intrinsics.count_trailing_zeros(~shifted))
			if x + rw > CHUNK do rw = CHUNK - x
			bits := (u32(0xFFFF_FFFF) if rw == 32 else ((u32(1) << uint(rw)) - 1)) << uint(x)
			rh := i32(1)
			for z + rh < CHUNK && (row_mask[z + rh] & bits) == bits do rh += 1
			for dz in 0..<rh do row_mask[z + dz] &~= bits
			q := quad(x, level - c.y_base, z, rh, rw, 2, .Stone, OPEN, {})
			q.info |= CAP
			append(out, q)
		}
	}
}

// Rebuild stale visible cut-cap chunks on demand directly on the frame thread.
caps_build_stale :: proc(stale: []^Chunk, level: i32, bare: bool) {
	for c in stale do cap_build_chunk(c, level, bare)
}

// The sky through the year, from the 1991-2020 normals at Tanegashima (30.7° N, 25 m high, the
// nearest low island to this latitude): each month's mean cover is the share of its daylight
// without sunshine. Each spell draws a cover around the month's mean and a cloud base, and the
// weather passes from one spell to the next; the clouds drift on the wind at `wind` m/s.
Sky :: struct {
	cover:       [12]f32,
	spell, deck: f32,      // days a spell lasts; metres from the cloud base to the deck's top
	base:        [2]f32,   // metres, the lowest and highest cloud base
	wind:        f32,
}
SKY := Sky{cover = {0.66, 0.62, 0.62, 0.57, 0.62, 0.73, 0.48, 0.45, 0.54, 0.55, 0.59, 0.62}, spell = 2, deck = 300, base = {250, 1000}, wind = 8}

// The cover (0 clear to 1 overcast) and cloud base at a time, the same for the same seed.
FAIR :: 0.3   // cloud cover under which a day counts as fair
weather_at :: proc(day, hour: f32) -> (cover, base: f32) {
	t := (day + hour/24)/SKY.spell
	k, w := i32(math.floor(t)), smoothstep(0, 1, t - math.floor(t))
	for i in i32(0)..=1 {
		mean := SKY.cover[int((f32(k + i) + 0.5)*SKY.spell/365*12) %% 12]
		c := math.pow(hash01(k + i, 0, world_seed + 700), 1/mean - 1)   // a draw whose mean is `mean`
		b := SKY.base[0] + (SKY.base[1] - SKY.base[0])*hash01(k + i, 1, world_seed + 700)*(1 - 0.5*c)   // lower under a heavier cover
		cover, base = cover + c*(w if i == 1 else 1 - w), base + b*(w if i == 1 else 1 - w)
	}
	return
}

fatal :: proc(what: string) -> ! {
	fmt.eprintln(what, "failed:", sdl.GetError())
	os.exit(1)
}

Pipeline :: struct {
	vs, fs:                                           cstring,
	vs_uniforms, vs_storage, vs_samplers, fs_uniforms, fs_samplers: u32,
	indexed_quads:                        bool,   // triangle-list indexed vertex-pulled quads
	ribbon:                               bool,   // interleaved [2][4]f32 (pos + flow)
	pool:                                 bool,   // Water_Quad instances (112 B)
	boxes:                                bool,   // takes Box instances
	cull:                                 sdl.GPUCullMode,
	color:                                sdl.GPUTextureFormat,   // .INVALID for depth only
	samples:                              sdl.GPUSampleCount,
	depth, depth_write:                   bool,
	compare:                              sdl.GPUCompareOp,       // .INVALID for no depth test
	premul_blend, clamp_depth, no_color_write: bool,
	coverage:                             bool,   // alpha to coverage, for cut-out pictures
	depth_format:                         sdl.GPUTextureFormat, // defaults to D32_FLOAT
}

Shader_Key :: struct {
	entry:    cstring,
	stage:    sdl.GPUShaderStage,
	uniforms: u32,
	storage:  u32,
	samplers: u32,
}

Shader_Cache :: struct {
	shaders:  map[Shader_Key]^sdl.GPUShader,
	source:   cstring,
	metallib: []u8,
}

spirv_path :: proc(entry: cstring) -> string {
	dir := os.dir(os.args[0])
	if len(dir) > 0 && dir != "." {
		p := fmt.tprintf("%s/spirv/%s.spv", dir, entry)
		if os.exists(p) do return p
	}
	return fmt.tprintf("build/spirv/%s.spv", entry)
}

make_pipeline :: proc(g: ^Gpu, cache: ^Shader_Cache, p: Pipeline) -> ^sdl.GPUGraphicsPipeline {
	shader :: proc(g: ^Gpu, cache: ^Shader_Cache, entry: cstring, stage: sdl.GPUShaderStage, uniforms, storage, samplers: u32) -> ^sdl.GPUShader {
		key := Shader_Key{entry, stage, uniforms, storage, samplers}
		if cached, ok := cache.shaders[key]; ok do return cached
		// Linux uses one compiled SPIR-V module per entry (tools/spirv.py).
		// macOS uses precompiled build/shaders.metallib when present and fresh, falling back to embedded MSL.
		info := sdl.GPUShaderCreateInfo{
			entrypoint = entry, format = {.MSL},
			stage = stage, num_samplers = samplers, num_storage_buffers = storage, num_uniform_buffers = uniforms,
		}
		if ODIN_OS != .Darwin {
			path := spirv_path(entry)
			code, err := os.read_entire_file(path, context.temp_allocator)
			if err != nil do panic(fmt.tprintf("cannot load %s, rebuild with tools/linux.sh", path))
			info.code_size, info.code, info.entrypoint, info.format = len(code), raw_data(code), "main", {.SPIRV}
		} else if len(cache.metallib) > 0 {
			info.code_size, info.code, info.format = len(cache.metallib), raw_data(cache.metallib), {.METALLIB}
		} else {
			info.code_size, info.code = len(cache.source), cast([^]u8)cache.source
		}
		s := sdl.CreateGPUShader(g.dev, info)
		if s == nil do fatal(string(entry))
		cache.shaders[key] = s
		return s
	}
	vs := shader(g, cache, p.vs, .VERTEX, p.vs_uniforms, p.vs_storage, p.vs_samplers)
	fs := shader(g, cache, p.fs, .FRAGMENT, p.fs_uniforms, 0, p.fs_samplers)

	buffers: [1]sdl.GPUVertexBufferDescription
	attributes: [8]sdl.GPUVertexAttribute
	targets := [1]sdl.GPUColorTargetDescription{{format = p.color}}
	if p.no_color_write {
		targets[0].blend_state.enable_color_write_mask = true
		targets[0].blend_state.color_write_mask = {}
	}
	if p.premul_blend {
		targets[0].blend_state = {
			enable_blend          = true,
			src_color_blendfactor = .ONE, dst_color_blendfactor = .ONE_MINUS_SRC_ALPHA, color_blend_op = .ADD,
			src_alpha_blendfactor = .ONE, dst_alpha_blendfactor = .ONE_MINUS_SRC_ALPHA, alpha_blend_op = .ADD,
		}
	}
	info := sdl.GPUGraphicsPipelineCreateInfo {
		vertex_shader = vs, fragment_shader = fs,
		primitive_type = .TRIANGLELIST if p.indexed_quads else .TRIANGLESTRIP,
		rasterizer_state = {cull_mode = p.cull, front_face = .COUNTER_CLOCKWISE, enable_depth_clip = !p.clamp_depth},
		multisample_state = {sample_count = p.samples, enable_alpha_to_coverage = p.coverage},
		depth_stencil_state = {
			compare_op = p.compare if p.compare != .INVALID else .ALWAYS,
			enable_depth_test = p.compare != .INVALID, enable_depth_write = p.depth_write,
		},
		target_info = {
			color_target_descriptions = raw_data(&targets), num_color_targets = 1 if p.color != .INVALID else 0,
			depth_stencil_format = p.depth_format if p.depth_format != .INVALID else .D32_FLOAT, has_depth_stencil_target = p.depth,
		},
	}
	if p.ribbon {
		buffers[0] = {slot = 0, pitch = size_of([2][4]f32), input_rate = .VERTEX}
		attributes[0] = {location = 0, format = .FLOAT4, offset = 0}
		attributes[1] = {location = 1, format = .FLOAT4, offset = 16}
		info.vertex_input_state = {raw_data(&buffers), 1, raw_data(&attributes), 2}
	}
	if p.pool {
		buffers[0] = {slot = 0, pitch = size_of(Water_Quad), input_rate = .INSTANCE}
		for &a, i in attributes do a = {location = u32(i), format = .FLOAT3 if i < 4 else .FLOAT4, offset = u32(i*12 if i < 4 else 48 + (i - 4)*16)}
		info.vertex_input_state = {raw_data(&buffers), 1, raw_data(&attributes), 8}
	}
	if p.boxes {
		buffers[0] = {slot = 0, pitch = size_of(Box), input_rate = .INSTANCE}
		for i in 0..<4 do attributes[i] = {location = u32(i), format = .FLOAT4, offset = u32(16*i)}
		info.vertex_input_state = {raw_data(&buffers), 1, raw_data(&attributes), 4}
	}
	pipe := sdl.CreateGPUGraphicsPipeline(g.dev, info)
	if pipe == nil do fatal(string(p.vs))
	return pipe
}

make_compute_pipeline :: proc(
	g: ^Gpu, cache: ^Shader_Cache, entry: cstring,
	samplers, ro_tex, ro_buf, rw_tex, rw_buf, ubos: u32,
	tx, ty, tz: u32,
) -> ^sdl.GPUComputePipeline {
	info := sdl.GPUComputePipelineCreateInfo{
		entrypoint                     = entry,
		format                         = {.MSL},
		num_samplers                   = samplers,
		num_readonly_storage_textures  = ro_tex,
		num_readonly_storage_buffers   = ro_buf,
		num_readwrite_storage_textures = rw_tex,
		num_readwrite_storage_buffers  = rw_buf,
		num_uniform_buffers            = ubos,
		threadcount_x                  = tx,
		threadcount_y                  = ty,
		threadcount_z                  = tz,
	}
	if ODIN_OS != .Darwin {
		path := spirv_path(entry)
		code, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do panic(fmt.tprintf("cannot load %s, rebuild with tools/linux.sh", path))
		info.code_size, info.code, info.entrypoint, info.format = len(code), raw_data(code), "main", {.SPIRV}
	} else if len(cache.metallib) > 0 {
		info.code_size, info.code, info.format = len(cache.metallib), raw_data(cache.metallib), {.METALLIB}
	} else {
		info.code_size, info.code = len(cache.source), cast([^]u8)cache.source
	}
	pipe := sdl.CreateGPUComputePipeline(g.dev, info)
	if pipe == nil do fatal(string(entry))
	return pipe
}

// An atlas of tiles, each a layer, with smaller copies for the distance, so a far hillside is
// the average of the pixels a near one shows. Near by, pixels stay square.
atlas_layers :: proc(g: ^Gpu, file: []u8, rows: int, wrong: string) -> (tex: ^sdl.GPUTexture) {
	atlas, err := png.load_from_bytes(file, {.alpha_add_if_missing})
	if err != nil || atlas.width != 2*TILE || atlas.height != rows*TILE do fatal(wrong)
	defer png.destroy(atlas)
	// core:image holds the pixels in a bytes.Buffer in Odin dev-2026-07 and in a [dynamic]u8 by
	// dev-2026-11: accept either, so the game builds with the Odin a package manager installs today.
	pixels: []u8
	when intrinsics.type_field_type(png.Image, "pixels") == bytes.Buffer do pixels = bytes.buffer_to_bytes(&atlas.pixels)
	else do pixels = atlas.pixels[:]
	layers := u32(2*rows)
	tex = sdl.CreateGPUTexture(g.dev, {
		type = .D2_ARRAY, format = .R8G8B8A8_UNORM_SRGB, usage = {.SAMPLER, .COLOR_TARGET},
		width = TILE, height = TILE, layer_count_or_depth = layers, num_levels = TILE_LEVELS,
	})
	staging := sdl.CreateGPUTransferBuffer(g.dev, {usage = .UPLOAD, size = layers*TILE*TILE*4})
	mapped := (cast([^]u8)sdl.MapGPUTransferBuffer(g.dev, staging, false))[:layers*TILE*TILE*4]
	for layer in 0..<int(layers) do for y in 0..<TILE {
		from := ((layer/2*TILE + y)*2*TILE + layer%2*TILE)*4
		copy(mapped[(layer*TILE + y)*TILE*4:][:TILE*4], pixels[from:][:TILE*4])
}
	sdl.UnmapGPUTransferBuffer(g.dev, staging)
	cmd := sdl.AcquireGPUCommandBuffer(g.dev)
	pass := sdl.BeginGPUCopyPass(cmd)
	for layer in 0..<layers {
		sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = layer*TILE*TILE*4}, {texture = tex, layer = layer, w = TILE, h = TILE, d = 1}, false)
}
	sdl.EndGPUCopyPass(pass)
	sdl.GenerateMipmapsForGPUTexture(cmd, tex)
	_ = sdl.SubmitGPUCommandBuffer(cmd)
	sdl.ReleaseGPUTransferBuffer(g.dev, staging)
	return
}

ensure_gpu_buf :: proc(dev: ^sdl.GPUDevice, buf: ^^sdl.GPUBuffer, room: ^int, need: int, elem_size: int, usage: sdl.GPUBufferUsageFlags) {
	if need <= room^ && buf^ != nil do return
	if buf^ != nil do sdl.ReleaseGPUBuffer(dev, buf^)
	r := max(room^, 256)
	for r < need do r *= 2
	room^ = r
	buf^ = sdl.CreateGPUBuffer(dev, {usage = usage, size = u32(r*elem_size)})
}

ensure_staging :: proc(g: ^Gpu, need: u32) {
	if need <= g.stage_room && g.stage_buf != nil do return
	if g.stage_buf != nil do sdl.ReleaseGPUTransferBuffer(g.dev, g.stage_buf)
	r := max(g.stage_room, u32(8 << 20))
	for r < need do r *= 2
	g.stage_room = r
	g.stage_buf = sdl.CreateGPUTransferBuffer(g.dev, {usage = .UPLOAD, size = r})
	if g.stage_buf == nil do fatal("staging transfer buffer")
}

align16 :: #force_inline proc(n: u32) -> u32 { return (n + 15) & ~u32(15) }

gpu_init_water_resources :: proc(g: ^Gpu) {
	// Precomputed optical textures & LUTs (deterministic, <10 ms startup).
	wt := water_textures_build()
	defer water_textures_free(&wt)

	g.wave_atlas = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R8G8B8A8_UNORM, usage = {.SAMPLER},
		width = WATER_WAVE_SIZE, height = WATER_WAVE_SIZE, layer_count_or_depth = 1, num_levels = WATER_WAVE_LEVELS,
	})
	g.caustic_tex = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R8_UNORM, usage = {.SAMPLER},
		width = WATER_CAUSTIC_SIZE, height = WATER_CAUSTIC_SIZE, layer_count_or_depth = 1, num_levels = WATER_CAUSTIC_LEVELS,
	})
	g.foam_atlas = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R8G8B8A8_UNORM, usage = {.SAMPLER},
		width = WATER_FOAM_SIZE, height = WATER_FOAM_SIZE, layer_count_or_depth = 1, num_levels = WATER_FOAM_LEVELS,
	})
	g.porosity_lut = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R8G8B8A8_UNORM, usage = {.SAMPLER},
		width = WATER_MAT_LUT_SIZE, height = 1, layer_count_or_depth = 1, num_levels = 1,
	})

	// Shared toroidal 1024x1024 simulation textures.
	g.water_floor = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R32_FLOAT, usage = {.SAMPLER},
		width = WATER_N, height = WATER_N, layer_count_or_depth = 1, num_levels = 1,
	})
	g.water_dyn = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R16G16B16A16_FLOAT, usage = {.SAMPLER},
		width = WATER_N, height = WATER_N, layer_count_or_depth = 1, num_levels = 1,
	})
	g.water_flags = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R8_UINT, usage = {.SAMPLER},
		width = WATER_N, height = WATER_N, layer_count_or_depth = 1, num_levels = 1,
	})
	g.water_sub_floor = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R32_FLOAT, usage = {.SAMPLER},
		width = WATER_N, height = WATER_N, layer_count_or_depth = 1, num_levels = 1,
	})
	g.water_sub_depth = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R16_FLOAT, usage = {.SAMPLER},
		width = WATER_N, height = WATER_N, layer_count_or_depth = 1, num_levels = 1,
	})

	// Clear templates for unloaded toroidal slots.
	g.clear_floor = make([]f32, WATER_CELLS)
	for &fl in g.clear_floor do fl = WALL
	g.clear_dyn = make([][4]f16, WATER_CELLS)
	g.clear_flags = make([]u8, WATER_CELLS)
	g.clear_sub_depth = make([]f16, WATER_CELLS)

	// Tier 2 compute textures & buffers (NEVER cycled!).
	// Pack all 3 ocean cascades side-by-side (768x256) so 1 horiz + 1 vert dispatch runs all 3 cascades!
	for t in ([2]^^sdl.GPUTexture{&g.fft_spec0, &g.fft_spec1}) {
		t^ = sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = .R32G32B32A32_FLOAT,
			usage = {.COMPUTE_STORAGE_READ, .COMPUTE_STORAGE_WRITE},
			width = FFT_N * 3, height = FFT_N, layer_count_or_depth = 1, num_levels = 1,
		})
	}
	for t in ([2]^^sdl.GPUTexture{&g.fft_tmp0, &g.fft_tmp1}) {
		t^ = sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = .R16G16B16A16_FLOAT,
			usage = {.COMPUTE_STORAGE_READ, .COMPUTE_STORAGE_WRITE},
			width = FFT_N * 3, height = FFT_N, layer_count_or_depth = 1, num_levels = 1,
		})
	}
	for t in ([2]^^sdl.GPUTexture{&g.fft_disp_2d, &g.fft_grad_2d}) {
		t^ = sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = .R16G16B16A16_FLOAT,
			usage = {.COMPUTE_STORAGE_WRITE},
			width = FFT_N * 3, height = FFT_N, layer_count_or_depth = 1, num_levels = 1,
		})
	}
	for t in ([2]^^sdl.GPUTexture{&g.fft_disp, &g.fft_grad}) {
		t^ = sdl.CreateGPUTexture(g.dev, {
			type = .D2_ARRAY, format = .R16G16B16A16_FLOAT,
			usage = {.SAMPLER},
			width = FFT_N, height = FFT_N, layer_count_or_depth = 3, num_levels = 1,
		})
	}
	for i in 0..<2 {
		g.ripple[i] = sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = .R16G16_FLOAT,
			usage = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
			width = RIPPLE_N, height = RIPPLE_N, layer_count_or_depth = 1, num_levels = 1,
		})
		g.secondary[i] = sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = .R16G16B16A16_FLOAT,
			usage = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
			width = RIPPLE_N, height = RIPPLE_N, layer_count_or_depth = 1, num_levels = 1,
		})
	}

	g.particles = sdl.CreateGPUBuffer(g.dev, {
		usage = {.GRAPHICS_STORAGE_READ, .COMPUTE_STORAGE_WRITE},
		size  = PARTICLE_MAX*size_of(Gpu_Particle),
	})
	g.impulses_buf = sdl.CreateGPUBuffer(g.dev, {
		usage = {.COMPUTE_STORAGE_READ},
		size  = MAX_IMPULSES*size_of(Gpu_Impulse),
	})
	g.emitters_buf = sdl.CreateGPUBuffer(g.dev, {
		usage = {.COMPUTE_STORAGE_READ},
		size  = EMITTER_MAX*size_of(Gpu_Spray_Emitter),
	})
	g.pool_draws_room = 8192
	g.pool_draws_buf = sdl.CreateGPUBuffer(g.dev, {
		usage = {.GRAPHICS_STORAGE_READ},
		size  = u32(g.pool_draws_room*size_of([4]f32)),
	})

	// Single startup copy pass: upload optical textures + zero/WALL-clear all toroidal & compute resources.
	floor_full_bytes := u32(WATER_N*WATER_N*4)
	dyn_full_bytes   := u32(WATER_N*WATER_N*8)
	flags_full_bytes := u32(WATER_N*WATER_N)
	sub_d_full_bytes := u32(WATER_N*WATER_N*2)
	rip_bytes        := u32(RIPPLE_N*RIPPLE_N*4)
	sec_bytes        := u32(RIPPLE_N*RIPPLE_N*8)
	part_bytes       := u32(PARTICLE_MAX*size_of(Gpu_Particle))

	off_waves := u32(0)
	off_caust := align16(off_waves + u32(len(wt.waves.data)))
	off_foam  := align16(off_caust + u32(len(wt.caustics.data)))
	off_por   := align16(off_foam + u32(len(wt.foam.data)))
	off_floor := align16(off_por + u32(size_of(wt.porosity)))
	off_zeros := align16(off_floor + floor_full_bytes)
	zero_size := max(dyn_full_bytes, max(sec_bytes, part_bytes))
	total     := off_zeros + zero_size

	staging := sdl.CreateGPUTransferBuffer(g.dev, {usage = .UPLOAD, size = total})
	mapped := cast([^]u8)sdl.MapGPUTransferBuffer(g.dev, staging, false)
	copy(mapped[off_waves:off_waves + u32(len(wt.waves.data))], wt.waves.data)
	copy(mapped[off_caust:off_caust + u32(len(wt.caustics.data))], wt.caustics.data)
	copy(mapped[off_foam:off_foam + u32(len(wt.foam.data))], wt.foam.data)
	copy(mapped[off_por:off_por + u32(size_of(wt.porosity))], slice.bytes_from_ptr(&wt.porosity[0], size_of(wt.porosity)))
	fl_dst := (cast([^]f32)(&mapped[off_floor]))[:WATER_N*WATER_N]
	for &v in fl_dst do v = WALL
	slice.zero(mapped[off_zeros:off_zeros + zero_size])
	sdl.UnmapGPUTransferBuffer(g.dev, staging)

	cmd := sdl.AcquireGPUCommandBuffer(g.dev)
	pass := sdl.BeginGPUCopyPass(cmd)
	for lvl in 0..<u32(WATER_WAVE_LEVELS) {
		m := wt.waves.mips[lvl]
		sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_waves + m.offset, pixels_per_row = m.size, rows_per_layer = m.size},
			{texture = g.wave_atlas, mip_level = lvl, w = m.size, h = m.size, d = 1}, false)
	}
	for lvl in 0..<u32(WATER_CAUSTIC_LEVELS) {
		m := wt.caustics.mips[lvl]
		sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_caust + m.offset, pixels_per_row = m.size, rows_per_layer = m.size},
			{texture = g.caustic_tex, mip_level = lvl, w = m.size, h = m.size, d = 1}, false)
	}
	for lvl in 0..<u32(WATER_FOAM_LEVELS) {
		m := wt.foam.mips[lvl]
		sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_foam + m.offset, pixels_per_row = m.size, rows_per_layer = m.size},
			{texture = g.foam_atlas, mip_level = lvl, w = m.size, h = m.size, d = 1}, false)
	}
	sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_por, pixels_per_row = WATER_MAT_LUT_SIZE, rows_per_layer = 1},
		{texture = g.porosity_lut, w = WATER_MAT_LUT_SIZE, h = 1, d = 1}, false)

	// Clear toroidal textures & ping-pong compute textures to known clean initial state.
	sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_floor, pixels_per_row = WATER_N, rows_per_layer = WATER_N},
		{texture = g.water_floor, w = WATER_N, h = WATER_N, d = 1}, false)
	sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_floor, pixels_per_row = WATER_N, rows_per_layer = WATER_N},
		{texture = g.water_sub_floor, w = WATER_N, h = WATER_N, d = 1}, false)
	sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_zeros, pixels_per_row = WATER_N, rows_per_layer = WATER_N},
		{texture = g.water_dyn, w = WATER_N, h = WATER_N, d = 1}, false)
	sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_zeros, pixels_per_row = WATER_N, rows_per_layer = WATER_N},
		{texture = g.water_flags, w = WATER_N, h = WATER_N, d = 1}, false)
	sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_zeros, pixels_per_row = WATER_N, rows_per_layer = WATER_N},
		{texture = g.water_sub_depth, w = WATER_N, h = WATER_N, d = 1}, false)
	for i in 0..<2 {
		sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_zeros, pixels_per_row = RIPPLE_N, rows_per_layer = RIPPLE_N},
			{texture = g.ripple[i], w = RIPPLE_N, h = RIPPLE_N, d = 1}, false)
		sdl.UploadToGPUTexture(pass, {transfer_buffer = staging, offset = off_zeros, pixels_per_row = RIPPLE_N, rows_per_layer = RIPPLE_N},
			{texture = g.secondary[i], w = RIPPLE_N, h = RIPPLE_N, d = 1}, false)
	}
	sdl.UploadToGPUBuffer(pass, {staging, off_zeros}, {g.particles, 0, part_bytes}, false)
	sdl.EndGPUCopyPass(pass)
	_ = sdl.SubmitGPUCommandBuffer(cmd)
	sdl.ReleaseGPUTransferBuffer(g.dev, staging)
	_ = flags_full_bytes
	_ = sub_d_full_bytes
	_ = rip_bytes
}

gpu_init :: proc(g: ^Gpu, window: ^sdl.Window) {
	g.window = window
	cache: Shader_Cache
	defer {
		for _, s in cache.shaders do sdl.ReleaseGPUShader(g.dev, s)
		delete(cache.shaders)
		delete(cache.source)
		delete(cache.metallib)
	}
	if ODIN_OS == .Linux {
		// An offscreen Vulkan device needs no presentation surface or swapchain.
		g.dev = sdl.CreateGPUDevice({.SPIRV}, false, "vulkan")
		if g.dev == nil do fatal("Vulkan device")
		g.format = .R8G8B8A8_UNORM
		fmt.println("offscreen Vulkan on", sdl.GetStringProperty(sdl.GetGPUDeviceProperties(g.dev), sdl.PROP_GPU_DEVICE_NAME_STRING, "unknown GPU"))
	} else if ODIN_OS == .Darwin {
		g.dev = sdl.CreateGPUDevice({.METALLIB, .MSL}, false, nil)
		if g.dev == nil || !sdl.ClaimWindowForGPUDevice(g.dev, window) do fatal("GPU device")
		_ = sdl.SetGPUSwapchainParameters(g.dev, window, .SDR, .VSYNC)
		g.format = sdl.GetGPUSwapchainTextureFormat(g.dev, window)
		lib_path := fmt.tprintf("%s/shaders.metallib", os.dir(os.args[0]))
		if lib_time, lerr := os.modification_time_by_path(lib_path); lerr == nil {
			fresh := true
			if src_time, serr := os.modification_time_by_path("src/shaders.metal"); serr == nil {
				fresh = time.diff(src_time, lib_time) >= 0
			}
			if fresh {
				if data, rerr := os.read_entire_file(lib_path, context.allocator); rerr == nil {
					cache.metallib = data
				}
			}
		}
		if len(cache.metallib) == 0 {
			cache.source = strings.clone_to_cstring(SHADERS)
		}
	} else {
		g.dev = sdl.CreateGPUDevice({.SPIRV}, false, nil)
		if g.dev == nil || !sdl.ClaimWindowForGPUDevice(g.dev, window) do fatal("GPU device")
		_ = sdl.SetGPUSwapchainParameters(g.dev, window, .SDR, .VSYNC)
		g.format = sdl.GetGPUSwapchainTextureFormat(g.dev, window)
	}

	g.shadow = sdl.CreateGPUTexture(g.dev, {
		type = .D2_ARRAY, format = .D16_UNORM, usage = {.SAMPLER, .DEPTH_STENCIL_TARGET},
		width = SHADOW_RES, height = SHADOW_RES, layer_count_or_depth = 4, num_levels = 1,
	})
	g.shadow_sampler = sdl.CreateGPUSampler(g.dev, {
		min_filter = .LINEAR, mag_filter = .LINEAR,
		address_mode_u = .CLAMP_TO_EDGE, address_mode_v = .CLAMP_TO_EDGE, address_mode_w = .CLAMP_TO_EDGE,
		compare_op = .LESS_OR_EQUAL, enable_compare = true,
	})
	g.linear = sdl.CreateGPUSampler(g.dev, {
		min_filter = .LINEAR, mag_filter = .LINEAR,
		address_mode_u = .CLAMP_TO_EDGE, address_mode_v = .CLAMP_TO_EDGE, address_mode_w = .CLAMP_TO_EDGE,
	})
	g.nearest = sdl.CreateGPUSampler(g.dev, {
		min_filter = .NEAREST, mag_filter = .NEAREST, max_lod = 0,
		address_mode_u = .REPEAT, address_mode_v = .REPEAT, address_mode_w = .REPEAT,
	})
	g.repeat_linear = sdl.CreateGPUSampler(g.dev, {
		min_filter = .LINEAR, mag_filter = .LINEAR, mipmap_mode = .LINEAR, max_lod = 9,
		address_mode_u = .REPEAT, address_mode_v = .REPEAT, address_mode_w = .REPEAT,
		max_anisotropy = 4, enable_anisotropy = true,
	})
	g.repeat_nomip = sdl.CreateGPUSampler(g.dev, {
		min_filter = .LINEAR, mag_filter = .LINEAR, max_lod = 0,
		address_mode_u = .REPEAT, address_mode_v = .REPEAT, address_mode_w = .REPEAT,
	})
	g.clamp_nomip = sdl.CreateGPUSampler(g.dev, {
		min_filter = .LINEAR, mag_filter = .LINEAR, max_lod = 0,
		address_mode_u = .CLAMP_TO_EDGE, address_mode_v = .CLAMP_TO_EDGE, address_mode_w = .CLAMP_TO_EDGE,
	})

	#assert(2*len(Mat) <= 2048, "a texture array holds 2,048 layers on Metal: the atlas has room for 1,024 materials")
	g.blocks = atlas_layers(g, BLOCKS, len(Mat), "assets/blocks.png does not have a row of two tiles for each material")
	g.plant_pics = atlas_layers(g, PLANTS, len(Plant_Kind), "assets/plants.png does not have a row of two pictures for each ground plant")
	g.block_sampler = sdl.CreateGPUSampler(g.dev, {
		min_filter = .LINEAR, mag_filter = .NEAREST, mipmap_mode = .LINEAR, max_lod = TILE_LEVELS - 1,
		address_mode_u = .REPEAT, address_mode_v = .REPEAT, address_mode_w = .REPEAT,
		max_anisotropy = 4, enable_anisotropy = true,
	})
	g.plant_sampler = sdl.CreateGPUSampler(g.dev, {
		min_filter = .LINEAR, mag_filter = .NEAREST, mipmap_mode = .LINEAR, max_lod = TILE_LEVELS - 1,
		address_mode_u = .CLAMP_TO_EDGE, address_mode_v = .CLAMP_TO_EDGE, address_mode_w = .CLAMP_TO_EDGE,
		max_anisotropy = 4, enable_anisotropy = true,
	})

	gpu_init_water_resources(g)
	ensure_staging(g, 8 << 20)

	// Scene graphics pipelines: ALL target linear HDR R16G16B16A16_FLOAT @ 4x MSAA.
	// Depth runs from 1 at the near plane to 0 at infinity, which keeps precision at long range.
	// Opaque terrain is drawn front-to-back in 32 distance bins for hardware Early-Z in a single pass.
	g.terrain = make_pipeline(g, &cache, {
		vs = "vs_terrain", fs = "fs_terrain", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 13, indexed_quads = true,
		cull = .BACK, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER,
	})
	g.terrain_nocut = make_pipeline(g, &cache, {
		vs = "vs_terrain_nocut", fs = "fs_terrain", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 13, indexed_quads = true,
		cull = .BACK, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER,
	})
	// Opaque-core leaf depth prepass: fills reversed-Z for front-facing outer leaf opaque cores
	// (cut >= 0.99) before terrain and leaf shading so hidden canopy layers and ground under crowns never shade.
	g.leaf_pre = make_pipeline(g, &cache, {
		vs = "vs_leaf_depth", fs = "fs_leaf_depth", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 1, indexed_quads = true,
		cull = .BACK, color = HDR_FORMAT, no_color_write = true, samples = ._4, depth = true, depth_write = true, compare = .GREATER,
	})
	g.leaf_pre_nocut = make_pipeline(g, &cache, {
		vs = "vs_leaf_depth_nocut", fs = "fs_leaf_depth", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 1, indexed_quads = true,
		cull = .BACK, color = HDR_FORMAT, no_color_write = true, samples = ._4, depth = true, depth_write = true, compare = .GREATER,
	})
	// Leaves near by: the terrain's faces with the gaps in their tiles cut out by alpha to coverage, seen from both sides.
	g.leaf = make_pipeline(g, &cache, {
		vs = "vs_terrain", fs = "fs_leaf", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 5, indexed_quads = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER_OR_EQUAL, coverage = true,
	})
	g.leaf_nocut = make_pipeline(g, &cache, {
		vs = "vs_terrain_nocut", fs = "fs_leaf", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 5, indexed_quads = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER_OR_EQUAL, coverage = true,
	})
	// Ground plants: crossed pictures cut out by alpha to coverage, seen from both sides, casting no shadow.
	g.plant = make_pipeline(g, &cache, {
		vs = "vs_plant", fs = "fs_plant", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 5, indexed_quads = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER, coverage = true,
	})
	g.plant_nocut = make_pipeline(g, &cache, {
		vs = "vs_plant_nocut", fs = "fs_plant", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 5, indexed_quads = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER, coverage = true,
	})
	// Creatures: boxes, each a strip of fourteen corners, seen from any side, casting no shadow.
	g.box = make_pipeline(g, &cache, {
		vs = "vs_box", fs = "fs_box", vs_uniforms = 1, fs_uniforms = 1, fs_samplers = 8, boxes = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER,
	})
	g.boxes = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = BOX_MAX*size_of(Box)})
	g.shadow_pipe = make_pipeline(g, &cache, {
		vs = "vs_shadow", fs = "fs_shadow", vs_uniforms = 1, vs_storage = 2, indexed_quads = true,
		cull = .BACK, depth = true, depth_write = true, compare = .LESS, clamp_depth = true, depth_format = .D16_UNORM,
	})
	g.shadow_nocut = make_pipeline(g, &cache, {
		vs = "vs_shadow_nocut", fs = "fs_shadow", vs_uniforms = 1, vs_storage = 2, indexed_quads = true,
		cull = .BACK, depth = true, depth_write = true, compare = .LESS, clamp_depth = true, depth_format = .D16_UNORM,
	})
	g.sky = make_pipeline(g, &cache, {vs = "vs_screen", fs = "fs_sky", fs_uniforms = 1, fs_samplers = 1, color = HDR_FORMAT, samples = ._4, depth = true, compare = .GREATER_OR_EQUAL})   // drawn where the terrain left the depth cleared
	g.cloud_pipe = make_pipeline(g, &cache, {vs = "vs_screen", fs = "fs_clouds", fs_uniforms = 1, fs_samplers = 1, color = .R16G16B16A16_FLOAT})
	g.cloud_map_pipe = make_pipeline(g, &cache, {vs = "vs_screen", fs = "fs_cloud_map", fs_uniforms = 1, fs_samplers = 1, color = .R16_FLOAT})
	g.cloud_map = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = .R16_FLOAT, usage = {.COLOR_TARGET, .SAMPLER},
		width = CLOUD_MAP_RES, height = CLOUD_MAP_RES, layer_count_or_depth = 1, num_levels = 1,
	})
	// Split water pipelines with premultiplied alpha.
	g.pool = make_pipeline(g, &cache, {
		vs = "vs_pool", fs = "fs_pool", vs_uniforms = 2, vs_storage = 1, vs_samplers = 5, fs_uniforms = 1, fs_samplers = 11,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER, premul_blend = true,
	})
	g.river = make_pipeline(g, &cache, {
		vs = "vs_river", fs = "fs_river", vs_uniforms = 2, fs_uniforms = 1, fs_samplers = 8, ribbon = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER, premul_blend = true,
	})
	g.water = make_pipeline(g, &cache, {
		vs = "vs_water", fs = "fs_sea", vs_uniforms = 1, vs_samplers = 2, fs_uniforms = 1, fs_samplers = 10,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = false, compare = .GREATER, premul_blend = true,
	})
	g.water_cap = make_pipeline(g, &cache, {
		vs = "vs_water_cap", fs = "fs_water_cap", vs_uniforms = 2, vs_storage = 1, vs_samplers = 5, fs_uniforms = 1, fs_samplers = 2,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = false, compare = .GREATER, premul_blend = true,
	})
	g.falls = make_pipeline(g, &cache, {
		vs = "vs_falls", fs = "fs_falls", vs_uniforms = 2, fs_uniforms = 1, fs_samplers = 7, pool = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = false, compare = .GREATER, premul_blend = true,
	})
	g.mist = make_pipeline(g, &cache, {
		vs = "vs_mist", fs = "fs_mist", vs_uniforms = 2, vs_storage = 1, fs_uniforms = 1, fs_samplers = 5,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = false, compare = .GREATER, premul_blend = true,
	})

	// Present pass: linear HDR g.scene -> ACES + gamma + dither -> 8-bit SDR swapchain or g.sdr.
	g.present = make_pipeline(g, &cache, {vs = "vs_screen", fs = "fs_present", fs_uniforms = 1, fs_samplers = 1, color = g.format})

	// Tier 2 compute pipelines.
	g.cs_fft_spectrum     = make_compute_pipeline(g, &cache, "cs_fft_spectrum",     0, 0, 0, 2, 0, 1, 16, 16, 1)
	g.cs_fft_horiz        = make_compute_pipeline(g, &cache, "cs_fft_horiz",        0, 2, 0, 2, 0, 1, 64, 1, 1)
	g.cs_fft_vert         = make_compute_pipeline(g, &cache, "cs_fft_vert",         0, 2, 0, 2, 0, 0, 64, 1, 1)
	g.cs_ripple_step      = make_compute_pipeline(g, &cache, "cs_ripple_step",      4, 0, 1, 1, 0, 1, 16, 16, 1)
	g.cs_secondary_advect = make_compute_pipeline(g, &cache, "cs_secondary_advect", 5, 0, 0, 1, 0, 1, 16, 16, 1)
	g.cs_spray_particles  = make_compute_pipeline(g, &cache, "cs_spray_particles",  2, 0, 1, 0, 1, 1, 64, 1, 1)

	upload_init(&g.uploads, g.dev, 16 << 20)
	ensure_staging(g, 4 << 20)
	// Pre-size arenas so dense forest/cutaway flights never trigger mid-flight vkAllocateMemory/arena_grow stalls.
	arena_init(&g.terrain_arena, g.dev, 196608, QUAD_PAGE, size_of(Quad))
	arena_init(&g.plant_arena, g.dev, 8192, QUAD_PAGE, size_of(Quad))
	g.cap_cap = 2048
	g.cap_buf = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX, .GRAPHICS_STORAGE_READ}, size = u32(g.cap_cap)*QUAD_PAGE*size_of(Quad)})
	g.cap_origins = sdl.CreateGPUBuffer(g.dev, {usage = {.GRAPHICS_STORAGE_READ}, size = u32(g.cap_cap)*size_of([4]i32)})
	g.cap_cache_lvl = min(i32)
	g.idx_ind_cap = 16384
	g.idx_indirect = sdl.CreateGPUBuffer(g.dev, {usage = {.INDIRECT}, size = u32(g.idx_ind_cap*size_of(sdl.GPUIndexedIndirectDrawCommand))})
	{
		// Upload the static 3 MiB quad index buffer via a dedicated temporary transfer buffer so
		// g.uploads never doubles past 4 MiB on Frame 1.
		bytes := u32(MAX_INDEXED_QUADS*6*size_of(u32))
		g.quad_indices = sdl.CreateGPUBuffer(g.dev, {usage = {.INDEX}, size = bytes})
		staging := sdl.CreateGPUTransferBuffer(g.dev, {usage = .UPLOAD, size = bytes})
		indices := (cast([^]u32)sdl.MapGPUTransferBuffer(g.dev, staging, false))[:MAX_INDEXED_QUADS*6]
		for q in u32(0)..<MAX_INDEXED_QUADS {
			v, o := q*4, q*6
			indices[o + 0], indices[o + 1], indices[o + 2] = v + 0, v + 1, v + 2
			indices[o + 3], indices[o + 4], indices[o + 5] = v + 2, v + 1, v + 3
		}
		sdl.UnmapGPUTransferBuffer(g.dev, staging)
		cmd := sdl.AcquireGPUCommandBuffer(g.dev)
		pass := sdl.BeginGPUCopyPass(cmd)
		sdl.UploadToGPUBuffer(pass, {staging, 0}, {g.quad_indices, 0, bytes}, false)
		sdl.EndGPUCopyPass(pass)
		_ = sdl.SubmitGPUCommandBuffer(cmd)
		sdl.ReleaseGPUTransferBuffer(g.dev, staging)
	}
}

upload_ribbon :: proc(g: ^Gpu, ribbon, rflow: [][4]f32) -> (^sdl.GPUBuffer, u32) {
	if len(ribbon) == 0 do return nil, 0
	interleaved := make([][2][4]f32, len(ribbon), context.temp_allocator)
	for p, i in ribbon {
		fl := rflow[i] if i < len(rflow) else [4]f32{0, 0, 1.5, 0}
		interleaved[i] = {p, fl}
	}
	bytes := u32(len(interleaved)*size_of([2][4]f32))
	buf := sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = bytes})
	upload_buf(&g.uploads, buf, 0, raw_data(interleaved), bytes)
	return buf, u32(len(ribbon))
}

// Each island's rivers (interleaved pos+flow), curved 3D waterfalls, and upgraded RGBA16F
// heightfield/exposure/albedo map (`water_build_island_map`), uploaded once formed.
islands_upload :: proc(g: ^Gpu, flood: f32) {
	for len(g.island_max_lifted) < len(formed) do append(&g.island_max_lifted, -1e9)
	for &f, fi in formed do if f.lifted == nil && is_formed(&f) {
		g.island_ver += 1
		r, n := &f.rivers, u32(f.land.n)
		if len(f.ribbon_data) > 0 {
			bytes := u32(len(f.ribbon_data)*size_of([2][4]f32))
			f.ribbon = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = bytes})
			upload_buf(&g.uploads, f.ribbon, 0, raw_data(f.ribbon_data), bytes)
			f.ribbon_count = u32(len(f.ribbon_data))
			delete(f.ribbon_data)
			f.ribbon_data = nil
		} else if !f.has_max_lifted {
			ribbon := river_surface(r, flood)
			rflow  := river_surface_flow(r, flood)
			f.ribbon, f.ribbon_count = upload_ribbon(g, ribbon, rflow)
		}
		falls_src := r.falls_curved[:] if len(r.falls_curved) > 0 else r.falls[:]
		if len(falls_src) > 0 {
			bytes := u32(len(falls_src)*size_of(Water_Quad))
			f.falls = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = bytes})
			upload_buf(&g.uploads, f.falls, 0, raw_data(falls_src), bytes)
			f.falls_count = u32(len(falls_src))
		}
		// Upgraded RGBA16F per-island map: R=lifted, G=terrain+canopy, B=wave exposure, A=reflection albedo Y.
		f.lifted = sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = .R16G16B16A16_FLOAT, usage = {.SAMPLER},
			width = n, height = n, layer_count_or_depth = 1, num_levels = 1,
		})
		imap := f.water_map
		if len(imap) == 0 do imap = water_build_island_map(&f, context.temp_allocator)
		if f.has_max_lifted {
			g.island_max_lifted[fi] = f.max_lifted
		} else {
			hi := f32(-1e9)
			for lf in f.land.lifted do hi = max(hi, lf)
			g.island_max_lifted[fi] = hi
		}
		upload_tex(&g.uploads, f.lifted, n, n, raw_data(imap), u32(len(imap)*size_of(u16)))
		delete(f.water_map)
		f.water_map = nil
		if g.frame > 0 do break   // upload at most one late-formed island per frame during play
	}
	if !g.continent_uploaded && continent_world.ready {
		g.continent_uploaded = true
		ribbon := continent_ribbon_build()
		defer delete(ribbon)
		g.continent_ribbon, g.continent_ribbon_count = upload_ribbon(g, ribbon[:], nil)
		lifted_n, lifted_data := continent_lifted_grid()
		defer delete(lifted_data)
		if lifted_n > 0 {
			g.continent_lifted = sdl.CreateGPUTexture(g.dev, {type = .D2, format = .R16G16B16A16_FLOAT, usage = {.SAMPLER}, width = u32(lifted_n), height = u32(lifted_n), layer_count_or_depth = 1, num_levels = 1})
			upload_tex(&g.uploads, g.continent_lifted, u32(lifted_n), u32(lifted_n), raw_data(lifted_data), u32(len(lifted_data)*size_of([4]f16)))
		}
	}
	// Reap retired continental tiles (once readers == 0) and upload newly-Ready tile ribbons/falls
	// strictly on the main render thread.
	if continent_world.ready {
		reaped := false
		uploaded := 0
		for i in 0..<TILE_POOL_SIZE {
			slot := &tile_pool.slots[i]
			st := sync.atomic_load_explicit(&slot.state, .Acquire)
			if st == .Retiring && sync.atomic_load_explicit(&slot.readers, .Acquire) == 0 {
				if slot.formed.ribbon != nil do sdl.ReleaseGPUBuffer(g.dev, slot.formed.ribbon)
				if slot.formed.falls != nil do sdl.ReleaseGPUBuffer(g.dev, slot.formed.falls)
				if slot.formed.lifted != nil do sdl.ReleaseGPUTexture(g.dev, slot.formed.lifted)
				tile_free(&slot.formed)
				sync.lock(&tile_pool.mu)
				delete_key(&tile_pool.by_key, slot.key)
				slot.gpu_ready = false
				slot.gpu_free = false
				sync.atomic_store_explicit(&slot.state, .Free, .Release)
				sync.unlock(&tile_pool.mu)
				reaped = true
			} else if st == .Ready && !slot.gpu_ready && uploaded < 1 {
				r := &slot.formed.rivers
				ribbon := river_surface(r, flood)
				slot.formed.ribbon, slot.formed.ribbon_count = upload_ribbon(g, ribbon, river_surface_flow(r, flood))
				falls_src := r.falls_curved[:] if len(r.falls_curved) > 0 else r.falls[:]
				if len(falls_src) > 0 {
					bytes := u32(len(falls_src)*size_of(Water_Quad))
					slot.formed.falls = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = bytes})
					upload_buf(&g.uploads, slot.formed.falls, 0, raw_data(falls_src), bytes)
					slot.formed.falls_count = u32(len(falls_src))
				}
				sync.lock(&tile_pool.mu)
				slot.gpu_ready = true
				sync.unlock(&tile_pool.mu)
				uploaded += 1
			}
		}
		if reaped do sync.cond_signal(&tile_pool.wake)
	}
}

resize :: proc(g: ^Gpu, w, h: u32) {
	if w == g.w && h == g.h do return
	for t in ([5]^sdl.GPUTexture{g.color, g.depth, g.scene, g.sdr, g.clouds}) do if t != nil do sdl.ReleaseGPUTexture(g.dev, t)
	g.w, g.h = w, h
	target :: proc(g: ^Gpu, format: sdl.GPUTextureFormat, usage: sdl.GPUTextureUsageFlags, samples: sdl.GPUSampleCount) -> ^sdl.GPUTexture {
		return sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = format, usage = usage, width = g.w, height = g.h,
			layer_count_or_depth = 1, num_levels = 1, sample_count = samples,
		})
	}
	g.color  = target(g, HDR_FORMAT, {.COLOR_TARGET}, ._4)
	g.depth  = target(g, .D32_FLOAT, {.DEPTH_STENCIL_TARGET}, ._4)
	g.scene  = target(g, HDR_FORMAT, {.COLOR_TARGET, .SAMPLER}, ._1)
	g.sdr    = target(g, g.format, {.COLOR_TARGET, .SAMPLER}, ._1)
	g.clouds = sdl.CreateGPUTexture(g.dev, {
		type = .D2, format = HDR_FORMAT, usage = {.COLOR_TARGET, .SAMPLER},
		width = (w + 1)/2, height = (h + 1)/2, layer_count_or_depth = 1, num_levels = 1,
	})
	g.cloud_valid = false
}

// The direction to the sun at an hour of solar time on a day of the year, at a latitude (defaulting
// to the bound region's latitude): x east, y up, z south. The declination is Cooper's (1969).
sun_dir :: proc(hour, day: f32, latitude: f32 = -1e9) -> [3]f32 {
	dec := math.to_radians(f32(23.44))*math.sin(2*math.PI*(day - 80)/365)
	deg := latitude if latitude > -1e8 else f32(region.latitude)
	h, lat := (hour - 12)*math.PI/12, math.to_radians(deg)
	return {-math.cos(dec)*math.sin(h), math.sin(dec)*math.sin(lat) + math.cos(dec)*math.cos(lat)*math.cos(h), math.cos(dec)*math.sin(lat)*math.cos(h) - math.sin(dec)*math.cos(lat)}
}

// Three colours shared by the terrain, clouds, water and creatures. At
// low sun the open sky stays cool while the light off the ground warms.
// A thick deck scatters direct light even from above where clouds are hidden.
daylight_colours :: proc(f: ^Frame) {
	y, cover := f.sun.y, f.weather.x
	day := smoothstep(-0.12, 0.2, y)
	high := smoothstep(0, 0.4, y)
	overcast := smoothstep(0.65, 1, cover)
	lerp :: proc(a, b: [3]f32, t: f32) -> [3]f32 { return a + (b - a)*t }
	direct := lerp({1, 0.42, 0.18}, {1, 0.95, 0.88}, high)
	f.sunlight.xyz = direct*(1.7*smoothstep(-0.04, 0.12, y)*(1 - 0.62*overcast))
	sky := lerp({0.20, 0.29, 0.51}, {0.41, 0.53, 0.75}, high)
	sky = lerp(sky, [3]f32{0.62, 0.65, 0.70}*(0.62 + 0.38*high), cover)
	ground := lerp({0.22, 0.105, 0.055}, {0.25, 0.22, 0.17}, high)
	f.skylight.xyz = lerp({0.008, 0.011, 0.024}, sky, day)
	f.bounce.xyz = lerp({0.003, 0.004, 0.006}, lerp(ground, sky*0.38, cover), day)

	// Precompute frame-constant sky, haze, and cloud terms read by every fragment shader.
	zenith := lerp({0.004, 0.006, 0.016}, {0.09, 0.24, 0.60}, day)
	warm := lerp({0.85, 0.42, 0.22}, {0.44, 0.60, 0.84}, smoothstep(-0.02, 0.38, y))
	horizon := lerp({0.012, 0.018, 0.035}, warm, day)
	dusk := (1 - smoothstep(0, 0.38, y))*day*(1 - cover)
	f.sky_zenith = {zenith.x, zenith.y, zenith.z, day}
	f.sky_horizon = {horizon.x, horizon.y, horizon.z, dusk}
	haze_k := f32(-0.00006*math.exp(-0.0011*max(f.cam.y - f.cam.w, 0))*10000.0)
	cc := cover - 0.5
	cloud_level := 0.5 - 0.36*cc - 0.5*cc*cc*cc - 0.3*smoothstep(0.9, 1, cover) + 0.5*(1 - smoothstep(0, 0.03, cover))
	f.sky_misc = {haze_k, cloud_level, 0.6*cover, 0}
}

MAX_INDEXED_QUADS :: 131072

emit_indexed_run :: #force_inline proc(cmds: ^[dynamic]sdl.GPUIndexedIndirectDrawCommand, first_quad, count: u32) {
	pos, rem := first_quad, count
	for rem > 0 {
		n := min(rem, MAX_INDEXED_QUADS)
		append(cmds, sdl.GPUIndexedIndirectDrawCommand{
			num_indices = n*6, num_instances = 1, first_index = 0, vertex_offset = i32(pos*4), first_instance = 0,
		})
		pos += n
		rem -= n
	}
}

// Append merged indexed indirect draw commands for a single part of a chunk.
emit_part_cmds :: #force_inline proc(cmds: ^[dynamic]sdl.GPUIndexedIndirectDrawCommand, c: ^Chunk, p: int, fm: u8) -> (quads: int) {
	ne := c.nonempty[p]
	m := fm & ne
	if m == 0 do return 0
	base := c.quad_span.start * QUAD_PAGE
	if m == ne {
		cnt := c.part_count[p]
		emit_indexed_run(cmds, base + c.part_first[p], cnt)
		return int(cnt)
	}
	rpart := &c.ranges[p]
	first, count := u32(0), u32(0)
	for f in 0..<6 {
		r := rpart[f]
		if r[1] == 0 do continue
		if m & (1 << uint(f)) != 0 {
			if count == 0 do first = r[0]
			count += r[1]
		} else if count > 0 {
			emit_indexed_run(cmds, base + first, count)
			quads += int(count)
			count = 0
		}
	}
	if count > 0 {
		emit_indexed_run(cmds, base + first, count)
		quads += int(count)
	}
	return
}

// Append merged indexed indirect draw commands for a chunk's visible parts and facings.
// Quads are stored by part first, then facing (+X to -Z), so contiguous runs (including
// whole parts when all non-empty faces are visible) merge into minimal commands.
emit_item_cmds :: #force_inline proc(cmds: ^[dynamic]sdl.GPUIndexedIndirectDrawCommand, c: ^Chunk, faces: [4]u8, n_parts := 4) -> (quads: int) {
	base := c.quad_span.start * QUAD_PAGE
	first, count := u32(0), u32(0)
	for p in 0..<n_parts {
		ne := c.nonempty[p]
		m := faces[p] & ne
		if m == 0 {
			if count > 0 {
				emit_indexed_run(cmds, base + first, count)
				quads += int(count)
				count = 0
			}
			continue
		}
		if m == ne {
			if count == 0 do first = c.part_first[p]
			count += c.part_count[p]
			continue
		}
		rpart := &c.ranges[p]
		for f in 0..<6 {
			r := rpart[f]
			if r[1] == 0 do continue
			if m & (1 << uint(f)) != 0 {
				if count == 0 do first = r[0]
				count += r[1]
			} else if count > 0 {
				emit_indexed_run(cmds, base + first, count)
				quads += int(count)
				count = 0
			}
		}
	}
	if count > 0 {
		emit_indexed_run(cmds, base + first, count)
		quads += int(count)
	}
	return
}

// Append merged indexed indirect draw commands for a far chunk (levels 1..8), stored slot-major
// [slot][quarter] with cyclic slot order {+X, +Z, +Y, -X, -Z, -Y}. When all four quarters share
// the same visible face mask, 3 of 4 horizontal quadrants collapse to 1 single indirect draw.
emit_far_cmds :: #force_inline proc(cmds: ^[dynamic]sdl.GPUIndexedIndirectDrawCommand, c: ^Chunk, faces: [4]u8) -> (quads: int) #no_bounds_check {
	base := c.quad_span.start * QUAD_PAGE
	first, count := u32(0), u32(0)
	if faces[0] == faces[1] && faces[1] == faces[2] && faces[2] == faces[3] {
		fm := faces[0]
		if fm == 0 do return 0
		for slot in 0..<6 {
			cnt := c.face_count[slot]
			if cnt == 0 do continue
			if fm & (u8(1) << uint(slot)) != 0 {
				if count == 0 do first = c.face_first[slot]
				count += cnt
			} else if count > 0 {
				emit_indexed_run(cmds, base + first, count)
				quads += int(count)
				count = 0
			}
		}
		if count > 0 {
			emit_indexed_run(cmds, base + first, count)
			quads += int(count)
		}
		return
	}
	for slot in 0..<6 {
		cnt := c.face_count[slot]
		if cnt == 0 do continue
		bit := u8(1) << uint(slot)
		qm := c.face_qmask[slot]
		vis_q := (u8(1) if faces[0] & bit != 0 else 0) |
		         (u8(2) if faces[1] & bit != 0 else 0) |
		         (u8(4) if faces[2] & bit != 0 else 0) |
		         (u8(8) if faces[3] & bit != 0 else 0)
		m := vis_q & qm
		if m == 0 {
			if count > 0 {
				emit_indexed_run(cmds, base + first, count)
				quads += int(count)
				count = 0
			}
			continue
		}
		if m == qm {
			if count == 0 do first = c.face_first[slot]
			count += cnt
			continue
		}
		for q in 0..<4 {
			r := c.ranges[q][slot]
			if r[1] == 0 do continue
			if m & (u8(1) << uint(q)) != 0 {
				if count == 0 do first = r[0]
				count += r[1]
			} else if count > 0 {
				emit_indexed_run(cmds, base + first, count)
				quads += int(count)
				count = 0
			}
		}
	}
	if count > 0 {
		emit_indexed_run(cmds, base + first, count)
		quads += int(count)
	}
	return
}

// The facing slots of the faces in a box that can be seen from the eye, in cyclic slot order:
// bit 0 = +X, bit 1 = +Z, bit 2 = +Y, bit 3 = -X, bit 4 = -Z, bit 5 = -Y (matching FACE_SLOT).
facing_eye :: #force_inline proc(lo, hi: [3]f32) -> (faces: u8) {
	if lo.x < 0 do faces |= 1    // +X (slot 0)
	if lo.z < 0 do faces |= 2    // +Z (slot 1)
	if lo.y < 0 do faces |= 4    // +Y (slot 2)
	if hi.x > 0 do faces |= 8    // -X (slot 3)
	if hi.z > 0 do faces |= 16   // -Z (slot 4)
	if hi.y > 0 do faces |= 32   // -Y (slot 5)
	return
}

// A quarter of a far chunk's box, as mesh_columns orders them.
quarter_box :: #force_inline proc(lo_in, hi_in: [3]f32, q: int) -> (lo, hi: [3]f32) {
	half := (hi_in.x - lo_in.x)*0.5
	lo = {lo_in.x + f32(q & 1)*half, lo_in.y, lo_in.z + f32(q >> 1)*half}
	return lo, {lo.x + half, hi_in.y, lo.z + half}
}

// What a shadow cascade can draw: what lies in its square and can shade ground in view.
Caster :: struct {
	r, max_fall:           f32,
	offset:                [3]f32,
	l_right, l_up:         [3]f32,
	abs_r, abs_u:          [3]f32,
	inv_ly:                f32,
	lowest:                f32,      // the lowest ground there is, from the eye
	wide:                  [4][3]f32,   // the view's planes, widened by what a turn of the head can bring in
	wide_light:            [4]f32,   // max(dot(wide[i], light), 0)
	wide_margin:           [4]f32,   // 0.07*r * |wide[i]|, matching cached cascade translation budget
}

// Whether a box can shade ground in view: exact oriented-box test against the cascade's ortho
// square, plus shadow-extruded frustum test against the widened view (zero sqrt, zero div).
shades :: #force_inline proc(c: Caster, lo, hi: [3]f32) -> bool {
	cx, cy, cz := (lo.x + hi.x)*0.5, (lo.y + hi.y)*0.5, (lo.z + hi.z)*0.5
	hx, hy, hz := (hi.x - lo.x)*0.5, (hi.y - lo.y)*0.5, (hi.z - lo.z)*0.5
	pr := abs(cx*c.l_right.x + cy*c.l_right.y + cz*c.l_right.z + c.offset.x)
	if pr > c.r + (hx*c.abs_r.x + hy*c.abs_r.y + hz*c.abs_r.z) do return false
	pu := abs(cx*c.l_up.x + cy*c.l_up.y + cz*c.l_up.z + c.offset.y)
	if pu > c.r + (hx*c.abs_u.x + hy*c.abs_u.y + hz*c.abs_u.z) do return false
	fall := min((hi.y - c.lowest)*c.inv_ly, c.max_fall)
	for i in 0..<4 {
		p := c.wide[i]
		fx := hi.x if p.x > 0 else lo.x
		fy := hi.y if p.y > 0 else lo.y
		fz := hi.z if p.z > 0 else lo.z
		if p.x*fx + p.y*fy + p.z*fz + c.wide_margin[i] + fall*c.wide_light[i] < 0 do return false
	}
	return true
}

// Whether a box lies wholly outside one of the planes through the eye.
outside :: #force_inline proc(planes: [4][3]f32, lo, hi: [3]f32, reach := [4]f32{}) -> bool {
	for i in 0..<4 {
		p := planes[i]
		fx := hi.x if p.x > 0 else lo.x
		fy := hi.y if p.y > 0 else lo.y
		fz := hi.z if p.z > 0 else lo.z
		if p.x*fx + p.y*fy + p.z*fz + reach[i] < 0 do return true
	}
	return false
}

// Classify a box against the 4 frustum planes: 0 = outside, 1 = intersecting, 2 = strictly inside.
classify_frustum :: #force_inline proc(planes: [4][3]f32, lo, hi: [3]f32) -> u8 {
	inside := u8(2)
	for i in 0..<4 {
		p := planes[i]
		fx := hi.x if p.x > 0 else lo.x
		fy := hi.y if p.y > 0 else lo.y
		fz := hi.z if p.z > 0 else lo.z
		if p.x*fx + p.y*fy + p.z*fz < 0 do return 0
		nx := lo.x if p.x > 0 else hi.x
		ny := lo.y if p.y > 0 else hi.y
		nz := lo.z if p.z > 0 else hi.z
		if p.x*nx + p.y*ny + p.z*nz < 0 do inside = 1
	}
	return inside
}

// Tier 2 compute passes: 3-cascade Horvath TMA Stockham FFT + 512^2 ripple PDE + secondary advection + capped spray/mist.
run_water_compute :: proc(
	g: ^Gpu, cmd: ^sdl.GPUCommandBuffer, v: View,
	phases: Water_Clock_Phases, swell_dir: [2]f32, cover: f32,
	impulse_count: int, emitter_count: int, has_wet_in_win: bool, sea_visible := true, has_noncalm_in_win := true, fft_cascades := u32(3),
) {
	if sea_visible do run_water_fft(g, cmd, phases, swell_dir, cover, fft_cascades)
	run_water_ripples(g, cmd, v, phases, swell_dir, cover, impulse_count, has_wet_in_win, has_noncalm_in_win)
	run_water_spray(g, cmd, v, phases, swell_dir, emitter_count)
}

run_water_fft :: proc(g: ^Gpu, cmd: ^sdl.GPUCommandBuffer, phases: Water_Clock_Phases, swell_dir: [2]f32, cover: f32, cascades := u32(3)) {
	// 1. 3-Cascade 256x256 Horvath TMA Radix-4 Stockham 2D IFFT ocean (L = 250 m, 47 m, 9 m).
	// Static H0(k) + wavevector/dispersion is precomputed ONCE per wind/swell change;
	// per-frame evolution + horiz IFFT + vert IFFT run active cascades in 2 batched dispatches + 1 copy!
	ncasc := clamp(cascades, u32(1), u32(3))
	wind_spd := clamp(SKY.wind + cover*4.0, 4.0, 16.0)
	h0_stale := !g.fft_h0_ready || abs(wind_spd - g.fft_h0_wind) > 0.01 ||
	            abs(swell_dir.x - g.fft_h0_dir.x) > 1e-4 || abs(swell_dir.y - g.fft_h0_dir.y) > 1e-4
	if !g.fft_ready || h0_stale || phases.fft_t != g.fft_last_t || ncasc > g.fft_last_casc {
		fu := Fft_U{
			patch_wind = {0, wind_spd, -swell_dir.x, -swell_dir.y},
			time_param = {phases.fft_t, 0, 0, 0.35},
		}
		if h0_stale {
			rw_spec := [2]sdl.GPUStorageTextureReadWriteBinding{
				{texture = g.fft_spec0, cycle = false},
				{texture = g.fft_spec1, cycle = false},
			}
			cpass := sdl.BeginGPUComputePass(cmd, &rw_spec[0], 2, nil, 0)
			sdl.BindGPUComputePipeline(cpass, g.cs_fft_spectrum)
			sdl.PushGPUComputeUniformData(cmd, 0, &fu, size_of(fu))
			sdl.DispatchGPUCompute(cpass, (FFT_N * 3)/16, FFT_N/16, 1)
			sdl.EndGPUComputePass(cpass)
			g.fft_h0_ready = true
			g.fft_h0_wind = wind_spd
			g.fft_h0_dir = swell_dir
		}

		// 1b. Fused time-evolution + batched Radix-4 horizontal IFFT -> fft_tmp0, fft_tmp1
		rw_tmp := [2]sdl.GPUStorageTextureReadWriteBinding{
			{texture = g.fft_tmp0, cycle = false},
			{texture = g.fft_tmp1, cycle = false},
		}
		ro_spec := [2]^sdl.GPUTexture{g.fft_spec0, g.fft_spec1}
		cpass := sdl.BeginGPUComputePass(cmd, &rw_tmp[0], 2, nil, 0)
		sdl.BindGPUComputePipeline(cpass, g.cs_fft_horiz)
		sdl.BindGPUComputeStorageTextures(cpass, 0, &ro_spec[0], 2)
		sdl.PushGPUComputeUniformData(cmd, 0, &fu, size_of(fu))
		sdl.DispatchGPUCompute(cpass, ncasc, FFT_N, 1)
		sdl.EndGPUComputePass(cpass)

		// 1c. Batched Radix-4 vertical IFFT -> D2 768x256 scratch textures (Metal-safe!)
		rw_out := [2]sdl.GPUStorageTextureReadWriteBinding{
			{texture = g.fft_disp_2d, cycle = false},
			{texture = g.fft_grad_2d, cycle = false},
		}
		ro_tmp := [2]^sdl.GPUTexture{g.fft_tmp0, g.fft_tmp1}
		cpass = sdl.BeginGPUComputePass(cmd, &rw_out[0], 2, nil, 0)
		sdl.BindGPUComputePipeline(cpass, g.cs_fft_vert)
		sdl.BindGPUComputeStorageTextures(cpass, 0, &ro_tmp[0], 2)
		sdl.DispatchGPUCompute(cpass, ncasc, FFT_N, 1)
		sdl.EndGPUComputePass(cpass)

		// Single CopyPass for active cascade slices into D2_ARRAY (Metal + Vulkan safe!).
		cp := sdl.BeginGPUCopyPass(cmd)
		for k in u32(0)..<ncasc {
			sdl.CopyGPUTextureToTexture(cp, {texture = g.fft_disp_2d, x = k*FFT_N}, {texture = g.fft_disp, layer = k}, FFT_N, FFT_N, 1, false)
			sdl.CopyGPUTextureToTexture(cp, {texture = g.fft_grad_2d, x = k*FFT_N}, {texture = g.fft_grad, layer = k}, FFT_N, FFT_N, 1, false)
		}
		sdl.EndGPUCopyPass(cp)

		g.fft_ready = true
		g.fft_last_t = phases.fft_t
		g.fft_last_casc = ncasc
	}
}

run_water_ripples :: proc(
	g: ^Gpu, cmd: ^sdl.GPUCommandBuffer, v: View,
	phases: Water_Clock_Phases, swell_dir: [2]f32, cover: f32,
	impulse_count: int, has_wet_in_win: bool, has_noncalm_in_win := true,
) {
	// 2 & 3. 512x512 (0.25 m/cell) local ripple PDE + advected foam/turbidity/wetness.
	// Skip entirely when no wet chunks lie within the 128 m ripple window, skip ripple PDE
	// whenever no impulses or rain fired within 6 s, and skip secondary advection over calm deep sea!
	new_origin := [2]i32{
		(i32(math.floor(v.focus.x)) - 64) & ~i32(3),
		(i32(math.floor(v.focus.z)) - 64) & ~i32(3),
	}
	if !has_wet_in_win && v.water_steps > 0 {
		g.ripple_inited = false
		g.ripple_pde_inited = false
		g.ripple_live_sec = 0
		g.sec_live_sec = 0
	}
	rain := smoothstep(0.72, 0.96, cover)
	if has_wet_in_win && (impulse_count > 0 || rain > 0.01) {
		g.ripple_live_sec = 6.0
		g.sec_live_sec = 12.0
	}
	if has_wet_in_win && has_noncalm_in_win {
		g.sec_live_sec = 12.0
	}
	run_sec := has_wet_in_win && (has_noncalm_in_win || g.ripple_live_sec > 0 || g.sec_live_sec > 0)
	if !run_sec && v.water_steps > 0 {
		g.ripple_inited = false
		g.ripple_pde_inited = false
	}
	steps := v.water_steps if run_sec else 0
	for step in 0..<steps {
		shift := [2]f32{f32(new_origin.x - g.ripple_origin.x)*4, f32(new_origin.y - g.ripple_origin.y)*4}
		if !g.ripple_inited do shift = {RIPPLE_N, RIPPLE_N}
		t := phases.fall_t - f32(steps - 1 - step)*f32(DT_SUB)

		run_pde := g.ripple_live_sec > 0
		if run_pde {
			pde_shift := shift if g.ripple_pde_inited else [2]f32{RIPPLE_N, RIPPLE_N}
			ru_pde := Ripple_U{
				origin_shift = {f32(new_origin.x), f32(new_origin.y), pde_shift.x, pde_shift.y},
				params       = {DT_SUB, rain, t, f32(impulse_count) if step == 0 else 0},
				eye_mod      = {f32(new_origin.x & 1023), f32(new_origin.y & 1023), swell_dir.x, swell_dir.y},
			}
			next_rip := 1 - g.ripple_idx
			rw_rip := sdl.GPUStorageTextureReadWriteBinding{texture = g.ripple[next_rip], cycle = false}
			rip_samplers := [4]sdl.GPUTextureSamplerBinding{
				{g.ripple[g.ripple_idx], g.clamp_nomip},
				{g.water_floor, g.nearest},
				{g.water_dyn, g.nearest},
				{g.water_flags, g.nearest},
			}
			cpass := sdl.BeginGPUComputePass(cmd, &rw_rip, 1, nil, 0)
			sdl.BindGPUComputePipeline(cpass, g.cs_ripple_step)
			sdl.BindGPUComputeSamplers(cpass, 0, &rip_samplers[0], 4)
			sdl.BindGPUComputeStorageBuffers(cpass, 0, &g.impulses_buf, 1)
			sdl.PushGPUComputeUniformData(cmd, 0, &ru_pde, size_of(ru_pde))
			sdl.DispatchGPUCompute(cpass, RIPPLE_N/16, RIPPLE_N/16, 1)
			sdl.EndGPUComputePass(cpass)
			g.ripple_idx = next_rip
			g.ripple_pde_inited = true
			g.ripple_live_sec = max(g.ripple_live_sec - f32(DT_SUB), 0)
		} else {
			g.ripple_pde_inited = false
		}

		ru_sec := Ripple_U{
			origin_shift = {f32(new_origin.x), f32(new_origin.y), shift.x, shift.y},
			params       = {DT_SUB, rain, t, 1.0 if run_pde else -1.0},
			eye_mod      = {f32(new_origin.x & 1023), f32(new_origin.y & 1023), swell_dir.x, swell_dir.y},
		}
		next_sec := 1 - g.sec_idx
		rw_sec := sdl.GPUStorageTextureReadWriteBinding{texture = g.secondary[next_sec], cycle = false}
		sec_samplers := [5]sdl.GPUTextureSamplerBinding{
			{g.secondary[g.sec_idx], g.clamp_nomip},
			{g.water_floor, g.nearest},
			{g.water_dyn, g.nearest},
			{g.water_flags, g.nearest},
			{g.ripple[g.ripple_idx], g.clamp_nomip},
		}
		cpass := sdl.BeginGPUComputePass(cmd, &rw_sec, 1, nil, 0)
		sdl.BindGPUComputePipeline(cpass, g.cs_secondary_advect)
		sdl.BindGPUComputeSamplers(cpass, 0, &sec_samplers[0], 5)
		sdl.PushGPUComputeUniformData(cmd, 0, &ru_sec, size_of(ru_sec))
		sdl.DispatchGPUCompute(cpass, RIPPLE_N/16, RIPPLE_N/16, 1)
		sdl.EndGPUComputePass(cpass)
		g.sec_idx = next_sec
		if !has_noncalm_in_win do g.sec_live_sec = max(g.sec_live_sec - f32(DT_SUB), 0)

		g.ripple_origin = new_origin
		g.ripple_inited = true
	}

	g.ripple_active = run_sec && g.ripple_inited
	g.ripple_live = g.ripple_active && g.ripple_pde_inited && g.ripple_live_sec > 0
}

run_water_spray :: proc(
	g: ^Gpu, cmd: ^sdl.GPUCommandBuffer, v: View,
	phases: Water_Clock_Phases, swell_dir: [2]f32, emitter_count: int,
) {
	// 4. Age the spray on water ticks. Newly visible falls populate a range
	// of ages in one pass, even when the camera arrives during a pause.
	retained := g.mist_active if g.mist_inited else u32(0)
	if emitter_count > 0 {
		g.mist_active = min(u32(emitter_count)*384, PARTICLE_MAX)
		g.mist_live_sec = 3.5
	} else if g.mist_live_sec > 0 {
		g.mist_live_sec -= v.dt
		if g.mist_live_sec <= 0 {
			g.mist_active = 0
			g.mist_inited = false
		}
	}
	if g.mist_active > 0 {
		iters := max(v.water_steps, int(retained < g.mist_active))
		last_tick := u32(math.floor(phases.fall_t*60)) + 3840
		if iters > 0 {
			wind_vel := swell_dir * SKY.wind
			spray_samplers := [2]sdl.GPUTextureSamplerBinding{
				{g.water_floor, g.nearest},
				{g.water_dyn, g.nearest},
			}
			rw_part := sdl.GPUStorageBufferReadWriteBinding{buffer = g.particles, cycle = false}
			groups := (g.mist_active + 63) / 64
			for iter in 0..<iters {
				su := Spray_U{
					origin_dt = {f32(g.mist_origin.x), f32(g.mist_origin.y), 0, DT_SUB if v.water_steps > 0 else 0},
					wind_time = {wind_vel.x, wind_vel.y, phases.fall_t, 0},
					counts    = {g.mist_active, u32(emitter_count), last_tick - u32(iters - 1 - iter), retained},
				}
				cpass := sdl.BeginGPUComputePass(cmd, nil, 0, &rw_part, 1)
				sdl.BindGPUComputePipeline(cpass, g.cs_spray_particles)
				sdl.BindGPUComputeSamplers(cpass, 0, &spray_samplers[0], 2)
				sdl.BindGPUComputeStorageBuffers(cpass, 0, &g.emitters_buf, 1)
				sdl.PushGPUComputeUniformData(cmd, 0, &su, size_of(su))
				sdl.DispatchGPUCompute(cpass, groups, 1, 1)
				retained = g.mist_active
				sdl.EndGPUComputePass(cpass)
			}
			if emitter_count > 0 do g.mist_inited = true
		}
	}
}

// One frame of rendering: batched staging copy pass -> compute hydrodynamics -> shadows -> clouds ->
// single-pass linear HDR 4x MSAA scene -> ACES/gamma present (window, --shot, or --video).
render :: proc(g: ^Gpu, w: ^World, v: View, shot := "", video: ^Movie = nil) {
	islands_upload(g, w.flood)
	cmd := sdl.AcquireGPUCommandBuffer(g.dev)
	swap: ^sdl.GPUTexture
	sw, sh: u32
	wait_from := sdl.GetPerformanceCounter()
	if ODIN_OS != .Linux && !g.unseen && video == nil && !sdl.WaitAndAcquireGPUSwapchainTexture(cmd, g.window, &swap, &sw, &sh) do swap = nil
	g.waited = f64(sdl.GetPerformanceCounter() - wait_from)/f64(sdl.GetPerformanceFrequency())
	if swap == nil {   // window hidden or minimised
		if shot == "" && !g.unseen {
			upload_flush(&g.uploads, g.dev, cmd)
			_ = sdl.SubmitGPUCommandBuffer(cmd)
			sdl.Delay(16)   // nothing to pace us while hidden
			return
		}
		pw, ph: i32
		sdl.GetWindowSizeInPixels(g.window, &pw, &ph)
		sw, sh = u32(pw), u32(ph)
	}
	resize(g, sw, sh)
	g.quads_drawn, g.plants_drawn, g.water_drawn, g.shadow_quads = 0, 0, 0, 0
	g.boxes_drawn = min(len(v.boxes), BOX_MAX)
	if g.boxes_drawn > 0 {
		upload_buf(&g.uploads, g.boxes, 0, raw_data(v.boxes), u32(g.boxes_drawn*size_of(Box)), true)
	}

	cut := v.level < NO_CUT

	// 1a. Dirty toroidal water tiles + unloaded-slot clears + drowned plants.
	tile_uploads := make([dynamic]Water_Tile_Upload, 0, 64, context.temp_allocator)
	water_collect_gpu_uploads(&w.water, &tile_uploads)

	Clear_Slot :: struct { slot: int, tx, tz: u32 }
	clear_slots := make([dynamic]Clear_Slot, 0, 16, context.temp_allocator)
	if w.water.rt != nil && len(w.water.rt.unloaded_slots) > 0 {
		for si in w.water.rt.unloaded_slots {
			s := int(si)
			if g.slot_loaded[s] && w.water.chunks[s] == nil {
				tx := u32((s & (WATER_SPAN - 1)) * CHUNK)
				tz := u32((s >> 5) * CHUNK)
				append(&clear_slots, Clear_Slot{s, tx, tz})
				g.slot_loaded[s] = false
			}
		}
		clear(&w.water.rt.unloaded_slots)
	}

	for &u in tile_uploads {
		s := int(u.slot)
		g.slot_loaded[s] = true
		if c := w.water.chunks[s]; c != nil {
			// Worker already guarantees calm strictly requires depth >= 5.0 m across all 1024 cells!
			c.calm = u.calm
			w.water.wet_blocks[s] = u.wet_blocks
			w.water.min_floor[s] = u.min_floor
			w.water.max_top[s] = u.max_top
			was_unbuilt := w.water.unbuilt[s]
			if was_unbuilt {
				w.water.unbuilt[s] = false
				w.water.mask_stale = true
			}
			w.water.stale[s] = false
			if (u.wet_mask_changed || was_unbuilt) && len(c.plants) > 0 && plants_drowned(&w.water, c) != c.drowned {
				c.drowned = plants_upload(g, c, &w.water)
				g.cmd_cache.valid = false
			}
		}
	}
	if w.water.rt != nil && len(w.water.rt.unbuilt_slots) > 0 {
		for si in w.water.rt.unbuilt_slots {
			s := int(si)
			if w.water.chunks[s] != nil && w.water.unbuilt[s] {
				w.water.unbuilt[s] = false
				w.water.mask_stale = true
			}
			w.water.stale[s] = false
		}
		clear(&w.water.rt.unbuilt_slots)
	}

	// 1b. Sparse active-cut-band underground water override (O(1) skip when no spans changed or exist!).
	sub_uploads := make([dynamic]Water_Sub_Upload, 0, 8, context.temp_allocator)
	clear_subs := make([dynamic]Clear_Slot, 0, 8, context.temp_allocator)
	cur_cut_f := f32(v.level) if cut else f32(NO_CUT)
	cur_sub_ver := w.water.rt.sub_ver_seq if w.water.rt != nil else u64(0)
	has_any_sub := g.has_any_sub_cached
	if cur_sub_ver != g.uploaded_sub_ver || (has_any_sub && cur_cut_f != g.uploaded_sub_cut) || (w.water.rt != nil && w.water.rt.banks[w.water.rt.read_idx].extra_span_count > 0 && cur_cut_f != g.uploaded_sub_cut) {
		water_collect_sub_uploads(&w.water, cur_cut_f, &sub_uploads)
		sub_present: [WATER_SLOTS]bool
		for u in sub_uploads do sub_present[u.slot] = true
		has_any_sub = false
		for s in 0..<WATER_SLOTS {
			if g.slot_has_sub[s] && !sub_present[s] {
				tx := u32((s & (WATER_SPAN - 1)) * CHUNK)
				tz := u32((s >> 5) * CHUNK)
				append(&clear_subs, Clear_Slot{s, tx, tz})
				g.slot_has_sub[s] = false
			} else if sub_present[s] {
				g.slot_has_sub[s] = true
				has_any_sub = true
			}
		}
		g.uploaded_sub_ver = cur_sub_ver
		g.uploaded_sub_cut = cur_cut_f
		g.has_any_sub_cached = has_any_sub
	}

	// 1d. Off-thread packed step sheets + parabolic drops + underground sub-quads.
	// Upload ONLY when version changed (eliminates 500 KB/frame redundant staging copies!).
	sheets_src, sheets_orig, sheets_ver := water_packed_sheets(&w.water)
	subq_src, subq_orig, subq_ver       := water_packed_sub_quads(&w.water)
	g.sheets_count, g.sheets_origin       = u32(len(sheets_src)), sheets_orig
	g.sub_quads_count, g.sub_quads_origin = u32(len(subq_src)), subq_orig
	upload_sheets := len(sheets_src) > 0 && sheets_ver != g.uploaded_sheets_ver
	upload_subq   := len(subq_src) > 0 && subq_ver != g.uploaded_subq_ver

	// 1e. Live discharge-scaled curved waterfalls & spray emitters for the nearest island.
	near := island_near(v.eye.x, v.eye.z)
	live_falls := make([dynamic]Water_Quad, 0, 256, context.temp_allocator)
	emitters := make([dynamic]Gpu_Spray_Emitter, 0, EMITTER_MAX, context.temp_allocator)
	if !g.mist_inited {
		g.mist_origin = {i32(math.floor(v.focus.x)) & ~i32(31), i32(math.floor(v.focus.z)) & ~i32(31)}
	}
	// Re-anchor mist origin only if player moved > 2 km away.
	if abs(f64(g.mist_origin.x) - v.focus.x) > 2000 || abs(f64(g.mist_origin.y) - v.focus.z) > 2000 {
		g.mist_origin = {i32(math.floor(v.focus.x)) & ~i32(31), i32(math.floor(v.focus.z)) & ~i32(31)}
		g.mist_inited = false
		g.mist_active = 0
	}
	g.falls_live_island = nil
	g.falls_live_count = 0
	if near != nil && len(near.rivers.drops) > 0 && len(near.rivers.falls_ranges) > 0 {
		scales := make([]f32, len(near.rivers.drops), context.temp_allocator)
		any_scaled := false
		for d, i in near.rivers.drops {
			wx := f64(d.lip.x) + f64(near.region.origin.x)
			wz := f64(d.lip.y) + f64(near.region.origin.y)
			sc := water_fall_discharge_scale(&w.water, wx, wz, d.flow)
			scales[i] = sc
			if abs(sc - 1.0) > 0.02 do any_scaled = true
			if len(emitters) < EMITTER_MAX && sc >= 0.02 && math.hypot(wx - v.focus.x, wz - v.focus.z) <= 320.0 {
				h := max(d.top - d.foot, 2.5)
				fall_t := math.sqrt(2.0*h/9.81)
				land_x := wx + f64(d.dir.x*d.speed*fall_t)
				land_z := wz + f64(d.dir.y*d.speed*fall_t)
				append(&emitters, Gpu_Spray_Emitter{
					lip_half  = {f32(wx - f64(g.mist_origin.x)), d.top,  f32(wz - f64(g.mist_origin.y)), d.half},
					land_h    = {f32(land_x - f64(g.mist_origin.x)), d.foot, f32(land_z - f64(g.mist_origin.y)), h},
					dir_speed = {d.dir.x, d.dir.y, d.speed, sc},
				})
			}
		}
		if any_scaled {
			falls_build_live_quads(&near.rivers, scales, &live_falls)
			g.falls_live_island = near
			g.falls_live_count = u32(len(live_falls))
		}
	}

	// 1f. Compute wake/splash/fall impulses from water.odin.
	raw_impulses := make([dynamic]Water_Impulse, 0, 32, context.temp_allocator)
	if v.water_steps > 0 do water_consume_impulses(&w.water, &raw_impulses)
	// Every stamp is tested at 512² points. Reject distant falls and fish once here.
	n_local := 0
	for imp in raw_impulses {
		margin := f32(68) + 2*imp.radius
		if abs(imp.pos.x - f32(v.focus.x)) > margin || abs(imp.pos.y - f32(v.focus.z)) > margin do continue
		raw_impulses[n_local] = imp
		n_local += 1
	}
	gpu_impulses := make([]Gpu_Impulse, n_local, context.temp_allocator)
	for imp, i in raw_impulses[:len(gpu_impulses)] {
		gpu_impulses[i] = {
			pos_rad_str = {imp.pos.x, imp.pos.y, imp.radius, imp.strength},
			dir_kind    = {imp.dir.x, imp.dir.y, f32(imp.kind), 0},
		}
	}

	// Stage dynamic water data before dispatching compute.
	TILE_FL_BYTES  :: u32(WATER_CELLS*4)
	TILE_DYN_BYTES :: u32(WATER_CELLS*8)
	TILE_FLG_BYTES :: u32(WATER_CELLS)
	TILE_SUBD_BYTES :: u32(WATER_CELLS*2)
	MASK_BYTES     :: u32(WATER_SPAN*WATER_SPAN)

	cursor: u32 = 0
	alloc_stage :: proc(cur: ^u32, bytes: u32) -> u32 {
		if bytes == 0 do return 0
		off := align16(cur^)
		cur^ = off + bytes
		return off
	}

	off_sheets := alloc_stage(&cursor, u32(len(sheets_src)*size_of(Water_Quad)) if upload_sheets else 0)
	off_subq   := alloc_stage(&cursor, u32(len(subq_src)*size_of(Water_Quad)) if upload_subq else 0)
	off_live_falls := alloc_stage(&cursor, u32(len(live_falls)*size_of(Water_Quad)))
	off_imp   := alloc_stage(&cursor, u32(len(gpu_impulses)*size_of(Gpu_Impulse)))
	off_emit  := alloc_stage(&cursor, u32(len(emitters)*size_of(Gpu_Spray_Emitter)))
	off_mask  := alloc_stage(&cursor, MASK_BYTES if w.water.mask_stale else 0)

	Tile_Offs :: struct { fl, dyn, flg: u32 }
	tile_offs := make([]Tile_Offs, len(tile_uploads), context.temp_allocator)
	for u, i in tile_uploads {
		if u.floor_dirty do tile_offs[i].fl  = alloc_stage(&cursor, TILE_FL_BYTES)
		if u.dyn_dirty   do tile_offs[i].dyn = alloc_stage(&cursor, TILE_DYN_BYTES)
		if u.wet_mask_changed || u.floor_dirty do tile_offs[i].flg = alloc_stage(&cursor, TILE_FLG_BYTES)
	}
	Sub_Offs :: struct { fl, dp: u32 }
	sub_offs := make([]Sub_Offs, len(sub_uploads), context.temp_allocator)
	for _, i in sub_uploads {
		sub_offs[i].fl = alloc_stage(&cursor, TILE_FL_BYTES)
		sub_offs[i].dp = alloc_stage(&cursor, TILE_SUBD_BYTES)
	}
	need_clear_tpl := len(clear_slots) > 0 || len(clear_subs) > 0
	off_clr_fl   := alloc_stage(&cursor, TILE_FL_BYTES   if need_clear_tpl else 0)
	off_clr_dyn  := alloc_stage(&cursor, TILE_DYN_BYTES  if len(clear_slots) > 0 else 0)
	off_clr_flg  := alloc_stage(&cursor, TILE_FLG_BYTES  if len(clear_slots) > 0 else 0)
	off_clr_subd := alloc_stage(&cursor, TILE_SUBD_BYTES if len(clear_subs) > 0 else 0)

	if cursor > 0 {
		ensure_staging(g, cursor)
		mapped := cast([^]u8)sdl.MapGPUTransferBuffer(g.dev, g.stage_buf, true)
		if upload_sheets {
			n := u32(len(sheets_src)*size_of(Water_Quad))
			copy(mapped[off_sheets:off_sheets + n], (cast([^]u8)raw_data(sheets_src))[:n])
		}
		if upload_subq {
			n := u32(len(subq_src)*size_of(Water_Quad))
			copy(mapped[off_subq:off_subq + n], (cast([^]u8)raw_data(subq_src))[:n])
		}
		if len(live_falls) > 0 {
			n := u32(len(live_falls)*size_of(Water_Quad))
			copy(mapped[off_live_falls:off_live_falls + n], (cast([^]u8)raw_data(live_falls))[:n])
		}
		if len(gpu_impulses) > 0 {
			n := u32(len(gpu_impulses)*size_of(Gpu_Impulse))
			copy(mapped[off_imp:off_imp + n], (cast([^]u8)raw_data(gpu_impulses))[:n])
		}
		if len(emitters) > 0 {
			n := u32(len(emitters)*size_of(Gpu_Spray_Emitter))
			copy(mapped[off_emit:off_emit + n], (cast([^]u8)raw_data(emitters))[:n])
		}
		if w.water.mask_stale {
			for c, s in w.water.chunks do mapped[off_mask + u32(s)] = w.water.detail[s] | (128 if c != nil && !w.water.unbuilt[s] else 0)
		}
		for u, i in tile_uploads {
			if u.floor_dirty do copy(mapped[tile_offs[i].fl:tile_offs[i].fl + TILE_FL_BYTES], slice.to_bytes(u.floor_data^[:]))
			if u.dyn_dirty {
				copy(mapped[tile_offs[i].dyn:tile_offs[i].dyn + TILE_DYN_BYTES], slice.to_bytes(u.dyn_data^[:]))
			}
			if u.wet_mask_changed || u.floor_dirty {
				copy(mapped[tile_offs[i].flg:tile_offs[i].flg + TILE_FLG_BYTES], u.flags_data^[:])
			}
		}
		for &u, i in sub_uploads {
			copy(mapped[sub_offs[i].fl:sub_offs[i].fl + TILE_FL_BYTES], slice.to_bytes(u.sub_floor[:]))
			copy(mapped[sub_offs[i].dp:sub_offs[i].dp + TILE_SUBD_BYTES], slice.to_bytes(u.sub_depth[:]))
		}
		if need_clear_tpl do copy(mapped[off_clr_fl:off_clr_fl + TILE_FL_BYTES], slice.to_bytes(g.clear_floor))
		if len(clear_slots) > 0 {
			copy(mapped[off_clr_dyn:off_clr_dyn + TILE_DYN_BYTES], slice.to_bytes(g.clear_dyn))
			copy(mapped[off_clr_flg:off_clr_flg + TILE_FLG_BYTES], g.clear_flags)
		}
		if len(clear_subs) > 0 do copy(mapped[off_clr_subd:off_clr_subd + TILE_SUBD_BYTES], slice.to_bytes(g.clear_sub_depth))
		sdl.UnmapGPUTransferBuffer(g.dev, g.stage_buf)

		// Ensure persistent dynamic GPU vertex buffers have enough room.
		if upload_sheets       do ensure_gpu_buf(g.dev, &g.sheets_buf, &g.sheets_room, len(sheets_src), size_of(Water_Quad), {.VERTEX})
		if upload_subq         do ensure_gpu_buf(g.dev, &g.sub_quads_buf, &g.sub_quads_room, len(subq_src), size_of(Water_Quad), {.VERTEX})
		if len(live_falls) > 0 do ensure_gpu_buf(g.dev, &g.falls_live_buf, &g.falls_live_room, len(live_falls), size_of(Water_Quad), {.VERTEX})
	}

	// Weather and the local ripple window for this frame.
	cover, base := weather_at(v.day, v.hour)
	if v.weather.x >= 0 do cover, base = v.weather.x, v.weather.y
	from := math.to_radians(home.region.shape.swell)
	swell_dir := w.water.swell_dir
	phases := water_clock_phases(v.clock_seconds)
	// Check whether any wet (and any non-calm wet) chunk overlaps the 128 m local ripple/secondary window.
	has_wet_in_win := false
	has_noncalm_in_win := false
	if w.finest == 0 {
		win_x0 := (i32(math.floor(v.focus.x)) - 64) >> CHUNK_SHIFT
		win_x1 := (i32(math.floor(v.focus.x)) + 64) >> CHUNK_SHIFT
		win_z0 := (i32(math.floor(v.focus.z)) - 64) >> CHUNK_SHIFT
		win_z1 := (i32(math.floor(v.focus.z)) + 64) >> CHUNK_SHIFT
		for cz in win_z0..=win_z1 {
			for cx in win_x0..=win_x1 {
				slot := water_slot(cx, cz)
				if c := w.water.chunks[slot]; c != nil && c.key.x == cx && c.key.z == cz && w.water.wet[slot] {
					has_wet_in_win = true
					if !c.calm {
						has_noncalm_in_win = true
						break
					}
				}
			}
			if has_noncalm_in_win do break
		}
	}
	// Camera. Positions sent to the GPU are relative to the eye.
	tan_y := math.tan(math.to_radians(v.fov)/2)
	tan_x := tan_y*f32(sw)/f32(sh)
	fwd := look_dir(v.yaw, v.pitch)
	right := [3]f32{math.cos(v.yaw), 0, math.sin(v.yaw)}
	up := linalg.cross(right, fwd)
	cam_at := known_point(v.focus.x, v.focus.z)
	cam_lat, _ := climate_latitude_km(cam_at.x, cam_at.y)
	sun := sun_dir(v.hour, v.day, cam_lat)

	f: Frame
	f.view_proj = {
		right.x/tan_x, right.y/tan_x, right.z/tan_x, 0,
		up.x/tan_y, up.y/tan_y, up.z/tan_y, 0,
		0, 0, 0, NEAR,
		fwd.x, fwd.y, fwd.z, 0,
	}
	f.cascade_r = CASCADE_RADIUS
	f.sun = {sun.x, sun.y, sun.z, v.seconds}
	f.cam = {f32(math.mod(v.eye.x, 65536)), f32(v.eye.y), f32(math.mod(v.eye.z, 65536)), SEA_SURFACE}
	f.outcrop = {f32(v.eye.x), f32(v.eye.z), f32(Mat.Mudstone), f32(Mat.Marble_Scree)}
	f.cam_r = {right.x*tan_x, right.y*tan_x, right.z*tan_x, 0}
	f.cam_u = {up.x*tan_y, up.y*tan_y, up.z*tan_y, 0}
	f.cam_f = {fwd.x, fwd.y, fwd.z, 0}
	f.screen = {f32(sw), f32(sh), 1 if v.crosshair else 0, math.mod(v.day + (v.hour + v.seconds/3600)/24, 365)}
	// The camera in the cloud field, which drifts downwind from the start island's swell, and on the
	// land's grid of the island nearest, whose `lifted` alone raises a cap.
	drift := f64(SKY.wind)*((f64(v.day)*24 + f64(v.hour))*3600 + f64(v.seconds))
	near_max_lifted := f32(-1e9)
	for &isl, fi in formed do if &isl == near && fi < len(g.island_max_lifted) {
		near_max_lifted = g.island_max_lifted[fi]
		break
	}
	lifted_tex := near.lifted
	if g.continent_lifted != nil && (off_island(near, v.eye.x, v.eye.z) > 0 || v.eye.y >= 2500) {
		corner := continent_corner_world()
		f.cloud = {f32(math.mod(v.eye.x + math.sin(from)*drift, 65536)), f32(math.mod(v.eye.z - math.cos(from)*drift, 65536)), f32(v.eye.x - corner.x), f32(v.eye.z - corner.y)}
		f.weather = {cover, base, SKY.deck, f32(CONTINENT_SIDE)}
		lifted_tex = g.continent_lifted
		near_max_lifted = 9000
	} else {
		f.cloud = {f32(math.mod(v.eye.x + math.sin(from)*drift, 65536)), f32(math.mod(v.eye.z - math.cos(from)*drift, 65536)), f32(v.eye.x - f64(near.region.origin.x) + near.region.size/2), f32(v.eye.z - f64(near.region.origin.y) + near.region.size/2)}
		f.weather = {cover, base, SKY.deck, f32(near.region.size)}
	}
	daylight_colours(&f)
	has_clouds := !v.above && (f.sky_misc.y < 1.0 || near_max_lifted > base - 30.0)
	f.sky_misc.w = 1.0 if has_clouds else 0.0
	refl_max_h := (max(near_max_lifted, f32(0.0)) + 32.0) if near_max_lifted > -1e6 else f32(1e5)
	f.cloud_map = {0, 0, 0.5 / CLOUD_MAP_R, refl_max_h}
	if v.has_target {
		f.target = {f32(f64(v.target.x) - v.eye.x), f32(f64(v.target.y) - v.eye.y), f32(f64(v.target.z) - v.eye.z), 2 if v.above else 1}
	}
	if v.has_mark {
		f.mark = {f32(f64(v.mark[0].x) - v.eye.x), f32(f64(v.mark[0].y) - v.eye.y), f32(f64(v.mark[0].z) - v.eye.z), 1}
		f.mark_size = {f32(v.mark[1].x - v.mark[0].x + 1), f32(v.mark[1].y - v.mark[0].y + 1), f32(v.mark[1].z - v.mark[0].z + 1), 0}
	}
	f.mark_size.w = 1 if has_any_sub else 0
	focus := [3]f32{f32(v.focus.x - v.eye.x), f32(v.focus.y - v.eye.y), f32(v.focus.z - v.eye.z)}
	f.focus = {focus.x, focus.y, focus.z, 1 if v.above else 0}
	f.cut = {f32(v.level - v.eye.y) if cut else NO_CUT, 1 if v.bare else 0, f32(Mat.Birch_Leaves), f32(Mat.Alder_Leaves)}
	eye_i := [4]i32{i32(math.floor(v.eye.x)), i32(math.floor(v.eye.y)), i32(math.floor(v.eye.z)), 0}
	eye_f := [4]f32{f32(v.eye.x - f64(eye_i.x)), f32(v.eye.y - f64(eye_i.y)), f32(v.eye.z - f64(eye_i.z)), 0}
	f.eye_i, f.eye_f = eye_i, eye_f

	// Exact toroidal eye coordinate mod 1024 (drift-free at any world position) & water optics.
	eye_ix, eye_iz := math.floor(v.eye.x), math.floor(v.eye.z)
	eye_mod_x := f32(i32(eye_ix) & (WATER_N - 1)) + f32(v.eye.x - eye_ix)
	eye_mod_z := f32(i32(eye_iz) & (WATER_N - 1)) + f32(v.eye.z - eye_iz)
	sim_rad := f32(RADIUS*CHUNK - 20) if w.finest == 0 else f32(0)
	f.cam_world = {eye_mod_x, eye_mod_z, sim_rad, 16.0}
	f.water_phase = {phases.fft_t, phases.flow_t, phases.fall_t, 1 if v.surf else 0}
	f.gerstner0 = {phases.gerstner[0], phases.gerstner[1], phases.gerstner[2], phases.gerstner[3]}
	f.gerstner1 = {phases.gerstner[4], phases.gerstner[5], phases.gerstner[6], phases.gerstner[7]}
	sub_d, sub_t := water_camera_submerged(&w.water, v.eye)
	if v.above do sub_d = 0   // overhead camera never enters underwater mode
	f.submerged = {sub_d, f32(sub_t), SKY.wind + cover*4.0, smoothstep(0.75, 0.98, cover)}
	for k in Water_Optical_Kind do f.optics[int(k)] = WATER_OPTICS[k]

	// Shadow cascades are boxes centred on the camera, or from above on the ground under the view's
	// middle (the focus), looking along the sunlight. Each
	// centre moves in whole texels so shadow edges hold still while the camera moves. A
	// cascade that is not redrawn this frame is read as it was drawn, sun and all, so a clock
	// that moves the sun costs no extra redraws.
	light := -sun
	l_right := linalg.normalize(linalg.cross(light, [3]f32{0, 1, 0}))
	l_up := linalg.cross(l_right, light)
	along :: proc(p: [3]f64, axis: [3]f32) -> f64 { return p.x*f64(axis.x) + p.y*f64(axis.y) + p.z*f64(axis.z) }
	eye_lit := [3]f64{along(v.eye, l_right), along(v.eye, l_up), along(v.eye, light)}
	mid_lit := [3]f64{along(v.focus, l_right), along(v.focus, l_up), along(v.focus, light)}
	radius := CASCADE_RADIUS
	redraw := shadow_updates_spatial(&g.shadows, {
		eye = v.eye, focus = v.focus, sun = sun, yaw = v.yaw, pitch = v.pitch, tan_x = tan_x, tan_y = tan_y,
		level = v.level, bare = v.bare, meshes = w.meshes, volume = w.volume,
	}, g.frame, l_right, l_up, light, w.shadow_dirty[:], shot != "")
	clear(&w.shadow_dirty)
	offset: [4][3]f32
	shadow_vp: [4]matrix[4, 4]f32
	for r, i in radius {
		if redraw[i] {
			texel := f64(2*r/SHADOW_RES)
			o := eye_lit - {math.floor(mid_lit.x/texel)*texel, math.floor(mid_lit.y/texel)*texel, mid_lit.z}
			offset[i] = {f32(o.x), f32(o.y), f32(o.z)}
			d := 4*r   // depth range; casters nearer the sun than this are clamped, not lost
			g.cascade_vp[i] = {
				l_right.x/r, l_right.y/r, l_right.z/r, offset[i].x/r,
				l_up.x/r, l_up.y/r, l_up.z/r, offset[i].y/r,
				light.x/d, light.y/d, light.z/d, offset[i].z/d + 0.5,
				0, 0, 0, 1,
			}
			g.cascade_eye[i] = v.eye
		}
		m := g.cascade_vp[i]
		moved := v.eye - g.cascade_eye[i]
		for row in 0..<3 do m[row, 3] += m[row, 0]*f32(moved.x) + m[row, 1]*f32(moved.y) + m[row, 2]*f32(moved.z)
		shadow_vp[i] = m
		// Pre-bake UV scale/offset (0.5*x+0.5, 0.5-0.5*y) and depth bias (-0.0006) into 3 rows.
		f.shadow_m[i*3 + 0] = { 0.5*m[0, 0],  0.5*m[0, 1],  0.5*m[0, 2],  0.5*m[0, 3] + 0.5}
		f.shadow_m[i*3 + 1] = {-0.5*m[1, 0], -0.5*m[1, 1], -0.5*m[1, 2],  0.5 - 0.5*m[1, 3]}
		f.shadow_m[i*3 + 2] = {     m[2, 0],      m[2, 1],      m[2, 2],      m[2, 3] - 0.0006}
	}
	g.frame += 1

	shadow_ranges: [4]Cmd_Range
	shadow_cap_ranges: [4]Cmd_Range
	terrain_range, scene_cap_range, leaf_pre_range, leaf_range, plant_range: Cmd_Range
	vis_islands := make([dynamic]^Formed, 0, len(formed), context.temp_allocator)
	g.shadow_layers = 0
	sea_visible := true
	far_sea_visible := true

	cmd_key := Cmd_Cache_Key{
		eye = v.eye, focus = v.focus, yaw = v.yaw, pitch = v.pitch, tan_x = tan_x, tan_y = tan_y,
		level = v.level, bare = v.bare, above = v.above,
		meshes = w.meshes, volume = w.volume, cap_ver = g.cap_ver, island_ver = g.island_ver,
	}
	need_shadow := redraw != {}
	if !need_shadow && g.cmd_cache.valid && g.cmd_cache.key == cmd_key {
		terrain_range = g.cmd_cache.terrain_range
		scene_cap_range = g.cmd_cache.scene_cap_range
		leaf_pre_range = g.cmd_cache.leaf_pre_range
		leaf_range = g.cmd_cache.leaf_range
		plant_range = g.cmd_cache.plant_range
		g.quads_drawn = g.cmd_cache.quads_drawn
		g.plants_drawn = g.cmd_cache.plants_drawn
		sea_visible = g.cmd_cache.sea_visible
		far_sea_visible = g.cmd_cache.far_sea_visible
		for idx in g.cmd_cache.vis_islands do append(&vis_islands, &formed[idx])
	} else {
		// Single cache-linear pass over compact 32-byte Cull_Entry array: frustum-culls the main
		// view directly into 32 O(N) logarithmic front-to-back bins (no pointer chasing, no O(N log N)
		// sort), and collects shadow candidates only on frames that actually redraw a cascade.
		Vis_Item :: struct {
			idx:      u32,
			lo, hi:   [3]f32,
			near_sq:  f32,
			level:    u8,
			mask:     u8,
			frustum:  u8,   // 1 = intersecting, 2 = strictly inside
			bin:      u8,
		}
		Shadow_Item :: struct {
			idx:    u32,
			lo, hi: [3]f32,
			level:  u8,
			mask:   u8,
		}
		planes := [4][3]f32{fwd*tan_x + right, fwd*tan_x - right, fwd*tan_y + up, fwd*tan_y - up}
		shadow_min_hi := f32(SEA_SURFACE - DARK - v.eye.y)
		inv_2earth :: f32(1.0 / (2.0 * EARTH))
		max_shadow_r := f32(0)
		min_shadow_lvl := u8(LEVELS)
		if need_shadow {
			ml_arr := CASCADE_MIN_LEVEL
			for i in 0..<4 do if redraw[i] {
				max_shadow_r = max(max_shadow_r, radius[i])
				min_shadow_lvl = min(min_shadow_lvl, u8(ml_arr[i]))
			}
		}
		shadow_reach := 3.0 * max_shadow_r
		vis_raw := make([dynamic]Vis_Item, 0, len(w.cull_list)/2 + 16, context.temp_allocator)
		shadow_items := make([dynamic]Shadow_Item, 0, len(w.cull_list)/2 if need_shadow else 0, context.temp_allocator)
		bin_counts: [32]u32
		lowest := f32(0)
		ex, ey, ez := v.eye.x, v.eye.y, v.eye.z
		cut_x := f.cut.x

		for e, idx in w.cull_list {
			if e.quad_count == 0 && e.level != 0 do continue
			if !need_shadow && e.level > 0 && e.child_mask == 0 do continue
			if e.level == 0 && f64(e.y_lo) >= v.level do continue
			x := f32(f64(e.wx) - ex)
			z := f32(f64(e.wz) - ez)
			sz := f32(e.size)
			lo_y := f32(f64(e.y_lo) - ey)
			hi_y := f32(f64(e.y_hi) - ey)
		// Allow for waves and rising water, even if this chunk was dry when cached.
		if e.level == 0 do hi_y += 2
			lowest = min(lowest, lo_y)
			if cut {
				hi_y = min(hi_y, cut_x)
				if e.level > 0 do lo_y = min(lo_y, cut_x)
			}
			x1, z1 := x + sz, z + sz
			mx := max(x*x, x1*x1)
			mz := max(z*z, z1*z1)
			lo := [3]f32{x, lo_y - (mx + mz)*inv_2earth, z}
			hi := [3]f32{x1, hi_y, z1}
			if need_shadow && e.level >= min_shadow_lvl && hi_y >= shadow_min_hi && (e.level < 9 || w.finest > 6) {
				half := sz * 0.5
				if abs(x + half - focus.x) <= shadow_reach + half && abs(z + half - focus.z) <= shadow_reach + half {
					append(&shadow_items, Shadow_Item{idx = u32(idx), lo = lo, hi = hi, level = e.level, mask = e.child_mask})
				}
			}
			if e.level > 0 && e.child_mask == 0 do continue
			fr := classify_frustum(planes, lo, hi)
			if fr == 0 do continue
			cx := clamp(f32(0), lo.x, hi.x)
			cy := clamp(f32(0), lo_y, hi_y)
			cz := clamp(f32(0), lo.z, hi.z)
			nsq := cx*cx + cy*cy + cz*cz
			bin := u8(31 - intrinsics.count_leading_zeros(u32(nsq) | 1))
			bin_counts[bin] += 1
			append(&vis_raw, Vis_Item{idx = u32(idx), lo = lo, hi = hi, near_sq = nsq, level = e.level, mask = e.child_mask, frustum = fr, bin = bin})
		}

		// On-demand cut-cap tracking: visible L0 chunks keep material-accurate cached c.cap_quads;
		// off-screen shadow-only L0 chunks use fast 1-quad bedrock / 32-bit bitmask caps (0 block_rock).
		scene_cap_tag := make([]i32, len(w.l0_list) if cut else 0, context.temp_allocator)
		for &t in scene_cap_tag do t = -1
		shadow_cap_tag := make([]i32, len(w.l0_list) if cut else 0, context.temp_allocator)
		for &t in shadow_cap_tag do t = -1
		scene_cap_list := make([dynamic]^Chunk, 0, 64 if cut else 0, context.temp_allocator)
		shadow_only_list := make([dynamic]^Chunk, 0, 64 if cut else 0, context.temp_allocator)
		shadow_cap_chunks: [2][dynamic]^Chunk

		// Build all indirect draw commands upfront so every upload lands in one copy pass and
		// every render pass issues one indirect draw per pipeline.
		idx_cmds := make([dynamic]sdl.GPUIndexedIndirectDrawCommand, 0, 2048, context.temp_allocator)
		if need_shadow {
			min_level := CASCADE_MIN_LEVEL
			WIDE :: 1.4
			wide := [4][3]f32{fwd*tan_x*WIDE + right, fwd*tan_x*WIDE - right, fwd*tan_y*WIDE + up, fwd*tan_y*WIDE - up}
			wide_light: [4]f32
			wide_len: [4]f32
			for p, pi in wide {
				wide_light[pi] = max(linalg.dot(p, light), 0)
				wide_len[pi] = linalg.length(p)
			}
			inv_ly := 1.0 / max(-light.y, 0.05)
			abs_r := [3]f32{abs(l_right.x), abs(l_right.y), abs(l_right.z)}
			abs_u := [3]f32{abs(l_up.x), abs(l_up.y), abs(l_up.z)}
			// Cyclic slot order: bit 0=+X, 1=+Z, 2=+Y, 3=-X, 4=-Z, 5=-Y.
			lit_faces: u8
			if sun.x > 0 do lit_faces |= 1
			if sun.z > 0 do lit_faces |= 2
			if sun.y > 0 do lit_faces |= 4
			if sun.x < 0 do lit_faces |= 8
			if sun.z < 0 do lit_faces |= 16
			if sun.y < 0 do lit_faces |= 32
			for r, i in radius {
				if !redraw[i] do continue
				g.shadow_layers += 1
				wide_margin: [4]f32
				for pi in 0..<4 do wide_margin[pi] = 0.07 * r * wide_len[pi]
				cascade := Caster{
					r = r, max_fall = 2*r, offset = offset[i],
					l_right = l_right, l_up = l_up, abs_r = abs_r, abs_u = abs_u,
					inv_ly = inv_ly, lowest = lowest, wide = wide,
					wide_light = wide_light, wide_margin = wide_margin,
				}
				ml := u8(min_level[i])
				first := u32(len(idx_cmds))
				for &it in shadow_items {
					if it.level < ml || !shades(cascade, it.lo, it.hi) do continue
					c := w.ready_list[it.idx]
					if it.level == 0 {
						faces := [4]u8{lit_faces, 0 if v.bare else lit_faces, 0, 0}
						g.shadow_quads += emit_item_cmds(&idx_cmds, c, faces, 2)
					} else {
						faces: [4]u8
						force_all := it.level == ml
						for q in 0..<4 {
							if !force_all && (it.mask & (1 << uint(q))) == 0 do continue
							qlo, qhi := quarter_box(it.lo, it.hi, q)
							if shades(cascade, qlo, qhi) do faces[q] = lit_faces
						}
						g.shadow_quads += emit_far_cmds(&idx_cmds, c, faces)
					}
				}
				shadow_ranges[i] = {first, u32(len(idx_cmds)) - first}
				if ml == 0 && cut {
					shadow_cap_chunks[i] = make([dynamic]^Chunk, 0, 64, context.temp_allocator)
					for c in w.l0_list {
						if len(c.blocks) == 0 || i32(v.level) - 1 - c.y_base >= c.h do continue
						x, z := f32(f64(c.key.x*CHUNK) - ex), f32(f64(c.key.z*CHUNK) - ez)
						lo, hi := [3]f32{x, cut_x - 1, z}, [3]f32{x + CHUNK, cut_x, z + CHUNK}
						if !shades(cascade, lo, hi) do continue
						append(&shadow_cap_chunks[i], c)
					}
				}
			}
		}

		// O(N) counting sort into front-to-back logarithmic distance buckets for Early-Z.
		bin_off: [32]u32
		acc := u32(0)
		for b in 0..<32 {
			bin_off[b] = acc
			acc += bin_counts[b]
		}
		vis := make([]Vis_Item, len(vis_raw), context.temp_allocator)
		for it in vis_raw {
			pos := bin_off[it.bin]
			bin_off[it.bin] = pos + 1
			vis[pos] = it
		}

		Lacy_Item :: struct { c: ^Chunk, toward: u8 }
		lacy := make([dynamic]Lacy_Item, 0, 64, context.temp_allocator)
		seen_l0 := make([dynamic]Vis_Item, 0, 128, context.temp_allocator)
		LEAF_FAR_SQ :: f32(LEAF_FAR * LEAF_FAR)
		terrain_first := u32(len(idx_cmds))
		for &it in vis {
			c := w.ready_list[it.idx]
			if it.level == 0 {
				append(&seen_l0, it)
				toward := facing_eye(it.lo, it.hi)
				if v.above {
					faces := [4]u8{toward, 0 if v.bare else toward, 0, 0}
					g.quads_drawn += emit_item_cmds(&idx_cmds, c, faces, 2)
				} else if it.near_sq < LEAF_FAR_SQ {
					g.quads_drawn += emit_part_cmds(&idx_cmds, c, 0, toward)
					if c.leaf_count > 0 do append(&lacy, Lacy_Item{c, toward})
				} else {
					faces := [4]u8{toward, toward, 0, 0}
					g.quads_drawn += emit_item_cmds(&idx_cmds, c, faces, 2)
				}
			} else {
				faces: [4]u8
				same_side := (it.lo.x >= 0 || it.hi.x <= 0) && (it.lo.z >= 0 || it.hi.z <= 0)
				if it.frustum == 2 && same_side {
					toward := facing_eye(it.lo, it.hi)
					for q in 0..<4 do if it.mask & (1 << uint(q)) != 0 do faces[q] = toward
				} else {
					for q in 0..<4 {
						if it.mask & (1 << uint(q)) == 0 do continue
						qlo, qhi := quarter_box(it.lo, it.hi, q)
						if it.frustum == 2 || !outside(planes, qlo, qhi) do faces[q] = facing_eye(qlo, qhi)
					}
				}
				g.quads_drawn += emit_far_cmds(&idx_cmds, c, faces)
			}
		}
		terrain_range = Cmd_Range{terrain_first, u32(len(idx_cmds)) - terrain_first}

		if cut {
			cap_level := i32(v.level)
			for c in w.l0_list {
				if len(c.blocks) == 0 || cap_level - 1 - c.y_base >= c.h do continue
				x, z := f32(f64(c.key.x*CHUNK) - ex), f32(f64(c.key.z*CHUNK) - ez)
				lo, hi := [3]f32{x, cut_x - 1, z}, [3]f32{x + CHUNK, cut_x, z + CHUNK}
				lo.y -= (max(lo.x*lo.x, hi.x*hi.x) + max(lo.z*lo.z, hi.z*hi.z))*inv_2earth
				if outside(planes, lo, hi) do continue
				scene_cap_tag[c.l0_idx] = i32(len(scene_cap_list))
				append(&scene_cap_list, c)
			}
			for si in 0..<2 {
				for c in shadow_cap_chunks[si] {
					if scene_cap_tag[c.l0_idx] >= 0 || shadow_cap_tag[c.l0_idx] >= 0 do continue
					shadow_cap_tag[c.l0_idx] = i32(len(shadow_only_list))
					append(&shadow_only_list, c)
				}
			}
			if len(scene_cap_list) > 0 || len(shadow_only_list) > 0 {
				stale_caps := make([dynamic]^Chunk, 0, len(scene_cap_list), context.temp_allocator)
				for c in scene_cap_list {
					if c.cap_level != cap_level || c.cap_bare != v.bare || c.cap_built != c.cap_ver {
						append(&stale_caps, c)
					}
				}
				if len(stale_caps) > 0 {
					caps_build_stale(stale_caps[:], cap_level, v.bare)
					g.cap_ver += 1
				}
				// Build shadow-only caps directly into a single temp slice (1 quad on bedrock, bitmask on volume).
				sh_quads := make([dynamic]Quad, 0, len(shadow_only_list)*4, context.temp_allocator)
				sh_first := make([]u32, len(shadow_only_list), context.temp_allocator)
				sh_count := make([]u32, len(shadow_only_list), context.temp_allocator)
				for c, si in shadow_only_list {
					sh_first[si] = u32(len(sh_quads))
					cap_build_shadow_only(c, cap_level, v.bare, &sh_quads)
					sh_count[si] = u32(len(sh_quads)) - sh_first[si]
				}

				n_scene := len(scene_cap_list)
				scene_page := make([]u32, n_scene, context.temp_allocator)
				sh_page := make([]u32, len(shadow_only_list), context.temp_allocator)
				total_pages := u32(0)
				cap_hash := u64(0xcbf29ce484222325)
				mix_h :: #force_inline proc(h, v: u64) -> u64 { return (h ~ v) * 0x100000001b3 }
				for c, ci in scene_cap_list {
					scene_page[ci] = total_pages
					n := u32(len(c.cap_quads))
					if n > 0 {
						total_pages += (n + QUAD_PAGE - 1) / QUAD_PAGE
						cap_hash = mix_h(cap_hash, u64(uintptr(c)))
						cap_hash = mix_h(cap_hash, u64(c.cap_ver) | (u64(n) << 32))
					}
				}
				for c, si in shadow_only_list {
					sh_page[si] = total_pages
					n := sh_count[si]
					if n > 0 {
						total_pages += (n + QUAD_PAGE - 1) / QUAD_PAGE
						cap_hash = mix_h(cap_hash, u64(uintptr(c)) ~ 0x9e3779b97f4a7c15)
						cap_hash = mix_h(cap_hash, u64(c.cap_ver) | (u64(n) << 32))
					}
				}
				if total_pages > 0 {
					same_caps := g.cap_cache_lvl == cap_level && g.cap_cache_bare == v.bare && g.cap_cache_hash == cap_hash && len(stale_caps) == 0 && int(total_pages) <= g.cap_cap
					if !same_caps {
						if int(total_pages) > g.cap_cap {
							append(&g.old_dyn[g.dyn_slot], g.cap_buf, g.cap_origins)
							for g.cap_cap < int(total_pages) do g.cap_cap *= 2
							g.cap_buf = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX, .GRAPHICS_STORAGE_READ}, size = u32(g.cap_cap)*QUAD_PAGE*size_of(Quad)})
							g.cap_origins = sdl.CreateGPUBuffer(g.dev, {usage = {.GRAPHICS_STORAGE_READ}, size = u32(g.cap_cap)*size_of([4]i32)})
						}
						quad_bytes := total_pages*QUAD_PAGE*size_of(Quad)
						q_stage, q_off := upload_stage(&g.uploads, nil, quad_bytes)
						q_dst := (cast([^]Quad)g.uploads.mapped[q_off:])[:total_pages*QUAD_PAGE]
						for c, ci in scene_cap_list {
							if len(c.cap_quads) > 0 do copy(q_dst[scene_page[ci]*QUAD_PAGE:], c.cap_quads[:])
						}
						for _, si in shadow_only_list {
							if n := sh_count[si]; n > 0 do copy(q_dst[sh_page[si]*QUAD_PAGE:], sh_quads[sh_first[si]:][:n])
						}
						org_bytes := total_pages*size_of([4]i32)
						o_stage, o_off := upload_stage(&g.uploads, nil, org_bytes)
						o_dst := (cast([^][4]i32)g.uploads.mapped[o_off:])[:total_pages]
						for c, ci in scene_cap_list {
							n := u32(len(c.cap_quads))
							if n == 0 do continue
							p0 := scene_page[ci]
							pages := (n + QUAD_PAGE - 1) / QUAD_PAGE
							org := [4]i32{c.key.x*CHUNK, c.y_base, c.key.z*CHUNK, 1}
							for p in p0..<p0 + pages do o_dst[p] = org
						}
						for c, si in shadow_only_list {
							n := sh_count[si]
							if n == 0 do continue
							p0 := sh_page[si]
							pages := (n + QUAD_PAGE - 1) / QUAD_PAGE
							org := [4]i32{c.key.x*CHUNK, c.y_base, c.key.z*CHUNK, 1}
							for p in p0..<p0 + pages do o_dst[p] = org
						}
						append(&g.uploads.ops,
							Copy_Op{kind = .Upload_Buf_Cycle, stage = q_stage, src_off = q_off, dst_buf = g.cap_buf, dst_off = 0, size = quad_bytes},
							Copy_Op{kind = .Upload_Buf_Cycle, stage = o_stage, src_off = o_off, dst_buf = g.cap_origins, dst_off = 0, size = org_bytes},
						)
						g.cap_cache_lvl = cap_level
						g.cap_cache_bare = v.bare
						g.cap_cache_hash = cap_hash
					}
					for si in 0..<2 {
						if len(shadow_cap_chunks[si]) == 0 do continue
						cfirst := u32(len(idx_cmds))
						for c in shadow_cap_chunks[si] {
							if sci := scene_cap_tag[c.l0_idx]; sci >= 0 {
								if n := u32(len(c.cap_quads)); n > 0 {
									emit_indexed_run(&idx_cmds, scene_page[sci]*QUAD_PAGE, n)
									g.shadow_quads += int(n)
								}
							} else if shi := shadow_cap_tag[c.l0_idx]; shi >= 0 {
								if n := sh_count[shi]; n > 0 {
									emit_indexed_run(&idx_cmds, sh_page[shi]*QUAD_PAGE, n)
									g.shadow_quads += int(n)
								}
							}
						}
						shadow_cap_ranges[si] = {cfirst, u32(len(idx_cmds)) - cfirst}
					}
					cfirst := u32(len(idx_cmds))
					for c, ci in scene_cap_list {
						if n := u32(len(c.cap_quads)); n > 0 {
							emit_indexed_run(&idx_cmds, scene_page[ci]*QUAD_PAGE, n)
							g.quads_drawn += int(n)
						}
					}
					scene_cap_range = {cfirst, u32(len(idx_cmds)) - cfirst}
				}
			}
		}

		// Opaque-core leaf prepass: front-facing outer leaves (part 1) only, avoiding internal
		// within-crown slices and back-facing quads in the depth prepass (4x-8x less prepass work).
		leaf_pre_first := u32(len(idx_cmds))
		for li in lacy {
			_ = emit_part_cmds(&idx_cmds, li.c, 1, li.toward)
		}
		leaf_pre_range = Cmd_Range{leaf_pre_first, u32(len(idx_cmds)) - leaf_pre_first}

		// Outer + inner leaves are stored contiguously (parts 1 and 2): 1 indirect command per lacy chunk.
		leaf_first := u32(len(idx_cmds))
		for li in lacy {
			emit_indexed_run(&idx_cmds, li.c.leaf_first, li.c.leaf_count)
			g.quads_drawn += int(li.c.leaf_count)
		}
		leaf_range = Cmd_Range{leaf_first, u32(len(idx_cmds)) - leaf_first}

		plant_first := u32(len(idx_cmds))
		PLANT_FAR_SQ := f32(256*256 if v.above else 190*190)
		MAX_INDEXED_PLANTS :: MAX_INDEXED_QUADS/2
		for &it in seen_l0 {
			c := w.ready_list[it.idx]
			if c.plant_count == 0 do continue
			if cut && f64(c.plant_y_lo) > v.level + 0.01 do continue
			nx := clamp(focus.x, it.lo.x, it.hi.x) - focus.x
			nz := clamp(focus.z, it.lo.z, it.hi.z) - focus.z
			if nx*nx + nz*nz > PLANT_FAR_SQ do continue
			pos, rem := c.plant_span.start*QUAD_PAGE, c.plant_count
			for rem > 0 {
				n := min(rem, MAX_INDEXED_PLANTS)
				append(&idx_cmds, sdl.GPUIndexedIndirectDrawCommand{
					num_indices = n*12, num_instances = 1, first_index = 0, vertex_offset = i32(pos*8), first_instance = 0,
				})
				pos += n
				rem -= n
			}
			g.plants_drawn += int(c.plant_count)
		}
		plant_range = Cmd_Range{plant_first, u32(len(idx_cmds)) - plant_first}

		// Visible islands for river ribbons and falls.
		clear(&g.cmd_cache.vis_islands)
		for &isl, ii in formed {
			if isl.ribbon == nil && isl.falls_count == 0 do continue
			half := isl.region.size*0.5
			ox, oz := f64(isl.region.origin.x), f64(isl.region.origin.y)
			lo := [3]f32{f32(ox - half - ex), f32(-100 - ey), f32(oz - half - ez)}
			hi := [3]f32{f32(ox + half - ex), f32(2200 - ey), f32(oz + half - ez)}
			lo.y -= (max(lo.x*lo.x, hi.x*hi.x) + max(lo.z*lo.z, hi.z*hi.z))*inv_2earth
			if !outside(planes, lo, hi) {
				append(&vis_islands, &isl)
				append(&g.cmd_cache.vis_islands, ii)
			}
		}

		// Keep visibility across frames. Wetness and water level may change even on a cache hit.
		clear(&g.cmd_cache.visible_l0)
		min_vis_y := max(i32)
		for &it in vis {
			e := w.cull_list[it.idx]
			if e.y_lo < min_vis_y do min_vis_y = e.y_lo
		}
		for &it in seen_l0 do append(&g.cmd_cache.visible_l0, w.ready_list[it.idx])

		// Conservative ocean visibility test: when looking steeply down in overhead view strictly
		// over loaded inland chunks above sea level, intersect viewport corners against the lowest
		// visible terrain plane (min_vis_y) rather than sea level underground!
		sea_visible = true
		cut_above_sea := !cut || f32(v.level) > SEA_SURFACE + 4.0
		if v.above && cut_above_sea && len(seen_l0) > 0 && min_vis_y > 4 {
			plane_y := min(f64(min_vis_y), v.level) if cut else f64(min_vis_y)
			if v.eye.y > plane_y {
				all_inland := true
				corners := [4][2]f32{{-1, -1}, {1, -1}, {-1, 1}, {1, 1}}
				for cr in corners {
					rd := fwd + right*(tan_x*cr.x) + up*(tan_y*cr.y)
					if rd.y >= -0.05 {
						all_inland = false
						break
					}
					t_g := (plane_y - v.eye.y) / f64(rd.y)
					px := i32(math.floor(v.eye.x + f64(rd.x)*t_g)) >> CHUNK_SHIFT
					pz := i32(math.floor(v.eye.z + f64(rd.z)*t_g)) >> CHUNK_SHIFT
					if ch := w.chunks[Key{0, px, pz}] or_else nil; ch == nil || !ch.ready || ch.y_lo <= 4 {
						all_inland = false
						break
					}
				}
				if all_inland do sea_visible = false
			}
		}
		g.cmd_cache.sea_visible = sea_visible

		// Conservative far-sea occlusion test: when all 4 viewport corner rays hit the sea/cut
		// plane strictly inside loaded, simulated Level-0 chunks (with a 1-chunk simulated border),
		// fs_sea is mathematically guaranteed to return 0 on 100% of pixels -> skip g.water!
		far_sea_visible = sea_visible
		if far_sea_visible && w.finest == 0 && v.above {
			sea_plane := min(f64(SEA_SURFACE), v.level) if cut else f64(SEA_SURFACE)
			if v.eye.y > sea_plane + 0.5 {
				cx0, cx1 := max(i32), min(i32)
				cz0, cz1 := max(i32), min(i32)
				all_down := true
				corners := [4][2]f32{{-1, -1}, {1, -1}, {-1, 1}, {1, 1}}
				for cr in corners {
					rd := fwd + right*(tan_x*cr.x) + up*(tan_y*cr.y)
					if rd.y >= -0.05 {
						all_down = false
						break
					}
					t_s := (sea_plane - v.eye.y) / f64(rd.y)
					px := i32(math.floor(v.eye.x + f64(rd.x)*t_s)) >> CHUNK_SHIFT
					pz := i32(math.floor(v.eye.z + f64(rd.z)*t_s)) >> CHUNK_SHIFT
					if px < cx0 do cx0 = px
					if px > cx1 do cx1 = px
					if pz < cz0 do cz0 = pz
					if pz > cz1 do cz1 = pz
				}
				if all_down && cx1 - cx0 <= 12 && cz1 - cz0 <= 12 {
					all_sim := true
					for cz in (cz0 - 1)..=(cz1 + 1) {
						for cx in (cx0 - 1)..=(cx1 + 1) {
							slot := water_slot(cx, cz)
							if ch := w.water.chunks[slot]; ch == nil || ch.key.x != cx || ch.key.z != cz || w.water.unbuilt[slot] {
								all_sim = false
								break
							}
						}
						if !all_sim do break
					}
					if all_sim do far_sea_visible = false
				}
			}
		}
		g.cmd_cache.far_sea_visible = far_sea_visible

		if len(idx_cmds) > 0 {
			if len(idx_cmds) > g.idx_ind_cap {
				append(&g.old_dyn[g.dyn_slot], g.idx_indirect)
				for g.idx_ind_cap < len(idx_cmds) do g.idx_ind_cap *= 2
				g.idx_indirect = sdl.CreateGPUBuffer(g.dev, {usage = {.INDIRECT}, size = u32(g.idx_ind_cap*size_of(sdl.GPUIndexedIndirectDrawCommand))})
			}
			upload_buf(&g.uploads, g.idx_indirect, 0, raw_data(idx_cmds), u32(len(idx_cmds)*size_of(sdl.GPUIndexedIndirectDrawCommand)), true)
		}

		g.cmd_cache.valid = true
		g.cmd_cache.key = cmd_key
		g.cmd_cache.terrain_range = terrain_range
		g.cmd_cache.scene_cap_range = scene_cap_range
		g.cmd_cache.leaf_pre_range = leaf_pre_range
		g.cmd_cache.leaf_range = leaf_range
		g.cmd_cache.plant_range = plant_range
		g.cmd_cache.quads_drawn = g.quads_drawn
		g.cmd_cache.plants_drawn = g.plants_drawn
	}

	// Pack batched water surface (wet 8x8 blocks + calm sea chunks) and height-culled water_cap
	// 8x8 blocks into a single RO SSBO uploaded inside the existing CopyPass (120+ draws -> 1-3 draws!).
	pool_draws := make([dynamic][4]f32, 0, 512, context.temp_allocator)
	for c in g.cmd_cache.visible_l0 {
		slot := water_slot(c.key.x, c.key.z)
		if !w.water.wet[slot] || c.calm do continue
		wb := w.water.wet_blocks[slot]
		if wb == 0 do continue
		ox := f32(c.key.x*CHUNK - eye_i.x) - eye_f.x
		oz := f32(c.key.z*CHUNK - eye_i.z) - eye_f.z
		ey_neg := f32(-v.eye.y)
		for b := u32(0); wb != 0; b += 1 {
			if (wb & 1) != 0 {
				bx := b & 3
				bz := b >> 2
				append(&pool_draws, [4]f32{ox + f32(bx*8), ey_neg, oz + f32(bz*8), 1})
			}
			wb >>= 1
		}
	}
	pool_block_count := u32(len(pool_draws))
	pool_calm_base := u32(len(pool_draws))
	for c in g.cmd_cache.visible_l0 {
		slot := water_slot(c.key.x, c.key.z)
		if !w.water.wet[slot] || !c.calm do continue
		ox := f32(c.key.x*CHUNK - eye_i.x) - eye_f.x
		oz := f32(c.key.z*CHUNK - eye_i.z) - eye_f.z
		append(&pool_draws, [4]f32{ox, f32(-v.eye.y), oz, 4})
	}
	pool_calm_count := u32(len(pool_draws)) - pool_calm_base
	wcap_base := u32(len(pool_draws))
	if cut {
		for c in g.cmd_cache.visible_l0 {
			slot := water_slot(c.key.x, c.key.z)
			has_sub := g.slot_has_sub[slot]
			surf_hit := w.water.wet[slot] && cur_cut_f > w.water.min_floor[slot] + 0.005 && cur_cut_f <= w.water.max_top[slot] + 0.005
			if !surf_hit && !has_sub do continue
			wb := u16(0xFFFF) if has_sub else w.water.wet_blocks[slot]
			if wb == 0 do continue
			ox := f32(c.key.x*CHUNK - eye_i.x) - eye_f.x
			oz := f32(c.key.z*CHUNK - eye_i.z) - eye_f.z
			ey_neg := f32(-v.eye.y)
			for b := u32(0); wb != 0; b += 1 {
				if (wb & 1) != 0 {
					bx := b & 3
					bz := b >> 2
					append(&pool_draws, [4]f32{ox + f32(bx*8), ey_neg, oz + f32(bz*8), 1})
				}
				wb >>= 1
			}
		}
	}
	wcap_block_count := u32(len(pool_draws)) - wcap_base
	if len(pool_draws) > 0 {
		if len(pool_draws) > g.pool_draws_room {
			append(&g.old_dyn[g.dyn_slot], g.pool_draws_buf)
			for g.pool_draws_room < len(pool_draws) do g.pool_draws_room *= 2
			g.pool_draws_buf = sdl.CreateGPUBuffer(g.dev, {usage = {.GRAPHICS_STORAGE_READ}, size = u32(g.pool_draws_room*size_of([4]f32))})
		}
		upload_buf(&g.uploads, g.pool_draws_buf, 0, raw_data(pool_draws), u32(len(pool_draws)*size_of([4]f32)), true)
	}

	// Both staging buffers are ready. Submit the world and water uploads together.
	if cursor > 0 || len(g.uploads.ops) > 0 || g.uploads.mapped != nil {
		copy_pass := sdl.BeginGPUCopyPass(cmd)
		upload_encode(&g.uploads, g.dev, copy_pass)
		if upload_sheets {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_sheets}, {g.sheets_buf, 0, u32(len(sheets_src)*size_of(Water_Quad))}, true)
			g.uploaded_sheets_ver = sheets_ver
		}
		if upload_subq {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_subq}, {g.sub_quads_buf, 0, u32(len(subq_src)*size_of(Water_Quad))}, true)
			g.uploaded_subq_ver = subq_ver
		}
		if len(live_falls) > 0 {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_live_falls}, {g.falls_live_buf, 0, u32(len(live_falls)*size_of(Water_Quad))}, true)
		}
		if len(gpu_impulses) > 0 {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_imp}, {g.impulses_buf, 0, u32(len(gpu_impulses)*size_of(Gpu_Impulse))}, true)
		}
		if len(emitters) > 0 {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_emit}, {g.emitters_buf, 0, u32(len(emitters)*size_of(Gpu_Spray_Emitter))}, true)
		}
		if w.water.mask_stale {
			sdl.UploadToGPUTexture(copy_pass,
				{transfer_buffer = g.stage_buf, offset = off_mask, pixels_per_row = WATER_SPAN, rows_per_layer = WATER_SPAN},
				{texture = w.water.mask, w = WATER_SPAN, h = WATER_SPAN, d = 1}, false)
			w.water.mask_stale = false
		}
		for u, i in tile_uploads {
			if u.floor_dirty {
				sdl.UploadToGPUTexture(copy_pass,
					{transfer_buffer = g.stage_buf, offset = tile_offs[i].fl, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
					{texture = g.water_floor, x = u.tx, y = u.tz, w = CHUNK, h = CHUNK, d = 1}, false)
			}
			if u.dyn_dirty {
				sdl.UploadToGPUTexture(copy_pass,
					{transfer_buffer = g.stage_buf, offset = tile_offs[i].dyn, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
					{texture = g.water_dyn, x = u.tx, y = u.tz, w = CHUNK, h = CHUNK, d = 1}, false)
			}
			if u.wet_mask_changed || u.floor_dirty {
				sdl.UploadToGPUTexture(copy_pass,
					{transfer_buffer = g.stage_buf, offset = tile_offs[i].flg, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
					{texture = g.water_flags, x = u.tx, y = u.tz, w = CHUNK, h = CHUNK, d = 1}, false)
			}
		}
		for cl in clear_slots {
			sdl.UploadToGPUTexture(copy_pass,
				{transfer_buffer = g.stage_buf, offset = off_clr_fl, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
				{texture = g.water_floor, x = cl.tx, y = cl.tz, w = CHUNK, h = CHUNK, d = 1}, false)
			sdl.UploadToGPUTexture(copy_pass,
				{transfer_buffer = g.stage_buf, offset = off_clr_dyn, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
				{texture = g.water_dyn, x = cl.tx, y = cl.tz, w = CHUNK, h = CHUNK, d = 1}, false)
			sdl.UploadToGPUTexture(copy_pass,
				{transfer_buffer = g.stage_buf, offset = off_clr_flg, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
				{texture = g.water_flags, x = cl.tx, y = cl.tz, w = CHUNK, h = CHUNK, d = 1}, false)
		}
		for u, i in sub_uploads {
			sdl.UploadToGPUTexture(copy_pass,
				{transfer_buffer = g.stage_buf, offset = sub_offs[i].fl, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
				{texture = g.water_sub_floor, x = u.tx, y = u.tz, w = CHUNK, h = CHUNK, d = 1}, false)
			sdl.UploadToGPUTexture(copy_pass,
				{transfer_buffer = g.stage_buf, offset = sub_offs[i].dp, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
				{texture = g.water_sub_depth, x = u.tx, y = u.tz, w = CHUNK, h = CHUNK, d = 1}, false)
		}
		for cl in clear_subs {
			sdl.UploadToGPUTexture(copy_pass,
				{transfer_buffer = g.stage_buf, offset = off_clr_fl, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
				{texture = g.water_sub_floor, x = cl.tx, y = cl.tz, w = CHUNK, h = CHUNK, d = 1}, false)
			sdl.UploadToGPUTexture(copy_pass,
				{transfer_buffer = g.stage_buf, offset = off_clr_subd, pixels_per_row = CHUNK, rows_per_layer = CHUNK},
				{texture = g.water_sub_depth, x = cl.tx, y = cl.tz, w = CHUNK, h = CHUNK, d = 1}, false)
		}
		sdl.EndGPUCopyPass(copy_pass)
	}
	water_ack_gpu_uploads(&w.water)

	// Skip high-frequency ocean FFT cascades whenever camera altitude guarantees both
	// displacement weight == 0 AND pixel-footprint anti-aliasing keep == 0 across the entire screen!
	fft_cascades := u32(3)
	min_sea_dist := f32(v.eye.y - f64(SEA_SURFACE))
	min_sea_px := min_sea_dist * (2.0 * tan_y / f32(max(sh, 1)))
	if min_sea_dist > 225.0 && min_sea_px > 0.095 {
		fft_cascades = 2
		if min_sea_dist > 960.0 && min_sea_px > 0.49 {
			fft_cascades = 1
		}
	}

	run_water_compute(g, cmd, v, phases, swell_dir, cover, len(gpu_impulses), len(emitters), has_wet_in_win, sea_visible, has_noncalm_in_win, fft_cascades)

	for i in 0..<2 {
		if redraw[i] {
			g.shadow_has_water_casters[i] = shadow_ranges[i].count > 0 || shadow_cap_ranges[i].count > 0
		}
	}
	f.gerstner0.x = 1.0 if (g.shadow_has_water_casters[0] || g.shadow_has_water_casters[1]) else 0.0
	f.gerstner0.y = 1.0 if (w.finest == 0 && water_backlog(&w.water) == 0) else 0.0
	f.cam_world.w = 1.0 if g.ripple_live else 0.0
	f.water_win = {
		f32(v.eye.x - f64(g.ripple_origin.x)) if g.ripple_active else f32(-1e6),
		f32(v.eye.z - f64(g.ripple_origin.y)) if g.ripple_active else f32(-1e6),
		swell_dir.x, swell_dir.y,
	}

	// Sun shadows.
	use_cut := cut || v.bare
	idx_bind := sdl.GPUBufferBinding{buffer = g.quad_indices}
	t_sbufs := [2]^sdl.GPUBuffer{g.terrain_arena.buf, g.terrain_arena.origins}
	c_sbufs := [2]^sdl.GPUBuffer{g.cap_buf, g.cap_origins}
	if redraw != {} {
		spipe := g.shadow_pipe if use_cut else g.shadow_nocut
		for i in 0..<4 {
			if !redraw[i] do continue
			target := sdl.GPUDepthStencilTargetInfo {
				texture = g.shadow, layer = u8(i), clear_depth = 1, load_op = .CLEAR, store_op = .STORE,
				stencil_load_op = .DONT_CARE, stencil_store_op = .DONT_CARE,
			}
			pass := sdl.BeginGPURenderPass(cmd, nil, 0, &target)
			sdl.BindGPUGraphicsPipeline(pass, spipe)
			sdl.BindGPUIndexBuffer(pass, idx_bind, ._32BIT)
			shadow := Shadow_U{shadow_vp[i], f.cut, eye_i, eye_f}
			sdl.PushGPUVertexUniformData(cmd, 0, &shadow, size_of(shadow))
			if r := shadow_ranges[i]; r.count > 0 {
				sdl.BindGPUVertexStorageBuffers(pass, 0, &t_sbufs[0], 2)
				sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, r.first*size_of(sdl.GPUIndexedIndirectDrawCommand), r.count)
			}
			if r := shadow_cap_ranges[i]; r.count > 0 {
				sdl.BindGPUVertexStorageBuffers(pass, 0, &c_sbufs[0], 2)
				sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, r.first*size_of(sdl.GPUIndexedIndirectDrawCommand), r.count)
			}
			sdl.EndGPURenderPass(pass)
		}
	}

	// Pre-bake 2D cloud_top(fine=0) and half-size cloud layer only when clouds can exist.
	lifted := sdl.GPUTextureSamplerBinding{lifted_tex, g.linear}
	seen := sdl.GPUTextureSamplerBinding{g.clouds, g.linear}
	cmap := sdl.GPUTextureSamplerBinding{g.cloud_map, g.linear}
	if has_clouds {
		need_cmap := !g.cmap_valid || shot != "" || lifted_tex != g.cmap_lifted || g.cmap_weather != {cover, base} ||
		             abs(v.eye.x - g.cmap_eye.x) > 2048 || abs(v.eye.z - g.cmap_eye.y) > 2048 || abs(drift - g.cmap_drift) > 4.0
		if need_cmap {
			g.cmap_eye = {v.eye.x, v.eye.z}
			g.cmap_drift = drift
			g.cmap_weather = {cover, base}
			g.cmap_lifted = lifted_tex
			g.cmap_valid = true
			f.cloud_map = {0, 0, 0.5 / CLOUD_MAP_R, refl_max_h}
			sdl.PushGPUFragmentUniformData(cmd, 0, &f, size_of(f))
			to_cmap := sdl.GPUColorTargetInfo{texture = g.cloud_map, load_op = .DONT_CARE, store_op = .STORE}
			pass := sdl.BeginGPURenderPass(cmd, &to_cmap, 1, nil)
			sdl.BindGPUGraphicsPipeline(pass, g.cloud_map_pipe)
			sdl.BindGPUFragmentSamplers(pass, 0, &lifted, 1)
			sdl.DrawGPUPrimitives(pass, 3, 1, 0, 0)
			sdl.EndGPURenderPass(pass)
		} else {
			f.cloud_map = {f32(v.eye.x - g.cmap_eye.x), f32(v.eye.z - g.cmap_eye.y), 0.5 / CLOUD_MAP_R, refl_max_h}
		}

		ckey := Cloud_Cache_Key{
			cam_y = f.cam.y, cam_r = f.cam_r, cam_u = f.cam_u, cam_f = f.cam_f,
			cloud = f.cloud, weather = f.weather,
			sky_zenith = f.sky_zenith, sky_horizon = f.sky_horizon, sky_misc = f.sky_misc,
			sun = f.sun.xyz, sunlight = f.sunlight.xyz, skylight = f.skylight.xyz,
			w = g.w, h = g.h, lifted = lifted_tex,
		}
		if !g.cloud_valid || g.cloud_key != ckey {
			sdl.PushGPUFragmentUniformData(cmd, 0, &f, size_of(f))
			to_clouds := sdl.GPUColorTargetInfo{texture = g.clouds, load_op = .DONT_CARE, store_op = .STORE}
			pass := sdl.BeginGPURenderPass(cmd, &to_clouds, 1, nil)
			sdl.BindGPUGraphicsPipeline(pass, g.cloud_pipe)
			sdl.BindGPUFragmentSamplers(pass, 0, &lifted, 1)
			sdl.DrawGPUPrimitives(pass, 3, 1, 0, 0)
			sdl.EndGPURenderPass(pass)
			g.cloud_key = ckey
			g.cloud_valid = true
		}
	}

	color := sdl.GPUColorTargetInfo {
		texture = g.color, load_op = .DONT_CARE, store_op = .RESOLVE, resolve_texture = g.scene,
	}
	depth := sdl.GPUDepthStencilTargetInfo {
		texture = g.depth, clear_depth = 0, load_op = .CLEAR, store_op = .DONT_CARE,
		stencil_load_op = .DONT_CARE, stencil_store_op = .DONT_CARE,
	}
	pass := sdl.BeginGPURenderPass(cmd, &color, 1, &depth)
	sdl.PushGPUVertexUniformData(cmd, 0, &f, size_of(f))
	sdl.PushGPUFragmentUniformData(cmd, 0, &f, size_of(f))

	cur_ripple := g.ripple[g.ripple_idx]
	cur_sec    := g.secondary[g.sec_idx]

	terrain_bindings := [13]sdl.GPUTextureSamplerBinding{
		{g.shadow, g.shadow_sampler},
		{g.blocks, g.block_sampler},
		lifted,
		seen,
		{g.water_floor, g.nearest},
		{g.water_dyn, g.nearest},
		{g.water_flags, g.nearest},
		{g.water_sub_floor, g.nearest},
		{g.water_sub_depth, g.nearest},
		{g.caustic_tex, g.repeat_linear},
		{g.porosity_lut, g.nearest},
		{cur_sec, g.clamp_nomip},
		cmap,
	}
	idx_bound := false
	if terrain_range.count > 0 || scene_cap_range.count > 0 || leaf_pre_range.count > 0 || leaf_range.count > 0 {
		sdl.BindGPUIndexBuffer(pass, idx_bind, ._32BIT)
		idx_bound = true
		// Opaque-core leaf prepass: writes depth for front-facing outer leaf opaque cores (cut >= 0.99),
		// rejecting hidden back/inner leaf layers and terrain hidden under near tree crowns.
		if leaf_pre_range.count > 0 {
			sdl.BindGPUGraphicsPipeline(pass, g.leaf_pre if use_cut else g.leaf_pre_nocut)
			block_binding := sdl.GPUTextureSamplerBinding{g.blocks, g.block_sampler}
			sdl.BindGPUFragmentSamplers(pass, 0, &block_binding, 1)
			sdl.BindGPUVertexStorageBuffers(pass, 0, &t_sbufs[0], 2)
			sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, leaf_pre_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), leaf_pre_range.count)
		}

		// Opaque terrain drawn front-to-back in 32 distance bins for hardware Early-Z in a single pass.
		if terrain_range.count > 0 || scene_cap_range.count > 0 {
			sdl.BindGPUGraphicsPipeline(pass, g.terrain if use_cut else g.terrain_nocut)
			sdl.BindGPUFragmentSamplers(pass, 0, &terrain_bindings[0], 13)
			if terrain_range.count > 0 {
				sdl.BindGPUVertexStorageBuffers(pass, 0, &t_sbufs[0], 2)
				sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, terrain_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), terrain_range.count)
			}
			if scene_cap_range.count > 0 {
				sdl.BindGPUVertexStorageBuffers(pass, 0, &c_sbufs[0], 2)
				sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, scene_cap_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), scene_cap_range.count)
			}
		}
	}

	// The leaves of the nearest chunks, seen through and from both sides.
	if leaf_range.count > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.leaf if use_cut else g.leaf_nocut)
		leaf_bindings := [5]sdl.GPUTextureSamplerBinding{{g.shadow, g.shadow_sampler}, {g.blocks, g.block_sampler}, lifted, seen, cmap}
		sdl.BindGPUFragmentSamplers(pass, 0, &leaf_bindings[0], 5)
		if !idx_bound { sdl.BindGPUIndexBuffer(pass, idx_bind, ._32BIT); idx_bound = true }
		sdl.BindGPUVertexStorageBuffers(pass, 0, &t_sbufs[0], 2)
		sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, leaf_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), leaf_range.count)
	}

	// The ground plants in the nearest chunks, two crossed quads (8 verts, 12 indices, 0 degens).
	if plant_range.count > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.plant if cut else g.plant_nocut)
		plant_bindings := [5]sdl.GPUTextureSamplerBinding{{g.shadow, g.shadow_sampler}, {g.plant_pics, g.plant_sampler}, lifted, seen, cmap}
		sdl.BindGPUFragmentSamplers(pass, 0, &plant_bindings[0], 5)
		if !idx_bound { sdl.BindGPUIndexBuffer(pass, idx_bind, ._32BIT); idx_bound = true }
		p_sbufs := [2]^sdl.GPUBuffer{g.plant_arena.buf, g.plant_arena.origins}
		sdl.BindGPUVertexStorageBuffers(pass, 0, &p_sbufs[0], 2)
		sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, plant_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), plant_range.count)
	}

	// Creatures & floating debris boxes
	if g.boxes_drawn > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.box)
		box_bindings := [8]sdl.GPUTextureSamplerBinding{
			{g.shadow, g.shadow_sampler}, lifted, seen,
			{g.water_floor, g.nearest}, {g.water_dyn, g.nearest}, {g.water_flags, g.nearest},
			{g.caustic_tex, g.repeat_linear}, cmap,
		}
		sdl.BindGPUFragmentSamplers(pass, 0, &box_bindings[0], 8)
		binding := sdl.GPUBufferBinding{buffer = g.boxes}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, 14, u32(g.boxes_drawn), 0, 0)
	}

	sdl.BindGPUGraphicsPipeline(pass, g.sky)
	sdl.BindGPUFragmentSamplers(pass, 0, &seen, 1)
	sdl.DrawGPUPrimitives(pass, 3, 1, 0, 0)

	// ---- Split Water Pipelines (strict draw order: pool -> river -> sea -> water_cap -> falls -> mist) ----

	// 1. g.pool: Batched Zero-VB GPU-instanced simulated water quads (depth_write = true, 0 discard!)
	if pool_block_count > 0 || pool_calm_count > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.pool)
		pool_vs_bindings := [5]sdl.GPUTextureSamplerBinding{
			{g.water_floor, g.nearest},
			{g.water_dyn, g.nearest},
			{g.water_flags, g.nearest},
			{g.fft_disp, g.repeat_nomip},
			lifted,
		}
		pool_fs_bindings := [11]sdl.GPUTextureSamplerBinding{
			lifted, seen, {g.shadow, g.shadow_sampler},
			{g.wave_atlas, g.repeat_linear}, {g.foam_atlas, g.repeat_linear},
			{g.water_floor, g.nearest},
			{g.fft_disp, g.repeat_nomip}, {g.fft_grad, g.repeat_nomip},
			{cur_ripple, g.clamp_nomip}, {cur_sec, g.clamp_nomip}, cmap,
		}
		sdl.BindGPUVertexSamplers(pass, 0, &pool_vs_bindings[0], 5)
		sdl.BindGPUVertexStorageBuffers(pass, 0, &g.pool_draws_buf, 1)
		sdl.BindGPUFragmentSamplers(pass, 0, &pool_fs_bindings[0], 11)
		if pool_block_count > 0 {
			param := [4]f32{0, 0, 0, 0}
			sdl.PushGPUVertexUniformData(cmd, 1, &param, size_of(param))
			sdl.DrawGPUPrimitives(pass, 4, pool_block_count*64, 0, 0)
			g.water_drawn += int(pool_block_count*64)
		}
		if pool_calm_count > 0 {
			param := [4]f32{f32(pool_calm_base), 1, 0, 0}
			sdl.PushGPUVertexUniformData(cmd, 1, &param, size_of(param))
			sdl.DrawGPUPrimitives(pass, 4, pool_calm_count*(6*6 + 4*CHUNK), 0, 0)
			g.water_drawn += int(pool_calm_count*(6*6 + 4*CHUNK))
		}
	}

	// 2. The far river and lake ribbons give way to the simulation one chunk at a time.
	river_fs_bindings := [8]sdl.GPUTextureSamplerBinding{
		lifted, seen, {g.shadow, g.shadow_sampler},
		{g.wave_atlas, g.repeat_linear}, {g.foam_atlas, g.repeat_linear},
		{g.water_floor, g.nearest}, {w.water.mask, g.nearest}, cmap,
	}
	river_bound := false
	for island in vis_islands do if island.ribbon != nil {
		if !river_bound {
			sdl.BindGPUGraphicsPipeline(pass, g.river)
			sdl.BindGPUFragmentSamplers(pass, 0, &river_fs_bindings[0], 8)
			river_bound = true
		}
		from_eye := [4]f32{f32(f64(island.region.origin.x) - v.eye.x), f32(-v.eye.y), f32(f64(island.region.origin.y) - v.eye.z), 0}
		sdl.PushGPUVertexUniformData(cmd, 1, &from_eye, size_of(from_eye))
		binding := sdl.GPUBufferBinding{buffer = island.ribbon}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, island.ribbon_count, 1, 0, 0)
	}
	for &slot in tile_pool.slots {
		if sync.atomic_load_explicit(&slot.state, .Acquire) != .Ready || !slot.gpu_ready do continue
		tf := &slot.formed
		if tf.ribbon == nil && tf.falls == nil do continue
		dx := f64(tf.region.origin.x) - v.eye.x
		dz := f64(tf.region.origin.y) - v.eye.z
		if max(abs(dx - f64(focus.x)), abs(dz - f64(focus.z))) > TILE_CORE/2 + (RADIUS + 2)*DETAIL_CHUNK do continue
		from_eye := [4]f32{f32(dx), f32(-v.eye.y), f32(dz), -1}
		if tf.ribbon == nil do continue
		if !river_bound {
			sdl.BindGPUGraphicsPipeline(pass, g.river)
			sdl.BindGPUFragmentSamplers(pass, 0, &river_fs_bindings[0], 8)
			river_bound = true
		}
		sdl.PushGPUVertexUniformData(cmd, 1, &from_eye, size_of(from_eye))
		binding := sdl.GPUBufferBinding{buffer = tf.ribbon}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, tf.ribbon_count, 1, 0, 0)
	}
	if g.continent_ribbon != nil {
		if !river_bound {
			sdl.BindGPUGraphicsPipeline(pass, g.river)
			sdl.BindGPUFragmentSamplers(pass, 0, &river_fs_bindings[0], 8)
			river_bound = true
		}
		centre := continent_centre_world()
		from_eye := [4]f32{f32(centre.x - v.eye.x), f32(-v.eye.y), f32(centre.y - v.eye.z), 1}
		sdl.PushGPUVertexUniformData(cmd, 1, &from_eye, size_of(from_eye))
		binding := sdl.GPUBufferBinding{buffer = g.continent_ribbon}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, g.continent_ribbon_count, 1, 0, 0)
	}

	// 3. g.water: Far ocean (depth_write = false, high nearshore ring density, 0 discard!)
	if far_sea_visible {
		sdl.BindGPUGraphicsPipeline(pass, g.water)
		sea_vs_bindings := [2]sdl.GPUTextureSamplerBinding{{g.fft_disp, g.repeat_nomip}, lifted}
		sea_fs_bindings := [10]sdl.GPUTextureSamplerBinding{
			lifted, seen, {g.shadow, g.shadow_sampler},
			{g.wave_atlas, g.repeat_linear}, {g.foam_atlas, g.repeat_linear},
			{g.water_floor, g.nearest},
			{g.fft_disp, g.repeat_nomip}, {g.fft_grad, g.repeat_nomip},
			{w.water.mask, g.nearest}, cmap,
		}
		sdl.BindGPUVertexSamplers(pass, 0, &sea_vs_bindings[0], 2)
		sdl.BindGPUFragmentSamplers(pass, 0, &sea_fs_bindings[0], 10)
		sdl.DrawGPUPrimitives(pass, 4, SEA_GRID*SEA_GRID, 0, 0)
	}

	// 4. g.water_cap: Batched & height-culled ADR 0007 cut-plane water cross-section caps (depth_write = false)
	if wcap_block_count > 0 {
		wcap_vs_bindings := [5]sdl.GPUTextureSamplerBinding{
			{g.water_floor, g.nearest},
			{g.water_dyn, g.nearest},
			{g.water_flags, g.nearest},
			{g.water_sub_floor, g.nearest},
			{g.water_sub_depth, g.nearest},
		}
		wcap_fs_bindings := [2]sdl.GPUTextureSamplerBinding{lifted, seen}
		sdl.BindGPUGraphicsPipeline(pass, g.water_cap)
		sdl.BindGPUVertexSamplers(pass, 0, &wcap_vs_bindings[0], 5)
		sdl.BindGPUVertexStorageBuffers(pass, 0, &g.pool_draws_buf, 1)
		sdl.BindGPUFragmentSamplers(pass, 0, &wcap_fs_bindings[0], 2)
		param := [4]f32{f32(wcap_base), 0, 0, 0}
		sdl.PushGPUVertexUniformData(cmd, 1, &param, size_of(param))
		sdl.DrawGPUPrimitives(pass, 4, wcap_block_count*64, 0, 0)
		g.water_drawn += int(wcap_block_count*64)
	}

	// 5. g.falls: Curved 3D waterfalls, impact foam, step sheets, parabolic drops & underground sub-quads (depth_write = false!)
	falls_fs_bindings := [7]sdl.GPUTextureSamplerBinding{
		lifted, seen, {g.shadow, g.shadow_sampler},
		{g.wave_atlas, g.repeat_linear}, {g.foam_atlas, g.repeat_linear},
		{g.water_floor, g.nearest}, cmap,
	}
	falls_bound := false
	bind_falls :: proc(g: ^Gpu, pass: ^sdl.GPURenderPass, bindings: ^[7]sdl.GPUTextureSamplerBinding, bound: ^bool) {
		if bound^ do return
		sdl.BindGPUGraphicsPipeline(pass, g.falls)
		sdl.BindGPUFragmentSamplers(pass, 0, &bindings[0], 7)
		bound^ = true
	}
	for island in vis_islands do if island.falls != nil {
		buf, cnt := island.falls, island.falls_count
		if island == g.falls_live_island {
			buf, cnt = g.falls_live_buf, g.falls_live_count
		}
		if buf == nil || cnt == 0 do continue
		bind_falls(g, pass, &falls_fs_bindings, &falls_bound)
		from_eye := [4]f32{f32(f64(island.region.origin.x) - v.eye.x), f32(-v.eye.y), f32(f64(island.region.origin.y) - v.eye.z), 0}
		sdl.PushGPUVertexUniformData(cmd, 1, &from_eye, size_of(from_eye))
		binding := sdl.GPUBufferBinding{buffer = buf}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, 4, cnt, 0, 0)
		g.water_drawn += int(cnt)
	}
	for &slot in tile_pool.slots {
		if sync.atomic_load_explicit(&slot.state, .Acquire) != .Ready || !slot.gpu_ready do continue
		tf := &slot.formed
		if tf.ribbon == nil && tf.falls == nil do continue
		dx := f64(tf.region.origin.x) - v.eye.x
		dz := f64(tf.region.origin.y) - v.eye.z
		if max(abs(dx - f64(focus.x)), abs(dz - f64(focus.z))) > TILE_CORE/2 + (RADIUS + 2)*DETAIL_CHUNK do continue
		from_eye := [4]f32{f32(dx), f32(-v.eye.y), f32(dz), -1}
		if tf.falls == nil do continue
		bind_falls(g, pass, &falls_fs_bindings, &falls_bound)
		sdl.PushGPUVertexUniformData(cmd, 1, &from_eye, size_of(from_eye))
		binding := sdl.GPUBufferBinding{buffer = tf.falls}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, 4, tf.falls_count, 0, 0)
		g.water_drawn += int(tf.falls_count)
	}
	if g.sheets_count > 0 && g.sheets_buf != nil {
		bind_falls(g, pass, &falls_fs_bindings, &falls_bound)
		origin := [4]f32{f32(f64(g.sheets_origin.x) - v.eye.x), f32(-v.eye.y), f32(f64(g.sheets_origin.y) - v.eye.z), 1}
		sdl.PushGPUVertexUniformData(cmd, 1, &origin, size_of(origin))
		binding := sdl.GPUBufferBinding{buffer = g.sheets_buf}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, 4, g.sheets_count, 0, 0)
		g.water_drawn += int(g.sheets_count)
	}
	if g.sub_quads_count > 0 && g.sub_quads_buf != nil {
		bind_falls(g, pass, &falls_fs_bindings, &falls_bound)
		origin := [4]f32{f32(f64(g.sub_quads_origin.x) - v.eye.x), f32(-v.eye.y), f32(f64(g.sub_quads_origin.y) - v.eye.z), 1}
		sdl.PushGPUVertexUniformData(cmd, 1, &origin, size_of(origin))
		binding := sdl.GPUBufferBinding{buffer = g.sub_quads_buf}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, 4, g.sub_quads_count, 0, 0)
		g.water_drawn += int(g.sub_quads_count)
	}

	// 6. g.mist: Capped GPU ballistic spray & rising plunge mist billboards (depth_write = false, strictly AFTER g.falls!)
	if g.mist_active > 0 && g.mist_inited {
		sdl.BindGPUGraphicsPipeline(pass, g.mist)
		mist_origin := [4]f32{f32(f64(g.mist_origin.x) - v.eye.x), f32(-v.eye.y), f32(f64(g.mist_origin.y) - v.eye.z), 0}
		sdl.PushGPUVertexUniformData(cmd, 1, &mist_origin, size_of(mist_origin))
		sdl.BindGPUVertexStorageBuffers(pass, 0, &g.particles, 1)
		mist_fs_bindings := [5]sdl.GPUTextureSamplerBinding{
			lifted, seen, {g.shadow, g.shadow_sampler}, {g.foam_atlas, g.repeat_linear}, cmap,
		}
		sdl.BindGPUFragmentSamplers(pass, 0, &mist_fs_bindings[0], 5)
		sdl.DrawGPUPrimitives(pass, 4, g.mist_active, 0, 0)
	}

	sdl.EndGPURenderPass(pass)

	// ---- Final Present Pass (Linear HDR g.scene -> ACES + gamma + dither -> swapchain or g.sdr) ----
	present_target := swap if swap != nil else g.sdr if (shot != "" || video != nil) else nil
	if present_target != nil {
		to_out := sdl.GPUColorTargetInfo{texture = present_target, load_op = .DONT_CARE, store_op = .STORE}
		pass = sdl.BeginGPURenderPass(cmd, &to_out, 1, nil)
		sdl.BindGPUGraphicsPipeline(pass, g.present)
		sdl.PushGPUFragmentUniformData(cmd, 0, &f, size_of(f))
		scene_binding := sdl.GPUTextureSamplerBinding{g.scene, g.linear}
		sdl.BindGPUFragmentSamplers(pass, 0, &scene_binding, 1)
		sdl.DrawGPUPrimitives(pass, 3, 1, 0, 0)
		sdl.EndGPURenderPass(pass)
	}

	if video != nil {
		if sw != video.width || sh != video.height do panic("video size changed while recording")
		movie_submit(video, g, cmd)
		return
	}
	if shot == "" && g.unseen {
		// As on a 120 Hz display. Two frames are in flight, as SDL keeps them, so the frame before this
		// one must be drawn before the next is begun, and the GPU draws this one while the next is made.
		// A frame goes up at the first refresh after that, and the refreshes come every 1/120 s whether
		// or not a frame is ready, so one that misses a refresh waits for the next, as on screen.
		fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
		wait_from = sdl.GetPerformanceCounter()
		if g.drawing != nil {
			_ = sdl.WaitForGPUFences(g.dev, true, &g.drawing, 1)
			sdl.ReleaseGPUFence(g.dev, g.drawing)
		}
		g.drawing = fence
		if g.uncapped {
			g.waited += f64(sdl.GetPerformanceCounter() - wait_from)/f64(sdl.GetPerformanceFrequency())
			return
		}
		refresh := sdl.GetPerformanceFrequency()/120
		now := sdl.GetPerformanceCounter()
		if g.shown_at == 0 do g.shown_at = now
		for g.shown_at < now do g.shown_at += refresh
		for ; now < g.shown_at; now = sdl.GetPerformanceCounter() do sdl.DelayPrecise((g.shown_at - now)*1_000_000_000/sdl.GetPerformanceFrequency())
		g.waited += f64(now - wait_from)/f64(sdl.GetPerformanceFrequency())
		return
	}
	if shot == "" {
		_ = sdl.SubmitGPUCommandBuffer(cmd)
		return
	}
	// Download tone-mapped 8-bit g.sdr (100% identical to window & --video!).
	need_dl := sw*sh*4
	if need_dl > g.shot_room || g.shot_staging == nil {
		if g.shot_staging != nil do sdl.ReleaseGPUTransferBuffer(g.dev, g.shot_staging)
		g.shot_staging = sdl.CreateGPUTransferBuffer(g.dev, {usage = .DOWNLOAD, size = need_dl})
		g.shot_room = need_dl
	}
	dl_pass := sdl.BeginGPUCopyPass(cmd)
	sdl.DownloadFromGPUTexture(dl_pass, {texture = g.sdr, w = sw, h = sh, d = 1}, {transfer_buffer = g.shot_staging})
	sdl.EndGPUCopyPass(dl_pass)
	fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
	_ = sdl.WaitForGPUFences(g.dev, true, &fence, 1)
	sdl.ReleaseGPUFence(g.dev, fence)
	pixels := (cast([^]u8)sdl.MapGPUTransferBuffer(g.dev, g.shot_staging, false))[:need_dl]
	write_png(shot, pixels, int(sw), int(sh), g.format == .B8G8R8A8_UNORM)
	sdl.UnmapGPUTransferBuffer(g.dev, g.shot_staging)
}

write_png :: proc(path: string, pixels: []u8, w, h: int, bgr: bool) {
	stride := w*3 + 1
	raw := make([]u8, h*stride)
	defer delete(raw)
	if bgr {
		for y in 0..<h {
			dst := raw[y*stride:]
			src := pixels[y*w*4:]
			dst[0] = 0
			di, si := 1, 0
			for _ in 0..<w {
				dst[di + 0], dst[di + 1], dst[di + 2] = src[si + 2], src[si + 1], src[si + 0]
				di += 3
				si += 4
			}
		}
	} else {
		for y in 0..<h {
			dst := raw[y*stride:]
			src := pixels[y*w*4:]
			dst[0] = 0
			di, si := 1, 0
			for _ in 0..<w {
				dst[di + 0], dst[di + 1], dst[di + 2] = src[si + 0], src[si + 1], src[si + 2]
				di += 3
				si += 4
			}
		}
	}
	out := make([dynamic]u8, 0, len(raw) + len(raw)/65535*5 + 128)
	defer delete(out)
	chunk :: proc(out: ^[dynamic]u8, kind: string, data: []u8) {
		be :: proc(out: ^[dynamic]u8, v: u32) {
			b: [4]u8
			endian.put_u32(b[:], .Big, v)
			append(out, ..b[:])
		}
		be(out, u32(len(data)))
		start := len(out)
		append(out, kind)
		append(out, ..data)
		be(out, hash.crc32(out[start:]))
	}
	append(&out, "\x89PNG\r\n\x1a\n")
	header: [13]u8
	endian.put_u32(header[0:], .Big, u32(w))
	endian.put_u32(header[4:], .Big, u32(h))
	header[8], header[9] = 8, 2   // eight bits per channel, RGB
	chunk(&out, "IHDR", header[:])

	stream := make([dynamic]u8, 0, len(raw) + len(raw)/65535*5 + 16)
	defer delete(stream)
	append(&stream, 0x78, 0x01)
	for at := 0; at < len(raw); at += 65535 {
		n := min(65535, len(raw) - at)
		append(&stream, 1 if at + n == len(raw) else 0, u8(n), u8(n >> 8), ~u8(n), ~u8(n >> 8))
		append(&stream, ..raw[at:at + n])
	}
	sum: [4]u8
	endian.put_u32(sum[:], .Big, hash.adler32(raw[:]))
	append(&stream, ..sum[:])
	chunk(&out, "IDAT", stream[:])
	chunk(&out, "IEND", nil)
	if err := os.write_entire_file(path, out[:]); err != nil do fmt.eprintln("could not write", path)
}
