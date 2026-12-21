package main

import "core:fmt"
import "core:hash"
import "core:math"
import "core:slice"
import "core:testing"
import "core:time"

@(test)
water_textures_build_speed_and_determinism :: proc(t: ^testing.T) {
	t0 := time.now()
	w := water_build_wave_atlas()
	tw := time.duration_milliseconds(time.since(t0))
	delete(w.data)

	t1 := time.now()
	c := water_build_caustic_web()
	tc := time.duration_milliseconds(time.since(t1))
	delete(c.data)

	t2 := time.now()
	fm := water_build_foam_atlas()
	tf := time.duration_milliseconds(time.since(t2))
	delete(fm.data)

	a := water_textures_build()
	defer water_textures_free(&a)
	b := water_textures_build()
	defer water_textures_free(&b)

	// Strictly bit-for-bit deterministic across repeated builds.
	testing.expect(t, slice.equal(a.waves.data, b.waves.data))
	testing.expect(t, slice.equal(a.caustics.data, b.caustics.data))
	testing.expect(t, slice.equal(a.foam.data, b.foam.data))
	testing.expect_value(t, a.porosity, b.porosity)

	// Startup generation budget: < 15 ms (using min of two runs to avoid cold-cache jitter).
	ms := min(a.seconds, b.seconds)*1000
	fmt.printfln("water_textures_build: %.2f ms (waves=%.2f ms, caustics=%.2f ms, foam=%.2f ms; run1=%.2f ms, run2=%.2f ms)",
		ms, tw, tc, tf, a.seconds*1000, b.seconds*1000)
	testing.expect(t, ms < 15.0)
}

@(test)
water_wave_atlas_periodicity_normals_and_mip_energy :: proc(t: ^testing.T) {
	tex := water_build_wave_atlas()
	defer delete(tex.data)

	testing.expect_value(t, tex.size, u32(WATER_WAVE_SIZE))
	testing.expect_value(t, tex.levels, u32(WATER_WAVE_LEVELS))
	testing.expect_value(t, tex.mips[WATER_WAVE_LEVELS - 1].size, u32(1))

	N :: WATER_WAVE_SIZE
	mip0 := water_mip_bytes(&tex, 0)
	testing.expect_value(t, len(mip0), N*N*4)

	// 1. Unit-normal validity, zero-mean slopes, and directional isotropy (no parallel stripe artifacts).
	sum_nx, sum_nz: f64
	e_x, e_z, e_p45, e_m45: f64
	max_r2: f32
	for i in 0..<N*N {
		nx := f32(mip0[i*4 + 0])/255.0*2 - 1
		nz := f32(mip0[i*4 + 1])/255.0*2 - 1
		r2 := nx*nx + nz*nz
		max_r2 = max(max_r2, r2)
		testing.expect(t, r2 < 0.96)
		ny := math.sqrt(max(1 - r2, 0))
		unit_len := math.sqrt(nx*nx + ny*ny + nz*nz)
		testing.expect(t, abs(unit_len - 1.0) < 1e-5)

		sum_nx += f64(nx)
		sum_nz += f64(nz)
		e_x += f64(nx*nx)
		e_z += f64(nz*nz)
		d1 := 0.70710678*f64(nx + nz)
		d2 := 0.70710678*f64(nx - nz)
		e_p45 += d1*d1
		e_m45 += d2*d2
	}
	testing.expect(t, abs(sum_nx/f64(N*N)) < 0.015)
	testing.expect(t, abs(sum_nz/f64(N*N)) < 0.015)
	lo_dir := min(e_x, e_z, e_p45, e_m45)
	hi_dir := max(e_x, e_z, e_p45, e_m45)
	testing.expect(t, hi_dir/max(lo_dir, 1e-9) < 1.8) // multi-directional: no parallel stripes

	// 2. Periodicity check: border jump across (N-1 -> 0) matches typical interior 1-texel step.
	step_x_int, step_x_wrap, step_z_int, step_z_wrap: f64
	for y in 0..<N {
		a := mip0[(y*N + (N - 1))*4:]
		b := mip0[(y*N + 0)*4:]
		c := mip0[(y*N + 1)*4:]
		for ch in 0..<3 {
			step_x_wrap += abs(f64(a[ch]) - f64(b[ch]))
			step_x_int  += abs(f64(b[ch]) - f64(c[ch]))
		}
	}
	for x in 0..<N {
		a := mip0[((N - 1)*N + x)*4:]
		b := mip0[(0*N + x)*4:]
		c := mip0[(1*N + x)*4:]
		for ch in 0..<3 {
			step_z_wrap += abs(f64(a[ch]) - f64(b[ch]))
			step_z_int  += abs(f64(b[ch]) - f64(c[ch]))
		}
	}
	testing.expect(t, step_x_wrap < step_x_int*1.35)
	testing.expect(t, step_z_wrap < step_z_int*1.35)

	// 3. Height-to-slope sign consistency: -dh/dx correlates strongly with nx, -dh/dz with nz.
	corr_x, corr_z: f64
	for y in 0..<N {
		yp, ym := (y + 1) & (N - 1), (y - 1) & (N - 1)
		for x in 0..<N {
			xp, xm := (x + 1) & (N - 1), (x - 1) & (N - 1)
			dh_dx := f64(mip0[(y*N + xp)*4 + 2]) - f64(mip0[(y*N + xm)*4 + 2])
			dh_dz := f64(mip0[(yp*N + x)*4 + 2]) - f64(mip0[(ym*N + x)*4 + 2])
			nx := f64(mip0[(y*N + x)*4 + 0])/255.0*2 - 1
			nz := f64(mip0[(y*N + x)*4 + 1])/255.0*2 - 1
			corr_x += -dh_dx*nx
			corr_z += -dh_dz*nz
		}
	}
	testing.expect(t, corr_x > 0 && corr_z > 0)

	// 4. Toksvig / Bruneton mip energy conservation:
	//    mean(nx^2 + nz^2) decreases monotonically toward 0 while mean(var) increases monotonically,
	//    and total energy E(level) = mean(nx^2 + nz^2 + var) stays invariant across all 9 mips!
	e0: f64
	prev_slope_e := f64(1e9)
	prev_var := f64(-1)
	for l in 0..<u32(WATER_WAVE_LEVELS) {
		buf := water_mip_bytes(&tex, l)
		s := int(tex.mips[l].size)
		slope_e, var_e: f64
		for i in 0..<s*s {
			nx := f64(buf[i*4 + 0])/255.0*2 - 1
			nz := f64(buf[i*4 + 1])/255.0*2 - 1
			v  := f64(buf[i*4 + 3])/255.0*f64(WATER_WAVE_VAR_SCALE)
			slope_e += nx*nx + nz*nz
			var_e += v
		}
		slope_e /= f64(s*s)
		var_e /= f64(s*s)
		tot := slope_e + var_e
		if l == 0 do e0 = tot
		// Allow 1 LSB (1/255 ~= 0.004) quantization tolerance on 8-bit UNORM mip statistics.
		testing.expect(t, slope_e <= prev_slope_e + 0.005)
		testing.expect(t, var_e >= prev_var - 0.005)
		testing.expect(t, abs(tot - e0) < 0.03*e0 + 0.006)
		prev_slope_e, prev_var = slope_e, var_e
	}
	// At the 1x1 mip, virtually all slope energy has transferred into variance.
	testing.expect(t, prev_slope_e < 0.002)
	testing.expect(t, prev_var > 0.10 && prev_var < 0.50)
}

@(test)
water_caustic_web_contrast_periodicity_and_mips :: proc(t: ^testing.T) {
	tex := water_build_caustic_web()
	defer delete(tex.data)

	N :: WATER_CAUSTIC_SIZE
	testing.expect_value(t, tex.size, u32(N))
	testing.expect_value(t, tex.levels, u32(WATER_CAUSTIC_LEVELS))
	testing.expect_value(t, tex.mips[WATER_CAUSTIC_LEVELS - 1].size, u32(1))

	mip0 := water_mip_bytes_r8(&tex, 0)
	testing.expect_value(t, len(mip0), N*N)

	// Crisp bright filaments over dark cells: dark floor, bright peak, healthy filament contrast.
	lo, hi := u8(255), u8(0)
	dark_count, bright_count := 0, 0
	sum0: f64
	for v in mip0 {
		lo = min(lo, v)
		hi = max(hi, v)
		if v < 30 do dark_count += 1
		if v > 180 do bright_count += 1
		sum0 += f64(v)/255.0
	}
	mean0 := sum0/f64(N*N)
	testing.expect(t, lo <= 5)
	testing.expect(t, hi >= 240)
	testing.expect(t, dark_count > N*N/5)   // open dark cell interiors
	testing.expect(t, bright_count > 100)   // concentrated bright filaments
	testing.expect(t, mean0 > 0.10 && mean0 < 0.50)

	// Seamless wrap continuity along both edges.
	wx, ix, wz, iz: f64
	for y in 0..<N {
		wx += abs(f64(mip0[y*N + (N - 1)]) - f64(mip0[y*N + 0]))
		ix += abs(f64(mip0[y*N + 0])       - f64(mip0[y*N + 1]))
	}
	for x in 0..<N {
		wz += abs(f64(mip0[(N - 1)*N + x]) - f64(mip0[0*N + x]))
		iz += abs(f64(mip0[0*N + x])       - f64(mip0[1*N + x]))
	}
	testing.expect(t, wx < ix*1.45)
	testing.expect(t, wz < iz*1.45)

	// Mean caustic energy preserved across all 8 mips.
	for l in 1..<u32(WATER_CAUSTIC_LEVELS) {
		buf := water_mip_bytes_r8(&tex, l)
		sum: f64
		for v in buf do sum += f64(v)/255.0
		m := sum/f64(len(buf))
		testing.expect(t, abs(m - mean0) < 0.015)
	}
}

@(test)
water_foam_atlas_channels_anisotropy_and_periodicity :: proc(t: ^testing.T) {
	tex := water_build_foam_atlas()
	defer delete(tex.data)

	N :: WATER_FOAM_SIZE
	testing.expect_value(t, tex.size, u32(N))
	testing.expect_value(t, tex.levels, u32(WATER_FOAM_LEVELS))
	mip0 := water_mip_bytes(&tex, 0)
	testing.expect_value(t, len(mip0), N*N*4)

	// Check dynamic range across all 4 channels: R (lacy web), G (soft bubbles), B (vertical streaks), A (mist).
	lo := [4]u8{255, 255, 255, 255}
	hi := [4]u8{0, 0, 0, 0}
	r_dark := 0
	for i in 0..<N*N {
		for ch in 0..<4 {
			v := mip0[i*4 + ch]
			lo[ch] = min(lo[ch], v)
			hi[ch] = max(hi[ch], v)
		}
		if mip0[i*4 + 0] < 35 do r_dark += 1
	}
	for ch in 0..<4 {
		testing.expect(t, hi[ch] - lo[ch] >= 160)
	}
	// Lacy foam must have substantial dark gaps between cellular strands (never solid white blobs).
	testing.expect(t, r_dark > N*N/6)

	// B channel must be vertically elongated (horizontal gradient >> vertical gradient).
	grad_u, grad_v: f64
	for y in 0..<N {
		yp := (y + 1) & (N - 1)
		for x in 0..<N {
			xp := (x + 1) & (N - 1)
			v0 := f64(mip0[(y*N + x)*4 + 2])
			grad_u += abs(f64(mip0[(y*N + xp)*4 + 2]) - v0)
			grad_v += abs(f64(mip0[(yp*N + x)*4 + 2]) - v0)
		}
	}
	testing.expect(t, grad_u > grad_v*3.0)

	// Seamless edge periodicity across all 4 channels: wrap step matches mean interior 1-texel step.
	for ch in 0..<4 {
		wx, ix, wz, iz: f64
		for y in 0..<N {
			wx += abs(f64(mip0[(y*N + (N - 1))*4 + ch]) - f64(mip0[(y*N + 0)*4 + ch]))
			for x in 0..<N - 1 do ix += abs(f64(mip0[(y*N + x)*4 + ch]) - f64(mip0[(y*N + x + 1)*4 + ch]))
		}
		for x in 0..<N {
			wz += abs(f64(mip0[((N - 1)*N + x)*4 + ch]) - f64(mip0[(0*N + x)*4 + ch]))
			for y in 0..<N - 1 do iz += abs(f64(mip0[(y*N + x)*4 + ch]) - f64(mip0[((y + 1)*N + x)*4 + ch]))
		}
		mean_wx, mean_ix := wx/f64(N), ix/f64(N*(N - 1))
		mean_wz, mean_iz := wz/f64(N), iz/f64(N*(N - 1))
		testing.expect(t, mean_wx < mean_ix*1.4)
		testing.expect(t, mean_wz < mean_iz*1.4)
	}

	// Mean channel energy preserved down to 1x1 mip.
	mean0: [4]f64
	for i in 0..<N*N do for ch in 0..<4 do mean0[ch] += f64(mip0[i*4 + ch])/255.0
	for ch in 0..<4 do mean0[ch] /= f64(N*N)
	mip_last := water_mip_bytes(&tex, WATER_FOAM_LEVELS - 1)
	for ch in 0..<4 {
		testing.expect(t, abs(f64(mip_last[ch])/255.0 - mean0[ch]) < 0.02)
	}
}

@(test)
water_porosity_and_optics_luts :: proc(t: ^testing.T) {
	// Every Mat has valid physical Lagarde (2012) parameters in range.
	for row, m in WATER_POROSITY {
		testing.expect(t, row.porosity >= 0 && row.porosity <= 1)
		testing.expect(t, row.wet_darken >= 0.35 && row.wet_darken <= 1.0)
		testing.expect(t, row.wet_roughness >= 0.10 && row.wet_roughness <= 0.60)
		testing.expect(t, row.wick_scale >= 0 && row.wick_scale <= 1)
		if m == .Glacier_Ice {
			testing.expect_value(t, row, WATER_POROSITY[.Snow])
		} else if m != .Air && !is(m, LEAVES) && m != .Snow {
			testing.expect(t, row.porosity >= 0.40 && row.porosity <= 0.90)
			testing.expect(t, row.wet_roughness >= 0.14 && row.wet_roughness <= 0.24)
		}
	}

	// Spot-check key material classes against the physical spec.
	for m in ([?]Mat{.Sand, .Silt, .Gravel, .Loam, .Dirt, .Sandstone, .Mudstone, .Tuff, .Peat}) {
		row := WATER_POROSITY[m]
		testing.expect(t, row.porosity >= 0.75 && row.porosity <= 0.90)
		testing.expect(t, row.wet_darken >= 0.40 && row.wet_darken <= 0.45)
		testing.expect(t, row.wick_scale >= 0.75)
	}
	for m in ([?]Mat{.Granite, .Basalt, .Limestone, .Slate, .Wood, .Shii_Bark}) {
		row := WATER_POROSITY[m]
		testing.expect(t, row.porosity >= 0.40 && row.porosity <= 0.65)
	}
	for m in ([?]Mat{.Granite, .Basalt, .Limestone, .Slate, .Dolerite, .Quartzite, .Marble}) {
		row := WATER_POROSITY[m]
		testing.expect(t, row.wet_darken >= 0.58 && row.wet_darken <= 0.68)
		testing.expect(t, row.wick_scale < WATER_POROSITY[.Sand].wick_scale)
	}
	for m in ([?]Mat{.Air, .Snow, .Leaves, .Shii_Leaves, .Pine_Needles, .Birch_Leaves, .Alder_Leaves}) {
		testing.expect(t, WATER_POROSITY[m].porosity <= 0.15)
	}

	// Verify 256-entry packed RGBA8 LUT round-trips cleanly against f32 LUT.
	lut_u8  := water_porosity_lut_rgba8()
	lut_f32 := water_porosity_lut_f32()
	for i in 0..<WATER_MAT_LUT_SIZE {
		testing.expect(t, abs(f32(lut_u8[i][0])/255.0 - lut_f32[i].porosity)      < 0.005)
		testing.expect(t, abs(f32(lut_u8[i][1])/255.0 - lut_f32[i].wet_darken)    < 0.005)
		testing.expect(t, abs(f32(lut_u8[i][2])/255.0 - lut_f32[i].wet_roughness) < 0.005)
		testing.expect(t, abs(f32(lut_u8[i][3])/255.0 - lut_f32[i].wick_scale)    < 0.005)
	}

	// Verify all 6 geological water optical types match Beer-Lambert physical invariants.
	testing.expect_value(t, len(WATER_OPTICS), WATER_OPTICS_COUNT)
	for o in WATER_OPTICS {
		for ch in 0..<3 {
			testing.expect(t, o.sigma_a[ch] > 0 && o.sigma_s[ch] > 0)
			albedo := o.sigma_s[ch]/(o.sigma_a[ch] + o.sigma_s[ch])
			testing.expect(t, albedo > 0 && albedo < 1)
		}
		testing.expect(t, o.sigma_a.w > 0.5 && o.sigma_a.w < 0.9)
		testing.expect(t, o.sigma_s.w > 0)
	}
	// Exact spec checks on signature channels:
	testing.expect_value(t, WATER_OPTICS[.Open_Ocean].sigma_a.xyz,      [3]f32{0.38, 0.06, 0.02})
	testing.expect_value(t, WATER_OPTICS[.Clear_River].sigma_a.xyz,     [3]f32{0.42, 0.14, 0.08})
	testing.expect_value(t, WATER_OPTICS[.Karst_Blue_Pool].sigma_a.xyz, [3]f32{0.45, 0.08, 0.015})
	testing.expect_value(t, WATER_OPTICS[.Peat_Bog].sigma_a.xyz,        [3]f32{0.14, 0.52, 1.25})
	testing.expect_value(t, WATER_OPTICS[.Silty_Flood].sigma_a.xyz,     [3]f32{0.58, 0.46, 0.34})
	testing.expect_value(t, WATER_OPTICS[.Glacial_Melt].sigma_a.xyz,    [3]f32{0.30, 0.10, 0.06})
	// Out-of-range clamp guard.
	testing.expect_value(t, water_optics_for(99), WATER_OPTICS[.Glacial_Melt])
}

@(test)
water_half_float_packing :: proc(t: ^testing.T) {
	// Exact IEEE-754 binary16 bit patterns.
	testing.expect_value(t, f32_to_f16_bits(0.0),       u16(0x0000))
	testing.expect_value(t, f32_to_f16_bits(0.5),       u16(0x3800))
	testing.expect_value(t, f32_to_f16_bits(1.0),       u16(0x3C00))
	testing.expect_value(t, f32_to_f16_bits(-2.0),      u16(0xC000))
	testing.expect_value(t, f32_to_f16_bits(65504.0),   u16(0x7BFF))
	testing.expect_value(t, f32_to_f16_bits(-65504.0),  u16(0xFBFF))
	// Overflow clamps safely to finite +/-65504 (never +/-Inf); NaN maps to 0.
	testing.expect_value(t, f32_to_f16_bits(1e9),       u16(0x7BFF))
	testing.expect_value(t, f32_to_f16_bits(-1e9),      u16(0xFBFF))
	testing.expect_value(t, f32_to_f16_bits(math.nan_f32()), u16(0x0000))

	// Round-trip precision across terrain elevations, seafloor depths, and [0, 1] optical scalars.
	samples := [?]f32{-120.0, -15.5, -0.15, 0.0, 0.03, 0.25, 0.78, 1.0, 12.5, 347.0, 692.0, 1800.0}
	for v in samples {
		h := f32_to_f16_bits(v)
		u := f16_bits_to_f32(h)
		testing.expect(t, abs(u - v) <= max(abs(v)*0.002, 0.001))
	}
}

@(test)
water_island_map_synthetic_and_real :: proc(t: ^testing.T) {
	// 1. Synthetic island with sheltered bay, exposed windward headland, wooded hill, steep basalt cliff, and open ocean.
	// Use 128 x 128 at 32 m/cell (4,096 m across) so FETCH = 500 m (~15 cells) separates bay, coast, and open sea cleanly.
	N :: 128
	D :: f32(32)
	// Formed is >100 KB (holds Rocks stack tables); allocate off-stack so worker thread stacks never overflow.
	f := new(Formed)
	defer free(f)
	f.region.size = f64(N)*f64(D)
	f.region.shape.swell = 0 // swell from north (-z)
	g := Grid{
		n = N, d = D,
		z = make([]f32, N*N, context.temp_allocator),
		sea = make([]bool, N*N, context.temp_allocator),
		base = make([]f32, N*N, context.temp_allocator),
	}
	f.land.n = N
	f.land.grid = &g
	f.land.z[0] = g.z
	f.land.lifted = make([]f32, N*N, context.temp_allocator)
	f.land.slope = make([]f32, N*N, context.temp_allocator)
	f.land.community = make([]u8, N*N, context.temp_allocator)
	f.land.flora = make([]u8, N*N, context.temp_allocator)
	f.land.age = make([]f32, N*N, context.temp_allocator)
	f.land.lake = make([]u8, N*N, context.temp_allocator)
	f.land.surf = make([]f32, N*N, context.temp_allocator)
	f.land.swell = make([]f32, N*N, context.temp_allocator)
	for &m in f.rocks.table[ROCK_SIM] do m = .Basalt

	// C-shaped island open to the south (+z), shielding a deep sheltered bay inside and exposing north headland to swell.
	for y in 0..<N do for x in 0..<N {
		c := y*N + x
		f.land.community[c] = 255
		dx, dy := f32(x - N/2), f32(y - N/2)
		dist := math.hypot(dx, dy)
		in_bay := abs(dx) < 5 && y >= N/2 - 6 && y < N/2 + 32
		is_land := dist < 30 && !in_bay
		g.sea[c] = !is_land
		if is_land {
			g.z[c] = 40 + 4*(30 - dist)
			f.land.lifted[c] = g.z[c] + 15
			f.land.community[c] = u8(Community_Kind.Slope)
			f.land.age[c] = 220
			f.land.slope[c] = 0.25
		} else {
			g.z[c] = -25
			f.land.lifted[c] = 5
		}
	}
	// Mark one steep bare basalt cliff cell, one inland lake cell, and nearshore windward surf cells.
	cliff_c := (N/2 - 20)*N + N/2
	wood_c  := (N/2 - 16)*N + N/2
	lake_c  := (N/2 - 12)*N + (N/2 - 12)
	f.land.slope[cliff_c] = 2.0 // steeper than SOIL_HOLDS -> bare rock, zero canopy
	f.land.lake[lake_c] = 1     // inland lake -> bed height only, zero canopy
	north_near_sea := (N/2 - 31)*N + N/2
	f.land.surf[north_near_sea] = 0.72
	bay_sea  := (N/2 + 4)*N + N/2
	open_sea := 6*N + 6

	// Hash Land arrays before packing to prove water_build_island_map is strictly read-only.
	h_z := hash.fnv64a(slice.to_bytes(f.land.z[0]))
	h_l := hash.fnv64a(slice.to_bytes(f.land.lifted))
	h_s := hash.fnv64a(slice.to_bytes(f.land.surf))

	packed := water_build_island_map(f)
	defer delete(packed)
	testing.expect_value(t, len(packed), N*N*4)

	testing.expect_value(t, hash.fnv64a(slice.to_bytes(f.land.z[0])), h_z)
	testing.expect_value(t, hash.fnv64a(slice.to_bytes(f.land.lifted)), h_l)
	testing.expect_value(t, hash.fnv64a(slice.to_bytes(f.land.surf)), h_s)

	unpack :: proc(p: []u16, c: int) -> [4]f32 {
		return {f16_bits_to_f32(p[c*4 + 0]), f16_bits_to_f32(p[c*4 + 1]), f16_bits_to_f32(p[c*4 + 2]), f16_bits_to_f32(p[c*4 + 3])}
	}

	wood  := unpack(packed, wood_c)
	cliff := unpack(packed, cliff_c)
	lake  := unpack(packed, lake_c)
	near  := unpack(packed, north_near_sea)
	bay   := unpack(packed, bay_sea)
	open  := unpack(packed, open_sea)

	// Every texel across the full map must be finite, with B in [0, 1], A in (0, 1], and R matching f16(lifted).
	for c in 0..<N*N {
		v := unpack(packed, c)
		for ch in 0..<4 do testing.expect(t, !math.is_nan(v[ch]) && !math.is_inf(v[ch]))
		testing.expect_value(t, packed[c*4 + 0], f32_to_f16_bits(f.land.lifted[c]))
		testing.expect(t, v[2] >= 0 && v[2] <= 1)
		testing.expect(t, v[3] > 0 && v[3] <= 1)
	}

	// R matches f.land.lifted exactly.
	testing.expect(t, abs(wood[0] - f.land.lifted[wood_c]) < 0.1)
	testing.expect(t, abs(open[0] - f.land.lifted[open_sea]) < 0.1)
	// G adds forest canopy height on wooded slopes (> 5 m), but not on bare cliffs, lakes, or sea.
	testing.expect(t, wood[1] > g.z[wood_c] + 5.0)
	testing.expect(t, abs(cliff[1] - g.z[cliff_c]) < 0.1)
	testing.expect(t, abs(lake[1]  - g.z[lake_c])  < 0.1)
	testing.expect(t, abs(open[1]  - g.z[open_sea]) < 0.1)
	// B: open ocean high, exposed north surf high, sheltered bay low!
	testing.expect(t, open[2] > 0.85)
	testing.expect(t, near[2] > 0.55)
	testing.expect(t, bay[2]  < 0.15)
	// A: wooded forest darker than pale rock/bright covers; deep ocean low (~0.03).
	testing.expect(t, abs(open[3] - 0.03) < 0.01)
	testing.expect(t, wood[3] > 0.02 && wood[3] < 0.30)
	testing.expect(t, cliff[3] > 0.02 && cliff[3] < 0.15)
}
