package main

import "core:math"
import "core:os"

// Scratch trials on ridge and inlet islands. Headwaters also applies to cones.
// Read once per island, before grid_make or any of its helpers starts.
Range_Trial :: enum { Control, Blocks, Heads, Both, Pulse, Blocks_Pulse, Graded, Shoulders }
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
	}
	if region.trial == .Pulse || region.trial == .Blocks_Pulse || region.trial == .Shoulders {
		// Defer 5% or 12% of the long initial phase's rise to the 90 kyr before drowning.
		old, young := &region.history[0], &region.history[2]
		later := old.uplift*(0.05 if region.trial == .Shoulders else 0.12)
		old.uplift -= later
		young.uplift += later*old.years*old.steps/(young.years*young.steps)
	}
}

// A broken belt of uplift. Two overlapping lengths of the main range step
// across one another, and a shorter strand rises on the long flank.
// Dimensions are on the same reference island as the kind's width and bend.
redistribute :: proc(g: ^Grid) {
	if region.trial != .Blocks && region.trial != .Both && region.trial != .Blocks_Pulse && region.trial != .Shoulders do return
	sh, k := region.shape, REFERENCE/region.size
	draw :: proc(i: i32) -> f64 { return f64(hash01(i, 0, seed + 4319)) }
	pass := 1450*(draw(1) - 0.5)
	step := (0.65 + 0.55*draw(2))*(1 if draw(3) < 0.5 else -1)
	splay := 3700*(draw(4) - 0.5)
	lean := 0.9*(draw(5) - 0.5)
	old, changed: f64
	for &u, c in g.uplift {
		if u <= 0 do continue
		x := (f64(c%g.n) + 0.5)*f64(g.d)*k - REFERENCE/2
		z := (f64(c/g.n) + 0.5)*f64(g.d)*k - REFERENCE/2
		axis := sh.axis + sh.bend*math.sin(x/sh.bend_wave) + sh.wander*f64(fbm(x, 0, sh.wander_wave, 1, 2, seed + 2))
		y := (z - axis)/sh.width
		old += f64(u)
		// Divide out the old band, retaining its rate and lateral variations.
		rate := f64(u)/(sh.floor + sh.ridge*math.exp(-y*y))
		strand :: proc(x, y: f64) -> f64 { return math.exp(-x*x - y*y) }
		a := strand((x - pass + 1660)/1370, (y - 0.4 - 0.55*step)/0.81)
		b := strand((x - pass - 1590)/1460, (y - 0.4 + 0.55*step)/0.72)
		d := strand((x - splay)/1500, (z + 0.24*axis - 1090 - lean*(x - splay))/(0.66*sh.width))
		u = f32(rate*(0.82*sh.floor + sh.ridge*(1.32*a + 1.06*b + 0.98*d)))
		changed += f64(u)
	}
	// Preserve the integral over the original land on each newly made grid.
	if changed > 0 do for &u in g.uplift do u *= f32(old/changed)
}
