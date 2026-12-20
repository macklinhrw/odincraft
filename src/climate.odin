package main

import "core:fmt"
import "core:math"
import "core:math/linalg"

// Climate per island (docs/foundations/climate.md; step 25). Each island has a base climate from the
// latitude its climate follows and the sea round it: the year's mean temperature at the sea's level,
// how far the months swing from it, and the rain that falls on the sea round it. The land then makes
// its own: the air cools with height, and rain falls heavier on high ground and on ground rising into
// the wind, and lighter in the lee. Zones are named over those fields as rows.
//
// The known world's 1,000 km stand for about thirty degrees of latitude (the owner, 2026-11-16): the
// plates keep the Earth's true geometry, and the latitude a place's climate follows is stretched about
// three times from the start's own. The start's climate is at its true latitude, so the islands round
// it keep their true place and only the far known world is stretched. The sun follows the same
// latitude, so the sky and what grows under it never disagree (climate.md, D2).
CLIMATE_DEGREES :: 30   // of latitude, that the known world's 1,000 km stand for

// The island's base climate (Region.climate), worked out before it is formed from its record alone.
Climate :: struct {
	mean:     f32,   // °C, the year's mean in the air at the sea's level
	swing:    f32,   // °C from the year's mean to the warmest month's mean, and down to the coldest's
	rain:     f32,   // mm a year that falls on the sea round the island
	offshore: f32,   // km to land larger than a region, which makes the year swing wider
	truly:    f32,   // degrees north the island truly stands at; its climate's latitude is Region.latitude
}

// Fitted to the 1991-2020 normals of 24 Japanese island stations from 24 to 45° N (JMA), each taken to
// the sea's level by LAPSE: the year's mean falls 0.84 °C for each degree north, within 0.55 °C (root
// mean square) of them all and 1.2 °C of the worst, Hachijōjima, which the Kuroshio warms. South of 22°
// it holds at 27 °C, as the tropical Pacific's islands do (from memory). How far the months swing grows
// northward and near land larger than a region, whose winter reaches out over the sea: within 0.64 °C of
// the same stations, the worst Minamitorishima, 1,800 km from any such land, at 3.3 °C against 4.9.
// Izuhara on Tsushima, 50 km from Korea, swings 10.4. Kira's warmth index from these is within 15 of
// every station's own (docs/interesting-world/notes/real-climate.md).
LAPSE :: 0.0065   // °C a metre up (US Standard Atmosphere 1976; Unzendake at 678 m is 0.68 °C a 100 m under Nagasaki, and Fuji's summit 0.60)
sea_mean  :: proc(latitude: f32) -> f32 { return min(20.5 - 0.84*(abs(latitude) - 30), 27.2) }
sea_swing :: proc(latitude, offshore: f32) -> f32 { return max(6.6 + 0.29*(abs(latitude) - 30) + 2.2*math.exp(-offshore/150), 1) }

// The rain that falls on the sea, by latitude, from island stations on low ground or with the island's
// own lift taken out (JMA's 1991-2020 normals; the lift as RAIN_RISE and RAIN_LEE give it on GSI's
// elevation model of the island): between rows, as far as the one to the other.
Rain_Row :: struct { latitude, rain: f32 }
RAINS := [?]Rain_Row{
	{24, 1900},   // Ishigaki 2,096 mm, Naha 2,161, Minamidaitō 1,639
	{28, 1900},   // Kikaijima 1,893 and Okinoerabu 1,857, low islands of reef
	{31, 2400},   // Tanegashima, 280 m high: 2,532 on the coast, 2,400 over the sea round it
	{34, 2400},   // round Hachijōjima 2,800, Miyakejima 2,700, Ōshima 3,200, Tsushima 1,800 with each island's lift taken out; Niijima's coast 2,225
	{36, 1750},   // Saigō on Oki 1,816
	{39, 1450},   // Tobishima, 68 m high, 1,429
	{42, 950},    // Okushiri's coast 920
	{45, 900},    // Rishiri's coast 916, Wakkanai 1,109
}
sea_rain :: proc(latitude: f32) -> f32 {
	l := abs(latitude)
	if l <= RAINS[0].latitude do return RAINS[0].rain
	for r, i in RAINS[1:] do if l <= r.latitude {
		was := RAINS[i]
		return math.lerp(was.rain, r.rain, (l - was.latitude)/(r.latitude - was.latitude))
	}
	return RAINS[len(RAINS) - 1].rain
}

// Rain over the land: the sea's, more by RAIN_RISE for each km of height up to RAIN_TOP, and by RAIN_LEE
// for each km the ground stands over the ground upwind, which counts less the further off it lies, as
// e to the minus its distance over RAIN_FALL; under it, the lee, less; never under RAIN_LEAST of the
// sea's. It is the upslope model of orographic rain whose cloud is carried on and falls out over a few
// kilometres (Smith 1979; Smith and Barstad 2004), with one wind. Fitted on GSI's elevation model of the
// four islands with more than one station (JMA's normals), the wind from each island's best bearing; the
// fit is as good from 1.5 to 3 a km over 2 to 5 km, and the middle was taken:
//   Tanegashima, 280 m high: 2,532 mm on its coast, 3,138 at 150 m and 2,989 at 234 m, within 6%
//   Yakushima: its west lowland 2,980 mm (2,400 to 3,600, RIHN's Yakushima page), its east 4,840 (4,200
//   to 5,500), over 1,000 m 10,800 (6,000 to 10,000); Koseda 4,616 (4,652) and Onoaida 3,425 (3,399)
//   Ōshima: Motomachi 2,762 (2,859), Kitanoyama 2,202 (2,127)
//   Tsushima's north tip (Waniura 1,435 against Izuhara's 2,303) it does not give: its relief is not why.
// Tanegashima, Nagasaki under Unzendake (1,895 mm at 27 m, 2,927 at 678) and Yakushima's heights each
// give rain about doubling by 1,000 m. Rain at a point at the 64 m grid (land.rain).
RAIN_RISE  :: 1.0     // the sea's rain more for each km of height,
RAIN_TOP   :: 1000    // up to this height, m (Yakushima's wettest gauges stand at 1,000 to 1,400 m)
RAIN_LEE   :: 1.5     // the sea's rain more for each km the ground stands over the ground upwind
RAIN_FALL  :: 5000    // m over which the ground upwind counts, falling away as e^(-d/RAIN_FALL)
RAIN_LEAST :: 0.3

// The latitude a point in the world's climate follows: the start's own, and north of it the true
// distance in latitude stretched so the known world's 1,000 km span CLIMATE_DEGREES.
climate_latitude :: proc(x, z: f64) -> (climate, truly: f32) {
	at := known_point(x, z)
	truly = math.to_degrees(math.asin(linalg.normalize(known.centre + (at.x*known.east - at.y*known.north)/PLANET).z))
	return world_frame.latitude + (truly - world_frame.latitude)*CLIMATE_DEGREES/math.to_degrees(f32(1000/PLANET)), truly
}

// The island's base climate, at its middle.
climate_init :: proc(is: Island) {
	o := [2]f64{f64(is.origin.x), f64(is.origin.y)}
	c := &region.climate
	latitude, truly := climate_latitude(o.x, o.y)
	region.latitude, c.truly = f64(latitude), truly
	c.offshore = max(-world_at(o.x, o.y).inland, 0)
	c.mean, c.swing, c.rain = sea_mean(latitude), sea_swing(latitude, c.offshore), sea_rain(latitude)
}

// Kira's warmth index from a year's mean and swing: the sum over the months of each month's mean above
// 5 °C, the months a cosine through the year. Japan's forests follow it (Kira 1977): evergreen broadleaf
// from 85 to 180 °C·months, subtropical over 180, beech from 45 to 85, fir and spruce from 15 to 45.
MONTHS :: [12]f32{0.966, 0.707, 0.259, -0.259, -0.707, -0.966, -0.966, -0.707, -0.259, 0.259, 0.707, 0.966}   // cos((k + 0.5)·30°), each month's share of the swing
warmth :: proc(mean, swing: f32) -> (w: f32) {
	for c in MONTHS do w += max(mean + swing*c - 5, 0)
	return
}

// Holdridge's potential evapotranspiration ratio: 58.93 mm a year for each degree of the year's
// biotemperature (the months' means held between 0 and 30 °C, averaged), over the rain (Holdridge 1967).
// Chichijima's 23.4 °C and 1,296 mm make 1.06, a dry forest, as its scrub is; Tobishima's 12.8 °C and
// 1,429 mm 0.53, moist; Yakushima's east lowland, 19.6 °C and about 4,800 mm, 0.24, a rain forest.
dryness :: proc(mean, swing, rain: f32) -> f32 {
	bio: f32
	for c in MONTHS do bio += clamp(mean + swing*c, 0, 30)/12
	return 58.93*bio/max(rain, 1)
}

// The year's mean at the ground's height at a point, which the sea's level stands in for at sea.
temperature_at :: proc(p: ^Point) -> f32 {
	if region.on_continent {
		wx, wz := p.x + f64(region.origin.x), p.z + f64(region.origin.y)
		at := known_point(wx, wz)
		lat, _ := climate_latitude_km(at.x, at.y)
		return sea_mean(lat) - LAPSE*max(grid_at(land.z[0], p), 0)
	}
	return region.climate.mean - LAPSE*max(grid_at(land.z[0], p), 0)
}

rain_at :: proc(p: ^Point) -> f32 { return land_at(land.rain, land.n >> 2, p.x, p.z) }

// Rain at each cell of the 64 m grid, and its mean over the land.
land_rain :: proc() {
	n := land.n >> 2
	delete(land.rain)
	land.rain = make([]f32, n*n)
	Sweep :: struct { n: int, wind: [2]f32, weights: []f32 }
	bearing := math.to_radians(f32(region.shape.swell))
	s := Sweep{n = n, wind = {math.sin(bearing), -math.cos(bearing)}, weights = make([]f32, int(3*RAIN_FALL/64) + 1, context.temp_allocator)}   // toward where the wind comes from
	for &w, k in s.weights do w = math.exp(-f32(k)*64/RAIN_FALL)
	shared(n, rows(n), &s, proc(s: ^Sweep, lo, hi: int) {
		n, z := s.n, land.z[2]
		if region.on_continent {
			// Macro advective rain (with full 1,000 km rain shadow), refined locally for sub-512 m relief.
			// Upwind samples past the tile rim read the continuous Macro continent, never open sea.
			for c in lo*n..<hi*n {
				cx, cy := c%n, c/n
				lx, lz := (f64(cx) + 0.5)*64 - region.size/2, (f64(cy) + 0.5)*64 - region.size/2
				wx, wz := lx + f64(region.origin.x), lz + f64(region.origin.y)
				at := known_point(wx, wz)
				base := continent_bilerp(continent_world.rain, at.x, at.y)
				macro_h := max(continent_height_at(wx, wz), 0)
				h := max(z[c], 0)
				// Short-range (~2 km) local ridge/valley modulation relative to the smooth Macro envelope.
				up_local, up_macro, all: f32
				steps := min(len(s.weights), 32)
				for k in 0..<steps {
					w := s.weights[k]
					fi, fj := int(math.floor(f32(cx) + 0.5 + s.wind.x*f32(k))), int(math.floor(f32(cy) + 0.5 + s.wind.y*f32(k)))
					uw := wx + f64(s.wind.x*f32(k)*64)
					uz := wz + f64(s.wind.y*f32(k)*64)
					mh := max(continent_height_at(uw, uz), 0)
					lh := max(z[fj*n + fi], 0) if (fi >= 0 && fj >= 0 && fi < n && fj < n) else mh
					up_local += w*lh
					up_macro += w*mh
					all += w
				}
				dh := (h - up_local/all) - (macro_h - up_macro/all)
				lift_mod := 1 + clamp(0.4*(h - macro_h)/1000 + 0.8*dh/1000, -0.25, 0.35)
				land.rain[c] = max(base*lift_mod, 40)
			}
			return
		}
		for c in lo*n..<hi*n {
			up, all: f32
			for w, k in s.weights {
				i, j := int(math.floor(f32(c%n) + 0.5 + s.wind.x*f32(k))), int(math.floor(f32(c/n) + 0.5 + s.wind.y*f32(k)))
				if i >= 0 && j >= 0 && i < n && j < n do up += w*max(z[j*n + i], 0)   // past the region's rim, the open sea
				all += w
			}
			h := max(z[c], 0)
			land.rain[c] = region.climate.rain*max(RAIN_LEAST, 1 + RAIN_RISE*min(h, RAIN_TOP)/1000 + RAIN_LEE*(h - up/all)/1000)
		}
	})
	sum, cells: f32
	for v, c in land.rain do if land.z[2][c] > 0 { sum += v; cells += 1 }
	land.rained = sum/max(cells, 1)
}

// Long-term water balance, mm/year. Komatsu, Maita & Otsuki (2008), 43 Japanese
// forest catchments. A proxy across all cover here, applied before the rock takes
// its share. See docs/interesting-world/notes/natural-processes.md.
water_yield :: proc(rain, temperature, runs: f32) -> (surface, deep, air: f32) {
	air = clamp(376 + 31.4*temperature, 0, rain)
	surface = (rain - air)*runs
	deep = rain - air - surface
	return
}

yield_at :: proc(p: ^Point) -> (surface, deep, air: f32) {
	g, c := land.grid, land_cell(p.x, p.z)
	if g.sea[c] do return
	m := rock_in(g.z[c] - 0.5, grid_under(g, c), ROCK_SIM)
	// The fraction entering temporary storage is a working estimate.
	// Only the sinks used by the erosion model lose most of their yield.
	runs := 1 - SOAKS if is(m, SINKS) else 0.48 if is(m, PASSES) else f32(0.91)
	return water_yield(rain_at(p), temperature_at(p), runs)
}

// The climate zones, as an ordered catalogue over the fields: the first row whose host holds. A zone
// names what grows in it in Japan's islands, which floras will read (step 26).
Zone :: struct {
	name, why: string,
	host:      []Window,
	colour:    [3]f32,   // on the map
}
ZONES := [?]Zone{
	{"subalpine", "too cool for beech: fir and dwarf bamboo, as over about 1,600 m in central Honshu (memory)", {{.Warmth, -ANY, 45, 0}}, {0.55, 0.55, 0.75}},
	{"cool-temperate", "too cool for the evergreen wood: beech and other trees that drop their leaves, as on Okushiri and Rishiri", {{.Warmth, -ANY, 85, 0}}, {0.75, 0.55, 0.20}},
	{"dry evergreen", "too dry for a tall closed wood, the warmth drawing as much water as falls: low evergreen scrub, as on Chichijima", {{.Dryness, 1, ANY, 0}}, {0.90, 0.80, 0.45}},
	{"subtropical", "warm enough all year for the subtropical evergreen wood, tree ferns and banyans, as on Amami and Okinawa", {{.Warmth, 180, ANY, 0}}, {0.85, 0.30, 0.45}},
	{"wet evergreen", "so wet for its warmth that moss hangs from the evergreen wood, Holdridge's rain forest, as on Yakushima's east side and heights", {{.Dryness, -ANY, 0.25, 0}}, {0.05, 0.60, 0.60}},
	{"warm-temperate", "the evergreen wood of shii, tabu and evergreen oaks, as on the Izu islands and Tsushima", {}, {0.25, 0.60, 0.25}},
}
zone_at :: proc(p: ^Point) -> int {
	for z, i in ZONES do if host(z.host, p) > 0 do return i
	return len(ZONES) - 1
}

// The island's climate, as start-up prints it, read on the 64 m grid the rain is worked on.
climate_say :: proc() {
	if quiet do return
	c := region.climate
	n, d := land.n >> 2, f64(region.size)/f64(land.n >> 2)
	shares: [len(ZONES)]f32
	lo, hi, cells := f32(1e9), f32(0), f32(0)
	// The lowlands, under 100 m, on the third of the region toward the wind and the third away from it,
	// as the real islands' stations on opposite coasts are compared.
	sides: [2][dynamic]f32
	sides[0], sides[1] = make([dynamic]f32, context.temp_allocator), make([dynamic]f32, context.temp_allocator)
	bearing := math.to_radians(region.shape.swell)
	for k in 0..<n*n do if h := land.z[2][k]; h > 0 {
		p := Point{x = (f64(k%n) + 0.5)*d - region.size/2, z = (f64(k/n) + 0.5)*d - region.size/2, cell = LAND_CELL}
		shares[zone_at(&p)] += 1
		cells += 1
		r := land.rain[k]
		lo, hi = min(lo, r), max(hi, r)
		if along := p.x*math.sin(bearing) - p.z*math.cos(bearing); h < 100 && abs(along) > region.size/6 do append(&sides[0 if along > 0 else 1], r)
	}
	fmt.printf("climate: of %.1f° N, where the island truly stands at %.1f° N (the known world's 1,000 km stand for %d° of latitude about the start's own); at the sea's level %.1f °C a year, %.1f in the coldest month and %.1f in the warmest (%.0f km off larger land), warmth %.0f; %.0f mm of rain on the sea round it, %.0f to %.0f on the land, %.0f on average; under 100 m %.0f on the third toward the wind from %.0f° and %.0f on the third away from it; zones:",
		region.latitude, c.truly, CLIMATE_DEGREES, c.mean, c.mean - c.swing, c.mean + c.swing, c.offshore, warmth(c.mean, c.swing), c.rain, lo, hi, land.rained, middle(sides[0][:]), region.shape.swell, middle(sides[1][:]))
	for s, i in shares do if s > 0 do fmt.printf(" %s %.0f%%", ZONES[i].name, 100*s/cells)
	fmt.println()
}

// The climate at a point, as --why prints it.
climate_words :: proc(p: ^Point) {
	z := ZONES[zone_at(p)]
	t := temperature_at(p)
	fmt.printfln("the climate: %s, %s; here %.1f °C a year (%.1f in the coldest month, %.1f in the warmest), warmth %.0f, and %.0f mm of rain, the sea's %.0f at %.1f° N and the wind from %.0f°",
		z.name, z.why, t, t - region.climate.swing, t + region.climate.swing, warmth(t, region.climate.swing), rain_at(p), region.climate.rain, region.latitude, region.shape.swell)
}

// ---- Continental climate & biome zones (1,000 km world) -------------------------------------

// Continuous biome zones across the 1,000 km world, extending ZONES with alpine snow/tundra,
// continental dry steppe/arid rain shadows, alluvial wetlands and coastal margins.
Biome_Kind :: enum u8 {
	Ocean,
	Lake,
	Glacier_Snow,
	Alpine_Tundra,
	Subalpine_Boreal,
	Cool_Temperate,
	Temperate_Rainforest,
	Warm_Temperate,
	Subtropical_Forest,
	Dry_Woodland_Steppe,
	Arid_Desert,
	Wetland_Alluvial,
	Coast_Beach,
}

Biome_Info :: struct {
	name:      string,
	colour:    [3]f32,   // biome classification map colour (--overlay=biomes / climate)
	natural:   [3]f32,   // realistic satellite-style surface albedo (--continent default)
}

BIOMES := [Biome_Kind]Biome_Info{
	.Ocean                = {"ocean",                {0.12, 0.28, 0.52}, {0.10, 0.25, 0.45}},
	.Lake                 = {"lake",                 {0.14, 0.46, 0.78}, {0.12, 0.40, 0.68}},
	.Glacier_Snow         = {"alpine snow/ice",      {0.94, 0.96, 0.99}, {0.92, 0.94, 0.97}},
	.Alpine_Tundra        = {"alpine tundra",        {0.66, 0.64, 0.60}, {0.56, 0.54, 0.49}},
	.Subalpine_Boreal     = {"subalpine/boreal",     {0.22, 0.42, 0.36}, {0.24, 0.36, 0.27}},
	.Cool_Temperate       = {"cool temperate wood",  {0.44, 0.62, 0.32}, {0.34, 0.48, 0.26}},
	.Temperate_Rainforest = {"temperate rainforest", {0.06, 0.46, 0.38}, {0.14, 0.36, 0.24}},
	.Warm_Temperate       = {"warm evergreen wood",  {0.24, 0.56, 0.24}, {0.24, 0.44, 0.21}},
	.Subtropical_Forest   = {"subtropical forest",   {0.16, 0.52, 0.16}, {0.19, 0.41, 0.16}},
	.Dry_Woodland_Steppe  = {"dry steppe/scrub",     {0.78, 0.70, 0.40}, {0.62, 0.56, 0.36}},
	.Arid_Desert          = {"arid rain shadow",     {0.88, 0.76, 0.50}, {0.74, 0.64, 0.44}},
	.Wetland_Alluvial     = {"alluvial plain/fen",   {0.42, 0.68, 0.46}, {0.35, 0.52, 0.29}},
	.Coast_Beach          = {"coastal strand",       {0.90, 0.84, 0.62}, {0.72, 0.67, 0.48}},
}

Climate_Point :: struct {
	latitude, truly:     f32,   // stretched climate latitude and true planetary latitude, °N
	mean, sea_mean_temp: f32,   // mean annual temperature at elevation and at sea level, °C
	swing:               f32,   // seasonal half-swing, °C
	rain:                f32,   // annual precipitation with continental rain shadows, mm/yr
	warmth:              f32,   // Kira's warmth index, °C·months
	dryness:             f32,   // Holdridge PET/P ratio
	inland:              f32,   // signed km from ocean (>0 inland, <0 offshore)
	zone:                int,   // row in ZONES
	biome:               Biome_Kind,
}

// Stretched climate latitude at known-world km coordinates (e, s).
climate_latitude_km :: proc(e, s: f32) -> (climate, truly: f32) {
	if !(e == e && s == s) do return world_frame.latitude, world_frame.latitude
	z := clamp(linalg.normalize(known.centre + (e*known.east - s*known.north)/PLANET).z, -1, 1)
	truly = math.to_degrees(math.asin(z))
	return world_frame.latitude + (truly - world_frame.latitude)*CLIMATE_DEGREES/math.to_degrees(f32(1000/PLANET)), truly
}

// Seasonal temperature half-swing (°C), continuous across the coast (inland == 0):
// offshore matches sea_swing; inland grows with distance from the ocean (continentality).
continent_swing :: proc(latitude, inland_km: f32) -> f32 {
	if inland_km <= 0 do return sea_swing(latitude, -inland_km)
	coast := sea_swing(latitude, 0)
	continental := (8.5 + 0.18*max(abs(latitude) - 20, 0))*(1 - math.exp(-inland_km/220))
	return coast + continental
}

// Classify a continental macro point into its Biome_Kind using Kira's warmth index, Holdridge's
// dryness ratio, elevation/slope, alluvial wetness and water bodies.
continent_biome :: proc(h, slope, lake_level, river_flow, sediment, mean, swing, rain, inland_km: f32) -> Biome_Kind {
	if lake_level > h && lake_level > NO_LAKE*0.5 do return .Lake
	if h <= 0 do return .Ocean
	w := warmth(mean, swing)
	d := dryness(mean, swing, rain)
	// High alpine snow/glacier line and treeless tundra.
	if w < 10 || mean < -2.5 do return .Glacier_Snow
	if w < 26 do return .Alpine_Tundra
	// Narrow coastal beaches/dunes on gentle shorelines.
	if h < 12 && inland_km < 1.2 && slope < 0.04 && d > 0.35 do return .Coast_Beach
	// Broad fertile alluvial plains, deltas and riverine wetlands (including major river valleys in dry interiors).
	if ((slope < 0.016 && sediment > 8 && d < 1.55) || (slope < 0.024 && river_flow > 22 && d < 2.2)) && w >= 40 do return .Wetland_Alluvial
	// Arid & semi-arid continental rain shadows (Holdridge dryness ratio).
	if d >= 1.85 do return .Arid_Desert
	if d >= 0.98 do return .Dry_Woodland_Steppe
	// Forest belts by thermal warmth and moisture.
	if w < 50 do return .Subalpine_Boreal
	if w < 85 do return .Cool_Temperate
	if d < 0.32 do return .Temperate_Rainforest
	if w >= 180 do return .Subtropical_Forest
	return .Warm_Temperate
}

// Continuous world-space climate query at game world metres (wx, wz).
// If `elevation` is omitted (< -1e8), reads the formed continent's ground elevation (or Known).
// Thread-safe and read-only once continent_form() has run.
climate_at :: proc(wx, wz: f64, elevation: f32 = -1e9) -> (cp: Climate_Point) {
	at := known_point(wx, wz)
	cp.latitude, cp.truly = climate_latitude_km(at.x, at.y)
	cp.sea_mean_temp = sea_mean(cp.latitude)
	h: f32
	if continent_world.ready {
		s := continent_ground(wx, wz)
		h = s.h if elevation < -1e8 else elevation
		cp.inland = s.inland
		cp.rain = s.rain
		cp.swing = s.swing
		cp.mean = cp.sea_mean_temp - LAPSE*max(h, 0)
		cp.warmth = warmth(cp.mean, cp.swing)
		cp.dryness = dryness(cp.mean, cp.swing, cp.rain)
		cp.biome = continent_biome(h, s.slope, s.lake_level, s.river_flow, s.sediment, cp.mean, cp.swing, cp.rain, cp.inland)
	} else {
		k, inl := known_at(at)
		h = k.h if elevation < -1e8 else elevation
		cp.inland = inl
		cp.swing = continent_swing(cp.latitude, cp.inland)
		cp.mean = cp.sea_mean_temp - LAPSE*max(h, 0)
		cp.rain = sea_rain(cp.latitude)*(1 + RAIN_RISE*min(max(h, 0), RAIN_TOP)/1000)*math.exp(-max(cp.inland, 0)/550)
		cp.warmth = warmth(cp.mean, cp.swing)
		cp.dryness = dryness(cp.mean, cp.swing, cp.rain)
		cp.biome = continent_biome(h, 0.05, NO_LAKE, 0, 0, cp.mean, cp.swing, cp.rain, cp.inland)
	}
	// Map to the nearest island ZONES row for interoperability with existing catalogues.
	switch {
	case cp.warmth < 45:   cp.zone = 0
	case cp.warmth < 85:   cp.zone = 1
	case cp.dryness >= 1:  cp.zone = 2
	case cp.warmth >= 180: cp.zone = 3
	case cp.dryness < 0.25: cp.zone = 4
	case:                  cp.zone = 5
	}
	return
}
