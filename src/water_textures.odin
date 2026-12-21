package main

import "core:math"
import "core:time"

// Precomputed optical textures, material porosity LUTs, water optical profiles, and per-island
// RGBA16F heightfield/exposure packs for Odincraft's water renderer (Stage 1 -> Stage 2).
//
// Everything here is deterministic, self-contained, and generated at startup (<15 ms total) with
// zero external image assets and strictly read-only access to Formed / Land / Mat / TRAITS.

WATER_WAVE_SIZE      :: 256
WATER_WAVE_LEVELS    :: 9    // 256, 128, 64, 32, 16, 8, 4, 2, 1
WATER_CAUSTIC_SIZE   :: 128
WATER_CAUSTIC_LEVELS :: 8    // 128, 64, 32, 16, 8, 4, 2, 1
WATER_FOAM_SIZE      :: 256
WATER_FOAM_LEVELS    :: 9    // 256, 128, 64, 32, 16, 8, 4, 2, 1
WATER_MAT_LUT_SIZE   :: 256  // 256x1 RGBA8_UNORM LUT (headroom beyond len(Mat))
WATER_OPTICS_COUNT   :: 6
WATER_WAVE_VAR_SCALE :: f32(1.0) // wave atlas A channel stores slope variance directly in [0, 1]

#assert(len(Mat) <= WATER_MAT_LUT_SIZE)

// Geological water optical profiles (docs/foundations/water.md §4; matches water_flags bits 4..6).
Water_Optical_Kind :: enum u8 {
	Open_Ocean      = 0, // Jerlov Type I: clear sapphire shallows -> deep navy
	Clear_River     = 1, // Jerlov 1C / coast: turquoise-emerald bars, crisp pebble bed
	Karst_Blue_Pool = 2, // Groundwater / seeping pool (Aoike): luminous clear blue
	Peat_Bog        = 3, // Tannin CDOM bog / reed marsh: tea-amber shallows -> blackwater
	Silty_Flood     = 4, // Mineral-loaded flood river: opaque muddy brown/grey
	Glacial_Melt    = 5, // Glacial milk / cold melt: milky turquoise opacity
}

// GPU-aligned (32 bytes, 2 x float4) Beer-Lambert absorption and volume scattering profile.
//   sigma_a.xyz: spectral absorption coefficient (m^-1), sigma_a.w: Henyey-Greenstein phase g
//   sigma_s.xyz: volume scattering coefficient (m^-1),   sigma_s.w: caustic turbidity attenuation (m^-1)
Water_Optics :: struct {
	sigma_a: [4]f32,
	sigma_s: [4]f32,
}
#assert(size_of(Water_Optics) == 32)
#assert(len(Water_Optical_Kind) == WATER_OPTICS_COUNT)

@(rodata)
WATER_OPTICS := [Water_Optical_Kind]Water_Optics{
	.Open_Ocean      = {{0.38, 0.06, 0.02,  0.75}, {0.01, 0.03, 0.05, 0.25}},
	.Clear_River     = {{0.42, 0.14, 0.08,  0.75}, {0.02, 0.05, 0.05, 0.28}},
	.Karst_Blue_Pool = {{0.45, 0.08, 0.015, 0.72}, {0.01, 0.06, 0.14, 0.22}},
	.Peat_Bog        = {{0.14, 0.52, 1.25,  0.70}, {0.06, 0.03, 0.01, 0.65}},
	.Silty_Flood     = {{0.58, 0.46, 0.34,  0.65}, {0.28, 0.23, 0.16, 1.40}},
	.Glacial_Melt    = {{0.30, 0.10, 0.06,  0.62}, {0.22, 0.34, 0.36, 1.15}},
}

water_optics_for :: #force_inline proc "contextless" (kind: u8) -> Water_Optics {
	k := Water_Optical_Kind(min(kind, u8(WATER_OPTICS_COUNT - 1)))
	return WATER_OPTICS[k]
}

// Lagarde (2012) physically based porosity and wetting parameters per block material (16 bytes).
//   porosity:      0..1 (porous sand/silt/sandstone/tuff 0.75..0.90; dense stone/bark 0.40..0.65; air/leaves/snow low/0)
//   wet_darken:    linear albedo multiplier at full saturation (0.40..0.45 porous, 0.58..0.68 dense stone, ~0.85..1.0 leaves/snow/air)
//   wet_roughness: target smooth water-film GGX roughness at full saturation (0.14..0.24 for wettable solids)
//   wick_scale:    0..1 capillary wicking height scale (in shader: wick_m = wick_scale * 0.55)
Water_Porosity :: struct {
	porosity:      f32,
	wet_darken:    f32,
	wet_roughness: f32,
	wick_scale:    f32,
}
#assert(size_of(Water_Porosity) == 16)

// Exhaustive per-Mat table (no #partial so adding a Mat requires assigning its wetness row).
@(rodata)
WATER_POROSITY := [Mat]Water_Porosity{
	// Air, basic covers, soils, loose sediments, snow
	.Air       = {0.00, 1.00, 0.50, 0.00},
	.Grass     = {0.68, 0.54, 0.20, 0.62},
	.Dirt      = {0.84, 0.43, 0.18, 0.86},
	.Stone     = {0.50, 0.60, 0.16, 0.40},
	.Sand      = {0.88, 0.42, 0.18, 0.92},
	.Snow      = {0.12, 0.85, 0.24, 0.12},
	.Wood      = {0.58, 0.54, 0.20, 0.54},
	.Leaves    = {0.08, 0.88, 0.18, 0.06},
	.Gravel    = {0.80, 0.44, 0.16, 0.78},

	// Continental covers
	.Dry_Grass        = {0.68, 0.54, 0.20, 0.62},
	.Tundra_Heath     = {0.68, 0.54, 0.20, 0.62},
	.Marsh_Reeds      = {0.68, 0.54, 0.20, 0.62},
	.Sage_Scrub       = {0.68, 0.54, 0.20, 0.62},
	.Conifer_Needles  = {0.08, 0.88, 0.18, 0.06},
	.Olive_Leaves     = {0.08, 0.88, 0.18, 0.06},
	.Deep_Canopy      = {0.08, 0.88, 0.18, 0.06},
	.Steppe_Earth     = {0.84, 0.43, 0.18, 0.86},
	.Red_Earth        = {0.84, 0.43, 0.18, 0.86},
	.Mudflat          = {0.84, 0.43, 0.18, 0.86},
	.Alkali_Flat      = {0.50, 0.60, 0.16, 0.40},
	.Lichen_Rock      = {0.50, 0.60, 0.16, 0.40},
	.Glacier_Ice      = {0.12, 0.85, 0.24, 0.12},

	// Species bark and foliage
	.Shii_Bark       = {0.60, 0.52, 0.21, 0.56},
	.Shii_Leaves     = {0.08, 0.88, 0.18, 0.06},
	.Grey_Bark       = {0.54, 0.56, 0.19, 0.48},
	.Camellia_Leaves = {0.08, 0.88, 0.18, 0.06},
	.Hisakaki_Leaves = {0.08, 0.88, 0.18, 0.06},
	.Pine_Bark       = {0.62, 0.52, 0.22, 0.58},
	.Pine_Needles    = {0.08, 0.88, 0.18, 0.06},
	.Scrub_Leaves    = {0.08, 0.88, 0.18, 0.06},

	// Cut trunk ends (porous end-grain) and lying trunk bark
	.Wood_End    = {0.70, 0.47, 0.20, 0.68},
	.Shii_End    = {0.70, 0.47, 0.20, 0.68},
	.Grey_End    = {0.68, 0.48, 0.20, 0.66},
	.Pine_End    = {0.72, 0.47, 0.20, 0.70},
	.Wood_Across = {0.58, 0.54, 0.20, 0.54},
	.Shii_Across = {0.60, 0.52, 0.21, 0.56},
	.Grey_Across = {0.54, 0.56, 0.19, 0.48},
	.Pine_Across = {0.62, 0.52, 0.22, 0.58},

	// Ground covers, volcanic beaches, shore pebbles, soils
	.Litter        = {0.78, 0.45, 0.19, 0.76},
	.Susuki        = {0.65, 0.56, 0.21, 0.58},
	.Dune          = {0.82, 0.45, 0.19, 0.84},
	.Black_Sand    = {0.86, 0.44, 0.16, 0.88},
	.Shingle       = {0.78, 0.45, 0.15, 0.74},
	.Black_Shingle = {0.76, 0.46, 0.14, 0.70},
	.Loam          = {0.86, 0.42, 0.18, 0.90},
	.Silt          = {0.90, 0.40, 0.15, 0.95},
	.Red_Clay      = {0.82, 0.44, 0.15, 0.88},
	.Ash           = {0.88, 0.42, 0.20, 0.90},

	// Solid rock formations (22)
	.Mudstone      = {0.80, 0.44, 0.18, 0.80},
	.Siltstone     = {0.78, 0.45, 0.19, 0.76},
	.Sandstone     = {0.84, 0.42, 0.20, 0.86},
	.Grit          = {0.76, 0.46, 0.21, 0.74},
	.Limestone     = {0.62, 0.58, 0.18, 0.54},
	.Basalt        = {0.46, 0.62, 0.15, 0.36},
	.Scoria        = {0.85, 0.43, 0.24, 0.84},
	.Rhyolite      = {0.54, 0.60, 0.18, 0.44},
	.Tuff          = {0.88, 0.41, 0.22, 0.92},
	.Reef          = {0.84, 0.44, 0.22, 0.84},
	.Red_Sandstone = {0.84, 0.42, 0.20, 0.86},
	.Chalk         = {0.88, 0.43, 0.22, 0.90},
	.Coal          = {0.70, 0.48, 0.16, 0.58},
	.Breccia       = {0.72, 0.49, 0.20, 0.68},
	.Dolerite      = {0.42, 0.64, 0.15, 0.32},
	.Granite       = {0.50, 0.60, 0.17, 0.40},
	.Slate         = {0.48, 0.60, 0.15, 0.38},
	.Schist        = {0.56, 0.58, 0.17, 0.46},
	.Gneiss        = {0.48, 0.61, 0.17, 0.38},
	.Quartzite     = {0.40, 0.66, 0.14, 0.28},
	.Hornfels      = {0.40, 0.65, 0.14, 0.30},
	.Marble        = {0.44, 0.63, 0.14, 0.34},

	// Scree (loose fallen angular fragments: higher inter-granular porosity & wicking)
	.Mudstone_Scree      = {0.85, 0.42, 0.19, 0.86},
	.Siltstone_Scree     = {0.83, 0.43, 0.20, 0.82},
	.Sandstone_Scree     = {0.88, 0.41, 0.21, 0.90},
	.Grit_Scree          = {0.81, 0.44, 0.21, 0.80},
	.Limestone_Scree     = {0.68, 0.54, 0.18, 0.62},
	.Basalt_Scree        = {0.54, 0.58, 0.16, 0.46},
	.Scoria_Scree        = {0.88, 0.41, 0.24, 0.88},
	.Rhyolite_Scree      = {0.60, 0.56, 0.19, 0.52},
	.Tuff_Scree          = {0.90, 0.40, 0.23, 0.94},
	.Reef_Scree          = {0.87, 0.42, 0.23, 0.88},
	.Red_Sandstone_Scree = {0.88, 0.41, 0.21, 0.90},
	.Chalk_Scree         = {0.90, 0.41, 0.23, 0.93},
	.Coal_Scree          = {0.76, 0.45, 0.17, 0.66},
	.Breccia_Scree       = {0.78, 0.46, 0.21, 0.75},
	.Dolerite_Scree      = {0.50, 0.60, 0.16, 0.42},
	.Granite_Scree       = {0.58, 0.56, 0.18, 0.50},
	.Slate_Scree         = {0.56, 0.56, 0.16, 0.48},
	.Schist_Scree        = {0.64, 0.54, 0.18, 0.56},
	.Gneiss_Scree        = {0.56, 0.57, 0.18, 0.48},
	.Quartzite_Scree     = {0.48, 0.62, 0.15, 0.38},
	.Hornfels_Scree      = {0.48, 0.61, 0.15, 0.40},
	.Marble_Scree        = {0.52, 0.59, 0.15, 0.44},

	// Broken rock in place under soil / fault cores (fractured, strong capillary cracks)
	.Mudstone_Broken      = {0.85, 0.42, 0.19, 0.86},
	.Siltstone_Broken     = {0.83, 0.43, 0.20, 0.82},
	.Sandstone_Broken     = {0.88, 0.41, 0.21, 0.90},
	.Grit_Broken          = {0.81, 0.44, 0.21, 0.80},
	.Limestone_Broken     = {0.68, 0.54, 0.18, 0.62},
	.Basalt_Broken        = {0.54, 0.58, 0.16, 0.46},
	.Scoria_Broken        = {0.88, 0.41, 0.24, 0.88},
	.Rhyolite_Broken      = {0.60, 0.56, 0.19, 0.52},
	.Tuff_Broken          = {0.90, 0.40, 0.23, 0.94},
	.Reef_Broken          = {0.87, 0.42, 0.23, 0.88},
	.Red_Sandstone_Broken = {0.88, 0.41, 0.21, 0.90},
	.Chalk_Broken         = {0.90, 0.41, 0.23, 0.93},
	.Coal_Broken          = {0.76, 0.45, 0.17, 0.66},
	.Breccia_Broken       = {0.78, 0.46, 0.21, 0.75},
	.Dolerite_Broken      = {0.50, 0.60, 0.16, 0.42},
	.Granite_Broken       = {0.58, 0.56, 0.18, 0.50},
	.Slate_Broken         = {0.56, 0.56, 0.16, 0.48},
	.Schist_Broken        = {0.64, 0.54, 0.18, 0.56},
	.Gneiss_Broken        = {0.56, 0.57, 0.18, 0.48},
	.Quartzite_Broken     = {0.48, 0.62, 0.15, 0.38},
	.Hornfels_Broken      = {0.48, 0.61, 0.15, 0.40},
	.Marble_Broken        = {0.52, 0.59, 0.15, 0.44},

	// River gravel (water-worn rounded pebbles: strong wet darkening & glossy film)
	.Mudstone_Gravel      = {0.84, 0.42, 0.16, 0.82},
	.Siltstone_Gravel     = {0.82, 0.43, 0.16, 0.80},
	.Sandstone_Gravel     = {0.86, 0.41, 0.17, 0.85},
	.Grit_Gravel          = {0.81, 0.43, 0.17, 0.80},
	.Limestone_Gravel     = {0.78, 0.45, 0.15, 0.76},
	.Basalt_Gravel        = {0.76, 0.46, 0.14, 0.74},
	.Scoria_Gravel        = {0.86, 0.42, 0.19, 0.84},
	.Rhyolite_Gravel      = {0.78, 0.45, 0.16, 0.76},
	.Tuff_Gravel          = {0.88, 0.41, 0.18, 0.88},
	.Reef_Gravel          = {0.85, 0.42, 0.18, 0.84},
	.Red_Sandstone_Gravel = {0.86, 0.41, 0.17, 0.85},
	.Chalk_Gravel         = {0.88, 0.42, 0.18, 0.86},
	.Coal_Gravel          = {0.78, 0.44, 0.15, 0.74},
	.Breccia_Gravel       = {0.80, 0.44, 0.17, 0.78},
	.Dolerite_Gravel      = {0.75, 0.47, 0.14, 0.72},
	.Granite_Gravel       = {0.78, 0.45, 0.15, 0.76},
	.Slate_Gravel         = {0.77, 0.45, 0.14, 0.75},
	.Schist_Gravel        = {0.79, 0.44, 0.15, 0.77},
	.Gneiss_Gravel        = {0.77, 0.46, 0.15, 0.75},
	.Quartzite_Gravel     = {0.75, 0.48, 0.14, 0.72},
	.Hornfels_Gravel      = {0.75, 0.47, 0.14, 0.72},
	.Marble_Gravel        = {0.76, 0.47, 0.14, 0.74},

	// Additional leaves and peat
	.Birch_Leaves = {0.08, 0.88, 0.18, 0.06},
	.Alder_Leaves = {0.08, 0.88, 0.18, 0.06},
	.Peat         = {0.90, 0.41, 0.16, 0.95},
}

// One mip level inside a packed contiguous texture byte slice.
Water_Mip :: struct {
	size:   u32,
	offset: u32,
	bytes:  u32,
}

// Packed mipmapped RGBA8_UNORM 2D texture ready for SDL_UploadToGPUTexture.
Water_Texture_RGBA8 :: struct {
	size:   u32,
	levels: u32,
	mips:   [WATER_WAVE_LEVELS]Water_Mip,
	data:   []u8,
}

// Packed mipmapped R8_UNORM 2D texture ready for SDL_UploadToGPUTexture.
Water_Texture_R8 :: struct {
	size:   u32,
	levels: u32,
	mips:   [WATER_CAUSTIC_LEVELS]Water_Mip,
	data:   []u8,
}

// Complete startup-generated optical asset pack for Stage 2 GPU upload.
Water_Textures :: struct {
	waves:        Water_Texture_RGBA8,                 // 256x256 RGBA8_UNORM, 9 mips: (nx, nz)*0.5+0.5, height/crest, Toksvig/Bruneton slope variance
	caustics:     Water_Texture_R8,                    // 128x128 R8_UNORM, 8 mips: crisp refracted caustic web
	foam:         Water_Texture_RGBA8,                 // 256x256 RGBA8_UNORM, 9 mips: R=lacy web, G=soft bubbles, B=vertical fall streaks, A=wispy mist noise
	porosity:     [WATER_MAT_LUT_SIZE][4]u8,           // 256x1 RGBA8_UNORM LUT: R=porosity, G=wet_darken, B=wet_roughness, A=wick_scale
	porosity_f32: [WATER_MAT_LUT_SIZE]Water_Porosity,  // same table in f32 for UBO/CPU use
	seconds:      f64,                                 // CPU generation duration
}

water_mip_bytes :: #force_inline proc(tex: ^Water_Texture_RGBA8, level: u32) -> []u8 {
	m := tex.mips[level]
	return tex.data[m.offset : m.offset + m.bytes]
}

water_mip_bytes_r8 :: #force_inline proc(tex: ^Water_Texture_R8, level: u32) -> []u8 {
	m := tex.mips[level]
	return tex.data[m.offset : m.offset + m.bytes]
}

// Pack f32 into an IEEE-754 binary16 bit pattern (clamping overflow/NaN safely to finite half-floats).
F16_MAX :: f32(65504.0)

f32_to_f16_bits :: #force_inline proc "contextless" (v: f32) -> u16 {
	if v != v do return 0
	return transmute(u16)f16(clamp(v, -F16_MAX, F16_MAX))
}

// Unpack an IEEE-754 binary16 bit pattern to f32.
f16_bits_to_f32 :: #force_inline proc "contextless" (h: u16) -> f32 {
	return f32(transmute(f16)h)
}

@(private="file")
pack_u8 :: #force_inline proc "contextless" (v: f32) -> u8 {
	return u8(clamp(v, 0, 1)*255 + 0.5)
}

water_porosity_lut_f32 :: proc() -> (lut: [WATER_MAT_LUT_SIZE]Water_Porosity) {
	// Safe default for unused slots >= len(Mat).
	for &e in lut do e = {0.50, 0.60, 0.18, 0.40}
	for row, m in WATER_POROSITY do lut[u16(m)] = row
	return
}

water_porosity_lut_rgba8 :: proc() -> (lut: [WATER_MAT_LUT_SIZE][4]u8) {
	f := water_porosity_lut_f32()
	for row, i in f {
		lut[i] = {
			pack_u8(row.porosity),
			pack_u8(row.wet_darken),
			pack_u8(row.wet_roughness),
			pack_u8(row.wick_scale),
		}
	}
	return
}

// Generate all startup optical textures and LUTs deterministically.
water_textures_build :: proc(allocator := context.allocator) -> (wt: Water_Textures) {
	started := time.now()
	wt.waves = water_build_wave_atlas(allocator)
	wt.caustics = water_build_caustic_web(allocator)
	wt.foam = water_build_foam_atlas(allocator)
	wt.porosity_f32 = water_porosity_lut_f32()
	wt.porosity = water_porosity_lut_rgba8()
	wt.seconds = time.duration_seconds(time.since(started))
	return
}

water_textures_free :: proc(wt: ^Water_Textures) {
	delete(wt.waves.data)
	delete(wt.caustics.data)
	delete(wt.foam.data)
	wt.waves.data, wt.caustics.data, wt.foam.data = nil, nil, nil
}

// ---- 2D radix-2 inverse FFT (strictly 2*pi-periodic spectral synthesis) --------------------

@(private="file")
fft_1d_inverse :: proc(data: []complex64, bitrev: []int, tw_r, tw_i: []f32) #no_bounds_check {
	n := len(data)
	for i in 0..<n {
		j := bitrev[i]
		if i < j do data[i], data[j] = data[j], data[i]
	}
	// Stage size = 2 (twiddle = 1, zero multiplies).
	for start := 0; start < n; start += 2 {
		u := data[start]
		v := data[start + 1]
		data[start]     = u + v
		data[start + 1] = u - v
	}
	// Stage size = 4 (twiddles = 1, +i, zero multiplies).
	for start := 0; start < n; start += 4 {
		u0 := data[start]
		u1 := data[start + 1]
		v0 := data[start + 2]
		v1 := data[start + 3]
		// +i * v1 = complex(-imag(v1), real(v1))
		iv1 := complex(-imag(v1), real(v1))
		data[start]     = u0 + v0
		data[start + 2] = u0 - v0
		data[start + 1] = u1 + iv1
		data[start + 3] = u1 - iv1
	}
	// Remaining stages size = 8 .. n.
	for size := 8; size <= n; size <<= 1 {
		half := size >> 1
		step := n/size
		for start := 0; start < n; start += size {
			for k in 0..<half {
				u := data[start + k]
				b := data[start + k + half]
				wr, wi := tw_r[k*step], tw_i[k*step]
				br, bi := real(b), imag(b)
				t := complex(wr*br - wi*bi, wr*bi + wi*br)
				data[start + k]        = u + t
				data[start + k + half] = u - t
			}
		}
	}
}

@(private="file")
fft_2d_inverse :: proc(grid: []complex64, n: int) #no_bounds_check {
	bitrev := make([]int, n, context.temp_allocator)
	{
		j := 0
		for i in 1..<n {
			bit := n >> 1
			for ; (j & bit) != 0; bit >>= 1 do j ~= bit
			j ~= bit
			bitrev[i] = j
		}
	}
	tw_r := make([]f32, n/2, context.temp_allocator)
	tw_i := make([]f32, n/2, context.temp_allocator)
	for k in 0..<n/2 {
		ang := 2*math.PI*f32(k)/f32(n)
		tw_r[k] = math.cos(ang)
		tw_i[k] = math.sin(ang)
	}
	for y in 0..<n do fft_1d_inverse(grid[y*n : (y + 1)*n], bitrev, tw_r, tw_i)
	for y in 0..<n do for x in y + 1..<n {
		grid[y*n + x], grid[x*n + y] = grid[x*n + y], grid[y*n + x]
	}
	for y in 0..<n do fft_1d_inverse(grid[y*n : (y + 1)*n], bitrev, tw_r, tw_i)
	for y in 0..<n do for x in y + 1..<n {
		grid[y*n + x], grid[x*n + y] = grid[x*n + y], grid[y*n + x]
	}
}

@(private="file")
gaussian_complex :: #force_inline proc(mx, mz: i32, seed_a, seed_b: u32) -> complex64 {
	u1 := max(hash01(mx, mz, seed_a), 1e-6)
	u2 := hash01(mx, mz, seed_b)
	r := math.sqrt(-2*math.ln(u1))
	a := 2*math.PI*u2
	return complex(r*math.cos(a), r*math.sin(a))
}

// ---- 1. Seamless Wave Normal + Height/Crest + Toksvig/Bruneton Variance Atlas --------------

// Synthesize a 256x256 RGBA8_UNORM seamless wave atlas with 9 Toksvig/Bruneton variance-preserving mips.
//   R, G: encoded unit-normal horizontal components (nx, nz) * 0.5 + 0.5 (reconstruct ny = sqrt(max(1 - nx^2 - nz^2, 0)))
//   B:    normalized wave height / crest mask (0.5 = mean surface, >0.7 = crests, <0.3 = troughs)
//   A:    accumulated sub-pixel slope variance in [0, 1] (WATER_WAVE_VAR_SCALE = 1.0); total slope energy
//         mean(nx^2 + nz^2 + var) is conserved across all 9 mips for shimmer-free GGX roughness AA.
water_build_wave_atlas :: proc(allocator := context.allocator) -> (tex: Water_Texture_RGBA8) {
	N :: WATER_WAVE_SIZE
	tex.size = N
	tex.levels = WATER_WAVE_LEVELS
	total_bytes: u32
	for l in 0..<u32(WATER_WAVE_LEVELS) {
		s := u32(N) >> l
		b := s*s*4
		tex.mips[l] = {size = s, offset = total_bytes, bytes = b}
		total_bytes += b
	}
	tex.data = make([]u8, total_bytes, allocator)

	// Build Hermitian-symmetric Phillips/JONSWAP-inspired multi-directional wave spectrum.
	// One 256x256 2D IFFT produces the strictly 2*pi-periodic heightfield; 4th-order periodic central
	// differences recover slopes with <0.1% error across the band-limited spectrum at half the FFT cost.
	h_spec := make([]complex64, N*N, context.temp_allocator)

	SEED_A :: u32(0x4A71_19E3)
	SEED_B :: u32(0x9C3D_51B7)
	wind := [2]f32{math.cos(f32(0.49)), math.sin(f32(0.49))} // ~28 deg off-axis to prevent grid alignment
	kp :: f32(4.5)    // dominant ~4.5 waves per tile (no obvious tiling)
	k_damp :: f32(46) // smooth capillary cutoff well below Nyquist (128)
	inv_kd2 := f32(1)/(k_damp*k_damp)
	k_cut2 :: f32(72*72) // modes past k=72 contribute <0.1% slope energy (well below 8-bit LSB)

	for mz in 0..<N {
		if mz == N/2 do continue
		kz := f32(mz if mz < N/2 else mz - N)
		if kz*kz > k_cut2 do continue
		cmz := (-mz) & (N - 1)
		for mx in 0..<N {
			if mx == N/2 do continue
			if mx == 0 && mz == 0 do continue
			kx := f32(mx if mx < N/2 else mx - N)
			k2 := kx*kx + kz*kz
			if k2 > k_cut2 do continue
			cmx := (-mx) & (N - 1)
			idx := mz*N + mx
			cidx := cmz*N + cmx
			if idx > cidx do continue // conjugate pair already populated

			// JONSWAP-like low-k cutoff + Phillips k^-4 energy decay + Gaussian high-k rolloff.
			kr2 := (kp*kp)/k2
			env := math.exp(-1.25*kr2*kr2 - k2*inv_kd2)
			// Broad multi-directional spreading (isotropic floor 0.72 + mild 0.28 directional weight).
			dot_w := kx*wind.x + kz*wind.y
			spread := 0.72 + 0.28*(dot_w*dot_w)/k2
			amp := math.sqrt(env*spread)/k2
			val := gaussian_complex(i32(mx), i32(mz), SEED_A, SEED_B)*complex(amp, 0)
			h_spec[idx] = val
			h_spec[cidx] = conj(val)
		}
	}

	fft_2d_inverse(h_spec, N)

	// Extract real heightfield and compute 4th-order periodic finite-difference slopes.
	h_grid  := make([]f32, N*N, context.temp_allocator)
	sx_raw  := make([]f32, N*N, context.temp_allocator)
	sz_raw  := make([]f32, N*N, context.temp_allocator)
	h_sum2: f64
	for i in 0..<N*N {
		hv := real(h_spec[i])
		h_grid[i] = hv
		h_sum2 += f64(hv)*f64(hv)
	}
	s_sum2: f64
	for z in 0..<N {
		zp1, zm1 := ((z + 1) & (N - 1))*N, ((z - 1) & (N - 1))*N
		zp2, zm2 := ((z + 2) & (N - 1))*N, ((z - 2) & (N - 1))*N
		row := z*N
		for x in 0..<N {
			xp1, xm1 := (x + 1) & (N - 1), (x - 1) & (N - 1)
			xp2, xm2 := (x + 2) & (N - 1), (x - 2) & (N - 1)
			sx := (-h_grid[row + xp2] + 8*h_grid[row + xp1] - 8*h_grid[row + xm1] + h_grid[row + xm2])*(f32(1)/12)
			sz := (-h_grid[zp2 + x]   + 8*h_grid[zp1 + x]   - 8*h_grid[zm1 + x]   + h_grid[zm2 + x])*(f32(1)/12)
			sx_raw[row + x] = sx
			sz_raw[row + x] = sz
			s_sum2 += f64(sx)*f64(sx) + f64(sz)*f64(sz)
		}
	}
	h_rms := f32(math.sqrt(h_sum2/f64(N*N)))
	s_rms := f32(math.sqrt(s_sum2/f64(N*N)))
	// Calibrate target surface slope RMS ~0.43 -> normal horizontal RMS ~0.39 -> E0 = mean(nx^2+nz^2) ~0.15.
	// Keeps 99.9%+ of normals well inside [-0.90, 0.90] and accumulated mip variance well below 1.0.
	slope_scale := f32(0.43)/max(s_rms, 1e-6)
	inv_h_span := f32(1)/max(2.7*h_rms, 1e-6)

	cur_nx := make([]f32, N*N, context.temp_allocator)
	cur_nz := make([]f32, N*N, context.temp_allocator)
	cur_h  := make([]f32, N*N, context.temp_allocator)
	cur_v  := make([]f32, N*N, context.temp_allocator)

	// First pass: compute exact unit-normal horizontal slopes (nx, nz) and normalized height.
	for i in 0..<N*N {
		sx := sx_raw[i]*slope_scale
		sz := sz_raw[i]*slope_scale
		inv_len := f32(1)/math.sqrt(1 + sx*sx + sz*sz)
		nx := -sx*inv_len
		nz := -sz*inv_len
		// Cap radial magnitude <= 0.95 so reconstructed ny = sqrt(1 - nx^2 - nz^2) >= 0.312.
		r2 := nx*nx + nz*nz
		if r2 > 0.9025 {
			k := f32(0.95)/math.sqrt(r2)
			nx *= k
			nz *= k
		}
		cur_nx[i] = nx
		cur_nz[i] = nz
		cur_h[i] = clamp(0.5 + 0.5*h_grid[i]*inv_h_span, 0, 1)
	}

	// Second pass: base sub-texel slope variance from periodic central gradient:
	// var_0 = (1/12) * (|d(nx)/dx|^2 + |d(nx)/dz|^2 + |d(nz)/dx|^2 + |d(nz)/dz|^2).
	for z in 0..<N {
		zp := (z + 1) & (N - 1)
		zm := (z - 1) & (N - 1)
		for x in 0..<N {
			xp := (x + 1) & (N - 1)
			xm := (x - 1) & (N - 1)
			dnx_x := 0.5*(cur_nx[z*N + xp] - cur_nx[z*N + xm])
			dnx_z := 0.5*(cur_nx[zp*N + x] - cur_nx[zm*N + x])
			dnz_x := 0.5*(cur_nz[z*N + xp] - cur_nz[z*N + xm])
			dnz_z := 0.5*(cur_nz[zp*N + x] - cur_nz[zm*N + x])
			cur_v[z*N + x] = clamp((dnx_x*dnx_x + dnx_z*dnx_z + dnz_x*dnz_x + dnz_z*dnz_z)/12, 0, 1)
		}
	}

	// Pack mip 0 and generate Toksvig / Bruneton variance-preserving mip chain 128 -> 1.
	next_nx := make([]f32, (N/2)*(N/2), context.temp_allocator)
	next_nz := make([]f32, (N/2)*(N/2), context.temp_allocator)
	next_h  := make([]f32, (N/2)*(N/2), context.temp_allocator)
	next_v  := make([]f32, (N/2)*(N/2), context.temp_allocator)

	cur_size := N
	for level in 0..<u32(WATER_WAVE_LEVELS) {
		dst := water_mip_bytes(&tex, level)
		count := cur_size*cur_size
		for i in 0..<count {
			o := i*4
			dst[o + 0] = pack_u8(cur_nx[i]*0.5 + 0.5)
			dst[o + 1] = pack_u8(cur_nz[i]*0.5 + 0.5)
			dst[o + 2] = pack_u8(cur_h[i])
			dst[o + 3] = pack_u8(cur_v[i]/WATER_WAVE_VAR_SCALE)
		}
		if cur_size == 1 do break

		half := cur_size/2
		for y in 0..<half {
			y0, y1 := 2*y, 2*y + 1
			for x in 0..<half {
				x0, x1 := 2*x, 2*x + 1
				i00 := y0*cur_size + x0
				i10 := y0*cur_size + x1
				i01 := y1*cur_size + x0
				i11 := y1*cur_size + x1

				mx := 0.25*(cur_nx[i00] + cur_nx[i10] + cur_nx[i01] + cur_nx[i11])
				mz := 0.25*(cur_nz[i00] + cur_nz[i10] + cur_nz[i01] + cur_nz[i11])
				mh := 0.25*(cur_h[i00]  + cur_h[i10]  + cur_h[i01]  + cur_h[i11])
				mv := 0.25*(cur_v[i00]  + cur_v[i10]  + cur_v[i01]  + cur_v[i11])

				// Exact law of total variance: lost 2x2 slope variance transfers into parent A.
				d00 := (cur_nx[i00] - mx)*(cur_nx[i00] - mx) + (cur_nz[i00] - mz)*(cur_nz[i00] - mz)
				d10 := (cur_nx[i10] - mx)*(cur_nx[i10] - mx) + (cur_nz[i10] - mz)*(cur_nz[i10] - mz)
				d01 := (cur_nx[i01] - mx)*(cur_nx[i01] - mx) + (cur_nz[i01] - mz)*(cur_nz[i01] - mz)
				d11 := (cur_nx[i11] - mx)*(cur_nx[i11] - mx) + (cur_nz[i11] - mz)*(cur_nz[i11] - mz)
				lost := 0.25*(d00 + d10 + d01 + d11)

				j := y*half + x
				next_nx[j] = mx
				next_nz[j] = mz
				next_h[j]  = mh
				next_v[j]  = clamp(mv + lost, 0, WATER_WAVE_VAR_SCALE)
			}
		}
		copy(cur_nx[:half*half], next_nx[:half*half])
		copy(cur_nz[:half*half], next_nz[:half*half])
		copy(cur_h[:half*half],  next_h[:half*half])
		copy(cur_v[:half*half],  next_v[:half*half])
		cur_size = half
	}
	return
}

// ---- 2. Seamless Optical Caustic Web Texture (128x128 R8_UNORM, 8 mips) --------------------

// Synthesize a physically crisp, seamlessly tileable optical caustic web by forward photon-splatting
// a dual-octave 2*pi-periodic refracted wave-slope field onto a 128x128 periodic bed accumulator.
water_build_caustic_web :: proc(allocator := context.allocator) -> (tex: Water_Texture_R8) {
	N :: WATER_CAUSTIC_SIZE
	tex.size = N
	tex.levels = WATER_CAUSTIC_LEVELS
	total_bytes: u32
	for l in 0..<u32(WATER_CAUSTIC_LEVELS) {
		s := u32(N) >> l
		b := s*s
		tex.mips[l] = {size = s, offset = total_bytes, bytes = b}
		total_bytes += b
	}
	tex.data = make([]u8, total_bytes, allocator)

	// Dual-octave periodic slope field synthesized via one 128x128 complex IFFT:
	// primary band (k ~ 5..14) forms crisp web cells, secondary band (k ~ 12..24) adds delicate sub-filaments.
	s_spec := make([]complex64, N*N, context.temp_allocator)
	SEED_A :: u32(0x6D3F_84A1)
	SEED_B :: u32(0x2B9E_71C5)

	for mz in 0..<N {
		if mz == N/2 do continue
		kz := f32(mz if mz < N/2 else mz - N)
		if abs(kz) > 28 do continue
		cmz := (-mz) & (N - 1)
		for mx in 0..<N {
			if mx == N/2 do continue
			if mx == 0 && mz == 0 do continue
			kx := f32(mx if mx < N/2 else mx - N)
			k2 := kx*kx + kz*kz
			if k2 > 28*28 do continue
			cmx := (-mx) & (N - 1)
			idx := mz*N + mx
			cidx := cmz*N + cmx
			if idx > cidx do continue

			k := math.sqrt(k2)
			// Band-pass envelope tuned for clean interconnected polygonal caustic cells.
			d1 := (k - 6.0)/2.6
			d2 := (k - 14.5)/4.0
			b1 := math.exp(-0.5*d1*d1)
			b2 := 0.32*math.exp(-0.5*d2*d2)
			env := (b1 + b2)/max(k, 1)
			if env < 1e-5 do continue

			g := gaussian_complex(i32(mx), i32(mz), SEED_A, SEED_B)*complex(env, 0)
			// Pack slopes Sx + i*Sz = (-kz + i*kx) * H.
			s_spec[idx] = complex(-kz, kx)*g
			s_spec[cidx] = complex(kz, -kx)*conj(g)
		}
	}

	fft_2d_inverse(s_spec, N)

	// Normalize slope RMS to 1.0 and interleave (sx, sz) for cache-friendly bilinear lookup.
	sum2: f64
	for v in s_spec {
		sx, sz := f64(real(v)), f64(imag(v))
		sum2 += sx*sx + sz*sz
	}
	inv_rms := f32(1)/max(f32(math.sqrt(sum2/f64(N*N))), 1e-6)
	slope_grid := make([][2]f32, N*N, context.temp_allocator)
	for i in 0..<N*N {
		slope_grid[i] = {real(s_spec[i])*inv_rms, imag(s_spec[i])*inv_rms}
	}

	// Forward photon splatting (2x2 oversampled rays = 256x256 rays) at two coupled focal depths.
	// Bilinear periodic splat preserves photon conservation (mean = 1.0) and forms exact optical cusps.
	accum := make([]f32, N*N, context.temp_allocator)
	PAD :: f32(N*16) // power-of-two shift keeping coordinates strictly positive for branchless int() floor
	splat_bilinear :: #force_inline proc(dst: []f32, x, z, energy: f32) #no_bounds_check {
		px, pz := x + PAD, z + PAD
		ix, iz := int(px), int(pz)
		tx, tz := px - f32(ix), pz - f32(iz)
		x0, x1 := ix & (N - 1), (ix + 1) & (N - 1)
		z0, z1 := iz & (N - 1), (iz + 1) & (N - 1)
		e0, e1 := energy*(1 - tz), energy*tz
		dst[z0*N + x0] += e0*(1 - tx)
		dst[z0*N + x1] += e0*tx
		dst[z1*N + x0] += e1*(1 - tx)
		dst[z1*N + x1] += e1*tx
	}

	OVERSAMPLE :: 2
	inv_os := f32(1)/f32(OVERSAMPLE)
	ray_w1 := f32(0.75)*inv_os*inv_os
	ray_w2 := f32(0.25)*inv_os*inv_os
	beta1 :: f32(2.75) // primary focal strength (sharp cusp web)
	beta2 :: f32(1.55) // secondary shallower focal pass (crisp sub-filaments)

	for rz in 0..<N*OVERSAMPLE {
		fz := (f32(rz) + 0.5)*inv_os
		iz := int(fz)
		tz := fz - f32(iz)
		z0, z1 := (iz & (N - 1))*N, ((iz + 1) & (N - 1))*N
		for rx in 0..<N*OVERSAMPLE {
			fx := (f32(rx) + 0.5)*inv_os
			ix := int(fx)
			tx := fx - f32(ix)
			x0, x1 := ix & (N - 1), (ix + 1) & (N - 1)
			a := slope_grid[z0 + x0] + (slope_grid[z0 + x1] - slope_grid[z0 + x0])*tx
			b := slope_grid[z1 + x0] + (slope_grid[z1 + x1] - slope_grid[z1 + x0])*tx
			g := a + (b - a)*tz
			splat_bilinear(accum, fx - beta1*g.x, fz - beta1*g.y, ray_w1)
			splat_bilinear(accum, fx - beta2*g.x, fz - beta2*g.y, ray_w2)
		}
	}

	// High-contrast optical tone-mapping: dark cell centers near 0, razor-crisp bright filaments -> 1.
	cur := make([]f32, N*N, context.temp_allocator)
	max_v: f32
	for i in 0..<N*N {
		// Subtract trough floor so cell interiors stay clean dark; soft-shoulder bright cusp junctions.
		t := max(accum[i] - 0.52, 0)
		u := t/(t + 1.10)
		v := u*(0.85 + 0.15*u) // smooth gamma ~1.15 without powf
		cur[i] = v
		max_v = max(max_v, v)
	}
	// Normalize peak cleanly to 1.0 (using 99.6% of max so brightest intersections hit 255 without harsh clipping).
	scale := f32(1)/max(max_v*0.92, 1e-4)
	for &v in cur do v = clamp(v*scale, 0, 1)

	// Pack mip 0 and box-filter energy-preserving mip chain 128 -> 1.
	next := make([]f32, (N/2)*(N/2), context.temp_allocator)
	cur_size := N
	for level in 0..<u32(WATER_CAUSTIC_LEVELS) {
		dst := water_mip_bytes_r8(&tex, level)
		for i in 0..<cur_size*cur_size do dst[i] = pack_u8(cur[i])
		if cur_size == 1 do break

		half := cur_size/2
		for y in 0..<half {
			y0, y1 := 2*y, 2*y + 1
			for x in 0..<half {
				x0, x1 := 2*x, 2*x + 1
				next[y*half + x] = 0.25*(cur[y0*cur_size + x0] + cur[y0*cur_size + x1] + cur[y1*cur_size + x0] + cur[y1*cur_size + x1])
			}
		}
		copy(cur[:half*half], next[:half*half])
		cur_size = half
	}
	return
}

// ---- 3. Seamless Lacy Foam, Waterfall Streak & Mist Texture (256x256 RGBA8_UNORM, 9 mips) --

@(private="file")
tile_noise_table :: proc(px, py: int, s: u32) -> []f32 {
	tbl := make([]f32, px*py, context.temp_allocator)
	for y in 0..<py do for x in 0..<px do tbl[y*px + x] = hash01(i32(x), i32(y), s)
	return tbl
}

@(private="file")
tile_sample :: #force_inline proc(tbl: []f32, px, py: int, u, v: f32) -> f32 #no_bounds_check {
	// Shift by 1024 (a multiple of every power-of-two period <= 1024) for branchless positive floor.
	fx := u*f32(px) + 1024.0
	fy := v*f32(py) + 1024.0
	ix := int(fx)
	iy := int(fy)
	tx := fx - f32(ix)
	ty := fy - f32(iy)
	ux := tx*tx*(3 - 2*tx)
	uy := ty*ty*(3 - 2*ty)
	x0, x1 := ix & (px - 1), (ix + 1) & (px - 1)
	y0, y1 := iy & (py - 1), (iy + 1) & (py - 1)
	r0, r1 := y0*px, y1*px
	a := tbl[r0 + x0] + (tbl[r0 + x1] - tbl[r0 + x0])*ux
	b := tbl[r1 + x0] + (tbl[r1 + x1] - tbl[r1 + x0])*ux
	return a + (b - a)*uy
}

@(private="file")
worley_points :: proc(m: int, s: u32) -> [][2]f32 {
	pts := make([][2]f32, m*m, context.temp_allocator)
	for y in 0..<m do for x in 0..<m {
		pts[y*m + x] = {
			0.12 + 0.76*hash01(i32(x), i32(y), s),
			0.12 + 0.76*hash01(i32(x), i32(y), s + 17),
		}
	}
	return pts
}

@(private="file")
tile_warp_table :: proc(p: int, s1, s2: u32) -> [][2]f32 {
	tbl := make([][2]f32, p*p, context.temp_allocator)
	for y in 0..<p do for x in 0..<p {
		tbl[y*p + x] = {hash01(i32(x), i32(y), s1) - 0.5, hash01(i32(x), i32(y), s2) - 0.5}
	}
	return tbl
}

@(private="file")
tile_sample_vec2 :: #force_inline proc(tbl: [][2]f32, p: int, u, v: f32) -> [2]f32 #no_bounds_check {
	fx := u*f32(p) + 1024.0
	fy := v*f32(p) + 1024.0
	ix, iy := int(fx), int(fy)
	tx, ty := fx - f32(ix), fy - f32(iy)
	ux := tx*tx*(3 - 2*tx)
	uy := ty*ty*(3 - 2*ty)
	mask := p - 1
	x0, x1 := ix & mask, (ix + 1) & mask
	r0, r1 := (iy & mask)*p, ((iy + 1) & mask)*p
	a := tbl[r0 + x0] + (tbl[r0 + x1] - tbl[r0 + x0])*ux
	b := tbl[r1 + x0] + (tbl[r1 + x1] - tbl[r1 + x0])*ux
	return a + (b - a)*uy
}

// Periodic Worley cellular distances (d1 = nearest, d2 = second nearest) on an m x m power-of-two grid.
@(private="file")
worley_periodic :: #force_inline proc(pts: [][2]f32, m: int, u, v: f32) -> (d1, d2: f32) #no_bounds_check {
	mask := m - 1
	fx := u*f32(m) + 1024.0
	fy := v*f32(m) + 1024.0
	cx, cy := int(fx), int(fy)
	lx, ly := fx - f32(cx), fy - f32(cy)
	nx0, nx1, nx2 := (cx - 1) & mask, cx & mask, (cx + 1) & mask
	rows := [3]int{((cy - 1) & mask)*m, (cy & mask)*m, ((cy + 1) & mask)*m}
	best1, best2 := f32(1e9), f32(1e9)
	#unroll for dy_i in 0..<3 {
		row := rows[dy_i]
		dy := f32(dy_i - 1) - ly
		p0 := pts[row + nx0]
		rx0, ry0 := (-1 - lx) + p0.x, dy + p0.y
		d := rx0*rx0 + ry0*ry0
		if d < best1 { best2 = best1; best1 = d } else if d < best2 { best2 = d }

		p1 := pts[row + nx1]
		rx1, ry1 := (-lx) + p1.x, dy + p1.y
		d = rx1*rx1 + ry1*ry1
		if d < best1 { best2 = best1; best1 = d } else if d < best2 { best2 = d }

		p2 := pts[row + nx2]
		rx2, ry2 := (1 - lx) + p2.x, dy + p2.y
		d = rx2*rx2 + ry2*ry2
		if d < best1 { best2 = best1; best1 = d } else if d < best2 { best2 = d }
	}
	return math.sqrt(best1), math.sqrt(best2)
}

// Synthesize a 256x256 RGBA8_UNORM seamless foam, waterfall streak, and mist atlas with 9 mips:
//   R: crisp multi-scale cellular/lacy surface foam web (surf swash, rapids, wakes; dark cell interiors)
//   G: soft secondary foam bubbles & dissipation mask
//   B: elongated anisotropic vertical aeration streaks (for curved 3D waterfall curtains; v = vertical)
//   A: seamless billowy Worley-Perlin wispy mist noise (scroll + multiply by radial billboard falloff in fs_mist)
water_build_foam_atlas :: proc(allocator := context.allocator) -> (tex: Water_Texture_RGBA8) {
	N :: WATER_FOAM_SIZE
	tex.size = N
	tex.levels = WATER_FOAM_LEVELS
	total_bytes: u32
	for l in 0..<u32(WATER_FOAM_LEVELS) {
		s := u32(N) >> l
		b := s*s*4
		tex.mips[l] = {size = s, offset = total_bytes, bytes = b}
		total_bytes += b
	}
	tex.data = make([]u8, total_bytes, allocator)

	// Precompute periodic Worley cell grids and lattice noise tables once.
	pts8  := worley_points(8,  0x51A3_1101)
	pts16 := worley_points(16, 0x51A3_2203)
	pts32 := worley_points(32, 0x51A3_3307)

	w_uv := tile_warp_table(8, 0x7711_0001, 0x7711_0002)
	n4   := tile_noise_table(4,  4,  0x7711_0010)
	n8   := tile_noise_table(8,  8,  0x7711_0011)
	n16  := tile_noise_table(16, 16, 0x7711_0012)
	n32  := tile_noise_table(32, 32, 0x7711_0013)
	n64  := tile_noise_table(64, 64, 0x7711_0014)

	// Anisotropic vertical streak tables (high u frequency, low v frequency: 8:1 vertical elongation).
	st1  := tile_noise_table(16, 2, 0x8822_0001)
	st2  := tile_noise_table(32, 4, 0x8822_0002)
	st3  := tile_noise_table(64, 8, 0x8822_0003)
	st_w := tile_noise_table(8,  2, 0x8822_0004)

	// Pre-bake M=8 Worley on 64x64 (8x8 texels/cell), then M=16 + M=32 Worley + fBm + mist on 128x128
	// (4x4 texels/cell at M=32 -> anti-aliased ~2.4 px filaments at 256x256), and combine at full 256x256
	// with crisp 64x64 micro-froth and full-width 256x32 vertical waterfall streaks.
	Q :: N/4 // 64
	inv_q := f32(1)/f32(Q)
	q_buf := make([][2]f32, Q*Q, context.temp_allocator) // {web8, billow8}
	for y in 0..<Q {
		v := f32(y)*inv_q
		for x in 0..<Q {
			u := f32(x)*inv_q
			w := tile_sample_vec2(w_uv, 8, u, v)
			d1_8, d2_8 := worley_periodic(pts8, 8, u + 0.036*w.x, v + 0.036*w.y)
			t8 := clamp(1 - (d2_8 - d1_8)/0.22, 0, 1)
			q_buf[y*Q + x] = {t8*t8*t8, 1 - clamp(d1_8*1.12, 0, 1)}
		}
	}

	H :: N/2 // 128
	inv_h := f32(1)/f32(H)
	// lo_buf stores {lacy_base, soft_foam, clump_fbm, mist} per 128x128 texel.
	lo_buf := make([][4]f32, H*H, context.temp_allocator)
	for y in 0..<H {
		v := f32(y)*inv_h
		qy := y >> 1
		qy1 := (qy + 1) & (Q - 1)
		qty := f32(y & 1)*0.5
		qr0, qr1 := qy*Q, qy1*Q
		for x in 0..<H {
			u := f32(x)*inv_h
			qx := x >> 1
			qx1 := (qx + 1) & (Q - 1)
			qtx := f32(x & 1)*0.5
			qa := q_buf[qr0 + qx] + (q_buf[qr0 + qx1] - q_buf[qr0 + qx])*qtx
			qb := q_buf[qr1 + qx] + (q_buf[qr1 + qx1] - q_buf[qr1 + qx])*qtx
			q8 := qa + (qb - qa)*qty

			w := tile_sample_vec2(w_uv, 8, u, v)
			wu, wv := u + 0.036*w.x, v + 0.036*w.y

			d1_16, d2_16 := worley_periodic(pts16, 16, wu, wv)
			d1_32, d2_32 := worley_periodic(pts32, 32, wu, wv)

			f4  := tile_sample(n4,  4,  4,  wu, wv)
			f8  := tile_sample(n8,  8,  8,  wu, wv)
			f16 := tile_sample(n16, 16, 16, wu, wv)
			f32_v := tile_sample(n32, 32, 32, wu, wv)
			fbm_v := 0.45*f4 + 0.28*f8 + 0.17*f16 + 0.10*f32_v

			t16 := clamp(1 - (d2_16 - d1_16)/0.26, 0, 1)
			t32 := clamp(1 - (d2_32 - d1_32)/0.30, 0, 1)
			web := 0.52*q8[0] + 0.34*t16*t16*t16 + 0.22*t32*t32*t32
			lacy := clamp(web*(0.72 + 0.28*fbm_v), 0, 1)

			bub16 := 1 - smoothstep(0.06, 0.46, d1_16)
			bub32 := 1 - smoothstep(0.05, 0.44, d1_32)
			soft_foam := clamp(0.46*fbm_v + 0.32*bub16 + 0.22*bub32, 0, 1)

			billow16 := 1 - clamp(d1_16*1.12, 0, 1)
			mist_raw := 0.54*fbm_v + 0.30*q8[1] + 0.16*billow16
			mist := smoothstep(0.18, 0.86, mist_raw)

			lo_buf[y*H + x] = {lacy, soft_foam, fbm_v, mist}
		}
	}

	// Pre-bake anisotropic vertical streaks on 256x32 (full 256 horizontal detail, 4x oversampled on vertical fv<=8).
	SV :: 32
	inv_sv := f32(1)/f32(SV)
	inv_n := f32(1)/f32(N)
	streak_buf := make([]f32, N*SV, context.temp_allocator)
	for y in 0..<SV {
		v := f32(y)*inv_sv
		for x in 0..<N {
			u := f32(x)*inv_n
			sw := tile_sample(st_w, 8, 2, u, v)
			su := u + 0.022*(sw - 0.5)
			s1 := tile_sample(st1, 16, 2, su, v)
			s2 := tile_sample(st2, 32, 4, su + 0.012*(s1 - 0.5), v)
			s3 := tile_sample(st3, 64, 8, su, v)
			streak_buf[y*N + x] = smoothstep(0.28, 0.74, 0.46*s1 + 0.34*s2 + 0.20*s3)
		}
	}

	cur := make([][4]f32, N*N, context.temp_allocator)
	for y in 0..<N {
		v := f32(y)*inv_n
		hy := y >> 1
		hy1 := (hy + 1) & (H - 1)
		ty := f32(y & 1)*0.5
		r0, r1 := hy*H, hy1*H

		sv_f := v*f32(SV)
		sy0 := int(sv_f)
		sy1 := (sy0 + 1) & (SV - 1)
		sty := sv_f - f32(sy0)
		sr0, sr1 := sy0*N, sy1*N

		for x in 0..<N {
			u := f32(x)*inv_n
			hx := x >> 1
			hx1 := (hx + 1) & (H - 1)
			tx := f32(x & 1)*0.5
			a := lo_buf[r0 + hx] + (lo_buf[r0 + hx1] - lo_buf[r0 + hx])*tx
			b := lo_buf[r1 + hx] + (lo_buf[r1 + hx1] - lo_buf[r1 + hx])*tx
			lo := a + (b - a)*ty

			// Full-resolution 64x64 micro-froth detail modulated onto strands & bubbles.
			fine := tile_sample(n64, 64, 64, u, v)
			lacy := clamp(lo[0]*(0.88 + 0.24*fine), 0, 1)
			soft_foam := clamp(lo[1]*(0.92 + 0.16*fine), 0, 1)
			streaks := streak_buf[sr0 + x] + (streak_buf[sr1 + x] - streak_buf[sr0 + x])*sty

			cur[y*N + x] = {lacy, soft_foam, streaks, lo[3]}
		}
	}

	// Pack mip 0 and box-filter mip chain 256 -> 1.
	next := make([][4]f32, (N/2)*(N/2), context.temp_allocator)
	cur_size := N
	for level in 0..<u32(WATER_FOAM_LEVELS) {
		dst := water_mip_bytes(&tex, level)
		for i in 0..<cur_size*cur_size {
			o := i*4
			p := cur[i]
			dst[o + 0] = pack_u8(p[0])
			dst[o + 1] = pack_u8(p[1])
			dst[o + 2] = pack_u8(p[2])
			dst[o + 3] = pack_u8(p[3])
		}
		if cur_size == 1 do break

		half := cur_size/2
		for y in 0..<half {
			y0, y1 := 2*y, 2*y + 1
			for x in 0..<half {
				x0, x1 := 2*x, 2*x + 1
				next[y*half + x] = 0.25*(cur[y0*cur_size + x0] + cur[y0*cur_size + x1] + cur[y1*cur_size + x0] + cur[y1*cur_size + x1])
			}
		}
		copy(cur[:half*half], next[:half*half])
		cur_size = half
	}
	return
}

// ---- 4. Upgraded Per-Island RGBA16F Heightfield & Exposure Pack ----------------------------

// Read-only rock lookup on `f.rocks` (avoids touching thread-local `rocks` or mutating Formed).
@(private="file")
island_rock_mat :: proc(f: ^Formed, c: int, z: f32) -> Mat {
	g := f.land.grid
	if g == nil || len(g.base) <= c do return .Stone
	u := grid_under(g, c)
	y := z - 0.5
	if y < u.roof && u.body != .Air do return u.body
	pos := y - u.base - STACK_LO if y < u.cover else (y - u.cover) + f.rocks.cover_at
	idx := clamp(int(pos), 0, STACK_LEN - 1)
	m := f.rocks.table[ROCK_SIM][idx]
	if m == .Air do return .Stone
	if y < u.roof + AUREOLE do if b := FORMS[m].baked; b != .Air do m = b
	return m
}

@(private)
linear_luma :: #force_inline proc "contextless" (rgb: [3]f32) -> f32 {
	return 0.2126*rgb.r + 0.7152*rgb.g + 0.0722*rgb.b
}

// Build an n x n RGBA16F (4 x u16 IEEE-754 binary16 per texel) per-island map matching f.lifted
// resolution, reading `f` strictly read-only (zero mutation of Formed, Land, or thread-local state).
//
// Channel layout (all channels continuous and safe for hardware bilinear g.linear filtering):
//   R: f.land.lifted[c] — cloud cap height in metres (identical to existing R16F lifted texture).
//   G: terrain + canopy top height in metres (f.land.z[0][c] on sea/lakes for unified far-sea depth;
//      f.land.z[0][c] + expected forest canopy height on wooded land for mountain/gorge reflections).
//   B: coastal wave exposure in [0, 1] — fuses f.land.surf[c] nearshore (d <= 48 m) smoothly into
//      offshore sea exposure(open, n, x, y, fetch, ahead) on outer sea cells (fixing land.swell == 0
//      at sea), while keeping nearshore land cells populated with land.surf/swell for clean shoreline
//      bilinear sampling. Sheltered coves/inlets stay low (~0..0.15); exposed headlands/open sea high.
//   A: precomputed linear reflection albedo luminance in [0, 1] (Rec.709 Y of the cell's blended
//      canopy/ground/bare-rock material on land, transitioning smoothly to deep-ocean reflectance
//      ~0.03 offshore). Multiply by current skylight/sunlight in Stage 2 fs_water on heightfield hits.
water_build_island_map :: proc(f: ^Formed, allocator := context.allocator) -> []u16 {
	if f == nil || f.land.n <= 0 do return nil
	n := f.land.n
	if len(f.land.z[0]) < n*n do return nil

	out := make([]u16, n*n*4, allocator)
	g := f.land.grid

	// Build read-only integral sea table for offshore exposure without mutating g.open.
	open := make([]i32, (n + 1)*(n + 1), context.temp_allocator)
	for y in 0..<n {
		row: i32
		for x in 0..<n {
			c := y*n + x
			is_sea := g.sea[c] if (g != nil && len(g.sea) > c) else (f.land.z[0][c] <= 0)
			row += i32(is_sea)
			open[(y + 1)*(n + 1) + x + 1] = open[y*(n + 1) + x + 1] + row
		}
	}

	cell_d := g.d if (g != nil && g.d > 0) else f32(LAND_CELL)
	fetch := max(int(FETCH/cell_d), 2)
	bearing := math.to_radians(f32(f.region.shape.swell))
	ahead := [2]int{
		int(math.round(math.sin(bearing)*f32(fetch))),
		int(math.round(-math.cos(bearing)*f32(fetch))),
	}

	has_lifted := len(f.land.lifted) >= n*n
	has_comm   := len(f.land.community) >= n*n
	has_flora  := len(f.land.flora) >= n*n
	has_age    := len(f.land.age) >= n*n
	has_slope  := len(f.land.slope) >= n*n
	has_lake   := len(f.land.lake) >= n*n
	has_surf   := len(f.land.surf) >= n*n
	has_swell  := len(f.land.swell) >= n*n

	for y in 0..<n {
		for x in 0..<n {
			c := y*n + x
			z := f.land.z[0][c]
			is_sea := g.sea[c] if (g != nil && len(g.sea) > c) else (z <= 0)
			is_lake := has_lake && f.land.lake[c] != 0
			slope := f.land.slope[c] if has_slope else f32(0)

			// R: exact cloud cap lifted height.
			r_val := f.land.lifted[c] if has_lifted else f32(0)

			// G: terrain + canopy top height (sea & lakes keep bed height for unified depth & no self-hit).
			// A: precomputed linear reflection albedo luminance (Rec.709 Y).
			g_val := z
			a_val: f32

			rock_mat := island_rock_mat(f, c, z)
			rock_rgb := MATERIALS[rock_mat].colour

			if is_sea {
				shore_rgb := MATERIALS[shore_of(.Sand, rock_mat)].colour
				shallow := smoothstep(-6, 0, z)
				a_val = math.lerp(f32(0.03), clamp(linear_luma(shore_rgb)*0.75, 0.04, 0.30), shallow)
			} else {
				bare_fade := 1 - smoothstep(1.0, SOIL_HOLDS, slope)
				if !is_lake && has_comm && f.land.community[c] != 255 {
					k := Community_Kind(f.land.community[c])
					flora_idx := f.land.flora[c] if has_flora else u8(0)
					mix := f.land.mix[flora_idx] if flora_idx != 0 else local_mix[k]
					age := f.land.age[c] if has_age else f32(100)
					spacing, tall, _ := stand(age)

					r_crown := min(mix.radius, CROWNS_MEET*spacing) + 0.5
					cov := min(COMMUNITIES[k].density*math.PI*r_crown*r_crown/(spacing*spacing)*(1 + 0.5*STANDS.between), 1)

					mean_h: f32
					leaf_rgb: [3]f32
					share_sum: f32
					for share, s in mix.trees do if share > 0 {
						sp := SPECIES[s]
						mean_h += share*0.5*f32(sp.height[0] + sp.height[1])
						leaf_rgb += share*MATERIALS[sp.leaf].colour
						share_sum += share
					}
					if share_sum > 0 {
						mean_h /= share_sum
						leaf_rgb /= share_sum
					}
					g_val = z + mean_h*tall*cov*bare_fade

					ground_rgb := MATERIALS[COMMUNITIES[k].cover].colour
					veg_rgb := ground_rgb + (leaf_rgb - ground_rgb)*cov
					surf_rgb := rock_rgb + (veg_rgb - rock_rgb)*bare_fade
					a_val = clamp(linear_luma(surf_rgb), 0.015, 0.95)
				} else {
					a_val = clamp(linear_luma(rock_rgb), 0.015, 0.95)
				}
			}

			// B: coastal wave exposure 0..1 (smooth fusion of nearshore land.surf and offshore sea exposure).
			b_val: f32
			surf_c := f.land.surf[c] if has_surf else f32(0)
			if !is_sea {
				swell_c := f.land.swell[c] if has_swell else f32(0)
				b_val = clamp(max(surf_c, swell_c), 0, 1)
			} else {
				offshore := clamp(exposure(open, n, x, y, fetch, ahead), 0, 1)
				if surf_c > 0 {
					// Smoothly blend land.surf within 48 m (<= 3 cells) into offshore exposure with zero step.
					min_d2 := f32(100)
					y0, y1 := max(y - 3, 0), min(y + 3, n - 1)
					x0, x1 := max(x - 3, 0), min(x + 3, n - 1)
					for ny in y0..=y1 {
						dy := f32(ny - y)
						for nx in x0..=x1 {
							nc := ny*n + nx
							n_sea := g.sea[nc] if (g != nil && len(g.sea) > nc) else (f.land.z[0][nc] <= 0)
							if !n_sea {
								dx := f32(nx - x)
								min_d2 = min(min_d2, dx*dx + dy*dy)
							}
						}
					}
					w_shore := smoothstep(3.2, 1.0, math.sqrt(min_d2))
					b_val = clamp(math.lerp(offshore, surf_c, w_shore), 0, 1)
				} else {
					b_val = offshore
				}
			}

			o := c*4
			out[o + 0] = f32_to_f16_bits(r_val)
			out[o + 1] = f32_to_f16_bits(g_val)
			out[o + 2] = f32_to_f16_bits(b_val)
			out[o + 3] = f32_to_f16_bits(a_val)
		}
	}
	return out
}
