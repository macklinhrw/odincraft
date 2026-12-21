package main

import "core:math"
import "core:testing"

// Comprehensive verification suite for Tier 0 + Tier 1 + Tier 2 fluid simulation:
//   1. Bit-exact determinism across 1 vs 4 threads, sync vs async, 1x/2x/4x speeds & scrambled inputs.
//   2. Lake-at-rest well-balancing over 20 m submerged voxel steps & 20 m dry cliff walls.
//   3. D7 free-flowing rivers, player dam impoundment & coupled ballistic waterfall drying.
//   4. Tier 2 Preissmann slot pressurized U-bend equalization, mass conservation & CFL stability.
//   5. Tier 2 Darcy groundwater seepage through exposed `.Passes` sandstone vs impermeable mudstone.
//   6. 120 m/s chunk-streaming panning equilibrium under D7 (zero surges).
//   7. Stage 2 GPU export packing, cut-plane queries, parabolic cliff drops, swash, floating debris & clock phases.

@(private="file")
make_test_built :: proc(cx, cz: i32, floor_fn: proc(wx, wz: i32) -> (fl, hold: f32, sea, still, roof: bool)) -> (c: ^Chunk, b: Built) {
	c = new(Chunk)
	c.key = Key{0, cx, cz}
	c.ready = true
	b.key = c.key
	b.floor = make([]f32, WATER_CELLS)
	b.hold = make([]f32, WATER_CELLS)
	b.sea = make([]bool, WATER_CELLS)
	b.still = make([]bool, WATER_CELLS)
	b.roof = make([]bool, WATER_CELLS)
	for lz in i32(0)..<CHUNK {
		for lx in i32(0)..<CHUNK {
			k := water_local(lx, lz)
			b.floor[k], b.hold[k], b.sea[k], b.still[k], b.roof[k] = floor_fn(cx*CHUNK + lx, cz*CHUNK + lz)
		}
	}
	return
}

@(private="file")
free_test_built :: proc(b: ^Built) {
	delete(b.floor)
	delete(b.hold)
	delete(b.sea)
	delete(b.still)
	delete(b.roof)
}

// Helper to build a rich multi-chunk test scenario (river + boulder + waterfall + underground culvert + debris)
// for bit-exact determinism testing across thread counts and speeds.
@(private="file")
setup_determinism_world :: proc(wt: ^Water, num_threads: int) -> [dynamic]^Chunk {
	wt.num_threads = num_threads
	water_init(wt, nil)
	chunks := make([dynamic]^Chunk)

	// 4x2 = 8 chunks -> triggers multi-threaded parallel worker execution when num_threads == 4.
	for cz in i32(0)..<2 {
		for cx in i32(0)..<4 {
			c, b := make_test_built(cx, cz, proc(wx, wz: i32) -> (fl, hold: f32, sea, still, roof: bool) {
				// River channel along z in [12..20], sloping east with a boulder at (22, 16) and 4 m fall at x = 40.
				if wz >= 12 && wz <= 20 {
					if wx == 22 && wz == 16 {
						return 22.0, NO_WATER, false, false, false   // boulder causing eddies / vorticity
					}
					if wx <= 40 {
						fl = 18.0 - f32(wx)*0.025
						return fl, fl + 0.75, false, false, false
					}
					fl = 12.0 - f32(wx - 41)*0.015   // 5+ m drop into plunge pool
					return fl, fl + 0.9, false, false, false
				}
				// Secondary sea bay in chunk row cz == 1
				if wz >= 40 && wz <= 56 {
					fl = -4.0 + f32(abs(wz - 48))*0.5
					return fl, SEA_SURFACE, true, false, false
				}
				return 28.0, NO_WATER, false, false, false
			})
			vels := make([][2]f32, WATER_CELLS, context.temp_allocator)
			caps := make([]f32, WATER_CELLS, context.temp_allocator)
			for lz in i32(0)..<CHUNK {
				for lx in i32(0)..<CHUNK {
					k := water_local(lx, lz)
					if b.hold[k] > b.floor[k] && !b.sea[k] {
						vels[k] = {1.1, 0}
						caps[k] = 0.95
					}
				}
			}
			b.init_vel, b.q_caps = vels, caps
			water_load(wt, c, &b)
			free_test_built(&b)
			append(&chunks, c)
		}
	}
	// Add a pressurized underground culvert connecting two wet river cells + floating debris.
	for x in i32(14)..=18 {
		water_add_extra_span(wt, x, 16, 10.0, 12.0, 2.05, 0.5)
	}
	_ = water_spawn_floating(wt, {10.5, 18.4, 15.5}, kind = 1)
	_ = water_spawn_floating(wt, {18.5, 18.1, 17.5}, kind = 2)
	return chunks
}

@(test)
water_determinism_threads_and_speeds :: proc(t: ^testing.T) {
	TICKS :: 60   // 1.0 s of world time

	// 1. Single-threaded synchronous reference
	wt_1t: Water
	c1 := setup_determinism_world(&wt_1t, 1)
	defer { water_destroy(&wt_1t); for c in c1 do free(c); delete(c1) }
	for _ in 0..<TICKS do water_step_sync_tick(&wt_1t)
	h_1t := water_state_hash(&wt_1t)

	// 2. 4-threaded synchronous
	wt_4t: Water
	c4 := setup_determinism_world(&wt_4t, 4)
	defer { water_destroy(&wt_4t); for c in c4 do free(c); delete(c4) }
	for _ in 0..<TICKS do water_step_sync_tick(&wt_4t)
	h_4t := water_state_hash(&wt_4t)
	testing.expect_value(t, h_4t, h_1t)

	// 3. 4-threaded 1-frame-pipelined async at 1x speed (1 tick/frame @ 60 Hz = 60 frames)
	wt_1x: Water
	c1x := setup_determinism_world(&wt_1x, 4)
	defer { water_destroy(&wt_1x); for c in c1x do free(c); delete(c1x) }
	for _ in 0..<60 {
		steps := water_begin_frame(&wt_1x, DT_SUB)
		water_dispatch_async(&wt_1x, steps)
	}
	water_join_async(&wt_1x)
	h_1x := water_state_hash(&wt_1x)
	testing.expect_value(t, h_1x, h_1t)

	// 4. 4-threaded 1-frame-pipelined async at 2x speed (2 ticks/frame @ 60 Hz = 30 frames)
	wt_2x: Water
	c2x := setup_determinism_world(&wt_2x, 4)
	defer { water_destroy(&wt_2x); for c in c2x do free(c); delete(c2x) }
	for _ in 0..<30 {
		steps := water_begin_frame(&wt_2x, 2.0*DT_SUB)
		water_dispatch_async(&wt_2x, steps)
	}
	water_join_async(&wt_2x)
	h_2x := water_state_hash(&wt_2x)
	testing.expect_value(t, h_2x, h_1t)

	// 5. 4-threaded 1-frame-pipelined async at 4x speed (4 ticks/frame @ 60 Hz = 15 frames)
	// Also tests catch-up cap (6 * DT_SUB >= 4 * DT_SUB -> zero clock drift!).
	wt_4x: Water
	c4x := setup_determinism_world(&wt_4x, 4)
	defer { water_destroy(&wt_4x); for c in c4x do free(c); delete(c4x) }
	total_4x_steps := 0
	for _ in 0..<15 {
		steps := water_begin_frame(&wt_4x, 4.0*DT_SUB)
		total_4x_steps += steps
		water_dispatch_async(&wt_4x, steps)
	}
	water_join_async(&wt_4x)
	testing.expect_value(t, total_4x_steps, TICKS)
	h_4x := water_state_hash(&wt_4x)
	testing.expect_value(t, h_4x, h_1t)

	// 6. Canonical input queue ordering invariance (scrambled input submission order == forward order)
	wt_a, wt_b: Water
	ca := setup_determinism_world(&wt_a, 1)
	cb := setup_determinism_world(&wt_b, 4)
	defer {
		water_destroy(&wt_a); for c in ca do free(c); delete(ca)
		water_destroy(&wt_b); for c in cb do free(c); delete(cb)
	}
	water_set_depth_queued(&wt_a, 10, 15, 1.5)
	water_set_depth_queued(&wt_a, 35, 16, 1.9)
	water_set_depth_queued(&wt_a, 12, 18, 1.2)
	// Submit same inputs in reverse order to wt_b
	water_set_depth_queued(&wt_b, 12, 18, 1.2)
	water_set_depth_queued(&wt_b, 35, 16, 1.9)
	water_set_depth_queued(&wt_b, 10, 15, 1.5)
	for _ in 0..<20 {
		water_step_sync_tick(&wt_a)
		water_step_sync_tick(&wt_b)
	}
	testing.expect_value(t, water_state_hash(&wt_a), water_state_hash(&wt_b))
}

@(test)
water_lake_at_rest_20m_step :: proc(t: ^testing.T) {
	wt: Water
	wt.num_threads = 1
	water_init(&wt, nil)
	defer water_destroy(&wt)

	chunks := make([dynamic]^Chunk)
	defer { for c in chunks do free(c); delete(chunks) }

	// 2x1 chunks: submerged 20 m vertical bed step (floor 0 -> floor 20, surface eta = 25 m)
	// AND a 20 m dry cliff wall (floor 40, h = 0).
	for cx in i32(0)..<2 {
		c, b := make_test_built(cx, 0, proc(wx, wz: i32) -> (fl, hold: f32, sea, still, roof: bool) {
			if wx < 4 || wz < 4 || wz >= 28 || wx >= 48 {
				return 40.0, NO_WATER, false, false, false   // 20 m dry cliff rim
			}
			if wx < 24 {
				return 0.0, 25.0, false, true, false         // 25 m deep lake basin (>> H_EFF_MAX!)
			}
			return 20.0, 25.0, false, true, false            // 5 m shallow shelf across a 20 m vertical step!
		})
		water_load(&wt, c, &b)
		free_test_built(&b)
		append(&chunks, c)
	}

	init_vol := f64(0)
	for z in i32(0)..<32 do for x in i32(0)..<64 {
		_, d, _, _, _, _ := water_sample_read(&wt, f64(x) + 0.5, f64(z) + 0.5)
		init_vol += f64(d)
	}

	for _ in 0..<180 do water_step_sync_tick(&wt)

	final_vol := f64(0)
	max_eta_err := f32(0)
	max_speed := f32(0)
	for z in i32(0)..<32 {
		for x in i32(0)..<64 {
			fl, d, vel, _, _, ok := water_sample_read(&wt, f64(x) + 0.5, f64(z) + 0.5)
			testing.expect(t, ok && !math.is_nan(d) && !math.is_inf(d, 0))
			final_vol += f64(d)
			spd := math.sqrt(vel.x*vel.x + vel.y*vel.y)
			max_speed = max(max_speed, spd)
			if fl < 30.0 {
				max_eta_err = max(max_eta_err, abs((fl + d) - 25.0))
			} else {
				testing.expect_value(t, d, f32(0))   // dry cliff stays strictly dry
			}
		}
	}
	testing.expect(t, max_eta_err < 1e-4)
	testing.expect(t, max_speed < 1e-4)
	testing.expect(t, abs(final_vol - init_vol) < 1e-3)
}

@(test)
water_d7_river_damming_and_waterfall_drying :: proc(t: ^testing.T) {
	wt: Water
	wt.num_threads = 1
	water_init(&wt, nil)
	defer water_destroy(&wt)

	chunks := make([dynamic]^Chunk)
	defer { for c in chunks do free(c); delete(chunks) }

	// 2x1 chunks (x in 0..63):
	//   x in [0..35]: sloping river channel z in [13..18], floor 16.0 -> 15.0, depth 0.8 m
	//   x = 35 -> 36: 6.0 m waterfall drop!
	//   x in [36..63]: plunge pool + lower channel floor 9.0 -> 8.5, draining out x = 63 rim.
	for cx in i32(0)..<2 {
		c, b := make_test_built(cx, 0, proc(wx, wz: i32) -> (fl, hold: f32, sea, still, roof: bool) {
			if wz < 13 || wz > 18 {
				return 28.0, NO_WATER, false, false, false
			}
			if wx <= 35 {
				fl = 16.0 - f32(wx)*(1.0/35.0)
				return fl, fl + 0.80, false, false, false
			}
			fl = 9.0 - f32(wx - 36)*(0.5/27.0)
			return fl, fl + 0.70, false, false, false
		})
		vels := make([][2]f32, WATER_CELLS, context.temp_allocator)
		caps := make([]f32, WATER_CELLS, context.temp_allocator)
		for lz in i32(0)..<CHUNK {
			for lx in i32(0)..<CHUNK {
				k := water_local(lx, lz)
				if b.hold[k] > b.floor[k] {
					vels[k] = {1.3, 0}
					caps[k] = 1.4
				}
			}
		}
		b.init_vel, b.q_caps = vels, caps
		water_load(&wt, c, &b)
		free_test_built(&b)
		append(&chunks, c)
	}

	// Phase 1: run 180 ticks (3 s) undisturbed -> river flows & waterfall transfers discharge into pool.
	for _ in 0..<180 do water_step_sync_tick(&wt)

	pre_lip_depth := f32(0)
	pre_up_depth := f32(0)
	for wz in i32(14)..=17 {
		_, dl, _, _, _, _ := water_sample_read(&wt, 35.5, f64(wz) + 0.5)
		_, du, _, _, _, _ := water_sample_read(&wt, 18.5, f64(wz) + 0.5)
		pre_lip_depth += dl / 4.0
		pre_up_depth += du / 4.0
	}
	// Design discharge of the 6 m wide river (h = 0.8 m, u = 1.3 m/s -> Q ~= 6.2 m³/s).
	DESIGN_Q :: f32(6.2)
	pre_fall_scale := water_fall_discharge_scale(&wt, 35.5, 15.5, DESIGN_Q, 5.0)
	testing.expectf(t, pre_lip_depth > 0.20, "pre_lip=%.3f", pre_lip_depth)
	testing.expectf(t, pre_fall_scale > 0.35, "pre_scale=%.3f", pre_fall_scale)

	// Phase 2: build a solid 4 m dam across the channel at x = 20..21!
	for wz in i32(13)..=18 {
		for wx in i32(20)..=21 {
			fl, _, _, _, _, _ := water_sample_read(&wt, f64(wx) + 0.5, f64(wz) + 0.5)
			append(&wt.inputs, Water_Input{
				tick       = water_current_tick(&wt),
				cx         = wx >> CHUNK_SHIFT,
				cz         = wz >> CHUNK_SHIFT,
				cell_index = i32(water_local(wx & (CHUNK - 1), wz & (CHUNK - 1))),
				kind       = .Refloor,
				floor      = fl + 4.0,
			})
		}
	}
	// Run 900 ticks (15 s) after damming -> upstream impounds, 14 m reach below dam drains & waterfall dries!
	for _ in 0..<900 do water_step_sync_tick(&wt)

	post_up_depth := f32(0)
	post_mid_depth := f32(0)
	post_lip_depth := f32(0)
	for wz in i32(14)..=17 {
		_, du, _, _, _, _ := water_sample_read(&wt, 18.5, f64(wz) + 0.5)
		_, dd, _, _, _, _ := water_sample_read(&wt, 20.5, f64(wz) + 0.5)
		_, dm, _, _, _, _ := water_sample_read(&wt, 28.5, f64(wz) + 0.5)
		_, dl, _, _, _, _ := water_sample_read(&wt, 35.5, f64(wz) + 0.5)
		testing.expect_value(t, dd, f32(0))   // solid dam does not leak overtop
		post_up_depth += du / 4.0
		post_mid_depth += dm / 4.0
		post_lip_depth += dl / 4.0
	}
	post_fall_scale := water_fall_discharge_scale(&wt, 35.5, 15.5, DESIGN_Q, 5.0)

	// Upstream reservoir impounded (higher than before dam)
	testing.expectf(t, post_up_depth > pre_up_depth + 0.15, "pre_up=%.3f post_up=%.3f", pre_up_depth, post_up_depth)
	// Downstream channel & waterfall lip drained drastically
	testing.expectf(t, post_mid_depth < 0.15, "post_mid=%.3f pre_lip=%.3f post_lip=%.3f pre_scale=%.3f post_scale=%.3f", post_mid_depth, pre_lip_depth, post_lip_depth, pre_fall_scale, post_fall_scale)
	testing.expectf(t, post_lip_depth < pre_lip_depth * 0.30, "pre_lip=%.3f post_lip=%.3f", pre_lip_depth, post_lip_depth)
	// Coupled waterfall visibly dried up!
	testing.expectf(t, post_fall_scale < pre_fall_scale * 0.15, "pre_scale=%.3f post_scale=%.3f", pre_fall_scale, post_fall_scale)
}

@(test)
water_preissmann_ubend_and_cfl_stability :: proc(t: ^testing.T) {
	wt: Water
	wt.num_threads = 1
	water_init(&wt, nil)
	defer water_destroy(&wt)

	// Single chunk with a hydrostatic U-bend:
	//   Left open shaft at (10, 16): Layer 0 floor = 0, initial h = 10.0 (psi_L = 10 m)
	//   Roofed solid rock across x = 11..16, z = 16: Layer 0 floor = 14.0 (dry on top!)
	//   Underground culvert across x = 11..16, z = 16: Extra_Span y_floor = 0, y_ceil = 2, initial h = 2.0
	//   Right open shaft at (17, 16): Layer 0 floor = 0, initial h = 2.0 (psi_R = 2 m)
	//   All surrounding columns: floor = 20.0 (solid walls)
	c, b := make_test_built(0, 0, proc(wx, wz: i32) -> (fl, hold: f32, sea, still, roof: bool) {
		if wz == 16 && wx == 10 do return 0.0, 10.0, false, true, false
		if wz == 16 && wx == 17 do return 0.0, 2.0, false, true, false
		if wz == 16 && wx >= 11 && wx <= 16 do return 14.0, NO_WATER, false, false, false
		return 20.0, NO_WATER, false, false, false
	})
	water_load(&wt, c, &b)
	free_test_built(&b)
	defer free(c)

	for wx in i32(11)..=16 {
		water_add_extra_span(&wt, wx, 16, 0.0, 2.0, 2.0)
	}

	init_mass := f32(10.0 + 6.0*2.0 + 2.0)
	saw_pressurized := false

	// Run 600 ticks (10 s @ 60 Hz, 1800 inner Preissmann substeps @ 180 Hz -> Cr = 0.626 < 1.0!)
	for _ in 0..<600 {
		water_step_sync_tick(&wt)
		spans := make([dynamic]Extra_Span, context.temp_allocator)
		water_column_spans(&wt, 13, 16, &spans)
		testing.expect(t, len(spans) == 1)
		sp := spans[0]
		testing.expect(t, !math.is_nan(sp.h) && !math.is_inf(sp.h, 0))
		testing.expect(t, sp.h >= 0 && sp.h < 10.0)
		if (sp.flags & SPAN_PRESSURIZED) != 0 do saw_pressurized = true
	}

	_, hL, _, _, _, _ := water_sample_read(&wt, 10.5, 16.5)
	_, hR, _, _, _, _ := water_sample_read(&wt, 17.5, 16.5)
	_, hRoof, _, _, _, _ := water_sample_read(&wt, 13.5, 16.5)

	pipe_mass := f32(0)
	for wx in i32(11)..=16 {
		spans := make([dynamic]Extra_Span, context.temp_allocator)
		water_column_spans(&wt, wx, 16, &spans)
		for sp in spans do pipe_mass += sp.h
	}
	final_mass := hL + pipe_mass + hR

	// Pressurized regime activated cleanly inside culvert
	testing.expect(t, saw_pressurized)
	// Water rose UP the right vertical shaft and equalized with left shaft!
	testing.expectf(t, hR > 5.0 && hL < 6.8, "hL=%.3f hR=%.3f pipe_mass=%.3f", hL, hR, pipe_mass)
	testing.expectf(t, abs(hL - hR) < 0.35, "hL=%.3f hR=%.3f diff=%.3f", hL, hR, abs(hL - hR))
	// Strict mass conservation across free-surface <-> pressurized Preissmann interfaces!
	testing.expect(t, abs(final_mass - init_mass) < 0.05)
	// Dry roof above culvert stayed 100% dry!
	testing.expect_value(t, hRoof, f32(0))

	// Cut-plane query sees flooded underground culvert at level = 1, NOT in rock above at level = 5!
	in_w, sub_d, _, roofed := water_at_cut(&wt, 13, 16, 1)
	testing.expect(t, in_w && roofed && sub_d >= 0.9)
	in_w_above, _, _, _ := water_at_cut(&wt, 13, 16, 5)
	testing.expect(t, !in_w_above)
}

@(test)
water_sandstone_passes_seepage :: proc(t: ^testing.T) {
	// Verify both block-volume scanning (`.Sandstone` has `.Passes`, `.Mudstone` does not) AND Darcy seepage dynamics!
	wt: Water
	wt.num_threads = 1
	water_init(&wt, nil)
	defer water_destroy(&wt)

	// Build a chunk block volume with two isolated underground chambers at y in [4..7]:
	//   Chamber A at (8, 8): carved inside `.Sandstone` (.Passes == true)
	//   Chamber B at (20, 8): carved inside `.Mudstone` (.Passes == false)
	H :: i32(16)
	blocks := make([]Mat, int(H)*P*P)
	defer delete(blocks)
	for y in i32(0)..<H {
		for z in i32(0)..<P {
			for x in i32(0)..<P {
				m := Mat.Sandstone if x < P/2 else Mat.Mudstone
				blocks[int(x) + int(z)*P + int(y)*P*P] = m
			}
		}
	}
	// Carve 3 m high air chambers under solid rock cap
	for y in i32(4)..<7 {
		blocks[int(8 + 1) + int(8 + 1)*P + int(y)*P*P] = .Air
		blocks[int(20 + 1) + int(8 + 1)*P + int(y)*P*P] = .Air
	}

	// Verify scanner marks `.Sandstone` seeping and `.Mudstone` non-seeping below water table y_wt = 11 m
	spans_sand := make([dynamic]Extra_Span, context.temp_allocator)
	spans_mud := make([dynamic]Extra_Span, context.temp_allocator)
	water_scan_column_extra_spans(blocks, H, 0, 8, 8, 16.0, 11.0, &spans_sand)
	water_scan_column_extra_spans(blocks, H, 0, 20, 8, 16.0, 11.0, &spans_mud)
	testing.expect_value(t, len(spans_sand), 1)
	testing.expect_value(t, len(spans_mud), 1)
	testing.expect(t, (spans_sand[0].flags & SPAN_SEEPING) != 0 && spans_sand[0].seep_head > 5.0)
	testing.expect(t, (spans_mud[0].flags & SPAN_SEEPING) == 0 && spans_mud[0].seep_head == 0)

	// Load into simulator and step 240 ticks (4 s) -> sandstone chamber floods via Darcy seepage, mudstone stays dry!
	c, b := make_test_built(0, 0, proc(wx, wz: i32) -> (fl, hold: f32, sea, still, roof: bool) {
		return 16.0, NO_WATER, false, false, false
	})
	water_load(&wt, c, &b)
	free_test_built(&b)
	defer free(c)

	water_add_extra_span(&wt, 8, 8, spans_sand[0].y_floor, spans_sand[0].y_ceil, 0, spans_sand[0].seep_head)
	water_add_extra_span(&wt, 20, 8, spans_mud[0].y_floor, spans_mud[0].y_ceil, 0, spans_mud[0].seep_head)

	for _ in 0..<240 do water_step_sync_tick(&wt)

	out_sand := make([dynamic]Extra_Span, context.temp_allocator)
	out_mud := make([dynamic]Extra_Span, context.temp_allocator)
	water_column_spans(&wt, 8, 8, &out_sand)
	water_column_spans(&wt, 20, 8, &out_mud)
	testing.expect(t, out_sand[0].h > 0.12)
	testing.expect_value(t, out_mud[0].h, f32(0))

	// Verify seepage self-limits cleanly at the water table without runaway pressure!
	// Start a second seeping chamber near ceiling (h = 2.95 m) and run 900 ticks (15 s) ->
	// Preissmann head rises cleanly and asymptotes right at y_wt = 11.0 m!
	water_add_extra_span(&wt, 8, 20, 4.0, 7.0, 2.95, spans_sand[0].seep_head)
	for _ in 0..<900 do water_step_sync_tick(&wt)
	out_eq := make([dynamic]Extra_Span, context.temp_allocator)
	water_column_spans(&wt, 8, 20, &out_eq)
	psi_eq, _, _ := preissmann_head(out_eq[0].y_floor, out_eq[0].y_ceil, out_eq[0].h)
	testing.expectf(t, psi_eq <= 11.05 && psi_eq > 9.5, "h=%.3f psi_eq=%.3f", out_eq[0].h, psi_eq)
}

@(test)
water_panning_120ms_equilibrium :: proc(t: ^testing.T) {
	wt: Water
	wt.num_threads = 2
	water_init(&wt, nil)
	defer water_destroy(&wt)

	// Simulate panning east at 120 m/s (~3.75 chunks/s -> 1 new chunk every 16 ticks at 60 Hz)
	// over a straight river in Manning steady equilibrium (h0 = 0.8 m, u0 = 1.4 m/s).
	H0 :: f32(0.8)
	U0 :: f32(1.4)
	SLOPE :: (MANNING_N * U0) * (MANNING_N * U0) / 0.742   // ~0.00535 bed slope matching Manning at h=0.8

	load_river_chunk :: proc(wt: ^Water, cx: i32) -> ^Chunk {
		c := new(Chunk)
		c.key = Key{0, cx, 0}
		c.ready = true
		b := Built{
			key   = c.key,
			floor = make([]f32, WATER_CELLS),
			hold  = make([]f32, WATER_CELLS),
			sea   = make([]bool, WATER_CELLS),
			still = make([]bool, WATER_CELLS),
			roof  = make([]bool, WATER_CELLS),
		}
		defer free_test_built(&b)
		vels := make([][2]f32, WATER_CELLS, context.temp_allocator)
		caps := make([]f32, WATER_CELLS, context.temp_allocator)
		for lz in i32(0)..<CHUNK {
			for lx in i32(0)..<CHUNK {
				k := water_local(lx, lz)
				wx := cx*CHUNK + lx
				if lz >= 12 && lz <= 20 {
					fl := 50.0 - f32(wx)*SLOPE
					b.floor[k] = fl
					b.hold[k] = fl + H0
					vels[k] = {U0, 0}
					caps[k] = H0 * U0
				} else {
					b.floor[k] = 60.0
					b.hold[k] = NO_WATER
				}
			}
		}
		b.init_vel, b.q_caps = vels, caps
		water_load(wt, c, &b)
		return c
	}

	window: [dynamic]^Chunk
	defer { for c in window do free(c); delete(window) }

	// Load initial 4-chunk window (cx = 0..3)
	for cx in i32(0)..<4 do append(&window, load_river_chunk(&wt, cx))

	max_dev := f32(0)
	next_cx := i32(4)
	// Pan 8 more chunks east (256 m at 120 m/s = 128 ticks)!
	for step in 0..<128 {
		water_step_sync_tick(&wt)
		if step > 0 && step % 16 == 0 {
			// Unload trailing chunk & load fresh incoming chunk ahead!
			old := window[0]
			ordered_remove(&window, 0)
			water_unload(&wt, old)
			free(old)
			append(&window, load_river_chunk(&wt, next_cx))
			next_cx += 1
		}
		// Measure depth deviation in interior of the middle chunk of the sliding window
		mid_cx := window[len(window)/2].key.x
		for lx in i32(4)..<28 {
			_, d, vel, _, _, ok := water_sample_read(&wt, f64(mid_cx*CHUNK + lx) + 0.5, 16.5)
			testing.expect(t, ok && !math.is_nan(d) && !math.is_nan(vel.x))
			max_dev = max(max_dev, abs(d - H0))
		}
	}
	// Zero artificial surges during 120 m/s panning!
	testing.expect(t, max_dev < 0.12)
}

@(test)
water_stage2_exports_swash_floating_and_clocks :: proc(t: ^testing.T) {
	// 1. Foam/turbidity f16 pack/unpack round-trip across [0,1]x[0,1]
	for ti in 0..=15 {
		for fi in 0..=10 {
			f_in, t_in := f32(fi)/10.0, f32(ti)/15.0
			f_out, t_out := water_unpack_foam_turb(water_pack_foam_turb(f_in, t_in))
			testing.expect(t, abs(t_out - t_in) < 1e-4)
			testing.expect(t, abs(f_out - f_in) < 0.025)
		}
	}

	// 2. Long-session f64 wrapped clock phases (100 hours at 4x speed = 1,440,000 s!)
	ph := water_clock_phases(1_440_000.125)
	testing.expect(t, ph.fft_t >= 0 && ph.fft_t < f32(WATER_FFT_PERIOD))
	testing.expect(t, ph.flow_t >= 0 && ph.flow_t < f32(WATER_FLOW_PERIOD))
	testing.expect(t, ph.fall_t >= 0 && ph.fall_t < f32(WATER_FALL_PERIOD))
	for g in ph.gerstner do testing.expect(t, g >= 0 && g < f32(math.TAU))
	// Sub-millisecond phase precision preserved even at 1.44e6 seconds!
	ph2 := water_clock_phases(1_440_000.126)
	testing.expect(t, abs((ph2.fft_t - ph.fft_t) - 0.001) < 1e-4)

	// 3. GPU export staging (exact R32F mountain height 692.125 m + RGBA16F dyn + R8U flags + sub override + parabolic drops)
	wt: Water
	wt.num_threads = 1
	wt.coastal_swash_enabled = true
	water_init(&wt, nil)
	defer water_destroy(&wt)

	c, b := make_test_built(0, 0, proc(wx, wz: i32) -> (fl, hold: f32, sea, still, roof: bool) {
		if wx < 10 && wz >= 10 && wz <= 20 do return 692.125, 692.625, false, false, false   // alpine stream (exact R32F!)
		if wx == 10 && wz >= 10 && wz <= 20 do return 691.875, 692.375, false, false, false  // 0.25 m step -> lean-out sheet
		if wx > 10 && wx < 20 && wz >= 10 && wz <= 20 do return 689.0, NO_WATER, false, false, false   // > 0.45 m cliff drop -> 3-segment parabolic ribbon!
		// Coastal sloping beach for swash test in z in [0..7]
		if wz < 8 {
			fl = -5.5 + f32(wx)*0.25
			return fl, SEA_SURFACE if fl < SEA_SURFACE else NO_WATER, fl < SEA_SURFACE, false, false
		}
		return 700.0, NO_WATER, false, false, false
	})
	water_load(&wt, c, &b)
	free_test_built(&b)
	defer free(c)

	// Add an underground wet span to verify sub_uploads & camera submerged
	water_add_extra_span(&wt, 25, 25, 650.0, 653.0, 2.0, 0, .Karst)
	fid := water_spawn_floating(&wt, {5.5, 692.5, 15.5}, kind = 7)
	testing.expect(t, fid >= 0)

	// Step 30 ticks with coastal swash enabled.
	wt.swell_dir = {1, 0}
	for _ in 0..<30 do water_step_sync_tick(&wt)

	// Verify GPU tile uploads preserve exact 692.125 f32 mountain height (ZERO FP16 quantization!)
	uploads := make([dynamic]Water_Tile_Upload, context.temp_allocator)
	water_collect_gpu_uploads(&wt, &uploads)
	testing.expect_value(t, len(uploads), 1)
	testing.expect(t, uploads[0].floor_dirty && uploads[0].dyn_dirty)
	testing.expect_value(t, uploads[0].floor_data[water_local(5, 15)], f32(692.125))
	testing.expect(t, (uploads[0].flags_data[water_local(5, 15)] & WF_WET) != 0)
	water_ack_gpu_uploads(&wt)
	clear(&uploads)
	water_collect_gpu_uploads(&wt, &uploads)
	testing.expect_value(t, len(uploads), 0)

	// Verify active-cut-band sparse underground span upload
	subs := make([dynamic]Water_Sub_Upload, context.temp_allocator)
	water_collect_sub_uploads(&wt, 652.0, &subs)
	testing.expect_value(t, len(subs), 1)
	testing.expect(t, subs[0].has_wet && subs[0].sub_floor[water_local(25, 25)] == 650.0)
	testing.expect(t, f32(subs[0].sub_depth[water_local(25, 25)]) > 1.5)

	// Verify packed off-thread step sheets & 3-segment parabolic drop ribbons + subterranean quads
	sheets, _, _ := water_packed_sheets(&wt)
	sub_quads, _, _ := water_packed_sub_quads(&wt)
	testing.expect(t, len(sheets) > 0)
	testing.expect(t, len(sub_quads) > 0)
	saw_parabolic := false
	for q in sheets do if q.more[0].w < -3.5 do saw_parabolic = true
	testing.expect(t, saw_parabolic)

	// Verify camera submerged query on both Layer 0 and underground Karst span
	d_sub, t_sub := water_camera_submerged(&wt, {25.5, 651.0, 25.5})
	testing.expect(t, d_sub > 0.5 && t_sub == u8(Water_Type.Karst))

	// Verify floating particle stayed active and valid
	fl_items := water_floating_items(&wt)
	testing.expect(t, fl_items[fid].active && !math.is_nan(fl_items[fid].pos.x))

	// Verify impulse ring buffer push & consume
	water_emit_wade_impulse(&wt, {5.5, 15.5}, {1.2, 0.4})
	imps := make([dynamic]Water_Impulse, context.temp_allocator)
	water_consume_impulses(&wt, &imps)
	testing.expect(t, len(imps) >= 1)
	clear(&imps)
	water_consume_impulses(&wt, &imps)
	testing.expect_value(t, len(imps), 0)
}

@(test)
water_rivers_curved_falls_and_ribbon_flow :: proc(t: ^testing.T) {
	// Verify parallel `ribbon_flow` 1:1 with `ribbon` + `river_surface_flow` flood scaling.
	r: Rivers
	defer {
		delete(r.ribbon)
		delete(r.ribbon_flow)
		delete(r.rise)
		delete(r.falls_curved)
		delete(r.falls_ranges)
	}
	river_pair(&r, section_rise(5, 0.5), false, {0, 5, 0, -1}, {0, 5, 2, 1}, {1.2, 0, 0.8, 0.2}, {1.2, 0, 0.8, 0.2})
	river_pair(&r, section_rise(4, 0.5), true,  {8, 4, 0, -1}, {8, 4, 2, 1}, {1.5, 0, 0.9, 0.6}, {1.5, 0, 0.9, 0.6})
	testing.expect_value(t, len(r.ribbon_flow), len(r.ribbon))
	fl0 := river_surface_flow(&r, 0)
	fl1 := river_surface_flow(&r, 1.0)
	testing.expect_value(t, len(fl0), len(r.ribbon))
	testing.expect(t, fl1[0].x > fl0[0].x && fl1[0].z > fl0[0].z)

	// Verify `falls_build_live_quads` scales & dries curved waterfalls live by discharge ratio.
	append(&r.falls_curved,
		Water_Quad{more = {{-1, 0, 1, -4.5}, {1, 0, 1, -4.5}, {-1, 0.5, 1, -4.5}, {1, 0.5, 1, -4.5}}},
		Water_Quad{more = {{-1, 0, 1.4, -4.2}, {1, 0, 1.4, -4.2}, {-1, 0.5, 1.4, -4.2}, {1, 0.5, 1.4, -4.2}}},
		Water_Quad{more = {{1, 0, 1, -3.0}, {1, 0, 1, -3.0}, {1, 0, 1, -2.5}, {1, 0, 1, -2.5}}},
	)
	append(&r.falls_ranges, Fall_Range{
		drop_index = 0, sheet_first = 0, sheet_count = 1, veil_first = 1, veil_count = 1, foam_first = 2, foam_count = 1, height = 8.0, design_q = 1.0,
	})
	live_full := make([dynamic]Water_Quad, context.temp_allocator)
	live_half := make([dynamic]Water_Quad, context.temp_allocator)
	live_dry  := make([dynamic]Water_Quad, context.temp_allocator)
	falls_build_live_quads(&r, []f32{1.0}, &live_full)
	falls_build_live_quads(&r, []f32{0.5}, &live_half)
	falls_build_live_quads(&r, []f32{0.0}, &live_dry)
	testing.expect_value(t, len(live_full), 3)
	testing.expect_value(t, len(live_half), 3)
	testing.expect(t, live_half[0].more[0].w > live_full[0].more[0].w)   // lower discharge unit -> closer to -4.0
	testing.expect_value(t, len(live_dry), 0)                           // dammed waterfall completely dries out!
}

@(test)
water_rebuild_preserves_current :: proc(t: ^testing.T) {
	wt: Water
	water_init(&wt, nil)
	defer water_destroy(&wt)
	c, b := make_test_built(0, 0, proc(wx, wz: i32) -> (fl, hold: f32, sea, still, roof: bool) {
		return 1, 3, false, false, false
	})
	defer free(c)
	defer free_test_built(&b)
	b.init_vel = make([][2]f32, WATER_CELLS, context.temp_allocator)
	b.q_caps = make([]f32, WATER_CELLS, context.temp_allocator)
	b.init_vel[0], b.q_caps[0] = {1, 0}, 0.5
	water_load(&wt, c, &b)
	rb := &wt.rt.banks[wt.rt.read_idx]
	s := water_slot(0, 0)
	d := rb.tiles[s]
	testing.expect_value(t, d.qx[0], f32(2))
	testing.expect_value(t, wt.rt.static_tiles[s].q_cap[0], f16(0.5))

	// The current has turned since loading. Rebuilding a different column
	// must neither restart the waterfall grace period nor reseed momentum.
	d.qx[0], d.qz[0], rb.tick = -1, 0.5, 85
	b.floor[1] += 1
	water_load(&wt, c, &b)
	testing.expect_value(t, d.qx[0], f32(-1))
	testing.expect_value(t, d.qz[0], f32(0.5))
	testing.expect_value(t, d.h[1], f32(1))
	testing.expect_value(t, wt.rt.static_tiles[s].load_tick, u64(0))
}

@(test)
water_splash_queue_overflow :: proc(t: ^testing.T) {
	wt: Water
	water_init(&wt, nil)
	defer water_destroy(&wt)
	for i in 0..<MAX_IMPULSES + 5 {
		water_push_impulse(&wt, {pos = {f32(i), 0}, strength = 0.1, kind = .Splash})
	}
	imps := make([dynamic]Water_Impulse, context.temp_allocator)
	water_consume_impulses(&wt, &imps)
	testing.expect_value(t, len(imps), int(MAX_IMPULSES))
	for imp, i in imps do testing.expect_value(t, imp.pos.x, f32(i + 5))
}

@(test)
waves_do_not_force_roofed_water :: proc(t: ^testing.T) {
	wt := Water{num_threads = 1, coastal_swash_enabled = true, swell_dir = {1, 0}}
	water_init(&wt, nil)
	defer water_destroy(&wt)
	c, b := make_test_built(0, 0, proc(wx, wz: i32) -> (fl, hold: f32, sea, still, roof: bool) {
		return SEA_SURFACE - 4, SEA_SURFACE, true, false, wx >= 16
	})
	defer free(c)
	defer free_test_built(&b)
	water_load(&wt, c, &b)
	water_step_sync_tick(&wt)
	_, open, _, _ := water_probe(&wt, 8, 15)
	_, cave, _, _ := water_probe(&wt, 24, 15)
	testing.expect(t, abs(open - 4) > 0.001)
	testing.expect(t, abs(cave - 4) < 0.0001)
}
