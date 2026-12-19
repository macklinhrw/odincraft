package main

import "core:math"
import "core:os"

// Scratch trials on ridge and inlet islands. Headwaters also applies to cones.
// Read once per island, after drawing its phases and before reporting them.
Range_Trial :: enum { Control, Blocks, Heads, Both, Pulse, Blocks_Pulse, Graded, Shoulders, Fork }
range_trial :: proc() {
	belt := region.kind == "ridge" || region.kind == "inlets"
	if !belt && region.kind != "cone" do return
	mode := os.get_env("RANGES", context.temp_allocator)
	if mode == "heads" do region.trial = .Heads
	if mode == "graded" do region.trial = .Graded
	if !belt do return
	switch mode {
	case "blocks": region.trial = .Blocks
	case "both": region.trial = .Both
	case "pulse": region.trial = .Pulse
	case "shoulders": region.trial = .Shoulders
	case "surge": region.trial = .Blocks_Pulse
	case "fork": region.trial = .Fork
	}
	if region.trial == .Pulse || region.trial == .Blocks_Pulse || region.trial == .Shoulders {
		// Defer 5% or 12% of the long initial phase's rise to the 90 kyr before drowning.
		old, young := &region.history[0], &region.history[2]
		later := old.uplift*(0.05 if region.trial == .Shoulders else 0.12)
		old.uplift -= later
		young.uplift += later*old.years*old.steps/(young.years*young.steps)
	}
}

// Apply the multiplier last, after dt/run. Reordering the floating point
// products can change which way a cell drains in a later step.
trial_incision :: #force_inline proc(rate, area: f32) -> f32 {
	f := rate
	#partial switch region.trial {
	case .Heads, .Both: f *= 0.25 + 1.3*smoothstep(4000, 60_000, area)
	case .Graded, .Shoulders: f *= math.pow(max(area, 1)/60_000, -0.2)
	}
	return f
}

// A broken belt of uplift. Two overlapping lengths of the main range step
// across one another, and a shorter strand rises on the long flank.
// Dimensions are on the same reference island as the kind's width and bend.
redistribute :: proc(g: ^Grid) {
	split :: bit_set[Range_Trial]{.Blocks, .Both, .Blocks_Pulse, .Shoulders, .Fork}
	if region.trial not_in split do return
	sh, k := region.shape, REFERENCE/region.size
	draw :: proc(i: i32) -> f64 { return f64(hash01(i, 0, seed + 4319)) }
	pass := 1450*(draw(1) - 0.5)
	step := (0.65 + 0.55*draw(2))*(1 if draw(3) < 0.5 else -1)
	splay := 3700*(draw(4) - 0.5)
	lean := 0.9*(draw(5) - 0.5)
	open_to := 1.0 if draw(6) < 0.5 else -1.0
	gap, share := 1.9 + draw(7), 0.34 + 0.24*draw(8)
	old, changed: f64
	for &u, c in g.uplift {
		if u <= 0 do continue
		x := (f64(c%g.n) + 0.5)*f64(g.d)*k - REFERENCE/2
		z := (f64(c/g.n) + 0.5)*f64(g.d)*k - REFERENCE/2
		// On 2ee5769 undo the original belt in its own regional frame.
		phase, skew: f64
		when #defined(along_range) {
			x, z = along_range(x, z)
			phase, skew = sh.bend_phase, sh.skew
		}
		axis := sh.axis + sh.bend*math.sin(x/sh.bend_wave + phase) + sh.wander*f64(fbm(x, 0, sh.wander_wave, 1, 2, seed + 2))
		y := (z - axis)/sh.width
		original := y/(1 + (skew if y > 0 else -skew))
		old += f64(u)
		// Divide out the old band, retaining its rate and lateral variations.
		rate := f64(u)/(sh.floor + sh.ridge*math.exp(-original*original))
		strand :: proc(x, y: f64) -> f64 { return math.exp(-x*x - y*y) }
		if region.trial == .Fork {
			// Divide the same cross section into narrower arms as they separate.
			t := clamp((open_to*x - pass + 1900)/3500, 0, 1)
			fan := t*t*(3 - 2*t)
			width := 1 - 0.46*fan
			back := y - gap*fan
			a := strand(0, original/width)
			b := strand(0, back/(width*(1 + (skew if back > 0 else -skew))))
			u = f32(rate*(sh.floor + sh.ridge*((1 - share)*a + share*b)/width))
		} else {
			a := strand((x - pass + 1660)/1370, (y - 0.4 - 0.55*step)/0.81)
			b := strand((x - pass - 1590)/1460, (y - 0.4 + 0.55*step)/0.72)
			d := strand((x - splay)/1500, (z + 0.24*axis - 1090 - lean*(x - splay))/(0.66*sh.width))
			u = f32(rate*(0.82*sh.floor + sh.ridge*(1.32*a + 1.06*b + 0.98*d)))
		}
		changed += f64(u)
	}
	// Preserve the integral over the original land on each newly made grid.
	if changed > 0 do for &u in g.uplift do u *= f32(old/changed)
}
