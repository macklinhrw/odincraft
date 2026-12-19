# From a buried bed to a river mouth

19 December 2026 · First combined build on `main` against `3714ab6`. The [decisions](../../open-decisions.md) are recorded. The pictures await the owner's judgment. Seed/island below means the seed followed by the island's index, with 0 the start.

**Start with the cut through the cave on 3/0.** A straight slot has become a chamber with an uneven throat and a shelf above water. Now walk up the little stream on 1/4. It used to vanish between two rails of stones. Look down from the lip on 6/0, then walk under the firs on the same island. These are the clearest changes in the build. For an example still needing work, stand under the wet trees on 2/8. It is remarkably hard to tell how much rain that hillside gets.

The [matched views](../../../out/natural-world/review.html) and [film](../../../out/natural-world/falling-water.mp4) are local outputs under `out/`. The mountain comparison is a separate trial. Camera positions and measurements below survive a clean checkout.

## One catchment, several consequences

Two valleys on 2/8 differ in area by just one 16 m cell. The first gets over twice the rain. Their mean flows used to differ by less than a percent. Now stand at the two mouths and ask why.

| World x, z | Catchment | Rain over the whole catchment | Old flow | New flow | Nominal wet width now |
|---|---:|---:|---:|---:|---:|
| −40485, 55286 | 0.154880 km² | 4,020 mm/yr | 9.81 L/s | 15.40 L/s | 1.74 m |
| −39893, 59846 | 0.155136 km² | 1,730 mm/yr | 9.83 L/s | 3.92 L/s | 1.00 m |

Use `build/odincraft --seed=2 --island=8 --why=-40485,55286` and repeat with `--why=-39893,59846`. Both agree with the [original hand calculation](natural-processes.md). The printed local rainfall is for the block underfoot. The printed discharge includes the slopes above it.

[Annual supply](../../../src/climate.odin) starts with rain on each 16 m land cell. Subtract annual evaporation and transpiration, using the [Komatsu, Maita and Otsuki forest estimate](https://kyushu-u.elsevierpure.com/en/publications/a-model-to-estimate-annual-forest-evapotranspiration-in-japan-fro/) across all cover as a first approximation. Bound it by available rain. The rock takes its share of the remainder. Accumulate the rest once in downstream order, counting outlets and closed sinks separately. The [river](../../../src/rivers.odin) uses this flow for wet width and plunge scour. The bare flood bed still depends on effective area. The earlier erosion history stays separate from present climate.

Across all 83 islands of seeds 1–10, the 7,333,047 land cells gave the same 5,210 mouth locations, drainage areas and catchment rain totals within rounding. **855 mouths previously carried more annual water than fell on their upstream ground. None now do.** On each island the relative error between rain and the sum of losses, recharge and terminal flows stayed below one part in ten million. The largest mouth carried 0.735 m³/s. Only ten mouth widths reached 8 m, two reached 10 m and none reached the 28 m ceiling. At the other end, 3,322 hit the 1 m minimum. These are nominal widths before local variation. Bigger rivers need more upstream land. The minimum hides important differences between the smallest brooks.

The `runoff` and `recharge` overlays show local annual contributions. Sinking water is accounted for at loss. A spring still uses a rock contact and surface drainage as evidence. No underground store returns that water to the stream yet. [Live water](../../adr/0004-water-near-the-player-is-a-depth-in-every-column.md) still maintains supplied levels. It cannot yet conserve the valley's discharge when a player diverts a stream.

## Where water breaks up at block scale

The [river survey](river-landscapes.md) follows one arm at a time. Keep an incoming arm's discharge and bed until the join. Lower the rounded bed where it would close the thread through a crossed square. At a lip, give the upstream channel precedence over the wider, lower pool. Across a shoal, search through existing sea cells back to water connected to the region rim.

| Check | Original | Current |
|---|---:|---:|
| Length sampled on 7/0, 6/0 and 1/4 | 429.97 km | 429.54 km |
| Centre has at most 1.5 cm drawable depth | 16.312% | 0.097% |
| No drawable water anywhere in the surrounding 3 × 3 | 1.486% | 0.010% |
| Rounded 2 m ground meets or exceeds the designed water level | 11.193% | 4.662% |
| Smaller tributary doubles its width from 20 to 10 m before the join | 47 of 267 | 0 of 266 |
| Falls with no sample of upper water within 0.5 m of connector height | 228 of 480 | 18 of 480 |
| Falls with fewer than half the landing samples in the intended pool | 145 of 480 | 105 of 480 |
| Centre of falling sheet intersects rock on at least one tested row | 12 of 480 | 5 of 480 |

Divide each reach segment into equal intervals at most a metre long and weight midpoints by length. Skip lake influence and levels under 2 m above sea. Test the containing 1 m column before flow. For the junction test the incoming reach must be at least 30 m long with under a tenth of the largest arm's effective area. The earlier note's 147 of 267 compares against nominal width, a different test. The two known dry reaches near (46450, 72285) on 1/4 and (−241, 1011) on 7/0 now have wet centres throughout at steps 0, 150 and 900.

The fall checks cover ten starts. These are screens for likely gaps. Two landings still had zero matches. At the 6/0 lip the floating bridge is gone. From beneath, bright broad sheets still lose detail and the foam looks flat. The [water study](water-in-motion.md) explains the tests. The shader now carries position across the lip and time since departure along each sheet. The current mesh refreshes after the solver first sees changed edges, and the overhead mask follows the view's focus. Flat, supplied pools can still lose downstream motion. The animated fall carries no volume between pools.

For the film, a scratch recorder ran at a fixed 60 steps/s and captured 61 alternating frames after one second. At three heights in the 7/0 gorge, the best downward displacement of the moving pattern changed from **0, 0, 0** to **7, 12, 22 pixels per frame**. This measures motion in the picture, including perspective. Original on the left. See the window coordinates and error measure in the water study.

On 1/4 the largest river formerly stopped behind 40 dry blocks. From (44149, 73220) the new path reaches a depth of 55 m by face-connected water. The last stretch looks conspicuously straight. From (47525, 72756) another large river still ends in a pocket only 3 m deep. **130 outlets across the survey drain to enclosed sea cells.** Treat these as basins needing a spill, an outlet through a movable bar or a stated loss. A crater wall and a beach berm need different answers.

## What rock leaves behind

[Sea caves](cave-redesign.md) follow the main joint into the headland. Cross-joints shift the chamber sideways. The two walls lose different amounts of rock. Waves undercut the base, stronger beds interrupt roof retreat, and the waterway runs past dry benches. Keep only connected cuts and require at least twelve submerged floor columns with a ceiling at least 3 m above sea and 2 m of rock above it. The connection test reaches the submerged edge of the local carving area. It does not prove access to the ocean across the island.

The cave-only trial increased median roofed area across 16 starting caves from 62.5 to 161.5 m². Across the 83 islands, 119 old sites became 106. Thirteen discarded records had at most two roofed columns each. Seven replacements moved over 20 m. The existing spacing and seed rules also changed stacks or skerries on eleven outlying islands. The combined check found 24,595 carved columns, 19,039 with roofs. All marks, roof depths, edges and 9,058 nonempty aggregate cells at 2, 4 and 8 m passed. The same one-opening-per-column representation remains. It cannot yet show a passage under a passage.

[Geology](geology-in-game.md) found a false seam where younger lava rests on a worn surface. The two stacks now merge thin beds independently. The younger one starts on a whole lookup entry even at a fractional physical height. Old faults break and weaken the lower stack only. The selected block's geological explanation now precedes the surface explanation. On 14/4 at (−94499, −51979), height 84, scoria replaces a false siltstone seam. On 38/3 at (−53971, −65039), height 149, the basalt above the fault is intact.

Across ten islands with caps, 6,061 of 8,272 eligible fine samples originally disagreed with the first bed of the cover. After re-forming the ground, all 8,385 eligible samples agreed. The sample set changed because erosion changed. At 16 m, 99 sites on 33/10 differ from the fine kind where thin beds merge within the cover. Check the actual contact block before making a spring a permanent water source. The earlier survey found the expected contrast at only 71.1% of nearest blocks. Its separate finding that all 41 eligible coal sites lost to earlier rules is still open.

## What grows on the slopes

Keep the local [habitat](biomes-in-game.md) and ask which trees can live there. Eight new mixes cover high birch scrub, cool ridges and mixed woods, dry thickets, subtropical ravines, southern evergreen woods, wet shoulders and rain-soaked slopes. The coast, marsh, exposed grass and early succession keep their own rules. New birch, fir and tree fern rows test arrival across straits and suitable ground. The seven earlier trees still assume arrival. Distances, proportions and climate margins are trial values. The [Rishiri plots](https://www.jstage.jst.go.jp/article/rishiristudies/45/0/45_7/_article/-char/en), [Amami forests](https://kyushu.env.go.jp/okinawa/amami-okinawa/en/heritage-area/index.html) and [Yakushima vegetation](https://www.env.go.jp/nature/isan/worldheritage/english/yakushima/plant.html) guide the contrasts.

Repeat the [climate swap](natural-processes.md) while holding the terrain, island arrivals and draws fixed. Count only cells where the same forest site wins twice. On 7/0, shifting the climate inputs to 26° N changed the tree mix in **57,562 of 80,201** such cells. On 6/0 it changed 117,020 of 135,850. On 5/0 moving to 40° N changed 56,426 of 60,460. Repeating the actual climates gave zero changes. These are probabilities on the land grid. A walk is a separate check.

[Individual trees](woods-up-close.md) now take face-adjacent steps along branches. Some smaller shii spread towards an opening while tabu put more growth into an upright shoot. Scrub and tree ferns no longer supply storm timber. A lone stump is called a stump. New forms reuse existing materials. Cool woods with bamboo are easy to spot from ground level. Tree ferns under a dense canopy are difficult to distinguish. Wet evergreen forest needs more than a slight change of species shares. There is no seasonal leaf loss yet. The `flora` overlay shows climate mixes, grey where the site keeps its usual mix.

## What to build next

1. **Give two valleys different dry seasons.** Store the slow share in permeable rock over a mapped contact. Start at the first verified emergence and deduct that water exactly once. Check a dry reach, the spring below it, a permanent pool and a coastal loss. Then let an interrupted lip change the flow below it. Keep the annual balance as a check on the seasonal one.
2. **Connect an inland cave to that water.** Start on a raised limestone island with one sink, a soluble path, a spring and an abandoned higher passage. Give stacked openings explicit intervals. Check continuity, headroom, flooded sections, cuts and near/far agreement. For lava tubes use a dated flow, roofed channel, drainage and later collapse. The two origins should be distinguishable underground.
3. **Let floods build one low valley.** Keep a budget of coarse and fine material from erosion through deposition and export. Let bars grow on the inside of bends and banks retreat on the outside. Leave buried gravel when a channel moves. Test the disconnected mouths against spill height and the material of the barrier. Restore throughflow before relying on fish access.
4. **Grow a swamp with a history.** Track how often river water can reach the ground, how long roots stay saturated, where water comes from and how far salt penetrates. Compare a levee, seasonally flooded woodland, a reed backwater, a spring-fed fen and a rain-fed bog. Only build peat where organic matter survives decay over time. A cut should show the abandoned bed or sediment fan beneath it. See [wetlands and floodplains](wetlands-and-floodplains.md). The current reed marsh still uses a height proxy shared with cold-air pooling.
5. **Change how mountains were built.** All 38 ridge and inlet islands point 1–18° south of east. The [mountain trial](mountains-in-game.md) tied 28 of them to the volcanic front and reduced median misalignment from 31.6° to 8.9°. All retained landings, but one island lost 23% of its area. Keep this trial separate until the area and coast changes are judged. The median cone has 2.13% of its land in the upper fifth of its height, against 5.38% on Toshima and 8.39% on Mikurajima. Try successive vents at equal total volume with erosion between pulses. Look for buried valleys, broader shoulders and a weathered mantle feeding debris to the river.
6. **Make the forest floor remember the canopy.** In the separate woods experiment, projecting crowns reduced cover error from 30.9 to 7.0 percentage points. Measure its streaming cost, then test windthrow, sunlit regeneration, rotting logs and moss on sheltered wet rock. Return after a storm and check that one fallen tree explains the light, seedlings and debris. Repeat on hot, dry, wet and cool walks.
7. **Test larger drainage separately.** The larger-land work remains on `play`. Isolate the land dependencies before trying a river across regions. Check the same discharge and sediment at the seam with both sides formed in either order. Keep the current island controls for comparison.

## Repeatable checks

Run `odin check src -vet-unused`, `./build.sh` and `./build.sh test`. All five tests passed. [The tests](../../../src/forming_test.odin) exercise water accounting, routes through sea cells, tree arrival, fractional lava contacts and deterministic formation including brook and cave checks. The previous two hashes still matched on the original fields. Extending the hash to include mixes, routed water, stream and fall geometry and hollow spans deliberately changes `GOLDEN` to `4b31a65c501cd14d` and `42e342c3f8eab42b`. The neighbour matched on a worker and the calling thread.

All five 1024² maps differed from the parent. A repeat of 7/0 on the new build matched byte for byte. Changed RGB pixels against the parent were 859 on 7/0, 1,514 on 6/0 and 3,094 on 1/4 with unchanged land counts and summit heights. Over the corrected caps they were 173,419 on 14/4 and 96,345 on 38/3. The respective summit heights changed from 135 to 132 m and 165 to 166 m. These are whole map differences, including labels. The cap islands are outside the ten-world water sample.

| Hidden bench | Worst game work, original → current | Frame intervals over 12.5 ms, original → current | Worst current interval |
|---|---:|---:|---:|
| Forest flank | 7.63 → 10.72 ms | 8 → 11 | 16.67 ms |
| Down through cloud | 6.47 → 7.22 ms | 5 → 2 | 16.67 ms |
| Overhead cut | 7.98 → 6.88 ms | 4 → 5 | 16.67 ms |

One pass of the [three standard benches](../../../AGENTS.md) per build. The work stayed under budget. The interval target was missed in 18 of 4,062 frames in the new build. A separate eight-second stationary run looking at the 7/0 waterfall (`--bench=8 --day=80 --hour=12 --weather=0 --fly --speed=0 --pos=-1257,41,-2109 --look=189,15`) gave worst work of 2.92 and 2.64 ms respectively. Neither run had a late interval there.

For stills, use `build/odincraft --shot=out/view.png --near=0 --size=720x450 --weather=0 --day=140 --hour=12` with these options. Later day and hour flags override the defaults.

| Location | Options |
|---|---|
| Cave from the sea | `--seed=3 --day=95 --hour=8 --fly --pos=3373,2,1371.5 --look=-81,5` |
| Same cave cut open | `--seed=3 --day=95 --over=3347,1367 --span=49 --tilt=82 --cut=2 --bare` |
| Looking out | `--seed=7 --day=95 --hour=16 --fly --pos=2030.5,0.4,-2384.5 --look=-40,4` |
| Brook | `--seed=1 --island=4 --over=46444,72286 --tilt=85 --span=62 --bare` |
| Confluence | `--seed=1 --island=4 --over=45130,72007 --tilt=81 --span=160 --bare` |
| Outlet | `--seed=1 --island=4 --over=44150,73304 --tilt=90 --span=400` |
| Lip | `--seed=6 --fly --pos=-2018,44,1195 --look=200,-48 --after=2` |
| Gorge | `--seed=7 --fly --pos=-1257,41,-2109 --look=189,15 --after=1` |
| Cool slope | `--seed=6 --above=592.5,0.1,816.5 --look=253,6 --hour=10` |
| Tree ferns | `--seed=5 --above=-994.5,0.1,-1168.5 --look=230,18 --hour=10` |
| Basalt over fault | `--seed=38 --island=3 --over=-53971,-65039 --tilt=90 --cut=150 --span=92 --cursor=720,450 --why` |
