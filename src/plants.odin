package main

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:mem"

// The ground plants: what stands on the ground between the trees, drawn as two pictures crossed
// in an X on top of a column, as other block games draw grass and ferns. They exist only near the
// player, in the nearest ring of chunks, and fade out by distance; beyond them the ground's own tile
// carries their colour. They take no part in collision, cast no shadow, and are lit as the ground
// they stand on is lit. Each is a row hosted on the fields: what it grows on, in which plant
// communities, how many columns in a hundred it takes where its host holds, and how it clumps. The
// rows are tried in order and the first whose draw comes up at a column stands there. Its pictures
// are a row of assets/plants.png, built by tools/blocks.py. The flora is from
// docs/interesting-world/notes/real-vegetation.md, "The ground layer".
MARSH_FLAT :: 0.02   // rise over run of ground flat enough that the water in it stands at its stream's level (a guess)
Plant_Kind :: enum u8 { Reed, Sedge, Susuki, Bamboo, Bracken, Fern, Shrub, Ardisia, Forest_Grass, Grass, Knotweed, Dead_Stems, Dune_Sedge, Vitex, Flower }
Ground_Plant :: struct {
	name, why: string,
	tall:      bool,      // two pictures high
	size:      [2]f32,    // metres a picture stands, the smallest and the largest
	share:     f32,       // of the columns where its host holds, the share it takes on average
	clump:     f32,       // metres across its clumps, with thin ground and bare patches between them
	wet:       f32,       // metres of water it can stand in
	on:        bit_set[Trait],   // the grounds it grows on (TRAITS, gen.odin)
	within:    bit_set[Community_Kind],   // empty for any, or where no community grows, as a lake's bed
	host:      []Window,
}
SOIL_COVERS :: bit_set[Trait]{.Grass, .Litter, .Susuki, .Dune}
FORESTS :: bit_set[Community_Kind]{.Valley, .Slope, .Ridge, .Young, .Boreal}
RUBBLE :: bit_set[Trait]{.Rubble}

GROUND_PLANTS := [Plant_Kind]Ground_Plant{
	.Reed = {"reeds", "common reed stands in a band in the shallows and on the wet margin of still or slow water, as wide as the shore is gentle", true, {1.3, 1.6}, 0.9, 5, 0.9, SOIL_COVERS + {.Silt}, {},
		{{.Over_Water, -0.8, 0.4, 0.3}}},
	.Sedge = {"sedges", "sedges and wild rice fill the wet ground above the reeds", false, {0.9, 1.1}, 0.6, 4, 0.1, SOIL_COVERS, {},
		{{.Over_Water, 0.3, 1.4, 0.4}}},
	.Susuki = {"susuki", "tall susuki grass stands where wind, salt or a slide keep the wood open", true, {0.65, 0.8}, 0.5, 9, 0, SOIL_COVERS, {.Windy, .Fresh, .Alder, .Steppe, .Savanna, .Delta_Marsh},
		{{.Canopy, -ANY, 0.5, 0.25}}},
	.Bamboo = {"dwarf bamboo", "dwarf bamboo spreads in dense patches through windy grass and cool woods", false, {1, 1.3}, 0.45, 18, 0, SOIL_COVERS, {.Windy} + FORESTS, {}},
	.Bracken = {"bracken", "bracken takes the light of open grass and of gaps in the wood", true, {0.6, 0.8}, 0.3, 12, 0, SOIL_COVERS, FORESTS + {.Windy, .Alder},
		{{.Canopy, -ANY, 0.35, 0.2}}},
	.Fern = {"ferns", "ferns thicken on wet ground in half shade and thin where the canopy closes", false, {0.8, 1}, 0.55, 7, 0, {.Litter, .Grass}, FORESTS + {.Alder, .Swamp},
		{{.Canopy, 0.2, 0.75, 0.35}}},
	.Shrub = {"evergreen shrubs", "aoki and other shrubs that keep their leaves grow up in the forest's shade", false, {0.9, 1.2}, 0.08, 10, 0, {.Litter, .Grass}, FORESTS,
		{{.Warmth, 85, ANY, 6}, {.Canopy, 0.4, ANY, 0.3}}},
	.Ardisia = {"manryō", "manryō, a knee-high shrub that holds red berries through the winter, in deep shade", false, {0.7, 0.9}, 0.05, 6, 0, {.Litter, .Grass}, FORESTS,
		{{.Warmth, 85, ANY, 6}, {.Canopy, 0.6, ANY, 0.3}}},
	.Forest_Grass = {"forest grass", "mondo grass, sedges and grasses on the moist floor of valley woods", false, {0.6, 0.8}, 0.3, 6, 0, {.Grass}, {.Valley}, {}},
	.Grass = {"grass", "short grasses and chigaya between the susuki", false, {0.7, 0.9}, 0.35, 5, 0, SOIL_COVERS, {.Windy, .Fresh, .Alder, .Savanna}, {}},
	.Knotweed = {"itadori", "itadori, a knotweed, is first onto the rubble and raw ground a slide laid bare, with the susuki", false, {0.9, 1.2}, 0.25, 8, 0, SOIL_COVERS + RUBBLE, {},
		{{.Disturbed, -ANY, 150, 150}}},
	.Dead_Stems = {"dead stems", "last year's stems of itadori stand dead among the new shoots", false, {0.8, 1}, 0.08, 6, 0, SOIL_COVERS + RUBBLE, {}, {{.Disturbed, -ANY, 60, 60}}},
	.Dune_Sedge = {"kōbōmugi", "kōbōmugi, a sedge whose runners bind the sand, grows nearest the sea, above the line the waves reach", false, {0.6, 0.8}, 0.4, 6, 0, {.Sand, .Dune}, {},
		{{.Beach, -ANY, -0.3, 0.3}, {.Inland, -ANY, 60, 30}}},
	.Vitex = {"hamagō", "hamagō, a low shrub that creeps over the dunes behind the sedge", false, {0.8, 1}, 0.15, 8, 0, {.Dune}, {.Coast, .Sage}, {{.Inland, 20, ANY, 20}}},
	.Flower = {"nigana", "nigana and other yellow daisies flower in open grass in spring", false, {0.8, 1}, 0.03, 4, 0, {.Susuki, .Dune, .Grass}, {.Windy, .Coast, .Fresh, .Steppe, .Savanna}, {}},
}

// Within the wood, as distinct from the same plants in open grass.
// Bamboo keeps its windy sites. Ferns thin out on the dry side of a ridge.
WOOD_FLOOR := #partial [Plant_Kind][]Window{
	.Bamboo = {{.Warmth, -ANY, 85, 6}, {.Canopy, -ANY, 0.75, 0.25}},
	.Fern = {{.Dryness, -ANY, 0.25, 0.55}},
}

// A saturated soil can carry wetland herbs even where no open water is
// near. The bog has little mineral supply. Reeds keep to openings in
// alder woods and to the fresher parts of a tidal flat.
WET_FLOOR := #partial [Community_Kind][Plant_Kind][]Window{
	.Marsh = #partial [Plant_Kind][]Window{.Reed = {{.Saturation, 0.7, ANY, 0.16}}, .Sedge = {{.Saturation, 0.46, ANY, 0.12}}},
	.Delta_Marsh = #partial [Plant_Kind][]Window{.Reed = {{.Saturation, 0.45, ANY, 0.16}}, .Sedge = {{.Saturation, 0.35, ANY, 0.14}}},
	.Swamp = #partial [Plant_Kind][]Window{.Reed = {{.Saturation, 0.65, ANY, 0.18}, {.Canopy, -ANY, 0.25, 0.25}}, .Sedge = {{.Saturation, 0.46, ANY, 0.18}, {.Canopy, -ANY, 0.5, 0.28}}},
	.Fen   = #partial [Plant_Kind][]Window{.Reed = {{.Saturation, 0.93, ANY, 0.15}}, .Sedge = {{.Seep, 0.22, ANY, 0.08}}},
	.Bog   = #partial [Plant_Kind][]Window{.Reed = {{.Seep, 0.22, ANY, 0.08}}, .Sedge = {{.Peat_Depth, 0.6, ANY, 0.35}}},
	.Tidal = #partial [Plant_Kind][]Window{.Reed = {{.Salinity, -ANY, 0.24, 0.38}}, .Sedge = {{.Salinity, -ANY, 0.58, 0.32}}},
}

WET_FLOOR_COMS :: bit_set[Community_Kind]{.Marsh, .Swamp, .Fen, .Bog, .Tidal}

PLANT_FOR_MAT:      [Mat]u16
PLANT_FOR_COM:      [Community_Kind]u16
PLANT_NO_COM:       u16
PLANT_CANOPY_SCORE: [Plant_Kind][11]f32
MOSS_CANOPY_SCORE:  [11]f32

@(init)
plant_masks_init :: proc "contextless" () {
	for row, i in GROUND_PLANTS {
		bit := u16(1) << uint(i)
		for m in Mat do if is(m, row.on) do PLANT_FOR_MAT[m] |= bit
		if card(row.within) == 0 {
			PLANT_NO_COM |= bit
			for k in Community_Kind do PLANT_FOR_COM[k] |= bit
		} else {
			for k in Community_Kind do if k in row.within do PLANT_FOR_COM[k] |= bit
		}
		for r in 1..=10 {
			canopy := f32(r - 1)/9
			#partial switch i {
			case .Fern, .Bracken, .Susuki:
				PLANT_CANOPY_SCORE[i][r] = score(row.host[0], canopy)
			case .Shrub, .Ardisia:
				PLANT_CANOPY_SCORE[i][r] = score(row.host[1], canopy)
			case .Bamboo:
				PLANT_CANOPY_SCORE[i][r] = score(WOOD_FLOOR[.Bamboo][1], canopy)
			}
		}
	}
	for r in 1..=10 {
		MOSS_CANOPY_SCORE[r] = score({.Canopy, 0.55, ANY, 0.4}, f32(r - 1)/9)
	}
}

// 64-slot (8x8) direct-mapped noise cache for fine-wavelength ground plant clumps (4-18 m)
// so octave 1 (2-9 m) never thrashes across a 32 m chunk row.
Plant_Noise_Cache :: struct {
	slots: [64]Noise_Slot,
}

plant_nc_init :: #force_inline proc "contextless" (nc: ^Plant_Noise_Cache) {
	for &s in nc.slots do s.ix = min(i32)
}

// Per-plant row-cached 2-octave fbm cache: 16-slot 1D cache for octave 0 (constant-z rows),
// plus optional 64-slot 2D cache for octave 1 (skipped completely when clump <= 4).
Plant_Fbm_Cache :: struct {
	has_z:    bool,
	has_oct1: bool,
	last_z:   f64,
	iy0:      i32,
	uy0:      f32,
	w0, w1:   f32,
	nc0:      Row_Noise_Cache,
	nc1:      Plant_Noise_Cache,
}

plant_fbm_cache_new :: proc(wl: f64) -> ^Plant_Fbm_Cache {
	raw, _ := mem.alloc_bytes_non_zeroed(size_of(Plant_Fbm_Cache), align_of(Plant_Fbm_Cache), context.temp_allocator)
	p := (^Plant_Fbm_Cache)(raw_data(raw))
	p.has_z = false
	p.w0 = band(wl, 1) if wl > 2 else 0
	p.w1 = band(wl*0.5, 1) if p.w0 > 0 else 0
	p.has_oct1 = p.w1 > 0
	row_nc_init(&p.nc0)
	if p.has_oct1 do plant_nc_init(&p.nc1)
	return p
}

plant_noise1 :: #force_inline proc "contextless" (nc: ^Plant_Noise_Cache, x, y: f64, seed: u32) -> f32 {
	ix, fx := fast_floor_i32(x)
	iy, fy := fast_floor_i32(y)
	tx, ty := f32(x - fx), f32(y - fy)
	ux := tx*tx*tx*(tx*(tx*6 - 15) + 10)
	uy := ty*ty*ty*(ty*(ty*6 - 15) + 10)
	idx := (u32(ix) & 7) | ((u32(iy) & 7) << 3)
	s := &nc.slots[idx]
	if s.ix != ix || s.iy != iy {
		a, b := hash01(ix, iy, seed), hash01(ix + 1, iy, seed)
		c, d := hash01(ix, iy + 1, seed), hash01(ix + 1, iy + 1, seed)
		s^ = {ix, iy, a, b - a, c - a, a - b - c + d}
	}
	return s.a + s.k1*ux + s.k2*uy + s.k4*ux*uy
}

plant_fbm2_row :: #force_inline proc "contextless" (pc: ^Plant_Fbm_Cache, x, z, z06, z08, wavelength: f64, seed: u32) -> f32 {
	if pc.w0 <= 0 do return 0
	if !pc.has_z || pc.last_z != z {
		pc.has_z, pc.last_z = true, z
		pc.iy0, pc.uy0 = noise_row_y(z, wavelength)
	}
	qx := x/wavelength
	ix, fx := fast_floor_i32(qx)
	tx := f32(qx - fx)
	ux := tx*tx*tx*(tx*(tx*6 - 15) + 10)
	s0 := row_slot_get(&pc.nc0, ix, pc.iy0, seed)
	v0 := s0.a + s0.k1*ux + s0.k2*pc.uy0 + s0.k4*ux*pc.uy0
	sum := pc.w0*(v0*2 - 1)
	if pc.has_oct1 {
		wl1 := wavelength*0.5
		px, pz := 0.8*x - z06, 0.6*x + z08
		v1 := plant_noise1(&pc.nc1, px/wl1, pz/wl1, seed + 1)
		sum += pc.w1*0.5*(v1*2 - 1)
	}
	return sum/1.5
}

Plant_Hints :: struct {
	no_slide:     bool,
	warm_always:  bool,   // chunk min warmth > 85 (Shrub/Ardisia warmth window == 1.0)
	warm_never:   bool,   // chunk max warmth <= 79 (Shrub/Ardisia warmth window == 0.0)
	bamboo_cold0: bool,   // chunk min warmth > 91 (WOOD_FLOOR[.Bamboo] == 0.0)
	fern_dry1:    bool,   // chunk max dryness <= 0.25 (WOOD_FLOOR[.Fern] == 1.0)
	moss_dry1:    bool,   // chunk max dryness <= 0.34 (MOSS[0] dryness window == 1.0)
}

// Fast floor-pass plant evaluation for forest_floor: avoids zeroing a 160-byte Point per column,
// uses precomputed canopy tables by roof (1..10), and row-caches octave-0 clump noise.
plant_at_floor :: #force_inline proc(
	cx, cz: i32, px, pz, z06, z08: f64, lc: int, m: Mat,
	f: Forest_Floor, water: f32, rain: f32, has_rain, no_ow: bool,
	p_buf: ^Point, nc: ^[Plant_Kind]^Plant_Fbm_Cache, hints: Plant_Hints,
) -> (kind: Plant_Kind, ok: bool) {
	grows := f.community != 0
	k := Community_Kind(f.community - 1) if grows else Community_Kind(0)
	in_forest := grows && k in FORESTS
	wet_com := grows && k in WET_FLOOR_COMS

	mask := PLANT_FOR_MAT[m] & (PLANT_FOR_COM[k] if grows else PLANT_NO_COM)
	if hints.no_slide {
		mask &= ~((u16(1) << uint(Plant_Kind.Knotweed)) | (u16(1) << uint(Plant_Kind.Dead_Stems)))
	}
	if no_ow && !wet_com {
		mask &= ~((u16(1) << uint(Plant_Kind.Reed)) | (u16(1) << uint(Plant_Kind.Sedge)))
	}
	if in_forest && hints.bamboo_cold0 {
		mask &= ~(u16(1) << uint(Plant_Kind.Bamboo))
	}
	if hints.warm_never {
		mask &= ~((u16(1) << uint(Plant_Kind.Shrub)) | (u16(1) << uint(Plant_Kind.Ardisia)))
	}
	roof := f.roof
	if roof > 0 {
		if roof >= 6 do mask &= ~(u16(1) << uint(Plant_Kind.Bracken))
		if roof >= 8 do mask &= ~(u16(1) << uint(Plant_Kind.Susuki))
		if roof == 10 && in_forest do mask &= ~(u16(1) << uint(Plant_Kind.Bamboo))
		if roof == 1 do mask &= ~(u16(1) << uint(Plant_Kind.Shrub))
		if roof <= 3 do mask &= ~(u16(1) << uint(Plant_Kind.Ardisia))
	}
	if mask == 0 do return

	p_ready := false
	ensure_point :: #force_inline proc(
		p_buf: ^Point, p_ready: ^bool, px, pz: f64, lc: int, f: Forest_Floor, water, rain: f32, has_rain, no_ow: bool,
	) {
		if p_ready^ do return
		p_ready^ = true
		p_buf^ = {
			x      = px,
			z      = pz,
			cell   = 1,
			roof   = f.roof,
			land_c = lc,
			cached = {.Cell},
		}
		p_buf.h, p_buf.water = f.height, water
		if f.has_grid {
			p_buf.slope_val, p_buf.land_z_val = f.slope, f.land_z
			p_buf.cached += {.Slope, .Land_Z}
		}
		if no_ow {
			p_buf.over_water_val = ANY
			p_buf.cached += {.Over_Water}
		}
		if has_rain {
			p_buf.rain_val = rain
			p_buf.cached += {.Rain}
		}
	}

	for mask != 0 {
		i := Plant_Kind(intrinsics.count_trailing_zeros(mask))
		mask &= mask - 1
		row := GROUND_PLANTS[i]
		u := hash01(cx, cz, seed + 800 + u32(i))
		if u >= 1.6*row.share do continue
		h: f32
		if wet_com && len(WET_FLOOR[k][i]) != 0 {
			ensure_point(p_buf, &p_ready, px, pz, lc, f, water, rain, has_rain, no_ow)
			h = host(WET_FLOOR[k][i], p_buf)
		} else if roof > 0 && (i == .Fern || i == .Bracken || i == .Susuki) {
			h = PLANT_CANOPY_SCORE[i][roof]
		} else if roof > 0 && (i == .Shrub || i == .Ardisia) {
			cs := PLANT_CANOPY_SCORE[i][roof]
			if cs == 0 do continue
			ws: f32
			if hints.warm_always {
				ws = 1
			} else {
				lz := f.land_z if f.has_grid else land_at(land.z[0], land.n, px, pz)
				ws = score(row.host[0], warmth_from_z(lz))
			}
			h = ws*cs if ws > 0 else 0
		} else if len(row.host) == 0 {
			h = 1
		} else {
			ensure_point(p_buf, &p_ready, px, pz, lc, f, water, rain, has_rain, no_ow)
			h = host(row.host, p_buf)
		}
		if h == 0 do continue
		wf := f32(1)
		if in_forest && len(WOOD_FLOOR[i]) != 0 {
			if i == .Fern {
				if !hints.fern_dry1 {
					lz := f.land_z if f.has_grid else land_at(land.z[0], land.n, px, pz)
					rv := rain if has_rain else (land_at(land.rain, land.n >> 2, px, pz) if len(land.rain) > 0 else region.climate.rain)
					dry := 58.93*dryness_bio_from_z(lz)/max(rv, 1)
					wf = score(WOOD_FLOOR[.Fern][0], dry)
				}
			} else if i == .Bamboo && roof > 0 {
				lz := f.land_z if f.has_grid else land_at(land.z[0], land.n, px, pz)
				wf = score(WOOD_FLOOR[.Bamboo][0], warmth_from_z(lz))*PLANT_CANOPY_SCORE[.Bamboo][roof]
			} else {
				ensure_point(p_buf, &p_ready, px, pz, lc, f, water, rain, has_rain, no_ow)
				wf = host(WOOD_FLOOR[i], p_buf)
			}
			if wf == 0 do continue
		}
		if u >= min(row.share*1.6*h, 1)*wf do continue
		pnc := nc[i]
		if pnc == nil {
			pnc = plant_fbm_cache_new(f64(row.clump))
			nc[i] = pnc
		}
		cn := plant_fbm2_row(pnc, px, pz, z06, z08, f64(row.clump), seed + 820 + u32(i))
		clumps := 1.6*smoothstep(0.3, 0.7, 0.5 + cn)
		if u < min(row.share*clumps*h, 1)*wf do return i, true
	}
	return
}

// The plant standing on a column, if one does, and the chance each row had there. `m` is what
// covers the ground and `com` the community growing on it.
plant_at :: proc(p: ^Point, m: Mat, com: Maybe(Community_Kind), chances: ^[Plant_Kind]f32 = nil, nc: ^[Plant_Kind]^Plant_Fbm_Cache = nil, hints: Plant_Hints = {}) -> (kind: Plant_Kind, ok: bool) {
	if region.on_continent {
		return tile_plant_at(p, m, com, chances)
	}
	k, grows := com.?
	in_forest := grows && k in FORESTS
	cx, _ := fast_floor_i32(p.x)
	cz, _ := fast_floor_i32(p.z)
	no_ow := .Over_Water in p.cached && p.over_water_val >= 1e20
	wet_com := grows && k in WET_FLOOR_COMS

	mask := PLANT_FOR_MAT[m] & (PLANT_FOR_COM[k] if grows else PLANT_NO_COM)
	if chances == nil {
		if hints.no_slide {
			mask &= ~((u16(1) << uint(Plant_Kind.Knotweed)) | (u16(1) << uint(Plant_Kind.Dead_Stems)))
		}
		if no_ow && !wet_com {
			mask &= ~((u16(1) << uint(Plant_Kind.Reed)) | (u16(1) << uint(Plant_Kind.Sedge)))
		}
		if in_forest && hints.bamboo_cold0 {
			mask &= ~(u16(1) << uint(Plant_Kind.Bamboo))
		}
		if hints.warm_never {
			mask &= ~((u16(1) << uint(Plant_Kind.Shrub)) | (u16(1) << uint(Plant_Kind.Ardisia)))
		}
		if p.roof > 0 {
			if p.roof >= 6 do mask &= ~(u16(1) << uint(Plant_Kind.Bracken))
			if p.roof >= 8 do mask &= ~(u16(1) << uint(Plant_Kind.Susuki))
			if p.roof == 10 && in_forest do mask &= ~(u16(1) << uint(Plant_Kind.Bamboo))
			if p.roof == 1 do mask &= ~(u16(1) << uint(Plant_Kind.Shrub))
			if p.roof <= 3 do mask &= ~(u16(1) << uint(Plant_Kind.Ardisia))
		}
	}

	canopy := f32(p.roof - 1)/9 if p.roof > 0 else f32(-1)
	z06, z08 := 0.6*p.z, 0.8*p.z
	for mask != 0 {
		i := Plant_Kind(intrinsics.count_trailing_zeros(mask))
		mask &= mask - 1
		row := GROUND_PLANTS[i]
		u := hash01(cx, cz, seed + 800 + u32(i))
		if u >= 1.6*row.share && chances == nil do continue   // it could not come up here, however well it is hosted
		h: f32
		if wet_com && len(WET_FLOOR[k][i]) != 0 {
			h = host(WET_FLOOR[k][i], p)
		} else if canopy >= 0 && (i == .Fern || i == .Bracken || i == .Susuki) {
			h = PLANT_CANOPY_SCORE[i][p.roof]
		} else if canopy >= 0 && (i == .Shrub || i == .Ardisia) {
			ws := f32(1) if hints.warm_always else score(row.host[0], point_warmth(p))
			h = ws*PLANT_CANOPY_SCORE[i][p.roof] if ws > 0 else 0
		} else if len(row.host) == 0 {
			h = 1
		} else {
			h = host(row.host, p)
		}
		if h == 0 do continue
		wf := f32(1)
		if in_forest && len(WOOD_FLOOR[i]) != 0 {
			if i == .Fern && hints.fern_dry1 {
				wf = 1
			} else if i == .Fern {
				wf = score(WOOD_FLOOR[.Fern][0], point_dryness(p))
			} else {
				wf = host(WOOD_FLOOR[i], p)
			}
			if wf == 0 do continue
		}
		// Clumps is at most 1.6: reject before running 2-octave fbm if even 1.6 cannot beat u.
		if chances == nil && u >= min(row.share*1.6*h, 1)*wf do continue
		// Clumps: smooth noise on the scale of the row's clumps, so it stands thick in some
		// patches and is missing from others, as plants spreading by runners and seed do.
		cn: f32
		if nc != nil {
			pnc := nc[i]
			if pnc == nil {
				pnc = plant_fbm_cache_new(f64(row.clump))
				nc[i] = pnc
			}
			cn = plant_fbm2_row(pnc, p.x, p.z, z06, z08, f64(row.clump), seed + 820 + u32(i))
		} else {
			cn = fbm(p.x, p.z, f64(row.clump), 1, 2, seed + 820 + u32(i))
		}
		clumps := 1.6*smoothstep(0.3, 0.7, 0.5 + cn)
		chance := min(row.share*clumps*h, 1)*wf
		if chances != nil do chances[i] = chance
		if u < chance && chances == nil do return i, true
		if u < chance && !ok do kind, ok = i, true
	}
	return
}

// The share of the sky a stand's crowns hide from the ground: the cover of its community at its
// spacing, or in a gap as much as its young growth has closed it.
canopy_at :: proc(x, z: f64) -> f32 {
	k, c := community_at(x, z, 1)
	if land.community[c] == 255 do return 0
	spacing, _, old := stand(land.age[c])
	if gap, ago, _, _ := gap_check(x, z, old, land.age[c]); gap do return cover(k, c, spacing)*ago/STANDS.refill
	return cover(k, c, spacing)
}

// Metres of the ground over the still water it lies in or beside, or else over a slow stream
// within 8 m: one on ground gentler than 1 in 5, as a stream runs over a valley floor or a plain.
over_water :: proc(p: ^Point) -> f32 {
	if lake := lake_near(p.x, p.z); lake != nil do return p.h - lake.level
	slope := point_slope(p) if p.cell != LAND_CELL else land_at(land.slope, land.n, p.x, p.z)
	if slope <= 0.2 {
		if r, ok := river_near_within8(f32(p.x), f32(p.z)); ok && r.d - r.half <= 8 do return p.h - (r.bank - FREEBOARD)
	}
	// The sea where a stream comes into a sheltered bay, which its water freshens.
	if f, _ := point_fan(p); f != nil {
		surf := point_surf(p) if p.cell != LAND_CELL else land_at(land.surf, land.n, p.x, p.z)
		if surf < SHELTER do return p.h - SEA_SURFACE
	}
	// On a flat, the water in the ground stands at the stream or shore it drains to.
	if slope <= MARSH_FLAT do if t := land_at(land.table, land.n, p.x, p.z); t < 10 {
		lz := point_land_z(p) if p.cell != LAND_CELL else land_at(land.z[0], land.n, p.x, p.z)
		return p.h - lz + t
	}
	return ANY
}

// A plant as the renderer takes it, in a Quad: the column's corner from the chunk's
// origin, the row (and 1 << 8 when two pictures high), a hash for its place, size and turn, its
// height in centimetres and the row again for the water, the ground's light, and the ground's slope.
plant_quad :: proc(x, y, z: i32, kind: Plant_Kind, wx, wz: i32, light: u16, slope: [2]u8) -> Quad {
	row := GROUND_PLANTS[kind]
	h := hash(wx, wz, hash_seed() + 830)
	size := math.lerp(row.size[0], row.size[1], f32(h >> 16)/65535)
	seasonal :: bit_set[Plant_Kind]{.Reed, .Sedge, .Susuki, .Bracken, .Grass, .Knotweed}
	info := light | u16(kind in seasonal) << 8
	return {i16(x), i16(y), i16(z), i16(u16(kind) | u16(row.tall) << 8), u16(h), u16(size*100), info, slope, .Air, {}}
}

// A flooded passage can lie under an intact forest floor.
plant_drowned :: #force_inline proc(wt: ^Water, c: ^Chunk, q: Quad) -> bool {
	depth, roof := water_plant_sample(wt, c.key.x*CHUNK + i32(q.x), c.key.z*CHUNK + i32(q.z))
	return !roof && depth > GROUND_PLANTS[Plant_Kind(q.a & 0xFF)].wet + 0.1
}

// How many of a chunk's plants stand in more water than their row can.
plants_drowned :: proc(wt: ^Water, c: ^Chunk) -> (n: int) {
	for q in c.plants do n += int(plant_drowned(wt, c, q))
	return
}

// Upload a chunk's plants, leaving out any standing in more water than its row can, so a plant
// the simulated water has flooded goes. Returns how many were left out.
plants_upload :: proc(g: ^Gpu, c: ^Chunk, wt: ^Water) -> (drowned: int) {
	kept := make([dynamic]Quad, 0, len(c.plants), context.temp_allocator)
	for q in c.plants {
		if plant_drowned(wt, c, q) do drowned += 1
		else do append(&kept, q)
	}
	arena_free(&g.plant_arena, c.plant_span)
	c.plant_span, c.plant_count = {}, u32(len(kept))
	if len(kept) == 0 do return
	c.plant_span = arena_upload(&g.plant_arena, g.dev, &g.uploads, raw_data(kept), u32(len(kept)), {c.key.x*CHUNK, c.y_base, c.key.z*CHUNK, 1})
	return
}

// The ground plant at a point, in a sentence, as --why prints it.
plant_words :: proc(p: ^Point, m: Mat, com: Maybe(Community_Kind)) {
	f, blocked := floor_at(p.x, p.z)
	p.roof = f.roof
	if f.roof > 0 do fmt.printfln("leaf cover at least three metres above ground in %d of 9 columns", f.roof - 1)
	if f.moss > 0 do fmt.printfln("moss on the sheltered surface, cover strength %d of 15", f.moss)
	if blocked {
		fmt.println("no space for a ground plant on this block")
		return
	}
	chances: [Plant_Kind]f32
	kind, ok := plant_at(p, m, com, &chances)
	best := Plant_Kind.Reed
	for c, k in chances do if c > chances[best] do best = k
	if ok && p.water - p.h > GROUND_PLANTS[kind].wet {
		fmt.printfln("too much standing water for %s here", GROUND_PLANTS[kind].name)
		return
	}
	if ok {
		row := GROUND_PLANTS[kind]
		fmt.printf("the ground plant is %s: %s; it takes %.0f in a hundred columns here", row.name, row.why, 100*chances[kind])
		site := row.host
		if k, grows := com.?; grows && len(WET_FLOOR[k][kind]) != 0 do site = WET_FLOOR[k][kind]
		if near, _ := edges(site, p); near[0] != "" do fmt.printf(". Here %s", near[0])
		fmt.println(".")
	} else if chances[best] > 0 {
		fmt.printfln("no ground plant stands on this spot; the likeliest here, %s, takes %.0f in a hundred columns", GROUND_PLANTS[best].name, 100*chances[best])
	} else {
		fmt.printfln("no ground plant grows on %v here", m)
	}
}

tile_plant_at :: proc(p: ^Point, m: Mat, com: Maybe(Community_Kind), chances: ^[Plant_Kind]f32 = nil) -> (kind: Plant_Kind, ok: bool) {
	k, grows := com.?
	hx, hz := hash_pos(p.x, p.z)
	hs := hash_seed()
	cx, cz := i32(math.floor(hx)), i32(math.floor(hz))
	for row, i in GROUND_PLANTS {
		if !is(m, row.on) || card(row.within) > 0 && (!grows || k not_in row.within) do continue
		u := hash01(cx, cz, hs + 800 + u32(i))
		if u >= 1.6*row.share && chances == nil do continue   // it could not come up here, however well it is hosted
		// Clumps: smooth noise on the scale of the row's clumps, so it stands thick in some
		// patches and is missing from others, as plants spreading by runners and seed do.
		clumps := 1.6*smoothstep(0.3, 0.7, 0.5 + fbm(hx, hz, f64(row.clump), 1, 2, hs + 820 + u32(i)))
		site := row.host
		if grows && len(WET_FLOOR[k][i]) != 0 do site = WET_FLOOR[k][i]
		chance := min(row.share*clumps*host(site, p), 1)
		if grows && k in FORESTS do chance *= host(WOOD_FLOOR[i], p)
		if chances != nil do chances[i] = chance
		if u < chance && chances == nil do return i, true
		if u < chance && !ok do kind, ok = i, true
	}
	return
}
