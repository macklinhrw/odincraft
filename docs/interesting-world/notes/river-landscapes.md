# Following a river from the bank to the sea

Baseline `3714ab6`, 2026-12-19. These are observations and proposed experiments, before the change to catchment runoff. All coordinates below are world metres, x then z.

**Start with the last few hundred metres.** The largest river in the survey looks convincing at a bend. Farther down, the player can walk across a beach between its end and the ocean. On the same island a second large river ends in a rectangular patch of gravel in a marsh. Both are counted as reaching the sea. At the other end of the scale a stream can disappear for eleven metres and leave a grass path between two rails of gravel.

## Two different ways to lose the sea

On seed 1, island 4, the origin is (47,741, 69,564). The two mouths below drain 9.74 and 11.98 km². They rank third and first of 5,210 in the [ten-seed survey](natural-processes.md).

- **(47,525, 72,788), gravel.** From above, follow the large channel from the lower right to a short, broad dead end. Two smaller channels across the flat also terminate in little pools. On the final **16 m grid** even an eight-neighbour walk through sea cells cannot get from the mouth to the ocean. The channel extension ends at (47,525, 72,756). At block scale the connected patch flagged as sea there contains 10,824 m², even allowing diagonals. Its deepest column ends at −3 m.
- **(44,149, 73,220), sand and silt.** The grid has a route to the ocean here. The underwater extension follows successively lower neighbours to (44,149, 73,284) where the grid bed is only 0.29 m below zero. It stops at a local low. In the game the river ends against a wooded rise. The nearest low way out skirts the rise on the east, through reeds and sand. Flooding the **1 m sea flags** from the extension's end visits 18,938 m² by shared edges or 19,097 m² including diagonals, entirely inland. In a 480 m square round the end, a path to the deep bay with the fewest dry blocks crosses 40 by shared edges. At x = 44,193, z = 73,332–73,371, five have tops at 0 and 35 at +1 m. At z = 73,364 the interpolated ground starts at −0.205 m and the shore adds 1.480 m. A real barrier has been built across the shallow exit. The same test reaches the deep bay directly from the traced ends at (472, 888) on seed 7 and (600, −3,768) on seed 6.

**How common is the first case?** Starting at every edge sea cell on each island, visit all eight adjacent sea cells recursively. For each mouth selected by `mouths_make`, ask if any neighbouring sea cell was visited. Across seeds 1–10, **130 of 5,210 mouths on 37 islands have none**. That includes 13 of 384 draining at least 1 km² of effective area and 2 of 18 above 5 km². All 5,210 positions and effective areas matched the survey. This counts disconnected grid outlets. The block test above is separate and covers selected sites only.

[Routing and coastal deposition](../../../src/erosion.odin) let an isolated patch marked sea receive a river. [Tracing](../../../src/rivers.odin) follows the lowest seabed neighbour for at most 16 steps, stopping on a local low or below −2.5 m. The [shore and channel](../../../src/gen.odin) then shape the blocks. The [chunk builder](../../../src/world.odin) gives every submerged column, including one under a sea cave, the sea's fixed level. Even a closed patch can dispose of the water flowing into it.

**Outlet experiment.** Mark open ocean from the rim after the last coastal changes, then report the lowest spill from every other patch. Carry an outlet through the low saddle to connected water, checking its path again against the finished berm and stones. Use a search over the shallow coast with a cost for material to remove. Preserve an intervening hill. If a barrier really holds, let the water back up to a spill or a stated loss and record a lagoon. A flood can open the bar and waves can rebuild it. [Eight years of radar observations at the Tenryū](https://www.jstage.jst.go.jp/article/kaigan/72/2/72_I_721/_article/-char/en) distinguish erosion by waves, floods and both together. The threshold on small islands remains open.

## A brook between two gravel rails

The [existing measurements on Japanese islands](real-hydrology.md) distinguish the bare bed cleaned by floods from the water on an ordinary day. Keep that distinction. On our 83 islands, applying the baseline width rule to each mouth's effective area gives **2,958 at the 1 m minimum, 4,219 under 2 m, 17 at least 8 m and four at least 10 m**. The largest nominal width is 12.20 m. Baseline width in metres is 14 times the square root of mean m³/s, clamped to 1–28 m. These widths precede local variation and block rounding. Yakushima's really large rivers need more land upstream. Raising the game's 28 m ceiling would change none of these mouths.

I sampled the traced segments of three contrasting islands, seed 7 island 0, seed 6 island 0 and seed 1 island 4. Divide each segment into equal parts at most a metre long, query the column containing each midpoint, and weight it by that part's length. Exclude designed stages under 2 m and points inside a lake's influence as reported by `lake_near`. Group by nominal width from interpolated effective area. The last column compares the rounded 2 m ground under the line to the ribbon's designed stage.

| Nominal width | Length sampled | Centre lacks drawable water at 1 m | Entire 3 × 3 lacks it | 2 m ground reaches or exceeds stage |
|---|---:|---:|---:|---:|
| 1 m | 208.62 km | 26.37% | 2.22% | 16.39% |
| >1 to <2 m | 130.10 km | 10.94% | 1.28% | 8.97% |
| 2 to <4 m | 68.64 km | 1.23% | 0.14% | 2.98% |
| ≥4 m | 22.61 km | 0.28% | 0% | 1.00% |

These are tests of the generator before movement. At 1 m I used `ground.water - round(ground.h) > SHOWN` (1.5 cm). A missed centre can have water beside it. The wider test can count a different stream. Neither test includes trees, falling sheets, changed floors in the volume or later flow. The 2 m figure measures potential obstruction. A visible hole would need checking in the image.

**Check on foot.** At (46,450, 72,285) on the ridge island the ground is 64.5998 m and the water 64.8343 m. The block rounds up to 65. The column gets grass and no water supply. From (46,444.95, 72,285.11) to (46,454.74, 72,286.90) the sampled line has 10.99 m with no drawable water even in the surrounding nine columns. On seed 7 a second gap near (−241, 1,011) spans 8.53 m. I loaded a 7 × 7 square of real chunks around each, used `build`, `water_load` and [`water_step`](../../../src/water.odin), and checked at 0, 150 and 900 steps. Both gaps persisted. These are gentle reaches, away from falls. Hiding the leaves reveals the interruption. Standing in the first brook reveals grass on the bottom.

**Brook experiment.** Follow the deepest line of a reach that should carry water, choosing a connected path of block faces through the lowest bed candidates. Where rounding seals that path, test a one-block lower bed only there, keeping the designed water surface and the dry gravel shoulders. Check the resulting depth at a ford, for new leaks at lips and for long straight trenches. Treat shallow water over a fractional layer of bed gravel as a second experiment if one metre is too deep. Keep a genuinely seasonal dry bed stony where floods scour it. The [catchment budget](natural-processes.md) and future dry-season flow should determine where a stream runs dry.

## The banks at a bend and at a junction

At **(45,110, 72,020)** the inside of a bend has an exposed bar and a shelf under clear water. The opposite bank rises sharply under trees. On the north–south section at block x = 45,110 there are two dry gravel tops at z = 72,010–11, three wet ones under 9 cm of water, then a descent to six blocks under about 2.05 m. The outer side comes up from that depth to dry grass in three steps. This asymmetry is worth keeping. Farther along, the uninterrupted grass rim and uniform gravel bottom make the river look cut to a pattern. Test the space available on each side against the valley *before* the cut. Shorten the flat shelf where it meets a rock spur, and let bars grow into available space where the stream carries gravel. Compare the result with an open bend at equal flow. Avoid a rule that makes all rock channels narrow. [Montgomery and Gran's surveys](https://gis.ess.washington.edu/grg/publications/pdfs/2001WR900393.pdf) found different width responses in different rocks.

At **(45,147, 71,988)** a narrow tributary ends in a broad elbow. It drains 0.559 km² beside a 7.025 km² trunk. Its nominal width is 2.63 m. Its designed width is already 7.78 m ten metres up its own line and 9.97 m at the join. The clearest comparison is the roughly equal pair on seed 7 at (−39, 33), with 0.694 and 0.769 km².

The problem begins in `rivers_trace`. Both incoming lines end with the combined area. Two rounds of corner smoothing interpolate that value back up each line, driving the wander, water width and stone bed. Of 1,117 junctions with stage ≥2 m and the smallest incoming reach at least 30 m long, 267 have a smallest-to-largest incoming area ratio below 0.1. In **147 of those 267**, the smaller channel's designed width 10 m upstream is at least twice the nominal width from its last independent grid cell. In **47** it at least doubles from 20 to 10 m upstream. Neither happens in the 323 junctions with ratio ≥0.5. I measured along the displaced centre lines using twice the interpolated segment half-width. Overlapping cuts can hide part of that flare.

**Junction experiment.** Share the junction position and stage while each arm retains its own incoming flow and flood bed up to the join. Begin the combined discharge downstream. Measure how far each bank moves with the trunk fixed and the smaller supply varied. Then try local scour and a bar below the meeting point where both streams have enough influence. [Best's flume and field measurements](https://doi.org/10.1111/j.1365-3091.1988.tb00999.x) relate the scour and bar to angle and relative discharge. In [steep, heavily supplied tributaries](https://nhess.copernicus.org/articles/24/1607/2024/), test sediment input and relative flow before angle. A fan that pushes the larger river against the opposite valley wall could also [impound a wetland](wetlands-and-floodplains.md).

## The change of scale

Use fresh launches at (45,130, 72,007), looking straight down without leaves. At **1,533 m across** the streaming clearance is 307.176 m. At **1,534 m** it is 307.578 m. These straddle the 307.2 m threshold in `world_update`. The main river keeps its bend but the tributary at lower right becomes a heavier, more continuous line. In the rectangle around x = 45,175–45,238, z = 72,008–72,066, blue exceeding red by at least 10 levels in the PNG picks up 532 then 693 pixels. At a threshold of 15 the counts are 358 then 572. These counts include any background that passes the colour test. With leaves on, more of the tributary disappears under the canopy. A pale strip of gravel still appears along the main bend at the change of scale.

The far cut subtracts 0.71 cell widths from the distance to the line. The far strip extends at least 1.3 half-widths plus 0.3 m per side, fading at the edges. It does not know which parts of the near bed are wet. **Try fading the water by the wetted share across the cell**, derived from the same cross section used nearby. Keep the existing clearance beneath the water and check exposure of the centre line separately. A faint continuous thread and scattered holes give different impressions. Test in motion from both directions. The rings switch at different heights coming in and going out. The [tilted camera can also draw both surfaces](water-in-motion.md) before the level changes.

## Repeating the views

Use the baseline executable, a fresh launch per picture and the following switches. The window stayed hidden. The local PNGs were 2,560 × 1,440 on this display. The ignored `out/river-review/cameras` lists every view, with the common flags in `shoot`. For the coastal counts see `coast-summary` and `outlets.csv`. The scratch probes in `src/audit.odin` under that output directory produced the data for `detail.txt`, `junctions.log` and the two `.flood` files. The screenshots use the unmodified executable.

```sh
out/nature-review/odincraft --shot=out/river-review/check.png --size=1280x720 \
  --hour=12 --day=140 --weather=0 --pace=0 --seed=1 --island=4 \
  --over=44150,73304 --tilt=90 --span=400
```

| Seed/island | Picture | Camera switches |
|---|---|---|
| 1/4 | outlet | `--over=44150,73304 --tilt=90 --span=400` |
| 1/4 | outlet-ground | `--above=44149.5,4,73282.5 --fly --look=170,-9` |
| 1/4 | outlet2 | `--over=47525,72800 --tilt=90 --span=590` |
| 1/4 | brook, brook-bare | `--over=46444,72286 --tilt=85 --span=62` with leaves and with `--bare` |
| 1/4 | brook-bed | `--above=46444.5,0.55,72285.5 --fly --look=95,-27` |
| 1/4 | confluence | `--over=45130,72007 --tilt=81 --span=160` |
| 1/4 | bend-bank | `--above=45104.5,0.25,72010.5 --fly --look=128,-14` |
| 1/4 | before-lod, after-lod | `--over=45130,72007 --tilt=90 --bare` with `--span=1533` or `--span=1534` |
| 7/0 | equal | `--over=-39,33 --tilt=73 --span=108 --bare` |
| 7/0 | little, little-on | `--over=-244,1010 --tilt=90 --span=76 --bare` then replace pause with `--pace=1 --after=5` |
| 7/0 | default-mouth, sheltered reeds | `--over=424,808 --tilt=75 --span=300` |
| 7/0 | stony, boulders extending in two arms into the sea | `--over=-2136,-2344 --tilt=66 --span=166` |
| 6/0 | flat-mouth, mud and dark sand | `--over=616,-3752 --tilt=75 --turn=180 --span=330` |
