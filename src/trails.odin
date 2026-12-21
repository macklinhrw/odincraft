package main

import "core:fmt"
import "core:math"
import "core:math/bits"
import "core:math/linalg"
import "core:slice"
import "core:time"

// Trails (foundations/living-world.md, D2): one cost of crossing ground on foot, one tracer of
// least-cost routes over it, and the animal's trails it lays once the land and plants are formed. A
// walked route is cheaper to walk again, so later routes join earlier ones into a few trunks. A
// trail is a mark (foundations.md, D4): it changes what covers the ground, never its height.

// The animal (interesting-world/notes/real-animals.md). Of the reference islands only Tsushima,
// once joined to larger land while the sea stood low, has a large wild animal of its own, the sika
// deer; the oceanic ones have only what people brought. Whether an island has the animal is never
// a preference (the owner, 2026-11-12): it must have reached the island, by walking over land the
// sea bared or swimming a strait (its row in DISPERSAL, arrivals.odin), and the island must be able
// to keep it, which is `herd`, the fewest squares with ground to lie up on that hold a herd
// (Okinoshima of Tomogashima, 1.5 km², keeps one), with fresh water and ground to feed on. It lies up on dry, gentle, sheltered,
// wooded ground, a bed in each square `across` metres wide, and walks to water, to open ground to
// feed and to the next bed, at most `limit` seconds of a person's walking away.
Animal :: struct { name: string, bed, feed: []Window, across: f64, limit: f32, herd: int }
DEER := Animal{"sika deer",
	{{.Slope, -ANY, 0.36, 0.15}, {.Wetness, -ANY, 0.5, 0.2}, {.Exposure, -ANY, 0.6, 0.2}, {.Woods, 0.7, ANY, 0.2}, {.Humped, 0, ANY, 6}},
	{{.Woods, -ANY, 0.5, 0}}, 500, 2400, 6}

// How many times slower than open ground a person goes through each community's plants (guesses):
// old laurel and valley forest are halls with an open floor, the ridge wood is low and close, susuki
// and dwarf bamboo stand over a person's head. A young stand of close poles is twice as slow again.
GOING := [Community_Kind]f32{
	.Valley = 1.3, .Slope = 1.2, .Ridge = 2, .Windy = 3, .Coast = 1.5, .Fresh = 2.5, .Alder = 2.5, .Young = 1.8, .Marsh = 3, .Swamp = 2.7, .Fen = 2.4, .Bog = 3.2, .Tidal = 3,
	.Alpine_Snow = 2.8, .Glacier = 3.4, .Tundra = 1.6, .Boreal = 1.5, .Badlands = 1.4, .Desert = 1.5, .Sage = 1.8, .Steppe = 1.1, .Savanna = 1.2, .Delta_Marsh = 3.0,
}

Trail_Segment :: struct { a, b: [2]f32, route: i32, worn: u16 }   // the first route along it, and how many
Trail_Entry :: struct {
	min_x, max_x, min_z, max_z: f32,
	ax, az, abx, abz, denom:    f32,
	id:                         i32,
}
Trails :: struct {
	segments:     [dynamic]Trail_Segment,
	buckets:      [][dynamic]i32,   // as the rivers' (rivers.side to a side)
	fast_off:     []i32,
	fast_entries: []Trail_Entry,
	wade, cost:   []f32,            // on each land cell: seconds to wade its stream, or 0; the tracer's seconds to reach it
	worn:         []u16,            // routes through it
	first, ford, back: []i32,       // the first route through it (a feature) or -1; 1 + its ford, or 0; where the tracer came from
	seen:         []u32, stamp: u32,   // when the tracer reached it, and the tracer's count
	going:        []Going,          // on each land cell, while the trails are laid
}
TRAIL_REACH :: 4   // metres from a trail's line within which anything asks about it

// Metres the sea has risen over the island since it stood lowest.
risen :: proc() -> f32 {
	sea, low: f32
	for p in region.history do sea, low = sea + p.sea, min(low, sea + p.sea)
	return sea - low
}

// Seconds a person takes to walk a metre of a land cell at a grade along the way, on ground this
// steep: Tobler's hiking function, 0.6 s on the flat (6 km/h) and slower by e^3.5 for each unit of
// grade (Tobler 1993), a wall past 45° (`walking`), slower again on the wettest valley floors and in
// standing water, and by the plants in the way, which a worn trail has trodden down (`going`).
pace :: #force_inline proc(c: int, way: f32, at: Going) -> f32 #no_bounds_check {
	s := way*at.wet*(30 if land.lake[c] > 0 else 1)
	if land.community[c] == 255 do return s
	return s*(0.7 if (len(trails.worn) > 0 && trails.worn[land_idx(c)] > 0) else at.plants)
}

walking :: #force_inline proc(grade, steep: f32) -> f32 { return 0.6*math.exp(3.5*grade)*(1 + 99*smoothstep(0.84, 1, steep)) }

// What a cell's wetness and its plants, unworn, make of the pace on it, which the tracer reads for
// each cell once (`trails.going`) rather than at every step.
Going :: struct { wet, plants: f32 }
going :: proc(c: int) -> Going {
	if land.community[c] == 255 do return {1 + smoothstep(0.75, 1, land.wet[c]), 0}
	_, _, old := stand(land.age[c])
	return {1 + smoothstep(0.75, 1, land.wet[c]), GOING[Community_Kind(land.community[c])]*(2 - old)}
}

// The cheapest route from a cell to the first it wants, within the animal's limit: the cell
// reached, or -1, with `back` leading home.
End :: enum u8 { Drink, Feed, Bed }
trace :: proc(from, to: int, want: End, feeds: []bool, walk_edges: [][8]f32, dm: Fast_Div) -> int #no_bounds_check {
	g, n := land.grid, land.n
	trails.stamp += 1
	stamp := trails.stamp
	heap_clear(&g.heap)
	cost_raw := raw_data(trails.cost)
	back_raw := raw_data(trails.back)
	seen_raw := raw_data(trails.seen)
	wade_raw := raw_data(trails.wade)
	worn_raw := raw_data(trails.worn)
	going_raw := raw_data(trails.going)
	sea_raw := raw_data(g.sea)
	lake_raw := raw_data(land.lake)
	comm_raw := raw_data(land.community)
	feeds_raw := raw_data(feeds)
	edges_raw := raw_data(walk_edges)
	d_orth, d_diag := g.d, g.d*math.SQRT_TWO
	ahead := [8]int{1, -1, n, -n, n + 1, -n + 1, n - 1, -n - 1}
	offsets := OFFSETS
	from_i := land_idx(from)
	cost_raw[from_i], back_raw[from_i], seen_raw[from_i] = 0, -1, stamp
	heap_push(&g.heap, {0, i32(from)})
	for g.heap.n > 0 {
		top := heap_pop(&g.heap)
		c := int(top.c)
		cx, cy := fast_divmod(c, dm)
		ci := land_idx_xy(cx, cy)
		if top.h > cost_raw[ci] do continue
		if top.h > DEER.limit do break
		if (want == .Drink && (wade_raw[ci] > 0 || lake_raw[c] > 0)) || (want == .Feed && feeds_raw[ci]) || c == to do return c
		gc := going_raw[ci]
		pc_mul := gc.wet*(30 if lake_raw[c] > 0 else 1)
		if comm_raw[c] != 255 do pc_mul *= 0.7 if worn_raw[ci] > 0 else gc.plants
		ec := edges_raw[ci]
		for k in 0..<8 {
			way := ec[k]
			if way < 0 do continue
			o := offsets[k]
			x, y := cx + o.x, cy + o.y
			if x < 1 || y < 1 || x >= n - 1 || y >= n - 1 do continue
			b := c + ahead[k]
			if sea_raw[b] do continue
			bi := land_idx_xy(x, y)
			if seen_raw[bi] == stamp && cost_raw[bi] <= top.h do continue
			step := d_orth if k < 4 else d_diag
			gb := going_raw[bi]
			pc := way*pc_mul
			pb := way*gb.wet*(30 if lake_raw[b] > 0 else 1)
			if comm_raw[b] != 255 do pb *= 0.7 if worn_raw[bi] > 0 else gb.plants
			t := top.h + step*(pc + pb)/2 + wade_raw[bi]
			if seen_raw[bi] != stamp || t < cost_raw[bi] {
				cost_raw[bi], back_raw[bi], seen_raw[bi] = t, i32(c), stamp
				heap_push(&g.heap, {t, i32(b)})
			}
		}
	}
	return -1
}

// Where a cell's node lies, as the rivers have it, or its ford.
node :: proc(c: int) -> [2]f32 {
	g := land.grid
	if len(trails.ford) > 0 do if k := trails.ford[land_idx(c)]; k > 0 do return {f32(region.features[k - 1].at.x), f32(region.features[k - 1].at.y)}
	return ([2]f32{f32(c%g.n), f32(c/g.n)} + 0.5 + g.jitter[c])*g.d - f32(region.size/2)
}

// Lay the animal's trails, if the island has the animal. Called once, after the plants.
trails_make :: proc() {
	started := time.now()
	g, n := land.grid, land.n
	defer {
		delete(g.heap.items)
		g.heap = {}
	}
	trails.wade = make([]f32, land_slots(g))
	// A stream costs the time to wade it: across its width, much slower the deeper, and out up its
	// banks. Just above a drop it runs over a lip a hand deep, where it is cheapest: a ford.
	lips := make(map[int][2]f32, 64, context.temp_allocator)
	for s in rivers.segments do for t in ([5]f32{0, 0.25, 0.5, 0.75, 1}) {
		p, half := math.lerp(s.a, s.b, t), math.lerp(s.half_a, s.half_b, t)
		c := land_cell(f64(p.x), f64(p.y))
		deep := f32(0.15) if s.drop > 0 && t == 1 else river_depth(half)
		if deep < 0.2 do lips[c] = p
		if w := 2*half*(1 + 100*deep*deep) + 4; !g.sea[c] {
			li := land_idx(c)
			trails.wade[li] = w if trails.wade[li] == 0 else min(trails.wade[li], w)
		}
	}
	if !came(DEER.name).reached {
		fmt.printfln("no large animal: the %s did not reach the island: %s", DEER.name, arrival_words(DEER.name))
		return
	}

	// A bed in each square where its host holds best, the seed breaking ties; feeding ground wherever its host holds.
	dm := fast_div_make(n)
	n_ord := land_slots(g)
	side := int(region.size/DEER.across) + 1
	beds, best := make([]int, side*side, context.temp_allocator), make([]f32, side*side, context.temp_allocator)
	feeds := make([]bool, n_ord, context.temp_allocator)
	bed_scores := make([]f32, len(g.order), context.temp_allocator)
	bed_bins := make([]i32, len(g.order), context.temp_allocator)
	slice.fill(beds, -1)
	Deer_Ctx :: struct { g: ^Grid, dm: Fast_Div, feeds: []bool, scores: []f32, bins: []i32, side: int }
	dctx := Deer_Ctx{g = g, dm = dm, feeds = feeds, scores = bed_scores, bins = bed_bins, side = side}
	shared(len(g.order), 2048, &dctx, proc(dc: ^Deer_Ctx, lo, hi: int) {
		g, dm, side := dc.g, dc.dm, dc.side
		d64, half := f64(g.d), region.size/2
		s800 := seed + 800
		#no_bounds_check for i in lo..<hi {
			c := int(g.order[i])
			cx, cy := fast_divmod(c, dm)
			px, pz := (f64(cx) + 0.5)*d64 - half, (f64(cy) + 0.5)*d64 - half
			p := Point{x = px, z = pz, cell = LAND_CELL}
			dc.feeds[land_idx_xy(cx, cy)] = host(DEER.feed, &p) > 0
			dc.bins[i] = i32(int((pz + half)/DEER.across)*side + int((px + half)/DEER.across))
			tie := hash01(i32(c), 0, s800)
			if region.on_continent {
				gx, gz := grid_world_cell(g, c)
				tie = hash01(gx ~ (gz*31), 0, hash_seed() + 800)
			}
			dc.scores[i] = host(DEER.bed, &p)*(0.8 + 0.4*tie)
		}
	})
	#no_bounds_check for ci, i in g.order {
		if s := bed_scores[i]; s > 0.3 {
			k := int(bed_bins[i])
			if s > best[k] do beds[k], best[k] = int(ci), s
		}
	}
	// Reached is not kept: the island must hold a herd.
	lie, feed, water := 0, 0, 0
	for b in beds do lie += int(b >= 0)
	for ci in g.order {
		li := land_idx(int(ci))
		feed += int(feeds[li])
		water += int(trails.wade[li] > 0 || land.lake[ci] > 0)
	}
	if lie < DEER.herd || feed == 0 || water == 0 {
		fmt.printfln("no large animal: %s, but the island cannot keep a herd: %s", arrival_words(DEER.name),
			"it has no fresh water" if water == 0 else "it has no open ground to feed on" if feed == 0 else fmt.tprintf("it has sheltered wood to lie up in in only %d squares of %.0f m, and a herd needs %d", lie, DEER.across, DEER.herd))
		return
	}

	// Only allocate compact land-indexed trail-routing scratch and worn/ford tables once the island keeps deer.
	trails.worn = make([]u16, n_ord)
	trails.ford = make([]i32, n_ord)
	trails.cost = make([]f32, n_ord)
	trails.first = make([]i32, n_ord)
	trails.back = make([]i32, n_ord)
	trails.seen = make([]u32, n_ord)
	trails.going = make([]Going, n_ord)
	walk_edges := make([][8]f32, n_ord)
	defer {
		delete(trails.cost); delete(trails.first); delete(trails.back); delete(trails.seen)
		delete(trails.going); delete(walk_edges)
		trails.cost, trails.first, trails.back, trails.seen, trails.going = nil, nil, nil, nil, nil
	}
	slice.fill(trails.first, -1)

	// Each bed's routes: to water, to feed and to the bed beside it to the east or the south, as the
	// seed has it, each laid as it is found so that the next is drawn to it. A stream crossed on the
	// way is a ford.
	Walk_Ctx :: struct { g: ^Grid, dm: Fast_Div, edges: [][8]f32 }
	wctx := Walk_Ctx{g = g, dm = dm, edges = walk_edges}
	shared(len(g.order), 2048, &wctx, proc(wc: ^Walk_Ctx, lo, hi: int) {
		g, n, dm := wc.g, wc.g.n, wc.dm
		d_orth, d_diag := g.d, g.d*math.SQRT_TWO
		z_raw := raw_data(g.z)
		sea_raw := raw_data(g.sea)
		slope_raw := raw_data(land.slope)
		wade_raw := raw_data(trails.wade)
		edges := raw_data(wc.edges)
		offsets := OFFSETS
		#no_bounds_check for ci in g.order[lo:hi] {
			c := int(ci)
			cx, cy := fast_divmod(c, dm)
			li := land_idx_xy(cx, cy)
			trails.going[li] = going(c)
			zc, sc := z_raw[c], slope_raw[c]
			for o, k in offsets {
				x, y := cx + o.x, cy + o.y
				if x < 1 || y < 1 || x >= n - 1 || y >= n - 1 {
					edges[li][k] = -1
					continue
				}
				b := y*n + x
				if sea_raw[b] {
					edges[li][k] = -1
					continue
				}
				step, steep := d_orth, max(sc, slope_raw[b])
				if k >= 4 {
					if wade_raw[land_idx_xy(x, cy)] > 0 && wade_raw[land_idx_xy(cx, y)] > 0 {
						edges[li][k] = -1
						continue
					}
					step = d_diag
					steep = max(steep, slope_raw[c + o.x], slope_raw[c + o.y*n])
				}
				edges[li][k] = walking(abs(z_raw[b] - zc)/step, steep)
			}
		}
	})
	links := make([]u8, n_ord, context.temp_allocator)   // bit k: a trail runs to the neighbour OFFSETS[k]
	path := make([dynamic]int, context.temp_allocator)
	age := region.history[len(region.history) - 1].steps*region.history[len(region.history) - 1].years   // since the sea last moved: a guess
	routes, fords := 0, 0
	for b, k in beds do if b >= 0 do for want in End {
		to := -1
		if want == .Bed {
			east := int(hash(i32(k), 0, seed + 801) & 1)
			x, y := k%side + east, k/side + 1 - east
			if x >= side || y >= side || beds[y*side + x] < 0 do continue
			to = beds[y*side + x]
		}
		end := trace(b, to, want, feeds, walk_edges, dm)
		if end < 0 do continue
		clear(&path)
		for c := end; c >= 0; c = int(trails.back[land_idx(c)]) do append(&path, c)
		f := Feature{kind = .Trail, at = middle_of(g, b), to = middle_of(g, end), level = -1e9, age = age, cause = -1}
		for c, j in path {
			f.level = max(f.level, g.z[c])   // its highest point
			if abs(land.slid[c]) > 0.5 && landslide.feature < len(region.features) do f.age = min(f.age, region.features[landslide.feature].age)
			if j == 0 do continue
			f.size += span(g, c, path[j - 1])
			ci_l, pi_l := land_idx(c), land_idx(path[j - 1])
			for o, d in OFFSETS do if path[j - 1] == c + o.y*n + o.x do links[ci_l] |= 1 << u8(d)
			for o, d in OFFSETS do if c == path[j - 1] + o.y*n + o.x do links[pi_l] |= 1 << u8(d)
		}
		f.measured = {{"minutes for a person to walk it", trails.cost[land_idx(end)]/60}, {"metres from its lower end to its highest point", f.level - min(g.z[b], g.z[end])}, {"routes before it", f32(routes)}}
		id := len(region.features)
		append(&region.features, f)
		routes += 1
		for c, j in path {
			li := land_idx(c)
			trails.worn[li] += 1
			if trails.first[li] < 0 do trails.first[li] = i32(id)
			if j == 0 || j == len(path) - 1 || trails.wade[li] == 0 || trails.ford[li] > 0 do continue
			at, lip := lips[c]   // the trail crosses on the lip, or where the tracer took it
			if !lip do at = node(c)
			r, _ := river_near(at.x, at.y)
			append(&region.features, Feature{kind = .Ford, at = {f64(at.x), f64(at.y)}, reach = r.half, size = 2*r.half, level = r.bank - FREEBOARD, age = age, cause = id,
				measured = {{"seconds to wade it", trails.wade[li]}, {"metres deep where it is crossed", math.sqrt(max((trails.wade[li] - 4)/(2*r.half) - 1, 0)/100)}, {"km² drained above it", g.area[c]/1e6}}})
			trails.ford[li] = i32(len(region.features))
			fords += 1
		}
	}

	// The network as lines: chains of cells between the places where trails meet, end or ford, eased
	// and rounded at their corners as a river is, so they keep near the cells the routes chose.
	walked := slice.clone(links, context.temp_allocator)
	OPPOSITE, offsets := [8]u8{1, 0, 3, 2, 7, 6, 5, 4}, OFFSETS
	length: f32
	for pass in 0..<2 do for start in 0..<n*n {
		sli := land_idx(start)
		if sli == 0 do continue
		for walked[sli] != 0 && (pass == 1 || bits.count_ones(links[sli]) != 2 || trails.ford[sli] > 0) {
			pts := make([dynamic][2]f32, context.temp_allocator)
			append(&pts, node(start))
			c, least := start, start   // the cell along it fewest routes have worn
			cli, lli := sli, sli
			for {
				d := bits.count_trailing_zeros(walked[cli])
				next := c + offsets[d].y*n + offsets[d].x
				nli := land_idx(next)
				walked[cli] &~= 1 << d
				walked[nli] &~= 1 << OPPOSITE[d]
				append(&pts, node(next))
				c, cli = next, nli
				if trails.worn[cli] < trails.worn[lli] do least, lli = c, cli
				if bits.count_ones(links[cli]) != 2 || walked[cli] == 0 || trails.ford[cli] > 0 do break   // a ford stays where it is
			}
			for _ in 0..<2 {
				before := pts[0]
				for i in 1..<len(pts) - 1 do before, pts[i] = pts[i], (before + 2*pts[i] + pts[i + 1])/4
			}
			for _ in 0..<2 {
				out := make([dynamic][2]f32, 0, 2*len(pts), context.temp_allocator)
				append(&out, pts[0])
				for i in 0..<len(pts) - 1 do append(&out, math.lerp(pts[i], pts[i + 1], f32(0.25)), math.lerp(pts[i], pts[i + 1], f32(0.75)))
				append(&out, pts[len(pts) - 1])
				pts = out
			}
			for i in 0..<len(pts) - 1 {
				a, b := pts[i], pts[i + 1]
				length += linalg.length(b - a)
				append(&trails.segments, Trail_Segment{a, b, trails.first[lli], trails.worn[lli]})
			}
		}
	}
	shrink_dyn(&trails.segments)
	// Pack trail segments into a contiguous CSR table via 2-pass counting sort (zero trail buckets allocated).
	rside := rivers.side
	nb := rside*rside
	trails.fast_off = make([]i32, nb + 1)
	offs := raw_data(trails.fast_off)
	rim := f32(region.size/2)
	for s in trails.segments {
		lo, hi := linalg.min(s.a, s.b) - TRAIL_REACH + rim, linalg.max(s.a, s.b) + TRAIL_REACH + rim
		bx0, bx1 := max(int(lo.x)/BUCKET, 0), min(int(hi.x)/BUCKET, rside - 1)
		bz0, bz1 := max(int(lo.y)/BUCKET, 0), min(int(hi.y)/BUCKET, rside - 1)
		for bz in bz0..=bz1 {
			row := bz*rside
			for bx in bx0..=bx1 do offs[row + bx + 1] += 1
		}
	}
	total := i32(0)
	for i in 0..<nb {
		c := offs[i + 1]
		offs[i + 1] = total + c
		total += c
	}
	trails.fast_entries = make([]Trail_Entry, int(total))
	if total > 0 {
		wpos := make([]i32, nb, context.temp_allocator)
		copy(wpos, trails.fast_off[:nb])
		wptr := raw_data(wpos)
		entries := raw_data(trails.fast_entries)
		for s, id in trails.segments {
			ab := s.b - s.a
			entry := Trail_Entry{
				min_x = min(s.a.x, s.b.x) - 1e-3,
				max_x = max(s.a.x, s.b.x) + 1e-3,
				min_z = min(s.a.y, s.b.y) - 1e-3,
				max_z = max(s.a.y, s.b.y) + 1e-3,
				ax    = s.a.x,
				az    = s.a.y,
				abx   = ab.x,
				abz   = ab.y,
				denom = max(ab.x*ab.x + ab.y*ab.y, 1e-6),
				id    = i32(id),
			}
			lo, hi := linalg.min(s.a, s.b) - TRAIL_REACH + rim, linalg.max(s.a, s.b) + TRAIL_REACH + rim
			bx0, bx1 := max(int(lo.x)/BUCKET, 0), min(int(hi.x)/BUCKET, rside - 1)
			bz0, bz1 := max(int(lo.y)/BUCKET, 0), min(int(hi.y)/BUCKET, rside - 1)
			for bz in bz0..=bz1 {
				row := bz*rside
				for bx in bx0..=bx1 {
					bidx := row + bx
					p := wptr[bidx]
					wptr[bidx] = p + 1
					entries[p] = entry
				}
			}
		}
	}
	fmt.printfln("%s: %d routes from %d beds traced in %.0f ms, %.1f km of trail, %.0f m in each km² of land, %d fords", DEER.name, routes, len(beds) - slice.count(beds, -1),
		time.duration_milliseconds(time.since(started)), length/1000, length/(f32(len(g.order))*g.d*g.d/1e6), fords)
}

// Metres to the middle of the nearest trail, if one is within reach, and its segment.
trail_near :: proc(x, z: f64, seg: ^i32 = nil) -> (d: f32) #no_bounds_check {
	d = ANY
	if len(trails.segments) == 0 do return
	rim := region.size*0.5
	if x < -rim || z < -rim do return
	bx, bz := int(x + rim) >> 6, int(z + rim) >> 6
	if bx >= rivers.side || bz >= rivers.side do return
	px, pz := f32(x), f32(z)
	bidx := bz*rivers.side + bx
	best_d2 := f32(1e30)
	if len(trails.fast_off) > bidx + 1 {
		lo, hi := int(trails.fast_off[bidx]), int(trails.fast_off[bidx + 1])
		entries := raw_data(trails.fast_entries)
		for ei in lo..<hi {
			e := entries[ei]
			if d < ANY && (px < e.min_x - d || px > e.max_x + d || pz < e.min_z - d || pz > e.max_z + d) do continue
			apx, apz := px - e.ax, pz - e.az
			t := clamp((apx*e.abx + apz*e.abz)/e.denom, 0, 1)
			dx, dz := apx - e.abx*t, apz - e.abz*t
			if e2 := dx*dx + dz*dz; e2 < best_d2 {
				if dist := math.sqrt(e2); dist < d {
					best_d2, d = e2, dist
					if seg != nil do seg^ = e.id
				}
			}
		}
		return
	}
	p := [2]f32{px, pz}
	for id in trails.buckets[bidx] {
		s := trails.segments[id]
		ab, ap := s.b - s.a, p - s.a
		dv := ap - ab*clamp(linalg.dot(ap, ab)/max(linalg.dot(ab, ab), 1e-6), 0, 1)
		if e2 := dv.x*dv.x + dv.y*dv.y; e2 < best_d2 {
			if dist := math.sqrt(e2); dist < d {
				best_d2, d = e2, dist
				if seg != nil do seg^ = id
			}
		}
	}
	return
}

// What lies at one end of a trail, in words.
place_words :: proc(at: [2]f64) -> string {
	c := land_cell(at.x, at.y)
	li := land_idx(c)
	if land.lake[c] > 0 do return "the lake"
	if len(trails.ford) > 0 && trails.ford[li] > 0 do return "the ford"
	if len(trails.wade) > 0 && trails.wade[li] > 0 do return "the stream"
	k := Community_Kind(land.community[c])
	return fmt.tprintf("the %s %s", COMMUNITIES[k].name, "on a spur" if land.hump[c] > 4 else "in a hollow" if land.hump[c] < -4 else "on a slope")
}

// The trail or ford at a point, in a sentence, as --why prints it.
trail_words :: proc(x, z: f64) {
	li := land_idx(land_cell(x, z))
	if len(trails.ford) > 0 do if k := trails.ford[li]; k > 0 {
		f := region.features[k - 1]
		worn := trails.worn[li] if len(trails.worn) > 0 else 0
		fmt.printfln("%s a stream %.0f m wide draining %.1f km², %.0f m off at %.0f, %.0f: it is %.2f m deep there and takes a person %.0f s to wade. %d deer trails meet at it; the first came from %s.", "at a ford, where deer cross" if f.measured[1].value < 0.6 else "where deer swim",
			f.size, f.measured[2].value, math.hypot(f.at.x - x, f.at.y - z), f.at.x + f64(region.origin.x), f.at.y + f64(region.origin.y), f.measured[1].value, f.measured[0].value, worn, place_words(region.features[f.cause].at))
	}
	seg := i32(-1)
	d := trail_near(x, z, &seg)
	if seg < 0 || d > TRAIL_REACH do return
	s := trails.segments[seg]
	f := region.features[s.route]
	fmt.printfln("%.1f m from the middle of a %s trail worn by %d route%s, about %s years old. The first was from %s at %.0f m to %s at %.0f m, %.0f m off: %.0f m long, %.0f minutes for a person, over a high point of %.0f m.", d, DEER.name,
		s.worn, "" if s.worn == 1 else "s", years(f.age), place_words(f.at), land_at(land.z[0], land.n, f.at.x, f.at.y), place_words(f.to), land_at(land.z[0], land.n, f.to.x, f.to.y), math.hypot(f.to.x - x, f.to.y - z), f.size, f.measured[0].value, f.level)
}
