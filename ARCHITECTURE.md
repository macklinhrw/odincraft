# Architecture

This is a map for someone opening the code for the first time. The design reasoning lives in [`docs/adr/`](docs/adr/) (why the engine is shaped this way) and [`docs/foundations.md`](docs/foundations.md) (the plan for the world, step by step).

## Shape of the program

`src/` is a single Odin package (about 14,500 lines including `shaders.metal`). The one executable does two jobs:

1. **The game.** It reads the known world from the plate history, forms the islands near the start, opens a window in the view from above, streams chunks around what the camera looks at and simulates water near it.
2. **Offline tools behind flags.** These print or draw what the generator made, then exit: `--map`, `--archipelago`, `--known`, `--why`, `--survey`, `--plates`, `--plates-why`. They share every line of the generator with the game, which is the point. A picture or an explanation of the land is always the land the game would show.

Everything random is keyed from one seed through `hash`/`hash01` (`gen.odin`). There is no global RNG state, so any value can be recomputed anywhere, on any thread, in any order.

## Module map

| Area | Files | What it owns |
|---|---|---|
| Entry | `main.odin`, `options.odin` | Start-up order, the frame loop, input, `--bench` report; command-line parsing |
| Play | `above.odin`, `clock.odin` | The view from above: the camera over a point of the ground, the cut's level, picking a block or a box of blocks through the cut, why at the pointer, down to first person and back ([ADR 0007](docs/adr/0007-the-view-from-above-cuts-the-world-at-a-level.md)); the one clock everything that moves reads, with pause and speeds ([ADR 0008](docs/adr/0008-one-clock-for-everything-that-moves.md)) |
| World layout | `known.odin`, `archipelago.odin`, `arrivals.odin`, `regions.odin` | The known world, resampled every 2 km from the regional history and kept in `build/worlds/` with how fast each place rose over its last 4 Myr; the archipelago as records (`Island`: origin, size, kind, seed) read from it, the start among them, and each island's `Record`; which animals reached which island; `Formed`, the per-island record, and `bind`, which points a thread's subsystem names at one island |
| Land forming | `rock.odin`, `land.odin`, `erosion.odin` | Rock as a function of position: each island's story (`STORIES`), read from its setting, its beds, faults, dikes, plugs, plutons and any cover; island *kinds* (`KINDS`) and the coarse-to-fine forming driver (`land_form`); the grid simulation (priority-flood routing, uplift, stream-power erosion, creep, coast and coral reef, refine) |
| Climate | `climate.odin` | Each island's climate: the latitude it follows (the known world's 1,000 km stand for 30°, stretched about the start's own), its year's mean, swing and the sea's rain fitted to Japan's island stations, rain carried on the one wind over its land, and the climate zones as rows over warmth and dryness |
| Water features | `rivers.odin`, `events.odin` | Rivers traced from the simulated drainage and cut by design ([ADR 0003](docs/adr/0003-rivers-are-traced-from-the-simulation-and-cut-by-design.md)), and what each lays at its mouth; events and the features they leave (landslide, lakes, ponds, sea notches, shelters, caves, falls, springs, stacks) |
| Living things | `fields.odin`, `communities.odin`, `trees.odin`, `plants.odin`, `trails.odin`, `creatures.odin`, `places.odin` | The named fields every rule is written in; soil and plant communities; tree species, stands and the tree grower; ground plants; deer trails and fords; birds and fish posed from the clock; landmarks and their names |
| Query surface | `gen.odin` | Materials (`Mat`, 16 bits) and their traits, noise, and the generator's answers: `ground`, `surface_at`, `gen_columns`, `gen_volume`. **Everything the engine knows about the world comes through here.** |
| Engine | `world.odin`, `mesh.odin`, `water.odin`, `player.odin` | 9 LOD rings of chunks built on worker threads; 20-byte instanced quads; per-column water depth and momentum near the player ([ADR 0004](docs/adr/0004-water-near-the-player-is-a-depth-in-every-column.md)); walking/flying collision |
| Drawing | `render.odin`, `shaders.metal`, `water_textures.odin` | [SDL3 GPU pipeline](docs/rendering.md) with 4 cached sun shadow cascades and a half-size cloud layer on foot, terrain, sky and water into a 4× MSAA target; lighting, fog, curvature and tone mapping in Metal; the cut, as a clip distance in every vertex shader and caps meshed from the block volume |
| Reporting | `land_report.odin` | Start-up figures measured the same way as on real islands; `--map` |
| Plate history | `plates.odin`, `plates_report.odin`, `tools/plates_compare.py` | A 350 Myr plate-tectonics history on a cube-sphere and the choice of the known world, then its last 20 Myr again with a regional history of the known world on 6 km cells beside it (the same step on a second grid), which the game runs once per seed; its frames, the comparison grids and `--plates-why` (`plates_report.odin`), and the comparison with the real Earth's |
| Assets | `assets/`, `tools/blocks.py` | Texture atlases built from CC BY-SA tiles and embedded with `#load` |

## Data flow

```mermaid
flowchart LR
  seed([world seed]) --> known["known_make<br/>plate history → regional history<br/>→ known world (kept in build/worlds/)"]
  known --> arch["archipelago_make<br/>island records"]
  arch --> arrivals["arrivals_make<br/>who reached which island"]
  arch --> F1["Formed: start island"]
  arch --> Fn["Formed: other islands<br/>(parallel; nearest first)"]
  subgraph forming ["gen_init, per island, any thread"]
    direction TB
    rock["climate_init, rock_init"] --> land["land_form<br/>64→32→16 m grids,<br/>then its local fields and rain"]
    land --> rivers[rivers_trace]
    rivers --> plants["plants_init<br/>soil + communities"]
    plants --> hollows["hollows_make<br/>notches, shelters, caves"]
    hollows --> trails[trails_make]
    trails --> places[places_make]
    places --> creatures[creatures_make]
  end
  F1 --> forming
  Fn --> forming
  forming --> gen{{"gen.odin<br/>ground / surface_at /<br/>gen_columns / gen_volume<br/>(at a cell size)"}}
  gen --> workers["world.odin workers<br/>9 LOD rings, 1 m → 256 m cells"]
  workers --> mesh["mesh.odin<br/>20-byte quads"]
  mesh --> render["render.odin + shaders.metal"]
  gen --> water["water.odin<br/>depth and momentum, ~256 m"]
  water --> render
  gen --> tools["--map / --why / --survey<br/>(offline, same code)"]
```

### Start-up (`main`)

1. Parse options. `--plates` branches off here, because it needs no island.
2. Draw a record at the start's place, for the swell and any `--kind`. Read the known world (`known_make`: from `build/worlds/`, or by running the plate history and its regional history, about 2.5 to 3 s, on a seed's first run), make the archipelago records from it, the start island's among them (`archipelago_make`; `--plates-why` and `--known` answer here and exit), and decide which animals reached each island (`arrivals_make`).
3. Form the islands within `--near` km (default 64) on all cores but one, in the background. At the same time, form the start island on the main thread (`gen_init`).
4. `--map`, `--why` and `--survey` act on the start island and exit.
5. Wait for the near islands. Pick the weather. Open the window, or don't, for `--shot`/`--bench`, so scripts never steal focus. Initialise the world and water. Put the player on the bank of the largest river, or near the shore of an island with none (`find_start`), and the view from above over that place, unless the options ask for first person.
6. Form the remaining islands on three low-priority threads while play goes on.

### A frame

1. `above_update` or `player_update` moves the camera and the point the world streams around. `clock_step` advances world time unless paused.
2. `water_begin_frame` joins the last batch, publishes its depth, flow and splashes, and counts ticks for this frame. `world_update` loads and retires chunks. Picking and edits see the published water.
3. `water_dispatch_async` steps a second copy of the changing tiles at 60 Hz while `creatures_pose` and `render` read the published state.
4. `render` uploads changed water tiles and runs the ocean, ripples, foam and spray on the GPU. The ripples and spray use the same number of ticks as the worker batch. The cut closes solid blocks with a mesh and water with a cap drawn from the depth textures.

## Key decisions

- **One generator sampled at a cell size** ([ADR 0001](docs/adr/0001-one-generator-sampled-at-a-cell-size.md)). Every query takes a cell size, and detail finer than the cell fades out inside the generator. A far chunk is the average of the near one, so the levels agree without stitching. Only the nearest ring is a true block volume. The far rings are columns, so edits and caves show within about 256 m.
- **Form the land, then design the rivers along it** ([ADR 0003](docs/adr/0003-rivers-are-traced-from-the-simulation-and-cut-by-design.md)). The 16 m simulation decides where water runs and how much. Channels a person can stand beside are then designed along those lines, and they only ever fall toward the sea. Earlier attempts carved rivers into finished terrain, and those rivers floated or looked dug.
- **Thread-local bound names, not a context parameter** ([ADR 0005](docs/adr/0005-each-thread-reads-one-island-through-bound-names.md)). The code was written for one island. To hold many islands without threading a `^Formed` through every call, each subsystem's state (`region`, `land`, `rivers`, …) became a `@(thread_local)` pointer that `bind` sets. The cost: a procedure that forgets to bind silently reads the last island. Every world-space entry point therefore binds first, and `bound` restores the binding on scope exit. The check is that islands formed alone and side by side produce identical maps.
- **Lit by the slope, not the face** ([ADR 0002](docs/adr/0002-faces-are-lit-by-the-slope-they-are-cut-from.md)). A block face is lit halfway between its own normal and the smooth ground's normal, which makes stepped hillsides read as hillsides.
- **Round world, flat shading** ([ADR 0006](docs/adr/0006-the-world-is-drawn-round-and-shaded-flat.md)). Each vertex is lowered by d²/2R in the vertex shader, while shadows are computed on the flat world. Distant islands sink below the horizon correctly, and nothing else has to know the world is round.
- **The cut is made where things are drawn** ([ADR 0007](docs/adr/0007-the-view-from-above-cuts-the-world-at-a-level.md)). From above, nothing over a chosen level is drawn: every vertex shader clips at it, and caps meshed from the block volume close the solid ground it opens, in the blocks' own materials. Beyond the block volume the columns are lowered to the level and show no rock.
- **One clock** ([ADR 0008](docs/adr/0008-one-clock-for-everything-that-moves.md)). Water, animals, clouds and the wind in the plants read one count of the world's seconds, which pauses and runs at 1, 2 or 4 times; the camera does not.
- **Rules as data.** Soil, cover, communities, plants, creatures and places are ordered rows. Each row's *host* is a product of windows on named fields (`FIELDS` in `fields.odin`). `--overlay` paints any field, and `--why` prints which row won at a point and why.

## Where to start reading

1. [`gen.odin`](src/gen.odin), from the top to `surface_at`: what a "point of ground" is.
2. [`land.odin`](src/land.odin), `KINDS` and `land_form`: how an island's recipe becomes land.
3. [`world.odin`](src/world.odin), the top comment and `worker`: how that becomes chunks.
4. [`regions.odin`](src/regions.odin) and ADR 0005, before touching anything that runs on more than one thread.

## Tooling

- `./build.sh [run …]`: one `odin build` with `-o:speed -vet-unused`.
- `odin check src -vet-unused`: the typecheck CI runs first.
- `./build.sh test`: the determinism test (`src/forming_test.odin`). It forms the start island and island 1, the second on a worker thread and again on the test thread, and checks both against a golden hash. Beyond that, changes to forming are checked by comparing `--map` output byte for byte and by `--bench` frame times, as the commit messages record.
- `tools/blocks.py` (Pillow) rebuilds the texture atlases. `tools/plates_compare.py` (pygplates, plate-model-manager, numpy, netCDF4, Pillow, matplotlib) fetches the EarthByte reference data and compares it with `--plates` output.
