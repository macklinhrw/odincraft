package main

import "core:fmt"
import fnv "core:hash"
import "core:math"
import "core:time"

// Soil and the plant communities, as ordered catalogues over the land's fields: the first row whose
// host holds wins. The communities compete for ground in a race (race, fields.odin); plants_init runs
// it once the land is formed. See docs/foundations/vegetation.md.

// What the soil is, as an ordered catalogue over the land's fields: the first row whose host
// holds. A row gives the block under the cover, the blocks below it, and the last block before
// the rock, and how many of them are stones broken from the bed beneath. How deep the soil lies
// is a field of its own (`soil-depth`, land_local).
Soil :: struct {
	name, why:       string,
	top, sub, foot:  Mat,
	stones:          f32,
	host:            []Window,
	colour:          [3]f32,   // on the map
}

SOILS := [?]Soil{
	{"abandoned bed", "fine sediment covers the gravel of an earlier bend", .Silt, .Silt, .Gravel, 0, {{.Former, 0.25, ANY, 0}}, {0.12, 0.21, 0.42}},
	{"peat", "waterlogged ground preserves roots and litter between floods", .Peat, .Peat, .Peat, 0, {{.Peat_Depth, 0.4, ANY, 0}}, {0.37, 0.18, 0.09}},
	{"estuarine mudflat", "sheltered continental tidewater drops dark silt over flat bays and deltas", .Mudflat, .Silt, .Sand, 0, {{.Continental, 0.5, ANY, 0}, {.Salinity, 0.12, ANY, 0}, {.Wave_Exposure, -ANY, 0.35, 0}, {.Slope, -ANY, 0.04, 0}}, {0.26, 0.24, 0.20}},
	{"tidal silt", "salt water reaches this sheltered flat and leaves mud as it ebbs", .Silt, .Silt, .Sand, 0, {{.Salinity, 0.12, ANY, 0}, {.Slope, -ANY, 0.05, 0}}, {0.21, 0.61, 0.66}},
	{"overbank silt", "floods spread fine sediment above a bed of coarser grains", .Silt, .Silt, .Gravel, 0, {{.Alluvium, 0.035, ANY, 0}, {.Flood, 0, ANY, 0}}, {0.66, 0.55, 0.30}},
	{"river silt", "floods lay silt over the gravel of old bars", .Silt, .Silt, .Gravel, 0, {{.Cold, -ANY, 2.5, 0}, {.Slope, -ANY, 0.15, 0}}, {0.35, 0.35, 0.40}},
	{"shore sand", "the wind blows sand in off the beach", .Sand, .Sand, .Sand, 0, {{.Inland, -ANY, 120, 0}, {.Cold, -ANY, 10, 0}}, {0.95, 0.85, 0.55}},
	{"stony wash", "soil creeping down a steep slope carries stones broken from the beds", .Loam, .Dirt, .Dirt, 0.35, {{.Slope, 0.65, ANY, 0}}, {0.60, 0.55, 0.50}},
	{"ash soil", "ash and cinders weather into a black soil full of humus", .Ash, .Ash, .Dirt, 0.1, {{.Volcanic, 0.5, ANY, 0}}, {0.22, 0.18, 0.17}},
	// Red and yellow soils form today only in Japan's subtropical islands, the Ryukyus; the warm-temperate
	// belt has yellow-brown and brown forest soils, and red clay there is a relic of warmer times (Britannica,
	// "Japan: Soils"; Matsui 1964). Kira's subtropical line, a warmth of 180, stands for it.
	{"red soil", "long rain in a subtropical warmth leaches old dry ground to a red clay", .Loam, .Red_Clay, .Red_Clay, 0, {{.Humped, 3, ANY, 0}, {.Wetness, -ANY, 0.3, 0}, {.Warmth, 180, ANY, 0}}, {0.85, 0.40, 0.22}},
	{"alkali playa crust", "evaporation concentrates pale salts and fine silt on flat arid basin floors", .Alkali_Flat, .Silt, .Sand, 0, {{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.20, 0}, {.Slope, -ANY, 0.02, 0}}, {0.84, 0.80, 0.70}},
	{"red desert earth", "iron-rich sand and clay weather into terracotta soil under an arid sky", .Red_Earth, .Red_Clay, .Red_Clay, 0.12, {{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.24, 0}}, {0.72, 0.36, 0.22}},
	{"steppe loam", "dry grass roots bind pale windblown loess and stony steppe earth", .Steppe_Earth, .Dirt, .Dirt, 0.10, {{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.68, 0}}, {0.66, 0.56, 0.36}},
	{"alpine tundra turf", "cold slows decay, leaving dark peaty heath over frost-shattered stone", .Tundra_Heath, .Peat, .Dirt, 0.25, {{.Continental, 0.5, ANY, 0}, {.Warmth, -ANY, 28, 0}}, {0.42, 0.36, 0.26}},
	{"brown forest soil", "fallen leaves rot into loam over the weathered rock", .Loam, .Dirt, .Dirt, 0, {}, {0.42, 0.34, 0.26}},
}

Soil_Hints :: struct {
	any_peat:         bool,
	any_salt:         bool,
	any_alluv:        bool,
	maybe_above25:    bool,
	maybe_shore_sand: bool,
	maybe_red_soil:   bool,
}

soil_row_hints :: #force_inline proc(p: ^Point, sh: Soil_Hints) -> int {
	if p.former > 0.25 do return 0
	if sh.any_peat || sh.any_salt || sh.any_alluv {
		h := land.hydro[point_cell(p)]
		if sh.any_peat && h.peat > 0.4 do return 1
		if sh.any_salt && h.salt > 0.12 && point_slope(p) <= 0.05 do return 2
		if sh.any_alluv && h.deposit > 0.035 && h.flood > 0 do return 3
	}
	slope := point_slope(p)
	if sh.maybe_above25 && slope <= 0.15 && grid_le(land.above, p, 2.5) do return 4
	if sh.maybe_shore_sand && grid_le(land.inland, p, 120) && grid_le(land.above, p, 10) do return 5
	if slope > 0.65 do return 6
	if region.story.drape do return 7
	if sh.maybe_red_soil && grid_gt(land.hump, p, 3) && grid_le(land.wet, p, 0.3) && point_warmth(p) > 180 do return 8
	return 9
}

soil_row :: proc(p: ^Point) -> int {
	if p.former > 0.25 do return 0
	h := land.hydro[point_cell(p)]
	if h.peat > 0.4 do return 1
	if h.salt > 0.12 && point_slope(p) <= 0.05 do return 2
	if h.deposit > 0.035 && h.flood > 0 do return 3
	slope := point_slope(p)
	if slope <= 0.15 && grid_le(land.above, p, 2.5) do return 4
	if grid_le(land.inland, p, 120) && grid_le(land.above, p, 10) do return 5
	if slope > 0.65 do return 6
	if region.story.drape do return 7
	if grid_gt(land.hump, p, 3) && grid_le(land.wet, p, 0.3) && point_warmth(p) > 180 do return 8
	return 9
}

soil_at :: proc(p: ^Point) -> (row: int, depth: f32) {
	row = soil_row(p)
	if row == 0 do return 0, 2
	if row == 1 do return 1, land.hydro[point_cell(p)].peat
	return row, grid_at(land.soil, p)
}

// A species: its bark and leaf blocks, the envelope its crown fills, its height to the crown's
// top and the crown's radius in metres, and how the tree grower (grow) builds it: stems from
// the ground, which fork into limbs or keep a leader the limbs leave in tiers, each limb carrying
// a lobe of leaves at its end. See docs/interesting-world/notes/real-vegetation.md and
// woods-up-close.md for the reference forms.
Tree_Kind :: enum u8 { Tabu, Shii, Camellia, Hisakaki, Pine, Scrub, Alder, Birch, Fir, Tree_Fern }
Species :: struct {
	name:           string,
	bark, leaf:     Mat,
	crown:          enum u8 { Broad, Dome, Oval, Flat, Bush, Spire, Fronds },   // the envelope, which far crowns draw
	height, radius: [2]i32,
	stems:          [2]i32,   // stems from the ground
	fork:           f32,      // share of the height where a stem gives out into its limbs, or where a leader's first tier leaves it
	leader:         bool,     // the stem goes on to the top and the limbs leave it in tiers, nearly level
	limbs:          [2]i32,   // limbs on each stem
	reach:          f32,      // how far out a limb carries its lobe, as a share of the crown's radius
	lobe:           f32,      // the lobe's radius, as a share of the crown's radius
	squash:         f32,      // its depth over its width
	lean:           f32,      // how far the crown moves toward the open, as a share of the height
	wind:           f32,      // how far it bends downwind and is cut back on the windward side, fully exposed
	crook:          f32,      // metres a stem wanders from straight
}

SPECIES := [Tree_Kind]Species{
	// Machilus: a stout trunk forking into heavy spreading limbs under a broad dark dome
	.Tabu     = {"tabu", .Wood, .Leaves, .Broad, {14, 20}, {5, 5}, {1, 1}, 0.3, false, {3, 5}, 0.75, 0.5, 0.8, 0.06, 0.05, 0.2},
	// Castanopsis: a short thick bole forking low into great ascending limbs, a dense crown of rounded lumps
	.Shii     = {"shii", .Shii_Bark, .Shii_Leaves, .Dome, {13, 19}, {3, 5}, {1, 1}, 0.3, false, {3, 5}, 0.55, 0.55, 0.8, 0.06, 0.05, 0.2},
	// much-branched from low down, a dense dark oval. In blocks every tree stands on one stem: two or
	// three a block apart read as a wall, so the species that grow in clumps fork low instead
	.Camellia = {"camellia", .Grey_Bark, .Camellia_Leaves, .Oval, {5, 9}, {2, 2}, {1, 1}, 0.35, false, {2, 3}, 0.35, 0.65, 1.2, 0.05, 0, 0.2},
	// Eurya: a thin stem with level spreading branches and an open, uneven crown
	.Hisakaki = {"hisakaki", .Grey_Bark, .Hisakaki_Leaves, .Broad, {4, 8}, {2, 3}, {1, 1}, 0.4, false, {2, 3}, 0.8, 0.45, 0.9, 0.08, 0.15, 0.3},
	// a crooked bare trunk to the top, with a few long level limbs carrying flat plates of needles
	.Pine     = {"black pine", .Pine_Bark, .Pine_Needles, .Flat, {10, 15}, {3, 5}, {1, 1}, 0.6, true, {2, 4}, 0.8, 0.55, 0.3, 0.1, 0.2, 0.5},
	// tobira and other bushes, rounded from the ground up, cut into a wedge by the wind
	.Scrub    = {"scrub", .Wood, .Scrub_Leaves, .Bush, {1, 3}, {1, 2}, {1, 1}, 0, false, {0, 0}, 0, 1, 1, 0, 0.6, 0},
	// Alnus sieboldiana: a sinuous grey stem forking low, spreading limbs, a rounded crown
	.Alder    = {"alder", .Grey_Bark, .Alder_Leaves, .Dome, {6, 10}, {2, 3}, {1, 1}, 0.35, false, {2, 3}, 0.6, 0.55, 0.8, 0.1, 0.1, 0.4},
	// The cool mixed forest and the sheltered subtropical understory. These
	// share the existing bark and leaf blocks, but have their own silhouettes.
	.Birch = {"birch", .Grey_Bark, .Birch_Leaves, .Oval, {9, 15}, {3, 4}, {1, 1}, 0.42, false, {3, 5}, 0.58, 0.47, 1.2, 0.09, 0.14, 0.45},
	.Fir = {"fir", .Pine_Bark, .Pine_Needles, .Spire, {13, 20}, {3, 4}, {1, 1}, 0.28, true, {10, 15}, 0.7, 0.53, 0.75, 0.025, 0.04, 0.1},
	.Tree_Fern = {"tree fern", .Wood, .Scrub_Leaves, .Fronds, {5, 9}, {2, 3}, {1, 1}, 0.8, false, {6, 9}, 1, 0, 0, 0.08, 0.1, 0.15},
}

// The plant communities, which compete for ground in a race (race, fields.odin). A row brings
// how thickly trees stand (the share of 6 m squares with one), how many of those squares have a
// bush under the trees as well, the species in their shares, what covers the ground between
// them, and its colour on the map.
Community_Kind :: enum u8 {
	Valley, Slope, Ridge, Windy, Coast, Fresh, Alder, Young, Marsh, Swamp, Fen, Bog, Tidal,
	// Continental mainland communities (gated by .Continental so offshore islands stay bit-identical)
	Alpine_Snow, Glacier, Tundra, Boreal, Badlands, Desert, Sage, Steppe, Savanna, Delta_Marsh,
}
Community :: struct {
	name, why:       string,
	weight, patch:   f32,          // its weight in the race, and the size of its patches, metres
	hosts:           [][]Window,   // it takes the best of them; with none it holds everywhere
	density, bushes: f32,
	trees:           Shares,
	cover:           Mat,
	colour:          [3]f32,
}

COMMUNITIES := [Community_Kind]Community{
	.Valley = {"valley forest", "deep moist soil on valley floors and in hollows supports tall trees", 4, 150,
		{{{.Cold, -ANY, 3, 3}, {.Slope, -ANY, 0.2, 0.1}}, {{.Humped, -ANY, -8, 4}, {.Wetness, 0.35, ANY, 0.1}}}, 0.7, 0.08, #partial Shares{.Tabu = 0.8, .Shii = 0.2}, .Grass, {0.45, 0.85, 0.30}},
	.Slope = {"laurel forest", "wood closes over the slopes wherever nothing else does better", 1, 400,
		{}, 0.85, 0.1, #partial Shares{.Tabu = 0.15, .Shii = 0.7, .Camellia = 0.15}, .Litter, {0.10, 0.42, 0.16}},
	// A hump or thin soil is dry where the rain is not so much for the warmth that it stays moist: where
	// the year's warmth could draw under a third of the rain (dryness), about 3,000 to 4,500 mm a year at
	// 17 °C, a crest carries the slope's forest, as the windward ridges of Yakushima's wet east do (a
	// guess at where; climate.odin).
	.Ridge = {"ridge wood", "a low wood holds dry humps and thin soil over rock", 3, 250,
		{{{.Humped, 4, ANY, 3}, {.Wetness, -ANY, 0.25, 0.1}, {.Dryness, 0.35, ANY, 0.12}}, {{.Soil_Depth, -ANY, 0.5, 0.25}, {.Dryness, 0.35, ANY, 0.12}}}, 0.6, 0.1, #partial Shares{.Shii = 0.1, .Camellia = 0.1, .Hisakaki = 0.6, .Pine = 0.2}, .Litter, {0.20, 0.55, 0.60}},
	.Windy = {"susuki grass and scrub", "sea wind and salt keep the trees out: tall grass, dwarf bamboo and wind-cut bushes", 4, 200,
		{{{.Exposure, 0.8, ANY, 0.08}}}, 0.35, 0, #partial Shares{.Hisakaki = 0.1, .Pine = 0.05, .Scrub = 0.85}, .Susuki, {0.80, 0.80, 0.45}},
	.Coast = {"coast strand", "salt and blown sand behind the shore: black pine and tobira scrub over dune grass", 5, 150,
		{{{.Inland, -ANY, 50, 40}, {.Cold, -ANY, 12, 8}}}, 0.3, 0, #partial Shares{.Pine = 0.55, .Scrub = 0.45}, .Dune, {0.95, 0.85, 0.45}},
	// Raw ground a slide laid bare is taken first by susuki, then by alder, then by a young wood
	// of tabu, and the old forest of shii is back after some eight centuries (Miyakejima's lava
	// flows of known age; interesting-world/notes/real-vegetation.md).
	.Fresh = {"susuki on raw ground", "susuki grass is first onto rock and rubble a slide laid bare", 40, 60,
		{{{.Disturbed, -ANY, 30, 30}}}, 0.04, 0, #partial Shares{.Scrub = 1}, .Susuki, {1.00, 0.55, 0.55}},
	.Alder = {"alder scrub", "alders follow the grass onto raw ground and shade it for the forest to return", 12, 80,
		{{{.Disturbed, -ANY, 120, 180}}}, 0.6, 0.1, #partial Shares{.Scrub = 0.2, .Alder = 0.8}, .Susuki, {0.80, 1.00, 0.30}},
	.Young = {"young wood", "the returning trees grow up through the alders, a darker and lower wood than the old forest round it", 8, 100,
		{{{.Disturbed, -ANY, 400, 500}}}, 0.8, 0.12, #partial Shares{.Tabu = 0.45, .Camellia = 0.1, .Hisakaki = 0.25, .Alder = 0.2}, .Litter, {0.30, 0.65, 0.55}},
	// Wet habitats share the same competition as the upland communities.
	// Root saturation, overbank floods, seepage and salt are independent.
	.Marsh = {"reed marsh", "reeds and sedges take persistently wet flats with little salt", 35, 85,
		{{{.Saturation, 0.62, ANY, 0.12}, {.Slope, -ANY, 0.035, 0.01}, {.Salinity, -ANY, 0.12, 0.04}, {.Seep, -ANY, 0.25, 0.05}, {.Peat_Depth, -ANY, 0.4, 0.1}}},
		0.03, 0, #partial Shares{.Alder = 1}, .Susuki, {0.81, 0.73, 0.33}},
	.Swamp = {"flooded alder wood", "floods reach the flat but recede long enough for alders to root", 36, 100,
		{{{.Flood, 0.05, 1.6, 0.04}, {.Saturation, 0.23, 0.7, 0.10}, {.Slope, -ANY, 0.08, 0.02}, {.Salinity, -ANY, 0.1, 0.04}}},
		0.54, 0.06, #partial Shares{.Alder = 0.9, .Scrub = 0.1}, .Litter, {0.08, 0.55, 0.44}},
	.Fen = {"spring fen", "mineral water seeps onto a wet slope and feeds sedges", 55, 55,
		{{{.Seep, 0.22, ANY, 0.04}, {.Saturation, 0.3, ANY, 0.07}, {.Slope, -ANY, 0.105, 0.02}, {.Salinity, -ANY, 0.12, 0.04}}},
		0.08, 0, #partial Shares{.Alder = 1}, .Grass, {0.54, 0.85, 0.58}},
	.Bog = {"rain-fed bog", "slow drainage holds rain above the river and peat builds as roots die", 70, 85,
		{{{.Peat_Depth, 0.4, ANY, 0}, {.Seep, -ANY, 0.05, 0}, {.Flood, -ANY, 0.01, 0}, {.Salinity, -ANY, 0.01, 0}, {.Inland, 48, ANY, 0}}},
		0.03, 0, #partial Shares{.Scrub = 1}, .Susuki, {0.70, 0.42, 0.22}},
	.Tidal = {"tidal marsh", "high tide reaches this low flat along a path from the open sea", 50, 90,
		{{{.Salinity, 0.12, ANY, 0.04}, {.Slope, -ANY, 0.05, 0.02}, {.Surf, -ANY, 0.3, 0.1}}},
		0, 0, #partial Shares{.Scrub = 1}, .Susuki, {0.24, 0.74, 0.79}},
	// Continental mainland communities: driven by UNEP Aridity (P/PET), Kira warmth, slope aspect (.Sunlight),
	// glacial scour, and coastal wave shelter so 1 m walkable tiles match the 3D continental look seamlessly.
	.Glacier = {"alpine glacier", "compacted blue-grey ice fills high cold glacial cirques and troughs", 260, 120,
		{{{.Continental, 0.5, ANY, 0}, {.Glacial, 0.34, ANY, 0.08}, {.Temperature, -ANY, 0.2, 0.8}, {.Slope, -ANY, 0.38, 0.08}}},
		0, 0, #partial Shares{.Scrub = 1}, .Glacier_Ice, {0.72, 0.86, 0.96}},
	.Alpine_Snow = {"permanent snowfield", "year-round snow holds on high cold peaks and shaded alpine hollows", 220, 120,
		{{{.Continental, 0.5, ANY, 0}, {.Warmth, -ANY, 10, 3}},
		 {{.Continental, 0.5, ANY, 0}, {.Temperature, -ANY, -2.0, 0.8}},
		 {{.Continental, 0.5, ANY, 0}, {.Temperature, -ANY, -0.5, 0.8}, {.Sunlight, -ANY, 0.92, 0.06}}},
		0, 0, #partial Shares{.Scrub = 1}, .Snow, {0.94, 0.96, 0.99}},
	.Tundra = {"alpine tundra", "above the treeline only rusty heather, lichen and low cushions survive", 95, 160,
		{{{.Continental, 0.5, ANY, 0}, {.Warmth, -ANY, 24, 4}}},
		0.03, 0, #partial Shares{.Scrub = 0.7, .Fir = 0.3}, .Tundra_Heath, {0.58, 0.50, 0.38}},
	.Boreal = {"boreal conifer wood", "dark spruce and fir spires hold cool highlands and northern flanks", 34, 240,
		{{{.Continental, 0.5, ANY, 0}, {.Warmth, 22, 52, 6}, {.Aridity, 0.52, ANY, 0.12}}},
		0.70, 0.06, #partial Shares{.Fir = 0.64, .Pine = 0.22, .Birch = 0.14}, .Tundra_Heath, {0.16, 0.30, 0.24}},
	.Badlands = {"red-rock badlands", "arid rain shadow strips slopes to terracotta earth and bare rock", 95, 180,
		{{{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.19, 0.04}, {.Slope, 0.045, ANY, 0.02}, {.Wetness, -ANY, 0.55, 0.12}}},
		0.01, 0, #partial Shares{.Scrub = 1}, .Red_Earth, {0.72, 0.40, 0.26}},
	.Desert = {"arid desert", "scarce rain leaves dusty steppe earth, sand and sparse desert scrub", 85, 220,
		{{{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.19, 0.04}, {.Wetness, -ANY, 0.52, 0.12}}},
		0.01, 0, #partial Shares{.Scrub = 1}, .Steppe_Earth, {0.84, 0.72, 0.48}},
	.Sage = {"sage shrubland", "silvery sagebrush and dry scrub hold semi-arid interiors and hot sun slopes", 60, 190,
		{{{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.34, 0.06}, {.Wetness, -ANY, 0.58, 0.12}},
		 {{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.46, 0.08}, {.Sunlight, 1.03, ANY, 0.05}, {.Wetness, -ANY, 0.48, 0.10}}},
		0.10, 0, #partial Shares{.Scrub = 0.72, .Pine = 0.28}, .Sage_Scrub, {0.56, 0.54, 0.38}},
	.Steppe = {"dry steppe grassland", "golden-ochre tussock grass sweeps across dry rain-shadow plains and valleys", 48, 260,
		{{{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.62, 0.10}, {.Wetness, -ANY, 0.58, 0.12}},
		 {{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.76, 0.10}, {.Slope, -ANY, 0.05, 0.02}, {.Wetness, -ANY, 0.48, 0.10}}},
		0.06, 0, #partial Shares{.Pine = 0.50, .Scrub = 0.50}, .Dry_Grass, {0.76, 0.66, 0.34}},
	.Savanna = {"savanna woodland", "open olive and pine groves scatter over warm golden grass on dry slopes", 34, 240,
		{{{.Continental, 0.5, ANY, 0}, {.Aridity, 0.36, 0.80, 0.10}, {.Warmth, 85, ANY, 12}, {.Wetness, -ANY, 0.62, 0.12}},
		 {{.Continental, 0.5, ANY, 0}, {.Aridity, -ANY, 0.92, 0.10}, {.Sunlight, 1.04, ANY, 0.05}, {.Wetness, -ANY, 0.52, 0.10}}},
		0.28, 0.03, #partial Shares{.Hisakaki = 0.46, .Pine = 0.32, .Scrub = 0.22}, .Dry_Grass, {0.62, 0.60, 0.30}},
	.Delta_Marsh = {"delta reed marsh", "sheltered river mouths and low coastal flats carry bronze reedbeds over silt", 65, 110,
		{{{.Continental, 0.5, ANY, 0}, {.Inland, -ANY, 2200, 400}, {.Wave_Exposure, -ANY, 0.46, 0.10}, {.Slope, -ANY, 0.03, 0.01}, {.Saturation, 0.38, ANY, 0.12}}},
		0.12, 0, #partial Shares{.Alder = 0.82, .Scrub = 0.18}, .Marsh_Reeds, {0.46, 0.52, 0.30}},
}
WETLANDS :: bit_set[Community_Kind]{.Marsh, .Swamp, .Fen, .Bog, .Tidal, .Delta_Marsh}

Shares :: [Tree_Kind]f32
Mix :: struct {
	trees:  Shares,
	radius: f32,   // mean crown radius, for the canopy seen from far off
}
mix_of :: proc "contextless" (shares: Shares) -> (m: Mix) {
	m.trees = shares
	for share, s in shares do m.radius += share*f32(SPECIES[s].radius[0] + SPECIES[s].radius[1])/2
	return
}
local_mix: [Community_Kind]Mix
@(init) crowns_init :: proc "contextless" () {
	for com, k in COMMUNITIES do local_mix[k] = mix_of(com.trees)
}

// Keep the site (marsh, ridge, recovering wood, ...) even where the trees
// change. The first matching row replaces its usual mix. The same land cell
// supplies the near trees, far crowns, shade, place names and --why.
Flora :: struct {
	name: string,
	within: bit_set[Community_Kind],
	host: []Window,
	trees: Shares,
	colour: [3]f32,
}
FLORAS := [?]Flora{
	{"local mix", {}, {}, {}, {0.45, 0.48, 0.40}},
	{"high birch scrub", FORESTS, {{.Warmth, -ANY, 45, 4}}, #partial Shares{.Birch = 0.45, .Scrub = 0.55}, {0.8, 0.8, 0.4}},
	{"cool ridge", {.Ridge, .Young}, {{.Warmth, -ANY, 85, 6}}, #partial Shares{.Birch = 0.6, .Fir = 0.15, .Scrub = 0.25}, {0.75, 0.62, 0.22}},
	{"cool mixed wood", {.Valley, .Slope}, {{.Warmth, -ANY, 85, 6}}, #partial Shares{.Birch = 0.55, .Fir = 0.45}, {0.22, 0.56, 0.75}},
	{"dry thicket", FORESTS, {{.Dryness, 1, ANY, 0.08}}, #partial Shares{.Hisakaki = 0.45, .Scrub = 0.55}, {0.85, 0.62, 0.35}},
	{"subtropical ravine", {.Valley, .Slope}, {{.Warmth, 180, ANY, 6}, {.Wetness, 0.32, ANY, 0.12}, {.Exposure, -ANY, 0.55, 0.15}}, #partial Shares{.Tabu = 0.35, .Shii = 0.30, .Tree_Fern = 0.35}, {0.12, 0.60, 0.25}},
	{"southern evergreen wood", {.Valley, .Slope, .Young}, {{.Warmth, 180, ANY, 6}}, #partial Shares{.Tabu = 0.30, .Shii = 0.55, .Hisakaki = 0.15}, {0.50, 0.78, 0.25}},
	{"wet shoulder", {.Slope, .Ridge}, {{.Dryness, -ANY, 0.25, 0.035}, {.Exposure, 0.45, ANY, 0.12}, {.Humped, 0, ANY, 4}}, #partial Shares{.Shii = 0.35, .Hisakaki = 0.45, .Camellia = 0.20}, {0.25, 0.72, 0.63}},
	{"rain-soaked wood", {.Slope, .Ridge}, {{.Dryness, -ANY, 0.25, 0.035}}, #partial Shares{.Shii = 0.60, .Tabu = 0.25, .Camellia = 0.15}, {0.05, 0.55, 0.52}},
}

// A failed crossing leaves room for the trees that reached the island.
// Where no canopy species reached it the low scrub remains.
island_mix :: proc(shares: Shares, missing: bit_set[Tree_Kind]) -> Mix {
	left, total := shares, f32(0)
	for &v, s in left {
		if s in missing do v = 0
		total += v
	}
	if total == 0 do left[.Scrub] = 1
	else do for &v in left do v /= total
	return mix_of(left)
}

wood_at :: #force_inline proc(k: Community_Kind, c: int) -> Mix {
	if f := land.flora[c]; f != 0 do return land.mix[f]
	return local_mix[k]
}

// Biome-matched canopy leaf material for 1 m tree growth: offshore islands keep SPECIES[kind].leaf
// untouched, while continental trees use true-color dark boreal conifers, deep broadleaf canopies,
// and dusty olive leaves in dry savanna/steppe/sage biomes.
species_leaf :: proc(kind: Tree_Kind, x, z: i32) -> Mat {
	if region == nil || !region.on_continent do return SPECIES[kind].leaf
	#partial switch kind {
	case .Fir:  return .Conifer_Needles
	case .Tabu: return .Deep_Canopy
	case .Hisakaki, .Scrub:
		if len(land.community) > 0 {
			c := land_cell(f64(x) + 0.5, f64(z) + 0.5)
			if land.community[c] != 255 {
				k := Community_Kind(land.community[c])
				if k == .Savanna || k == .Steppe || k == .Sage || k == .Desert || k == .Badlands do return .Olive_Leaves
			}
		}
	}
	return SPECIES[kind].leaf
}

flora_at :: proc(p: ^Point, k: Community_Kind, draw: f32) -> u8 {
	for f, i in FLORAS do if k in f.within && host(f.host, p) > draw do return u8(i)
	return 0
}

// Fast community kind lookup when only the kind (not the dithered cell index) is needed:
// if every land cell within the ±24 m noise reach has the same community, skip both 2-octave fbm calls.
community_kind_cached :: proc(x, z, cell: f64, nc: ^[2][2]Noise_Cache = nil) -> Community_Kind {
	n := land.n
	half := region.size/2
	ix0 := clamp(int((x - 24 + half)/LAND_CELL), 0, n - 1)
	ix1 := clamp(int((x + 24 + half)/LAND_CELL), 0, n - 1)
	iz0 := clamp(int((z - 24 + half)/LAND_CELL), 0, n - 1)
	iz1 := clamp(int((z + 24 + half)/LAND_CELL), 0, n - 1)
	k0 := land.community[iz0*n + ix0]
	if k0 != 255 {
		same := true
		outer: for iz in iz0..=iz1 {
			row := iz*n
			for ix in ix0..=ix1 do if land.community[row + ix] != k0 {
				same = false
				break outer
			}
		}
		if same do return Community_Kind(k0)
	}
	nx := fbm2_cached(&nc[0], x, z, 40, cell, seed + 600) if nc != nil else fbm(x, z, 40, cell, 2, seed + 600)
	nz := fbm2_cached(&nc[1], x, z, 40, cell, seed + 601) if nc != nil else fbm(x, z, 40, cell, 2, seed + 601)
	c := land_cell(x + 24*f64(nx), z + 24*f64(nz))
	if land.community[c] == 255 do c = land_cell(x, z)
	return Community_Kind(land.community[c]) if land.community[c] != 255 else .Coast
}

community_kind_at :: proc(x, z, cell: f64) -> Community_Kind {
	return community_kind_cached(x, z, cell, nil)
}

// World-space plant community race for continental tiles (zero tile-border seams).
// Suppresses humid-island upland winners on arid/alpine mainland cells while preserving riparian
// valley gallery woods right along rivers and wet hollows even across steppe and desert interiors.
race_world :: proc(p: ^Point) -> (first, second: Community_Kind, score: [Community_Kind]f32) {
	wx, wz := p.x + f64(region.origin.x), p.z + f64(region.origin.y)
	ai := FIELDS[.Aridity].at(p)
	wi := FIELDS[.Warmth].at(p)
	wet := FIELDS[.Wetness].at(p)
	cold := FIELDS[.Cold].at(p)
	// Riparian gallery corridor boost: riverbanks and wet hollows sustain green woods inside drylands.
	riparian := max(smoothstep(5.0, 0.5, cold)*smoothstep(0.25, 0.03, FIELDS[.Slope].at(p)), smoothstep(0.45, 0.78, wet))
	dry_suppress := smoothstep(0.42, 0.78, ai + 0.45*riparian)
	cold_suppress := smoothstep(18, 32, wi)

	best := [2]f32{-1, -1}
	for row, k in COMMUNITIES {
		score[k] = 1 if len(row.hosts) == 0 else 0
		for h in row.hosts do score[k] = max(score[k], host(h, p))
		// Keep default humid-island woodland rows from winning over dry steppe/desert or alpine snow/tundra.
		#partial switch k {
		case .Slope, .Ridge, .Young, .Alder, .Fresh:
			score[k] *= dry_suppress*cold_suppress
		case .Valley:
			// Valley gallery forest survives in drylands right beside rivers/hollows, fades on arid uplands.
			score[k] *= max(dry_suppress, 0.85*riparian)*cold_suppress
		case .Windy:
			score[k] *= smoothstep(0.32, 0.65, ai)*cold_suppress
		case .Coast:
			// Only sandy moderate-wave coasts get coast strand; sheltered mudflats/deltas and wave cliffs yield.
			we := FIELDS[.Wave_Exposure].at(p)
			score[k] *= smoothstep(0.20, 0.34, we)*(1 - smoothstep(0.55, 0.72, we))*cold_suppress
		}
		u := clamp(0.5 + fbm(wx, wz, f64(row.patch), LAND_CELL, 2, world_seed + fnv.fnv32a(transmute([]u8)row.name)), 0.001, 1)
		key := math.pow(u, 1/(row.weight*score[k])) if score[k] > 0 else 0
		if key > best[0] do first, second, best = k, first, {key, best[0]}
		else if key > best[1] do second, best[1] = k, key
	}
	return
}

// The community at a point: the race's winner on the land's grid, read a little way off by
// noise, so its edges wander over 10 to 50 m rather than follow the grid. And the cell read.
community_at :: proc(x, z, cell: f64) -> (Community_Kind, int) {
	hx, hz := hash_pos(x, z)
	hs := hash_seed()
	c := land_cell(x + 24*f64(fbm(hx, hz, 40, cell, 2, hs + 600)), z + 24*f64(fbm(hx, hz, 40, cell, 2, hs + 601)))
	if land.community[c] == 255 do c = land_cell(x, z)
	return Community_Kind(land.community[c]) if land.community[c] != 255 else .Coast, c
}

// Run the race on every land cell once the land is formed, and print each community's share.
plants_init :: proc() {
	started := time.now()
	n := land.n
	land.community = make([]u8, n*n)
	if len(land.age) != n*n do land.age = sparse_make(f32, n*n)
	if len(land.flora) != n*n do land.flora = sparse_make(u8, n*n)
	missing: bit_set[Tree_Kind]
	for sp, s in SPECIES do if dispersal_of(sp.name) >= 0 && !came(sp.name).reached do missing += {s}
	for f, i in FLORAS do if i > 0 do land.mix[i] = island_mix(f.trees, missing)

	// Precompute the island's Voronoi stand tiles and horizontal rain rows once for all workers.
	st := stand_table_make()
	rn := n >> 2
	rain_hrows := make([]f32, rn*n, context.temp_allocator)
	{
		cubic_slope :: #force_inline proc "contextless" (a, b: f32) -> f32 {
			if a*b <= 0 do return 0
			return math.sign(a)*min(abs(a), abs(b), 0.25*abs(a + b))*2
		}
		rd := region.size/f64(rn)
		half := region.size/2
		iu_arr := make([]int, n, context.temp_allocator)
		tu_arr := make([]f32, n, context.temp_allocator)
		for x in 0..<n {
			px := (f64(x) + 0.5)*LAND_CELL - half
			u := (px + half)/rd - 0.5
			iu32, fu := fast_floor_i32(u)
			iu_arr[x], tu_arr[x] = int(iu32), f32(u - fu)
		}
		for r in 0..<rn {
			row := land.rain[r*rn:]
			dst := rain_hrows[r*n:]
			last_iu := min(int)
			a0, a1, a2, a3: f32
			for x in 0..<n {
				iu := iu_arr[x]
				if iu != last_iu {
					last_iu = iu
					p0 := row[clamp(iu - 1, 0, rn - 1)]
					p1 := row[clamp(iu, 0, rn - 1)]
					p2 := row[clamp(iu + 1, 0, rn - 1)]
					p3 := row[clamp(iu + 2, 0, rn - 1)]
					s0, s1, s2 := p1 - p0, p2 - p1, p3 - p2
					m1, m2 := cubic_slope(s0, s1), cubic_slope(s1, s2)
					a0, a1, a2, a3 = p1, m1, 3*s1 - 2*m1 - m2, m1 + m2 - 2*s1
				}
				t := tu_arr[x]
				dst[x] = a0 + t*(a1 + t*(a2 + t*a3))
			}
		}
	}

	Plants_Work :: struct {
		soil:       []u8,
		report:     bool,
		st:         Stand_Table,
		rain_hrows: []f32,
	}
	report := !quiet
	work := Plants_Work{
		soil       = make([]u8, n*n, context.temp_allocator) if report else nil,
		report     = report,
		st         = st,
		rain_hrows = rain_hrows,
	}
	shared(n, rows(n), &work, proc(w: ^Plants_Work, lo, hi: int) {
		cubic_slope :: #force_inline proc "contextless" (a, b: f32) -> f32 {
			if a*b <= 0 do return 0
			return math.sign(a)*min(abs(a), abs(b), 0.25*abs(a + b))*2
		}
		cubic_eval :: #force_inline proc "contextless" (p: [4]f32, t: f32) -> f32 {
			s0, s1, s2 := p[1] - p[0], p[2] - p[1], p[3] - p[2]
			m1, m2 := cubic_slope(s0, s1), cubic_slope(s1, s2)
			return p[1] + t*(m1 + t*(3*s1 - 2*m1 - m2 + t*(m1 + m2 - 2*s1)))
		}
		n := land.n
		rn := n >> 2
		rd := region.size/f64(rn)
		half := region.size/2
		stand_nc: [2][2]Noise_Cache
		noise_cache_init(&stand_nc[0][0]); noise_cache_init(&stand_nc[0][1])
		noise_cache_init(&stand_nc[1][0]); noise_cache_init(&stand_nc[1][1])
		race_nc: [Community_Kind][2]Noise_Cache
		for k in Community_Kind {
			noise_cache_init(&race_nc[k][0])
			noise_cache_init(&race_nc[k][1])
		}
		for y in lo..<hi {
			pz := (f64(y) + 0.5)*LAND_CELL - half
			wf := (pz + half)/rd - 0.5
			iw32, fw := fast_floor_i32(wf)
			iw, tw := int(iw32), f32(wf - fw)
			r0 := clamp(iw - 1, 0, rn - 1)*n
			r1 := clamp(iw, 0, rn - 1)*n
			r2 := clamp(iw + 1, 0, rn - 1)*n
			r3 := clamp(iw + 2, 0, rn - 1)*n
			row_base := y*n
			for x in 0..<n {
				c := row_base + x
				land.community[c] = 255
				if land.grid.sea[c] do continue
				px := (f64(x) + 0.5)*LAND_CELL - half
				rain_v := cubic_eval({w.rain_hrows[r0 + x], w.rain_hrows[r1 + x], w.rain_hrows[r2 + x], w.rain_hrows[r3 + x]}, tw)
				p := Point{
					x        = px,
					z        = pz,
					cell     = LAND_CELL,
					land_c   = c,
					rain_val = rain_v,
					cached   = {.Cell, .Rain},
				}
				k := race_first(&p, &race_nc)
				land.community[c] = u8(k)
				if fl := flora_at(&p, k, hash01(i32(x), i32(y), seed + 602)); fl != 0 do land.flora[c] = fl
				land.age[c] = stand_draw_fast(&w.st, px, pz, c, &stand_nc)
				if w.report do w.soil[c] = u8(soil_row(&p))
			}
		}
	})
	if !report {
		for ci in land.grid.order do land.flora_count[land.flora[ci]] += 1
		return
	}
	count, soils, ages := [Community_Kind]int{}, [len(SOILS)]int{}, [3]int{}
	for ci in land.grid.order {
		c := int(ci)
		ages[0 if land.age[c] < 50 else 1 if land.age[c] < 200 else 2] += 1
		count[Community_Kind(land.community[c])] += 1
		land.flora_count[land.flora[c]] += 1
		soils[work.soil[c]] += 1
	}
	fmt.printf("plants in %.0f ms:", time.duration_milliseconds(time.since(started)))
	for k, i in count do fmt.printf(" %s %.2f%% (%d)", COMMUNITIES[i].name, 100*f32(k)/f32(len(land.grid.order)), k)
	fmt.print("; woods by climate:")
	for cells, i in land.flora_count do if i > 0 && cells > 0 do fmt.printf(" %s %d cells", FLORAS[i].name, cells)
	fmt.print("; soil:")
	for k, i in soils do fmt.printf(" %s %.2f%%", SOILS[i].name, 100*f32(k)/f32(len(land.grid.order)))
	fmt.printfln("; stands: young (under 50 years) %.0f%%, middle %.0f%%, old (200 and more) %.0f%%", 100*f32(ages[0])/f32(len(land.grid.order)), 100*f32(ages[1])/f32(len(land.grid.order)), 100*f32(ages[2])/f32(len(land.grid.order)))
}

tile_plants_init :: proc() {
	started := time.now()
	n := land.n
	land.community, land.age = make([]u8, n*n), make([]f32, n*n)
	land.flora = make([]u8, n*n)
	missing: bit_set[Tree_Kind]
	for sp, s in SPECIES do if dispersal_of(sp.name) >= 0 && !came(sp.name).reached do missing += {s}
	for f, i in FLORAS do if i > 0 do land.mix[i] = island_mix(f.trees, missing)
	soil := make([]u8, n*n, context.temp_allocator)   // each cell's row in SOILS
	shared(n, rows(n), &soil, proc(soil: ^[]u8, lo, hi: int) {
		n := land.n
		hs := hash_seed()
		for c in lo*n..<hi*n {
			land.community[c] = 255
			if land.grid.sea[c] do continue
			p := Point{x = (f64(c%n) + 0.5)*LAND_CELL - region.size/2, z = (f64(c/n) + 0.5)*LAND_CELL - region.size/2, cell = LAND_CELL}
			k, _, _ := race_world(&p)
			land.community[c] = u8(k)
			gx, gz := grid_world_cell(land.grid, c)
			land.flora[c] = flora_at(&p, k, hash01(gx, gz, hs + 602))
			land.age[c] = stand_draw(p.x, p.z, c)
			row, _ := soil_at(&p)
			soil[c] = u8(row)
		}
	})
	count, soils, ages := [Community_Kind]int{}, [len(SOILS)]int{}, [3]int{}
	for c in 0..<n*n do if !land.grid.sea[c] {
		ages[0 if land.age[c] < 50 else 1 if land.age[c] < 200 else 2] += 1
		count[Community_Kind(land.community[c])] += 1
		land.flora_count[land.flora[c]] += 1
		soils[soil[c]] += 1
	}
	fmt.printf("plants in %.0f ms:", time.duration_milliseconds(time.since(started)))
	for k, i in count do fmt.printf(" %s %.2f%% (%d)", COMMUNITIES[i].name, 100*f32(k)/f32(len(land.grid.order)), k)
	fmt.print("; woods by climate:")
	for cells, i in land.flora_count do if i > 0 && cells > 0 do fmt.printf(" %s %d cells", FLORAS[i].name, cells)
	fmt.print("; soil:")
	for k, i in soils do fmt.printf(" %s %.2f%%", SOILS[i].name, 100*f32(k)/f32(len(land.grid.order)))
	fmt.printfln("; stands: young (under 50 years) %.0f%%, middle %.0f%%, old (200 and more) %.0f%%", 100*f32(ages[0])/f32(len(land.grid.order)), 100*f32(ages[1])/f32(len(land.grid.order)), 100*f32(ages[2])/f32(len(land.grid.order)))
}
