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
import "core:strings"
import sdl "vendor:sdl3"

// Drawing. A frame is: four sun shadow maps, the cloud layer at half size, then terrain, sky (where no terrain is) and water
// into a 4x multisampled target that resolves to the scene texture, then the scene to the
// window. Lighting, clouds, fog and tone mapping live in shaders.metal.

SHADERS    :: #load("shaders.metal", string)
BLOCKS     :: #load("../assets/blocks.png")   // the faces of every block, drawn by tools/blocks.py: a row for each material, its top then its side
PLANTS     :: #load("../assets/plants.png")   // the ground plants' pictures, by tools/blocks.py: a row for each, its lower picture then any upper one
TILE       :: 16
TILE_LEVELS :: 5     // 16, 8, 4, 2, 1. SDL clamps sampling to level zero unless max_lod is set.
SHADOW_RES :: 2048
LEAF_FAR   :: 72     // metres within which leaves are seen through
EARTH      :: 7.4e6  // metres: the world is drawn round (drawn, shaders.metal), on the Earth's radius lengthened for refraction
SEA_GRID   :: 64     // the sea is drawn as this many quads squared, as in shaders.metal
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
                               l_right, l_up: [3]f32, dirty: []Shadow_Dirty_Box) -> (draw: [4]bool) {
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
	abs_r := [3]f64{abs(f64(l_right.x)), abs(f64(l_right.y)), abs(f64(l_right.z))}
	abs_u := [3]f64{abs(f64(l_up.x)), abs(f64(l_up.y)), abs(f64(l_up.z))}
	// Mark only cascades whose ortho shadow square overlaps a newly arrived/evicted/edited chunk.
	if len(dirty) > 0 {
		for i in 0..<4 {
			if !cache.current[i] do continue
			r := f64(radius[i])
			cf := cache.stamps[i].focus
			for b in dirty {
				dx, dy, dz := b.cx - cf.x, b.cy - cf.y, b.cz - cf.z
				pr := abs(dx*f64(l_right.x) + dy*f64(l_right.y) + dz*f64(l_right.z))
				er := b.half_xz*(abs_r.x + abs_r.z) + b.half_y*abs_r.y
				if pr > r + er do continue
				pu := abs(dx*f64(l_up.x) + dy*f64(l_up.y) + dz*f64(l_up.z))
				eu := b.half_xz*(abs_u.x + abs_u.z) + b.half_y*abs_u.y
				if pu > r + eu do continue
				cache.current[i] = false
				break
			}
		}
	}
	urgent: [4]bool
	for i in 0..<4 {
		s := cache.stamps[i]
		r := f64(radius[i])
		if s.level != view.level || s.bare != view.bare || s.tan_x != view.tan_x || s.tan_y != view.tan_y {
			cache.current[i] = false
			urgent[i] = true
			continue
		}
		if linalg.dot(s.sun, view.sun) < 0.9999998 {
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
		if urgent[i] {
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

Gpu :: struct {
	dev:            ^sdl.GPUDevice,
	window:         ^sdl.Window,
	format:         sdl.GPUTextureFormat,
	source:         cstring,
	w, h:           u32,
	color, depth:   ^sdl.GPUTexture,   // multisampled
	scene:          ^sdl.GPUTexture,   // resolved frame
	clouds:         ^sdl.GPUTexture,   // the cloud layer along each line of sight, at half size
	shadow:         ^sdl.GPUTexture,   // one layer per cascade
	shadow_sampler: ^sdl.GPUSampler,
	blocks:         ^sdl.GPUTexture,   // one layer per tile of the atlas
	plant_pics:     ^sdl.GPUTexture,   // the same for the ground plants
	plant_sampler:  ^sdl.GPUSampler,
	block_sampler:  ^sdl.GPUSampler,
	linear:         ^sdl.GPUSampler,
	terrain, depth_pre, leaf, shadow_pipe, sky, water, river, pool, present, plant, cloud_pipe, box: ^sdl.GPUGraphicsPipeline,
	uploads:        Upload_Batch,
	terrain_arena:  Gpu_Arena,
	plant_arena:    Gpu_Arena,
	water_arena:    Gpu_Arena,
	cap_arena:      Gpu_Arena,
	indirect:       ^sdl.GPUBuffer,
	indirect_cap:   int,
	idx_indirect:   ^sdl.GPUBuffer,
	idx_ind_cap:    int,
	quad_indices:   ^sdl.GPUBuffer,
	calm_buf:       ^sdl.GPUBuffer,
	calm_origins:   ^sdl.GPUBuffer,
	calm_cap:       int,
	old_dyn:        [RETIRE_FRAMES][dynamic]^sdl.GPUBuffer,
	dyn_slot:       int,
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
}

// What to draw.
View :: struct {
	eye:        [3]f64,
	yaw, pitch: f32,
	hour:       f32,    // time of day, 0..24, by the sun
	day:        f32,    // of the year, 0 on 1 January
	weather:    [2]f32, // cover and cloud base forced by --weather, where they are 0 or more
	seconds:    f32,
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
	shadow_vp: [4]matrix[4, 4]f32,
	cascade_r, sun, cam, target, cam_r, cam_u, cam_f, screen, cloud, weather, focus, cut, mark, mark_size: [4]f32,
	sunlight, skylight, bounce: [4]f32,
	eye_i: [4]i32,
	eye_f: [4]f32,
	sky_zenith, sky_horizon, sky_misc: [4]f32,
}

// Mirrors `ShadowU` in shaders.metal.
Shadow_U :: struct { vp: matrix[4, 4]f32, cut: [4]f32, eye_i: [4]i32, eye_f: [4]f32 }

Cmd_Range :: struct { first, count: u32 }

// Advance deferred GPU resource retirement rings once per frame.
gpu_tick :: proc(g: ^Gpu) {
	upload_tick(&g.uploads, g.dev)
	arena_tick(&g.terrain_arena, g.dev)
	arena_tick(&g.plant_arena, g.dev)
	arena_tick(&g.water_arena, g.dev)
	arena_tick(&g.cap_arena, g.dev)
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

// Incrementally update cut-cap meshes for level-0 chunks whose cut level, bare mode, or blocks changed.
// Each chunk's slice is 2D greedy-merged along both X and Z and stored in g.cap_arena.
caps_update :: proc(g: ^Gpu, w: ^World, level: i32, bare: bool) {
	was := here
	defer bind(was)
	mats: [CHUNK*CHUNK]Mat
	quads := make([dynamic]Quad, 0, 256, context.temp_allocator)
	for c in w.l0_list {
		if len(c.blocks) == 0 do continue
		if c.cap_level == level && c.cap_bare == bare && c.cap_built == c.cap_ver do continue
		c.cap_level, c.cap_bare, c.cap_built = level, bare, c.cap_ver
		arena_free(&g.cap_arena, c.cap_span)
		c.cap_span, c.cap_count = {}, 0
		ly := level - 1 - c.y_base   // the layer under the level
		if ly >= c.h do continue      // the level passes over everything here
		if ly < 0 {
			sea := !bind_at(f64(c.key.x*CHUNK + CHUNK/2), f64(c.key.z*CHUNK + CHUNK/2))
			if sea {
				q := quad(0, level - c.y_base, 0, CHUNK, CHUNK, 2, .Sand, OPEN, {})
				q.info |= CAP
				c.cap_span = arena_upload(&g.cap_arena, g.dev, &g.uploads, &q, 1, {c.key.x*CHUNK, c.y_base, c.key.z*CHUNK, 1})
				c.cap_count = 1
				continue
			}
			for z in 0..<i32(CHUNK) {
				for x in 0..<i32(CHUNK) {
					k := int(x + 1) + int(z + 1)*P
					m := under_rock(c, k, level - 1, false)
					over := Mat.Air if ly + 1 >= c.h else c.blocks[k + int(ly + 1)*P*P] if ly + 1 >= 0 else Mat.Stone
					if m == .Air || over == .Air || is(over, LEAVES) && !is(m, LEAVES) || bare && is(m, LEAVES) {
						mats[z*CHUNK + x] = .Air
					} else {
						if GRAIN[m] != {} do m = GRAIN[m][0]
						mats[z*CHUNK + x] = m
					}
				}
			}
		} else {
			layer0 := c.blocks[int(ly)*P*P:]
			has_over := ly + 1 < c.h
			layer1 := c.blocks[int(ly + 1)*P*P:] if has_over else nil
			for z in 0..<i32(CHUNK) {
				row_k := int(z + 1)*P + 1
				for x in 0..<i32(CHUNK) {
					m := layer0[row_k + int(x)]
					over := layer1[row_k + int(x)] if has_over else Mat.Air
					if m == .Air || over == .Air || is(over, LEAVES) && !is(m, LEAVES) || bare && is(m, LEAVES) {
						mats[z*CHUNK + x] = .Air
					} else {
						if GRAIN[m] != {} do m = GRAIN[m][0]
						mats[z*CHUNK + x] = m
					}
				}
			}
		}
		clear(&quads)
		for z in 0..<i32(CHUNK) {
			for x := i32(0); x < CHUNK; {
				m := mats[z*CHUNK + x]
				if m == .Air { x += 1; continue }
				rw := i32(1)
				for x + rw < CHUNK && mats[z*CHUNK + x + rw] == m do rw += 1
				rh := i32(1)
				grow_z: for z + rh < CHUNK {
					row := (z + rh)*CHUNK + x
					for dx in 0..<rw do if mats[row + dx] != m do break grow_z
					rh += 1
				}
				for dz in 0..<rh {
					row := (z + dz)*CHUNK + x
					for dx in 0..<rw do mats[row + dx] = .Air
				}
				// FACE_U[2] = +Z (a = rh), FACE_V[2] = +X (b = rw).
				q := quad(x, level - c.y_base, z, rh, rw, 2, m, OPEN, {})
				q.info |= CAP
				append(&quads, q)
				x += rw
			}
		}
		if len(quads) > 0 {
			c.cap_span = arena_upload(&g.cap_arena, g.dev, &g.uploads, raw_data(quads), u32(len(quads)), {c.key.x*CHUNK, c.y_base, c.key.z*CHUNK, 1})
			c.cap_count = u32(len(quads))
		}
	}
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
	vs_uniforms, vs_storage, fs_uniforms, fs_samplers: u32,
	quads:                                bool,   // takes Quad instances
	indexed_quads:                        bool,   // triangle-list indexed vertex-pulled quads
	ribbon:                               bool,   // takes plain positions
	pool:                                 bool,   // takes Water_Quad instances
	boxes:                                bool,   // takes Box instances
	cull:                                 sdl.GPUCullMode,
	color:                                sdl.GPUTextureFormat,   // .INVALID for depth only
	samples:                              sdl.GPUSampleCount,
	depth, depth_write:                   bool,
	compare:                              sdl.GPUCompareOp,       // .INVALID for no depth test
	blend, clamp_depth, no_color_write:   bool,
	coverage:                             bool,   // alpha to coverage, for cut-out pictures
	depth_format:                         sdl.GPUTextureFormat, // defaults to D32_FLOAT
}

make_pipeline :: proc(g: ^Gpu, p: Pipeline) -> ^sdl.GPUGraphicsPipeline {
	shader :: proc(g: ^Gpu, entry: cstring, stage: sdl.GPUShaderStage, uniforms, storage, samplers: u32) -> ^sdl.GPUShader {
		// Linux uses one compiled module per entry (tools/spirv.py).
		info := sdl.GPUShaderCreateInfo{
			entrypoint = entry, format = {.MSL},
			stage = stage, num_samplers = samplers, num_storage_buffers = storage, num_uniform_buffers = uniforms,
		}
		if ODIN_OS == .Linux {
			path := fmt.tprintf("%s/spirv/%s.spv", os.dir(os.args[0]), entry)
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
	vs := shader(g, p.vs, .VERTEX, p.vs_uniforms, p.vs_storage, 0)
	fs := shader(g, p.fs, .FRAGMENT, p.fs_uniforms, 0, p.fs_samplers)
	defer sdl.ReleaseGPUShader(g.dev, vs)
	defer sdl.ReleaseGPUShader(g.dev, fs)

	buffers := [1]sdl.GPUVertexBufferDescription{{slot = 0, pitch = size_of(Quad), input_rate = .INSTANCE}}
	attributes := [8]sdl.GPUVertexAttribute{0 = {location = 0, format = .SHORT4, offset = 0}, 1 = {location = 1, format = .USHORT4, offset = 8}, 2 = {location = 2, format = .USHORT2, offset = 16}}
	targets := [1]sdl.GPUColorTargetDescription{{format = p.color}}
	if p.no_color_write {
		targets[0].blend_state.enable_color_write_mask = true
		targets[0].blend_state.color_write_mask = {}
	}
	if p.blend {
		targets[0].blend_state = {
			enable_blend = true,
			src_color_blendfactor = .SRC_ALPHA, dst_color_blendfactor = .ONE_MINUS_SRC_ALPHA, color_blend_op = .ADD,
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
	if p.quads do info.vertex_input_state = {raw_data(&buffers), 1, raw_data(&attributes), 3}
	if p.ribbon {
		buffers[0] = {slot = 0, pitch = size_of([4]f32), input_rate = .VERTEX}
		attributes[0] = {location = 0, format = .FLOAT4, offset = 0}
		info.vertex_input_state = {raw_data(&buffers), 1, raw_data(&attributes), 1}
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

// An atlas of tiles, each a layer, with smaller copies for the distance, so a far hillside is
// the average of the pixels a near one shows. Near by, pixels stay square.
atlas_layers :: proc(g: ^Gpu, file: []u8, rows: int, wrong: string) -> (tex: ^sdl.GPUTexture) {
	atlas, err := png.load_from_bytes(file, {.alpha_add_if_missing})
	if err != nil || atlas.width != 2*TILE || atlas.height != rows*TILE do fatal(wrong)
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

gpu_init :: proc(g: ^Gpu, window: ^sdl.Window) {
	g.window = window
	if ODIN_OS == .Linux {
		// An offscreen Vulkan device needs no presentation surface or swapchain.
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

	// Depth runs from 1 at the near plane to 0 at infinity, which keeps precision at long range.
	// Opaque terrain runs a depth-only prepass inside the scene pass so occluded hills and
	// forest floors beneath tree crowns never execute fs_terrain or shadow PCF lookups.
	g.depth_pre = make_pipeline(g, {
		vs = "vs_depth", fs = "fs_shadow", vs_uniforms = 1, vs_storage = 2, indexed_quads = true,
		cull = .BACK, color = g.format, no_color_write = true, samples = ._4, depth = true, depth_write = true, compare = .GREATER,
	})
	g.terrain = make_pipeline(g, {
		vs = "vs_terrain", fs = "fs_terrain", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 4, indexed_quads = true,
		cull = .BACK, color = g.format, samples = ._4, depth = true, depth_write = false, compare = .EQUAL,
	})
	// Leaves near by: the terrain's faces with the gaps in their tiles cut out by alpha to coverage, seen from both sides.
	g.leaf = make_pipeline(g, {
		vs = "vs_terrain", fs = "fs_leaf", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 4, indexed_quads = true,
		cull = .NONE, color = g.format, samples = ._4, depth = true, depth_write = true, compare = .GREATER, coverage = true,
	})
	// Ground plants: crossed pictures cut out by alpha to coverage, seen from both sides, casting no shadow.
	g.plant = make_pipeline(g, {
		vs = "vs_plant", fs = "fs_plant", vs_uniforms = 1, vs_storage = 2, fs_uniforms = 1, fs_samplers = 4, indexed_quads = true,
		cull = .NONE, color = g.format, samples = ._4, depth = true, depth_write = true, compare = .GREATER, coverage = true,
	})
	// Creatures: boxes, each a strip of fourteen corners, seen from any side, casting no shadow.
	g.box = make_pipeline(g, {
		vs = "vs_box", fs = "fs_box", vs_uniforms = 1, fs_uniforms = 1, fs_samplers = 3, boxes = true,
		cull = .NONE, color = g.format, samples = ._4, depth = true, depth_write = true, compare = .GREATER,
	})
	g.boxes = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = BOX_MAX*size_of(Box)})
	g.shadow_pipe = make_pipeline(g, {
		vs = "vs_shadow", fs = "fs_shadow", vs_uniforms = 1, vs_storage = 2, indexed_quads = true,
		cull = .BACK, depth = true, depth_write = true, compare = .LESS, clamp_depth = true, depth_format = .D16_UNORM,
	})
	g.sky = make_pipeline(g, {vs = "vs_screen", fs = "fs_sky", fs_uniforms = 1, fs_samplers = 1, color = g.format, samples = ._4, depth = true, compare = .GREATER_OR_EQUAL})   // drawn where the terrain left the depth cleared
	g.water = make_pipeline(g, {
		vs = "vs_water", fs = "fs_water", vs_uniforms = 1, fs_uniforms = 1, fs_samplers = 4,
		color = g.format, samples = ._4, depth = true, compare = .GREATER, blend = true,
	})
	// Simulated water writes depth, so a sheet of falling water is not seen through the pool in front of it.
	g.pool = make_pipeline(g, {
		vs = "vs_pool", fs = "fs_pool", vs_uniforms = 1, vs_storage = 1, fs_uniforms = 1, fs_samplers = 4, pool = true,
		color = g.format, samples = ._4, depth = true, depth_write = true, compare = .GREATER, blend = true,
	})
	g.present = make_pipeline(g, {vs = "vs_screen", fs = "fs_present", fs_uniforms = 1, fs_samplers = 1, color = g.format})
	g.cloud_pipe = make_pipeline(g, {vs = "vs_screen", fs = "fs_clouds", fs_uniforms = 1, fs_samplers = 1, color = .R16G16B16A16_FLOAT})
	// River water writes depth, so where two reaches meet the water is drawn once.
	g.river = make_pipeline(g, {
		vs = "vs_river", fs = "fs_water", vs_uniforms = 2, fs_uniforms = 1, fs_samplers = 4, ribbon = true,
		color = g.format, samples = ._4, depth = true, depth_write = true, compare = .GREATER, blend = true,
	})

	upload_init(&g.uploads, g.dev, 16 << 20)
	arena_init(&g.terrain_arena, g.dev, 65536, QUAD_PAGE, size_of(Quad))
	arena_init(&g.plant_arena, g.dev, 8192, QUAD_PAGE, size_of(Quad))
	arena_init(&g.water_arena, g.dev, 4096, WATER_PAGE, size_of(Water_Quad))
	arena_init(&g.cap_arena, g.dev, 4096, QUAD_PAGE, size_of(Quad))
	g.indirect_cap = 16384
	g.indirect = sdl.CreateGPUBuffer(g.dev, {usage = {.INDIRECT}, size = u32(g.indirect_cap*size_of(sdl.GPUIndirectDrawCommand))})
	g.idx_ind_cap = 16384
	g.idx_indirect = sdl.CreateGPUBuffer(g.dev, {usage = {.INDIRECT}, size = u32(g.idx_ind_cap*size_of(sdl.GPUIndexedIndirectDrawCommand))})
	{
		indices := make([]u32, MAX_INDEXED_QUADS*6, context.temp_allocator)
		for q in u32(0)..<MAX_INDEXED_QUADS {
			v, o := q*4, q*6
			indices[o + 0], indices[o + 1], indices[o + 2] = v + 0, v + 1, v + 2
			indices[o + 3], indices[o + 4], indices[o + 5] = v + 2, v + 1, v + 3
		}
		bytes := u32(len(indices)*size_of(u32))
		g.quad_indices = sdl.CreateGPUBuffer(g.dev, {usage = {.INDEX}, size = bytes})
		upload_buf(&g.uploads, g.quad_indices, 0, raw_data(indices), bytes)
	}
	g.calm_cap = 512
	g.calm_buf = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = u32(g.calm_cap*size_of(Water_Quad))})
	g.calm_origins = sdl.CreateGPUBuffer(g.dev, {usage = {.GRAPHICS_STORAGE_READ}, size = u32(((g.calm_cap + int(WATER_PAGE) - 1)/int(WATER_PAGE))*size_of([4]i32))})
}

// Each island's rivers and the field `lifted`, put on the GPU once it is formed: the ribbon and the
// falls as they are stored, relative to the region's middle, and `lifted` one texel to a cell of
// the land, for the cloud cap. All copies stage into g.uploads for the frame's single copy pass.
islands_upload :: proc(g: ^Gpu, flood: f32) {
	for &f in formed do if f.lifted == nil && is_formed(&f) {
		r, n := &f.rivers, u32(f.land.n)
		ribbon := river_surface(r, flood)
		f.ribbon_count = u32(len(ribbon))
		if len(ribbon) > 0 {
			bytes := u32(len(ribbon)*size_of([4]f32))
			f.ribbon = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = bytes})
			upload_buf(&g.uploads, f.ribbon, 0, raw_data(ribbon), bytes)
		}
		f.falls_count = u32(len(r.falls))
		if len(r.falls) > 0 {
			f.falls_span = arena_upload(&g.water_arena, g.dev, &g.uploads, raw_data(r.falls), u32(len(r.falls)), {f.region.origin.x, 0, f.region.origin.y, 1})
		}
		f.lifted = sdl.CreateGPUTexture(g.dev, {type = .D2, format = .R16_FLOAT, usage = {.SAMPLER}, width = n, height = n, layer_count_or_depth = 1, num_levels = 1})
		lifted := make([]f16, n*n, context.temp_allocator)
		for &v, i in lifted do v = f16(f.land.lifted[i])
		upload_tex(&g.uploads, f.lifted, n, n, raw_data(lifted), u32(len(lifted)*2))
	}
}

resize :: proc(g: ^Gpu, w, h: u32) {
	if w == g.w && h == g.h do return
	for t in ([4]^sdl.GPUTexture{g.color, g.depth, g.scene, g.clouds}) do if t != nil do sdl.ReleaseGPUTexture(g.dev, t)
	g.w, g.h = w, h
	target :: proc(g: ^Gpu, format: sdl.GPUTextureFormat, usage: sdl.GPUTextureUsageFlags, samples: sdl.GPUSampleCount) -> ^sdl.GPUTexture {
		return sdl.CreateGPUTexture(g.dev, {
			type = .D2, format = format, usage = usage, width = g.w, height = g.h,
			layer_count_or_depth = 1, num_levels = 1, sample_count = samples,
		})
	}
	g.color = target(g, g.format, {.COLOR_TARGET}, ._4)
	g.depth = target(g, .D32_FLOAT, {.DEPTH_STENCIL_TARGET}, ._4)
	g.scene = target(g, g.format, {.COLOR_TARGET, .SAMPLER}, ._1)
	g.clouds = sdl.CreateGPUTexture(g.dev, {type = .D2, format = .R16G16B16A16_FLOAT, usage = {.COLOR_TARGET, .SAMPLER}, width = (w + 1)/2, height = (h + 1)/2, layer_count_or_depth = 1, num_levels = 1})
}

// The direction to the sun at an hour of solar time on a day of the year, at the region's latitude:
// x east, y up, z south. The declination is Cooper's (1969). The land's sunlight reads it too.
sun_dir :: proc(hour, day: f32) -> [3]f32 {
	dec := math.to_radians(f32(23.44))*math.sin(2*math.PI*(day - 80)/365)
	h, lat := (hour - 12)*math.PI/12, math.to_radians(f32(region.latitude))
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
emit_part_cmds :: #force_inline proc(cmds: ^[dynamic]sdl.GPUIndexedIndirectDrawCommand, base: u32, rpart: ^[6][2]u32, fm: u8) -> (quads: int) {
	if fm == 0 do return 0
	first, count := u32(0), u32(0)
	for f in 0..<6 {
		r := rpart[f]
		if r[1] == 0 do continue
		if fm & (1 << uint(f)) != 0 {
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
// Quads are stored by part first, then facing (+X to -Z), so contiguous runs merge into
// minimal non-instanced indexed triangle-list commands.
emit_item_cmds :: #force_inline proc(cmds: ^[dynamic]sdl.GPUIndexedIndirectDrawCommand, c: ^Chunk, faces: [4]u8, n_parts := 4) -> (quads: int) {
	base := c.quad_span.start * QUAD_PAGE
	first, count := u32(0), u32(0)
	for p in 0..<n_parts {
		fm := faces[p]
		if fm == 0 {
			if count > 0 {
				emit_indexed_run(cmds, base + first, count)
				quads += int(count)
				count = 0
			}
			continue
		}
		rpart := &c.ranges[p]
		for f in 0..<6 {
			r := rpart[f]
			if r[1] == 0 do continue
			if fm & (1 << uint(f)) != 0 {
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

// The facings of the faces in a box that can be seen from the eye: a face looking +X can be seen only
// from beyond it in X, so where the whole box lies on the far side the culling would throw all of
// them away after shading their corners.
facing_eye :: #force_inline proc(lo, hi: [3]f32) -> (faces: u8) {
	if lo.x < 0 do faces |= 1
	if hi.x > 0 do faces |= 2
	if lo.y < 0 do faces |= 4
	if hi.y > 0 do faces |= 8
	if lo.z < 0 do faces |= 16
	if hi.z > 0 do faces |= 32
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

// A shot and a movie both read the resolved scene before presentation.
render :: proc(g: ^Gpu, w: ^World, v: View, shot := "", video: ^Movie = nil) {
	islands_upload(g, w.flood)
	cmd := sdl.AcquireGPUCommandBuffer(g.dev)
	swap: ^sdl.GPUTexture
	sw, sh: u32
	wait_from := sdl.GetPerformanceCounter()
	if ODIN_OS != .Linux && video == nil && !sdl.WaitAndAcquireGPUSwapchainTexture(cmd, g.window, &swap, &sw, &sh) do swap = nil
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
	if cut do caps_update(g, w, i32(v.level), v.bare)

	// Camera. Positions sent to the GPU are relative to the eye.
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
	// The camera in the cloud field, which drifts downwind from the start island's swell, and on the
	// land's grid of the island nearest, whose `lifted` alone raises a cap.
	cover, base := weather_at(v.day, v.hour)
	if v.weather.x >= 0 do cover, base = v.weather.x, v.weather.y
	from := math.to_radians(home.region.shape.swell)
	drift := f64(SKY.wind)*((f64(v.day)*24 + f64(v.hour))*3600 + f64(v.seconds))
	near := island_near(v.eye.x, v.eye.z)
	f.cloud = {f32(math.mod(v.eye.x + math.sin(from)*drift, 65536)), f32(math.mod(v.eye.z - math.cos(from)*drift, 65536)), f32(v.eye.x - f64(near.region.origin.x) + near.region.size/2), f32(v.eye.z - f64(near.region.origin.y) + near.region.size/2)}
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
	eye_i := [4]i32{i32(math.floor(v.eye.x)), i32(math.floor(v.eye.y)), i32(math.floor(v.eye.z)), 0}
	eye_f := [4]f32{f32(v.eye.x - f64(eye_i.x)), f32(v.eye.y - f64(eye_i.y)), f32(v.eye.z - f64(eye_i.z)), 0}
	f.eye_i, f.eye_f = eye_i, eye_f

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
	}, g.frame, l_right, l_up, w.shadow_dirty[:])
	clear(&w.shadow_dirty)
	offset: [4][3]f32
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
		f.shadow_vp[i] = g.cascade_vp[i]
		moved := v.eye - g.cascade_eye[i]
		for row in 0..<3 do f.shadow_vp[i][row, 3] += f.shadow_vp[i][row, 0]*f32(moved.x) + f.shadow_vp[i][row, 1]*f32(moved.y) + f.shadow_vp[i][row, 2]*f32(moved.z)
	}
	g.frame += 1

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
	need_shadow := redraw != {}
	shadow_min_hi := f32(SEA_SURFACE - DARK - v.eye.y)
	inv_2earth :: f32(1.0 / (2.0 * EARTH))
	vis_raw := make([dynamic]Vis_Item, 0, len(w.cull_list)/2 + 16, context.temp_allocator)
	shadow_items := make([dynamic]Shadow_Item, 0, len(w.cull_list) if need_shadow else 0, context.temp_allocator)
	bin_counts: [32]u32
	lowest := f32(0)
	ex, ey, ez := v.eye.x, v.eye.y, v.eye.z
	cut_x := f.cut.x

	for e, idx in w.cull_list {
		if e.quad_count == 0 do continue
		if e.level == 0 && f64(e.y_lo) >= v.level do continue
		x := f32(f64(e.wx) - ex)
		z := f32(f64(e.wz) - ez)
		sz := f32(e.size)
		lo_y := f32(f64(e.y_lo) - ey)
		hi_y := f32(f64(e.y_hi) - ey)
		lowest = min(lowest, lo_y)
		if cut && e.level > 0 {
			lo_y = min(lo_y, cut_x)
			hi_y = min(hi_y, cut_x)
		}
		x1, z1 := x + sz, z + sz
		mx := max(x*x, x1*x1)
		mz := max(z*z, z1*z1)
		lo := [3]f32{x, lo_y - (mx + mz)*inv_2earth, z}
		hi := [3]f32{x1, hi_y, z1}
		if need_shadow && hi_y >= shadow_min_hi {
			append(&shadow_items, Shadow_Item{idx = u32(idx), lo = lo, hi = hi, level = e.level, mask = e.child_mask})
		}
		if e.level > 0 && e.child_mask == 0 do continue
		fr := classify_frustum(planes, lo, hi)
		if fr == 0 do continue
		cx := clamp(f32(0), lo.x, hi.x)
		cz := clamp(f32(0), lo.z, hi.z)
		nsq := cx*cx + cz*cz
		bin := u8(31 - intrinsics.count_leading_zeros(u32(nsq) | 1))
		bin_counts[bin] += 1
		append(&vis_raw, Vis_Item{idx = u32(idx), lo = lo, hi = hi, near_sq = nsq, level = e.level, mask = e.child_mask, frustum = fr, bin = bin})
	}

	// Build all indirect draw commands upfront so every upload lands in one copy pass and
	// every render pass issues one indirect draw per pipeline.
	idx_cmds := make([dynamic]sdl.GPUIndexedIndirectDrawCommand, 0, 4096, context.temp_allocator)
	cmds := make([dynamic]sdl.GPUIndirectDrawCommand, 0, 512, context.temp_allocator)
	shadow_ranges: [4]Cmd_Range
	shadow_cap_ranges: [4]Cmd_Range
	g.shadow_layers = 0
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
		lit_faces: u8
		if sun.x > 0 do lit_faces |= 1
		if sun.x < 0 do lit_faces |= 2
		if sun.y > 0 do lit_faces |= 4
		if sun.y < 0 do lit_faces |= 8
		if sun.z > 0 do lit_faces |= 16
		if sun.z < 0 do lit_faces |= 32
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
					g.shadow_quads += emit_item_cmds(&idx_cmds, c, faces, 4)
				}
			}
			shadow_ranges[i] = {first, u32(len(idx_cmds)) - first}
			if ml == 0 && cut {
				cfirst := u32(len(idx_cmds))
				for c in w.l0_list {
					if c.cap_count == 0 do continue
					x, z := f32(f64(c.key.x*CHUNK) - ex), f32(f64(c.key.z*CHUNK) - ez)
					lo, hi := [3]f32{x, cut_x - 1, z}, [3]f32{x + CHUNK, cut_x, z + CHUNK}
					if !shades(cascade, lo, hi) do continue
					emit_indexed_run(&idx_cmds, c.cap_span.start*QUAD_PAGE, c.cap_count)
					g.shadow_quads += int(c.cap_count)
				}
				shadow_cap_ranges[i] = {cfirst, u32(len(idx_cmds)) - cfirst}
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

	lacy := make([dynamic]^Chunk, 0, 64, context.temp_allocator)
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
				g.quads_drawn += emit_part_cmds(&idx_cmds, c.quad_span.start*QUAD_PAGE, &c.ranges[0], toward)
				if c.leaf_count > 0 do append(&lacy, c)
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
			g.quads_drawn += emit_item_cmds(&idx_cmds, c, faces, 4)
		}
	}
	terrain_range := Cmd_Range{terrain_first, u32(len(idx_cmds)) - terrain_first}

	scene_cap_range: Cmd_Range
	if cut {
		cfirst := u32(len(idx_cmds))
		for c in w.l0_list {
			if c.cap_count == 0 do continue
			x, z := f32(f64(c.key.x*CHUNK) - ex), f32(f64(c.key.z*CHUNK) - ez)
			lo, hi := [3]f32{x, cut_x - 1, z}, [3]f32{x + CHUNK, cut_x, z + CHUNK}
			lo.y -= (max(lo.x*lo.x, hi.x*hi.x) + max(lo.z*lo.z, hi.z*hi.z))*inv_2earth
			if outside(planes, lo, hi) do continue
			emit_indexed_run(&idx_cmds, c.cap_span.start*QUAD_PAGE, c.cap_count)
			g.quads_drawn += int(c.cap_count)
		}
		scene_cap_range = {cfirst, u32(len(idx_cmds)) - cfirst}
	}

	// Outer + inner leaves are stored contiguously (parts 1 and 2): 1 indirect command per lacy chunk.
	leaf_first := u32(len(idx_cmds))
	for c in lacy {
		emit_indexed_run(&idx_cmds, c.leaf_first, c.leaf_count)
		g.quads_drawn += int(c.leaf_count)
	}
	leaf_range := Cmd_Range{leaf_first, u32(len(idx_cmds)) - leaf_first}

	plant_first := u32(len(idx_cmds))
	PLANT_FAR_SQ := f32(256*256 if v.above else 190*190)
	MAX_INDEXED_PLANTS :: MAX_INDEXED_QUADS/2
	for &it in seen_l0 {
		c := w.ready_list[it.idx]
		if c.plant_count == 0 do continue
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
	plant_range := Cmd_Range{plant_first, u32(len(idx_cmds)) - plant_first}

	// Visible islands for river ribbons and falls.
	vis_islands := make([dynamic]^Formed, 0, len(formed), context.temp_allocator)
	for &isl in formed {
		if isl.ribbon == nil && isl.falls_count == 0 do continue
		half := isl.region.size*0.5
		ox, oz := f64(isl.region.origin.x), f64(isl.region.origin.y)
		lo := [3]f32{f32(ox - half - ex), f32(-100 - ey), f32(oz - half - ez)}
		hi := [3]f32{f32(ox + half - ex), f32(2200 - ey), f32(oz + half - ez)}
		lo.y -= (max(lo.x*lo.x, hi.x*hi.x) + max(lo.z*lo.z, hi.z*hi.z))*inv_2earth
		if !outside(planes, lo, hi) do append(&vis_islands, &isl)
	}

	pool_first := u32(len(cmds))
	calm_quads := make([dynamic]Water_Quad, 0, 128, context.temp_allocator)
	for &it in seen_l0 {
		c := w.ready_list[it.idx]
		if c.calm {
			ox, oz := f32(c.key.x*CHUNK - eye_i.x), f32(c.key.z*CHUNK - eye_i.z)
			append(&calm_quads, Water_Quad{
				{{ox, SEA_SURFACE, oz}, {ox + CHUNK, SEA_SURFACE, oz}, {ox, SEA_SURFACE, oz + CHUNK}, {ox + CHUNK, SEA_SURFACE, oz + CHUNK}},
				{CALM, CALM, CALM, CALM},
			})
			g.water_drawn += 1
		} else if c.water_count > 0 {
			append(&cmds, sdl.GPUIndirectDrawCommand{4, c.water_count, 0, c.water_span.start*WATER_PAGE})
			g.water_drawn += int(c.water_count)
		}
	}
	for isl in vis_islands do if isl.falls_count > 0 {
		append(&cmds, sdl.GPUIndirectDrawCommand{4, isl.falls_count, 0, isl.falls_span.start*WATER_PAGE})
	}
	pool_range := Cmd_Range{pool_first, u32(len(cmds)) - pool_first}

	if len(idx_cmds) > 0 {
		if len(idx_cmds) > g.idx_ind_cap {
			append(&g.old_dyn[g.dyn_slot], g.idx_indirect)
			for g.idx_ind_cap < len(idx_cmds) do g.idx_ind_cap *= 2
			g.idx_indirect = sdl.CreateGPUBuffer(g.dev, {usage = {.INDIRECT}, size = u32(g.idx_ind_cap*size_of(sdl.GPUIndexedIndirectDrawCommand))})
		}
		upload_buf(&g.uploads, g.idx_indirect, 0, raw_data(idx_cmds), u32(len(idx_cmds)*size_of(sdl.GPUIndexedIndirectDrawCommand)), true)
	}
	if len(cmds) > 0 {
		if len(cmds) > g.indirect_cap {
			append(&g.old_dyn[g.dyn_slot], g.indirect)
			for g.indirect_cap < len(cmds) do g.indirect_cap *= 2
			g.indirect = sdl.CreateGPUBuffer(g.dev, {usage = {.INDIRECT}, size = u32(g.indirect_cap*size_of(sdl.GPUIndirectDrawCommand))})
		}
		upload_buf(&g.uploads, g.indirect, 0, raw_data(cmds), u32(len(cmds)*size_of(sdl.GPUIndirectDrawCommand)), true)
	}
	if len(calm_quads) > 0 {
		if len(calm_quads) > g.calm_cap {
			append(&g.old_dyn[g.dyn_slot], g.calm_buf, g.calm_origins)
			for g.calm_cap < len(calm_quads) do g.calm_cap *= 2
			g.calm_buf = sdl.CreateGPUBuffer(g.dev, {usage = {.VERTEX}, size = u32(g.calm_cap*size_of(Water_Quad))})
			g.calm_origins = sdl.CreateGPUBuffer(g.dev, {usage = {.GRAPHICS_STORAGE_READ}, size = u32(((g.calm_cap + int(WATER_PAGE) - 1)/int(WATER_PAGE))*size_of([4]i32))})
		}
		upload_buf(&g.uploads, g.calm_buf, 0, raw_data(calm_quads), u32(len(calm_quads)*size_of(Water_Quad)), true)
		pages := (len(calm_quads) + int(WATER_PAGE) - 1)/int(WATER_PAGE)
		calm_orgs := make([][4]i32, pages, context.temp_allocator)
		for &o in calm_orgs do o = {eye_i.x, 0, eye_i.z, 1}
		upload_buf(&g.uploads, g.calm_origins, 0, raw_data(calm_orgs), u32(pages*size_of([4]i32)), true)
	}

	// Execute all world, water, plant, island, cap, box, calm and indirect uploads in ONE copy pass.
	upload_flush(&g.uploads, g.dev, cmd)

	// Sun shadows.
	idx_bind := sdl.GPUBufferBinding{buffer = g.quad_indices}
	t_sbufs := [2]^sdl.GPUBuffer{g.terrain_arena.buf, g.terrain_arena.origins}
	c_sbufs := [2]^sdl.GPUBuffer{g.cap_arena.buf, g.cap_arena.origins}
	if redraw != {} {
		for i in 0..<4 {
			if !redraw[i] do continue
			target := sdl.GPUDepthStencilTargetInfo {
				texture = g.shadow, layer = u8(i), clear_depth = 1, load_op = .CLEAR, store_op = .STORE,
				stencil_load_op = .DONT_CARE, stencil_store_op = .DONT_CARE,
			}
			pass := sdl.BeginGPURenderPass(cmd, nil, 0, &target)
			sdl.BindGPUGraphicsPipeline(pass, g.shadow_pipe)
			sdl.BindGPUIndexBuffer(pass, idx_bind, ._32BIT)
			shadow := Shadow_U{f.shadow_vp[i], f.cut, eye_i, eye_f}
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

	// The cloud layer along each line of sight, once for the frame at half size: the sky reads it,
	// and so does whatever is seen through the layer (fs_clouds, shaders.metal).
	lifted := sdl.GPUTextureSamplerBinding{near.lifted, g.linear}
	seen := sdl.GPUTextureSamplerBinding{g.clouds, g.linear}
	if !v.above {
		sdl.PushGPUFragmentUniformData(cmd, 0, &f, size_of(f))
		to_clouds := sdl.GPUColorTargetInfo{texture = g.clouds, load_op = .DONT_CARE, store_op = .STORE}
		pass := sdl.BeginGPURenderPass(cmd, &to_clouds, 1, nil)
		sdl.BindGPUGraphicsPipeline(pass, g.cloud_pipe)
		sdl.BindGPUFragmentSamplers(pass, 0, &lifted, 1)
		sdl.DrawGPUPrimitives(pass, 3, 1, 0, 0)
		sdl.EndGPURenderPass(pass)
	}

	// The scene.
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

	terrain_bindings := [4]sdl.GPUTextureSamplerBinding{{g.shadow, g.shadow_sampler}, {g.blocks, g.block_sampler}, lifted, seen}
	if terrain_range.count > 0 || scene_cap_range.count > 0 {
		// Depth-only prepass: fills reversed-Z depth at full raster speed with zero fragment work.
		sdl.BindGPUGraphicsPipeline(pass, g.depth_pre)
		sdl.BindGPUIndexBuffer(pass, idx_bind, ._32BIT)
		if terrain_range.count > 0 {
			sdl.BindGPUVertexStorageBuffers(pass, 0, &t_sbufs[0], 2)
			sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, terrain_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), terrain_range.count)
		}
		if scene_cap_range.count > 0 {
			sdl.BindGPUVertexStorageBuffers(pass, 0, &c_sbufs[0], 2)
			sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, scene_cap_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), scene_cap_range.count)
		}

		// Opaque colour pass: exact 1.0x overdraw via EQUAL depth test.
		sdl.BindGPUGraphicsPipeline(pass, g.terrain)
		sdl.BindGPUFragmentSamplers(pass, 0, &terrain_bindings[0], 4)
		if terrain_range.count > 0 {
			sdl.BindGPUVertexStorageBuffers(pass, 0, &t_sbufs[0], 2)
			sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, terrain_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), terrain_range.count)
		}
		if scene_cap_range.count > 0 {
			sdl.BindGPUVertexStorageBuffers(pass, 0, &c_sbufs[0], 2)
			sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, scene_cap_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), scene_cap_range.count)
		}
	}

	// The leaves of the nearest chunks, seen through and from both sides.
	if leaf_range.count > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.leaf)
		sdl.BindGPUFragmentSamplers(pass, 0, &terrain_bindings[0], 4)
		sdl.BindGPUIndexBuffer(pass, idx_bind, ._32BIT)
		sdl.BindGPUVertexStorageBuffers(pass, 0, &t_sbufs[0], 2)
		sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, leaf_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), leaf_range.count)
	}

	// The ground plants in the nearest chunks, two crossed quads (8 verts, 12 indices, 0 degens).
	if plant_range.count > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.plant)
		plant_bindings := [4]sdl.GPUTextureSamplerBinding{{g.shadow, g.shadow_sampler}, {g.plant_pics, g.plant_sampler}, lifted, seen}
		sdl.BindGPUFragmentSamplers(pass, 0, &plant_bindings[0], 4)
		sdl.BindGPUIndexBuffer(pass, idx_bind, ._32BIT)
		p_sbufs := [2]^sdl.GPUBuffer{g.plant_arena.buf, g.plant_arena.origins}
		sdl.BindGPUVertexStorageBuffers(pass, 0, &p_sbufs[0], 2)
		sdl.DrawGPUIndexedPrimitivesIndirect(pass, g.idx_indirect, plant_range.first*size_of(sdl.GPUIndexedIndirectDrawCommand), plant_range.count)
	}

	if g.boxes_drawn > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.box)
		box_bindings := [3]sdl.GPUTextureSamplerBinding{{g.shadow, g.shadow_sampler}, lifted, seen}
		sdl.BindGPUFragmentSamplers(pass, 0, &box_bindings[0], 3)
		binding := sdl.GPUBufferBinding{buffer = g.boxes}
		sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
		sdl.DrawGPUPrimitives(pass, 14, u32(g.boxes_drawn), 0, 0)
	}

	sdl.BindGPUGraphicsPipeline(pass, g.sky)
	sdl.BindGPUFragmentSamplers(pass, 0, &seen, 1)
	sdl.DrawGPUPrimitives(pass, 3, 1, 0, 0)

	// Water. Near the player it is simulated and drawn chunk by chunk, plus island falls.
	// Beyond that the rivers and the sea are drawn whole, giving way wherever the mask says
	// a chunk has simulated water.
	water_bindings := [4]sdl.GPUTextureSamplerBinding{{w.water.mask, g.linear}, lifted, seen, {g.shadow, g.shadow_sampler}}
	if pool_range.count > 0 || len(calm_quads) > 0 {
		sdl.BindGPUGraphicsPipeline(pass, g.pool)
		sdl.BindGPUFragmentSamplers(pass, 0, &water_bindings[0], 4)
		if pool_range.count > 0 {
			w_vb := sdl.GPUBufferBinding{buffer = g.water_arena.buf}
			w_org := g.water_arena.origins
			sdl.BindGPUVertexBuffers(pass, 0, &w_vb, 1)
			sdl.BindGPUVertexStorageBuffers(pass, 0, &w_org, 1)
			sdl.DrawGPUPrimitivesIndirect(pass, g.indirect, pool_range.first*size_of(sdl.GPUIndirectDrawCommand), pool_range.count)
		}
		if len(calm_quads) > 0 {
			cb := sdl.GPUBufferBinding{buffer = g.calm_buf}
			co := g.calm_origins
			sdl.BindGPUVertexBuffers(pass, 0, &cb, 1)
			sdl.BindGPUVertexStorageBuffers(pass, 0, &co, 1)
			sdl.DrawGPUPrimitives(pass, 4, u32(len(calm_quads)), 0, 0)
		}
	}

	has_ribbons := false
	for isl in vis_islands do if isl.ribbon != nil { has_ribbons = true; break }
	if has_ribbons {
		sdl.BindGPUGraphicsPipeline(pass, g.river)
		sdl.BindGPUFragmentSamplers(pass, 0, &water_bindings[0], 4)
		for isl in vis_islands do if isl.ribbon != nil {
			from_eye := [4]f32{f32(f64(isl.region.origin.x) - v.eye.x), f32(-v.eye.y), f32(f64(isl.region.origin.y) - v.eye.z), 0}
			sdl.PushGPUVertexUniformData(cmd, 1, &from_eye, size_of(from_eye))
			binding := sdl.GPUBufferBinding{buffer = isl.ribbon}
			sdl.BindGPUVertexBuffers(pass, 0, &binding, 1)
			sdl.DrawGPUPrimitives(pass, isl.ribbon_count, 1, 0, 0)
		}
	}

	sdl.BindGPUGraphicsPipeline(pass, g.water)
	sdl.BindGPUFragmentSamplers(pass, 0, &water_bindings[0], 4)
	sdl.DrawGPUPrimitives(pass, 4, SEA_GRID*SEA_GRID, 0, 0)
	sdl.EndGPURenderPass(pass)

	if swap != nil {
		to_window := sdl.GPUColorTargetInfo{texture = swap, load_op = .DONT_CARE, store_op = .STORE}
		pass = sdl.BeginGPURenderPass(cmd, &to_window, 1, nil)
		sdl.BindGPUGraphicsPipeline(pass, g.present)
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
		wait_from = sdl.GetPerformanceCounter()
		fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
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
	staging := sdl.CreateGPUTransferBuffer(g.dev, {usage = .DOWNLOAD, size = sw*sh*4})
	copy_pass := sdl.BeginGPUCopyPass(cmd)
	sdl.DownloadFromGPUTexture(copy_pass, {texture = g.scene, w = sw, h = sh, d = 1}, {transfer_buffer = staging})
	sdl.EndGPUCopyPass(copy_pass)
	fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
	_ = sdl.WaitForGPUFences(g.dev, true, &fence, 1)
	sdl.ReleaseGPUFence(g.dev, fence)
	pixels := (cast([^]u8)sdl.MapGPUTransferBuffer(g.dev, staging, false))[:sw*sh*4]
	write_png(shot, pixels, int(sw), int(sh), g.format == .B8G8R8A8_UNORM)
	sdl.UnmapGPUTransferBuffer(g.dev, staging)
	sdl.ReleaseGPUTransferBuffer(g.dev, staging)
}

// Write four-byte pixels as an RGB PNG. The image data is stored without compression,
// which keeps this to a page of code at the price of large files.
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
