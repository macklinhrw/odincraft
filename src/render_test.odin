package main

import "core:testing"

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
