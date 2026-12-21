package main

import "core:fmt"
import "core:slice"
import "base:intrinsics"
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
		return continent_sea_mean(lat) - LAPSE*max(grid_at(land.z[0], p), 0)
	}
	return region.climate.mean - LAPSE*max(grid_at(land.z[0], p), 0)
}

rain_at :: proc(p: ^Point) -> f32 { return land_at(land.rain, land.n >> 2, p.x, p.z) }

// Rain at each cell of the 64 m grid, and its mean over the land.
land_rain :: proc() {
	n := land.n >> 2
	delete(land.rain)
	land.rain = make([]f32, n*n)
	steps := int(3*RAIN_FALL/64) + 1
	// Precompute positive heights and constant integer upwind offsets (fx = x+0.5 has exact integer x).
	z_pos := make([]f32, n*n, context.temp_allocator)
	z_raw := raw_data(land.z[2])
	#no_bounds_check for i in 0..<n*n do z_pos[i] = max(z_raw[i], 0)

	Sweep :: struct {
		n:       int,
		all:     f32,
		weights: []f32,
		di, dj:  []int,
		z_pos:   []f32,
	}
	bearing := math.to_radians(f32(region.shape.swell))
	wind := [2]f32{math.sin(bearing), -math.cos(bearing)}   // toward where the wind comes from
	s := Sweep{
		n       = n,
		weights = make([]f32, steps, context.temp_allocator),
		di      = make([]int, steps, context.temp_allocator),
		dj      = make([]int, steps, context.temp_allocator),
		z_pos   = z_pos,
	}
	for k in 0..<steps {
		w := math.exp(-f32(k)*64/RAIN_FALL)
		s.weights[k] = w
		s.di[k] = int(math.floor(0.5 + wind.x*f32(k)))
		s.dj[k] = int(math.floor(0.5 + wind.y*f32(k)))
		s.all += w
	}
	shared(n, max(n/16, 4), &s, proc(s: ^Sweep, lo, hi: int) {
		n := s.n
		zp := raw_data(s.z_pos)
		rain := raw_data(land.rain)
		weights := s.weights
		di, dj := raw_data(s.di), raw_data(s.dj)
		all := s.all
		base_rain := region.climate.rain
		row_up_buf: [512]f32
		row_up := row_up_buf[:n] if n <= len(row_up_buf) else make([]f32, n, context.temp_allocator)
		#no_bounds_check for y in lo..<hi {
			for x in 0..<n do row_up[x] = 0
			// Accumulate step-by-step across the row in contiguous SIMD lanes while preserving exact k order.
			for w, k in weights {
				j := y + dj[k]
				if j < 0 || j >= n do break
				dx := di[k]
				x0 := max(0, -dx)
				x1 := min(n, n - dx)
				if x0 >= x1 do break
				base_src := j*n + dx
				dst := raw_data(row_up)
				F4 :: #simd[4]f32
				wv := F4{w, w, w, w}
				x := x0
				for ; x + 4 <= x1; x += 4 {
					u := intrinsics.unaligned_load((^F4)(&dst[x]))
					zv := intrinsics.unaligned_load((^F4)(&zp[base_src + x]))
					intrinsics.unaligned_store((^F4)(&dst[x]), u + wv*zv)
				}
				for ; x < x1; x += 1 {
					dst[x] += w*zp[base_src + x]
				}
			}
			row := y*n
			for x in 0..<n {
				c := row + x
				h := zp[c]
				rain[c] = base_rain*max(RAIN_LEAST, 1 + RAIN_RISE*min(h, RAIN_TOP)/1000 + RAIN_LEE*(h - row_up[x]/all)/1000)
			}
		}
	})
	sum, cells: f32
	#no_bounds_check for v, c in land.rain do if land.z[2][c] > 0 { sum += v; cells += 1 }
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
	m := rock_in(g.z[c] - 0.5, cell_under(g, c), ROCK_SIM)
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

// Global Earth zonal sea-level mean annual temperature (°C) along oceanic margins (ERA5):
// unlike Japanese-island `sea_mean()` (-0.84 °C/deg, Kuroshio->Oyashio), global mid-to-high
// latitude coastal margins stay temperate up to 50-55° (Seattle 48°=11.4°C, Dunedin 46°=11.0°C,
// London 51°=11.0°C), preventing artificial sea-level ice caps at 48-55° latitude.
Temp_Row :: struct { latitude, temp: f32 }
CONTINENT_TEMPS := [?]Temp_Row{
	{0,  27.2},   // Equatorial
	{15, 25.8},   // Tropical
	{25, 22.8},   // Subtropical
	{35, 17.6},   // Warm-temperate
	{45, 12.0},   // Mid-latitude maritime (NZ / PNW / N. Patagonia)
	{55,  6.8},   // Cool maritime subpolar (SE Alaska / British Columbia / Scotland)
	{65,  0.8},   // Subarctic
	{75, -6.0},   // Polar
}

continent_sea_mean :: proc(latitude: f32) -> f32 {
	l := abs(latitude)
	if l <= CONTINENT_TEMPS[0].latitude do return CONTINENT_TEMPS[0].temp
	for r, i in CONTINENT_TEMPS[1:] do if l <= r.latitude {
		was := CONTINENT_TEMPS[i]
		return math.lerp(was.temp, r.temp, (l - was.latitude)/(r.latitude - was.latitude))
	}
	return CONTINENT_TEMPS[len(CONTINENT_TEMPS) - 1].temp
}

// Global Earth zonal ocean precipitation (mm/yr) grounded in GPCP/ERA5 climatology:
// captures the tropical ITCZ, the Hadley subtropical high dry belt (18-33 deg), the
// mid-latitude storm-track belt (42-52 deg), and polar drying (>60 deg).
// Island `sea_rain()` above stays untouched so offshore Japanese reference islands never drift.
CONTINENT_RAINS := [?]Rain_Row{
	{0,  2050},   // Equatorial ITCZ
	{10, 1550},   // Outer tropics / trade convergence
	{18,  960},   // Trade-wind transition
	{25,  640},   // Hadley subtropical high dry belt
	{31,  720},   // Subtropical / Mediterranean margin
	{37,  980},   // Warm-temperate transition
	{45, 1280},   // Mid-latitude westerlies storm track (PNW / NZ / S. Chile)
	{53, 1020},   // Cool maritime subpolar
	{63,  580},   // Subarctic drying
	{75,  300},   // Polar dry
}

continent_sea_rain :: proc(latitude: f32) -> f32 {
	l := abs(latitude)
	if l <= CONTINENT_RAINS[0].latitude do return CONTINENT_RAINS[0].rain
	for r, i in CONTINENT_RAINS[1:] do if l <= r.latitude {
		was := CONTINENT_RAINS[i]
		return math.lerp(was.rain, r.rain, (l - was.latitude)/(r.latitude - was.latitude))
	}
	return CONTINENT_RAINS[len(CONTINENT_RAINS) - 1].rain
}

// Continuous biome zones across the 1,000 km world, extending ZONES with true Earth open
// grasslands/steppes, savannas, sage shrublands, red-rock badlands, glaciers, deltas and mudflats.
// All original 13 enum names stay intact for backwards compatibility across afar.odin & continents.odin.
Biome_Kind :: enum u8 {
	Ocean,
	Lake,
	Glacier_Snow,
	Glacier_Ice,
	Alpine_Tundra,
	Subalpine_Boreal,
	Cool_Temperate,
	Temperate_Rainforest,
	Warm_Temperate,
	Subtropical_Forest,
	Temperate_Grassland,
	Savanna_Woodland,
	Dry_Woodland_Steppe,
	Sage_Shrubland,
	Arid_Desert,
	Badlands_Red_Desert,
	Wetland_Alluvial,
	Delta_Marsh,
	Tidal_Mudflat,
	Coast_Beach,
}

Biome_Info :: struct {
	name:    string,
	colour:  [3]f32,   // biome classification map colour (--overlay=biomes / climate)
	natural: [3]f32,   // calibrated true-color Earth satellite surface albedo (Esri / Sentinel-2)
}

BIOMES := [Biome_Kind]Biome_Info{
	.Ocean                = {"ocean",                {0.12, 0.28, 0.52}, {0.09, 0.22, 0.40}},
	.Lake                 = {"lake",                 {0.14, 0.46, 0.78}, {0.10, 0.36, 0.62}},
	.Glacier_Snow         = {"alpine snow",          {0.94, 0.96, 0.99}, {0.91, 0.93, 0.96}},
	.Glacier_Ice          = {"glacier ice",          {0.72, 0.86, 0.96}, {0.74, 0.84, 0.92}},
	.Alpine_Tundra        = {"alpine tundra",        {0.62, 0.56, 0.48}, {0.42, 0.37, 0.30}},
	.Subalpine_Boreal     = {"subalpine/boreal",     {0.18, 0.34, 0.28}, {0.13, 0.22, 0.14}},
	.Cool_Temperate       = {"cool temperate wood",  {0.32, 0.50, 0.26}, {0.18, 0.28, 0.14}},
	.Temperate_Rainforest = {"temperate rainforest", {0.06, 0.38, 0.30}, {0.11, 0.23, 0.12}},
	.Warm_Temperate       = {"warm evergreen wood",  {0.20, 0.46, 0.20}, {0.16, 0.27, 0.13}},
	.Subtropical_Forest   = {"subtropical forest",   {0.14, 0.44, 0.16}, {0.14, 0.26, 0.12}},
	.Temperate_Grassland  = {"grassland/tussock",    {0.74, 0.68, 0.34}, {0.52, 0.46, 0.27}},
	.Savanna_Woodland     = {"savanna woodland",     {0.62, 0.62, 0.30}, {0.42, 0.39, 0.22}},
	.Dry_Woodland_Steppe  = {"dry steppe",           {0.76, 0.64, 0.38}, {0.55, 0.46, 0.30}},
	.Sage_Shrubland       = {"sage shrubland",       {0.58, 0.56, 0.40}, {0.44, 0.41, 0.29}},
	.Arid_Desert          = {"arid desert",          {0.88, 0.76, 0.52}, {0.66, 0.57, 0.42}},
	.Badlands_Red_Desert  = {"red-rock badlands",    {0.76, 0.46, 0.30}, {0.58, 0.38, 0.25}},
	.Wetland_Alluvial     = {"alluvial plain/fen",   {0.38, 0.62, 0.42}, {0.26, 0.36, 0.20}},
	.Delta_Marsh          = {"delta marsh",          {0.44, 0.52, 0.30}, {0.31, 0.36, 0.21}},
	.Tidal_Mudflat        = {"tidal mudflat",        {0.46, 0.44, 0.38}, {0.36, 0.34, 0.29}},
	.Coast_Beach          = {"coastal strand",       {0.88, 0.82, 0.62}, {0.64, 0.58, 0.44}},
}

// Continuous ecological evaluation output (used by continent.odin, afar.odin, and communities.odin).
Biome_Eval :: struct {
	primary:     Biome_Kind,
	secondary:   Biome_Kind,
	blend:       f32,   // 0..0.5 weight of secondary biome across fractal ecotone
	aridity:     f32,   // effective UNEP P/PET aridity index (after aspect/curvature/riparian)
	warmth:      f32,   // effective Kira warmth index
	riparian:    f32,   // 0..1 groundwater/alluvial corridor boost
	snow_frac:   f32,   // 0..1 permanent snow / glacier cover
	canopy:      f32,   // 0..1 natural tree canopy cover fraction
}

Climate_Point :: struct {
	latitude, truly:     f32,   // stretched climate latitude and true planetary latitude, °N
	mean, sea_mean_temp: f32,   // mean annual temperature at elevation and at sea level, °C
	swing:               f32,   // seasonal half-swing, °C
	rain:                f32,   // annual precipitation with continental rain shadows, mm/yr
	warmth:              f32,   // Kira's warmth index, °C·months
	dryness:             f32,   // Holdridge PET/P ratio (kept for island/field compatibility)
	aridity:             f32,   // UNEP P/PET aridity index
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
	continental := (9.0 + 0.20*max(abs(latitude) - 18, 0))*(1 - math.exp(-inland_km/200))
	return coast + continental
}

// Potential Evapotranspiration (mm/yr) accounting for annual biotemperature, hot summer peak VPD,
// subtropical clear-sky radiation, and continental interior dryness.
continent_pet :: proc(mean, swing, lat, inland_km: f32) -> f32 {
	bio: f32
	for c in MONTHS do bio += clamp(mean + swing*c, 0, 32)/12
	warm_peak := max(mean + 0.85*swing, 0)
	subtrop := math.exp(-math.pow((abs(lat) - 27.0)/11.0, 2))
	cont := 1.0 - math.exp(-max(inland_km, 0)/240.0)
	rad := 1.0 + 0.24*subtrop + 0.14*cont
	return max((48.0*bio + 24.0*max(warm_peak - 13.5, 0))*rad, 120.0)
}

// UNEP Aridity Index (P / PET): <0.18 arid desert, 0.18..0.42 semi-arid sage/steppe,
// 0.42..0.82 open grassland/savanna, 0.82..1.75 temperate/boreal forest, >=1.75 rainforest.
continent_aridity :: proc(rain, mean, swing, lat, inland_km: f32) -> f32 {
	return rain/continent_pet(mean, swing, lat, inland_km)
}

// Single directional advective moisture & orographic precipitation sweep on an m x m grid (1024^2).
@(private="file")
climate_sweep_dir_grid :: proc(m: int, d_km: f32, h_m, lake_m, inl_m, lat_m, base_m: []f32, oc_m: []bool, bearing_deg: f32, rain_out, lifted_out: []f32) {
	M := m*m
	bearing := math.to_radians(bearing_deg)
	// `bearing_deg` is where wind comes FROM (0=N, 90=E). Downwind vector:
	wind_to := [2]f32{-math.sin(bearing), math.cos(bearing)}
	ax, ay := abs(wind_to.x), abs(wind_to.y)
	sum_a := max(ax + ay, 1e-6)
	wx_u, wy_u := ax/sum_a, ay/sum_a
	sx := -1 if wind_to.x >= 0 else 1
	sy := -1 if wind_to.y >= 0 else 1
	ds_km := d_km/sum_a

	moist := make([]f32, M)
	defer delete(moist)
	slice.fill(moist, 1.0)
	slice.fill(lifted_out, 0)

	px_o := sy
	py_o := -sx

	y_start, y_end, y_step := 0, m, 1
	if wind_to.y < 0 do y_start, y_end, y_step = m - 1, -1, -1
	x_start, x_end, x_step := 0, m, 1
	if wind_to.x < 0 do x_start, x_end, x_step = m - 1, -1, -1

	#no_bounds_check for y := y_start; y != y_end; y += y_step {
		for x := x_start; x != x_end; x += x_step {
			c := y*m + x
			lat := lat_m[c]
			base_rain := base_m[c]

			ux, uy := clamp(x + sx, 0, m - 1), clamp(y + sy, 0, m - 1)
			cx_u, cy_u := y*m + ux, uy*m + x
			m_up := wx_u*moist[cx_u] + wy_u*moist[cy_u]
			h_up := wx_u*max(h_m[cx_u], 0) + wy_u*max(h_m[cy_u], 0)
			l_up := wx_u*lifted_out[cx_u] + wy_u*lifted_out[cy_u]

			lx0, ly0 := clamp(ux + px_o, 0, m - 1), clamp(uy + py_o, 0, m - 1)
			m_up = 0.94*m_up + 0.06*moist[ly0*m + lx0]

			if oc_m[c] {
				moist[c] = m_up + (1.0 - m_up)*(1 - math.exp(-ds_km/38.0))
				lifted_out[c] = max(0, l_up - ds_km*130.0)
				rain_out[c] = base_rain*(0.84 + 0.16*moist[c])
				continue
			}

			if lake_m[c] > h_m[c] && lake_m[c] > NO_LAKE*0.5 {
				moist[c] = m_up + (0.85 - m_up)*(1 - math.exp(-ds_km/95.0))
				lifted_out[c] = max(lake_m[c], l_up - ds_km*110.0)
				rain_out[c] = base_rain*clamp(0.78*moist[c], 0.15, 2.5)
				continue
			}

			hc := max(h_m[c], 0)
			slope_up := (hc - h_up)/(ds_km*1000.0)
			// Clausius-Clapeyron moisture ceiling drops over high cordilleras.
			m_cap := math.exp(-hc/2150.0)
			// Strong windward orographic precipitation vs dry Föhn subsidence in lee.
			lift_boost := clamp(slope_up*32.0, -0.62, 3.4)
			elev_boost := 0.90*min(hc, 2200.0)/1000.0
			// Hadley subtropical continental subsidence drying (18-34 deg inland).
			subtrop_dry := 1.0 - 0.38*math.exp(-math.pow((abs(lat) - 26.0)/7.5, 2))*smoothstep(20, 170, inl_m[c])
			rain_mult := max(0.08, m_up*(0.94 + elev_boost + lift_boost)*subtrop_dry)
			forced := max(m_up - m_cap, 0)*1.65
			rain_val := base_rain*(rain_mult + forced)
			rain_out[c] = clamp(rain_val, 70.0, 5800.0)

			// Orographic rainout produces realistic 5-12x rain shadows behind cordilleras.
			condense := (rain_val/max(base_rain, 380.0))*(ds_km/142.0) + max(m_up - m_cap, 0)*(1 - math.exp(-ds_km/16.0))*0.78
			et_recycle := (0.16*m_up + 0.035)*(ds_km/290.0)*smoothstep(1800, 150, hc)
			moist[c] = clamp(m_up - condense + et_recycle, 0.06, 1.25)
			lifted_out[c] = max(hc, l_up - ds_km*130.0)
		}
	}
}

// Continent-wide two-band advective moisture & orographic rain-shadow solver:
// runs on 1024 x 1024 (1 km cells, 4x faster than 2048^2 with identical macro physics) and
// bilinearly upsamples smoothly to 2048 x 2048. Blends mid-latitude storm-track flow (>35 deg)
// with subtropical trade winds (<25 deg).
continent_climate_sweep :: proc(w: ^Continent_World, ocean: []bool) {
	n := w.n
	m := n/2
	M := m*m
	d_km := (w.cell*2.0)/1000.0

	h_m := make([]f32, M)
	lake_m := make([]f32, M)
	inl_m := make([]f32, M)
	lat_m := make([]f32, M)
	base_m := make([]f32, M)
	oc_m := make([]bool, M)
	r_mid := make([]f32, M)
	l_mid := make([]f32, M)
	r_trd := make([]f32, M)
	l_trd := make([]f32, M)
	r_out := make([]f32, M)
	l_out := make([]f32, M)
	defer {
		delete(h_m); delete(lake_m); delete(inl_m); delete(lat_m); delete(base_m); delete(oc_m)
		delete(r_mid); delete(l_mid); delete(r_trd); delete(l_trd); delete(r_out); delete(l_out)
	}

	#no_bounds_check for my in 0..<m do for mx in 0..<m {
		mc := my*m + mx
		c00 := (my*2)*n + (mx*2)
		c01 := c00 + 1
		c10 := c00 + n
		c11 := c10 + 1
		h_m[mc] = 0.25*(w.h[c00] + w.h[c01] + w.h[c10] + w.h[c11])
		inl_m[mc] = 0.25*(w.inland[c00] + w.inland[c01] + w.inland[c10] + w.inland[c11])
		oc_cnt := int(ocean[c00]) + int(ocean[c01]) + int(ocean[c10]) + int(ocean[c11])
		oc_m[mc] = oc_cnt >= 3
		lk := max(max(w.lake[c00], w.lake[c01]), max(w.lake[c10], w.lake[c11]))
		lake_m[mc] = lk
		at := macro_km(mx, my, m)
		lat, _ := climate_latitude_km(at.x, at.y)
		lat_m[mc] = lat
		base_m[mc] = continent_sea_rain(lat)
	}

	b_mid := f32(world_frame.wind)
	b_trd := math.mod(b_mid + 145.0, 360.0)
	climate_sweep_dir_grid(m, d_km, h_m, lake_m, inl_m, lat_m, base_m, oc_m, b_mid, r_mid, l_mid)
	climate_sweep_dir_grid(m, d_km, h_m, lake_m, inl_m, lat_m, base_m, oc_m, b_trd, r_trd, l_trd)

	#no_bounds_check for mc in 0..<M {
		w_mid := smoothstep(24.0, 36.0, abs(lat_m[mc]))
		r_out[mc] = math.lerp(r_trd[mc], r_mid[mc], w_mid)
		l_out[mc] = math.lerp(l_trd[mc], l_mid[mc], w_mid)
	}
	box_blur(r_out, r_mid, m, 1, 2)

	// Bilinear upsample 1024^2 -> 2048^2.
	#no_bounds_check for y in 0..<n do for x in 0..<n {
		u := clamp((f32(x) + 0.5)*0.5 - 0.5, 0, f32(m - 1))
		v := clamp((f32(y) + 0.5)*0.5 - 0.5, 0, f32(m - 1))
		i, j := min(int(u), m - 2), min(int(v), m - 2)
		fx, fy := u - f32(i), v - f32(j)
		k := j*m + i
		c := y*n + x
		w.rain[c] = math.lerp(math.lerp(r_out[k], r_out[k + 1], fx), math.lerp(r_out[k + m], r_out[k + m + 1], fx), fy)
		w.lifted[c] = math.lerp(math.lerp(l_out[k], l_out[k + 1], fx), math.lerp(l_out[k + m], l_out[k + m + 1], fx), fy)
	}
}

// Continuous microclimate & ecological biome evaluation with aspect insolation, topographic
// curvature, riparian gallery oases, and cell-band-limited fractal ecotone warp (zero smooth ovals).
continent_biome_eval :: proc(
	h, slope, aspect_sun, curv, lake_level, river_flow, sediment, mean, swing, rain, inland_km, lat, wave_exp, glacial: f32,
	prov: Province_Kind,
	wx, wz, cell: f64,
) -> (ev: Biome_Eval) {
	if lake_level > h && lake_level > NO_LAKE*0.5 {
		return {primary = .Lake, secondary = .Lake}
	}
	if h <= 0 {
		return {primary = .Ocean, secondary = .Ocean}
	}

	// Band-limited multi-scale fractal ecotone warp breaks smooth 512 m level-set ovals.
	eco_n := 0.55*fbm(wx, wz, 9_500, cell, 2, world_seed + 7201) +
		0.30*fbm(wx, wz, 2_800, cell, 2, world_seed + 7202) +
		0.15*fbm(wx, wz, 750, cell, 2, world_seed + 7203)
	eco_w := fbm(wx, wz, 6_000, cell, 2, world_seed + 7204)

	// Microclimate adjustments: sunny equator-facing slopes are warmer & drier; shaded pole-facing
	// slopes are cooler & moister; concave valleys collect runoff & snow; convex spurs dry out.
	asp := clamp(aspect_sun, -1, 1)*smoothstep(0.03, 0.28, slope)
	cv := clamp(curv, -1, 1)
	eff_mean := mean + 2.0*asp - 0.6*max(cv, 0)
	wi := warmth(eff_mean, swing) + 7.0*eco_w
	ai_raw := continent_aridity(rain, eff_mean, swing, lat, inland_km)
	ai := ai_raw*(1.0 - 0.24*asp + 0.22*cv) + 0.11*eco_n

	// Riparian gallery corridor & alluvial groundwater boost (keeps rivers/floodplains green even across steppe/desert).
	rip := max(
		smoothstep(10.0, 75.0, river_flow)*smoothstep(0.035, 0.004, slope),
		smoothstep(8.0, 26.0, sediment)*smoothstep(0.022, 0.003, slope)*smoothstep(0.22, 0.55, ai_raw),
	)
	ai_eff := max(ai + 0.52*rip, 0.01)

	ev.aridity = ai_eff
	ev.warmth = wi
	ev.riparian = rip

	// Permanent snow, glacier tongues & alpine tundra (strictly high alpine spines & cold cirques).
	snow_score := (-0.6 - eff_mean)*0.30 + 0.38*glacial*smoothstep(1.5, -1.8, eff_mean) - 0.34*smoothstep(0.32, 0.78, slope) + 0.10*eco_n
	ev.snow_frac = clamp(snow_score, 0, 1)
	if wi < 10 || eff_mean < -2.4 || (glacial > 0.45 && eff_mean < 0.0 && slope < 0.32) {
		is_ice := glacial > 0.35 && (eff_mean > -4.0 || slope > 0.14)
		ev.primary = .Glacier_Ice if is_ice else .Glacier_Snow
		ev.secondary = .Glacier_Snow if is_ice else .Alpine_Tundra
		ev.blend = 0.25
		return
	}
	if wi < 24 {
		ev.primary = .Alpine_Tundra
		ev.secondary = .Subalpine_Boreal if ai_eff > 0.55 else .Sage_Shrubland
		ev.blend = smoothstep(16, 24, wi)*0.45
		return
	}

	// Coastal regimes: wave-sheltered delta marshes & intertidal mudflats vs sandy beaches/strands.
	if h < 14 && inland_km < 2.2 && slope < 0.035 {
		if (river_flow > 25 && wave_exp < 0.48) || (sediment > 10 && wave_exp < 0.28 && h < 6) {
			ev.primary = .Delta_Marsh if h > 1.8 else .Tidal_Mudflat
			ev.secondary = .Wetland_Alluvial
			ev.blend = 0.3
			ev.canopy = 0.15 if ev.primary == .Delta_Marsh else 0.0
			return
		}
		if wave_exp >= 0.25 && wave_exp < 0.65 && slope < 0.025 && h < 7 && inland_km < 1.1 && ai_raw < 1.4 {
			ev.primary = .Coast_Beach
			ev.secondary = .Temperate_Grassland
			ev.blend = 0.25
			return
		}
	}

	// Broad alluvial wetlands & fens (humid low-gradient floodplains).
	if ((slope < 0.012 && sediment > 14 && ai_raw > 0.58) || (slope < 0.016 && river_flow > 55 && ai_raw > 0.45)) && wi >= 42 {
		ev.primary = .Wetland_Alluvial
		ev.secondary = .Temperate_Grassland if ai_raw < 0.85 else .Warm_Temperate
		ev.blend = 0.25
		ev.canopy = clamp(0.32*smoothstep(0.45, 0.95, ai_raw), 0.08, 0.45)
		return
	}

	// Arid deserts & red-rock badlands (UNEP AI < 0.18).
	if ai_eff < 0.18 {
		red_rock := (prov == .Sedimentary_Basin || prov == .Fold_Belt || prov == .Flood_Basalt) && (slope > 0.04 || eco_w > -0.10)
		ev.primary = .Badlands_Red_Desert if red_rock else .Arid_Desert
		ev.secondary = .Sage_Shrubland
		ev.blend = smoothstep(0.12, 0.18, ai_eff)*0.45
		ev.canopy = 0.0
		return
	}

	// Semi-arid sage shrubland & dry steppe (0.18 <= AI < 0.40).
	if ai_eff < 0.40 {
		cool_sage := wi < 115 || prov == .Flood_Basalt || eco_w < 0.0
		ev.primary = .Sage_Shrubland if (cool_sage && ai_eff < 0.30) else .Dry_Woodland_Steppe
		ev.secondary = .Temperate_Grassland if ai_eff > 0.30 else .Arid_Desert
		ev.blend = smoothstep(0.30, 0.40, ai_eff)*0.45
		ev.canopy = clamp(0.04 + 0.14*smoothstep(0.22, 0.40, ai_eff), 0.0, 0.18)
		return
	}

	// Open temperate grassland / tussock plains & warm savanna woodland.
	// Flat alluvial foreland plains & leeward basins stay naturally open grassland up to higher AI
	// (matching NZ Canterbury Plains, PNW Columbia Basin, Patagonia), while moist hills grow closed forest.
	plain_open := smoothstep(0.045, 0.012, slope)*0.12
	forest_thresh := math.lerp(f32(0.62), f32(0.84), smoothstep(38, 115, wi)) + plain_open
	if ai_eff < forest_thresh {
		warm_sav := wi > 112 && (ai_eff > 0.56 || slope > 0.05 || eco_w > 0.18)
		ev.primary = .Savanna_Woodland if warm_sav else .Temperate_Grassland
		ev.secondary = .Cool_Temperate if wi < 90 else .Warm_Temperate
		ev.blend = smoothstep(forest_thresh - 0.12, forest_thresh, ai_eff)*0.45
		ev.canopy = (0.22 + 0.22*smoothstep(0.54, forest_thresh, ai_eff)) if warm_sav else (0.04 + 0.16*smoothstep(0.55, forest_thresh, ai_eff))
		return
	}

	// Closed forest belts (AI >= forest_thresh), divided by Kira warmth & perhumid rainforest threshold.
	if wi < 52 {
		ev.primary = .Subalpine_Boreal
		ev.secondary = .Cool_Temperate
		ev.blend = smoothstep(44, 52, wi)*0.4
		ev.canopy = clamp(0.62 + 0.18*smoothstep(32, 50, wi), 0.50, 0.80)
	} else if wi < 92 {
		ev.primary = .Temperate_Rainforest if ai_eff >= 1.75 else .Cool_Temperate
		ev.secondary = .Warm_Temperate
		ev.blend = smoothstep(82, 92, wi)*0.4
		ev.canopy = 0.88 if ev.primary == .Temperate_Rainforest else 0.78
	} else if ai_eff >= 1.75 {
		ev.primary = .Temperate_Rainforest
		ev.secondary = .Subtropical_Forest if wi >= 165 else .Warm_Temperate
		ev.blend = 0.25
		ev.canopy = 0.92
	} else if wi >= 175 {
		ev.primary = .Subtropical_Forest
		ev.secondary = .Warm_Temperate
		ev.blend = 0.25
		ev.canopy = 0.86
	} else {
		ev.primary = .Warm_Temperate
		ev.secondary = .Savanna_Woodland if ai_eff < 1.0 else .Cool_Temperate
		ev.blend = 0.25
		ev.canopy = 0.82
	}
	return
}

// Backwards-compatible wrapper used by existing callers (afar.odin / climate_at / legacy code).
continent_biome :: proc(h, slope, lake_level, river_flow, sediment, mean, swing, rain, inland_km: f32) -> Biome_Kind {
	ev := continent_biome_eval(h, slope, 0, 0, lake_level, river_flow, sediment, mean, swing, rain, inland_km, world_frame.latitude, 0.5, 0, .Fold_Belt, 0, 0, 512)
	return ev.primary
}

// Continuous world-space climate query at game world metres (wx, wz).
// If `elevation` is omitted (< -1e8), reads the formed continent's ground elevation (or Known).
// Thread-safe and read-only once continent_form() has run.
climate_at :: proc(wx, wz: f64, elevation: f32 = -1e9) -> (cp: Climate_Point) {
	at := known_point(wx, wz)
	cp.latitude, cp.truly = climate_latitude_km(at.x, at.y)
	cp.sea_mean_temp = continent_sea_mean(cp.latitude)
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
		cp.aridity = continent_aridity(cp.rain, cp.mean, cp.swing, cp.latitude, cp.inland)
		ev := continent_biome_eval(h, s.slope, 0, 0, s.lake_level, s.river_flow, s.sediment, cp.mean, cp.swing, cp.rain, cp.inland, cp.latitude, s.wave_exp, s.glacial, s.province, wx, wz, 512)
		cp.biome = ev.primary
	} else {
		k, inl := known_at(at)
		h = k.h if elevation < -1e8 else elevation
		cp.inland = inl
		cp.swing = continent_swing(cp.latitude, cp.inland)
		cp.mean = cp.sea_mean_temp - LAPSE*max(h, 0)
		cp.rain = continent_sea_rain(cp.latitude)*(1 + RAIN_RISE*min(max(h, 0), RAIN_TOP)/1000)*math.exp(-max(cp.inland, 0)/450)
		cp.warmth = warmth(cp.mean, cp.swing)
		cp.dryness = dryness(cp.mean, cp.swing, cp.rain)
		cp.aridity = continent_aridity(cp.rain, cp.mean, cp.swing, cp.latitude, cp.inland)
		ev := continent_biome_eval(h, 0.05, 0, 0, NO_LAKE, 0, 0, cp.mean, cp.swing, cp.rain, cp.inland, cp.latitude, 0.5, 0, .Fold_Belt, wx, wz, 512)
		cp.biome = ev.primary
	}
	// Map to the nearest island ZONES row for interoperability with existing catalogues.
	switch {
	case cp.warmth < 45:    cp.zone = 0
	case cp.warmth < 85:    cp.zone = 1
	case cp.aridity < 0.65: cp.zone = 2
	case cp.warmth >= 180:  cp.zone = 3
	case cp.aridity >= 1.7: cp.zone = 4
	case:                   cp.zone = 5
	}
	return
}
