package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import sdl "vendor:sdl3"

// The game: start-up, the frame loop and its input, and the bench report. Command-line options are
// in options.odin; the offline tools they start live beside what they inspect.
//
// The game begins in the view from above, whose own controls are in above.odin. Tab goes down to
// first person at the place under the view's middle, and back up from where the player stands.
//
// Controls in either view
//   Tab              walk / the view from above   Esc      put down the mouse, a mark, then the game
//   P                pause the world              Y        why: say in the terminal what the block
//   [ ]              turn the clock back / forward         under the pointer, or aimed at, is and why
//   \                save a screenshot
//
// Controls in first person
//   click            capture the mouse
//   W A S D          move                     Shift    run, or fly fast
//   Space            jump, or rise            Ctrl     sink (flying)
//   F                walk / fly               1-6      choose the block to place
//   left / right     break / place

// Start on a bank of a large river above the tide, looking downstream across the water,
// with no tree within 6 m and no small one within 3, on gentle ground with nothing in the three
// strides ahead to fill the first view if any bank has that; where every bank is wooded closer,
// with none within 3 m and no small one within 1.5. On an island with no river, where the rain
// sinks into the rock, the same on ground 12 to 30 m over the sea, the nearest the shore first,
// facing down toward it. Found relative to the region's middle, returned in the world.
find_start :: proc() -> (pos: [3]f64, yaw: f32) {
	ox, oz := f64(region.origin.x), f64(region.origin.y)
	spots := rivers.spots
	if len(spots) == 0 {
		spots = make([dynamic]Spot, context.temp_allocator)
		g := land.grid
		for ci in g.order do if c := int(ci); c%g.n%2 == 0 && c/g.n%2 == 0 && g.z[c] >= 12 && g.z[c] <= 30 {
			at := middle_of(g, c)
			append(&spots, Spot{{f32(at.x), g.z[c], f32(at.y)}, math.to_radians(land.facing[c]), {}, -land.inland[c]})
		}
	}
	slice.sort_by(spots[:], proc(a, b: Spot) -> bool { return a.rank > b.rank })
	trees: [dynamic]Tree
	defer delete(trees)
	for clear_of in ([2]f32{6, 3}) do for steep in ([2]f32{0.2, 1e9}) {
		best, left, flow := -1, 10, f32(0)
		for s in spots {
			if s.rank < flow*0.6 && best >= 0 do break
			if s.p.y < 12 || land.slope[land_cell(f64(s.p.x), f64(s.p.z))] > steep do continue
			clear(&trees)
			trees_in(i32(s.p.x) - 6, i32(s.p.z) - 6, i32(s.p.x) + 6, i32(s.p.z) + 6, &trees, true)
			near := false
			for t in trees do near ||= max(abs(f32(t.x) - s.p.x), abs(f32(t.z) - s.p.z)) <= (clear_of if t.form <= .Between else clear_of/2)
			if near do continue
			x, z := math.floor(f64(s.p.x)) + 0.5, math.floor(f64(s.p.z)) + 0.5
			if g := ground(x, z, 1); g.water > g.h do continue   // a bank a lake has drowned
			facing := s.yaw
			if len(rivers.spots) > 0 {
				to_water := s.stream - [2]f32{s.p.x, s.p.z}
				facing = math.atan2(to_water.x + 7*math.sin(s.yaw), 7*math.cos(s.yaw) - to_water.y)
			}
			hidden := false   // nor one where a plant or a rise in the three strides ahead fills the first view
			for d in 1..=3 {
				at: Point
				g, m, com := surface_at(x + f64(d)*math.sin(f64(facing)), z - f64(d)*math.cos(f64(facing)), 1, &at)
				kind, ok := plant_at(&at, m, com)
				hidden ||= g.h > s.p.y + 1.5 || ok && (GROUND_PLANTS[kind].tall || g.h > s.p.y + 0.5)
			}
			if hidden && steep < 1 do continue
			clear_view := 0
			if len(rivers.spots) > 0 {
				if best < 0 do flow = s.rank
				clear_view = visible_stream(s, facing, &trees)
			}
			if clear_view > best {
				pos, yaw = {x + ox, math.round(f64(height_at(x, z, 1))) + 0.1, z + oz}, facing
				best = clear_view
			}
			left -= 1
			if len(rivers.spots) == 0 || best == 9 || left == 0 do break
		}
		if best >= 0 do return
	}
	return {0.5 + ox, math.round(f64(height_at(0.5, 0.5, 1))) + 0.1, 0.5 + oz}, 0
}

visible_stream :: proc(s: Spot, yaw: f32, trees: ^[dynamic]Tree) -> (visible: int) {
	// Project crowns back onto the water at the default 50 degree tilt.
	// Count pieces of the reach visible from above. Prefer the larger
	// river on a tie, and never relax the walking checks for a view.
	clear(trees)
	tx, tz := i32(s.stream.x), i32(s.stream.y)
	trees_in(tx - 32, tz - 32, tx + 32, tz + 32, trees, true)
	dir := [2]f32{math.sin(s.yaw), -math.cos(s.yaw)}
	view := [2]f32{math.sin(yaw), -math.cos(yaw)}
	for i in -4..=4 {
		at := s.stream + dir*f32(3*i)
		if ground(f64(at.x), f64(at.y), 1).water == NO_WATER do continue
		open := true
		for t in trees^ do if t.form <= .Under {
			d := crown_at(t) + view*(0.84*(f32(t.base + t.height) - s.p.y) - 0.5*f32(t.radius)) - at
			if d.x*d.x + d.y*d.y <= f32((t.radius + 1)*(t.radius + 1)) {
				open = false
				break
			}
		}
		if open do visible += 1
	}
	return
}

main :: proc() {
	opt := options(os.args[1:])
	if opt.plates != "" {
		plates_main(opt.plates)
		return
	}
	quiet_init()
	seed = world_seed   // the islands are made from the world's seed
	// A record is drawn first at the start's place, for the swell and any kind asked for, unsaid; the
	// islands near it, the start among them, and the land they lie off are read from the world's
	// history round it (known.odin, archipelago.odin).
	@(static) first: Formed   // static: the bound names keep pointing at it
	first.island, first.region.origin = {origin = opt.origin, size = REFERENCE, seed = world_seed}, opt.origin
	bind(&first)
	quiet = true
	ok := region_init(opt.kind if opt.island == 0 else "")
	quiet = false
	if !ok {
		fmt.eprint("no kind of island named", opt.kind, "; there are:")
		for k in KINDS do fmt.eprint("", k.name)
		fmt.eprintln()
		os.exit(2)
	}
	known_make()
	forced := -1   // --kind= for the start
	if opt.kind != "" && opt.island == 0 do for k, i in KINDS do if k.name == region.kind do forced = i
	archipelago_make(opt.archipelago != "", forced)
	if opt.has_plates_why {
		at := known_point(opt.plates_why.x, opt.plates_why.y)*1000
		plates_why(f64(at.x), f64(at.y))
		return
	}
	if opt.known != "" {
		known_map(opt.known)
		return
	}
	if opt.relief_grid != "" {
		if !opt.has_over {
			fmt.eprintln("--relief-grid needs --over=x,z on the mainland")
			os.exit(2)
		}
		continent_form()
		far_rivers_init()
		// Same cell size and height as the 64 m flight ring, north first.
		grid := make([]f32, 512*512)
		defer delete(grid)
		columns := new(Columns)
		defer free(columns)
		for z in 0..<512 do for x in 0..<512 {
			p := opt.over + [2]f64{f64(x) - 255.5, f64(z) - 255.5}*64
			grid[z*512 + x] = far_column(p.x, p.y, 64, 6, columns, 0)
		}
		if err := os.write_entire_file(opt.relief_grid, slice.to_bytes(grid)); err != nil {
			fmt.eprintfln("cannot write %s (%v)", opt.relief_grid, err)
			os.exit(1)
		}
		return
	}
	if opt.continent != "" || opt.continent_info {
		continent_form()
		fmt.printfln("continent cache: %s", continent_path())
		continent_info()
		if opt.continent != "" do continent_map(opt.continent, opt.overlay)
		return
	}
	if opt.island < 0 || opt.island >= len(archipelago) {
		fmt.eprintfln("no island %d: there are %d near the start, from 0", opt.island, len(archipelago))
		os.exit(2)
	}
	if opt.kind != "" && opt.island != 0 {
		kind := -1
		for k, i in KINDS do if k.name == opt.kind do kind = i
		if kind < 0 {
			fmt.eprint("no kind of island named", opt.kind, "; there are:")
			for k in KINDS do fmt.eprint("", k.name)
			fmt.eprintln()
			os.exit(2)
		}
		archipelago[opt.island].kind = kind
	}
	arrivals_make()
	formed = make([]Formed, len(archipelago))
	for &f, i in formed do f.island = archipelago[i]
	home = &formed[opt.island]
	if opt.archipelago != "" {
		archipelago_map(opt.archipelago)
		return
	}
	// The other islands, nearest the start first: those within `near` km formed side by side beside
	// the start island, before entering, and the rest on three threads of low priority once play has
	// begun. A run that exits once the start island is formed forms only that.
	others := make([dynamic]int)
	apart :: proc(i: int) -> f64 { return math.hypot(f64(formed[i].island.origin.x - home.island.origin.x), f64(formed[i].island.origin.y - home.island.origin.y)) }
	if !opt.survey && opt.map_path == "" && !opt.has_why do for _, i in formed do if &formed[i] != home do append(&others, i)
	slice.sort_by(others[:], proc(a, b: int) -> bool { return apart(a) < apart(b) })
	soon := 0
	for soon < len(others) && apart(others[soon]) <= opt.near*1000 do soon += 1
	early := islands_form(others[:soon], max(os.get_processor_core_count() - 1, 1), .Normal, false)
	gen_init(home)
	bind(home)   // the frame thread reads the start island unless it binds another
	if opt.place != 0 {
		if opt.place < 1 || opt.place > len(places) {
			fmt.eprintfln("no place %d: the island has %d named places", opt.place, len(places))
			os.exit(2)
		}
		c := candidates[places[opt.place - 1].c]
		d := [3]f64{c.at.x, f64(c.top), c.at.y} - c.view
		opt.pos, opt.has_pos, opt.has_look, opt.fly = c.view + {f64(region.origin.x), -EYE, f64(region.origin.y)}, true, true, true
		opt.yaw, opt.pitch = f32(math.to_degrees(math.atan2(d.x, -d.z))), f32(math.to_degrees(math.atan2(d.y, math.hypot(d.x, d.z))))
		fmt.printfln("looking at %s from %.0f, %.0f, %.0f m up, %.1f km off", places[opt.place - 1].name, opt.pos.x, opt.pos.z, c.view.y, math.hypot(d.x, d.z)/1000)
	}
	if opt.survey {
		survey_print()
		return
	}
	if opt.map_path != "" {
		land_map(opt.map_path, opt.overlay)
		return
	}
	if opt.has_why {
		if in_any_island(opt.why.x, opt.why.y) {
			if f := island_at(opt.why.x, opt.why.y); f != nil && is_formed(f) do bind(f)
			why_at(opt.why.x, opt.why.y)
		} else {
			continent_form()
			if tk := tile_key_at(opt.why.x, opt.why.y); tile_has_land(tk.x, tk.y) {
				tiles_warm(opt.why.x, opt.why.y, 0)
				hold := region_acquire_at(opt.why.x, opt.why.y)
				defer region_release(hold)
				if hold.formed != nil {
					bound(hold.formed)
					why_at(opt.why.x, opt.why.y)
					return
				}
			}
			s := continent_ground(opt.why.x, opt.why.y)
			fmt.printfln("at %.0f, %.0f: open ocean / continental shelf (%.1f m, %s)", opt.why.x, opt.why.y, s.h, PROVINCES[s.province].name)
		}
		return
	}
	islands_done(early, others[:soon])
	continent_form()
	far_rivers_init()
	fmt.printfln("continent: %dx%d at %.0f m cells (%s in %.2f s)", continent_world.n, continent_world.n, continent_world.cell, "loaded from cache" if continent_world.from_cache else "formed", continent_world.took)
	if opt.mainland && !opt.has_pos && !opt.has_over {
		if mx, mz, myaw, mok := mainland_start_spot(); mok {
			tiles_warm(mx, mz, 0)   // only this tile can supply the bank
			mpos := [3]f64{mx, math.round(f64(height_in_world(mx, mz, 1))) + 0.1, mz}
			hold := region_acquire_at(mx, mz)
			if hold.formed != nil {
				bound(hold.formed)
				sp, sy := mainland_find_start()
				if sp.x >= region.core_lo.x && sp.x < region.core_hi.x && sp.z >= region.core_lo.y && sp.z < region.core_hi.y {
					mpos, myaw = sp, sy
				}
			}
			bind(home)
			region_release(hold)
			if opt.fly || opt.first || opt.has_look || opt.bench > 0 {
				opt.pos, opt.has_pos = mpos, true
				if !opt.has_look do opt.yaw = math.to_degrees(myaw)
			} else {
				opt.over, opt.has_over = mpos.xz, true
				if !opt.has_turn do opt.turn, opt.has_turn = math.to_degrees(myaw), true
			}
			fmt.printfln("mainland start: %.1f, %.1f, %.1f (facing %.0f°)", mpos.x, mpos.y, mpos.z, math.to_degrees(myaw))
		}
	}
	// Synchronously warm nearby 16 m continental tiles when starting near the mainland (never on
	// offshore islands or high-altitude >5 km overviews), before resolving `--above` ground height.
	if opt.has_pos && !in_any_island(opt.pos.x, opt.pos.z) {
		need_warm := (opt.above && opt.pos.y < 1500) || (!opt.above && opt.pos.y - f64(far_ground(opt.pos.x, opt.pos.z, 16)) < 1500)
		if need_warm {
			tiles_warm(opt.pos.x, opt.pos.z, (RADIUS + 2)*DETAIL_CHUNK)
		}
	} else if opt.has_over && opt.span <= 5000 && !in_any_island(opt.over.x, opt.over.y) {
		tiles_warm(opt.over.x, opt.over.y, (RADIUS + 2)*DETAIL_CHUNK)
	}
	if opt.above && opt.place == 0 do opt.pos.y += f64(height_in_world(opt.pos.x, opt.pos.z, 1))
	// With no day named, the first fair day from the March equinox on: a person looking at the
	// land sees it in sunlight, and pictures taken on different days of work can be compared.
	if !opt.has_day do for c, _ := weather_at(opt.day, opt.hour); c > FAIR && opt.day < 140; c, _ = weather_at(opt.day, opt.hour) do opt.day += 1
	cover, base := weather_at(opt.day, opt.hour)
	daylight: f32
	for h := f32(0.025); h < 24; h += 0.05 do daylight += 0.05 if sun_dir(h, opt.day).y > 0 else 0
	fmt.printfln("sky on day %.0f at %.1f h: the sun %.0f° high at noon, %.1f h of daylight; drawn cover %.2f, cloud base %.0f m%s",
		opt.day, opt.hour, math.to_degrees(math.asin(sun_dir(12, opt.day).y)), daylight, cover, base, ", forced by --weather" if opt.weather.x >= 0 else "")
	// A run that only takes a picture or measures opens no window and takes no focus: it draws
	// unseen, at the size and pace it would have on a display.
	filming := opt.video != ""
	unseen := filming || (opt.shot != "" || opt.bench > 0) && !opt.show
	// A window is opened only for a person: one asked for by --show, or a run started from a terminal.
	// A script or an agent that forgets --shot or --bench is told so, and nothing appears on the owner's screen.
	if !unseen && !opt.show && !os.is_tty(os.stdin) {
		fmt.eprintln("no terminal: this run would open the game's window. Add --shot=file or --bench=seconds to draw unseen, or --show if the owner asked to watch")
		os.exit(2)
	}

	// Set up the initial camera and start world worker threads BEFORE SDL/GPU init so initial
	// home-island chunks and any early neighbour islands build in parallel with Vulkan/Metal setup.
	p := Player{eye = EYE, fly = opt.fly, yaw = math.to_radians(opt.yaw), pitch = math.to_radians(opt.pitch)}
	p.pos = opt.pos
	if !opt.has_pos {
		yaw: f32
		p.pos, yaw = find_start()
		if !opt.has_look do p.yaw = yaw
	}
	// The view from above, over the start facing downstream, unless the options ask for first person.
	afoot := opt.has_pos || opt.has_look || opt.fly || opt.first || opt.bench > 0 && !opt.has_over
	a := Above {
		at = p.pos, yaw = p.yaw, tilt = f32(math.to_radians(clamp(opt.tilt, 0, 90))), span = clamp(opt.span, SPAN_MIN, SPAN_MAX),
		cut = opt.has_cut || opt.cut_ground, level = i32(opt.cut), follow = opt.cut_ground, bare = opt.bare,
	}
	if opt.has_over do a.at, a.yaw = {opt.over.x, 0, opt.over.y}, 0
	if opt.has_turn do a.yaw = math.to_radians(opt.turn)
	init_centre := p.pos + [3]f64{0, p.eye, 0}
	if !afoot {
		a_tmp := a
		ground := ground_top(a_tmp.at.x, a_tmp.at.z)
		if a_tmp.follow do a_tmp.level = ground + HEADROOM
		a_tmp.at.y = f64(min(ground, a_tmp.level) if a_tmp.cut else ground)
		_, _, init_centre = above_camera(&a_tmp, f32(opt.width)/f32(max(opt.height, 1)))
	}
	w := new(World)
	w.flood = flood_pulse(opt.day)
	w.water.coastal_swash_enabled = opt.surf
	world_init(w)
	world_enqueue_initial(w, init_centre)

	when ODIN_OS == .Linux {
		if !unseen {
			fmt.eprintln("The Linux runner requires --shot, --video or --bench without --show")
			os.exit(2)
		}
		sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "offscreen")
	} else {
		if unseen do sdl.SetHint(sdl.HINT_MAC_BACKGROUND_APP, "1")
	}
	if !sdl.Init({.VIDEO}) do fatal("SDL")
	window := sdl.CreateWindow("OdinCraft", opt.width, opt.height, {.RESIZABLE, .HIGH_PIXEL_DENSITY} + ({.HIDDEN} if unseen else {}))
	if window == nil do fatal("window")
	g: Gpu
	gpu_init(&g, window)
	g.unseen = unseen
	g.uncapped = opt.uncapped
	water_init(&w.water, g.dev)
	water_set_flood(&w.water, w.flood)
	w.water.coastal_swash_enabled = opt.surf
	swell_rad := math.to_radians(f32(home.region.shape.swell))
	// Island bearings say where waves come from. Swash, spray and drifting foam travel away from it.
	w.water.swell_dir = {-math.sin(swell_rad), math.cos(swell_rad)}
	creatures_box_spray = false
	tiles_start()

	clock := Clock{speed = 2 if opt.pace == 4 else max(opt.pace - 1, 0), paused = opt.pace == 0}
	// A still can see well beyond the synchronous island radius. Start
	// the late queue too, or a visible ring could wait for it forever.
	late_started := soon >= len(others)
	hour := opt.hour
	place := Mat.Stone
	captured := false

	frequency := f64(sdl.GetPerformanceFrequency())
	last := sdl.GetPerformanceCounter()
	seconds, title_at := 0.0, 0.0
	start := p.pos if afoot else a.at
	intervals: [dynamic]f32   // seconds between frames
	work: [dynamic]f32        // seconds of our own work per frame: everything but the wait for the display
	Drawn :: struct {faces, plants, boxes, water, layers, casters: int}
	drawn: [dynamic]Drawn
	idle_frames, title_from := 0, 0
	last_eye: [3]f64

	movie: Movie
	if filming do movie = movie_start(opt, &g)
	running := true
	for running {
		now := sdl.GetPerformanceCounter()
		dt := f64(now - last)/frequency
		last = now
		seconds += dt
		if !filming do append(&intervals, f32(dt))
		dt = min(dt, 0.1)
		// Let streaming and the shadow maps settle before the first frame.
		if filming do dt = 1/f64(movie.fps) if movie.started else 0

		pw, ph: i32   // the picture's size in pixels, and the window's in the points the pointer is told in
		points: [2]i32
		sdl.GetWindowSizeInPixels(window, &pw, &ph)
		sdl.GetWindowSize(window, &points.x, &points.y)
		aspect := f32(pw)/f32(max(ph, 1))

		break_block, place_block := false, false
		why := false
		shot := ""
		e: sdl.Event
		for sdl.PollEvent(&e) {
			#partial switch e.type {
			case .QUIT:
				running = false
			case .KEY_DOWN:
				level := !afoot && (e.key.scancode == .R || e.key.scancode == .F)   // held, the cut's level goes on moving
				if e.key.repeat && !level do continue
				#partial switch e.key.scancode {
				case .ESCAPE:   // puts down the topmost thing: the mouse, a mark, then the game
					if captured {
						captured = false
						_ = sdl.SetWindowRelativeMouseMode(window, false)
					} else if !afoot && a.marked {
						mark_clear(&a)
					} else {
						running = false
					}
				case .TAB:
					afoot = !afoot
					captured = afoot
					_ = sdl.SetWindowRelativeMouseMode(window, afoot)
					if afoot do walk_down(&a, w, &p, aspect)
					else do walk_up(&a, &p)
				case .P:      clock.paused = !clock.paused
				case .Y:      why = true
				case .BACKSLASH:
					os.make_directory("screenshots")
					shot = fmt.tprintf("screenshots/%d.png", sdl.GetTicksNS()/1e6)
				case .F:
					if afoot do p.fly, p.vel = !p.fly, 0
					else do cut_move(&a, -8 if e.key.mod & sdl.KMOD_SHIFT != {} else -1)
				case .R:
					if !afoot do cut_move(&a, 8 if e.key.mod & sdl.KMOD_SHIFT != {} else 1)
				case ._1..=._6:
					n := int(e.key.scancode) - int(sdl.Scancode._1)
					if afoot do place = Mat(n + int(Mat.Grass))
					else if n < len(SPEEDS) do clock.speed, clock.paused = n, false
				case .SPACE:  if !afoot do clock.paused = !clock.paused
				case .C:      if !afoot do cut_set(&a, !a.cut)
				case .H:      if !afoot do cut_follow(&a, !a.follow)
				case .V:      if !afoot do a.bare = !a.bare
				}
			case .MOUSE_BUTTON_DOWN:
				if !afoot {
					if e.button.button == sdl.BUTTON_LEFT do mark_begin(&a)
				} else if !captured {
					captured = true
					_ = sdl.SetWindowRelativeMouseMode(window, true)
				} else {
					break_block = e.button.button == sdl.BUTTON_LEFT
					place_block = e.button.button == sdl.BUTTON_RIGHT
				}
			case .MOUSE_BUTTON_UP:
				if !afoot && e.button.button == sdl.BUTTON_LEFT && a.marking {
					mark_end(&a)
					lo, hi, blocks, _ := mark_box(&a)
					fmt.printfln("marked %d, %d, %d to %d, %d, %d: %d blocks", lo.x, lo.y, lo.z, hi.x, hi.y, hi.z, blocks)
				}
			case .MOUSE_MOTION:
				if afoot && captured {
					p.yaw += e.motion.xrel*0.0022
					p.pitch = clamp(p.pitch - e.motion.yrel*0.0022, -1.55, 1.55)
				} else if !afoot && a.shown && e.motion.state & sdl.BUTTON_RMASK != {} {   // dragged with the right button, the view turns and tilts
					a.yaw -= e.motion.xrel*0.005
					a.tilt = clamp(a.tilt + e.motion.yrel*0.005, TILT_MIN, math.PI/2)
				} else if !afoot && a.shown && e.motion.state & sdl.BUTTON_MMASK != {} {   // with the middle one, the ground is dragged under the pointer
					per := a.span/f64(max(points.x, 1))   // metres of ground to a point of the window, at the view's middle
					a.at.xz -= ([2]f64{f64(math.cos(a.yaw)), f64(math.sin(a.yaw))}*f64(e.motion.xrel) - [2]f64{f64(math.sin(a.yaw)), f64(-math.cos(a.yaw))}*f64(e.motion.yrel)/f64(math.sin(a.tilt)))*per
				}
			case .MOUSE_WHEEL:
				if !afoot && a.shown do a.span = clamp(a.span*math.pow(0.88, f64(e.wheel.y)), SPAN_MIN, SPAN_MAX)
			}
		}

		key_count: i32
		keys := sdl.GetKeyboardState(&key_count)
		down :: proc(keys: [^]bool, s: sdl.Scancode) -> f32 { return 1 if keys[int(s)] else 0 }
		wish := [3]f32{down(keys, .D) - down(keys, .A), down(keys, .SPACE) - down(keys, .LCTRL), down(keys, .W) - down(keys, .S)}
		hour = math.mod(hour + (down(keys, .RIGHTBRACKET) - down(keys, .LEFTBRACKET))*f32(dt)*3 + 24, 24)

		// The camera: the player's eye, or the view from above, and the point the world streams round.
		eye, centre: [3]f64
		yaw, pitch, fov: f32
		prev_pos := p.pos
		if afoot {
			if filming {
				movie_move(&movie, &p.pos, &p.yaw, opt.speed, opt.sweep)
			} else if opt.bench > 0 && p.fly {
				forward := look_dir(p.yaw, 0)
				p.pos += [3]f64{f64(forward.x), 0, f64(forward.z)}*opt.speed*dt
			} else if opt.bench > 0 {
				player_update(&p, w, dt, {0, 0, 1}, false, true)
			} else {
				player_update(&p, w, dt, wish, wish.y > 0, down(keys, .LSHIFT) > 0)
			}
			eye = p.pos + [3]f64{0, p.eye, 0}
			centre, yaw, pitch, fov = eye, p.yaw, p.pitch, FOV
		} else {
			if filming do movie_move(&movie, &a.at, &a.yaw, opt.speed, opt.sweep)
			if opt.bench > 0 do a.at.xz += [2]f64{f64(math.sin(a.yaw)), f64(-math.cos(a.yaw))}*opt.speed*dt
			pan := [2]f32{down(keys, .RIGHT) - down(keys, .LEFT), down(keys, .UP) - down(keys, .DOWN)}
			above_update(&a, dt, pan, down(keys, .E) - down(keys, .Q), down(keys, .PAGEUP) - down(keys, .PAGEDOWN), down(keys, .MINUS) - down(keys, .EQUALS), down(keys, .LSHIFT) > 0)
			eye, pitch, centre = above_camera(&a, aspect)
			yaw, fov = a.yaw, ABOVE_FOV
		}
		passed := clock_step(&clock, dt)   // the world's time this frame
		// 1-frame-pipelined async SIMD SWE: join previous frame's off-thread batch -> S_read,
		// load/edit chunks cleanly against S_read, then launch next frame's ticks into S_write
		// while creatures_pose + render() read immutable S_read in parallel.
		water_steps := water_begin_frame(&w.water, passed)
		gpu_tick(&g)
		world_update(w, &g, centre)
		if afoot && !p.fly && passed > 0 && dt > 1e-4 {
			vel_xz := [2]f32{f32((p.pos.x - prev_pos.x)/dt), f32((p.pos.z - prev_pos.z)/dt)}
			water_emit_wade_impulse(&w.water, p.pos.xz, vel_xz)
		}

		// The block aimed at in first person, which can be broken and built on; from above, the block
		// under the pointer, picked through the cut, and the box of blocks marked with it.
		hit, before: [3]i32
		aiming: bool
		if afoot {
			if !unseen || opt.shot != "" || why || break_block || place_block {
				hit, before, aiming = raycast(w, eye, look_dir(p.yaw, p.pitch))
				if why do fmt.print(why_words(w, hit if aiming else {i32(math.floor(p.pos.x)), i32(math.floor(p.pos.y)) - 1, i32(math.floor(p.pos.z))}))
			}
		} else if !unseen || opt.shot != "" || opt.has_cursor || opt.cursor_box || why || break_block || place_block {
			pointer := [2]f32{0.5, 0.5}   // in a run with no window, the middle, or where the options put it
			if unseen && opt.has_cursor do pointer = {f32(opt.cursor[0])/f32(pw), f32(opt.cursor[1])/f32(ph)}
			if !unseen {
				mx, my: f32
				_ = sdl.GetMouseState(&mx, &my)
				pointer = {mx/f32(max(points.x, 1)), my/f32(max(points.y, 1))}
			}
			above_point(&a, w, eye, pitch, aspect, pointer)
			hit, before, aiming = a.under.block, a.under.before, a.under.ok && a.shown && (!unseen || opt.has_cursor)
			if opt.cursor_box {
				one := a.under
				above_point(&a, w, eye, pitch, aspect, {f32(opt.cursor[2])/f32(pw), f32(opt.cursor[3])/f32(ph)})
				a.mark, a.marked = {one.block, a.under.block}, one.ok && a.under.ok
				a.under = one
			}
			if why {
				under := a.under
				if !under.ok do under = pick_far(eye, view_ray(yaw, pitch, fov, aspect, pointer), above_level(&a))
				fmt.print(why_words(w, under.block) if under.ok else "nothing under the pointer\n")
			}
		}
		if aiming && break_block do world_set(w, hit.x, hit.y, hit.z, .Air)
		if aiming && place_block {
			// Not inside the player.
			b := [3]f64{f64(before.x), f64(before.y), f64(before.z)}
			clear := b.x + 1 <= p.pos.x - HALF_WIDTH || b.x >= p.pos.x + HALF_WIDTH ||
			         b.z + 1 <= p.pos.z - HALF_WIDTH || b.z >= p.pos.z + HALF_WIDTH ||
			         b.y + 1 <= p.pos.y || b.y >= p.pos.y + BODY
			if clear || p.fly do world_set(w, before.x, before.y, before.z, place)
		}

		// A requested screenshot waits until the world has finished loading (and tile water masks synced).
		backlog := world_backlog(w) + water_backlog(&w.water)
		idle_frames = idle_frames + 1 if backlog == 0 else 0
		if !late_started && (idle_frames > 0 || seconds > 0.5) {
			late_started = true
			islands_form(others[soon:], 3, .Low, true, w.flood)
		}
		if len(opt.digs) > 0 && idle_frames > 3 {
			for b in opt.digs {
				for x in b[0]..=b[3] do for y in b[1]..=b[4] do for z in b[2]..=b[5] do world_set(w, x, y, z, .Air)
			}
			clear(&opt.digs)
			if !filming do opt.after += seconds   // the wait counts from the dig
			idle_frames = 0
		}
		if opt.shot != "" && seconds >= opt.after && (idle_frames > 3 || seconds > opt.after + 120 || opt.bench > 0) {
			shot = opt.shot
			running = false
			if !afoot && opt.has_cursor {   // what the pointer is on, said as the picture is taken
				under := a.under
				if !under.ok do under = pick_far(eye, view_ray(yaw, pitch, fov, aspect, a.pointer), above_level(&a))
				if !under.ok do fmt.println("nothing under the pointer")
				else if opt.why_cursor do fmt.print(why_words(w, under.block))
				else do fmt.printfln("the pointer is on the block at %d, %d, %d m over the sea: %v%s", under.block.x, under.block.z, under.block.y, block_made(w, under.block), "" if under.exact else ", the top of a column of the ground beyond the block volume")
				if lo, hi, blocks, ok := mark_box(&a); ok do fmt.printfln("marked %d, %d, %d to %d, %d, %d: %d blocks", lo.x, lo.y, lo.z, hi.x, hi.y, hi.z, blocks)
			}
		}
		if opt.bench > 0 && seconds > opt.bench do running = false
		// A movie holds the clock still during loading. Let workers fill the view
		// before drawing it, then give the shadow maps their usual settling frames.
		if filming && !movie.started {
			if idle_frames > 3 && settled(w, &g.shadows) {
				movie.started = true
			} else if seconds > 120 {
				fmt.eprintln("video timed out waiting for the world to load")
				break
			} else if world_backlog(w) > 0 {
				gpu_flush_standalone(&g)
				free_all(context.temp_allocator)
				sdl.Delay(1)
				continue
			}
		}

		// Launch next frame's fixed SWE ticks asynchronously onto the worker pool into S_write
		// while creatures_pose and render() read immutable S_read (zero frame-thread water_step stall).
		water_dispatch_async(&w.water, water_steps)

		// The creatures' clock runs from the day and hour; a picture is taken `after` seconds into it, so two
		// runs show the same animals, and two pictures with different `after` show them moved on.
		posed := f64(opt.day)*86400 + f64(hour)*3600 + (opt.after if opt.shot != "" && opt.bench == 0 else clock.seconds)
		// From above the animals are posed round the ground under the view's middle, not round an eye
		// that may stand a kilometre off, and from the eye's height, where no fish takes fright at it.
		near := eye if afoot else [3]f64{a.at.x, eye.y, a.at.z}
		boxes := creatures_pose(near, posed, f32(passed), hour, opt.day, &w.water)
		for &b in boxes do b.centre += {f32(near.x - eye.x), 0, f32(near.z - eye.z)}
		// Render Lagrangian floating debris / supplies via g.box alongside creatures.
		float_items := water_floating_items(&w.water)
		all_boxes: [dynamic]Box
		if len(float_items) > 0 {
			has_float := false
			for it in float_items do if it.active { has_float = true; break }
			if has_float {
				all_boxes = make([dynamic]Box, 0, len(boxes) + 32, context.temp_allocator)
				append(&all_boxes, ..boxes)
				for it in float_items {
					if !it.active do continue
					cy, sy := math.cos(it.yaw), math.sin(it.yaw)
					r := max(it.radius, 0.15)
					len_x := r*1.8 if it.kind == 0 else r
					len_y := max(it.draft*1.3, 0.12)
					top_col := f32(0x7c5838) if it.kind == 0 else f32(0x9b7444)
					bot_col := f32(0x4b3420) if it.kind == 0 else f32(0x634828)
					append(&all_boxes, Box{
						centre = {f32(it.pos.x - eye.x), f32(it.pos.y - eye.y), f32(it.pos.z - eye.z)},
						upper  = top_col,
						x      = {cy*len_x, 0, sy*len_x},
						under  = bot_col,
						y      = {0, len_y, 0},
						wet    = 0,
						z      = {-sy*r, 0, cy*r},
					})
				}
				boxes = all_boxes[:]
			}
		}
		view := View {
			eye = eye, yaw = yaw, pitch = pitch, hour = hour, day = opt.day, weather = opt.weather,
			seconds = f32(clock.seconds), clock_seconds = clock.seconds, dt = f32(passed), water_steps = water_steps, surf = opt.surf,
			target = hit, has_target = aiming, crosshair = shot == "" && !filming, boxes = boxes,
			fov = fov, focus = eye if afoot else a.at, above = !afoot, level = NO_CUT if afoot else above_level(&a), bare = !afoot && a.bare, has_mark = !afoot && a.marked,
		}
		view.mark[0], view.mark[1], _, _ = mark_box(&a)
		render(&g, w, view, shot, &movie if filming else nil)
		if filming && movie.started {
			movie.frame += 1
			if movie.frame >= movie.count do running = false
		}
		if !filming do append(&work, f32(f64(sdl.GetPerformanceCounter() - now)/frequency - g.waited))
		if opt.bench > 0 do append(&drawn, Drawn{g.quads_drawn, g.plants_drawn, g.boxes_drawn, g.water_drawn, g.shadow_layers, g.shadow_quads})

		if !filming && !unseen && seconds - title_at > 0.5 {
			recent := intervals[title_from:]
			at := p.pos if afoot else a.at
			island := island_near(at.x, at.z)
			where_str := "continent"
			if island != nil && off_island(island, at.x, at.z) <= 2000 {
				bound(island)
				near, far := place_near(at.x - f64(region.origin.x), at.z - f64(region.origin.y))
				where_str = fmt.tprintf("island %d   %s", island.island.id, "" if near < 0 else fmt.tprintf("at %s", places[near].name) if far < GATHER else fmt.tprintf("%s %.1f km", places[near].name, far/1000))
			} else if hold := region_acquire_at(at.x, at.z); hold.formed != nil {
				bound(hold.formed)
				near, far := place_near(at.x - f64(region.origin.x), at.z - f64(region.origin.y))
				if near >= 0 do where_str = fmt.tprintf("continent   %s", fmt.tprintf("at %s", places[near].name) if far < GATHER else fmt.tprintf("%s %.1f km", places[near].name, far/1000))
				region_release(hold)
			}
			speeds := SPEEDS
			view := fmt.tprintf("%s%s", "flying" if p.fly else "walking", "" if captured else "   (click to look around)")
			if !afoot {
				view = fmt.tprintf("from above, %.0f m across%s%s", a.span, fmt.tprintf("   cut at %d%s", a.level, ", following the ground" if a.follow else "") if a.cut else "", "   no leaves" if a.bare else "")
				if aiming do view = fmt.tprintf("%s   block %d %d %d %v", view, hit.x, hit.y, hit.z, block_made(w, hit))
			}
			sdl.SetWindowTitle(window, fmt.ctprintf(
				"OdinCraft   %.0f fps   worst %.1f ms   %d k quads   %d loading   %.0f %.0f %.0f   %s   %02d:%02d   %s   %s",
				f64(len(recent))/(seconds - title_at), slice.max(recent)*1000, g.quads_drawn/1000, backlog,
				at.x, at.y, at.z, where_str,
				int(hour), int(hour*60)%60, "paused" if clock.paused else fmt.tprintf("x%.0f", speeds[clock.speed]), view,
			))
			title_at, title_from = seconds, len(intervals)
		}
		free_all(context.temp_allocator)

		// Pause stops the world, never the camera or streaming. Wait only once
		// everything on screen has caught up, including staggered shadows.
		if running && !filming && clock.paused && opt.bench == 0 && opt.shot == "" && shot == "" &&
		   idle_frames > 3 && last_eye == eye && settled(w, &g.shadows) {
			held := false
			for key in keys[:key_count] do if key { held = true; break }
			if !held {
				sleep_from := sdl.GetPerformanceCounter()
				// A nil event stays queued for PollEvent. Background island
				// workers don't post SDL events, so check for them until done.
				if w.islands < len(formed) do _ = sdl.WaitEventTimeout(nil, 250)
				else do _ = sdl.WaitEvent(nil)
				last += sdl.GetPerformanceCounter() - sleep_from
			}
		}
		last_eye = eye
	}

	if filming do movie_finish(&movie, &g)
	if !filming && opt.bench == 0 && opt.shot == "" && len(intervals) > 1 {
		// What the session was like to play, from the afoot frame after entering.
		total, late, worst := f32(0), 0, f32(0)
		for s in intervals[1:] {
			total += s
			late += int(s > 0.0125)
			worst = max(worst, s)
		}
		fmt.printfln("played %.0f s: average %.1f fps, %d frames over 12.5 ms, the worst %.1f ms", total, f32(len(intervals) - 1)/total, late, worst*1000)
	}
	if opt.bench > 0 {
		// Skip the afoot two seconds, while the world around the start is still loading.
		skip, t := 0, f32(0)
		for skip < len(intervals) && t < 2 {
			t += intervals[skip]
			skip += 1
		}
		report :: proc(name: string, samples: []f32) {
			if len(samples) == 0 do return
			slice.sort(samples)
			n := len(samples)
			late := 0
			for s in samples do if s > 0.0125 do late += 1   // more than one and a half refreshes at 120 Hz
			fmt.printfln("%s  frames %d  median %.2f ms  99%% %.2f ms  worst %.2f ms  over 12.5 ms: %d", name, n, samples[n/2]*1000, samples[n*99/100]*1000, samples[n - 1]*1000, late)
		}
		total := f32(0)
		for s in intervals[skip:] do total += s
		if total > 0 do fmt.printfln("average %.1f fps", f32(len(intervals) - skip)/total)
		report("frame interval", intervals[skip:])
		report("our work      ", work[skip:])
		if skip < len(drawn) {
			layers, faces_cast, reused := 0, 0, 0
			for counts in drawn[skip:] {
				layers += counts.layers
				faces_cast += counts.casters
				reused += int(counts.layers == 0)
			}
			fmt.printfln("sun shadows: %d layer updates, %d frames without updates, %.1f k faces/frame", layers, reused, f32(faces_cast)/f32(len(drawn) - skip)/1000)
			mid := skip + (len(drawn) - skip)/2
			slice.sort_by(drawn[skip:], proc(a, b: Drawn) -> bool { return a.faces < b.faces })
			faces := drawn[mid].faces
			slice.sort_by(drawn[skip:], proc(a, b: Drawn) -> bool { return a.boxes < b.boxes })
			boxes, most := drawn[mid].boxes, drawn[len(drawn) - 1].boxes
			slice.sort_by(drawn[skip:], proc(a, b: Drawn) -> bool { return a.water < b.water })
			water := drawn[mid].water
			slice.sort_by(drawn[skip:], proc(a, b: Drawn) -> bool { return a.plants < b.plants })
			fmt.printfln("drawn a frame (median): %d k faces, %d k ground plants, %d k quads of water, %d creatures' boxes (at most %d)", faces/1000, drawn[mid].plants/1000, water/1000, boxes, most)
		}
		fmt.printfln("the world's clock ran %.1f s in %.1f s", clock.seconds, seconds)
		at := p.pos if afoot else a.at
		fmt.printfln("travelled %.0f m to %.1f %.1f %.1f, ground %.1f", math.hypot(at.x - start.x, at.z - start.z), at.x, at.y, at.z, height_in_world(at.x, at.z, 1))
	}
	if opt.has_probe {
		water_join_async(&w.water)
		for z in opt.probe[1]..=opt.probe[3] {
			for x in opt.probe[0]..=opt.probe[2] {
				fl, dp, _, supplied := water_probe(&w.water, x, z)
				fmt.printfln("%d %d: ground %.0f  water %.2f deep%s", x, z, fl, dp, "  supplied" if supplied else "")
			}
		}
	}
	water_destroy(&w.water, g.dev)
	world_destroy(w)
	tiles_stop()
}

// No worker result, edited block, water surface or shadow still waiting
// for another frame. The caller checks the worker and water backlogs.
settled :: proc(w: ^World, shadows: ^Shadow_Cache) -> bool {
	if w.behind || len(w.dirty) != 0 || w.water.mask_stale || tiles_gpu_pending() do return false
	if shadows.day && shadows.current != {true, true, true, true} do return false
	for c, i in w.water.chunks do if c != nil && w.water.stale[i] do return false
	return true
}

// The mainland has no island landmark catalogue. Search the warmed river tile for a bank.
mainland_find_start :: proc() -> (pos: [3]f64, yaw: f32) {
	ox, oz := f64(region.origin.x), f64(region.origin.y)
	spots := rivers.spots
	if len(spots) == 0 {
		spots = make([dynamic]Spot, context.temp_allocator)
		g := land.grid
		for ci in g.order do if c := int(ci); c%g.n%2 == 0 && c/g.n%2 == 0 && g.z[c] >= 12 && g.z[c] <= 30 {
			at := middle_of(g, c)
			append(&spots, Spot{{f32(at.x), g.z[c], f32(at.y)}, math.to_radians(land.facing[c]), {}, -land.inland[c]})
		}
	}
	slice.sort_by(spots[:], proc(a, b: Spot) -> bool { return a.rank > b.rank })
	trees: [dynamic]Tree
	defer delete(trees)
	// A single wet cell may be a puddle or standing water among reeds.
	// Prefer a stretch of open channel with a clear bank to stand on.
	best := 0
	for allow_hidden in ([2]bool{false, true}) {
		if best > 0 do return
		if allow_hidden && !region.on_continent do break
		for clear_of in ([2]f32{6, 3}) do for steep in ([2]f32{0.2, 1e9}) do for s in spots {
			if s.p.y < (3 if region.on_continent else 12) || land.slope[land_cell(f64(s.p.x), f64(s.p.z))] > steep do continue
			if region.on_continent {
				wx, wz := f64(s.p.x) + ox, f64(s.p.z) + oz
				if wx < region.core_lo.x + 64 || wx >= region.core_hi.x - 64 || wz < region.core_lo.y + 64 || wz >= region.core_hi.y - 64 do continue
			}
			clear(&trees)
			trees_in(i32(s.p.x) - 6, i32(s.p.z) - 6, i32(s.p.x) + 6, i32(s.p.z) + 6, &trees, true)
			near := false
			for t in trees do near ||= max(abs(f32(t.x) - s.p.x), abs(f32(t.z) - s.p.z)) <= (clear_of if t.form <= .Between else clear_of/2)
			if near do continue
			x, z := math.floor(f64(s.p.x)) + 0.5, math.floor(f64(s.p.z)) + 0.5
			foot := ground(x, z, 1)
			if foot.water > foot.h do continue   // a bank a lake has drowned
			hidden := false   // nor one where a plant or a rise in the three strides ahead fills the first view
			look := [2]f64{math.sin(f64(s.yaw)), -math.cos(f64(s.yaw))}
			bank := region.on_continent && len(rivers.spots) > 0 && !allow_hidden
			d0, d1 := 0 if region.on_continent else 1, 6 if bank else 3
			base := foot.h if bank else s.p.y
			for d in d0..=d1 {
				p := [2]f64{x, z} + f64(d)*look
				if bank do p = {math.floor(p.x) + 0.5, math.floor(p.y) + 0.5}
				at: Point
				g, m, com := surface_at(p.x, p.y, 1, &at)
				kind, ok := plant_at(&at, m, com)
				hidden ||= g.h > base + 1.5 || ok && (GROUND_PLANTS[kind].tall || g.h > base + 0.5)
				if hidden do break
			}
			if hidden && (steep < 1 || (region.on_continent && !allow_hidden)) do continue
			if bank {
				wet := 0
				for d in ([6]f64{3, 5, 8, 12, 18, 26}) {
					p := [2]f64{x, z} + d*look
					g := ground(p.x, p.y, 1)
					if g.h > base + 1.5 do break
					if g.water > math.round(g.h) + 0.2 do wet += 1
				}
				if wet == 0 || 2*wet <= best do continue
				// Tall plants can fill half the view from either side of
				// the sightline even when its centre is clear.
				score := 2*wet
				for side in ([2]f64{-1, 1}) {
					for d in 0..=3 {
						p := [2]f64{x, z} + f64(d)*look + side*[2]f64{-look.y, look.x}
						at: Point
						g, m, com := surface_at(math.floor(p.x) + 0.5, math.floor(p.y) + 0.5, 1, &at)
						kind, ok := plant_at(&at, m, com)
						if g.h > base + 1.5 || ok && GROUND_PLANTS[kind].tall {
							score -= 3
							break
						}
					}
				}
				score = max(score, 1)
				if score <= best do continue
				best = score
			}
			pos, yaw = {x + ox, math.round(f64(foot.h)) + 0.1, z + oz}, s.yaw
			if !bank || best == 12 do return
		}
	}
	return {0.5 + ox, math.round(f64(height_at(0.5, 0.5, 1))) + 0.1, 0.5 + oz}, 0
}
