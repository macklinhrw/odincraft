package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:io"
import "core:math"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"
import sdl "vendor:sdl3"

// Many islands in one world. Everything formed for an island's region is held in one record,
// `Formed`, one for each island of the archipelago. Each system still reads its own part under
// its own name, `region`, `land`, `rivers` and the rest, as when there was one island: each is a
// pointer that a thread binds to the region in hand (`bind`) when it forms an island, builds a
// chunk (column by column, where a chunk spans two regions or the open sea), poses an island's
// creatures or answers --why. An island is formed on any thread from its record and seed alone,
// so it comes out the same alone or beside others (foundations/world-frame.md, D3). Between the
// regions lies the open sea, its floor level with every region's rim (SEA_BED).
Formed :: struct {
	island:     Island,
	region:     Region,
	land:       Land,
	rocks:      Rocks,
	rivers:     Rivers,
	landslide:  Slide,
	hollows:    [dynamic]Hollow,
	pillars:    [dynamic]Pillar,
	trails:     Trails,
	fauna:      Fauna,
	candidates: [dynamic]Candidate,
	places:     [dynamic]Place,
	survey:     Survey,
	seconds:    f64,    // how long it took to form
	ready:      bool,   // formed: set once, by the thread that formed it, and read atomically (is_formed)
	water_map:   []u16,         // packed by the background former before publishing ready, freed once staged
	ribbon_data: [][2][4]f32,   // packed by the background former before publishing ready, freed once staged
	max_lifted:  f32,           // max(land.lifted), computed by former
	has_max_lifted: bool,
	// Put on the GPU by the frame thread once formed (islands_upload, render.odin).
	ribbon:                    ^sdl.GPUBuffer,   // its rivers' water surface
	falls:                     ^sdl.GPUBuffer,   // waterfall sheets and foam, relative to the island
	ribbon_count, falls_count: u32,
	lifted:                    ^sdl.GPUTexture,  // the field `lifted`, for the cloud cap
}
formed: []Formed   // one for each island, in the archipelago's order
home:   ^Formed    // the start island, which the frame thread reads unless it binds another
world_seed := u32(7)   // the world's seed (--seed=), from which the archipelago is made; the weather reads it

@(thread_local) here:       ^Formed
@(thread_local) region:     ^Region
@(thread_local) land:       ^Land
@(thread_local) rocks:      ^Rocks
@(thread_local) rivers:     ^Rivers
@(thread_local) landslide:  ^Slide
@(thread_local) hollows:    ^[dynamic]Hollow
@(thread_local) pillars:    ^[dynamic]Pillar
@(thread_local) trails:     ^Trails
@(thread_local) fauna:      ^Fauna
@(thread_local) candidates: ^[dynamic]Candidate
@(thread_local) places:     ^[dynamic]Place
@(thread_local) survey:     ^Survey

// Read island `f` on this thread from now on; returns the island read before.
bind :: proc(f: ^Formed) -> (was: ^Formed) {
	was, here = here, f
	if f == nil do return
	region, land, rocks, rivers, landslide = &f.region, &f.land, &f.rocks, &f.rivers, &f.landslide
	hollows, pillars, trails, fauna = &f.hollows, &f.pillars, &f.trails, &f.fauna
	candidates, places, survey, seed = &f.candidates, &f.places, &f.survey, f.island.seed
	return
}

// Read island `f` until the end of the caller's scope.
@(deferred_out=bind)
bound :: proc(f: ^Formed) -> ^Formed { return bind(f) }

is_formed :: proc(f: ^Formed) -> bool { return sync.atomic_load_explicit(&f.ready, .Acquire) }

// Whether `(x, z)` lies inside any offshore island's square in `formed[]`.
in_any_island :: proc(x, z: f64) -> bool {
	for &f in formed {
		o, h := [2]f64{f64(f.island.origin.x), f64(f.island.origin.y)}, f.island.size/2
		if x >= o.x - h && x < o.x + h && z >= o.y - h && z < o.y + h do return true
	}
	return false
}

// The island or ready continental tile whose square/core holds a point in the world, or nil: the open sea.
island_at :: proc(x, z: f64) -> ^Formed {
	if n := len(formed); n > 0 {
		if f := here; f != nil && uintptr(f) >= uintptr(&formed[0]) && uintptr(f) <= uintptr(&formed[n - 1]) {
			o, h := [2]f64{f64(f.island.origin.x), f64(f.island.origin.y)}, f.island.size/2
			if x >= o.x - h && x < o.x + h && z >= o.y - h && z < o.y + h do return f
		}
		for &f in formed {
			o, h := [2]f64{f64(f.island.origin.x), f64(f.island.origin.y)}, f.island.size/2
			if x >= o.x - h && x < o.x + h && z >= o.y - h && z < o.y + h do return &f
		}
	}
	if continent_world.ready {
		tk := tile_key_at(x, z)
		sync.lock(&tile_pool.mu)
		idx, ok := tile_pool.by_key[tk]
		f: ^Formed
		if ok && sync.atomic_load_explicit(&tile_pool.slots[idx].state, .Acquire) == .Ready {
			f = &tile_pool.slots[idx].formed
		}
		sync.unlock(&tile_pool.mu)
		if f != nil do return f
	}
	return nil
}

// Bind the island or ready continental tile under a point in the world; false at the open sea.
bind_at :: proc(x, z: f64) -> bool {
	f := island_at(x, z)
	if f != nil && f != here do bind(f)
	return f != nil
}

// Metres from a point in the world to an island's region, 0 inside it.
off_island :: proc(f: ^Formed, x, z: f64) -> f64 {
	o, h := [2]f64{f64(f.island.origin.x), f64(f.island.origin.y)}, f.island.size/2
	return math.hypot(max(abs(x - o.x) - h, 0), max(abs(z - o.y) - h, 0))
}

// The formed island whose region is nearest a point in the world.
island_near :: proc(x, z: f64) -> (near: ^Formed) {
	for &f in formed do if is_formed(&f) && (near == nil || off_island(&f, x, z) < off_island(near, x, z)) do near = &f
	return
}

// The ground's height at a point in the world as seen at a cell size: the island or formed
// continental tile that holds it, or the formed continent's macro ground where none does.
height_in_world :: proc(x, z, cell: f64) -> f32 {
	hold := region_acquire_at(x, z)
	defer region_release(hold)
	if hold.formed == nil {
		if continent_world.ready do return far_ground(x, z, cell)
		return SEA_BED
	}
	bound(hold.formed)
	return height_at(x - f64(region.origin.x), z - f64(region.origin.y), cell)
}

// ---- Static-Address Refcounted Continental Tile Pool & 4-Color Wave Keeper ------------------

TILE_POOL_SIZE :: 128
TILE_ACTIVE_R  :: 1     // active 3×3 core ring (12.3 × 12.3 km, ~216 MB)
TILE_EVICT_R   :: 2     // hysteresis keep ring (20.5 × 20.5 km) before retiring tiles
TILE_MAX_READY :: 24    // soft LRU cap on simultaneously kept continental tiles
TILE_BAND_CAP  :: 256   // lightweight 426 KB perimeter band cache cap

Tile_State :: enum i32 { Free, Forming, Ready, Retiring }

Tile_Slot :: struct {
	formed:    Formed,
	key:       [2]i32,
	state:     Tile_State,   // atomic transitions: Free -> Forming -> Ready -> Retiring -> Free
	readers:   i32,          // atomic active reader refcount
	last_use:  u64,
	gpu_ready: bool,         // GPU ribbon/falls/lifted uploaded on main thread
	gpu_free:  bool,         // waiting for main thread GPU release + tile_free once readers == 0
}

Band_Entry :: struct {
	band:     Tile_Band,
	last_use: u64,
}

Tile_Pool :: struct {
	slots:      [TILE_POOL_SIZE]Tile_Slot,
	by_key:     map[[2]i32]int,
	bands:      map[[2]i32]^Band_Entry,
	mu:         sync.Mutex,
	wake:       sync.Cond,
	focus:      [2]i32,
	has_focus:  bool,
	epoch:      u64,
	ready_gen:  u64,
	keeper:     ^thread.Thread,
	quit:       bool,
}
tile_pool: Tile_Pool

Region_Hold :: struct {
	formed: ^Formed,
	slot:   ^Tile_Slot,   // nil for permanent offshore islands in formed[]
}

Region_Box :: struct {
	holds: [16]Region_Hold,
	count: int,
}

// Acquire a reader reference on the Ready continental tile `(tx, tz)`, or nil if not Ready.
tile_acquire_key :: proc(tx, tz: i32) -> ^Tile_Slot {
	if !continent_world.ready do return nil
	sync.lock(&tile_pool.mu)
	defer sync.unlock(&tile_pool.mu)
	idx, ok := tile_pool.by_key[{tx, tz}]
	if !ok do return nil
	slot := &tile_pool.slots[idx]
	if sync.atomic_load_explicit(&slot.state, .Acquire) != .Ready do return nil
	sync.atomic_add_explicit(&slot.readers, 1, .Acquire)
	return slot
}

tile_acquire :: proc(wx, wz: f64) -> ^Tile_Slot {
	tk := tile_key_at(wx, wz)
	return tile_acquire_key(tk.x, tk.y)
}

tile_release :: proc(slot: ^Tile_Slot) {
	if slot == nil do return
	sync.atomic_sub_explicit(&slot.readers, 1, .Release)
}

// Acquire a reader reference on the formed offshore island OR Ready continental tile covering `(wx, wz)`.
region_acquire_at :: proc(wx, wz: f64) -> Region_Hold {
	for &f in formed {
		o, h := [2]f64{f64(f.island.origin.x), f64(f.island.origin.y)}, f.island.size/2
		if wx >= o.x - h && wx < o.x + h && wz >= o.y - h && wz < o.y + h {
			if is_formed(&f) do return {&f, nil}
			return {}
		}
	}
	if slot := tile_acquire(wx, wz); slot != nil do return {&slot.formed, slot}
	return {}
}

region_release :: proc(h: Region_Hold) {
	if h.slot != nil do tile_release(h.slot)
}

// Acquire reader references on all formed offshore islands and (when `include_tiles` is true) all
// Ready continental tiles overlapping `[lo_x, hi_x] × [lo_z, hi_z]`. Lock is taken at most once.
regions_acquire_box :: proc(lo_x, lo_z, hi_x, hi_z: f64, include_tiles := true) -> (box: Region_Box) {
	for &f in formed {
		if !is_formed(&f) do continue
		o, h := [2]f64{f64(f.island.origin.x), f64(f.island.origin.y)}, f.island.size/2
		if lo_x < o.x + h && hi_x > o.x - h && lo_z < o.y + h && hi_z > o.y - h {
			if box.count < len(box.holds) {
				box.holds[box.count] = {&f, nil}
				box.count += 1
			}
		}
	}
	if include_tiles && continent_world.ready {
		k0 := tile_key_at(lo_x, lo_z)
		k1 := tile_key_at(hi_x, hi_z)
		if (k1.x - k0.x + 1)*(k1.y - k0.y + 1) <= 16 {
			sync.lock(&tile_pool.mu)
			for tz in k0.y..=k1.y do for tx in k0.x..=k1.x {
				if idx, ok := tile_pool.by_key[{tx, tz}]; ok {
					slot := &tile_pool.slots[idx]
					if sync.atomic_load_explicit(&slot.state, .Acquire) == .Ready && box.count < len(box.holds) {
						sync.atomic_add_explicit(&slot.readers, 1, .Acquire)
						box.holds[box.count] = {&slot.formed, slot}
						box.count += 1
					}
				}
			}
			sync.unlock(&tile_pool.mu)
		}
	}
	return
}

regions_release_box :: proc(box: ^Region_Box) {
	for i in 0..<box.count do region_release(box.holds[i])
	box.count = 0
}

// Fast lock-free lookup inside an already-acquired Region_Box: offshore islands win over continental tiles.
regions_lookup :: #force_inline proc(box: ^Region_Box, wx, wz: f64) -> ^Formed {
	for i in 0..<box.count {
		f := box.holds[i].formed
		if !f.region.on_continent {
			o, h := [2]f64{f64(f.island.origin.x), f64(f.island.origin.y)}, f.island.size/2
			if wx >= o.x - h && wx < o.x + h && wz >= o.y - h && wz < o.y + h do return f
		}
	}
	for i in 0..<box.count {
		f := box.holds[i].formed
		if f.region.on_continent {
			if wx >= f.region.core_lo.x && wx < f.region.core_hi.x && wz >= f.region.core_lo.y && wz < f.region.core_hi.y do return f
		}
	}
	return nil
}

// Whether continental tile `(tx, tz)` has continental land and is not wholly covered by an offshore island.
tile_wanted :: proc(tx, tz: i32) -> bool {
	if !continent_world.ready || !tile_has_land(tx, tz) do return false
	x0, z0 := f64(tx)*TILE_CORE, f64(tz)*TILE_CORE
	if in_any_island(x0 + 1, z0 + 1) && in_any_island(x0 + TILE_CORE - 1, z0 + 1) &&
	   in_any_island(x0 + 1, z0 + TILE_CORE - 1) && in_any_island(x0 + TILE_CORE - 1, z0 + TILE_CORE - 1) {
		return false
	}
	return true
}

@(private="file")
tile_claim_slot_locked :: proc(key: [2]i32) -> (idx: int, ok: bool) {
	if _, exists := tile_pool.by_key[key]; exists do return -1, false
	for i in 0..<TILE_POOL_SIZE {
		if sync.atomic_load_explicit(&tile_pool.slots[i].state, .Acquire) == .Free {
			slot := &tile_pool.slots[i]
			slot.key = key
			slot.last_use = tile_pool.epoch
			slot.gpu_ready = false
			slot.gpu_free = false
			sync.atomic_store_explicit(&slot.readers, 0, .Release)
			sync.atomic_store_explicit(&slot.state, .Forming, .Release)
			tile_pool.by_key[key] = i
			return i, true
		}
	}
	return -1, false
}

@(private="file")
tile_nb_bands_locked :: proc(tx, tz: i32) -> (nb: [8]^Tile_Band) {
	my_wave := tile_wave(tx, tz)
	for o, k in OFFSETS {
		ntx, ntz := tx + i32(o.x), tz + i32(o.y)
		if tile_wave(ntx, ntz) < my_wave {
			if entry, ok := tile_pool.bands[{ntx, ntz}]; ok && entry.band.ready {
				nb[k] = &entry.band
			}
		}
	}
	return
}

@(private="file")
tile_store_band_locked :: proc(key: [2]i32, band: Tile_Band) {
	if !band.ready do return
	if old, ok := tile_pool.bands[key]; ok {
		old.last_use = tile_pool.epoch
		b := band
		tile_band_free(&b)
		return
	}
	entry := new(Band_Entry, runtime.heap_allocator())
	entry.band = band
	entry.last_use = tile_pool.epoch
	tile_pool.bands[key] = entry
}

@(private="file")
tile_prune_bands_locked :: proc() {
	if len(tile_pool.bands) <= TILE_BAND_CAP do return
	// Never prune bands within 4 tiles of the active focus.
	for len(tile_pool.bands) > TILE_BAND_CAP {
		oldest_key: [2]i32
		oldest_use := max(u64)
		found := false
		for k, entry in tile_pool.bands {
			if tile_pool.has_focus && max(abs(k.x - tile_pool.focus.x), abs(k.y - tile_pool.focus.y)) <= 4 do continue
			if entry.last_use < oldest_use {
				oldest_use = entry.last_use
				oldest_key = k
				found = true
			}
		}
		if !found do break
		entry := tile_pool.bands[oldest_key]
		delete_key(&tile_pool.bands, oldest_key)
		tile_band_free(&entry.band)
		free(entry, runtime.heap_allocator())
	}
}

// Synchronously warm continental tiles overlapping `[cx - radius_m, cx + radius_m] × [cz - radius_m, cz + radius_m]`
// in strict 4-color wave order (0 -> {1, 2} -> 3) using parallel worker threads within each wave.
// Returns immediately if `(cx, cz)` lies on an offshore island or over open ocean.
tiles_warm :: proc(cx, cz, radius_m: f64) -> (formed_count: int) {
	if !continent_world.ready || in_any_island(cx, cz) do return 0
	started := time.now()
	context.allocator = runtime.heap_allocator()

	k0 := tile_key_at(cx - radius_m, cz - radius_m)
	k1 := tile_key_at(cx + radius_m, cz + radius_m)
	fk := tile_key_at(cx, cz)
	tx0, tz0, tx1, tz1, ftx, ftz := k0.x, k0.y, k1.x, k1.y, fk.x, fk.y

	Warm_Job :: struct {
		key:      [2]i32,
		full:     bool,
		slot_idx: int,
		nb:       [8]^Tile_Band,
		band:     Tile_Band,
	}

	// Partition requested full tiles AND any out-of-box earlier-wave band dependencies into waves 0, 1, 2.
	full_set := make(map[[2]i32]bool, 32, context.temp_allocator)
	dep_set := make(map[[2]i32]bool, 64, context.temp_allocator)
	for tz in tz0..=tz1 do for tx in tx0..=tx1 {
		if !tile_wanted(tx, tz) do continue
		sync.lock(&tile_pool.mu)
		_, exists := tile_pool.by_key[{tx, tz}]
		sync.unlock(&tile_pool.mu)
		if !exists do full_set[{tx, tz}] = true
	}
	if len(full_set) == 0 {
		sync.lock(&tile_pool.mu)
		tile_pool.focus = {ftx, ftz}
		tile_pool.has_focus = true
		sync.unlock(&tile_pool.mu)
		return 0
	}

	// Transitive earlier-wave closure (strictly bounded within 1-ring neighbours: wave 2 -> {wave 1, wave 0}, wave 1 -> wave 0).
	for key in full_set {
		w := tile_wave(key.x, key.y)
		if w == 0 do continue
		for o in OFFSETS {
			nk := [2]i32{key.x + i32(o.x), key.y + i32(o.y)}
			if tile_wave(nk.x, nk.y) >= w || !tile_has_land(nk.x, nk.y) || nk in full_set do continue
			sync.lock(&tile_pool.mu)
			_, has_band := tile_pool.bands[nk]
			sync.unlock(&tile_pool.mu)
			if !has_band do dep_set[nk] = true
		}
	}
	// Any wave-1 band-only dep also needs its two wave-0 neighbours.
	dep_w0 := make([dynamic][2]i32, 0, 16, context.temp_allocator)
	for key in dep_set {
		if tile_wave(key.x, key.y) != 1 do continue
		for o in OFFSETS {
			nk := [2]i32{key.x + i32(o.x), key.y + i32(o.y)}
			if tile_wave(nk.x, nk.y) != 0 || !tile_has_land(nk.x, nk.y) || nk in full_set || nk in dep_set do continue
			sync.lock(&tile_pool.mu)
			_, has_band := tile_pool.bands[nk]
			sync.unlock(&tile_pool.mu)
			if !has_band do append(&dep_w0, nk)
		}
	}
	for nk in dep_w0 do dep_set[nk] = true

	sync.lock(&tile_pool.mu)
	tile_pool.focus = {ftx, ftz}
	tile_pool.has_focus = true
	tile_pool.epoch += 1
	sync.unlock(&tile_pool.mu)

	waves: [3][dynamic]Warm_Job
	defer for &wl in waves do delete(wl)
	for key in full_set do append(&waves[tile_wave(key.x, key.y)], Warm_Job{key = key, full = true, slot_idx = -1})
	for key in dep_set do append(&waves[tile_wave(key.x, key.y)], Warm_Job{key = key, full = false, slot_idx = -1})

	// Execute waves 0 -> 1 -> 2, running tiles within each wave in parallel on dedicated threads.
	max_threads := max(os.get_processor_core_count() - 1, 1)
	for wi in 0..<3 {
		jobs := waves[wi][:]
		if len(jobs) == 0 do continue
		sync.lock(&tile_pool.mu)
		for &j in jobs {
			if j.full {
				idx, ok := tile_claim_slot_locked(j.key)
				if ok do j.slot_idx = idx
			}
			j.nb = tile_nb_bands_locked(j.key.x, j.key.y)
		}
		sync.unlock(&tile_pool.mu)

		if len(jobs) == 1 {
			j := &jobs[0]
			prev_alone, prev_quiet := alone, quiet
			alone, quiet = false, true
			if j.full && j.slot_idx >= 0 {
				tile_form(j.key.x, j.key.y, j.nb, &tile_pool.slots[j.slot_idx].formed, &j.band)
			} else if !j.full {
				tile_form_band(j.key.x, j.key.y, j.nb, &j.band)
			}
			alone, quiet = prev_alone, prev_quiet
		} else {
			Wave_Work :: struct { jobs: []Warm_Job, next: int }
			ww := Wave_Work{jobs = jobs}
			run_worker :: proc(ww: ^Wave_Work) {
				context.allocator = runtime.heap_allocator()
				alone = true
				quiet = true
				for {
					i := sync.atomic_add(&ww.next, 1)
					if i >= len(ww.jobs) do break
					j := &ww.jobs[i]
					if j.full && j.slot_idx >= 0 {
						tile_form(j.key.x, j.key.y, j.nb, &tile_pool.slots[j.slot_idx].formed, &j.band)
					} else if !j.full {
						tile_form_band(j.key.x, j.key.y, j.nb, &j.band)
					}
					free_all(context.temp_allocator)
				}
				quiet = false
			}
			nt := min(len(jobs), max_threads)
			pool := make([]^thread.Thread, nt, context.temp_allocator)
			for &t in pool do t = thread.create_and_start_with_poly_data(&ww, run_worker)
			for t in pool {
				thread.join(t)
				thread.destroy(t)
			}
		}

		sync.lock(&tile_pool.mu)
		for &j in jobs {
			tile_store_band_locked(j.key, j.band)
			if j.full && j.slot_idx >= 0 {
				sync.atomic_store_explicit(&tile_pool.slots[j.slot_idx].state, .Ready, .Release)
				sync.atomic_add_explicit(&tile_pool.ready_gen, 1, .Release)
				formed_count += 1
			}
		}
		sync.unlock(&tile_pool.mu)
	}
	if formed_count > 0 {
		fmt.printfln("mainland tiles: warmed %d tile%s around %.0f, %.0f in %.2f s", formed_count, "" if formed_count == 1 else "s", cx, cz, time.duration_seconds(time.since(started)))
	}
	return formed_count
}

// Update active continental tile focus on the frame thread, mark far tiles `.Retiring`,
// and wake the background `tile_keeper` whenever unformed land tiles enter the 3×3 ring.
tiles_update :: proc(focus_x, focus_z: f64) {
	if !continent_world.ready do return
	fk := tile_key_at(focus_x, focus_z)
	ftx, ftz := fk.x, fk.y
	if tile_pool.has_focus && tile_pool.focus == fk do return

	// Skip waking the keeper when the entire active 3×3 ring is offshore ocean or offshore islands.
	any_land := false
	for dz in -i32(TILE_ACTIVE_R)..=TILE_ACTIVE_R do for dx in -i32(TILE_ACTIVE_R)..=TILE_ACTIVE_R {
		if tile_wanted(ftx + dx, ftz + dz) { any_land = true; break }
	}

	sync.lock(&tile_pool.mu)
	tile_pool.focus = {ftx, ftz}
	tile_pool.has_focus = true
	tile_pool.epoch += 1
	epoch := tile_pool.epoch

	ready_list := make([dynamic]int, 0, TILE_MAX_READY, context.temp_allocator)
	for i in 0..<TILE_POOL_SIZE {
		slot := &tile_pool.slots[i]
		if sync.atomic_load_explicit(&slot.state, .Acquire) != .Ready do continue
		dist := max(abs(slot.key.x - ftx), abs(slot.key.y - ftz))
		if dist <= TILE_EVICT_R {
			slot.last_use = epoch
			append(&ready_list, i)
		} else {
			slot.gpu_free = true
			sync.atomic_store_explicit(&slot.state, .Retiring, .Release)
			sync.atomic_add_explicit(&tile_pool.ready_gen, 1, .Release)
		}
	}
	// Soft LRU cap: if more than TILE_MAX_READY tiles are kept, retire oldest outside the active ring.
	if len(ready_list) > TILE_MAX_READY {
		slice.sort_by(ready_list[:], proc(a, b: int) -> bool { return tile_pool.slots[a].last_use < tile_pool.slots[b].last_use })
		excess := len(ready_list) - TILE_MAX_READY
		for idx in ready_list {
			if excess <= 0 do break
			slot := &tile_pool.slots[idx]
			if max(abs(slot.key.x - ftx), abs(slot.key.y - ftz)) <= TILE_ACTIVE_R do continue
			slot.gpu_free = true
			sync.atomic_store_explicit(&slot.state, .Retiring, .Release)
			sync.atomic_add_explicit(&tile_pool.ready_gen, 1, .Release)
			excess -= 1
		}
	}
	sync.unlock(&tile_pool.mu)
	if any_land do sync.cond_signal(&tile_pool.wake)
}

// Start the low-priority background `tile_keeper` thread that forms incoming 3×3 continental tiles
// in strict 4-color wave order without stalling the render loop.
tiles_start :: proc() {
	if !continent_world.ready || tile_pool.keeper != nil do return
	tile_pool.quit = false
	tile_pool.keeper = thread.create_and_start(tile_keeper_proc, priority = .Low)
}

tiles_stop :: proc() {
	if tile_pool.keeper == nil do return
	sync.lock(&tile_pool.mu)
	tile_pool.quit = true
	sync.unlock(&tile_pool.mu)
	sync.cond_broadcast(&tile_pool.wake)
	thread.join(tile_pool.keeper)
	thread.destroy(tile_pool.keeper)
	tile_pool.keeper = nil
}

// Free all CPU tile slots and cached bands (used by tests and clean teardown after GPU release).
tiles_reset :: proc() {
	tiles_stop()
	sync.lock(&tile_pool.mu)
	defer sync.unlock(&tile_pool.mu)
	for &slot in tile_pool.slots {
		st := sync.atomic_load_explicit(&slot.state, .Acquire)
		if st != .Free {
			tile_free(&slot.formed)
			slot = {}
		}
	}
	clear(&tile_pool.by_key)
	for _, entry in tile_pool.bands {
		tile_band_free(&entry.band)
		free(entry, runtime.heap_allocator())
	}
	clear(&tile_pool.bands)
	tile_pool.has_focus = false
	sync.atomic_add_explicit(&tile_pool.ready_gen, 1, .Release)
}

@(private="file")
tile_keeper_ensure_band :: proc(key: [2]i32) {
	if !tile_has_land(key.x, key.y) do return
	sync.lock(&tile_pool.mu)
	quit := tile_pool.quit
	_, ok := tile_pool.bands[key]
	sync.unlock(&tile_pool.mu)
	if quit || ok do return

	w := tile_wave(key.x, key.y)
	if w > 0 {
		for o in OFFSETS {
			nk := [2]i32{key.x + i32(o.x), key.y + i32(o.y)}
			if tile_wave(nk.x, nk.y) < w && tile_has_land(nk.x, nk.y) {
				tile_keeper_ensure_band(nk)
			}
		}
	}
	sync.lock(&tile_pool.mu)
	if tile_pool.quit {
		sync.unlock(&tile_pool.mu)
		return
	}
	nb := tile_nb_bands_locked(key.x, key.y)
	sync.unlock(&tile_pool.mu)

	band: Tile_Band
	tile_form_band(key.x, key.y, nb, &band)
	free_all(context.temp_allocator)

	sync.lock(&tile_pool.mu)
	tile_store_band_locked(key, band)
	sync.unlock(&tile_pool.mu)
}

@(private="file")
tile_keeper_proc :: proc() {
	context.allocator = runtime.heap_allocator()
	alone = true
	for {
		sync.lock(&tile_pool.mu)
		if tile_pool.quit {
			sync.unlock(&tile_pool.mu)
			return
		}
		// Pick the lowest-wave unformed wanted tile in the active 3×3 ring (nearest focus first).
		best_key: [2]i32
		best_wave := 99
		best_dist := max(i32)
		found := false
		if tile_pool.has_focus {
			ftx, ftz := tile_pool.focus.x, tile_pool.focus.y
			for dz in -i32(TILE_ACTIVE_R)..=TILE_ACTIVE_R do for dx in -i32(TILE_ACTIVE_R)..=TILE_ACTIVE_R {
				k := [2]i32{ftx + dx, ftz + dz}
				if _, exists := tile_pool.by_key[k]; exists do continue
				if !tile_wanted(k.x, k.y) do continue
				w := tile_wave(k.x, k.y)
				d := dx*dx + dz*dz
				if w < best_wave || (w == best_wave && d < best_dist) {
					best_key, best_wave, best_dist, found = k, w, d, true
				}
			}
		}
		if !found {
			tile_prune_bands_locked()
			sync.cond_wait(&tile_pool.wake, &tile_pool.mu)
			sync.unlock(&tile_pool.mu)
			continue
		}
		sync.unlock(&tile_pool.mu)

		// Ensure any out-of-ring earlier-wave dependency bands exist before forming this tile.
		if best_wave > 0 {
			for o in OFFSETS {
				nk := [2]i32{best_key.x + i32(o.x), best_key.y + i32(o.y)}
				if tile_wave(nk.x, nk.y) < best_wave && tile_has_land(nk.x, nk.y) {
					tile_keeper_ensure_band(nk)
				}
			}
		}

		sync.lock(&tile_pool.mu)
		if tile_pool.quit {
			sync.unlock(&tile_pool.mu)
			return
		}
		slot_idx, claimed := tile_claim_slot_locked(best_key)
		nb := tile_nb_bands_locked(best_key.x, best_key.y) if claimed else {}
		sync.unlock(&tile_pool.mu)
		if !claimed {
			// Pool full waiting for main-thread retirement reap: yield briefly.
			sync.lock(&tile_pool.mu)
			if !tile_pool.quit do sync.cond_wait(&tile_pool.wake, &tile_pool.mu)
			sync.unlock(&tile_pool.mu)
			continue
		}

		band: Tile_Band
		quiet = true
		tile_form(best_key.x, best_key.y, nb, &tile_pool.slots[slot_idx].formed, &band)
		quiet = false
		free_all(context.temp_allocator)

		sync.lock(&tile_pool.mu)
		tile_store_band_locked(best_key, band)
		sync.atomic_store_explicit(&tile_pool.slots[slot_idx].state, .Ready, .Release)
		sync.atomic_add_explicit(&tile_pool.ready_gen, 1, .Release)
		sync.unlock(&tile_pool.mu)
	}
}

// Whether a near chunk (`level < FAR_LEVEL`) overlaps an active-ring continental land tile that is
// still forming / queued to form.
tiles_waiting_box :: proc(lo_x, lo_z, hi_x, hi_z: f64) -> bool {
	if !continent_world.ready do return false
	sync.lock(&tile_pool.mu)
	defer sync.unlock(&tile_pool.mu)
	if !tile_pool.has_focus do return false
	k0 := tile_key_at(lo_x, lo_z)
	k1 := tile_key_at(hi_x, hi_z)
	for tz in k0.y..=k1.y do for tx in k0.x..=k1.x {
		if max(abs(tx - tile_pool.focus.x), abs(tz - tile_pool.focus.y)) > TILE_ACTIVE_R do continue
		if idx, ok := tile_pool.by_key[{tx, tz}]; ok {
			st := sync.atomic_load_explicit(&tile_pool.slots[idx].state, .Acquire)
			if st != .Ready do return true
			continue
		}
		if tile_wanted(tx, tz) do return true
	}
	return false
}

tiles_gpu_pending :: proc() -> bool {
	if !continent_world.ready do return false
	for &slot in tile_pool.slots {
		if sync.atomic_load_explicit(&slot.state, .Acquire) == .Ready && !slot.gpu_ready do return true
	}
	return false
}

// Islands waiting to be formed, nearest the start first, the next one to take, and whether play has begun.
Forming :: struct { list: []int, next: int, late: bool, flood: f32 }

// Form the listed islands on up to `threads` threads of a priority. Those formed beside play
// (`late`) work alone and each say one line when done; the rest are waited for by `islands_done`,
// which says theirs.
islands_form :: proc(list: []int, threads: int, priority: thread.Thread_Priority, late: bool, flood := f32(0)) -> (pool: []^thread.Thread) {
	if len(list) == 0 do return
	q := new(Forming)
	q.list, q.late, q.flood = list, late, flood
	former :: proc(q: ^Forming) {
		alone = q.late
		if q.late do thread_set_background(15)
		for {
			i := sync.atomic_add(&q.next, 1)
			if i >= len(q.list) do return
			f := &formed[q.list[i]]
			quiet = true
			gen_init(f, pack_water = q.late, flood = q.flood)
			quiet = false
			if q.late do island_say(f, " in the background")
			free_all(context.temp_allocator)
		}
	}
	pool = make([]^thread.Thread, min(threads, len(list)))
	for &t in pool do t = thread.create_and_start_with_poly_data(q, former, priority = priority, self_cleanup = late)
	if late {
		delete(pool)
		pool = nil
	}
	return
}

// Wait for islands being formed, and say a line for each, in the list's order.
islands_done :: proc(pool: []^thread.Thread, list: []int) {
	for t in pool do thread.join(t)
	for i in list do island_say(&formed[i], "")
	delete(pool)
}

island_say :: proc(f: ^Formed, how: string) {
	fmt.printfln("island %d: %s, its middle at %d, %d, %.1f km from the start; formed in %.2f s%s", f.island.id, f.region.kind, f.island.origin.x, f.island.origin.y,
		math.hypot(f64(f.island.origin.x - home.island.origin.x), f64(f.island.origin.y - home.island.origin.y))/1000, f.seconds, how)
}

// Work inside one island, shared among threads. A loop whose every pass writes only its own cells
// is cut into parts; the thread forming the island works through the parts, and so does every
// helper with nothing else to do, each reading the same island. A part comes out the same
// whichever thread works it, so an island comes out the same alone, beside others and on any
// number of threads. An island formed beside play is worked by its own thread alone, so that play
// keeps its cores.
SHARE_SPINS :: 4096 when ODIN_ARCH == .arm64 else 256

Share :: struct {
	work:       proc(data: rawptr, lo, hi: int),
	data:       rawptr,
	island:     ^Formed,
	n, part:    int,
	_pad0:      [128]u8,
	next:       int,   // parts taken (contended by all helpers; isolated on its own 128B Apple Silicon line)
	_pad1:      [128]u8,
	done:       int,   // parts finished
	_pad2:      [128]u8,
	users:      int,   // helpers holding it
	_pad3:      [128]u8,
	closed:     bool,
}
helping: struct { mutex: sync.Mutex, wake: sync.Cond, shares: [dynamic]^Share, helpers: int, active_islands: int, cores: int }
@(thread_local) alone: bool

// Run `work` over 0..<n in parts of `part`, on this thread and any helper free.
shared :: proc(n, part: int, data: ^$T, work: proc(data: ^T, lo, hi: int)) {
	if alone || n <= part {
		work(data, 0, n)
		return
	}
	cores := sync.atomic_load_explicit(&helping.cores, .Relaxed)
	if cores == 0 {
		cores = max(os.get_processor_core_count(), 1)
		sync.atomic_store_explicit(&helping.cores, cores, .Relaxed)
	}
	if sync.atomic_load(&helping.active_islands) >= cores {
		work(data, 0, n)
		return
	}
	s := Share{work = transmute(proc(rawptr, int, int))work, data = data, island = here, n = n, part = part}
	sync.lock(&helping.mutex)
	if helping.helpers == 0 {
		helping.helpers = max(cores - 1, 1)
		for _ in 0..<helping.helpers do thread.create_and_start(helper, self_cleanup = true)
	}
	append(&helping.shares, &s)
	sync.unlock(&helping.mutex)
	sync.cond_broadcast(&helping.wake)
	parts_work(&s)
	sync.atomic_store_explicit(&s.closed, true, .Release)
	unshare(&s)
	total := (n + part - 1)/part
	spins := 0
	for sync.atomic_load_explicit(&s.done, .Acquire) < total || sync.atomic_load_explicit(&s.users, .Acquire) > 0 {
		if spins < SHARE_SPINS {
			intrinsics.cpu_relax()
			spins += 1
		} else {
			thread.yield()
		}
	}
}

parts_work :: proc(s: ^Share) {
	for {
		i := sync.atomic_add(&s.next, 1)
		if i*s.part >= s.n {
			sync.atomic_store_explicit(&s.closed, true, .Release)
			return
		}
		s.work(s.data, i*s.part, min(i*s.part + s.part, s.n))
		sync.atomic_add(&s.done, 1)
	}
}

// No more parts to take.
unshare :: proc(s: ^Share) {
	sync.lock(&helping.mutex)
	for t, i in helping.shares do if t == s {
		ordered_remove(&helping.shares, i)
		break
	}
	sync.unlock(&helping.mutex)
}

helper :: proc() {
	for {
		sync.lock(&helping.mutex)
		s: ^Share
		for {
			for i := 0; i < len(helping.shares); {
				cand := helping.shares[i]
				if sync.atomic_load_explicit(&cand.closed, .Acquire) {
					ordered_remove(&helping.shares, i)
					continue
				}
				s = cand
				break
			}
			if s != nil do break
			sync.cond_wait(&helping.wake, &helping.mutex)
		}
		sync.atomic_add(&s.users, 1)
		sync.unlock(&helping.mutex)
		if here != s.island do bind(s.island)
		parts_work(s)
		free_all(context.temp_allocator)
		sync.atomic_sub(&s.users, 1)
	}
}

// A thread forming an island beside another or beside play prints none of its start-up lines:
// standard output passes on what every other thread writes and drops what a quiet one does.
@(thread_local) quiet: bool
stdout_real:  ^os.File
stdout_quiet: os.File
quiet_init :: proc() {
	stdout_real = os.stdout
	stdout_quiet = stdout_real^
	stdout_quiet.stream.procedure = proc(_: rawptr, mode: os.File_Stream_Mode, p: []byte, offset: i64, whence: io.Seek_From, a: runtime.Allocator) -> (i64, os.Error) {
		if quiet && mode == .Write do return i64(len(p)), nil
		return stdout_real.stream.procedure(stdout_real, mode, p, offset, whence, a)
	}
	os.stdout = &stdout_quiet
}
