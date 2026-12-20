package main

import "core:fmt"
import "core:math"
import sdl "vendor:sdl3"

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
FORESTS :: bit_set[Community_Kind]{.Valley, .Slope, .Ridge, .Young}
RUBBLE :: bit_set[Trait]{.Rubble}

GROUND_PLANTS := [Plant_Kind]Ground_Plant{
	.Reed = {"reeds", "common reed stands in a band in the shallows and on the wet margin of still or slow water, as wide as the shore is gentle", true, {1.3, 1.6}, 0.9, 5, 0.9, SOIL_COVERS + {.Silt}, {},
		{{.Over_Water, -0.8, 0.4, 0.3}}},
	.Sedge = {"sedges", "sedges and wild rice fill the wet ground above the reeds", false, {0.9, 1.1}, 0.6, 4, 0.1, SOIL_COVERS, {},
		{{.Over_Water, 0.3, 1.4, 0.4}}},
	.Susuki = {"susuki", "tall susuki grass stands where wind, salt or a slide keep the wood open", true, {0.65, 0.8}, 0.5, 9, 0, SOIL_COVERS, {.Windy, .Fresh, .Alder},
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
	.Grass = {"grass", "short grasses and chigaya between the susuki", false, {0.7, 0.9}, 0.35, 5, 0, SOIL_COVERS, {.Windy, .Fresh, .Alder}, {}},
	.Knotweed = {"itadori", "itadori, a knotweed, is first onto the rubble and raw ground a slide laid bare, with the susuki", false, {0.9, 1.2}, 0.25, 8, 0, SOIL_COVERS + RUBBLE, {},
		{{.Disturbed, -ANY, 150, 150}}},
	.Dead_Stems = {"dead stems", "last year's stems of itadori stand dead among the new shoots", false, {0.8, 1}, 0.08, 6, 0, SOIL_COVERS + RUBBLE, {}, {{.Disturbed, -ANY, 60, 60}}},
	.Dune_Sedge = {"kōbōmugi", "kōbōmugi, a sedge whose runners bind the sand, grows nearest the sea, above the line the waves reach", false, {0.6, 0.8}, 0.4, 6, 0, {.Sand, .Dune}, {},
		{{.Beach, -ANY, -0.3, 0.3}, {.Inland, -ANY, 60, 30}}},
	.Vitex = {"hamagō", "hamagō, a low shrub that creeps over the dunes behind the sedge", false, {0.8, 1}, 0.15, 8, 0, {.Dune}, {.Coast}, {{.Inland, 20, ANY, 20}}},
	.Flower = {"nigana", "nigana and other yellow daisies flower in open grass in spring", false, {0.8, 1}, 0.03, 4, 0, {.Susuki, .Dune, .Grass}, {.Windy, .Coast, .Fresh}, {}},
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
	.Swamp = #partial [Plant_Kind][]Window{.Reed = {{.Saturation, 0.65, ANY, 0.18}, {.Canopy, -ANY, 0.25, 0.25}}, .Sedge = {{.Saturation, 0.46, ANY, 0.18}, {.Canopy, -ANY, 0.5, 0.28}}},
	.Fen   = #partial [Plant_Kind][]Window{.Reed = {{.Saturation, 0.93, ANY, 0.15}}, .Sedge = {{.Seep, 0.22, ANY, 0.08}}},
	.Bog   = #partial [Plant_Kind][]Window{.Reed = {{.Seep, 0.22, ANY, 0.08}}, .Sedge = {{.Peat_Depth, 0.6, ANY, 0.35}}},
	.Tidal = #partial [Plant_Kind][]Window{.Reed = {{.Salinity, -ANY, 0.24, 0.38}}, .Sedge = {{.Salinity, -ANY, 0.58, 0.32}}},
}

// The plant standing on a column, if one does, and the chance each row had there. `m` is what
// covers the ground and `com` the community growing on it.
plant_at :: proc(p: ^Point, m: Mat, com: Maybe(Community_Kind), chances: ^[Plant_Kind]f32 = nil) -> (kind: Plant_Kind, ok: bool) {
	k, grows := com.?
	cx, cz := i32(math.floor(p.x)), i32(math.floor(p.z))
	for row, i in GROUND_PLANTS {
		if !is(m, row.on) || card(row.within) > 0 && (!grows || k not_in row.within) do continue
		u := hash01(cx, cz, seed + 800 + u32(i))
		if u >= 1.6*row.share && chances == nil do continue   // it could not come up here, however well it is hosted
		// Clumps: smooth noise on the scale of the row's clumps, so it stands thick in some
		// patches and is missing from others, as plants spreading by runners and seed do.
		clumps := 1.6*smoothstep(0.3, 0.7, 0.5 + fbm(p.x, p.z, f64(row.clump), 1, 2, seed + 820 + u32(i)))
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

// The share of the sky a stand's crowns hide from the ground: the cover of its community at its
// spacing, or in a gap as much as its young growth has closed it.
canopy_at :: proc(x, z: f64) -> f32 {
	k, c := community_at(x, z, 1)
	if land.community[c] == 255 do return 0
	spacing, _, old := stand(land.age[c])
	if gap, _, ago := gap_at(x, z, old, land.age[c]); gap do return cover(k, c, spacing)*ago/STANDS.refill
	return cover(k, c, spacing)
}

// Metres of the ground over the still water it lies in or beside, or else over a slow stream
// within 8 m: one on ground gentler than 1 in 5, as a stream runs over a valley floor or a plain.
over_water :: proc(p: ^Point) -> f32 {
	if lake := lake_near(p.x, p.z); lake != nil do return p.h - lake.level
	slope := land_at(land.slope, land.n, p.x, p.z)
	if r, ok := river_near(f32(p.x), f32(p.z)); ok && r.d - r.half <= 8 && slope <= 0.2 do return p.h - (r.bank - FREEBOARD)
	// The sea where a stream comes into a sheltered bay, which its water freshens.
	if f, _ := fan_at(p.x, p.z); f != nil && land_at(land.surf, land.n, p.x, p.z) < SHELTER do return p.h - SEA_SURFACE
	// On a flat, the water in the ground stands at the stream or shore it drains to.
	if slope <= MARSH_FLAT do if t := land_at(land.table, land.n, p.x, p.z); t < 10 do return p.h - land_at(land.z[0], land.n, p.x, p.z) + t
	return ANY
}

// A plant as the renderer takes it, in a Quad: the column's corner from the chunk's
// origin, the row (and 1 << 8 when two pictures high), a hash for its place, size and turn, its
// height in centimetres and the row again for the water, the ground's light, and the ground's slope.
plant_quad :: proc(x, y, z: i32, kind: Plant_Kind, wx, wz: i32, light: u16, slope: [2]u8) -> Quad {
	row := GROUND_PLANTS[kind]
	h := hash(wx, wz, seed + 830)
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

Plant_Upload_Item :: struct {
	chunk:   ^Chunk,
	first:   int,
	count:   int,
	drowned: int,
}

Plant_Upload_Batch :: struct {
	items: [dynamic]Plant_Upload_Item,
	quads: [dynamic]Quad,
}

// Collect a chunk's surviving plants into `batch` if its drowned count changed.
// Avoids allocating a GPU transfer buffer and submitting a separate command buffer per chunk.
plants_collect_dirty :: proc(batch: ^Plant_Upload_Batch, wt: ^Water, c: ^Chunk) -> bool {
	if len(c.plants) == 0 && c.drowned == 0 do return false
	drowned := plants_drowned(wt, c)
	if drowned == c.drowned do return false
	first := len(batch.quads)
	for q in c.plants do if !plant_drowned(wt, c, q) do append(&batch.quads, q)
	append(&batch.items, Plant_Upload_Item{chunk = c, first = first, count = len(batch.quads) - first, drowned = drowned})
	return true
}

plants_batch_bytes :: #force_inline proc(batch: ^Plant_Upload_Batch) -> u32 {
	return u32(len(batch.quads)*size_of(Quad))
}

// Stage all collected plant quads contiguously into a caller-mapped transfer buffer at `offset`.
plants_stage_batched :: proc(mapped: [^]u8, offset: u32, batch: ^Plant_Upload_Batch) -> u32 {
	bytes := plants_batch_bytes(batch)
	if bytes > 0 do copy(mapped[offset:offset + bytes], (cast([^]u8)raw_data(batch.quads))[:bytes])
	return bytes
}

// Upload all collected dirty chunks' plant buffers inside an existing GPU copy pass.
plants_upload_batched :: proc(dev: ^sdl.GPUDevice, pass: ^sdl.GPUCopyPass, staging: ^sdl.GPUTransferBuffer, offset: u32, batch: ^Plant_Upload_Batch) {
	for item in batch.items {
		c := item.chunk
		if c.plant_buf != nil do sdl.ReleaseGPUBuffer(dev, c.plant_buf)
		c.plant_buf, c.plant_count, c.drowned = nil, u32(item.count), item.drowned
		if item.count == 0 do continue
		size := u32(item.count*size_of(Quad))
		c.plant_buf = sdl.CreateGPUBuffer(dev, {usage = {.VERTEX}, size = size})
		sdl.UploadToGPUBuffer(pass, {staging, offset + u32(item.first*size_of(Quad))}, {c.plant_buf, 0, size}, false)
	}
}

// Standalone single-command-buffer flush for a collected batch of dirty plant chunks.
plants_flush_batch :: proc(dev: ^sdl.GPUDevice, batch: ^Plant_Upload_Batch) {
	if len(batch.items) == 0 do return
	bytes := plants_batch_bytes(batch)
	if bytes == 0 {
		for item in batch.items {
			c := item.chunk
			if c.plant_buf != nil do sdl.ReleaseGPUBuffer(dev, c.plant_buf)
			c.plant_buf, c.plant_count, c.drowned = nil, 0, item.drowned
		}
		return
	}
	staging := sdl.CreateGPUTransferBuffer(dev, {usage = .UPLOAD, size = bytes})
	mapped := cast([^]u8)sdl.MapGPUTransferBuffer(dev, staging, false)
	plants_stage_batched(mapped, 0, batch)
	sdl.UnmapGPUTransferBuffer(dev, staging)
	cmd := sdl.AcquireGPUCommandBuffer(dev)
	pass := sdl.BeginGPUCopyPass(cmd)
	plants_upload_batched(dev, pass, staging, 0, batch)
	sdl.EndGPUCopyPass(pass)
	_ = sdl.SubmitGPUCommandBuffer(cmd)
	sdl.ReleaseGPUTransferBuffer(dev, staging)
}

// Upload a single chunk's plants, leaving out any standing in more water than its row can.
// Prefer `plants_collect_dirty` + `plants_upload_batched` inside a shared copy pass.
plants_upload :: proc(dev: ^sdl.GPUDevice, c: ^Chunk, wt: ^Water) -> (drowned: int) {
	batch := Plant_Upload_Batch{
		items = make([dynamic]Plant_Upload_Item, 0, 1, context.temp_allocator),
		quads = make([dynamic]Quad, 0, len(c.plants), context.temp_allocator),
	}
	first := 0
	for q in c.plants {
		if plant_drowned(wt, c, q) do drowned += 1
		else do append(&batch.quads, q)
	}
	append(&batch.items, Plant_Upload_Item{chunk = c, first = first, count = len(batch.quads), drowned = drowned})
	plants_flush_batch(dev, &batch)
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
