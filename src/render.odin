package main

import "base:intrinsics"
import "core:bytes"
import "core:encoding/endian"
import "core:fmt"
import "core:hash"
import "core:image/png"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import sdl "vendor:sdl3"

// Drawing. A frame is:
//   1. One batched GPU copy pass from a persistent cycled staging ring (dirty toroidal water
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

SHADERS     :: #load("shaders.metal", string)
BLOCKS      :: #load("../assets/blocks.png")
PLANTS      :: #load("../assets/plants.png")
TILE        :: 16
TILE_LEVELS :: 5
SHADOW_RES  :: 2048
LEAF_FAR    :: 72
EARTH       :: 7.4e6
SEA_GRID    :: 128      // high nearshore density to eliminate drawn() chord mismatch at 256 m
FFT_N       :: 256
RIPPLE_N    :: 512
PARTICLE_MAX :: 16384
EMITTER_MAX :: 64
BOX_MAX     :: 8192
FOV         :: 70.0
NO_CUT      :: 1e9
NEAR        :: 0.1
DARK        :: 150
HDR_FORMAT  :: sdl.GPUTextureFormat.R16G16B16A16_FLOAT

CASCADE_RADIUS    :: [4]f32{64, 256, 1024, 4096}
CASCADE_MIN_LEVEL :: [4]i32{0, 0, 1, 3}
CASCADE_INTERVAL  :: [4]int{1, 2, 2, 4}

Shadow_View :: struct {
	eye, focus: [3]f64,
	sun:        [3]f32,
	yaw, pitch, tan_x, tan_y: f32,
	level:      f64,
	bare:       bool,
	meshes, volume: int,
}

Shadow_Cache :: struct {
	view: Shadow_View,
	current: [4]bool,
	day: bool,
}

shadow_updates :: proc(cache: ^Shadow_Cache, view: Shadow_View, frame: int) -> (draw: [4]bool) {
	if view.sun.y <= -0.04 {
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

// GPU compute & water cap vertex/uniform structs (exact mirrors of shaders.metal).
Water_Cap_Quad :: struct {
	pos_depth: [4]f32,
	meta:      [4]f32,
}
#assert(size_of(Water_Cap_Quad) == 32)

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

// Mirrors `Frame` in shaders.metal (all 32-bit float4 aligned).
Frame :: struct {
	view_proj:   matrix[4, 4]f32,
	shadow_vp:   [4]matrix[4, 4]f32,
	cascade_r, sun, cam, target, cam_r, cam_u, cam_f, screen, cloud, weather, focus, cut, mark, mark_size: [4]f32,
	sunlight, skylight, bounce: [4]f32,
	cam_world:   [4]f32,
	water_phase: [4]f32,
	gerstner0:   [4]f32,
	gerstner1:   [4]f32,
	water_win:   [4]f32,
	submerged:   [4]f32,
	optics:      [WATER_OPTICS_COUNT]Water_Optics,
}
#assert(size_of(Frame) == 880)

Shadow_U :: struct { vp: matrix[4, 4]f32, cut: [4]f32 }

Cap       :: struct { key: Key, first, count: u32 }
Water_Cap :: struct { key: Key, first, count: u32 }

Gpu :: struct {
	dev:            ^sdl.GPUDevice,
	window:         ^sdl.Window,
	format:         sdl.GPUTextureFormat,
	source:         cstring,
	w, h:           u32,
	color, depth:   ^sdl.GPUTexture,   // 4x MSAA linear HDR RGBA16F + D32_FLOAT
	scene:          ^sdl.GPUTexture,   // 1x resolved linear HDR RGBA16F
	sdr:            ^sdl.GPUTexture,   // 1x tone-mapped 8-bit SDR target for --shot and --video
	clouds:         ^sdl.GPUTexture,   // half-size cloud layer RGBA16F
	shadow:         ^sdl.GPUTexture,   // 4-layer 2048^2 D32_FLOAT cascade array
	shadow_sampler: ^sdl.GPUSampler,
	blocks:         ^sdl.GPUTexture,
	plant_pics:     ^sdl.GPUTexture,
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
	fft_spec0, fft_spec1: ^sdl.GPUTexture,
	fft_tmp0, fft_tmp1:   ^sdl.GPUTexture,
	fft_disp, fft_grad:   ^sdl.GPUTexture, // D2_ARRAY (3 layers) RGBA16F
	fft_ready:            bool,
	fft_last_t:           f32,
	ripple:               [2]^sdl.GPUTexture, // 512^2 RG16F ping-pong
	ripple_idx:           int,
	ripple_origin:        [2]i32,
	ripple_inited:        bool,
	secondary:            [2]^sdl.GPUTexture, // 512^2 RGBA16F ping-pong
	sec_idx:              int,
	particles:            ^sdl.GPUBuffer,     // 16K Gpu_Particle RW SSBO
	impulses_buf:         ^sdl.GPUBuffer,     // <= 256 Gpu_Impulse RO SSBO
	emitters_buf:         ^sdl.GPUBuffer,     // <= 64 Gpu_Spray_Emitter RO SSBO
	mist_origin:          [2]i32,
	mist_inited:          bool,

	// Graphics pipelines (all scene targets RGBA16F 4x MSAA; present targets g.format 1x).
	terrain, leaf, shadow_pipe, sky, present, plant, cloud_pipe, box: ^sdl.GPUGraphicsPipeline,
	pool, river, water, water_cap, falls, mist:                       ^sdl.GPUGraphicsPipeline,

	// Compute pipelines.
	cs_fft_spectrum, cs_fft_horiz, cs_fft_vert:              ^sdl.GPUComputePipeline,
	cs_ripple_step, cs_secondary_advect, cs_spray_particles: ^sdl.GPUComputePipeline,

	// Persistent cycled staging transfer buffer & reusable dynamic GPU vertex buffers.
	stage_buf:       ^sdl.GPUTransferBuffer,
	stage_room:      u32,
	shot_staging:    ^sdl.GPUTransferBuffer,
	shot_room:       u32,

	caps:            ^sdl.GPUBuffer,
	caps_room:       int,
	cap_list:        [dynamic]Cap,
	caps_level:      i32,
	caps_volume:     int,
	caps_bare:       bool,

	water_caps:        ^sdl.GPUBuffer,
	water_caps_room:   int,
	water_cap_list:    [dynamic]Water_Cap,
	water_caps_level:  i32,
	water_caps_volume: int,
	water_caps_tick:   u64,

	sheets_buf:      ^sdl.GPUBuffer,
	sheets_room:     int,
	sheets_count:    u32,
	sheets_origin:   [2]i32,

	sub_quads_buf:    ^sdl.GPUBuffer,
	sub_quads_room:   int,
	sub_quads_count:  u32,
	sub_quads_origin: [2]i32,

	falls_live_buf:    ^sdl.GPUBuffer,
	falls_live_room:   int,
	falls_live_count:  u32,
	falls_live_island: ^Formed,

	boxes:          ^sdl.GPUBuffer,
	boxes_drawn:    int,
	quads_drawn:    int,
	plants_drawn:   int,
	water_drawn:    int,
	frame:          int,
	shadows:        Shadow_Cache,
	shadow_layers, shadow_quads: int,
	cascade_vp:     [4]matrix[4, 4]f32,
	cascade_eye:    [4][3]f64,
	waited:         f64,
	unseen:         bool,
	shown_at:       u64,
	drawing:        ^sdl.GPUFence,
}

// What to draw.
View :: struct {
	eye:           [3]f64,
	yaw, pitch:    f32,
	hour:          f32,
	day:           f32,
	weather:       [2]f32,
	seconds:       f32,
	clock_seconds: f64,     // authoritative f64 clock for drift-free phase wrapping
	dt:            f32,     // world clock delta this frame (for compute PDEs & spray)
	surf:          bool,    // coastal swash/surf toggle (--surf / --no-surf)
	target:        [3]i32,
	has_target:    bool,
	crosshair:     bool,
	boxes:         []Box,
	fov:           f32,
	focus:         [3]f64,
	above:         bool,
	level:         f64,
	bare:          bool,
	mark:          [2][3]i32,
	has_mark:      bool,
}

// Solid block cut caps (ADR 0007): collects quads for the single frame copy pass.
caps_build :: proc(g: ^Gpu, w: ^World, level: i32, bare: bool, out: ^[dynamic]Quad) -> bool {
	if level == g.caps_level && w.volume == g.caps_volume && bare == g.caps_bare do return false
	g.caps_level, g.caps_volume, g.caps_bare = level, w.volume, bare
	clear(&g.cap_list)
	was := here
	defer bind(was)
	for key, c in w.chunks {
		if key.level != 0 || !c.ready || len(c.blocks) == 0 do continue
		ly := level - 1 - c.y_base
		if ly >= c.h do continue
		sea := !bind_at(f64(key.x*CHUNK + CHUNK/2), f64(key.z*CHUNK + CHUNK/2))
		first := len(out)
		for z in 0..<i32(CHUNK) {
			run := -1
			for x in 0..<i32(CHUNK) {
				k := int(x + 1) + int(z + 1)*P
				m := c.blocks[k + int(ly)*P*P] if ly >= 0 else under_rock(c, k, level - 1, sea)
				over := Mat.Air if ly + 1 >= c.h else c.blocks[k + int(ly + 1)*P*P] if ly + 1 >= 0 else Mat.Stone
				if m == .Air || over == .Air || is(over, LEAVES) && !is(m, LEAVES) || bare && is(m, LEAVES) {
					run = -1
					continue
				}
				if GRAIN[m] != {} do m = GRAIN[m][0]
				if run >= 0 && out[run].mat == m {
					out[run].b += 1
					continue
				}
				run = len(out)
				q := quad(x, level - c.y_base, z, 1, 1, 2, m, OPEN, {})
				q.info |= CAP
				append(out, q)
			}
		}
		if len(out) > first do append(&g.cap_list, Cap{key, u32(first), u32(len(out) - first)})
	}
	return true
}

// Water cut-plane cross-section caps (ADR 0007): emits translucent depth-tinted water slices at
// y = level - 0.002 wherever Layer 0 or any subterranean Extra_Span crosses `level`, with a 4-bit
// solid-neighbor mask for a crisp 1.5 px meniscus border against adjacent rock/soil walls.
water_caps_build :: proc(g: ^Gpu, w: ^World, level: i32, force: bool, out: ^[dynamic]Water_Cap_Quad) -> bool {
	tick := water_current_tick(&w.water)
	if !force && level == g.water_caps_level && w.volume == g.water_caps_volume && tick == g.water_caps_tick do return false
	g.water_caps_level, g.water_caps_volume, g.water_caps_tick = level, w.volume, tick
	clear(&g.water_cap_list)

	is_solid :: #force_inline proc(w: ^World, x, y, z: i32) -> bool {
		m, known := world_block(w, x, y, z)
		return known && m != .Air && !is(m, PLANT_BLOCKS)
	}

	for key, c in w.chunks {
		if key.level != 0 || !c.ready do continue
		slot := water_slot(key.x, key.z)
		if !w.water.wet[slot] do continue
		first := len(out)
		wx0, wz0 := key.x*CHUNK, key.z*CHUNK
		for z in 0..<i32(CHUNK) {
			run := -1
			for x in 0..<i32(CHUNK) {
				wx, wz := wx0 + x, wz0 + z
				in_w, sub_d, wtype, roofed := water_at_cut(&w.water, wx, wz, level)
				if !in_w {
					run = -1
					continue
				}
				mask: u32 = 0
				if is_solid(w, wx + 1, level - 1, wz) do mask |= 1
				if is_solid(w, wx - 1, level - 1, wz) do mask |= 2
				if is_solid(w, wx, level - 1, wz + 1) do mask |= 4
				if is_solid(w, wx, level - 1, wz - 1) do mask |= 8
				rf := f32(1) if roofed else f32(0)

				// Merge adjacent X cells only if optical kind, roof, Z borders match and no X solid edge splits them.
				if run >= 0 {
					prev := &out[run]
					prev_mask := u32(prev.meta.y)
					if u8(prev.meta.x) == wtype && prev.meta.z == rf &&
					   (prev_mask & 12) == (mask & 12) && (prev_mask & 1) == 0 && (mask & 2) == 0 &&
					   abs(prev.pos_depth.w - sub_d) < 0.08 {
						prev.meta.w += 1
						prev.meta.y = f32(prev_mask | (mask & 1))
						continue
					}
				}
				run = len(out)
				append(out, Water_Cap_Quad{
					pos_depth = {f32(x), f32(level), f32(z), sub_d},
					meta      = {f32(wtype), f32(mask), rf, 1},
				})
			}
		}
		if len(out) > first do append(&g.water_cap_list, Water_Cap{key, u32(first), u32(len(out) - first)})
	}
	return true
}

caps_draw :: proc(g: ^Gpu, w: ^World, cmd: ^sdl.GPUCommandBuffer, pass: ^sdl.GPURenderPass, eye: [3]f64) {
	if g.caps == nil || len(g.cap_list) == 0 do return
	binding := sdl.GPUBufferBinding{buffer = g.caps}
	sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
	for cap in g.cap_list {
		c := w.chunks[cap.key] or_else nil
		if c == nil do continue
		origin := [4]f32{f32(f64(cap.key.x*CHUNK) - eye.x), f32(f64(c.y_base) - eye.y), f32(f64(cap.key.z*CHUNK) - eye.z), 1}
		sdl.PushGPUVertexUniformData(cmd, 1, &origin, size_of(origin))
		sdl.DrawGPUPrimitives(pass, 4, cap.count, 0, cap.first)
		g.quads_drawn += int(cap.count)
	}
}

water_caps_draw :: proc(g: ^Gpu, cmd: ^sdl.GPUCommandBuffer, pass: ^sdl.GPURenderPass, eye: [3]f64) {
	if g.water_caps == nil || len(g.water_cap_list) == 0 do return
	binding := sdl.GPUBufferBinding{buffer = g.water_caps}
	sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
	for cap in g.water_cap_list {
		origin := [4]f32{f32(f64(cap.key.x*CHUNK) - eye.x), f32(-eye.y), f32(f64(cap.key.z*CHUNK) - eye.z), 1}
		sdl.PushGPUVertexUniformData(cmd, 1, &origin, size_of(origin))
		sdl.DrawGPUPrimitives(pass, 4, cap.count, 0, cap.first)
		g.water_drawn += int(cap.count)
	}
}

Sky :: struct {
	cover:       [12]f32,
	spell, deck: f32,
	base:        [2]f32,
	wind:        f32,
}
SKY := Sky{cover = {0.66, 0.62, 0.62, 0.57, 0.62, 0.73, 0.48, 0.45, 0.54, 0.55, 0.59, 0.62}, spell = 2, deck = 300, base = {250, 1000}, wind = 8}

FAIR :: 0.3
weather_at :: proc(day, hour: f32) -> (cover, base: f32) {
	t := (day + hour/24)/SKY.spell
	k, w := i32(math.floor(t)), smoothstep(0, 1, t - math.floor(t))
	for i in i32(0)..=1 {
		mean := SKY.cover[int((f32(k + i) + 0.5)*SKY.spell/365*12) %% 12]
		c := math.pow(hash01(k + i, 0, world_seed + 700), 1/mean - 1)
		b := SKY.base[0] + (SKY.base[1] - SKY.base[0])*hash01(k + i, 1, world_seed + 700)*(1 - 0.5*c)
		cover, base = cover + c*(w if i == 1 else 1 - w), base + b*(w if i == 1 else 1 - w)
	}
	return
}

Item :: struct {
	chunk:  ^Chunk,
	origin: [4]f32,
	lo, hi: [3]f32,
	level:  i32,
	mask:   u8,
	seen:   bool,
	near:   f32,
}

fatal :: proc(what: string) -> ! {
	fmt.eprintln(what, "failed:", sdl.GetError())
	os.exit(1)
}

Pipeline :: struct {
	vs, fs:                               cstring,
	vs_uniforms, vs_samplers:             u32,
	vs_storage_buffers:                   u32,
	fs_uniforms, fs_samplers:             u32,
	quads:                                bool,
	ribbon:                               bool,   // interleaved [2][4]f32 (pos + flow)
	pool:                                 bool,   // Water_Quad instances (112 B)
	boxes:                                bool,   // Box instances (64 B)
	water_cap:                            bool,   // Water_Cap_Quad instances (32 B)
	cull:                                 sdl.GPUCullMode,
	color:                                sdl.GPUTextureFormat,
	samples:                              sdl.GPUSampleCount,
	depth, depth_write:                   bool,
	compare:                              sdl.GPUCompareOp,
	blend, premul_blend, clamp_depth:     bool,
	coverage:                             bool,
}

spirv_path :: proc(entry: cstring) -> string {
	dir := os.dir(os.args[0])
	if len(dir) > 0 && dir != "." {
		p := fmt.tprintf("%s/spirv/%s.spv", dir, entry)
		if os.exists(p) do return p
	}
	return fmt.tprintf("build/spirv/%s.spv", entry)
}

make_pipeline :: proc(g: ^Gpu, p: Pipeline) -> ^sdl.GPUGraphicsPipeline {
	shader :: proc(g: ^Gpu, entry: cstring, stage: sdl.GPUShaderStage, uniforms, samplers, storage_bufs: u32) -> ^sdl.GPUShader {
		info := sdl.GPUShaderCreateInfo{
			entrypoint          = entry,
			format              = {.MSL},
			stage               = stage,
			num_samplers        = samplers,
			num_storage_buffers = storage_bufs,
			num_uniform_buffers = uniforms,
		}
		if ODIN_OS == .Linux {
			path := spirv_path(entry)
			code, err := os.read_entire_file(path, context.temp_allocator)
			if err != nil do panic(fmt.tprintf("cannot load %s, rebuild with tools/linux.sh", path))
			info.code_size, info.code, info.entrypoint, info.format = len(code), raw_data(code), "main", {.SPIRV}
		} else {
			info.code_size, info.code = len(g.source), cast([^]u8)g.source
		}
		s := sdl.CreateGPUShader(g.dev, info)
		if s == nil do fatal(string(entry))
		return s
	}
	vs := shader(g, p.vs, .VERTEX, p.vs_uniforms, p.vs_samplers, p.vs_storage_buffers)
	fs := shader(g, p.fs, .FRAGMENT, p.fs_uniforms, p.fs_samplers, 0)
	defer sdl.ReleaseGPUShader(g.dev, vs)
	defer sdl.ReleaseGPUShader(g.dev, fs)

	buffers := [1]sdl.GPUVertexBufferDescription{{slot = 0, pitch = size_of(Quad), input_rate = .INSTANCE}}
	attributes := [8]sdl.GPUVertexAttribute{
		0 = {location = 0, format = .SHORT4, offset = 0},
		1 = {location = 1, format = .USHORT4, offset = 8},
		2 = {location = 2, format = .USHORT2, offset = 16},
	}
	targets := [1]sdl.GPUColorTargetDescription{{format = p.color}}
	if p.premul_blend {
		targets[0].blend_state = {
			enable_blend          = true,
			src_color_blendfactor = .ONE, dst_color_blendfactor = .ONE_MINUS_SRC_ALPHA, color_blend_op = .ADD,
			src_alpha_blendfactor = .ONE, dst_alpha_blendfactor = .ONE_MINUS_SRC_ALPHA, alpha_blend_op = .ADD,
		}
	} else if p.blend {
		targets[0].blend_state = {
			enable_blend          = true,
			src_color_blendfactor = .SRC_ALPHA, dst_color_blendfactor = .ONE_MINUS_SRC_ALPHA, color_blend_op = .ADD,
			src_alpha_blendfactor = .ONE, dst_alpha_blendfactor = .ONE_MINUS_SRC_ALPHA, alpha_blend_op = .ADD,
		}
	}
	info := sdl.GPUGraphicsPipelineCreateInfo{
		vertex_shader    = vs,
		fragment_shader  = fs,
		primitive_type   = .TRIANGLESTRIP,
		rasterizer_state = {cull_mode = p.cull, front_face = .COUNTER_CLOCKWISE, enable_depth_clip = !p.clamp_depth},
		multisample_state = {sample_count = p.samples, enable_alpha_to_coverage = p.coverage},
		depth_stencil_state = {
			compare_op         = p.compare if p.compare != .INVALID else .ALWAYS,
			enable_depth_test  = p.compare != .INVALID,
			enable_depth_write = p.depth_write,
		},
		target_info = {
			color_target_descriptions = raw_data(&targets),
			num_color_targets         = 1 if p.color != .INVALID else 0,
			depth_stencil_format      = .D32_FLOAT,
			has_depth_stencil_target  = p.depth,
		},
	}
	if p.quads do info.vertex_input_state = {raw_data(&buffers), 1, raw_data(&attributes), 3}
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
	if p.water_cap {
		buffers[0] = {slot = 0, pitch = size_of(Water_Cap_Quad), input_rate = .INSTANCE}
		attributes[0] = {location = 0, format = .FLOAT4, offset = 0}
		attributes[1] = {location = 1, format = .FLOAT4, offset = 16}
		info.vertex_input_state = {raw_data(&buffers), 1, raw_data(&attributes), 2}
	}
	pipe := sdl.CreateGPUGraphicsPipeline(g.dev, info)
	if pipe == nil do fatal(string(p.vs))
	return pipe
}

make_compute_pipeline :: proc(
	g: ^Gpu, entry: cstring,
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
	if ODIN_OS == .Linux {
		path := spirv_path(entry)
		code, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do panic(fmt.tprintf("cannot load %s, rebuild with tools/linux.sh", path))
		info.code_size, info.code, info.entrypoint, info.format = len(code), raw_data(code), "main", {.SPIRV}
	} else {
		info.code_size, info.code = len(g.source), cast([^]u8)g.source
	}
	pipe := sdl.CreateGPUComputePipeline(g.dev, info)
	if pipe == nil do fatal(string(entry))
	return pipe
}

atlas_layers :: proc(g: ^Gpu, file: []u8, rows: int, wrong: string) -> (tex: ^sdl.GPUTexture) {
	atlas, err := png.load_from_bytes(file, {.alpha_add_if_missing})
	if err != nil || atlas.width != 2*TILE || atlas.height != rows*TILE do fatal(wrong)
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
	for t in ([4]^^sdl.GPUTexture{&g.fft_spec0, &g.fft_spec1, &g.fft_tmp0, &g.fft_tmp1}) {
		t^ = sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = .R32G32B32A32_FLOAT,
			usage = {.COMPUTE_STORAGE_READ, .COMPUTE_STORAGE_WRITE},
			width = FFT_N, height = FFT_N, layer_count_or_depth = 1, num_levels = 1,
		})
	}
	for t in ([2]^^sdl.GPUTexture{&g.fft_disp, &g.fft_grad}) {
		t^ = sdl.CreateGPUTexture(g.dev, {
			type = .D2_ARRAY, format = .R16G16B16A16_FLOAT,
			usage = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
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
	if ODIN_OS == .Linux {
		g.dev = sdl.CreateGPUDevice({.SPIRV}, false, "vulkan")
		if g.dev == nil do fatal("Vulkan device")
		g.format = .R8G8B8A8_UNORM
		fmt.println("offscreen Vulkan on", sdl.GetStringProperty(sdl.GetGPUDeviceProperties(g.dev), sdl.PROP_GPU_DEVICE_NAME_STRING, "unknown GPU"))
	} else {
		g.dev = sdl.CreateGPUDevice({.MSL}, false, nil)
		if g.dev == nil || !sdl.ClaimWindowForGPUDevice(g.dev, window) do fatal("GPU device")
		_ = sdl.SetGPUSwapchainParameters(g.dev, window, .SDR, .VSYNC)
		g.format = sdl.GetGPUSwapchainTextureFormat(g.dev, window)
		g.source = strings.clone_to_cstring(SHADERS)
	}

	g.shadow = sdl.CreateGPUTexture(g.dev, {
		type = .D2_ARRAY, format = .D32_FLOAT, usage = {.SAMPLER, .DEPTH_STENCIL_TARGET},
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
	g.terrain = make_pipeline(g, {
		vs = "vs_terrain", fs = "fs_terrain", vs_uniforms = 2, fs_uniforms = 1, fs_samplers = 12, quads = true,
		cull = .BACK, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER,
	})
	g.leaf = make_pipeline(g, {
		vs = "vs_terrain", fs = "fs_terrain", vs_uniforms = 2, fs_uniforms = 1, fs_samplers = 12, quads = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER, coverage = true,
	})
	g.plant = make_pipeline(g, {
		vs = "vs_plant", fs = "fs_plant", vs_uniforms = 2, fs_uniforms = 1, fs_samplers = 4, quads = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER, coverage = true,
	})
	g.box = make_pipeline(g, {
		vs = "vs_box", fs = "fs_box", vs_uniforms = 1, fs_uniforms = 1, fs_samplers = 7, boxes = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER,
	})
	g.boxes = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = BOX_MAX*size_of(Box)})
	g.shadow_pipe = make_pipeline(g, {
		vs = "vs_shadow", fs = "fs_shadow", vs_uniforms = 2, quads = true,
		cull = .BACK, depth = true, depth_write = true, compare = .LESS, clamp_depth = true,
	})
	g.sky = make_pipeline(g, {
		vs = "vs_screen", fs = "fs_sky", fs_uniforms = 1, fs_samplers = 1,
		color = HDR_FORMAT, samples = ._4, depth = true, compare = .GREATER_OR_EQUAL,
	})
	g.cloud_pipe = make_pipeline(g, {
		vs = "vs_screen", fs = "fs_clouds", fs_uniforms = 1, fs_samplers = 1,
		color = HDR_FORMAT,
	})

	// Split water pipelines (ZERO discard_fragment on depth-writers; exact premultiplied alpha!).
	g.pool = make_pipeline(g, {
		vs = "vs_pool", fs = "fs_pool", vs_uniforms = 2, vs_samplers = 5, fs_uniforms = 1, fs_samplers = 10,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER, premul_blend = true,
	})
	g.river = make_pipeline(g, {
		vs = "vs_river", fs = "fs_river", vs_uniforms = 2, vs_samplers = 1, fs_uniforms = 1, fs_samplers = 6, ribbon = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = true, compare = .GREATER, premul_blend = true,
	})
	g.water = make_pipeline(g, {
		vs = "vs_water", fs = "fs_sea", vs_uniforms = 1, vs_samplers = 2, fs_uniforms = 1, fs_samplers = 10,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = false, compare = .GREATER, premul_blend = true,
	})
	g.water_cap = make_pipeline(g, {
		vs = "vs_water_cap", fs = "fs_water_cap", vs_uniforms = 2, fs_uniforms = 1, fs_samplers = 2, water_cap = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = false, compare = .GREATER, premul_blend = true,
	})
	g.falls = make_pipeline(g, {
		vs = "vs_falls", fs = "fs_falls", vs_uniforms = 2, fs_uniforms = 1, fs_samplers = 6, pool = true,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = false, compare = .GREATER, premul_blend = true,
	})
	g.mist = make_pipeline(g, {
		vs = "vs_mist", fs = "fs_mist", vs_uniforms = 2, vs_storage_buffers = 1, fs_uniforms = 1, fs_samplers = 4,
		cull = .NONE, color = HDR_FORMAT, samples = ._4, depth = true, depth_write = false, compare = .GREATER, premul_blend = true,
	})

	// Present pass: linear HDR g.scene -> ACES + gamma + dither -> 8-bit SDR swapchain or g.sdr.
	g.present = make_pipeline(g, {vs = "vs_screen", fs = "fs_present", fs_uniforms = 1, fs_samplers = 1, color = g.format})

	// Tier 2 compute pipelines.
	g.cs_fft_spectrum     = make_compute_pipeline(g, "cs_fft_spectrum",     0, 0, 0, 2, 0, 1, 16, 16, 1)
	g.cs_fft_horiz        = make_compute_pipeline(g, "cs_fft_horiz",        0, 2, 0, 2, 0, 0, 256, 1, 1)
	g.cs_fft_vert         = make_compute_pipeline(g, "cs_fft_vert",         0, 2, 0, 2, 0, 1, 256, 1, 1)
	g.cs_ripple_step      = make_compute_pipeline(g, "cs_ripple_step",      4, 0, 1, 1, 0, 1, 16, 16, 1)
	g.cs_secondary_advect = make_compute_pipeline(g, "cs_secondary_advect", 5, 0, 0, 1, 0, 1, 16, 16, 1)
	g.cs_spray_particles  = make_compute_pipeline(g, "cs_spray_particles",  2, 0, 1, 0, 1, 1, 64, 1, 1)

	g.caps_level = min(i32)
	g.water_caps_level = min(i32)
}

// Each island's rivers (interleaved pos+flow), curved 3D waterfalls, and upgraded RGBA16F
// heightfield/exposure/albedo map (`water_build_island_map`), uploaded once formed.
islands_upload :: proc(g: ^Gpu, flood: f32) {
	upload :: proc(g: ^Gpu, data: rawptr, bytes: int, texture: ^sdl.GPUTexture = nil, n: u32 = 0) -> (buffer: ^sdl.GPUBuffer) {
		if bytes == 0 do return nil
		staging := sdl.CreateGPUTransferBuffer(g.dev, {usage = .UPLOAD, size = u32(bytes)})
		copy((cast([^]u8)sdl.MapGPUTransferBuffer(g.dev, staging, false))[:bytes], (cast([^]u8)data)[:bytes])
		sdl.UnmapGPUTransferBuffer(g.dev, staging)
		cmd := sdl.AcquireGPUCommandBuffer(g.dev)
		pass := sdl.BeginGPUCopyPass(cmd)
		if texture != nil do sdl.UploadToGPUTexture(pass, {transfer_buffer = staging}, {texture = texture, w = n, h = n, d = 1}, false)
		else {
			buffer = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = u32(bytes)})
			sdl.UploadToGPUBuffer(pass, {staging, 0}, {buffer, 0, u32(bytes)}, false)
		}
		sdl.EndGPUCopyPass(pass)
		_ = sdl.SubmitGPUCommandBuffer(cmd)
		sdl.ReleaseGPUTransferBuffer(g.dev, staging)
		return
	}
	for &f in formed do if f.lifted == nil && is_formed(&f) {
		r, n := &f.rivers, u32(f.land.n)
		ribbon := river_surface(r, flood)
		rflow  := river_surface_flow(r, flood)
		if len(ribbon) > 0 {
			interleaved := make([][2][4]f32, len(ribbon), context.temp_allocator)
			for p, i in ribbon {
				fl := rflow[i] if i < len(rflow) else [4]f32{0, 0, 1.5, 0}
				interleaved[i] = {p, fl}
			}
			f.ribbon = upload(g, raw_data(interleaved), len(interleaved)*size_of([2][4]f32))
			f.ribbon_count = u32(len(interleaved))
		}
		falls_src := r.falls_curved[:] if len(r.falls_curved) > 0 else r.falls[:]
		if len(falls_src) > 0 {
			f.falls = upload(g, raw_data(falls_src), len(falls_src)*size_of(Water_Quad))
			f.falls_count = u32(len(falls_src))
		}
		// Upgraded RGBA16F per-island map: R=lifted, G=terrain+canopy, B=wave exposure, A=reflection albedo Y.
		f.lifted = sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = .R16G16B16A16_FLOAT, usage = {.SAMPLER},
			width = n, height = n, layer_count_or_depth = 1, num_levels = 1,
		})
		imap := water_build_island_map(&f, context.temp_allocator)
		upload(g, raw_data(imap), len(imap)*size_of(u16), f.lifted, n)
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
}

sun_dir :: proc(hour, day: f32) -> [3]f32 {
	dec := math.to_radians(f32(23.44))*math.sin(2*math.PI*(day - 80)/365)
	h, lat := (hour - 12)*math.PI/12, math.to_radians(f32(region.latitude))
	return {-math.cos(dec)*math.sin(h), math.sin(dec)*math.sin(lat) + math.cos(dec)*math.cos(lat)*math.cos(h), math.cos(dec)*math.sin(lat)*math.cos(h) - math.sin(dec)*math.cos(lat)}
}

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
}

draw_item :: proc(g: ^Gpu, cmd: ^sdl.GPUCommandBuffer, pass: ^sdl.GPURenderPass, it: ^Item, faces: [4]u8) {
	bound := false
	first, count := u32(0), u32(0)
	for f in 0..<7 do for p in 0..<4 {
		r := it.chunk.ranges[f][p] if f < 6 else {}
		if r[1] > 0 && faces[p] & (1 << uint(f)) != 0 {
			if count == 0 do first = r[0]
			count += r[1]
		} else if count > 0 && (r[1] > 0 || f == 6) {
			if !bound {
				sdl.PushGPUVertexUniformData(cmd, 1, &it.origin, size_of(it.origin))
				binding := sdl.GPUBufferBinding{buffer = it.chunk.buffer}
				sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
				bound = true
			}
			sdl.DrawGPUPrimitives(pass, 4, count, 0, first)
			g.quads_drawn += int(count)
			count = 0
		}
	}
}

facing_eye :: proc(lo, hi: [3]f32) -> (faces: u8) {
	for a in 0..<3 {
		if lo[a] < 0 do faces |= 1 << uint(2*a)
		if hi[a] > 0 do faces |= 2 << uint(2*a)
	}
	return
}

quarter_box :: proc(it: ^Item, q: int) -> (lo, hi: [3]f32) {
	half := (it.hi.x - it.lo.x)/2
	lo = it.lo + {f32(q & 1)*half, 0, f32(q >> 1)*half}
	return lo, {lo.x + half, it.hi.y, lo.z + half}
}

Caster :: struct {
	r:                    f32,
	offset:               [3]f32,
	l_right, l_up, light: [3]f32,
	lowest:               f32,
	wide:                 [4][3]f32,
}

shades :: proc(c: Caster, lo, hi: [3]f32) -> bool {
	centre := (lo + hi)/2
	reach := c.r + linalg.length(hi - lo)/2
	if abs(linalg.dot(centre, c.l_right) + c.offset.x) > reach || abs(linalg.dot(centre, c.l_up) + c.offset.y) > reach do return false
	fall := min((hi.y - c.lowest)/max(-c.light.y, 0.05), 2*c.r)
	down: [4]f32
	for p, i in c.wide do down[i] = fall*max(linalg.dot(p, c.light), 0)
	return !outside(c.wide, lo, hi, down)
}

outside :: proc(planes: [4][3]f32, lo, hi: [3]f32, reach := [4]f32{}) -> bool {
	for p, i in planes {
		far := [3]f32{hi.x if p.x > 0 else lo.x, hi.y if p.y > 0 else lo.y, hi.z if p.z > 0 else lo.z}
		if linalg.dot(p, far) + reach[i] < 0 do return true
	}
	return false
}

// Frustum test for a formed island's bounding box (including round-world drop).
island_visible :: proc(island: ^Formed, planes: [4][3]f32, eye: [3]f64) -> bool {
	h := island.region.size*0.5
	x0 := f32(f64(island.region.origin.x) - h - eye.x)
	x1 := f32(f64(island.region.origin.x) + h - eye.x)
	z0 := f32(f64(island.region.origin.y) - h - eye.z)
	z1 := f32(f64(island.region.origin.y) + h - eye.z)
	drop := (max(x0*x0, x1*x1) + max(z0*z0, z1*z1))/(2*EARTH)
	lo := [3]f32{x0, f32(-20 - eye.y) - drop, z0}
	hi := [3]f32{x1, f32(1200 - eye.y), z1}
	return !outside(planes, lo, hi)
}

// Tier 2 compute passes: 3-cascade Horvath TMA Stockham FFT + 512^2 ripple PDE + secondary advection + 16K spray/mist.
run_water_compute :: proc(
	g: ^Gpu, cmd: ^sdl.GPUCommandBuffer, v: View,
	phases: Water_Clock_Phases, swell_dir: [2]f32, cover: f32,
	impulse_count: int, emitter_count: int,
) {
	// 1. 3-Cascade 256x256 Horvath TMA Stockham 2D IFFT ocean (L = 250 m, 47 m, 9 m).
	if !g.fft_ready || phases.fft_t != g.fft_last_t {
		PATCH_L  := [3]f32{250.0, 47.0, 9.0}
		K_MIN    := [3]f32{0.015, 0.24, 1.30}
		K_MAX    := [3]f32{0.28,  1.45, 18.0}
		CHOP     := [3]f32{0.95,  0.85, 0.55}
		DEPTH_M  := [3]f32{80.0,  30.0, 12.0}
		wind_spd := clamp(SKY.wind + cover*4.0, 4.0, 16.0)
		for k in 0..<3 {
			fu := Fft_U{
				patch_wind = {PATCH_L[k], wind_spd, swell_dir.x, swell_dir.y},
				time_param = {phases.fft_t, f32(k), CHOP[k], 0.35},
				band       = {K_MIN[k], K_MAX[k], DEPTH_M[k], f32(k + 1)*11.7},
			}
			// 1a. Spectrum H(k, t) -> fft_spec0, fft_spec1
			rw_spec := [2]sdl.GPUStorageTextureReadWriteBinding{
				{texture = g.fft_spec0, cycle = false},
				{texture = g.fft_spec1, cycle = false},
			}
			cpass := sdl.BeginGPUComputePass(cmd, &rw_spec[0], 2, nil, 0)
			sdl.BindGPUComputePipeline(cpass, g.cs_fft_spectrum)
			sdl.PushGPUComputeUniformData(cmd, 0, &fu, size_of(fu))
			sdl.DispatchGPUCompute(cpass, FFT_N/16, FFT_N/16, 1)
			sdl.EndGPUComputePass(cpass)

			// 1b. Horizontal 256-wide Stockham 1D IFFT -> fft_tmp0, fft_tmp1
			rw_tmp := [2]sdl.GPUStorageTextureReadWriteBinding{
				{texture = g.fft_tmp0, cycle = false},
				{texture = g.fft_tmp1, cycle = false},
			}
			ro_spec := [2]^sdl.GPUTexture{g.fft_spec0, g.fft_spec1}
			cpass = sdl.BeginGPUComputePass(cmd, &rw_tmp[0], 2, nil, 0)
			sdl.BindGPUComputePipeline(cpass, g.cs_fft_horiz)
			sdl.BindGPUComputeStorageTextures(cpass, 0, &ro_spec[0], 2)
			sdl.DispatchGPUCompute(cpass, 1, FFT_N, 1)
			sdl.EndGPUComputePass(cpass)

			// 1c. Vertical 256-wide Stockham 1D IFFT -> layer k of fft_disp & fft_grad
			rw_out := [2]sdl.GPUStorageTextureReadWriteBinding{
				{texture = g.fft_disp, layer = u32(k), cycle = false},
				{texture = g.fft_grad, layer = u32(k), cycle = false},
			}
			ro_tmp := [2]^sdl.GPUTexture{g.fft_tmp0, g.fft_tmp1}
			cpass = sdl.BeginGPUComputePass(cmd, &rw_out[0], 2, nil, 0)
			sdl.BindGPUComputePipeline(cpass, g.cs_fft_vert)
			sdl.BindGPUComputeStorageTextures(cpass, 0, &ro_tmp[0], 2)
			sdl.PushGPUComputeUniformData(cmd, 0, &fu, size_of(fu))
			sdl.DispatchGPUCompute(cpass, 1, FFT_N, 1)
			sdl.EndGPUComputePass(cpass)
		}
		g.fft_ready = true
		g.fft_last_t = phases.fft_t
	}

	// 2 & 3. 512x512 (0.25 m/cell) local ripple PDE + advected foam/turbidity/wetness.
	new_origin := [2]i32{
		(i32(math.floor(v.focus.x)) - 64) & ~i32(3),
		(i32(math.floor(v.focus.z)) - 64) & ~i32(3),
	}
	if !g.ripple_inited || v.dt > 0 || new_origin != g.ripple_origin || impulse_count > 0 {
		shift := [2]f32{f32(new_origin.x - g.ripple_origin.x)*4, f32(new_origin.y - g.ripple_origin.y)*4} if g.ripple_inited else [2]f32{}
		rain := smoothstep(0.72, 0.96, cover)
		ru := Ripple_U{
			origin_shift = {f32(new_origin.x), f32(new_origin.y), shift.x, shift.y},
			params       = {v.dt if v.dt > 0 else f32(1.0/60.0), rain, phases.fall_t, f32(impulse_count)},
			eye_mod      = {f32(new_origin.x & 1023), f32(new_origin.y & 1023), swell_dir.x, swell_dir.y},
		}

		// Ripple step: read g.ripple[idx], write g.ripple[1 - idx] (cycle = false!).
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
		sdl.PushGPUComputeUniformData(cmd, 0, &ru, size_of(ru))
		sdl.DispatchGPUCompute(cpass, RIPPLE_N/16, RIPPLE_N/16, 1)
		sdl.EndGPUComputePass(cpass)
		g.ripple_idx = next_rip

		// Secondary advection: read g.secondary[idx] + ripple[cur], write g.secondary[1 - idx] (cycle = false!).
		next_sec := 1 - g.sec_idx
		rw_sec := sdl.GPUStorageTextureReadWriteBinding{texture = g.secondary[next_sec], cycle = false}
		sec_samplers := [5]sdl.GPUTextureSamplerBinding{
			{g.secondary[g.sec_idx], g.clamp_nomip},
			{g.water_floor, g.nearest},
			{g.water_dyn, g.nearest},
			{g.water_flags, g.nearest},
			{g.ripple[g.ripple_idx], g.clamp_nomip},
		}
		cpass = sdl.BeginGPUComputePass(cmd, &rw_sec, 1, nil, 0)
		sdl.BindGPUComputePipeline(cpass, g.cs_secondary_advect)
		sdl.BindGPUComputeSamplers(cpass, 0, &sec_samplers[0], 5)
		sdl.PushGPUComputeUniformData(cmd, 0, &ru, size_of(ru))
		sdl.DispatchGPUCompute(cpass, RIPPLE_N/16, RIPPLE_N/16, 1)
		sdl.EndGPUComputePass(cpass)
		g.sec_idx = next_sec

		g.ripple_origin = new_origin
		g.ripple_inited = true
	}

	// 4. 16K GPU ballistic waterfall spray & plunge mist particles.
	if emitter_count > 0 || g.mist_inited {
		iters := 12 if (!g.mist_inited && emitter_count > 0) else (1 if v.dt > 0 else 0)
		step_dt := f32(0.12) if (!g.mist_inited && emitter_count > 0) else v.dt
		if iters > 0 {
			wind_vel := swell_dir * SKY.wind
			spray_samplers := [2]sdl.GPUTextureSamplerBinding{
				{g.water_floor, g.nearest},
				{g.water_dyn, g.nearest},
			}
			rw_part := sdl.GPUStorageBufferReadWriteBinding{buffer = g.particles, cycle = false}
			for iter in 0..<iters {
				su := Spray_U{
					origin_dt = {f32(g.mist_origin.x), f32(g.mist_origin.y), 0, step_dt},
					wind_time = {wind_vel.x, wind_vel.y, phases.fall_t, 0},
					counts    = {PARTICLE_MAX, u32(emitter_count), u32(g.frame*17 + iter + 1), 0},
				}
				cpass := sdl.BeginGPUComputePass(cmd, nil, 0, &rw_part, 1)
				sdl.BindGPUComputePipeline(cpass, g.cs_spray_particles)
				sdl.BindGPUComputeSamplers(cpass, 0, &spray_samplers[0], 2)
				sdl.BindGPUComputeStorageBuffers(cpass, 0, &g.emitters_buf, 1)
				sdl.PushGPUComputeUniformData(cmd, 0, &su, size_of(su))
				sdl.DispatchGPUCompute(cpass, PARTICLE_MAX/64, 1, 1)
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
	if ODIN_OS != .Linux && video == nil && !sdl.WaitAndAcquireGPUSwapchainTexture(cmd, g.window, &swap, &sw, &sh) do swap = nil
	g.waited = f64(sdl.GetPerformanceCounter() - wait_from)/f64(sdl.GetPerformanceFrequency())
	if swap == nil {
		if shot == "" && !g.unseen {
			_ = sdl.SubmitGPUCommandBuffer(cmd)
			sdl.Delay(16)
			return
		}
		pw, ph: i32
		sdl.GetWindowSizeInPixels(g.window, &pw, &ph)
		sw, sh = u32(pw), u32(ph)
	}
	resize(g, sw, sh)
	g.quads_drawn, g.plants_drawn, g.water_drawn = 0, 0, 0

	// ---- Phase 1: Gather ALL frame CPU->GPU uploads into ONE single copy pass ----
	cut := v.level < NO_CUT
	cut_i32 := i32(v.level) if cut else max(i32)

	// 1a. Dirty toroidal water tiles + unloaded-slot clears + drowned plants.
	tile_uploads := make([dynamic]Water_Tile_Upload, 0, 64, context.temp_allocator)
	water_collect_gpu_uploads(&w.water, &tile_uploads)

	Clear_Slot :: struct { slot: int, tx, tz: u32 }
	clear_slots := make([dynamic]Clear_Slot, 0, 16, context.temp_allocator)
	for s in 0..<WATER_SLOTS {
		if g.slot_loaded[s] && w.water.chunks[s] == nil {
			tx := u32((s & (WATER_SPAN - 1)) * CHUNK)
			tz := u32((s >> 5) * CHUNK)
			append(&clear_slots, Clear_Slot{s, tx, tz})
			g.slot_loaded[s] = false
		}
	}

	plant_batch := Plant_Upload_Batch{
		items = make([dynamic]Plant_Upload_Item, 0, 16, context.temp_allocator),
		quads = make([dynamic]Quad, 0, 512, context.temp_allocator),
	}
	for &u in tile_uploads {
		s := int(u.slot)
		g.slot_loaded[s] = true
		if c := w.water.chunks[s]; c != nil {
			// Raise calm threshold strictly to >= 5 m across every cell of the chunk.
			calm := u.calm
			if calm {
				for d in u.dyn_data^ do if f32(d[0]) < 5.0 { calm = false; break }
			}
			c.calm = calm
			if w.water.unbuilt[s] {
				w.water.unbuilt[s] = false
				w.water.mask_stale = true
			}
			w.water.stale[s] = false
			plants_collect_dirty(&plant_batch, &w.water, c)
		}
	}
	// Clear any remaining stale flags on dry chunks (no tile upload emitted when unchanged dry).
	for c, s in w.water.chunks {
		if c != nil && (w.water.unbuilt[s] || w.water.stale[s]) {
			if w.water.unbuilt[s] {
				w.water.unbuilt[s] = false
				w.water.mask_stale = true
			}
			w.water.stale[s] = false
			c.calm = false
		}
	}

	// 1b. Sparse active-cut-band underground water override.
	sub_uploads := make([dynamic]Water_Sub_Upload, 0, 8, context.temp_allocator)
	water_collect_sub_uploads(&w.water, f32(v.level) if cut else f32(NO_CUT), &sub_uploads)
	sub_present: [WATER_SLOTS]bool
	for u in sub_uploads do sub_present[u.slot] = true
	clear_subs := make([dynamic]Clear_Slot, 0, 8, context.temp_allocator)
	for s in 0..<WATER_SLOTS {
		if g.slot_has_sub[s] && !sub_present[s] {
			tx := u32((s & (WATER_SPAN - 1)) * CHUNK)
			tz := u32((s >> 5) * CHUNK)
			append(&clear_subs, Clear_Slot{s, tx, tz})
			g.slot_has_sub[s] = false
		} else if sub_present[s] {
			g.slot_has_sub[s] = true
		}
	}

	// 1c. Solid & water cut caps.
	cap_quads := make([dynamic]Quad, 0, 4096, context.temp_allocator)
	water_cap_quads := make([dynamic]Water_Cap_Quad, 0, 2048, context.temp_allocator)
	upload_caps, upload_wcaps := false, false
	if cut {
		upload_caps  = caps_build(g, w, cut_i32, v.bare, &cap_quads)
		upload_wcaps = water_caps_build(g, w, cut_i32, len(tile_uploads) > 0, &water_cap_quads)
	} else {
		g.caps_level = min(i32)
		g.water_caps_level = min(i32)
		clear(&g.cap_list)
		clear(&g.water_cap_list)
	}

	// 1d. Off-thread packed step sheets + parabolic drops + underground sub-quads.
	sheets_src, sheets_orig := water_packed_sheets(&w.water)
	subq_src, subq_orig     := water_packed_sub_quads(&w.water)
	g.sheets_count, g.sheets_origin       = u32(len(sheets_src)), sheets_orig
	g.sub_quads_count, g.sub_quads_origin = u32(len(subq_src)), subq_orig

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
	water_consume_impulses(&w.water, &raw_impulses)
	gpu_impulses := make([]Gpu_Impulse, min(len(raw_impulses), MAX_IMPULSES), context.temp_allocator)
	for imp, i in raw_impulses[:len(gpu_impulses)] {
		gpu_impulses[i] = {
			pos_rad_str = {imp.pos.x, imp.pos.y, imp.radius, imp.strength},
			dir_kind    = {imp.dir.x, imp.dir.y, f32(imp.kind), 0},
		}
	}

	// 1g. Creature + floating debris boxes.
	g.boxes_drawn = min(len(v.boxes), BOX_MAX)

	// ---- Calculate total staging bytes & upload everything in ONE copy pass ----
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

	off_boxes := alloc_stage(&cursor, u32(g.boxes_drawn*size_of(Box)))
	off_caps  := alloc_stage(&cursor, u32(len(cap_quads)*size_of(Quad)) if upload_caps else 0)
	off_wcaps := alloc_stage(&cursor, u32(len(water_cap_quads)*size_of(Water_Cap_Quad)) if upload_wcaps else 0)
	off_sheets := alloc_stage(&cursor, u32(len(sheets_src)*size_of(Water_Quad)))
	off_subq  := alloc_stage(&cursor, u32(len(subq_src)*size_of(Water_Quad)))
	off_live_falls := alloc_stage(&cursor, u32(len(live_falls)*size_of(Water_Quad)))
	off_imp   := alloc_stage(&cursor, u32(len(gpu_impulses)*size_of(Gpu_Impulse)))
	off_emit  := alloc_stage(&cursor, u32(len(emitters)*size_of(Gpu_Spray_Emitter)))
	off_plants := alloc_stage(&cursor, plants_batch_bytes(&plant_batch))
	off_mask  := alloc_stage(&cursor, MASK_BYTES if w.water.mask_stale else 0)

	Tile_Offs :: struct { fl, dyn, flg: u32 }
	tile_offs := make([]Tile_Offs, len(tile_uploads), context.temp_allocator)
	for u, i in tile_uploads {
		if u.floor_dirty do tile_offs[i].fl  = alloc_stage(&cursor, TILE_FL_BYTES)
		if u.dyn_dirty   do tile_offs[i].dyn = alloc_stage(&cursor, TILE_DYN_BYTES)
		if u.dyn_dirty   do tile_offs[i].flg = alloc_stage(&cursor, TILE_FLG_BYTES)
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

	if cursor > 0 || len(plant_batch.items) > 0 {
		if cursor > 0 {
			ensure_staging(g, cursor)
			mapped := cast([^]u8)sdl.MapGPUTransferBuffer(g.dev, g.stage_buf, true)
			if g.boxes_drawn > 0 {
				n := u32(g.boxes_drawn*size_of(Box))
				copy(mapped[off_boxes:off_boxes + n], (cast([^]u8)raw_data(v.boxes))[:n])
			}
			if upload_caps && len(cap_quads) > 0 {
				n := u32(len(cap_quads)*size_of(Quad))
				copy(mapped[off_caps:off_caps + n], (cast([^]u8)raw_data(cap_quads))[:n])
			}
			if upload_wcaps && len(water_cap_quads) > 0 {
				n := u32(len(water_cap_quads)*size_of(Water_Cap_Quad))
				copy(mapped[off_wcaps:off_wcaps + n], (cast([^]u8)raw_data(water_cap_quads))[:n])
			}
			if len(sheets_src) > 0 {
				n := u32(len(sheets_src)*size_of(Water_Quad))
				copy(mapped[off_sheets:off_sheets + n], (cast([^]u8)raw_data(sheets_src))[:n])
			}
			if len(subq_src) > 0 {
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
			if plants_batch_bytes(&plant_batch) > 0 {
				plants_stage_batched(mapped, off_plants, &plant_batch)
			}
			if w.water.mask_stale {
				for c, s in w.water.chunks do mapped[off_mask + u32(s)] = 255 if c != nil && !w.water.unbuilt[s] else 0
			}
			for u, i in tile_uploads {
				if u.floor_dirty do copy(mapped[tile_offs[i].fl:tile_offs[i].fl + TILE_FL_BYTES], slice.to_bytes(u.floor_data^[:]))
				if u.dyn_dirty {
					copy(mapped[tile_offs[i].dyn:tile_offs[i].dyn + TILE_DYN_BYTES], slice.to_bytes(u.dyn_data^[:]))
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
		}

		// Ensure persistent dynamic GPU vertex buffers have enough room.
		if upload_caps && len(cap_quads) > 0       do ensure_gpu_buf(g.dev, &g.caps, &g.caps_room, len(cap_quads), size_of(Quad), {.VERTEX})
		if upload_wcaps && len(water_cap_quads) > 0 do ensure_gpu_buf(g.dev, &g.water_caps, &g.water_caps_room, len(water_cap_quads), size_of(Water_Cap_Quad), {.VERTEX})
		if len(sheets_src) > 0                     do ensure_gpu_buf(g.dev, &g.sheets_buf, &g.sheets_room, len(sheets_src), size_of(Water_Quad), {.VERTEX})
		if len(subq_src) > 0                       do ensure_gpu_buf(g.dev, &g.sub_quads_buf, &g.sub_quads_room, len(subq_src), size_of(Water_Quad), {.VERTEX})
		if len(live_falls) > 0                     do ensure_gpu_buf(g.dev, &g.falls_live_buf, &g.falls_live_room, len(live_falls), size_of(Water_Quad), {.VERTEX})

		// ONE single copy pass for the entire frame!
		copy_pass := sdl.BeginGPUCopyPass(cmd)
		if g.boxes_drawn > 0 {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_boxes}, {g.boxes, 0, u32(g.boxes_drawn*size_of(Box))}, true)
		}
		if upload_caps && len(cap_quads) > 0 {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_caps}, {g.caps, 0, u32(len(cap_quads)*size_of(Quad))}, true)
		}
		if upload_wcaps && len(water_cap_quads) > 0 {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_wcaps}, {g.water_caps, 0, u32(len(water_cap_quads)*size_of(Water_Cap_Quad))}, true)
		}
		if len(sheets_src) > 0 {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_sheets}, {g.sheets_buf, 0, u32(len(sheets_src)*size_of(Water_Quad))}, true)
		}
		if len(subq_src) > 0 {
			sdl.UploadToGPUBuffer(copy_pass, {g.stage_buf, off_subq}, {g.sub_quads_buf, 0, u32(len(subq_src)*size_of(Water_Quad))}, true)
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
		if len(plant_batch.items) > 0 {
			plants_upload_batched(g.dev, copy_pass, g.stage_buf, off_plants, &plant_batch)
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

	// ---- Phase 2: Tier 2 GPU Compute Hydrodynamics ----
	cover, base := weather_at(v.day, v.hour)
	if v.weather.x >= 0 do cover, base = v.weather.x, v.weather.y
	from := math.to_radians(home.region.shape.swell)
	swell_dir := [2]f32{math.sin(f32(from)), -math.cos(f32(from))}
	phases := water_clock_phases(v.clock_seconds)
	run_water_compute(g, cmd, v, phases, swell_dir, cover, len(gpu_impulses), len(emitters))

	// ---- Camera & Frame UBO ----
	tan_y := math.tan(math.to_radians(v.fov)/2)
	tan_x := tan_y*f32(sw)/f32(sh)
	fwd := look_dir(v.yaw, v.pitch)
	right := [3]f32{math.cos(v.yaw), 0, math.sin(v.yaw)}
	up := linalg.cross(right, fwd)
	sun := sun_dir(v.hour, v.day)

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
	f.cam_r = {right.x*tan_x, right.y*tan_x, right.z*tan_x, 0}
	f.cam_u = {up.x*tan_y, up.y*tan_y, up.z*tan_y, 0}
	f.cam_f = {fwd.x, fwd.y, fwd.z, 0}
	f.screen = {f32(sw), f32(sh), 1 if v.crosshair else 0, math.mod(v.day + (v.hour + v.seconds/3600)/24, 365)}
	drift := f64(SKY.wind)*((f64(v.day)*24 + f64(v.hour))*3600 + v.clock_seconds)
	f.cloud = {
		f32(math.mod(v.eye.x + math.sin(from)*drift, 65536)),
		f32(math.mod(v.eye.z - math.cos(from)*drift, 65536)),
		f32(v.eye.x - f64(near.region.origin.x) + near.region.size/2),
		f32(v.eye.z - f64(near.region.origin.y) + near.region.size/2),
	}
	f.weather = {cover, base, SKY.deck, f32(near.region.size)}
	daylight_colours(&f)
	if v.has_target {
		f.target = {f32(f64(v.target.x) - v.eye.x), f32(f64(v.target.y) - v.eye.y), f32(f64(v.target.z) - v.eye.z), 2 if v.above else 1}
	}
	if v.has_mark {
		f.mark = {f32(f64(v.mark[0].x) - v.eye.x), f32(f64(v.mark[0].y) - v.eye.y), f32(f64(v.mark[0].z) - v.eye.z), 1}
		f.mark_size = {f32(v.mark[1].x - v.mark[0].x + 1), f32(v.mark[1].y - v.mark[0].y + 1), f32(v.mark[1].z - v.mark[0].z + 1), 0}
	}
	focus := [3]f32{f32(v.focus.x - v.eye.x), f32(v.focus.y - v.eye.y), f32(v.focus.z - v.eye.z)}
	f.focus = {focus.x, focus.y, focus.z, 1 if v.above else 0}
	f.cut = {f32(v.level - v.eye.y) if cut else NO_CUT, 1 if v.bare else 0, f32(Mat.Birch_Leaves), f32(Mat.Alder_Leaves)}

	// Exact toroidal eye coordinate mod 1024 (drift-free at any world position) & water optics.
	eye_ix, eye_iz := math.floor(v.eye.x), math.floor(v.eye.z)
	eye_mod_x := f32(i32(eye_ix) & (WATER_N - 1)) + f32(v.eye.x - eye_ix)
	eye_mod_z := f32(i32(eye_iz) & (WATER_N - 1)) + f32(v.eye.z - eye_iz)
	sim_rad := f32(RADIUS*CHUNK - 20) if w.finest == 0 else f32(0)
	f.cam_world = {eye_mod_x, eye_mod_z, sim_rad, 16.0}
	f.water_phase = {phases.fft_t, phases.flow_t, phases.fall_t, 1 if v.surf else 0}
	f.gerstner0 = {phases.gerstner[0], phases.gerstner[1], phases.gerstner[2], phases.gerstner[3]}
	f.gerstner1 = {phases.gerstner[4], phases.gerstner[5], phases.gerstner[6], phases.gerstner[7]}
	f.water_win = {f32(v.eye.x - f64(g.ripple_origin.x)), f32(v.eye.z - f64(g.ripple_origin.y)), swell_dir.x, swell_dir.y}
	sub_d, sub_t := water_camera_submerged(&w.water, v.eye)
	if v.above do sub_d = 0   // overhead camera never enters underwater mode
	f.submerged = {sub_d, f32(sub_t), SKY.wind + cover*4.0, smoothstep(0.75, 0.98, cover)}
	for k in Water_Optical_Kind do f.optics[int(k)] = WATER_OPTICS[k]

	// ---- Sun Shadows ----
	light := -sun
	l_right := linalg.normalize(linalg.cross(light, [3]f32{0, 1, 0}))
	l_up := linalg.cross(l_right, light)
	along :: proc(p: [3]f64, axis: [3]f32) -> f64 { return p.x*f64(axis.x) + p.y*f64(axis.y) + p.z*f64(axis.z) }
	eye_lit := [3]f64{along(v.eye, l_right), along(v.eye, l_up), along(v.eye, light)}
	mid_lit := [3]f64{along(v.focus, l_right), along(v.focus, l_up), along(v.focus, light)}
	radius := CASCADE_RADIUS
	redraw := shadow_updates(&g.shadows, {
		eye = v.eye, focus = v.focus, sun = sun, yaw = v.yaw, pitch = v.pitch, tan_x = tan_x, tan_y = tan_y,
		level = v.level, bare = v.bare, meshes = w.meshes, volume = w.volume,
	}, g.frame)
	offset: [4][3]f32
	for r, i in radius {
		if redraw[i] {
			texel := f64(2*r/SHADOW_RES)
			o := eye_lit - {math.floor(mid_lit.x/texel)*texel, math.floor(mid_lit.y/texel)*texel, mid_lit.z}
			offset[i] = {f32(o.x), f32(o.y), f32(o.z)}
			d := 4*r
			g.cascade_vp[i] = {
				l_right.x/r, l_right.y/r, l_right.z/r, offset[i].x/r,
				l_up.x/r, l_up.y/r, l_up.z/r, offset[i].y/r,
				light.x/d, light.y/d, light.z/d, offset[i].z/d + 0.5,
				0, 0, 0, 1,
			}
			g.cascade_eye[i] = v.eye
		}
		f.shadow_vp[i] = g.cascade_vp[i]
		moved := v.eye - g.cascade_eye[i]
		for row in 0..<3 do f.shadow_vp[i][row, 3] += f.shadow_vp[i][row, 0]*f32(moved.x) + f.shadow_vp[i][row, 1]*f32(moved.y) + f.shadow_vp[i][row, 2]*f32(moved.z)
	}
	g.frame += 1

	items := make([dynamic]Item, 0, len(w.chunks), context.temp_allocator)
	lowest := f32(0)
	for key, c in w.chunks {
		if !c.ready || (c.buffer == nil && (key.level != 0 || !w.water.wet[water_slot(key.x, key.z)])) do continue
		if key.level == 0 && f64(c.y_lo) >= v.level do continue
		s := i32(1) << u32(key.level)
		size := f64(CHUNK*s)
		x, z := f32(f64(key.x)*size - v.eye.x), f32(f64(key.z)*size - v.eye.z)
		it := Item{chunk = c, level = key.level, origin = {x, f32(f64(c.y_base) - v.eye.y), z, f32(s)}}
		it.lo = {x, f32(f64(c.y_lo) - v.eye.y), z}
		it.hi = {x + f32(size), f32(f64(c.y_hi) - v.eye.y), z + f32(size)}
		if key.level == 0 {
			it.mask = 1
			if w.water.wet[water_slot(key.x, key.z)] do it.hi.y += 2.0
		} else {
			for q in 0..<4 {
				child := w.chunks[Key{key.level - 1, key.x*2 + i32(q & 1), key.z*2 + i32(q >> 1)}] or_else nil
				if child == nil || !child.ready do it.mask |= 1 << uint(q)
			}
		}
		lowest = min(lowest, it.lo.y)
		if cut && key.level > 0 do it.lo.y, it.hi.y = min(it.lo.y, f.cut.x), min(it.hi.y, f.cut.x)
		it.lo.y -= (max(it.lo.x*it.lo.x, it.hi.x*it.hi.x) + max(it.lo.z*it.lo.z, it.hi.z*it.hi.z))/(2*EARTH)
		append(&items, it)
	}

	g.shadow_layers = 0
	if redraw != {} {
		min_level := CASCADE_MIN_LEVEL
		WIDE :: 1.4
		wide := [4][3]f32{fwd*tan_x*WIDE + right, fwd*tan_x*WIDE - right, fwd*tan_y*WIDE + up, fwd*tan_y*WIDE - up}
		lit_faces: u8
		for a in 0..<3 {
			if sun[a] > 0 do lit_faces |= 1 << uint(2*a)
			if sun[a] < 0 do lit_faces |= 2 << uint(2*a)
		}
		for r, i in radius {
			if !redraw[i] do continue
			g.shadow_layers += 1
			target := sdl.GPUDepthStencilTargetInfo{
				texture = g.shadow, layer = u8(i), clear_depth = 1, load_op = .CLEAR, store_op = .STORE,
				stencil_load_op = .DONT_CARE, stencil_store_op = .DONT_CARE,
			}
			pass := sdl.BeginGPURenderPass(cmd, nil, 0, &target)
			sdl.BindGPUGraphicsPipeline(pass, g.shadow_pipe)
			shadow := Shadow_U{f.shadow_vp[i], f.cut}
			sdl.PushGPUVertexUniformData(cmd, 0, &shadow, size_of(shadow))
			cascade := Caster{r = r, offset = offset[i], l_right = l_right, l_up = l_up, light = light, lowest = lowest, wide = wide}
			for &it in items {
				if it.chunk.buffer == nil || it.level < min_level[i] || f64(it.hi.y) + v.eye.y < SEA_SURFACE - DARK || !shades(cascade, it.lo, it.hi) do continue
				faces: [4]u8
				if it.level == 0 {
					faces = {lit_faces, 0 if v.bare else lit_faces, 0, 0}
				} else {
					for q in 0..<4 {
						lo, hi := quarter_box(&it, q)
						if (it.level == min_level[i] || it.mask & (1 << uint(q)) != 0) && shades(cascade, lo, hi) do faces[q] = lit_faces
					}
				}
				draw_item(g, cmd, pass, &it, faces)
			}
			if min_level[i] == 0 do caps_draw(g, w, cmd, pass, v.eye)
			sdl.EndGPURenderPass(pass)
		}
	}
	g.shadow_quads = g.quads_drawn

	// ---- Half-Size Cloud Layer ----
	lifted := sdl.GPUTextureSamplerBinding{near.lifted, g.linear}
	seen   := sdl.GPUTextureSamplerBinding{g.clouds, g.linear}
	if !v.above {
		sdl.PushGPUFragmentUniformData(cmd, 0, &f, size_of(f))
		to_clouds := sdl.GPUColorTargetInfo{texture = g.clouds, load_op = .DONT_CARE, store_op = .STORE}
		pass := sdl.BeginGPURenderPass(cmd, &to_clouds, 1, nil)
		sdl.BindGPUGraphicsPipeline(pass, g.cloud_pipe)
		sdl.BindGPUFragmentSamplers(pass, 0, &lifted, 1)
		sdl.DrawGPUPrimitives(pass, 3, 1, 0, 0)
		sdl.EndGPURenderPass(pass)
	}

	// ---- Single-Pass Linear HDR 4x MSAA Scene Pass ----
	color := sdl.GPUColorTargetInfo{
		texture = g.color, load_op = .DONT_CARE, store_op = .RESOLVE, resolve_texture = g.scene,
	}
	depth := sdl.GPUDepthStencilTargetInfo{
		texture = g.depth, clear_depth = 0, load_op = .CLEAR, store_op = .DONT_CARE,
		stencil_load_op = .DONT_CARE, stencil_store_op = .DONT_CARE,
	}
	pass := sdl.BeginGPURenderPass(cmd, &color, 1, &depth)
	sdl.PushGPUVertexUniformData(cmd, 0, &f, size_of(f))
	sdl.PushGPUFragmentUniformData(cmd, 0, &f, size_of(f))

	cur_ripple := g.ripple[g.ripple_idx]
	cur_sec    := g.secondary[g.sec_idx]

	// Terrain + solid cut caps
	sdl.BindGPUGraphicsPipeline(pass, g.terrain)
	terrain_bindings := [12]sdl.GPUTextureSamplerBinding{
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
	}
	sdl.BindGPUFragmentSamplers(pass, 0, &terrain_bindings[0], 12)
	planes := [4][3]f32{fwd*tan_x + right, fwd*tan_x - right, fwd*tan_y + up, fwd*tan_y - up}
	lacy := make([dynamic]^Item, context.temp_allocator)
	for &it in items {
		if outside(planes, it.lo, it.hi) do continue
		it.seen = true
		if it.chunk.buffer == nil do continue
		it.near = linalg.length(linalg.clamp([2]f32{0, 0}, it.lo.xz, it.hi.xz))
		faces: [4]u8
		if it.level == 0 {
			toward := facing_eye(it.lo, it.hi)
			if v.above do faces = {toward, 0 if v.bare else toward, 0, 0}
			else {
				faces = {toward, 0 if it.near < LEAF_FAR else toward, 0, 0}
				if it.near < LEAF_FAR do append(&lacy, &it)
			}
		} else {
			for q in 0..<4 {
				lo, hi := quarter_box(&it, q)
				if it.mask & (1 << uint(q)) != 0 && !outside(planes, lo, hi) do faces[q] = facing_eye(lo, hi)
			}
		}
		draw_item(g, cmd, pass, &it, faces)
	}
	caps_draw(g, w, cmd, pass, v.eye)

	// Near leaves (alpha-to-coverage)
	sdl.BindGPUGraphicsPipeline(pass, g.leaf)
	sdl.BindGPUFragmentSamplers(pass, 0, &terrain_bindings[0], 12)
	slice.sort_by(lacy[:], proc(a, b: ^Item) -> bool { return a.near < b.near })
	for it in lacy do for part in 1..=2 {
		faces: [4]u8
		faces[part] = 0x3F
		draw_item(g, cmd, pass, it, faces)
	}

	// Ground plants
	sdl.BindGPUGraphicsPipeline(pass, g.plant)
	plant_bindings := [4]sdl.GPUTextureSamplerBinding{{g.shadow, g.shadow_sampler}, {g.plant_pics, g.plant_sampler}, lifted, seen}
	sdl.BindGPUFragmentSamplers(pass, 0, &plant_bindings[0], 4)
	PLANT_FAR := f32(256 if v.above else 190)
	for &it in items {
		if !it.seen || it.chunk.plant_buf == nil do continue
		if near_d := linalg.clamp(focus.xz, it.lo.xz, it.hi.xz) - focus.xz; linalg.length(near_d) > PLANT_FAR do continue
		sdl.PushGPUVertexUniformData(cmd, 1, &it.origin, size_of(it.origin))
		binding := sdl.GPUBufferBinding{buffer = it.chunk.plant_buf}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, 10, it.chunk.plant_count, 0, 0)
		g.plants_drawn += int(it.chunk.plant_count)
	}

	// Creatures & floating debris boxes
	if g.boxes_drawn > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.box)
		box_bindings := [7]sdl.GPUTextureSamplerBinding{
			{g.shadow, g.shadow_sampler}, lifted, seen,
			{g.water_floor, g.nearest}, {g.water_dyn, g.nearest}, {g.water_flags, g.nearest},
			{g.caustic_tex, g.repeat_linear},
		}
		sdl.BindGPUFragmentSamplers(pass, 0, &box_bindings[0], 7)
		binding := sdl.GPUBufferBinding{buffer = g.boxes}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, 14, u32(g.boxes_drawn), 0, 0)
	}

	// Sky
	sdl.BindGPUGraphicsPipeline(pass, g.sky)
	sdl.BindGPUFragmentSamplers(pass, 0, &seen, 1)
	sdl.DrawGPUPrimitives(pass, 3, 1, 0, 0)

	// ---- Split Water Pipelines (strict draw order: pool -> river -> sea -> water_cap -> falls -> mist) ----

	// 1. g.pool: Zero-VB GPU-instanced simulated water quads (depth_write = true, 0 discard!)
	sdl.BindGPUGraphicsPipeline(pass, g.pool)
	pool_vs_bindings := [5]sdl.GPUTextureSamplerBinding{
		{g.water_floor, g.nearest},
		{g.water_dyn, g.nearest},
		{g.water_flags, g.nearest},
		{g.fft_disp, g.repeat_nomip},
		lifted,
	}
	pool_fs_bindings := [10]sdl.GPUTextureSamplerBinding{
		lifted, seen, {g.shadow, g.shadow_sampler},
		{g.wave_atlas, g.repeat_linear}, {g.foam_atlas, g.repeat_linear},
		{g.water_floor, g.nearest},
		{g.fft_disp, g.repeat_nomip}, {g.fft_grad, g.repeat_nomip},
		{cur_ripple, g.clamp_nomip}, {cur_sec, g.clamp_nomip},
	}
	sdl.BindGPUVertexSamplers(pass, 0, &pool_vs_bindings[0], 5)
	sdl.BindGPUFragmentSamplers(pass, 0, &pool_fs_bindings[0], 10)
	for &it in items {
		if it.level != 0 || !it.seen do continue
		slot := water_slot(it.chunk.key.x, it.chunk.key.z)
		if !w.water.wet[slot] do continue
		count := u32(64) if it.chunk.calm else u32(WATER_CELLS)
		origin := [4]f32{it.origin.x, f32(-v.eye.y), it.origin.z, 4 if it.chunk.calm else 1}
		sdl.PushGPUVertexUniformData(cmd, 1, &origin, size_of(origin))
		sdl.DrawGPUPrimitives(pass, 4, count, 0, 0)
		g.water_drawn += int(count)
	}

	// 2. g.river: Far island rivers & lakes (frustum-culled per island, depth_write = true, 0 discard!)
	river_vs_binding := sdl.GPUTextureSamplerBinding{w.water.mask, g.nearest}
	river_fs_bindings := [6]sdl.GPUTextureSamplerBinding{
		lifted, seen, {g.shadow, g.shadow_sampler},
		{g.wave_atlas, g.repeat_linear}, {g.foam_atlas, g.repeat_linear},
		{g.water_floor, g.nearest},
	}
	river_bound := false
	for &island in formed do if island.ribbon != nil && island_visible(&island, planes, v.eye) {
		if !river_bound {
			sdl.BindGPUGraphicsPipeline(pass, g.river)
			sdl.BindGPUVertexSamplers(pass, 0, &river_vs_binding, 1)
			sdl.BindGPUFragmentSamplers(pass, 0, &river_fs_bindings[0], 6)
			river_bound = true
		}
		from_eye := [4]f32{f32(f64(island.region.origin.x) - v.eye.x), f32(-v.eye.y), f32(f64(island.region.origin.y) - v.eye.z), 0}
		sdl.PushGPUVertexUniformData(cmd, 1, &from_eye, size_of(from_eye))
		binding := sdl.GPUBufferBinding{buffer = island.ribbon}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, island.ribbon_count, 1, 0, 0)
	}

	// 3. g.water: Far ocean (depth_write = false, high nearshore ring density, 0 discard!)
	sdl.BindGPUGraphicsPipeline(pass, g.water)
	sea_vs_bindings := [2]sdl.GPUTextureSamplerBinding{{g.fft_disp, g.repeat_nomip}, lifted}
	sea_fs_bindings := [10]sdl.GPUTextureSamplerBinding{
		lifted, seen, {g.shadow, g.shadow_sampler},
		{g.wave_atlas, g.repeat_linear}, {g.foam_atlas, g.repeat_linear},
		{g.water_floor, g.nearest}, {g.water_dyn, g.nearest},
		{g.fft_disp, g.repeat_nomip}, {g.fft_grad, g.repeat_nomip},
		{w.water.mask, g.nearest},
	}
	sdl.BindGPUVertexSamplers(pass, 0, &sea_vs_bindings[0], 2)
	sdl.BindGPUFragmentSamplers(pass, 0, &sea_fs_bindings[0], 10)
	sdl.DrawGPUPrimitives(pass, 4, SEA_GRID*SEA_GRID, 0, 0)

	// 4. g.water_cap: ADR 0007 cut-plane water cross-section caps (depth_write = false)
	if cut && len(g.water_cap_list) > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.water_cap)
		wcap_bindings := [2]sdl.GPUTextureSamplerBinding{lifted, seen}
		sdl.BindGPUFragmentSamplers(pass, 0, &wcap_bindings[0], 2)
		water_caps_draw(g, cmd, pass, v.eye)
	}

	// 5. g.falls: Curved 3D waterfalls, impact foam, step sheets, parabolic drops & underground sub-quads (depth_write = false!)
	falls_fs_bindings := [6]sdl.GPUTextureSamplerBinding{
		lifted, seen, {g.shadow, g.shadow_sampler},
		{g.wave_atlas, g.repeat_linear}, {g.foam_atlas, g.repeat_linear},
		{g.water_floor, g.nearest},
	}
	falls_bound := false
	bind_falls :: proc(g: ^Gpu, pass: ^sdl.GPURenderPass, bindings: ^[6]sdl.GPUTextureSamplerBinding, bound: ^bool) {
		if bound^ do return
		sdl.BindGPUGraphicsPipeline(pass, g.falls)
		sdl.BindGPUFragmentSamplers(pass, 0, &bindings[0], 6)
		bound^ = true
	}
	for &island in formed do if island.falls != nil && island_visible(&island, planes, v.eye) {
		buf, cnt := island.falls, island.falls_count
		if &island == g.falls_live_island {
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

	// 6. g.mist: 16K GPU ballistic spray & rising plunge mist billboards (depth_write = false, strictly AFTER g.falls!)
	if g.mist_inited {
		sdl.BindGPUGraphicsPipeline(pass, g.mist)
		mist_origin := [4]f32{f32(f64(g.mist_origin.x) - v.eye.x), f32(-v.eye.y), f32(f64(g.mist_origin.y) - v.eye.z), 0}
		sdl.PushGPUVertexUniformData(cmd, 1, &mist_origin, size_of(mist_origin))
		sdl.BindGPUVertexStorageBuffers(pass, 0, &g.particles, 1)
		mist_fs_bindings := [4]sdl.GPUTextureSamplerBinding{
			lifted, seen, {g.shadow, g.shadow_sampler}, {g.foam_atlas, g.repeat_linear},
		}
		sdl.BindGPUFragmentSamplers(pass, 0, &mist_fs_bindings[0], 4)
		sdl.DrawGPUPrimitives(pass, 4, PARTICLE_MAX, 0, 0)
	}

	sdl.EndGPURenderPass(pass)
	g.quads_drawn -= g.shadow_quads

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
		wait_from = sdl.GetPerformanceCounter()
		fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
		if g.drawing != nil {
			_ = sdl.WaitForGPUFences(g.dev, true, &g.drawing, 1)
			sdl.ReleaseGPUFence(g.dev, g.drawing)
		}
		g.drawing = fence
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
	raw := make([dynamic]u8, 0, h*(w*3 + 1))
	defer delete(raw)
	for y in 0..<h {
		append(&raw, 0)
		for x in 0..<w {
			p := pixels[(y*w + x)*4:]
			append(&raw, p[2] if bgr else p[0], p[1], p[0] if bgr else p[2])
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
	header[8], header[9] = 8, 2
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
