package main

import "core:fmt"
import "core:math"
import "core:os"
import sdl "vendor:sdl3"

// A negative frame is preroll. The world runs while the camera holds its start.
Movie :: struct {
	encoder: os.Process,
	input: ^os.File,
	staging: [2]^sdl.GPUTransferBuffer,
	drawing: ^sdl.GPUFence,
	pending: ^sdl.GPUTransferBuffer,   // nil while loading and during preroll
	width, height: u32,
	fps, frame, count: int,
	started: bool,
}

movie_start :: proc(opt: Options, g: ^Gpu) -> Movie {
	width, height: i32
	sdl.GetWindowSizeInPixels(g.window, &width, &height)
	bgr := g.format == .B8G8R8A8_UNORM
	fps := 60 if opt.pace == 4 else 30
	read, write, err := os.pipe()
	if err != nil {
		fmt.eprintln("video pipe:", err)
		os.exit(1)
	}
	defer os.close(read)
	args := make([dynamic]string, 0, 48)
	defer delete(args)
	append(&args,
		"ffmpeg", "-v", "error", "-n", "-f", "rawvideo",
		"-pixel_format", "bgra" if bgr else "rgba",
		"-video_size", fmt.tprintf("%dx%d", width, height),
		"-framerate", fmt.tprintf("%d", fps), "-i", "pipe:0",
	)
	PAD :: "pad=ceil(iw/2)*2:ceil(ih/2)*2,setsar=1"
	switch opt.video_format {
	case .HEVC:
		// A Retina drawable can be twice the requested dimensions. Scale before chroma subsampling.
		filter := fmt.tprintf("scale=%d:%d:flags=lanczos+accurate_rnd:out_color_matrix=bt709:out_range=tv,format=yuv420p10le,%s", opt.width, opt.height, PAD)
		append(&args, "-vf", filter, "-c:v", "libx265", "-preset", "veryfast", "-crf", "23",
		       "-x265-params", "log-level=error:aq-mode=3:no-sao=1", "-tag:v", "hvc1",
		       "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709")
	case .Lossless:
		// RGB needs no chroma subsampling or padding, even at odd sizes.
		append(&args, "-vf", "setsar=1", "-c:v", "libx264rgb", "-preset", "veryfast", "-crf", "0", "-pix_fmt", "rgb24")
	case .H264:
		append(&args, "-vf", PAD, "-c:v", "libx264", "-preset", "veryfast", "-crf", "16", "-pix_fmt", "yuv420p")
	}
	append(&args, "-movflags", "+faststart", "-f", "mp4", fmt.tprintf("file:%s", opt.video))
	// Pass arguments directly. Never replace an earlier recording.
	encoder, start_err := os.process_start({
		command = args[:],
		stdin = read, stderr = os.stderr,
	})
	if start_err != nil {
		fmt.eprintln("cannot start ffmpeg for --video:", start_err)
		os.exit(1)
	}
	staging: [2]^sdl.GPUTransferBuffer
	for &buffer in staging {
		buffer = sdl.CreateGPUTransferBuffer(g.dev, {usage = .DOWNLOAD, size = u32(width)*u32(height)*4})
		if buffer == nil do fatal("video transfer buffer")
	}
	return {
		encoder = encoder, input = write, staging = staging, width = u32(width), height = u32(height),
		fps = fps, frame = -int(math.round(opt.after*f64(fps))),
		count = max(1, int(math.round(opt.duration*f64(fps)))),
	}
}

movie_move :: proc(m: ^Movie, at: ^[3]f64, yaw: ^f32, speed: f64, sweep: f32) {
	if m.frame <= 0 do return
	yaw^ += math.to_radians(sweep)/f32(m.count - 1)
	at.xz += [2]f64{f64(math.sin(yaw^)), f64(-math.cos(yaw^))}*speed/f64(m.fps)
}

// Submit first so the GPU can draw this frame while FFmpeg receives the previous one.
// Keep the same bound on work in flight during loading, without waiting for a display.
movie_submit :: proc(m: ^Movie, g: ^Gpu, cmd: ^sdl.GPUCommandBuffer) {
	buffer: ^sdl.GPUTransferBuffer
	if m.started && m.frame >= 0 {
		buffer = m.staging[m.frame % 2]
		pass := sdl.BeginGPUCopyPass(cmd)
		sdl.DownloadFromGPUTexture(pass, {texture = g.scene, w = m.width, h = m.height, d = 1}, {transfer_buffer = buffer})
		sdl.EndGPUCopyPass(pass)
	}
	fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
	if fence == nil do fatal("video submission")
	movie_drain(m, g)
	m.drawing, m.pending = fence, buffer
}

movie_drain :: proc(m: ^Movie, g: ^Gpu) {
	if m.drawing == nil do return
	if !sdl.WaitForGPUFences(g.dev, true, &m.drawing, 1) do fatal("video fence")
	sdl.ReleaseGPUFence(g.dev, m.drawing)
	m.drawing = nil
	if m.pending == nil do return
	data := sdl.MapGPUTransferBuffer(g.dev, m.pending, false)
	if data == nil do fatal("video readback")
	pixels := (cast([^]u8)data)[:m.width*m.height*4]
	_, err := os.write(m.input, pixels)
	sdl.UnmapGPUTransferBuffer(g.dev, m.pending)
	m.pending = nil
	if err != nil {
		fmt.eprintln("writing video to FFmpeg:", err)
		os.exit(1)
	}
}

movie_finish :: proc(m: ^Movie, g: ^Gpu) {
	movie_drain(m, g)
	for buffer in m.staging do sdl.ReleaseGPUTransferBuffer(g.dev, buffer)
	os.close(m.input)
	state, err := os.process_wait(m.encoder)
	if err != nil || !state.success || m.frame != m.count {
		fmt.eprintfln("incomplete video (%d/%d frames, FFmpeg exit %d, %v)", m.frame, m.count, state.exit_code, err)
		os.exit(1)
	}
	fmt.printfln("recorded %d frames at %d fps", m.frame, m.fps)
}
