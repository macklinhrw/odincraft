package main

import "core:os"
import "core:testing"
import sdl "vendor:sdl3"

@(test)
video_capture_defaults :: proc(t: ^testing.T) {
	VIDEO :: "--video=out/options-test/clip.mp4"
	plain := options({VIDEO})
	testing.expect_value(t, plain.video_format, Video_Format.HEVC)
	testing.expect(t, plain.width == 1920 && plain.height == 1080)
	compact := options({"--compact", VIDEO})
	testing.expect_value(t, compact.video_format, plain.video_format)
	testing.expect(t, compact.width == plain.width && compact.height == plain.height)
	custom := options({"--size=1600x900", VIDEO})
	testing.expect(t, custom.width == 1600 && custom.height == 900)
	testing.expect_value(t, options({VIDEO, "--h264"}).video_format, Video_Format.H264)
	testing.expect_value(t, options({"--lossless", VIDEO}).video_format, Video_Format.Lossless)
	still := options({"--shot=out/options-test/shot.png"})
	testing.expect(t, still.width == 1280 && still.height == 720)
}

@(test)
stationary_shadows :: proc(t: ^testing.T) {
	cache: Shadow_Cache
	v := Shadow_View{sun = {0, 1, 0}, level = NO_CUT}
	all := [4]bool{true, true, true, true}
	testing.expect_value(t, shadow_updates(&cache, v, 0), all)
	for frame in 1..=8 do testing.expect_value(t, shadow_updates(&cache, v, frame), [4]bool{})

	// Even a turn without translation changes which casters are in view.
	v.yaw = 1
	testing.expect_value(t, shadow_updates(&cache, v, 9), [4]bool{true, true, false, false})
	testing.expect_value(t, shadow_updates(&cache, v, 10), [4]bool{false, false, true, false})
	testing.expect_value(t, shadow_updates(&cache, v, 11), [4]bool{false, false, false, true})
	testing.expect_value(t, shadow_updates(&cache, v, 12), [4]bool{})

	// Each change before the schedule finishes starts it afresh.
	v.meshes += 1
	testing.expect(t, shadow_updates(&cache, v, 13)[0])
	v.level = 10
	testing.expect(t, shadow_updates(&cache, v, 14)[0])
	v.bare = true
	testing.expect(t, shadow_updates(&cache, v, 15)[0])
	v.volume += 1
	testing.expect(t, shadow_updates(&cache, v, 16)[0])
	v.sun.y = -1
	testing.expect_value(t, shadow_updates(&cache, v, 17), [4]bool{})
	v.sun.y = 1
	testing.expect_value(t, shadow_updates(&cache, v, 18), all)
}

@(test)
sky_and_ground :: proc(t: ^testing.T) {
	f: Frame
	f.sun.y = -0.04
	daylight_colours(&f)
	testing.expect_value(t, f.sunlight.xyz, [3]f32{})
	f.sun.y = 0.14
	daylight_colours(&f)
	testing.expect(t, f.sunlight.x > f.sunlight.z && f.skylight.z > f.skylight.x && f.bounce.x > f.bounce.z)
	clear := f
	f.weather.x = 1
	daylight_colours(&f)
	testing.expect(t, f.sunlight.x < clear.sunlight.x && f.skylight.x > clear.skylight.x)
}

@(test)
light_at_chunk_edge :: proc(t: ^testing.T) {
	// A gravel bank at the corner. Two of the leaves are in the border.
	c: Columns
	for &level in c.water do level = NO_WATER
	k :: P + 1
	c.water[k-1] = 0.8
	forest: [P*P]Forest_Floor
	c.forest = &forest
	c.top[k], c.mat[k] = 1, .Gravel
	forest[k].community = 1 + u8(Community_Kind.Fen)
	forest[k].moss = 11
	c.slope[k] = {152, 130}
	blocks := make([]Mat, P*P*4, context.temp_allocator)
	blocks[k] = .Gravel
	blocks[2*P*P+k+1] = .Stone   // a roof over the east face only
	for d in ([5]int{0, -1, 1, -P, P}) do blocks[3*P*P+k+d] = .Leaves
	faces, plants := make([dynamic]Quad, context.temp_allocator), make([dynamic]Quad, context.temp_allocator)
	outer, _ := mesh_volume(blocks, 4, &c, &faces, &plants, {})
	testing.expect(t, outer > 0)
	top, east := false, false
	for q in faces {
		if q.mat == .Gravel && q.info & 7 == 2 {
			top = true
			testing.expect_value(t, q.slope, c.slope[k])
			testing.expect_value(t, q.growth, u16(11 | PEBBLE_FACE))
			testing.expect_value(t, q.info >> CROWN_SHIFT, u16(5))
			testing.expect(t, q.info & WET_FACE != 0 && q.info & LEAF_FACE == 0)
		}
		if q.mat == .Gravel && q.info & 7 == 0 {
			east = true
			testing.expect_value(t, q.slope, [2]u8{})
		}
		testing.expect(t, q.info & (CAP | HUNG) == 0)
	}
	testing.expect(t, top && east)
}

@(test)
paused_view_settles :: proc(t: ^testing.T) {
	w: World
	cache := Shadow_Cache{day = true}
	testing.expect(t, !settled(&w, &cache))
	cache.current = {true, true, true, true}
	testing.expect(t, settled(&w, &cache))
	w.behind = true
	testing.expect(t, !settled(&w, &cache))
	w.behind = false
	chunk: Chunk
	w.water.chunks[0], w.water.stale[0] = &chunk, true
	testing.expect(t, !settled(&w, &cache))
	w.water.stale[0], w.water.mask_stale = false, true
	testing.expect(t, !settled(&w, &cache))
	w.water.mask_stale = false
	cache = {}   // no sun
	testing.expect(t, settled(&w, &cache))
}

@(test)
movie_camera :: proc(t: ^testing.T) {
	m := Movie{fps = 30, count = 31}
	at := [3]f64{0, 7, 0}
	yaw: f32
	// Neither the wait for water nor the first saved frame moves the eye.
	for frame in -5..=30 {
		m.frame = frame
		movie_move(&m, &at, &yaw, 3, 0)
		if frame <= 0 do testing.expect_value(t, at, [3]f64{0, 7, 0})
	}
	testing.expect(t, abs(at.z + 3) < 1e-6 && at.y == 7)
	for frame in 1..=30 {
		m.frame = frame
		movie_move(&m, &at, &yaw, 0, -90)
	}
	testing.expect(t, abs(yaw + 1.5707963) < 1e-5)
}

@(test)
surf_option_toggle :: proc(t: ^testing.T) {
	def := options({})
	testing.expect(t, !def.surf)
	off := options({"--surf", "--no-surf"})
	testing.expect(t, !off.surf)
	on := options({"--no-surf", "--surf"})
	testing.expect(t, on.surf)
}

@(test)
water_caps_and_meniscus :: proc(t: ^testing.T) {
	// Synthetic 32x32 chunk with a stone basin at y=0..6 and standing water from floor=2 to surface=7.
	w: World
	water_init(&w.water, nil)
	defer water_destroy(&w.water)

	c := new(Chunk)
	defer {
		delete(c.blocks)
		free(c)
	}
	c.key = {0, 0, 0}
	c.ready = true
	c.y_base = 0
	c.h = 10
	c.blocks = make([]Mat, P*P*int(c.h))
	// Stone floor y=0..1 and basin walls at x=3, x=8, z=3, z=8 up to y=7.
	for y in i32(0)..<c.h {
		for z in i32(0)..<P {
			for x in i32(0)..<P {
				wx, wz := x - 1, z - 1
				wall := (wx == 3 || wx == 8 || wz == 3 || wz == 8) && wx >= 3 && wx <= 8 && wz >= 3 && wz <= 8 && y <= 7
				floor_b := y < 2
				c.blocks[int(x) + int(z)*P + int(y)*P*P] = .Stone if (floor_b || wall) else .Air
			}
		}
	}
	w.chunks[c.key] = c
	defer delete(w.chunks)

	b: Built
	b.key = c.key
	b.floor = make([]f32, WATER_CELLS)
	b.hold  = make([]f32, WATER_CELLS)
	b.sea   = make([]bool, WATER_CELLS)
	b.still = make([]bool, WATER_CELLS)
	b.roof  = make([]bool, WATER_CELLS)
	defer {
		delete(b.floor); delete(b.hold); delete(b.sea); delete(b.still); delete(b.roof)
	}
	for z in i32(0)..<CHUNK {
		for x in i32(0)..<CHUNK {
			k := int(z*CHUNK + x)
			in_basin := x >= 4 && x <= 7 && z >= 4 && z <= 7
			b.floor[k] = 2 if in_basin else 8
			b.hold[k]  = 7 if in_basin else NO_WATER
			b.still[k] = in_basin
		}
	}
	water_load(&w.water, c, &b)

	// Cut plane at y=5 slices cleanly through the 5 m deep basin (floor=2, surface=7 -> sub_depth=2).
	// Verify every cell inside the 4x4 basin reports in_water, sub_depth=2, and adjacent solid walls
	// match the GPU zero-VB `vs_water_cap` meniscus logic (`water_floor >= cut_y - 0.01`).
	wet_cells := 0
	saw_north, saw_south, saw_west, saw_east := false, false, false, false
	for z in i32(0)..<CHUNK {
		for x in i32(0)..<CHUNK {
			in_w, sub_d, _, _ := water_at_cut(&w.water, x, z, 5)
			expected := x >= 4 && x <= 7 && z >= 4 && z <= 7
			testing.expect_value(t, in_w, expected)
			if in_w {
				wet_cells += 1
				testing.expect(t, abs(sub_d - 2.0) < 1e-4)
				if b.floor[int(z*CHUNK + x + 1)] >= 4.99 do saw_east = true
				if b.floor[int(z*CHUNK + x - 1)] >= 4.99 do saw_west = true
				if b.floor[int((z + 1)*CHUNK + x)] >= 4.99 do saw_south = true
				if b.floor[int((z - 1)*CHUNK + x)] >= 4.99 do saw_north = true
			}
		}
	}
	testing.expect_value(t, wet_cells, 16)
	testing.expect(t, saw_north && saw_south && saw_west && saw_east)
}

@(test)
gpu_pipelines_and_compute_init :: proc(t: ^testing.T) {
	// Verify all Tier 0-2 graphics pipelines, linear HDR RGBA16F + g.sdr, water optical textures,
	// toroidal 1024^2 textures, and compute pipelines (FFT + ripple + secondary + spray) initialize cleanly.
	when ODIN_OS == .Linux {
		spv_probe := os.exists("build/spirv/cs_fft_vert.spv")
		if !spv_probe do return
		sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "offscreen")
	}
	if !sdl.Init({.VIDEO}) do return
	defer sdl.Quit()

	win := sdl.CreateWindow("OdinCraft Test", 256, 256, {.HIDDEN})
	testing.expect(t, win != nil)
	if win == nil do return
	defer sdl.DestroyWindow(win)

	g: Gpu
	gpu_init(&g, win)
	resize(&g, 256, 256)

	testing.expect(t, g.color != nil && g.scene != nil && g.sdr != nil && g.depth != nil)
	testing.expect(t, g.wave_atlas != nil && g.caustic_tex != nil && g.foam_atlas != nil && g.porosity_lut != nil)
	testing.expect(t, g.water_floor != nil && g.water_dyn != nil && g.water_flags != nil)
	testing.expect(t, g.water_sub_floor != nil && g.water_sub_depth != nil)
	testing.expect(t, g.pool != nil && g.river != nil && g.water != nil && g.water_cap != nil && g.falls != nil && g.mist != nil)
	testing.expect(t, g.cs_fft_spectrum != nil && g.cs_fft_horiz != nil && g.cs_fft_vert != nil)
	testing.expect(t, g.cs_ripple_step != nil && g.cs_secondary_advect != nil && g.cs_spray_particles != nil)

	// Smoke-dispatch all Tier 2 compute kernels (3-cascade FFT + D2->D2_ARRAY copy, 512^2 ripple & secondary) and wait on fence.
	cmd := sdl.AcquireGPUCommandBuffer(g.dev)
	testing.expect(t, cmd != nil)
	v := View{dt = 1.0/60.0, water_steps = 1, surf = true}
	run_water_compute(&g, cmd, v, water_clock_phases(1.0), {0.7071, -0.7071}, 0.25, 0, 0, true)
	origin, rip, sec := g.ripple_origin, g.ripple_idx, g.sec_idx
	v.focus.x = 32
	v.dt, v.water_steps = 0, 0
	run_water_compute(&g, cmd, v, water_clock_phases(1.0), {0.7071, -0.7071}, 0.25, 0, 0, true)
	testing.expect(t, g.ripple_origin == origin && g.ripple_idx == rip && g.sec_idx == sec)
	// Two fixed ticks move the window once and swap each texture twice.
	v.dt, v.water_steps = 2*DT_SUB, 2
	run_water_compute(&g, cmd, v, water_clock_phases(1.0 + 2*DT_SUB), {0.7071, -0.7071}, 0.25, 0, 0, true)
	testing.expect(t, g.ripple_origin.x == origin.x + 32 && g.ripple_idx == rip && g.sec_idx == sec)
	fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
	testing.expect(t, fence != nil)
	if fence != nil {
		testing.expect(t, sdl.WaitForGPUFences(g.dev, true, &fence, 1))
		sdl.ReleaseGPUFence(g.dev, fence)
	}
	testing.expect(t, g.fft_ready && g.ripple_inited)

	delete(g.clear_floor)
	delete(g.clear_dyn)
	delete(g.clear_flags)
	delete(g.clear_sub_depth)
	sdl.DestroyGPUDevice(g.dev)
}
