package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"

// A drain in soluble rock and the empty way a lava flow left behind.
// Both keep the same outline as a coastal hollow. The routes are in the
// island's own metres. See docs/interesting-world/notes/inland-caves.md.
Passage_Row :: struct {
	name: string,
	host: []Window,
	most: int,
}
PASSAGES := #partial [Feature_Kind]Passage_Row{
	.Karst = {"solution cave", {{.Soluble, 0, 1, 0}, {.Through, 0.0004, ANY, 0}, {.Inland, 48, ANY, 0}}, 2},
	.Tube = {"lava tube", {{.Volcanic, 0, 1, 0}, {.Slope, 0.05, 0.43, 0.05}, {.Inland, 64, ANY, 0}}, 2},
}

Section :: struct {
	p: [2]f64,
	y: f32,         // water surface or floor of the flow
	flow: f32,      // m³/s arriving underground
	parent: int,    // index of the section joined, -1 at the first
}

// Work upstream from a low window in the rock. Each arm follows actual
// groundwater transfers, including a feeder of the main arm if one exists.
// Where water carries on in smaller pores the traversable section stops.
solution :: proc(start: int, sections: []Section) -> int {
	g, c := land.grid, start
	at := middle_of(g, c)
	if h := g.z[c]; h < 6 || h > 75 || land.hydro[c].base > 0 || rivers.stream[c] do return 0
	sections[0] = {at, g.z[c] - 4.8, land.hydro[c].through, -1}
	n, join, branch := 1, -1, -1
	for arm in 0..=1 {
		if arm == 1 && branch < 0 do break
		prev := n - 1 if arm == 0 else join
		for step in 0..<(10 if arm == 0 else 5) {
			if arm != 0 && step == 0 {
				c = branch
			} else {
				first, second := -1, -1
				cx, cz := c%g.n, c/g.n
				for o in OFFSETS {
					nx, nz := cx + o.x, cz + o.y
					if nx < 0 || nz < 0 || nx >= g.n || nz >= g.n do continue
					j := nz*g.n + nx
					if g.next[j] != i32(c) || land.hydro[j].through <= 0 || land.hydro[j].base > 0 || rivers.stream[j] do continue
					if first < 0 || land.hydro[j].through > land.hydro[first].through do second, first = first, j
					else if second < 0 || land.hydro[j].through > land.hydro[second].through do second = j
				}
				if first < 0 do break
				if arm == 0 && step >= 2 && step <= 7 && second >= 0 && (branch < 0 || land.hydro[second].through > land.hydro[branch].through) do branch, join = second, prev
				c = first
			}
			p := middle_of(g, c) + [2]f64{f64(g.jitter[c].x), f64(g.jitter[c].y)}*10
			b := sections[prev]
			// The centre follows a gentle hydraulic gradient below the
			// valley, independently of the bed the surface stream would use.
			y := b.y + clamp((g.z[c] - b.y - 6)*0.28, 0.18, 1.7)
			if g.z[c] - y < 3 || g.z[c] - y > 28 do break
			sections[n] = {p, y, land.hydro[c].through, prev}
			prev = n
			n += 1
		}
		if n < 6 do return 0
	}
	return n
}

// Follow the downhill flank at the date of emplacement. Restore later
// uplift and sea rise. Choose an exposed flow in the edifice, rejecting
// a route as soon as erosion has removed it or the lava ran out.
lava_run :: proc(c: int, sections: []Section) -> (n: int, age: f32) {
	a := middle_of(land.grid, c)
	if region.on_continent && len(region.vents) == 0 {
		// Continental lava tube near a volcanic arc vent or flood basalt flank: trace downhill in basalt.
		b := math.to_radians(f64(land.facing[c]))
		dir := [2]f64{math.sin(b), -math.cos(b)}
		across := [2]f64{-dir.y, dir.x}
		gx, gz := grid_world_cell(land.grid, c)
		hs := hash_seed()
		steps := 8 + int(hash(gx, gz, hs + 754)%9)
		age = 15_000
		margin := region.size/2 - 32
		for i in 0..<steps {
			hx, hz := hash_pos(a.x + f64(i)*9, a.y)
			p := a + dir*f64(i)*9 + across*f64(fbm(hx, hz, 42, 1, 2, hs + 756))*5
			if abs(p.x) > margin || abs(p.y) > margin do break
			gr := ground(p.x, p.y, 1)
			y := gr.h - 7
			if y < 3 || gr.water > gr.h do break
			if rock_in(y, gr.under, 0) != .Basalt || rock_in(y + 3, gr.under, 0) != .Basalt do break
			if i > 0 && (y >= sections[i - 1].y || y < sections[i - 1].y - 6) do break
			sections[i] = {p, y, 0, i - 1}
			if i >= 6 do n = i + 1
		}
		return
	}
	#reverse for v in region.vents {
		d := a - v.at
		if linalg.length(d) < f64(v.crater) + 12 do continue
		dir := linalg.normalize0(d)
		across := [2]f64{-dir.y, dir.x}
		rise, lift: f32
		age = 0
		for p in region.history[v.phase + 1:] {
			age += p.years*p.steps
			rise += p.sea
			lift += p.years*p.steps*p.uplift
		}
		offset: f32
		for i in 0..<8 + int(hash(i32(c), i32(v.phase), seed + 754)%9) {
			p := a + dir*f64(i)*9 + across*f64(fbm(a.x + f64(i)*9, a.y, 42, 1, 2, seed + 756))*5
			top, thick := vent_top(v, p.x, p.y)
			surface := top + uplift_at(p.x, p.y, shore(p.x, p.y))*lift - rise
			gr := ground(p.x, p.y, 1)
			if i == 0 do offset = max(6, surface - gr.h + 7)
			y := surface - offset
			if thick < offset + 1 || y < 3 || gr.h - y > 20 || gr.h - y < 2 || gr.water > gr.h do break
			if rock_in(y, gr.under, 0) != .Basalt || rock_in(y + 3, gr.under, 0) != .Basalt do break
			if i > 0 && (y >= sections[i - 1].y || y < sections[i - 1].y - 6) do break
			sections[i] = {p, y, 0, i - 1}
			if i >= 6 do n = i + 1
		}
		if n > 0 do return
	}
	return
}

// Count only connected chambers with enough air to stand in. The stream
// must itself be face connected all the way through each junction.
passage_check :: proc(h: Hollow, path: []Section) -> (entrance: int, ok: bool) #no_bounds_check {
	n := int(h.w)
	dm := fast_div_make(n)
	index :: proc(h: Hollow, s: Section) -> int {
		return (int(math.floor(s.p.y)) - int(h.z0))*int(h.w) + int(math.floor(s.p.x)) - int(h.x0)
	}
	start := index(h, path[0])
	if s := h.span[start]; s[1] <= s[0] do return
	seen := make([]bool, n*n, context.temp_allocator)
	queue := make([dynamic]int, 0, min(n*n, 4096), context.temp_allocator)
	head :: #force_inline proc(s: [3]i16) -> i16 { return max(i16) if s[1] == s[2] else s[1] }
	span := raw_data(h.span)
	stage := raw_data(h.stage)
	seen_raw := raw_data(seen)
	for wet in ([2]bool{true, false}) {
		if wet && h.stage == nil do continue
		if wet && stage[start] <= 0 do return
		clear(&queue)
		slice.fill(seen, false)
		seen_raw[start] = true
		append(&queue, start)
		for i := 0; i < len(queue); i += 1 {
			k := queue[i]
			a := span[k]
			kx, _ := fast_divmod(k, dm)
			for j in ([4]int{k - n, k + n, k - 1, k + 1}) {
				if j < 0 || j >= n*n || seen_raw[j] || (wet && stage[j] <= 0) do continue
				jx, _ := fast_divmod(j, dm)
				if abs(jx - kx) > 1 do continue
				b := span[j]
				if b[1] <= b[0] || abs(a[0] - b[0]) > 1 || min(head(a), head(b)) < max(a[0], b[0]) + 2 do continue
				seen_raw[j] = true
				append(&queue, j)
			}
		}
		for p in path do if !seen_raw[index(h, p)] do return
		if wet do for &st, i in h.stage do if !seen_raw[i] do st = 0
	}
	sx, sy := fast_divmod(start, dm)
	roofed, open, nearest := 0, 0, max(int)
	for &s, k in h.span do if s[1] > s[0] {
		if !seen_raw[k] {
			s[0], s[1] = 0, 0
			continue
		}
		if s[1] < s[2] {
			roofed += 1
		} else {
			open += 1
			// A way back to the hillside in single steps.
			kx, ky := fast_divmod(k, dm)
			for j in ([4]int{k - n, k + n, k - 1, k + 1}) {
				if j < 0 || j >= n*n || abs(j%n - k%n) > 1 do continue
				b := span[j]
				if b[1] > b[0] || b[2] == 0 || abs(b[2] - s[0]) > 1 do continue
				if d := abs(ky - sy) + abs(kx - sx); d < nearest do entrance, nearest = k, d
			}
		}
	}
	return entrance, nearest < max(int) && open >= 8 && roofed > 120 && roofed > 2*open
}

// Carve a continuous section around each segment. At a confluence both
// approaches meet at the same level. A lower slot between two dry ledges
// holds the stream. Under a former flow a wider, flatter floor remains.
passage_carve :: proc(kind: Feature_Kind, path: []Section, age: f32) -> bool {
	lo, hi := path[0].p, path[0].p
	length: f32
	low, high := path[0].y, path[0].y
	for b in path[1:] {
		lo, hi = linalg.min(lo, b.p), linalg.max(hi, b.p)
		low, high = min(low, b.y), max(high, b.y)
		length += f32(linalg.length(b.p - path[b.parent].p))
	}
	// Each feeder joins an earlier section. Widen at their shared parent,
	// so changing the number of samples cannot move a chamber up the valley.
	join := -1
	for b, i in path do if b.parent >= 0 && b.parent != i - 1 do join = b.parent
	PAD :: 18
	n := int(math.ceil(max(hi.x - lo.x, hi.y - lo.y))) + 2*PAD
	h := Hollow{feature = len(region.features), x0 = i32(math.floor(lo.x)) - PAD, z0 = i32(math.floor(lo.y)) - PAD, w = i32(n)}
	if hollow_overlaps(h) do return false
	h.span = make([][3]i16, n*n)
	wet := kind == .Karst
	if wet do h.stage = make([]f32, n*n)
	kept := false
	defer if !kept {
		delete(h.span)
		if wet do delete(h.stage)
	}
	// Store the rock beside the cut too. Outside this strip an unset
	// top means the ordinary land must answer a query for the sky.
	P_Ctx :: struct {
		h:    ^Hollow,
		path: []Section,
		n:    int,
		wet:  bool,
		join: int,
	}
	pctx := P_Ctx{&h, path, n, wet, join}
	shared(n, max(n/16, 4), &pctx, proc(pc: ^P_Ctx, lo, hi: int) {
		h := pc.h
		path := pc.path
		n, wet := pc.n, pc.wet
		span := raw_data(h.span)
		stage := raw_data(h.stage)
		#no_bounds_check for py in lo..<hi {
			z := f64(h.z0) + f64(py) + 0.5
			row := py*n
			for px in 0..<n {
				k := row + px
				x := f64(h.x0) + f64(px) + 0.5
				p := [2]f64{x, z}
				near, y, q := f64(1e6), f32(0), f32(0)
				for b in path[1:] {
					a := path[b.parent]
					d := b.p - a.p
					t := clamp(linalg.dot(p - a.p, d)/linalg.dot(d, d), 0, 1)
					if r := linalg.length2(p - a.p - t*d); r < near do near, y, q = r, math.lerp(a.y, b.y, f32(t)), math.lerp(a.flow, b.flow, f32(t))
				}
				if near > 16*16 do continue
				hall: f32
				if wet && pc.join >= 0 {
					dist := f32(linalg.length(p - path[pc.join].p))
					hall = 1 - smoothstep(3, 21, dist)
				}
				if near > 11*11 && hall == 0 do continue
				gr := ground(x, z, 1)
				top := math.round(gr.h)
				span[k][2] = i16(top)
				if gr.water > top || top < y + 1 do continue
				r := f32(math.sqrt(near))
				worn := fbm(x, z, 18, 1, 3, seed + 757)
				bay := smoothstep(0.1, 0.75, fbm(x, z, 39, 1, 2, seed + 758))
				// The banks have different outlines even where the drain is straight.
				// Basalt has a flat run between raised margins under an arched crust.
				width := (4.2 + min(24*math.sqrt(q), 2) + 3.6*bay + 7*hall if wet else 4.1 + 2.7*bay) + 1.7*worn
				if r >= width do continue
				u := r/width
				scallop := fbm(x, z, 10, 1, 2, seed + 759)
				head := (5.1 + 3.6*bay + 4.2*hall if wet else 4.8 + 2.5*bay) + 1.5*scallop
				roof := math.round(y + head*math.sqrt(1 - u*u))
				floor := math.round(y + 1.4*smoothstep(0.48, 0.95, u))
				radius := 1.2 + min(12*math.sqrt(q), 1.3) + 0.7*worn + 5*hall
				channel := wet && r <= radius
				if channel {
					// Scour a pool without moving the hydraulic gradient, including
					// at the junction where the arms have to meet at the same level.
					depth := 0.20 + 1.65*hall*(1 - smoothstep(0.1, 1, r/radius))
					floor = max(0, math.floor(y - depth))
				} else if wet {
					floor = max(math.ceil(y), math.round(y + 1.8*u*u + worn))
				}
				// A thin lid fails. A talus apron climbs away from the channel.
				if top - roof < 2 && top - y >= 6 && (u > 0.6 || scallop < 0.15) {
					roof = top - 2
				}
				if top - roof < 2 || top - y < (4 if wet else 5) {
					roof = top
					if !channel do floor = min(top - 1, max(floor, math.round(y + max(0, r - (1.4 if wet else 0.35)))))
				}
				if roof <= floor || roof < top && roof - floor < 2 do continue
				// Test the rock through the full thickness of the opening. A
				// crossing dike can stop a tube or leave a rib dividing it.
				for j := floor; j < roof; j += 1 {
					m := rock_in(j + 0.5, gr.under, 0)
					if !(m == .Reef || m == .Limestone if wet else m == .Basalt) {
						roof = j
						break
					}
				}
				if roof <= floor || roof < top && (roof - floor < 2 || top - roof == 1) do continue
				span[k] = {i16(floor), i16(roof), i16(top)}
				if channel do stage[k] = y
			}
		}
	})
	entrance, ok := passage_check(h, path)
	if !ok do return false
	at := [2]f64{f64(h.x0) + f64(entrance%n), f64(h.z0) + f64(entrance/n)}
	f := Feature{kind = kind, at = at, to = path[len(path) - 1].p, level = f32(h.span[entrance][0]), reach = length, cause = -1, age = age}
	for s in h.span do if s[1] > s[0] {
		f.size += f32(s[1] - s[0])
		f.measured[0].value += f32(int(s[1] == s[2]))
	}
	f.measured[0].what = "square metres open to daylight"
	f.measured[1] = {"metres of fall", high - low}
	f.measured[2] = {"litres per second underground at the low end", 1000*path[0].flow}
	append(&region.features, f)
	append(hollows, h)
	kept = true
	fmt.printfln("  %s at %.0f, %.0f, floor %.0f m, %.0f m of passage with %.0f m² open to daylight", PASSAGES[kind].name, at.x + f64(region.origin.x), at.y + f64(region.origin.y), f.level, f.reach, f.measured[0].value)
	return true
}

passages_make :: proc() {
	g := land.grid
	has_karst, has_volcanic := false, false
	if region.on_continent {
		if g.bodies != nil {
			for ci in g.order {
				prov := g.bodies[ci].prov
				if prov == .Limestone_Karst do has_karst = true
				if prov == .Volcanic_Arc || prov == .Flood_Basalt do has_volcanic = true
			}
		}
		if !has_volcanic {
			for v in known.vents {
				vp := world_of(v.at)
				if math.hypot(vp.x - f64(region.origin.x), vp.y - f64(region.origin.y)) < 25_000 {
					has_volcanic = true
					break
				}
			}
		}
	}
	margin := region.size/2 - 160
	hs := hash_seed()
	for row, kind in PASSAGES do if row.most > 0 {
		if region.on_continent {
			if kind == .Tube && !has_volcanic do continue
			if kind == .Karst && !has_karst do continue
		} else {
			if kind == .Tube && (region.story.laid != .Runny_Lava || len(region.vents) == 0) do continue
			if kind == .Karst {
				limestone := false
				for b in region.story.kinds do limestone ||= b.kind == .Reef || b.kind == .Limestone
				if !limestone do continue
			}
		}
		Spot :: struct { c: int, rank: f32 }
		spots := make([dynamic]Spot, context.temp_allocator)
		if region.on_continent && kind == .Tube {
			// On continental tiles, volcanic rock comes from geological province rather than story.drape.
			for ci in g.order {
				c := int(ci)
				at := middle_of(g, c)
				if abs(at.x) > margin || abs(at.y) > margin do continue
				if g.bodies[c].prov != .Volcanic_Arc && g.bodies[c].prov != .Flood_Basalt do continue
				if land.slope[c] < 0.05 || land.slope[c] > 0.43 || land.inland[c] < 64 do continue
				gx, gz := grid_world_cell(g, c)
				append(&spots, Spot{c, hash01(gx ~ (gz*31), i32(kind), hs + 751)})
			}
		} else {
			for s, i in hosts(row.host) do if s > 0.5 {
				c := g.order[i]
				if region.on_continent {
					at := middle_of(g, int(c))
					if abs(at.x) > margin || abs(at.y) > margin do continue
					gx, gz := grid_world_cell(g, int(c))
					rank := hash01(gx ~ (gz*31), i32(kind), hs + 751)
					if kind == .Karst do rank *= land.hydro[c].through
					append(&spots, Spot{int(c), rank})
				} else {
					rank := hash01(c, i32(kind), seed + 751)
					if kind == .Karst do rank *= land.hydro[c].through
					append(&spots, Spot{int(c), rank})
				}
			}
		}
		slice.sort_by(spots[:], proc(a, b: Spot) -> bool { return a.rank > b.rank })
		made, trials := 0, 0
		for sp in spots {
			path: [16]Section
			count, age := 0, f32(0)
			if kind == .Karst do count = solution(sp.c, path[:])
			else do count, age = lava_run(sp.c, path[:])
			if count == 0 do continue
			if passage_carve(kind, path[:count], age) do made += 1
			trials += 1
			if made >= row.most || trials >= 32 do break
		}
	}
}

opened_hollow :: proc(x, z: i32) -> bool {
	#reverse for h in hollows {
		if region.features[h.feature].kind != .Karst && region.features[h.feature].kind != .Tube do break
		if x < h.x0 || z < h.z0 || x >= h.x0 + h.w || z >= h.z0 + h.w do continue
		s := h.span[(z - h.z0)*h.w + x - h.x0]
		return s[1] > s[0] && s[1] == s[2]
	}
	return false
}

passage_words :: proc(h: Hollow, f: Feature, k: i32) {
	s := h.span[k]
	fmt.printf("a %s with %.0f m of passage, %.0f m² open to daylight. ", PASSAGES[f.kind].name, f.reach, f.measured[0].value)
	if f.kind == .Karst do fmt.printf("Groundwater widened the soluble beds, carrying %.2f litres per second at the low end. ", f.measured[2].value)
	else do fmt.printf("A basalt flow drained beneath its crust about %s years ago. ", years(f.age))
	fmt.printf("The floor is at %d m", s[0])
	if s[1] < s[2] do fmt.printf(" with %d m of headroom", s[1] - s[0])
	else do fmt.print(" where the roof fell in")
	if h.stage != nil && h.stage[k] > 0 do fmt.printf(", the stream %.2f m deep", h.stage[k] - f32(s[0]))
	fmt.println(".")
}
