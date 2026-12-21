package main

import "core:fmt"
import fnv "core:hash"
import "core:math"
import "core:simd"

// The fields every catalogue's rows are written in (docs/foundations/kinds-and-places.md, D2
// and D3). A field has a value everywhere, in its own unit, read at a point at a cell size.
// The map paints any of them (--overlay=), and --why= reports them. A condition of a new shape
// becomes a new field here, never new code in a row.
Field :: enum u8 {
	// on the land's 16 m grid
	Wetness, Livable, Slope, Drainage, Uplift, Rock, Facing, Humped, Inland, Sunlight, Exposure, Cold, Soil_Depth, Soil, Plants, Volcanic, Woods,
	At_Limit, Cap, Valley, Slid, Disturbed, Stand_Age, Swell, Headland, Contact, Strength, Crossing, Risen, Trail, Lifted, Discharge, Surf, Sand_Kept, Washed, Canopy, Lift, Barrier, Fan, Grade, Water_Table,
	// from the island's climate (climate.odin)
	Temperature, Warmth, Rain, Dryness, Aridity, Zone, Runoff, Recharge, Flora,
	Through, Soluble, Storage, Low_Flow, Seep, Saturation, Salinity, Flood, Alluvium, Peat_Depth, Weathered,
	// from the world's plates at the point's place in the world (archipelago.odin)
	Setting, Front, Trench, Track, Age, Rising, Depth, Crust, Offshore, Across, Vent,
	// from the ground the generator makes at the point
	Height, Steepness, Former, Gravel, Fallen, Beach, Too_Steep, Under_Water, Over_Water,
	// continental mainland fields (0 on offshore islands)
	Continental, Glacial, Wave_Exposure,
}
GROUND_FIELDS :: bit_set[Field]{.Washed, .Height, .Steepness, .Former, .Gravel, .Fallen, .Beach, .Too_Steep, .Under_Water, .Over_Water}

// Lazy per-point cached fields, computed once on demand for a fixed (x, z, cell).
Point_Cache :: enum u8 { Vary, Over_Water, Warmth, Dryness, Surf, Slope, Land_Z, Fan, Cell, Rain }

// What a field is read from: a point, and the ground made there when the field needs it.
Point :: struct {
	using g:        Ground,
	x, z, cell:     f64,
	roof:           u8,    // 1 + count of crowns overhead in nine columns, 0 before the trees are grown
	vary:           f32,   // broad patches broken at their edges, about -1.7 to 1.7, that move what soil holds
	cached:         bit_set[Point_Cache],
	over_water_val: f32,
	warmth_val:     f32,
	dryness_val:    f32,
	surf_val:       f32,
	slope_val:      f32,
	land_z_val:     f32,
	rain_val:       f32,
	land_c:         int,
	fan_feat:       ^Feature,
	fan_near:       f32,
}

point_at :: proc(x, z, cell: f64) -> (p: Point) {
	p.x, p.z, p.cell = x, z, cell
	p.g = ground_point(&p)
	return
}

point_cell :: #force_inline proc(p: ^Point) -> int {
	if .Cell not_in p.cached {
		p.land_c = land_cell(p.x, p.z)
		p.cached += {.Cell}
	}
	return p.land_c
}

point_rain :: #force_inline proc(p: ^Point) -> f32 {
	if .Rain not_in p.cached {
		p.rain_val = rain_at(p)
		p.cached += {.Rain}
	}
	return p.rain_val
}

point_vary :: #force_inline proc(p: ^Point) -> f32 {
	if .Vary not_in p.cached {
		p.vary = fbm(p.x, p.z, 120, p.cell, 2, seed + 100) + 0.7*fbm(p.x, p.z, 22, p.cell, 2, seed + 101)
		p.cached += {.Vary}
	}
	return p.vary
}

point_slope :: #force_inline proc(p: ^Point) -> f32 {
	if .Slope not_in p.cached {
		p.slope_val = grid_at(land.slope, p)
		p.cached += {.Slope}
	}
	return p.slope_val
}

point_surf :: #force_inline proc(p: ^Point) -> f32 {
	if .Surf not_in p.cached {
		p.surf_val = grid_at(land.surf, p)
		p.cached += {.Surf}
	}
	return p.surf_val
}

point_land_z :: #force_inline proc(p: ^Point) -> f32 {
	if .Land_Z not_in p.cached {
		p.land_z_val = grid_at(land.z[0], p)
		p.cached += {.Land_Z}
	}
	return p.land_z_val
}

point_fan :: #force_inline proc(p: ^Point) -> (^Feature, f32) {
	if .Fan not_in p.cached {
		p.fan_feat, p.fan_near = fan_at(p.x, p.z)
		p.cached += {.Fan}
	}
	return p.fan_feat, p.fan_near
}

MONTHS_0 :: F4{0.966, 0.707, 0.259, -0.259}
MONTHS_1 :: F4{-0.707, -0.966, -0.966, -0.707}
MONTHS_2 :: F4{-0.259, 0.259, 0.707, 0.966}

warmth_from_z :: #force_inline proc(z: f32) -> f32 {
	m4 := F4(region.climate.mean - LAPSE*max(z, 0))
	s4 := F4(region.climate.swing)
	five, zero := F4(5), F4(0)
	v0 := simd.to_array(simd.max((m4 + s4*MONTHS_0) - five, zero))
	v1 := simd.to_array(simd.max((m4 + s4*MONTHS_1) - five, zero))
	v2 := simd.to_array(simd.max((m4 + s4*MONTHS_2) - five, zero))
	return (((((((((((v0[0] + v0[1]) + v0[2]) + v0[3]) + v1[0]) + v1[1]) + v1[2]) + v1[3]) + v2[0]) + v2[1]) + v2[2]) + v2[3])
}

dryness_bio_from_z :: #force_inline proc(z: f32) -> f32 {
	m4 := F4(region.climate.mean - LAPSE*max(z, 0))
	s4 := F4(region.climate.swing)
	zero, thirty, twelve := F4(0), F4(30), F4(12)
	v0 := simd.to_array(simd.clamp(m4 + s4*MONTHS_0, zero, thirty)/twelve)
	v1 := simd.to_array(simd.clamp(m4 + s4*MONTHS_1, zero, thirty)/twelve)
	v2 := simd.to_array(simd.clamp(m4 + s4*MONTHS_2, zero, thirty)/twelve)
	return (((((((((((v0[0] + v0[1]) + v0[2]) + v0[3]) + v1[0]) + v1[1]) + v1[2]) + v1[3]) + v2[0]) + v2[1]) + v2[2]) + v2[3])
}

point_warmth :: #force_inline proc(p: ^Point) -> f32 {
	if .Warmth not_in p.cached {
		p.warmth_val = warmth_from_z(point_land_z(p))
		p.cached += {.Warmth}
	}
	return p.warmth_val
}

point_dryness :: #force_inline proc(p: ^Point) -> f32 {
	if .Dryness not_in p.cached {
		p.dryness_val = 58.93*dryness_bio_from_z(point_land_z(p))/max(point_rain(p), 1)
		p.cached += {.Dryness}
	}
	return p.dryness_val
}

point_over_water :: #force_inline proc(p: ^Point) -> f32 {
	if .Over_Water not_in p.cached {
		p.over_water_val = over_water(p)
		p.cached += {.Over_Water}
	}
	return p.over_water_val
}

// A field on the land's grid at a point: smooth between cells, or a cell's own value when asked at
// the grid's own size, as the race is.
grid_at :: #force_inline proc(v: []f32, p: ^Point) -> f32 {
	return v[point_cell(p)] if p.cell == LAND_CELL else land_at(v, land.n, p.x, p.z)
}

// Exact threshold tests against land_at's monotone cubic interpolation: because Fritsch-Carlson
// interpolation always lies within [min, max] of its four surrounding corners, only points
// straddling the threshold need the 16-tap cubic.
grid_le :: #force_inline proc(v: []f32, p: ^Point, limit: f32) -> bool {
	if p.cell == LAND_CELL do return v[point_cell(p)] <= limit
	n := land.n
	d := region.size/f64(n)
	iu32, _ := fast_floor_i32((p.x + region.size/2)/d - 0.5)
	iw32, _ := fast_floor_i32((p.z + region.size/2)/d - 0.5)
	iu, iw := int(iu32), int(iw32)
	i0, i1 := clamp(iu, 0, n - 1), clamp(iu + 1, 0, n - 1)
	j0, j1 := clamp(iw, 0, n - 1)*n, clamp(iw + 1, 0, n - 1)*n
	v00, v10, v01, v11 := v[j0 + i0], v[j0 + i1], v[j1 + i0], v[j1 + i1]
	if min(v00, v10, v01, v11) > limit + 1e-5 do return false
	if max(v00, v10, v01, v11) < limit - 1e-5 do return true
	return land_at(v, n, p.x, p.z) <= limit
}

grid_gt :: #force_inline proc(v: []f32, p: ^Point, limit: f32) -> bool {
	if p.cell == LAND_CELL do return v[point_cell(p)] > limit
	n := land.n
	d := region.size/f64(n)
	iu32, _ := fast_floor_i32((p.x + region.size/2)/d - 0.5)
	iw32, _ := fast_floor_i32((p.z + region.size/2)/d - 0.5)
	iu, iw := int(iu32), int(iw32)
	i0, i1 := clamp(iu, 0, n - 1), clamp(iu + 1, 0, n - 1)
	j0, j1 := clamp(iw, 0, n - 1)*n, clamp(iw + 1, 0, n - 1)*n
	v00, v10, v01, v11 := v[j0 + i0], v[j0 + i1], v[j1 + i0], v[j1 + i1]
	if max(v00, v10, v01, v11) < limit - 1e-5 do return false
	if min(v00, v10, v01, v11) > limit + 1e-5 do return true
	return land_at(v, n, p.x, p.z) > limit
}

aridity_at :: proc(p: ^Point) -> f32 {
	t := temperature_at(p)
	r := rain_at(p)
	if region.on_continent {
		wx, wz := p.x + f64(region.origin.x), p.z + f64(region.origin.y)
		at := known_point(wx, wz)
		lat, _ := climate_latitude_km(at.x, at.y)
		inl := continent_bilerp(continent_world.inland, at.x, at.y) if continent_world.ready else f32(0)
		sw := continent_swing(lat, inl)
		return continent_aridity(r, t, sw, lat, inl)
	}
	return 1/max(dryness(t, region.climate.swing, r), 0.01)
}

continental_macro_at :: proc(p: ^Point, arr: []f32) -> f32 {
	if !region.on_continent || !continent_world.ready || len(arr) == 0 do return 0
	at := known_point(p.x + f64(region.origin.x), p.z + f64(region.origin.y))
	return continent_bilerp(arr, at.x, at.y)
}

// Repeated rockfalls scour the soil from chutes. Small pockets can
// still hold between them, even well up a steep fan.
soil_excess :: proc(p: ^Point) -> f32 {
	swept := smoothstep(0.15, 0.65, p.rockfall)
	return p.steep - (SOIL_HOLDS + 0.15*p.vary - swept*(0.44 - 0.21*p.vary))
}

Field_Info :: struct {
	name, unit, from: string,   // `from` reads after the value: "0.4 m under the line the waves..."
	at:      proc(p: ^Point) -> f32,
	lo, hi:  f32,               // the span the map paints from one colour to the other; also the scale of a near miss
	paint:   enum u8 { Ramp, Log, Kinds, Wheel, Soils, Plants, Zones, Floras },   // Log: lo and hi are powers of ten; Kinds: a material; Wheel: a bearing, grey where flat; Soils, Plants, Zones: a row's colour
	from_colour, to_colour: [3]f32,
}

FIELDS := [Field]Field_Info{
	.Wetness   = {"wetness", "", "0 on ridges to 1 in valley floors, by the land draining through", proc(p: ^Point) -> f32 { return grid_at(land.wet, p) }, 0, 1, .Ramp, {0.90, 0.80, 0.50}, {0.05, 0.45, 0.40}},
	.Livable   = {"livable", "", "1 on ground a person could live on: under 20°, 2 m over the sea, a hectare or more", proc(p: ^Point) -> f32 { return 1 if land_is_live(land_cell(p.x, p.z)) else 0 }, 0, 1, .Ramp, {0.55, 0.55, 0.55}, {1.00, 0.55, 0.05}},
	.Slope     = {"slope", "", "rise over run of the formed land, smooth over 16 m", proc(p: ^Point) -> f32 { return point_slope(p) }, 0, 1.2, .Ramp, {0.95, 0.95, 0.90}, {0.65, 0.05, 0.05}},
	.Drainage  = {"drainage", " m²", "land draining through", proc(p: ^Point) -> f32 { return land.grid.area[land_cell(p.x, p.z)] }, 2.4, 7.4, .Log, {0.95, 0.95, 0.90}, {0.05, 0.10, 0.45}},
	.Uplift    = {"uplift", "", "share of the island's fastest rise", proc(p: ^Point) -> f32 {
		c := land_cell(p.x, p.z)
		if land.grid.uplift != nil do return land.grid.uplift[c]/f32(region.shape.rate)
		at := middle_of(land.grid, c)
		return uplift_at(at.x, at.y, shore(at.x, at.y))/f32(region.shape.rate)
	}, 0, 1.3, .Ramp, {0.20, 0.25, 0.45}, {0.95, 0.85, 0.30}},
	.Rock      = {"rock", "", "the bed at the formed land's surface, as a material", proc(p: ^Point) -> f32 { return f32(rock(p.x, f64(land_at(land.z[0], land.n, p.x, p.z)) - 0.5, p.z, p.cell)) }, 0, 0, .Kinds, {}, {}},
	.Facing    = {"facing", "°", "the bearing the ground falls toward, from north", proc(p: ^Point) -> f32 { return land.facing[land_cell(p.x, p.z)] }, 0, 360, .Wheel, {}, {}},
	.Humped    = {"humped", " m", "over the mean ground 208 m round; under 0, a hollow", proc(p: ^Point) -> f32 { return grid_at(land.hump, p) }, -15, 15, .Ramp, {0.10, 0.35, 0.90}, {1.00, 0.75, 0.15}},
	.Inland    = {"inland", " m", "to the nearest sea", proc(p: ^Point) -> f32 { return grid_at(land.inland, p) }, 0, 2000, .Ramp, {0.95, 0.95, 0.85}, {0.25, 0.10, 0.45}},
	.Sunlight  = {"sunlight", "", "sunlight in a year against flat ground", proc(p: ^Point) -> f32 { return land.sun[land_idx(point_cell(p))] if p.cell == LAND_CELL else land_at_idx(land.sun, land.n, p.x, p.z) }, 0.6, 1.1, .Ramp, {0.20, 0.30, 0.80}, {1.00, 0.80, 0.15}},
	.Exposure  = {"exposure", "", "0 sheltered to 1 on a crest or shore open to the wind and salt", proc(p: ^Point) -> f32 { return land.exposed[point_cell(p)] }, 0, 1, .Ramp, {0.10, 0.40, 0.20}, {0.95, 0.90, 0.85}},
	.Cold      = {"cold", " m", "over the stream or shore the ground drains to, where a still night's cold air pools", proc(p: ^Point) -> f32 { return grid_at(land.above, p) }, 50, 0, .Ramp, {0.95, 0.92, 0.85}, {0.10, 0.25, 0.70}},   // painted as a pool 50 m deep
	.Soil_Depth = {"soil-depth", " m", "deeper in hollows, where water gathers, beside streams and over weak rock, thinner on humps and steep ground", proc(p: ^Point) -> f32 { return grid_at(land.soil, p) }, 0, 3, .Ramp, {0.80, 0.80, 0.78}, {0.30, 0.18, 0.08}},
	.Soil      = {"soil", "", "the kind of soil (SOILS)", proc(p: ^Point) -> f32 { row, _ := soil_at(p); return f32(row) }, 0, 0, .Soils, {}, {}},
	.Plants    = {"plants", "", "the plant community that won the race for the ground (COMMUNITIES)", proc(p: ^Point) -> f32 { k, _ := community_at(p.x, p.z, p.cell); return f32(k) }, 0, 0, .Plants, {}, {}},
	.Volcanic  = {"volcanic", "", "1 where the rock is lava and ash laid by the island's vents", proc(p: ^Point) -> f32 { return 1 if region.story.drape else 0 }, 0, 1, .Ramp, {0.90, 0.88, 0.80}, {0.25, 0.15, 0.12}},
	.Woods     = {"woods", "", "share of the places in the canopy a tree takes, which the plant community sets", proc(p: ^Point) -> f32 { k, _ := community_at(p.x, p.z, p.cell); return COMMUNITIES[k].density }, 0, 1, .Ramp, {0.90, 0.85, 0.65}, {0.05, 0.30, 0.08}},
	.At_Limit  = {"at-limit", "", "steepness against the steepest the rock at the surface holds", proc(p: ^Point) -> f32 { c := land_cell(p.x, p.z); return point_slope(p)/rocks.law[rock_in(land.grid.z[c] - 2, cell_under(land.grid, c), ROCK_SIM)].limit }, 0, 1.2, .Ramp, {0.95, 0.95, 0.90}, {0.65, 0.05, 0.05}},
	.Cap       = {"cap", "", "how much stronger a bed in the top 50 m is than the weakest bed under it, in strength from 0 to 1", proc(p: ^Point) -> f32 { s, _, _, _ := cap_at(land_cell(p.x, p.z)); return s }, 0, 0.6, .Ramp, {0.95, 0.95, 0.90}, {0.30, 0.20, 0.60}},
	.Valley    = {"valley", " m²", "drained by the stream the ground drains to", proc(p: ^Point) -> f32 { return land.valley[land_idx(land_cell(p.x, p.z))] }, 4, 7.4, .Log, {0.95, 0.95, 0.90}, {0.05, 0.10, 0.45}},
	.Slid      = {"slid", " m", "of a slide's debris laid here, or under 0, of ground it took away", proc(p: ^Point) -> f32 { return grid_at(land.slid, p) }, -30, 30, .Ramp, {0.30, 0.45, 0.85}, {0.85, 0.50, 0.15}},
	.Disturbed = {"disturbed", " years", "since the ground was laid bare, where an event records it, else 100,000", proc(p: ^Point) -> f32 {
		if !in_slide(p.x, p.z) do return 1e5
		return region.features[landslide.feature].age if abs(grid_at(land.slid, p)) > 0.5 else 1e5
	}, 1, 5, .Log, {0.95, 0.60, 0.20}, {0.10, 0.35, 0.15}},
	.Stand_Age = {"stand-age", " years", "since a storm or a slide last threw the canopy of the stand, which sets how far apart its trees stand and how tall they are", proc(p: ^Point) -> f32 { return land.age[land_cell(p.x, p.z)] }, 1, 3, .Log, {0.95, 0.80, 0.25}, {0.05, 0.25, 0.10}},
	.Swell     = {"swell", "", "0 on a sheltered shore to 1 on one open all round and toward the swell, as the waves cut it; 0 off the shore", proc(p: ^Point) -> f32 { return land.swell[land_idx(land_cell(p.x, p.z))] }, 0, 0.5, .Ramp, {0.95, 0.95, 0.90}, {0.10, 0.25, 0.70}},
	.Headland  = {"headland", "", "share of sea within 48 m", proc(p: ^Point) -> f32 { return headland(land_cell(p.x, p.z)) }, 0, 1, .Ramp, {0.95, 0.95, 0.90}, {0.10, 0.25, 0.70}},
	.Contact   = {"contact", "", "how much stronger a bed is than the one under it, where the two meet on the hillside within 8 m of the ground, in strength from 0 to 1", proc(p: ^Point) -> f32 { s, _ := contact_at(land_cell(p.x, p.z)); return s }, 0, 0.6, .Ramp, {0.95, 0.95, 0.90}, {0.30, 0.20, 0.60}},
	.Strength  = {"strength", "", "of the rock at the surface, from 0 for the weakest to 1 (rock.odin)", proc(p: ^Point) -> f32 { c := land_cell(p.x, p.z); return MATERIALS[rock_in(land.grid.z[c] - 2, cell_under(land.grid, c), ROCK_SIM)].strength }, 0, 1, .Ramp, {0.95, 0.95, 0.90}, {0.35, 0.20, 0.10}},
	.Crossing  = {"crossing", " s/m", "for a person to walk a metre of this ground straight up its slope, wading any stream across the cell (pace, trails.odin)", proc(p: ^Point) -> f32 { c := land_cell(p.x, p.z); w := trails.wade[land_idx(c)] if len(trails.wade) > 0 else 0; return pace(c, walking(land.slope[c], land.slope[c]), going(c)) + w/LAND_CELL }, -0.3, 1.7, .Log, {0.95, 0.95, 0.90}, {0.45, 0.05, 0.30}},
	.Risen     = {"risen", " m", "the sea has risen over the island since it stood lowest, when it may have been joined to larger land", proc(p: ^Point) -> f32 { return risen() }, 0, 120, .Ramp, {0.90, 0.88, 0.80}, {0.10, 0.30, 0.70}},
	.Trail     = {"trail", " m", "from the middle of the nearest animal trail, less half of any cell over a metre; far, at cells over 2 m", proc(p: ^Point) -> f32 { return trail_near(p.x, p.z) - 0.5*f32(p.cell - 1) if p.cell <= 2 else ANY }, 0, 20, .Ramp, {0.60, 0.12, 0.05}, {0.95, 0.95, 0.90}},
	.Lifted    = {"lifted", " m", "the wind off the sea has been raised to by the ground it crossed; cloud caps the ground where this passes the cloud base", proc(p: ^Point) -> f32 { return grid_at(land.lifted, p) }, 0, 400, .Ramp, {0.20, 0.30, 0.55}, {0.95, 0.95, 0.95}},
	.Discharge = {"discharge", " m³/s", "the mean flow of the first stream or lake below this ground, from the rain left after losses to air and rock", proc(p: ^Point) -> f32 { return stream_flow(land_cell(p.x, p.z)) }, -3, 0, .Log, {0.95, 0.95, 0.90}, {0.05, 0.10, 0.45}},
	.Surf      = {"surf", "", "how open the nearest shore is to the swell, within 48 m of it on land or at sea; 0 farther", proc(p: ^Point) -> f32 { return point_surf(p) }, 0, 0.5, .Ramp, {0.95, 0.95, 0.90}, {0.10, 0.25, 0.70}},
	.Sand_Kept = {"sand-kept", "", "the sand the rivers bring the shore, less what the swell carries off; over 0 a beach of sand stays", proc(p: ^Point) -> f32 {
		if p.cell != LAND_CELL do return land_at(land.supply, land.n, p.x, p.z) - CARRY*point_surf(p)
		return sand_kept(p.x, p.z)
	}, -1, 1, .Ramp, {0.40, 0.40, 0.45}, {0.95, 0.85, 0.50}},
	.Washed    = {"washed", " m", "under the height the waves wash over a shore, 1 m and 8 m more for each unit of surf", proc(p: ^Point) -> f32 { return 1 + 8*point_surf(p) - p.h }, -3, 3, .Ramp, {0.30, 0.55, 0.30}, {0.55, 0.50, 0.45}},
	.Canopy    = {"canopy", "", "local leaf cover above the forest floor, estimated from the stand on the map", proc(p: ^Point) -> f32 { return f32(p.roof - 1)/9 if p.roof > 0 else canopy_at(p.x, p.z) }, 0, 1, .Ramp, {0.95, 0.90, 0.60}, {0.05, 0.25, 0.08}},
	.Lift      = {"lift", " m/s", "the wind of 8 m/s off the sea is turned upward by the ground facing it, which a soaring bird rides: the wind's speed times the sine of the slope times the cosine between the way the ground faces and the way the wind comes from", proc(p: ^Point) -> f32 { c := land_cell(p.x, p.z); s := land.slope[c]; return SKY.wind*s/math.sqrt(1 + s*s)*math.cos(math.to_radians(land.facing[c] - f32(region.shape.swell))) if !land.grid.sea[c] else 0 }, 0, 3, .Ramp, {0.95, 0.95, 0.90}, {0.10, 0.30, 0.75}},
	.Barrier   = {"barrier", " m", "the tallest fall between the stream the ground drains to and the sea, which a fish coming up from the sea must get past; 10,000 where no stream reaches the sea", proc(p: ^Point) -> f32 { return fauna.barrier[land_idx(land_cell(p.x, p.z))] if len(fauna.barrier) > 0 else 0 }, 0, 50, .Ramp, {0.10, 0.35, 0.80}, {0.85, 0.20, 0.10}},
	.Fan       = {"fan", "", "1 at the mouth of the stream whose fan the ground lies on, falling to 0 at the edge of what it lays there (mouths_make, rivers.odin); 0 off any", proc(p: ^Point) -> f32 { _, near := point_fan(p); return near }, 0, 1, .Ramp, {0.95, 0.95, 0.90}, {0.55, 0.30, 0.10}},
	.Grade     = {"grade", "", "the fall in a metre of the stream whose fan the ground lies on, over its last 300 m to the sea, which sets how coarse a load it brings; 0 off any fan", proc(p: ^Point) -> f32 { f, _ := point_fan(p); return f.measured[1].value if f != nil else 0 }, 0, 0.1, .Ramp, {0.95, 0.95, 0.90}, {0.45, 0.20, 0.10}},
	.Water_Table = {"water-table", " m", "estimated water depth under the ground, allowing for seepage, floods and perched wet soil, 10,000 where the drainage sinks", proc(p: ^Point) -> f32 { return grid_at(land.table, p) }, 3, 0, .Ramp, {0.95, 0.92, 0.85}, {0.10, 0.35, 0.60}},
	.Temperature = {"temperature", " °C", "the year's mean in the air: the island's at the sea's level, less 0.65 °C for every 100 m up", proc(p: ^Point) -> f32 { return region.climate.mean - LAPSE*max(point_land_z(p), 0) }, 8, 24, .Ramp, {0.20, 0.35, 0.85}, {0.95, 0.40, 0.15}},
	.Warmth    = {"warmth", " °C·months", "Kira's warmth index: the sum over the months of each month's mean above 5 °C; the evergreen wood holds from 85 to 180", proc(p: ^Point) -> f32 { return point_warmth(p) }, 45, 220, .Ramp, {0.20, 0.35, 0.85}, {0.95, 0.40, 0.15}},
	.Rain      = {"rain", " mm", "a year: the sea's, more on high ground and on ground rising into the wind, less in its lee", proc(p: ^Point) -> f32 { return point_rain(p) }, 1000, 6000, .Ramp, {0.98, 0.95, 0.78}, {0.05, 0.12, 0.55}},
	.Runoff    = {"runoff", " mm/yr", "rain left to run downhill after loss to the air and deep rock", proc(p: ^Point) -> f32 { q, _, _ := yield_at(p); return q }, 0, 4000, .Ramp, {0.98, 0.95, 0.78}, {0.05, 0.25, 0.65}},
	.Recharge  = {"recharge", " mm/yr", "rain entering permeable rock locally after loss to the air", proc(p: ^Point) -> f32 { _, q, _ := yield_at(p); return q }, 0, 2000, .Ramp, {0.98, 0.95, 0.78}, {0.05, 0.45, 0.40}},
	.Through = {"through", " m³/s", "groundwater arriving before a spring or stream takes its share", proc(p: ^Point) -> f32 { return land.hydro[point_cell(p)].through }, -6, -1, .Log, {0.94, 0.91, 0.79}, {0.03, 0.26, 0.57}},
	.Soluble = {"soluble", "", "reef or limestone near the surface", soluble_at, 0, 1, .Ramp, {0.94, 0.91, 0.79}, {0.03, 0.26, 0.57}},
	.Storage = {"storage", " mm", "recharge held in the rock locally at the end of the wet season", proc(p: ^Point) -> f32 { return land.hydro[point_cell(p)].store }, 0, 600, .Ramp, {0.94, 0.91, 0.79}, {0.03, 0.26, 0.57}},
	.Low_Flow = {"low-flow", " m³/s", "mean surface water passing in the dry half of the year", proc(p: ^Point) -> f32 { return land.hydro[point_cell(p)].low }, -6, -1, .Log, {0.94, 0.91, 0.79}, {0.03, 0.26, 0.57}},
	.Seep = {"seep", "", "influence of mineral groundwater emerging nearby", proc(p: ^Point) -> f32 { return land.hydro[point_cell(p)].seep }, 0, 1, .Ramp, {0.94, 0.91, 0.79}, {0.03, 0.26, 0.57}},
	.Saturation = {"saturation", "", "estimated share of the year with water in the root zone", proc(p: ^Point) -> f32 { return land.hydro[point_cell(p)].saturation }, 0, 1, .Ramp, {0.94, 0.91, 0.79}, {0.03, 0.26, 0.57}},
	.Salinity = {"salinity", "", "relative tidal influence along a low, connected path from the open sea", proc(p: ^Point) -> f32 { return land.hydro[point_cell(p)].salt }, 0, 1, .Ramp, {0.94, 0.91, 0.79}, {0.03, 0.26, 0.57}},
	.Flood = {"flood", " m", "depth reached by a seasonal flood over connected ground on the land grid", proc(p: ^Point) -> f32 { return land.hydro[point_cell(p)].flood }, 0, 1.8, .Ramp, {0.94, 0.91, 0.79}, {0.03, 0.26, 0.57}},
	.Weathered = {"weathered", "", "share of the upper two metres weathered since cutting exposed the rock", proc(p: ^Point) -> f32 { return grid_at(land.grid.weathered, p) }, 0, 1, .Ramp, {0.59, 0.61, 0.70}, {0.56, 0.28, 0.08}},
	.Former = {"former", "", "closeness to an earlier channel outside the present bed of stones", proc(p: ^Point) -> f32 { return p.former }, 0, 1, .Ramp, {0.90, 0.90, 0.83}, {0.21, 0.36, 0.71}},
	.Aridity   = {"aridity", "", "UNEP aridity index P/PET (rain over potential evapotranspiration): under 0.20 arid desert, to 0.42 semi-arid sage/steppe, to 0.82 open grassland/savanna, over 0.85 humid forest", aridity_at, 0.1, 1.5, .Ramp, {0.88, 0.68, 0.36}, {0.06, 0.38, 0.42}},
	.Continental = {"continental", "", "1 on the formed continental mainland, 0 on offshore archipelago islands", proc(p: ^Point) -> f32 { return 1 if region.on_continent else 0 }, 0, 1, .Ramp, {0.20, 0.35, 0.55}, {0.75, 0.62, 0.38}},
	.Glacial = {"glacial", "", "Quaternary glacial scour intensity from ice flux above the paleosnowline", proc(p: ^Point) -> f32 { return continental_macro_at(p, continent_world.glacial) }, 0, 1, .Ramp, {0.92, 0.92, 0.90}, {0.42, 0.72, 0.94}},
	.Wave_Exposure = {"wave-exposure", "", "0 on a wave-sheltered cove or estuary to 1 on an open ocean headland", proc(p: ^Point) -> f32 { return continental_macro_at(p, continent_world.wave_exp) }, 0, 1, .Ramp, {0.35, 0.55, 0.45}, {0.15, 0.30, 0.78}},
	.Peat_Depth = {"peat", " m", "organic matter preserved under persistent saturation since the last disturbance", proc(p: ^Point) -> f32 { return land.hydro[point_cell(p)].peat }, 0, 3, .Ramp, {0.91, 0.95, 0.80}, {0.20, 0.11, 0.03}},
	.Alluvium = {"alluvium", " m", "coarse and fine sediment left by recent flows", proc(p: ^Point) -> f32 { return land.hydro[point_cell(p)].deposit }, 0, 2, .Ramp, {0.94, 0.91, 0.79}, {0.56, 0.26, 0.09}},
	.Dryness   = {"dryness", "", "Holdridge's ratio of the water the year's warmth could draw from the ground to the rain: under 0.25 rain forest, to 0.5 wet forest, to 1 moist, to 2 dry forest", proc(p: ^Point) -> f32 { return point_dryness(p) }, 0.1, 1.2, .Ramp, {0.05, 0.25, 0.60}, {0.95, 0.80, 0.40}},
	.Flora     = {"flora", "", "the climate mix of this wood, grey where the site keeps its usual trees", proc(p: ^Point) -> f32 { _, c := community_at(p.x, p.z, p.cell); return f32(land.flora[c]) }, 0, 0, .Floras, {}, {}},
	.Zone      = {"zone", "", "the climate zone (ZONES)", proc(p: ^Point) -> f32 { return f32(zone_at(p)) }, 0, 0, .Zones, {}, {}},
	.Setting   = {"setting", "", "where the plates put the point: 0 open sea, 1 a hotspot's track, 2 forearc, 3 the arc's volcanic front, 4 back-arc, 5 shelf, 6 the continent", proc(p: ^Point) -> f32 { return f32(world_point(p).setting) }, 0, 5, .Ramp, {0.10, 0.20, 0.50}, {0.95, 0.80, 0.30}},
	.Front     = {"front", " km", "from the arc's volcanic front, where its young volcanoes stand", proc(p: ^Point) -> f32 { return world_point(p).front }, 0, 60, .Ramp, {0.85, 0.20, 0.10}, {0.95, 0.95, 0.90}},
	.Trench    = {"trench", " km", "from the trench where one plate goes down under the other, back on the plate riding over it; under 0, out on the plate going down", proc(p: ^Point) -> f32 { return world_point(p).trench }, -50, 100, .Ramp, {0.10, 0.20, 0.50}, {0.95, 0.95, 0.90}},
	.Track     = {"track", " km", "from the line the plate has carried the hotspot's islands along, on the plate going down; 10,000 elsewhere", proc(p: ^Point) -> f32 { return world_point(p).track }, 0, 40, .Ramp, {1.00, 0.60, 0.10}, {0.95, 0.95, 0.90}},
	.Age       = {"age", " Myr", "since the land was made: a young volcano's on the arc's front, as long as the plate has carried it on the hotspot's track, else the crust's", proc(p: ^Point) -> f32 { return world_point(p).age }, -1, 2.3, .Log, {0.95, 0.40, 0.10}, {0.20, 0.20, 0.45}},
	.Rising    = {"rising", " mm/yr", "the crust rises, fastest on the forearc's outer ridge; under 0 it sinks, into the trench or cooling off the hotspot", proc(p: ^Point) -> f32 { return world_point(p).rising }, -0.5, 2, .Ramp, {0.10, 0.30, 0.75}, {0.95, 0.60, 0.15}},
	.Crust     = {"crust", " km", "of crust under the point: the ocean floor's 6 to 10, an arc's 15 to 25, a continent's 30 and more", proc(p: ^Point) -> f32 { return world_point(p).crust }, 5, 35, .Ramp, {0.10, 0.20, 0.50}, {0.85, 0.55, 0.30}},
	.Offshore  = {"offshore", " km", "out to sea from the coast of land larger than a region; under 0 on it", proc(p: ^Point) -> f32 { return -world_point(p).inland }, 0, 200, .Ramp, {0.85, 0.55, 0.30}, {0.10, 0.20, 0.50}},
	.Across    = {"across", "", "the share of the way back from the trench to the volcanic front, 0 at the trench and 1 at the front, more behind it; 10,000 off a plate riding over a sinking one", proc(p: ^Point) -> f32 { return world_point(p).across }, 0, 1.2, .Ramp, {0.10, 0.20, 0.50}, {0.95, 0.30, 0.20}},
	.Vent      = {"vent", " Myr", "since the volcano whose foot the point lies on began to build; 10,000 on none", proc(p: ^Point) -> f32 { return world_point(p).vent }, 0, 2, .Ramp, {0.85, 0.20, 0.10}, {0.95, 0.95, 0.90}},
	.Depth     = {"depth", " m", "of the sea over the floor the plates shape: a trench, a forearc ridge, the arc's platform, a trough, a shelf rising to the continent's coast, and the swell over the hotspot; 0 on the continent", proc(p: ^Point) -> f32 { return world_point(p).depth }, 0, 7000, .Ramp, {0.60, 0.80, 0.90}, {0.05, 0.10, 0.30}},
	.Height    = {"height", " m", "of the ground over the sea", proc(p: ^Point) -> f32 { return p.h }, 0, 400, .Ramp, {0.95, 0.95, 0.90}, {0.35, 0.20, 0.10}},
	.Steepness = {"steepness", "", "rise over run of the ground in blocks, ledges and all", proc(p: ^Point) -> f32 { return p.steep }, 0, 1.5, .Ramp, {0.95, 0.95, 0.90}, {0.65, 0.05, 0.05}},
	.Gravel    = {"gravel", "", "1 on a bar or bed where a river lays gravel", proc(p: ^Point) -> f32 { return 1 if p.cover == .Gravel else 0 }, 0, 1, .Ramp, {0.95, 0.95, 0.90}, {0.10, 0.30, 0.75}},
	.Fallen    = {"fallen", " m", "depth of rock fallen from the face above", proc(p: ^Point) -> f32 { return p.fallen }, 0, 3, .Ramp, {0.95, 0.95, 0.90}, {0.40, 0.30, 0.25}},
	.Beach     = {"beach", " m", "of sand or stones the waves have laid on the shore (waters_edge, gen.odin)", proc(p: ^Point) -> f32 { return p.laid }, 0, 3, .Ramp, {0.30, 0.55, 0.30}, {0.95, 0.85, 0.50}},
	.Too_Steep = {"too-steep", "", "how much steeper than soil holds, usually a rise over run of 1.3 (52°), less on slopes swept by rockfall", soil_excess, -0.5, 0.5, .Ramp, {0.30, 0.55, 0.30}, {0.55, 0.50, 0.45}},
	.Under_Water = {"under-water", " m", "of a lake's or pond's still water over the ground", proc(p: ^Point) -> f32 { l := lake_near(p.x, p.z); return max(l.level - p.h, 0) if l != nil else 0 }, 0, 5, .Ramp, {0.95, 0.95, 0.90}, {0.10, 0.30, 0.75}},
	.Over_Water = {"over-water", " m", "of the ground over the level of the lake or pond it lies in or beside, or of a slow stream (on ground gentler than 1 in 5) within 8 m, or of the sea where a stream comes into a sheltered bay, or on a flat, of the water in the ground; under 0, the depth of water over it", proc(p: ^Point) -> f32 { return point_over_water(p) }, -1, 3, .Ramp, {0.10, 0.30, 0.75}, {0.95, 0.95, 0.90}},
}

// A window holds where its field is over `lo` and up to `hi`, and fades to nothing `edge`
// beyond. A host's windows multiply; a host with none holds everywhere.
Window :: struct {
	field:        Field,
	lo, hi, edge: f32,
}
ANY :: 1e30   // no limit on that side

score :: #force_inline proc "contextless" (w: Window, v: f32) -> f32 {
	if v > w.lo && v <= w.hi do return 1
	if w.edge <= 0 do return 0
	return max(1 - max(w.lo - v, v - w.hi)/w.edge, 0)
}

// Direct-dispatched field evaluator for hot-path host() loops (exact match to FIELDS[f].at).
field_fast :: #force_inline proc(f: Field, p: ^Point) -> f32 {
	#partial switch f {
	case .Wetness:    return grid_at(land.wet, p)
	case .Slope:      return point_slope(p)
	case .Humped:     return grid_at(land.hump, p)
	case .Inland:     return grid_at(land.inland, p)
	case .Exposure:   return land.exposed[point_cell(p)]
	case .Cold:       return grid_at(land.above, p)
	case .Soil_Depth: return grid_at(land.soil, p)
	case .Volcanic:   return 1 if region.story.drape else 0
	case .Disturbed:
		if !in_slide(p.x, p.z) do return 1e5
		return region.features[landslide.feature].age if abs(grid_at(land.slid, p)) > 0.5 else 1e5
	case .Canopy:     return f32(p.roof - 1)/9 if p.roof > 0 else canopy_at(p.x, p.z)
	case .Warmth:     return point_warmth(p)
	case .Rain:       return point_rain(p)
	case .Seep:       return land.hydro[point_cell(p)].seep
	case .Saturation: return land.hydro[point_cell(p)].saturation
	case .Salinity:   return land.hydro[point_cell(p)].salt
	case .Flood:      return land.hydro[point_cell(p)].flood
	case .Peat_Depth: return land.hydro[point_cell(p)].peat
	case .Alluvium:   return land.hydro[point_cell(p)].deposit
	case .Dryness:    return point_dryness(p)
	case .Beach:      return p.laid
	case .Over_Water: return point_over_water(p)
	case:             return FIELDS[f].at(p)
	}
}

host :: #force_inline proc(windows: []Window, p: ^Point) -> (s: f32) {
	s = 1
	for w in windows {
		s *= score(w, field_fast(w.field, p))
		if s == 0 do return   // the fields after it need not be read
	}
	return
}

// A host at the middle of every land cell, in the order of land.grid.order, worked out in parts.
hosts :: proc(windows: []Window) -> []f32 {
	Hosts :: struct { windows: []Window, s: []f32 }
	h := Hosts{windows, make([]f32, len(land.grid.order), context.temp_allocator)}
	shared(len(h.s), 2048, &h, proc(h: ^Hosts, lo, hi: int) {
		g := land.grid
		for ci, i in g.order[lo:hi] {
			p := Point{x = middle_of(g, int(ci)).x, z = middle_of(g, int(ci)).y, cell = LAND_CELL}
			h.s[lo + i] = host(h.windows, &p)
		}
	})
	return h.s
}

// A window as words, "beach is 0.42 m (how far under ...); it needs over 0", and how far
// into it (or, below zero, short of it) the value lies, in the field's span.
window_words :: proc(w: Window, p: ^Point) -> (words: string, margin: f32) {
	f := FIELDS[w.field]
	v := f.at(p)
	needs := fmt.tprintf("over %.3g", w.lo) if w.hi >= ANY else fmt.tprintf("up to %.3g", w.hi) if w.lo <= -ANY else fmt.tprintf("%.3g to %.3g", w.lo, w.hi)
	margin = min(v - w.lo, w.hi - v)/abs(f.hi - f.lo)
	return fmt.tprintf("%s is %.2f%s (%s), where it needs %s", f.name, v, f.unit, f.from, needs), margin
}

community_hash: [Community_Kind]u32
@(init) community_hashes_init :: proc "contextless" () {
	for row, k in COMMUNITIES do community_hash[k] = fnv.fnv32a(transmute([]u8)row.name)
}

// The weighted race among the plant communities (kinds-and-places.md, D4). Each row scores its
// weight times its best host and draws a number u in 0..1 from smooth noise on the scale of its
// patches, keyed by its name; its key is u to the power one over its score, and the highest key
// wins. A row then wins in proportion to its score, in patches of its own size, and adding a
// row changes only the ground it wins.
race_cached :: proc(p: ^Point, nc: ^[Community_Kind][2]Noise_Cache) -> (first, second: Community_Kind, score: [Community_Kind]f32) {
	best := [2]f32{-1, -1}
	for row, k in COMMUNITIES {
		s := f32(1) if len(row.hosts) == 0 else f32(0)
		for h in row.hosts {
			v := host(h, p)
			if v > s do s = v
			if s >= 1 do break
		}
		score[k] = s
		key: f32
		if s > 0 {
			n := fbm2_cached(&nc[k], p.x, p.z, f64(row.patch), LAND_CELL, seed + community_hash[k]) if nc != nil else fbm(p.x, p.z, f64(row.patch), LAND_CELL, 2, seed + community_hash[k])
			u := clamp(0.5 + n, 0.001, 1)
			ws := row.weight*s
			key = u if ws == 1 else math.pow(u, 1/ws)
		}
		if key > best[0] do first, second, best = k, first, {key, best[0]}
		else if key > best[1] do second, best[1] = k, key
	}
	return
}

// Fast exact winner-only race for plants_init (p.cell == LAND_CELL, p.land_c already cached).
// Reads grid fields directly and skips slide & wetland communities when impossible.
race_first :: proc(p: ^Point, nc: ^[Community_Kind][2]Noise_Cache) -> (first: Community_Kind) {
	eval_key :: #force_inline proc(p: ^Point, nc: ^[Community_Kind][2]Noise_Cache, k: Community_Kind, s: f32) -> f32 {
		if s <= 0 do return 0
		row := COMMUNITIES[k]
		n := fbm2_cached(&nc[k], p.x, p.z, f64(row.patch), LAND_CELL, seed + community_hash[k])
		u := clamp(0.5 + n, 0.001, 1)
		ws := row.weight*s
		return u if ws == 1 else math.pow(u, 1/ws)
	}
	c := p.land_c
	slope := land.slope[c]
	above := land.above[c]
	hump := land.hump[c]
	wet := land.wet[c]
	soil := land.soil[c]
	exposed := land.exposed[c]
	inland := land.inland[c]
	hd := land.hydro[c]

	best := f32(-1)
	// .Valley: ({Cold <= 3 e=3, Slope <= 0.2 e=0.1} | {Humped <= -8 e=4, Wetness >= 0.35 e=0.1})
	{
		s := f32(0)
		if above < 6 && slope < 0.3 {
			s0 := score({.Cold, -ANY, 3, 3}, above)
			if s0 > 0 do s = s0*score({.Slope, -ANY, 0.2, 0.1}, slope)
		}
		if s < 1 && hump < -4 && wet > 0.25 {
			s1 := score({.Humped, -ANY, -8, 4}, hump)
			if s1 > 0 {
				v := s1*score({.Wetness, 0.35, ANY, 0.1}, wet)
				if v > s do s = v
			}
		}
		key := eval_key(p, nc, .Valley, s)
		if key > best do first, best = .Valley, key
	}
	// .Slope: holds everywhere with s = 1, weight = 1
	{
		key := eval_key(p, nc, .Slope, 1)
		if key > best do first, best = .Slope, key
	}
	// .Ridge: ({Humped >= 4 e=3, Wetness <= 0.25 e=0.1, Dryness >= 0.35 e=0.12} | {Soil_Depth <= 0.5 e=0.25, Dryness >= 0.35 e=0.12})
	{
		s := f32(0)
		if hump > 1 && wet < 0.35 {
			s0 := score({.Humped, 4, ANY, 3}, hump)
			if s0 > 0 {
				s0 *= score({.Wetness, -ANY, 0.25, 0.1}, wet)
				if s0 > 0 do s = s0*score({.Dryness, 0.35, ANY, 0.12}, point_dryness(p))
			}
		}
		if s < 1 && soil < 0.75 {
			s1 := score({.Soil_Depth, -ANY, 0.5, 0.25}, soil)
			if s1 > 0 {
				v := s1*score({.Dryness, 0.35, ANY, 0.12}, point_dryness(p))
				if v > s do s = v
			}
		}
		if key := eval_key(p, nc, .Ridge, s); key > best do first, best = .Ridge, key
	}
	// .Windy: Exposure >= 0.8 e=0.08
	if exposed > 0.72 {
		s := score({.Exposure, 0.8, ANY, 0.08}, exposed)
		if key := eval_key(p, nc, .Windy, s); key > best do first, best = .Windy, key
	}
	// .Coast: Inland <= 50 e=40, Cold <= 12 e=8
	if inland < 90 && above < 20 {
		s := score({.Inland, -ANY, 50, 40}, inland)
		if s > 0 do s *= score({.Cold, -ANY, 12, 8}, above)
		if key := eval_key(p, nc, .Coast, s); key > best do first, best = .Coast, key
	}
	// .Fresh, .Alder, .Young: all require Disturbed <= 900 (only inside slide where |slid| > 0.5)
	if in_slide(p.x, p.z) && abs(land.slid[c]) > 0.5 {
		dist := region.features[landslide.feature].age
		if dist < 60 {
			if key := eval_key(p, nc, .Fresh, score({.Disturbed, -ANY, 30, 30}, dist)); key > best do first, best = .Fresh, key
		}
		if dist < 300 {
			if key := eval_key(p, nc, .Alder, score({.Disturbed, -ANY, 120, 180}, dist)); key > best do first, best = .Alder, key
		}
		if dist < 900 {
			if key := eval_key(p, nc, .Young, score({.Disturbed, -ANY, 400, 500}, dist)); key > best do first, best = .Young, key
		}
	}
	// Wetlands: .Marsh, .Swamp, .Fen, .Bog, .Tidal
	if hd.saturation > 0.13 || hd.flood > 0.01 || hd.seep > 0.18 || hd.peat > 0.4 || hd.salt > 0.08 {
		for k in ([5]Community_Kind{.Marsh, .Swamp, .Fen, .Bog, .Tidal}) {
			s := host(COMMUNITIES[k].hosts[0], p)
			if key := eval_key(p, nc, k, s); key > best do first, best = k, key
		}
	}
	return
}

race :: proc(p: ^Point) -> (first, second: Community_Kind, score: [Community_Kind]f32) {
	return race_cached(p, nil)
}

// A host's windows as words, the nearest its edge first, and how far into it (or, below zero,
// short of it) the point lies.
edges :: proc(windows: []Window, p: ^Point) -> (near: [2]string, by: f32) {
	m := [2]f32{ANY, ANY}
	for w in windows {
		words, margin := window_words(w, p)
		if margin < m[0] do near, m = {words, near[0]}, {margin, m[0]}
		else if margin < m[1] do near[1], m[1] = words, margin
	}
	return near, m[0]
}

// What the ground is at a point in the world and why, as `--why=x,z` prints it.
why_at :: proc(wx, wz: f64) {
	x, z := math.floor(wx) - f64(region.origin.x) + 0.5, math.floor(wz) - f64(region.origin.y) + 0.5
	p := point_at(x, z, 1)
	fmt.printfln("at %.0f, %.0f: ground %.1f m over the sea, %.0f° steep, falling toward %.0f°, wetness %.2f", wx, wz, p.h, math.to_degrees(math.atan(p.steep)), FIELDS[.Facing].at(&p), FIELDS[.Wetness].at(&p))
	win := surface_row(&p)
	_, m, plants := surface_at(x, z, 1)
	r := SURFACES[win]
	fmt.printf("the ground is %s%s: %s", r.name, fmt.tprintf(" (%v)", m) if r.brings == .Air || plants != nil else "", r.why)
	if len(r.host) == 0 do fmt.print(", wherever no row before it holds")
	near, _ := edges(r.host, &p)
	for n, i in near do if n != "" do fmt.print(";" if i > 0 else ". Here", n)
	fmt.println(".")
	for after in SURFACES[win + 1:] do if host(after.host, &p) > 0 {
		fmt.printfln("were it not, it would be %s: %s", after.name, after.why)
		break
	}
	// The nearest miss: of the rows that do not hold, the one whose worst window is nearest to
	// holding, if within the field's span. A field at its very limit, as no gravel or no fallen
	// rock, is absent rather than near.
	miss, miss_words, miss_by := -1, "", f32(-1)
	for row, i in SURFACES do if i != win {
		worst, by := edges(row.host, &p)
		if by < 0 && by > miss_by do miss, miss_words, miss_by = i, worst[0], by
	}
	if miss >= 0 do fmt.printfln("nearest miss: %s, ruled out because %s", SURFACES[miss].name, miss_words)

	// The plants: the race on the cell this point reads, its runner-up, and what held that back.
	k, cell := community_at(x, z, 1)
	q := Point{x = (f64(cell%land.n) + 0.5)*LAND_CELL - region.size/2, z = (f64(cell/land.n) + 0.5)*LAND_CELL - region.size/2, cell = LAND_CELL}
	first, second, score := race(&q)
	explain :: proc(k: Community_Kind, q: ^Point) -> (near: [2]string, by: f32) {
		by = -ANY
		for h in COMMUNITIES[k].hosts do if words, b := edges(h, q); b > by do near, by = words, b
		return
	}
	c := COMMUNITIES[k]
	site := "slope forest" if k == .Slope && land.flora[cell] != 0 else c.name
	fmt.printf("the plants are %s%s: %s", site, "" if plants != nil else ", though none grow on this spot", c.why)
	if k != first do fmt.printf(" (at the edge of %s, which won this cell)", COMMUNITIES[first].name)
	if near, _ := explain(first, &q); near[0] != "" do fmt.printf(". Here %s", near[0])
	held, _ := explain(second, &q)
	fmt.printfln(". Second in the race, %s: %s", COMMUNITIES[second].name, fmt.tprintf("held back because %s", held[0]) if score[second] < 1 else
		fmt.tprintf("it holds here as well (%.2f to %.2f by weight and host) and lost the draw", COMMUNITIES[second].weight*score[second], COMMUNITIES[first].weight*score[first]))
	fmt.printf("trees take %.0f%% of the places in the canopy:", 100*c.density)
	for share, s in wood_at(k, cell).trees do if share > 0 do fmt.printf(" %s %.0f%%", SPECIES[s].name, 100*share)
	if i := land.flora[cell]; i != 0 {
		f := FLORAS[i]
		near, _ := edges(f.host, &q)
		fmt.printf(" (%s where %s)", f.name, near[0])
		for share, s in f.trees do if share > 0 && land.mix[i].trees[s] == 0 do fmt.printf(". No %s crossed the strait", SPECIES[s].name)
	}

	// The stand: how old it is and what set that, and the tree nearest the point.
	age := land.age[land_cell(x, z)]
	spacing, tall, old := stand(age)
	if abs(land.slid[land_cell(x, z)]) > 0.5 && age == region.features[landslide.feature].age do fmt.printf("\nthe stand is %s years old: the slide laid its ground bare", years(age))
	else do fmt.printf("\nthe stand is about %s years old: a typhoon threw its canopy then, as one does about once in %s years on ground as open to the wind as this", years(max(age, 1)), years(math.lerp(STANDS.interval[0], STANDS.interval[1], FIELDS[.Exposure].at(&p))))
	fmt.printf(". Its canopy trees stand about %.0f m apart and have %.0f%% of their full height", spacing, 100*tall)
	gap, fall, ago := gap_at(x, z, old, age)
	if gap do fmt.printf("; here is a gap where the canopy fell toward %.0f° about %.0f years ago", math.mod(math.to_degrees(math.atan2(fall.x, -fall.y)) + 360, 360), ago)
	trees := make([dynamic]Tree, context.temp_allocator)
	trees_in(i32(x) - 12, i32(z) - 12, i32(x) + 12, i32(z) + 12, &trees, true)
	t, by := Tree{}, f32(1e9)
	for o in trees do if d := math.hypot(f32(o.x) + 0.5 - f32(x), f32(o.z) + 0.5 - f32(z)); d < by do t, by = o, d
	FORMS := [Tree_Form]string{.Canopy = "in the canopy: no stronger tree stands within reach of its crown", .Between = "between the canopy trees, smaller, with a stronger one beside it", .Under = "under a taller one", .Dead = "standing dead", .Fallen = "fallen, with a stump at its root", .Stump = "broken to a stump"}
	if by < 1e9 && t.form == .Stump do fmt.printf(".\nOnly a stump of %s remains %.0f m away at %d, %d", SPECIES[t.kind].name, by, t.x + region.origin.x, t.z + region.origin.y)
	else if by < 1e9 do fmt.printf(".\nThe nearest tree, %.0f m off at %d, %d, is a %s %d m %s, %s", by, t.x + region.origin.x, t.z + region.origin.y, SPECIES[t.kind].name, t.height, "long" if t.form == .Fallen else "tall", "young growth in the gap" if t.opened > 0 && (t.form == .Under || t.form == .Between) else FORMS[t.form])
	if by < 1e9 && t.opened > 0 {
		fmt.printf(", in an opening %.0f years old", t.opened)
		if t.form == .Fallen do fmt.printf(" with %.0f%% of the fallen wood's estimated lifetime spent", t.decay*100)
	}
	row, depth := soil_at(&p)
	soil := SOILS[row]
	fmt.println()
	plant_words(&p, m, plants)
	fmt.printf("the potential soil is %s, %.1f m deep (%s), %s", soil.name, depth, FIELDS[.Soil_Depth].from, soil.why)
	if !is(m, COVERS) do fmt.print(". No soil cover here")
	else if depth > 0 {
		// As in block_below, the last of two soil blocks is the foot.
		// Only a deeper profile leaves room for the middle layer.
		fmt.printf(". Under the cover, %v", soil.top)
		if depth > 2 do fmt.printf(", then %v", soil.sub)
		if depth > 1 do fmt.printf(", ending in %v", soil.foot)
		if soil.stones > 0 do fmt.print(", with scattered stones")
	}
	fmt.println(".")
	climate_words(&p)
	if i := land_cell(x, z); !land.grid.sea[i] {
		run, deep, air := yield_at(&p)
		fmt.printf("of the rain here, %.0f mm a year returns to the air, %.0f soaks into the rock and %.0f runs downhill.", air, deep, run)
		if q := stream_flow(i); q > 0 do fmt.printfln(" The first channel or lake below receives %.2f litres a second on average.", 1000*q)
		else do fmt.println(" No flowing channel on the way down.")
		h := land.hydro[i]
		fmt.printfln("The rock stores up to %.0f mm locally in the wet season. Of %.3f L/s passing underground, %.3f returns here. The dry half of the year carries %.3f L/s on the surface through this cell.", h.store, 1000*h.through, 1000*h.base, 1000*h.low)
		if h.flood > 0 || h.saturation > 0.1 || h.deposit > 0.01 do fmt.printfln("On the 16 m grid, seasonal flood %.2f m, estimated root saturation %.0f%% of the year, spring influence %.2f, tidal influence %.2f. Recent alluvium %.2f m (%.0f%% gravel), accumulated peat %.2f m.", h.flood, 100*h.saturation, h.seep, h.salt, h.deposit, 100*h.coarse, h.peat)
	}
	feature_words(x, z, p.h)
	hollow_words(x, z)
	stack_words(x, z)
	rock_words(x, z, f64(p.h))
	story_words()
	trail_words(x, z)
	named_words(x, z)
	creature_words(x, z)
	arrivals_why()
	plates_words()
}
