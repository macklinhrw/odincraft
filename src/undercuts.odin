package main

import "core:math"
import "core:math/linalg"
import "core:slice"

// Waves attack a stack from both sides across its narrow waist. The jet
// of a fall attacks only the back of its pool. In either case work in the
// actual blocks of the host and keep just the cut that opens to the water.
undercuts_make :: proc() {
	for p in pillars {
		if p.top < 18 || p.r < 7 || p.long < 1.35 do continue
		axis := [2]f64{-p.along.y, p.along.x}
		high := min(0.42*p.top, 1.35*p.r)
		wide := 0.44*p.r*p.long
		// Water finds a joint slightly off centre. Leave the stack's
		// two feet different in breadth, with room for a flare at the mouth.
		centre := p.at + p.along*f64((hash01(i32(p.feature), 0, seed + 739) - 0.5)*0.68*wide)
		// Demand a continuous lintel between sound feet, even across
		// the wider of the two ends of the passage.
		sound := true
		for i := -math.ceil(wide + 3); i <= wide + 3; i += 0.5 {
			at := centre + p.along*f64(i)
			if ground(at.x, at.y, 1).h < high + 4 {
				sound = false
				break
			}
		}
		if sound && undercut(p.feature, centre, axis, -2, high, wide, 2.2*p.r) do break
	}
	// Keep the strongest jets by discharge times head. Sort a copy,
	// since spray uses the original index of a fall as part of its seed.
	large := make([dynamic]Drop, context.temp_allocator)
	for d in rivers.drops do if d.top - d.foot >= 10 && d.half >= 1.35 && d.foot > 0 do append(&large, d)
	slice.sort_by(large[:], proc(a, b: Drop) -> bool {
		return region.features[a.feature].size*(a.top - a.foot) > region.features[b.feature].size*(b.top - b.foot)
	})
	made := 0
	for d in large {
		height := d.top - d.foot
		// A dry shelf at the foot of the face. The channel above keeps
		// its own bed and water level. Never supply a second river here.
		deep := clamp(2*d.half + 0.12*height, 3, 9)
		if undercut(d.feature, {f64(d.lip.x), f64(d.lip.y)}, {f64(d.dir.x), f64(d.dir.y)}, i16(math.ceil(d.foot)), min(height*0.53, 11), 1.5*d.half + 2, deep) do made += 1
		if made == 4 do break
	}
}

undercut :: proc(feature: int, centre, outward: [2]f64, floor: i16, high, wide, deep: f32) -> bool {
	arch := region.features[feature].kind == .Stack
	half := i32(math.ceil(math.hypot(deep, 1.4*wide))) + 3
	h := Hollow{feature = feature, x0 = i32(math.floor(centre.x)) - half, z0 = i32(math.floor(centre.y)) - half, w = 2*half + 1}
	if hollow_overlaps(h) do return false
	n := int(h.w)
	h.span = make([][3]i16, n*n)
	// One connected room. Each column shares at least three blocks
	// of air above the pool or the sea with its four neighbours.
	start, nearest := -1, f32(1e9)
	lean := (hash01(i32(feature), 1, seed + 739) - 0.5)*1.2 if arch else 0
	for &s, k in h.span {
		x, z := f64(h.x0 + i32(k%n)) + 0.5, f64(h.z0 + i32(k/n)) + 0.5
		gr := ground(x, z, 1)
		top := i16(math.round(gr.h))
		if gr.h < SEA_SURFACE do top = min(top, -1)
		s[2] = top
		r := [2]f64{x, z} - centre
		v := f32(linalg.dot(r, outward))
		if abs(v) >= deep || (!arch && v > 2) do continue
		u := f32(r.y*outward.x - r.x*outward.y)
		rough := fbm(x, z, 6, 1, 2, seed + 737)
		q := (u + rough + 0.35*lean*v)/(wide*(1 + 0.16*abs(v)/deep))
		round := 1 - q*q
		if !arch do round -= min(v, 0)*min(v, 0)/(deep*deep)
		if round <= 0 || top <= floor do continue
		// A leaning joint, with deeper bites from the broken side.
		crown := high*math.sqrt(round)*(1 + lean*q) + 1.5*rough
		roof := i16(math.round(min(crown, high + 1))) + max(floor, 0)
		if roof < max(floor, 0) + 3 do continue
		if top - roof < 3 {
			if !arch do continue
			roof = top   // the low fringe of the stack has fallen into the sea
		}
		s[0], s[1] = floor, roof
		if d := u*u + v*v; d < nearest && roof < top do start, nearest = k, d
	}
	seen := make([]bool, n*n, context.temp_allocator)
	queue := make([dynamic]int, 0, n*n, context.temp_allocator)
	if start >= 0 {
		append(&queue, start)
		seen[start] = true
	}
	front, back := false, false
	for i := 0; i < len(queue); i += 1 {
		k := queue[i]
		for j in ([4]int{k - n, k + n, k - 1, k + 1}) {
			if j < 0 || j >= n*n || abs(j%n - k%n) > 1 || seen[j] do continue
			s := h.span[j]
			if s[1] > s[0] {
				seen[j] = true
				append(&queue, j)
			} else if s[2] <= floor {
				r := [2]f64{f64(h.x0 + i32(j%n)) + 0.5, f64(h.z0 + i32(j/n)) + 0.5} - centre
				v := f32(linalg.dot(r, outward))
				front ||= v > (0.25*deep if arch else -1)
				back ||= v < -0.25*deep
			}
		}
	}
	roofed := 0
	for &s, k in h.span {
		if !seen[k] do s[0], s[1] = 0, 0
		else if s[1] < s[2] do roofed += 1
	}
	if !front || arch && !back || roofed < (24 if arch else 8) {
		delete(h.span)
		return false
	}
	append(hollows, h)
	return true
}
