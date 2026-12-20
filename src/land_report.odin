package main

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

// What start-up prints about the formed land, measured as the real islands were
// (docs/interesting-world/notes/real-islands.md), and --map=, the picture of it from above.

// How steep the land came out: the share of land steeper than 45° and the median slope,
// each cell taken by its steepest neighbour, and the tallest face, followed down the
// drainage while it stays steeper than 45°.
land_stats :: proc(g: ^Grid, sinks_hollow: f32 = -1) #no_bounds_check {
	if quiet {
		free_all(context.temp_allocator)
		return
	}
	n := g.n
	dm := fast_div_make(n)
	slopes := make([dynamic]f32, 0, len(g.order), context.temp_allocator)
	drop := make([]f32, n*n, context.temp_allocator)
	foot_cell := make([]i32, n*n, context.temp_allocator)
	face, top, foot, steep := f32(0), 0, 0, 0
	kinds: [Mat]int
	d_orth, d_diag := g.d, g.d*math.SQRT_TWO
	z_raw := raw_data(g.z)
	next_raw := raw_data(g.next)
	ahead := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
	for ci in g.order {
		c := int(ci)
		zc := z_raw[c]
		kinds[rock_in(zc - 0.5, grid_under(g, c), ROCK_SIM)] += 1
		r := next_raw[c]
		foot_cell[c] = ci
		if r >= 0 {
			ri := int(r)
			run := span(g, c, ri)
			if (zc - z_raw[ri])/run >= 1 {
				drop[c] = drop[ri] + (zc - z_raw[ri])
				foot_cell[c] = foot_cell[ri]
			}
		}
		x, y := fast_divmod(c, dm)
		if x == 0 || y == 0 || x == n - 1 || y == n - 1 do continue
		most: f32
		for k in 0..<8 {
			denom := d_orth if k < 4 else d_diag
			most = max(most, (zc - max(z_raw[c + ahead[k]], 0))/denom)
		}
		append(&slopes, most)
		if most > 1 do steep += 1
		if drop[c] > face do face, top, foot = drop[c], c, int(foot_cell[c])
	}
	at :: proc(g: ^Grid, c: int) -> [3]f32 { return {(f32(c%g.n) + 0.5)*g.d - f32(region.size/2), g.z[c], (f32(c/g.n) + 0.5)*g.d - f32(region.size/2)} }
	fmt.printfln("steeper than 45°: %.1f%% of land; median slope %.0f°; tallest face %.0f m, from %.0f to %.0f",
		100*f32(steep)/f32(len(slopes)), math.to_degrees(math.atan(middle(slopes[:]))), face, at(g, top), at(g, foot))
	fmt.print("rock at the surface:")
	for k, m in kinds do if k > 0 do fmt.printf(" %v %.0f%%", m, 100*f32(k)/f32(len(g.order)))
	fmt.println()
	land_figures(g, sinks_hollow)
	free_all(context.temp_allocator)
}

// The figures the real islands were measured by (interesting-world/notes/real-islands.md),
// taken the same way, with the real high islands' range beside each. Slope is by central
// differences on land whose eight neighbours are land; a crest is such a cell steeper than 5°
// that nothing drains into; a shore cell is land beside the sea.
land_figures :: proc(g: ^Grid, sinks_hollow: f32 = -1) #no_bounds_check {
	n := g.n
	dm := fast_div_make(n)
	coast := make([]bool, n*n, context.temp_allocator)   // within 100 m of the sea
	lists: [5][dynamic]f32   // height within 100 m of a shore cell, slope near the sea, crest fall, height above the stream, within 50 m of a shore cell
	for &l in lists do l = make([dynamic]f32, context.temp_allocator)
	sea_raw := raw_data(g.sea)
	z_raw := raw_data(g.z)
	coast_raw := raw_data(coast)
	eight :: #force_inline proc(s: [^]bool, c: int) -> u64 #no_bounds_check { return intrinsics.unaligned_load((^u64)(&s[c])) }
	fy0, fy1, fx0, fx1 := 8, n - 9, 8, n - 9
	if g.spans_valid && g.ly0 <= g.ly1 {
		fy0, fy1 = max(g.ly0 - 1, 8), min(g.ly1 + 1, n - 9)
		fx0, fx1 = max(g.lx0 - 1, 8), min(g.lx1 + 1, n - 9)
	}
	for y in fy0..=fy1 {
		row := y*n
		for x := fx0; x <= fx1; {
			c := row + x
			if x + 8 <= fx1 + 1 {
				cur := eight(sea_raw, c)
				if cur == 0 || cur == 0x0101010101010101 {
					or_all := eight(sea_raw, c - n - 1) | eight(sea_raw, c - n) | eight(sea_raw, c - n + 1) |
						eight(sea_raw, c - 1) | eight(sea_raw, c + 1) |
						eight(sea_raw, c + n - 1) | eight(sea_raw, c + n) | eight(sea_raw, c + n + 1)
					and_all := eight(sea_raw, c - n - 1) & eight(sea_raw, c - n) & eight(sea_raw, c - n + 1) &
						eight(sea_raw, c - 1) & eight(sea_raw, c + 1) &
						eight(sea_raw, c + n - 1) & eight(sea_raw, c + n) & eight(sea_raw, c + n + 1)
					if (cur == 0 && or_all == 0) || (cur == 0x0101010101010101 && and_all == 0x0101010101010101) {
						x += 8
						continue
					}
				}
			}
			sc := sea_raw[c]
			beside := false
			for o in OFFSETS do beside ||= sea_raw[c + o.y*n + o.x] != sc
			if beside {
				if sc {
					for dy in -6..=6 {
						dy2 := dy*dy
						crow := c + dy*n
						for dx in -6..=6 do if dx*dx + dy2 <= 39 do coast_raw[crow + dx] = true
					}
				} else {
					top0, top1 := f32(0), f32(0)
					for dy in -6..=6 {
						dy2 := dy*dy
						crow := c + dy*n
						for dx in -6..=6 {
							d := dx*dx + dy2
							if d <= 36 {
								k := crow + dx
								if !sea_raw[k] {
									zk := z_raw[k]
									top0 = max(top0, zk)
									if d <= 9 do top1 = max(top1, zk)
								}
							}
						}
					}
					append(&lists[0], top0)
					append(&lists[4], top1)
				}
			}
			x += 1
		}
	}
	// Crests and the height above the nearest stream as the real islands were measured, every cell's
	// rain counted: where some sinks into the rock, by the valleys it would run in if none did.
	area, above := g.area, land.above
	if rocks.sinks {
		area, above = make([]f32, n*n, context.temp_allocator), make([]f32, n*n, context.temp_allocator)
		for ci in g.order do area[ci] = g.d*g.d
		#reverse for ci in g.order do if r := g.next[ci]; r >= 0 do area[r] += area[ci]
		for ci in g.order {
			c, r := int(ci), g.next[ci]
			above[c] = 0 if area[c] >= CHANNEL_AREA || r == SINK else g.z[c] if r < 0 else g.z[c] - g.z[r] + above[r]
		}
	}
	tan60 := math.tan(math.to_radians(f32(60)))
	tan5 := math.tan(math.to_radians(f32(5)))
	cell_area_lim := g.d*g.d*1.01
	slope_raw := raw_data(land.slope)
	area_raw := raw_data(area)
	above_raw := raw_data(above)
	low, steep, inner := 0, 0, 0
	for ci in g.order {
		c := int(ci)
		append(&lists[3], above_raw[c])
		if z_raw[c] < 50 do low += 1
		if beside_sea(g.sea, c, n) do continue
		inner += 1
		sc := slope_raw[c]
		if sc > tan60 do steep += 1
		if coast_raw[c] do append(&lists[1], sc)
		if area_raw[c] <= cell_area_lim && sc > tan5 do append(&lists[2], z_raw[c] - (z_raw[c - 1] + z_raw[c + 1] + z_raw[c - n] + z_raw[c + n])/4)
	}
	median :: proc(l: [dynamic]f32) -> f32 { return middle(l[:]) }
	rising := 0
	for h in lists[4] do if h > 30 do rising += 1
	fmt.print("against")
	names, by_story := judged_by()
	for name, i in names do fmt.printf("%s %s", "" if i == 0 else " and", name)
	if len(names) == 0 do fmt.print(" no real island, this kind having none in the set")
	else if by_story do fmt.printf(", the real island%s its rock's story stands for, not its kind's", "s" if len(names) > 1 else "")
	fmt.printfln(": shore height within 100 m %s m; shore rising 30 m in 50 m %s%%; slope in the first 100 m %s°",
		against(0, median(lists[0]), "%.0f", 8), against(1, 100*f32(rising)/f32(max(len(lists[4]), 1)), "%.0f", 10), against(2, math.to_degrees(math.atan(median(lists[1]))), "%.0f", 3))
	fmt.printfln("  land under 50 m %s%%; over 60° %s%%; fall at a crest %s m; height above the nearest stream %s m",
		against(3, 100*f32(low)/f32(len(g.order)), "%.0f", 5), against(4, 100*f32(steep)/f32(max(inner, 1)), "%.1f", 0.5), against(5, median(lists[2]), "%.2f", 0.15), against(6, median(lists[3]), "%.0f", 10))

	// A sheltered landing is shore under 5 m where the sea fills less than a third of the
	// square a kilometre across around it, with livable ground within 100 m; shore of that kind
	// less than 50 m apart is one landing.
	live, landing := make([]bool, n*n, context.temp_allocator), make([]bool, n*n, context.temp_allocator)
	livable: int
	for ci in g.order {
		if land_is_live(int(ci)) {
			live[ci] = true
			livable += 1
		}
	}
	_, patch := patches(n, live, 1)
	lt: Land_Table
	land_table_build(g, &lt, context.temp_allocator)
	r_500 := int(500/g.d)
	for ci in g.order {
		c := int(ci)
		if z_raw[c] >= 5 || !beside_sea(g.sea, c, n) do continue
		x, y := fast_divmod(c, dm)
		if x < 16 || y < 16 || x >= n - 16 || y >= n - 16 do continue
		if share_lt(&lt, n, x, y, r_500) >= 1.0/3 do continue
		behind := false
		search: for dy in -6..=6 {
			dy2 := dy*dy
			crow := c + dy*n
			for dx in -6..=6 do if dx*dx + dy2 <= 36 && live[crow + dx] {
				behind = true
				break search
			}
		}
		landing[c] = behind
	}
	_, landings := patches(n, landing, 3)

	// The deepest closed hollow, as the real islands were measured: how deep water would stand
	// in it if none sank into a crater's floor.
	// The grid was routed last on the land as it stands, so with no crater whose water sinks its
	// hollows are filled already; with one, they are filled again for this and the routing put back.
	hollow: f32
	if sinks_hollow >= 0 {
		hollow = sinks_hollow
	} else {
		sinks := false
		for v in region.vents do sinks ||= v.fallen
		if !sinks do for c in g.order do hollow = max(hollow, g.fill[c] - g.z[c])
		else {
			fill, next, area_s, order := slice.clone(g.fill, context.temp_allocator), slice.clone(g.next, context.temp_allocator), slice.clone(g.area, context.temp_allocator), slice.clone(g.order[:], context.temp_allocator)
			for &v in region.vents do v.fallen = false
			route(g)
			for c in g.order do hollow = max(hollow, g.fill[c] - g.z[c])
			for &v in region.vents do v.fallen = v.crater > 0
			copy(g.fill, fill); copy(g.next, next); copy(g.area, area_s); copy(g.order[:], order)
		}
	}
	// The streams as the real islands' were measured: every cell draining CHANNEL_AREA or more, each
	// step down a cell or a diagonal long, and the largest basin whose water reaches the sea.
	stream, basin: f32
	for ci in g.order {
		c, r := int(ci), int(g.next[ci])
		if r == -1 do basin = max(basin, area_raw[c])
		if area_raw[c] < CHANNEL_AREA do continue
		diag := false
		if r >= 0 {
			cx, cy := fast_divmod(c, dm)
			rx, ry := fast_divmod(r, dm)
			diag = rx != cx && ry != cy
		}
		stream += g.d*(math.SQRT_TWO if diag else 1)
	}
	streams := fmt.tprintf("  streams draining over %.2f km² %s km per km²; the largest basin at the sea %s km²", f32(CHANNEL_AREA)/1e6,
		against(8, stream/1000/(f32(len(g.order))*g.d*g.d/1e6), "%.2f", 0.2), against(9, basin/1e6, "%.1f", 1))
	fmt.printfln("  livable %.0f%% of land, the largest patch %.0f ha (15-46, 63-417); sheltered landings %d, %.1f in 10 km of shore (0 on the cones, 7-14 and 1.3-1.9, 80 and 3.6 on Tsushima); deepest closed hollow %s m",
		100*f32(livable)/f32(len(g.order)), f32(slice.max(patch[:]) if len(patch) > 0 else 0)*g.d*g.d/10_000, len(landings), f32(len(landings))*10_000/(f32(len(lists[0]))*g.d), against(7, hollow, "%.0f", 8))
	fmt.println(streams)
}

// A material's colour as the map shows it.
map_colour :: #force_inline proc(m: Mat) -> [3]f32 {
	c := MATERIALS[m].colour
	c = {math.sqrt(c.r), math.sqrt(c.g), math.sqrt(c.b)}*1.2
	grey := (c.r + c.g + c.b)/3
	return grey + (c - grey)*3   // hues told apart more easily than on the ground
}

// A picture of the land from above, eight metres to the pixel: relief shaded from the
// north-west, sea by depth, and the rivers. With an overlay, the land is painted by that
// field instead.
land_map :: proc(path, overlay: string) {
	SIZE :: 1024
	paint: ^Field_Info
	field: Field
	for &f, k in FIELDS do if f.name == overlay do paint, field = &f, k
	if overlay != "" && paint == nil {
		fmt.eprint("no field named", overlay, "; there are:")
		for f in FIELDS do fmt.eprint("", f.name)
		fmt.eprintln()
		return
	}
	pixels := make([]u8, SIZE*SIZE*4)
	defer delete(pixels)
	// When region.size == 8192, pixel spacing is exactly 8 m so gx/gz can reuse cached heights.
	heights: []f32
	if region.size == f64(SIZE*8) {
		heights = make([]f32, (SIZE + 2)*(SIZE + 2))
		H_Ctx :: struct { heights: []f32 }
		hctx := H_Ctx{heights}
		shared(SIZE + 2, 32, &hctx, proc(hc: ^H_Ctx, lo, hi: int) {
			n, half := land.n, region.size/2
			#no_bounds_check for py in lo..<hi {
				z := (f64(py - 1) + 0.5)*8 - half
				row := py*(SIZE + 2)
				for px in 0..<SIZE + 2 {
					x := (f64(px - 1) + 0.5)*8 - half
					hc.heights[row + px] = land_at(land.z[0], n, x, z)
				}
			}
		})
	}
	defer delete(heights)

	// Find tight grid-cell bbox of any non-zero surf, mouth fan, or landslide so open-sea and
	// non-slide pixels skip unnecessary spline interpolations completely.
	surf_x0, surf_y0, surf_x1, surf_y1 := land.n, land.n, -1, -1
	slid_x0, slid_y0, slid_x1, slid_y1 := land.n, land.n, -1, -1
	if paint == nil {
		gn := land.n
		surf_raw := raw_data(land.surf)
		mouth_raw := raw_data(land.mouth)
		slid_raw := raw_data(land.slid)
		has_mouth := len(land.mouth) == gn*gn
		has_slid := len(land.slid) == gn*gn
		#no_bounds_check for gy in 0..<gn {
			row := gy*gn
			for gx in 0..<gn {
				c := row + gx
				if surf_raw[c] > 0 || (has_mouth && mouth_raw[c] > 0) {
					if gx < surf_x0 do surf_x0 = gx
					if gx > surf_x1 do surf_x1 = gx
					if gy < surf_y0 do surf_y0 = gy
					if gy > surf_y1 do surf_y1 = gy
				}
				if has_slid && slid_raw[c] != 0 {
					if gx < slid_x0 do slid_x0 = gx
					if gx > slid_x1 do slid_x1 = gx
					if gy < slid_y0 do slid_y0 = gy
					if gy > slid_y1 do slid_y1 = gy
				}
			}
		}
	}
	Map_Ctx :: struct {
		pixels:                             []u8,
		heights:                            []f32,
		paint:                              ^Field_Info,
		field:                              Field,
		surf_x0, surf_y0, surf_x1, surf_y1: int,
		slid_x0, slid_y0, slid_x1, slid_y1: int,
	}
	mctx := Map_Ctx{
		pixels = pixels, heights = heights, paint = paint, field = field,
		surf_x0 = surf_x0, surf_y0 = surf_y0, surf_x1 = surf_x1, surf_y1 = surf_y1,
		slid_x0 = slid_x0, slid_y0 = slid_y0, slid_x1 = slid_x1, slid_y1 = slid_y1,
	}
	shared(SIZE, 32, &mctx, proc(mc: ^Map_Ctx, lo, hi: int) {
		pixels := raw_data(mc.pixels)
		heights := mc.heights
		paint := mc.paint
		field := mc.field
		n := land.n
		size, half := region.size, region.size/2
		step_m := size/SIZE
		sx0, sy0, sx1, sy1 := mc.surf_x0 - 2, mc.surf_y0 - 2, mc.surf_x1 + 2, mc.surf_y1 + 2
		lx0, ly0, lx1, ly1 := mc.slid_x0 - 2, mc.slid_y0 - 2, mc.slid_x1 + 2, mc.slid_y1 + 2
		has_slid_box := mc.slid_x0 <= mc.slid_x1
		inv_d := f64(n)/size
		z0_ptr := raw_data(land.z[0])
		deep_col := math.lerp([3]f32{0.35, 0.62, 0.80}, [3]f32{0.08, 0.22, 0.42}, f32(1))
		deep_r := u8(clamp(deep_col.r, 0, 1)*255)
		deep_g := u8(clamp(deep_col.g, 0, 1)*255)
		deep_b := u8(clamp(deep_col.b, 0, 1)*255)
		#no_bounds_check for py in lo..<hi {
			z := (f64(py) + 0.5)*step_m - half
			hrow := (py + 1)*(SIZE + 2)
			gy_in := int((z + half)*inv_d)
			in_surf_y := gy_in >= sy0 && gy_in <= sy1
			in_slid_y := has_slid_box && gy_in >= ly0 && gy_in <= ly1
			fw_f := (z + half)*inv_d - 0.5
			iw := int(math.floor(fw_f))
			iw_ok := iw >= 0 && iw <= n - 2
			iw_row := iw*n
			for px in 0..<SIZE {
				x := (f64(px) + 0.5)*step_m - half
				if paint == nil && !in_surf_y && iw_ok && len(heights) == 0 {
					iu := int(math.floor((x + half)*inv_d - 0.5))
					if iu >= 0 && iu <= n - 2 {
						k := iw_row + iu
						v0 := z0_ptr[k]
						if v0 <= -30 && z0_ptr[k + 1] == v0 && z0_ptr[k + n] == v0 && z0_ptr[k + n + 1] == v0 {
							off := (py*SIZE + px)*4
							pixels[off]     = deep_r
							pixels[off + 1] = deep_g
							pixels[off + 2] = deep_b
							continue
						}
					}
				}
				h := heights[hrow + px + 1] if len(heights) > 0 else land_at(land.z[0], n, x, z)
				shade: f32
				has_shade := false
				col: [3]f32
				if h <= 0 {
					if h <= -30 && !in_surf_y && paint == nil {
						off := (py*SIZE + px)*4
						pixels[off]     = deep_r
						pixels[off + 1] = deep_g
						pixels[off + 2] = deep_b
						continue
					}
					col = math.lerp([3]f32{0.35, 0.62, 0.80}, [3]f32{0.08, 0.22, 0.42}, clamp(-h/30, 0, 1))
				} else {
					gx, gz: f32
					if len(heights) > 0 {
						gx = heights[hrow + px + 2] - heights[hrow + px]
						gz = heights[hrow + (SIZE + 2) + px + 1] - heights[hrow - (SIZE + 2) + px + 1]
					} else {
						gx = land_at(land.z[0], n, x + 8, z) - land_at(land.z[0], n, x - 8, z)
						gz = land_at(land.z[0], n, x, z + 8) - land_at(land.z[0], n, x, z - 8)
					}
					shade = clamp(0.75 + 0.9*(-gx - gz)/16, 0.25, 1.3)
					has_shade = true
					if paint != nil {
						p := point_at(x, z, 8) if field in GROUND_FIELDS else Point{x = x, z = z, cell = 8}
						v := paint.at(&p)
						switch paint.paint {
						case .Kinds: col = map_colour(Mat(v))*shade
						case .Soils: col = SOILS[int(v)].colour*shade
						case .Plants: col = COMMUNITIES[Community_Kind(v)].colour*shade
						case .Floras: col = FLORAS[int(v)].colour*shade
						case .Zones: col = ZONES[int(v)].colour*shade
						case .Wheel:
							a := math.to_radians(v)
							col = math.lerp([3]f32{0.6, 0.6, 0.6}, 0.55 + 0.4*[3]f32{math.cos(a), math.cos(a - 2.1), math.cos(a + 2.1)}, clamp(land_at(land.slope, n, x, z)/0.2, 0, 1))*shade
						case .Log:  col = math.lerp(paint.from_colour, paint.to_colour, clamp((math.log10(v) - paint.lo)/(paint.hi - paint.lo), 0, 1))*shade
						case .Ramp: col = math.lerp(paint.from_colour, paint.to_colour, clamp((v - paint.lo)/(paint.hi - paint.lo), 0, 1))*shade
						}
					} else {
						// Green at the sea, tan at 200 m, brown at 500 and pale only near 1,000, so that
						// the height of a high island still reads.
						t := math.sqrt(clamp(h/1000, 0, 1))
						col = math.lerp(math.lerp([3]f32{0.42, 0.60, 0.30}, [3]f32{0.66, 0.58, 0.38}, clamp(t*2.2, 0, 1)), [3]f32{0.52, 0.42, 0.34}, clamp(t*3.3 - 1.45, 0, 1))
						col = math.lerp(col, [3]f32{0.90, 0.89, 0.86}, clamp(t*4 - 3, 0, 1))*shade
						// Rock shows where the ground is too steep to hold soil, as on the ground.
						if bare := smoothstep(0.85, 1.15, land_at(land.slope, n, x, z)/SOIL_HOLDS); bare > 0 {
							bed := rock(x, f64(h) - 0.5, z, 8)
							col = math.lerp(col, map_colour(bed)*shade, 0.8*bare)
						}
						// A slide's debris is tinted ochre and its scar pale.
						if in_slid_y {
							gx_s := int((x + half)*inv_d)
							if gx_s >= lx0 && gx_s <= lx1 {
								if s := land_at_nonzero(land.slid, n, x, z); abs(s) > 0.5 do col = math.lerp(col, ([3]f32{0.80, 0.50, 0.20} if s > 0 else {0.90, 0.88, 0.84})*shade, f32(0.5))
							}
						}
						// Colour the wet ground by the community that took it.
						if k := land.community[land_cell(x, z)]; k != 255 && Community_Kind(k) in WETLANDS do col = math.lerp(col, COMMUNITIES[Community_Kind(k)].colour*shade, f32(0.6))
					}
					if r, near := river_near(f32(x), f32(z)); near && r.d < max(r.half, 4) do col = {0.10, 0.30, 0.75}
					else if near && r.d < r.bed do col = [3]f32{0.78, 0.76, 0.70}*shade   // the bed of stones round the water
					if lake := lake_near(x, z); lake != nil && h < lake.level do col = {0.10, 0.30, 0.75}
					if trail_near(x, z) < 4.5 do col = {0.65, 0.10, 0.05}
					if len(trails.ford) > 0 do if k := trails.ford[land_idx(land_cell(x, z))]; k > 0 && math.hypot(x - region.features[k - 1].at.x, z - region.features[k - 1].at.y) < 14 do col = {1, 1, 1}
				}
				// The shore as the ground has it (waters_edge, gen.odin): sand, stones and the rock
				// platform in their own colours where they stand over the sea, and the stacks.
				if paint == nil && in_surf_y {
					gx_in := int((x + half)*inv_d)
					if gx_in >= sx0 && gx_in <= sx1 {
						_, fan := fan_at(x, z)
						if fan > 0 || land_at_nonzero(land.surf, n, x, z) > 0.01 {
						p := point_at(x, z, 8)
						row := surface_row(&p)
						if w := SURFACES[row].host; p.h > 0 && len(w) > 0 && (w[0].field == .Beach || w[0].field == .Surf || w[0].field == .Fan) || p.steep == 3 {
							if !has_shade {
								gx, gz: f32
								if len(heights) > 0 {
									gx = heights[hrow + px + 2] - heights[hrow + px]
									gz = heights[hrow + (SIZE + 2) + px + 1] - heights[hrow - (SIZE + 2) + px + 1]
								} else {
									gx = land_at(land.z[0], n, x + 8, z) - land_at(land.z[0], n, x - 8, z)
									gz = land_at(land.z[0], n, x, z + 8) - land_at(land.z[0], n, x, z - 8)
								}
								shade = clamp(0.75 + 0.9*(-gx - gz)/16, 0.25, 1.3)
							}
							m := SURFACES[row].brings
							if row == len(SURFACES) - 1 {
								k, _ := community_at(x, z, 8)
								m = COMMUNITIES[k].cover
							}
							if m == .Air do m = p.cover if p.cover != .Air else block_rock(p.h - 0.5, p.under, rock_level(8))
							if m == .Sand || m == .Shingle {
								source := p.under
								if source.narrow do source.roof = NO_ROOF
								m = shore_of(m, rock_in(p.h - p.laid - 0.5, source, rock_level(8)))
							}
							if m == .Gravel && len(land.pebble) > 0 do if k := land.pebble[land_cell(x, z)]; k != .Air do m = FORMS[k].gravel
							col = map_colour(m)*shade
						}
					}
					}
				}
				off := (py*SIZE + px)*4
				pixels[off]     = u8(clamp(col[0], 0, 1)*255)
				pixels[off + 1] = u8(clamp(col[1], 0, 1)*255)
				pixels[off + 2] = u8(clamp(col[2], 0, 1)*255)
			}
		}
	})
	// A key to a field painted on a ramp, its name and span from one colour to the other, and the wind.
	if paint != nil && (paint.paint == .Ramp || paint.paint == .Log) {
		for py in SIZE - 36..<SIZE - 24 do for px in 20..<276 {
			col := math.lerp(paint.from_colour, paint.to_colour, f32(px - 20)/255)
			for k in 0..<3 do pixels[(py*SIZE + px)*4 + k] = u8(clamp(col[k], 0, 1)*255)
		}
		lo, hi := paint.lo, paint.hi
		if paint.paint == .Log do lo, hi = math.pow(10, lo), math.pow(10, hi)
		write(pixels, SIZE, 20, SIZE - 54, strings.to_upper(fmt.tprintf("%s %.4g to %.4g%s. the wind from %.0f", paint.name, lo, hi, paint.unit, region.shape.swell), context.temp_allocator), 2, {255, 255, 255})
	}
	// Each roofed place and stack (events.odin) is ringed, in orange for a notch, white for a shelter, red for a sea cave, yellow for a stack, blue for karst and violet for a lava tube.
	for f in region.features do if f.kind >= .Notch && f.kind <= .Cave || f.kind == .Stack || f.kind == .Karst || f.kind == .Tube {
		cx, cy := int((f.at.x + region.size/2)*SIZE/region.size), int((f.at.y + region.size/2)*SIZE/region.size)
		for dy in -6..=6 do for dx in -6..=6 do if r := dx*dx + dy*dy; r >= 16 && r <= 36 && cx + dx >= 0 && cy + dy >= 0 && cx + dx < SIZE && cy + dy < SIZE {
			ring := #partial [Feature_Kind][3]u8{.Notch = {255, 140, 0}, .Shelter = {255, 255, 255}, .Cave = {230, 20, 20}, .Stack = {255, 230, 0}, .Karst = {70, 200, 255}, .Tube = {220, 90, 255}}
			for k in 0..<3 do pixels[((cy + dy)*SIZE + cx + dx)*4 + k] = ring[f.kind][k]
		}
	}
	// Each fall a white dot, larger the taller it is, and each spring a small cyan one, ringed in black.
	for f in region.features do if f.kind == .Fall || f.kind == .Spring {
		px, py := int((f.at.x + region.size/2)*SIZE/region.size), int((f.at.y + region.size/2)*SIZE/region.size)
		fall := f.kind == .Fall
		r, colour := 1.5 + f.measured[0].value/30 if fall else 1, [3]u8{255, 255, 255} if fall else {90, 230, 255}
		for dy in -4..=4 do for dx in -4..=4 do if d := math.hypot(f32(dx), f32(dy)); d <= r + 1 && px + dx >= 0 && py + dy >= 0 && px + dx < SIZE && py + dy < SIZE {
			for k in 0..<3 do pixels[((py + dy)*SIZE + px + dx)*4 + k] = colour[k] if d <= r else 0
		}
	}
	creatures_mark(pixels, SIZE)
	places_mark(pixels, SIZE)
	write_png(path, pixels, SIZE, SIZE, false)
}
