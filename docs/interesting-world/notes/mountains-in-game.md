# Mountains from the strait and from the summit

Research on `main` at `3714ab6`, 2026-12-19. All experiments stayed in scratch. The owner has yet to judge the pictures.

**Start with which way the mountains run.** Across ten worlds, all 38 ridge and inlet islands have their high ground running **1° to 18° south of east**. From one strait to the next the player keeps meeting the same arrangement of long and short slopes. A small change to the direction of uplift and the island outline broke that pattern. It also changed which valleys make good landings.

**For volcanoes, measure how much mountain stands near the top.** All eight cones passed every comparison printed on startup. Just 1.63–2.66% of their land lies above four fifths of summit height. On Toshima it is 5.38%, on Mikurajima 8.39%. The difference is obvious from the sea. At the summit, on foot, the same forest hides almost all of it.

[Open the matched pictures](../../../out/mountain-review/compare.html) on the machine where this was run. The pictures, logs, grids and scripts are local under `out/mountain-review/`, ignored by Git. [Camera commands](../../../out/mountain-review/cameras.log) are relative to that directory. The unmodified game pictures use `../nature-review/odincraft`. In the Japanese comparisons only the relief comes from Japan. All have game rock, vegetation and light.

## A compass built into the mountains

I took every cell at least half as high as the highest point above sea level, then measured the long axis of their positions in metres, giving each cell equal weight. This is the first principal axis, a line through the mass of high ground. It counts separate tops together. It says nothing about the bearing of an individual spur.

| Ground measured | Number | Median angle from east–west | Median length / width |
|---|---:|---:|---:|
| Ridge | 7 | 5° | 3.98 |
| Inlets | 31 | 10° | 4.47 |
| Hahajima window | 1 | 67° | 2.94 |
| Chichijima window | 1 | 87° | 2.48 |

Length / width is the ratio of standard deviations along the two principal axes. Even at 30% and 70% of summit height, all 38 generated axes stay within 22° of east–west. Seed 7's start reaches 6.72 times as long as wide at half height. This result concerns the two common long-range kinds. A near-round cone has no meaningful long axis.

In [land.odin](../../../src/land.odin), `record_phases` uses the regional history to set rates and durations. `uplift_at` still puts a single range along x, at a negative z offset for both kinds. The sine bend always passes through zero with a positive derivative in the middle. The outline in `shore` can shear, but its long dimension also favours x. The asymmetry is built in before any stream starts cutting. Erosion gives each valley detail and preserves this larger arrangement.

The Japanese examples are pieces of the same forearc high, the [Bonin Ridge sampled by IODP Expedition 352](https://publications.iodp.org/scientific_prospectus/352/352sp_6.htm). Their near north–south orientation is no global target. The useful resemblance would be that neighbouring islands share a regional direction, and that the direction changes around an arc.

### Turn the uplift before the first stream forms

In a scratch copy I read the **signed** distance to the volcanic front from [known_at](../../../src/known.odin) at four points, 12 km each way east, west, north and south. Take the vector of east minus west and south minus north. Its perpendicular gives a direction along the front. I projected the outline ellipse and the along-range and across-range coordinates of uplift into that frame. The boundary of the region, irregularities in the shore, rock, wind and waves stayed in world coordinates. I reran forming from the beginning with the same sites and seeds.

I kept the original direction if any sample lacked a front or the vector length was at most 6 km over the 24 km baseline. Both distances are trial choices. Ten islands fell back and their height grids matched byte for byte. On the other 28, measured in pairs, the results were as follows.

| Measure | Current | Turned |
|---|---:|---:|
| Median angle between high ground and proposed direction | 31.6° | 8.9° |
| Islands within 30° of east–west | 28 | 12 |
| Median land area | 23.0 km² | 23.1 km² |
| Median summit | 481 m | 485 m |
| Median drop at a crest | 0.94 m | 0.94 m |
| Median height above a stream | 56.5 m | 57.5 m |
| Median livable share | 30.5% | 29% |
| Median sheltered landings | 15.5 | 14 |

See seed 3, [inlets today](../../../out/mountain-review/shots/s3i0-plan.png) and [turned](../../../out/mountain-review/rotatedshots/s3i0-plan.png), then the neighbouring [ridge today](../../../out/mountain-review/shots/s3i1-plan.png) and [turned](../../../out/mountain-review/rotatedshots/s3i1-plan.png). North is up in all four. The two ranges now run roughly together northeast to southwest. The inlet island's landings went from 12 to 30 and the ridge's from 13 to 3. All 28 kept at least three. Seed 5 island 2 lost 23% of its area. [Paired results](../../../out/mountain-review/rotation.log) include the outliers.

**My first change would be to carry a local bearing in the island record.** Try the tangent of the regional outer high on the forearc. Check several sample spacings and reject points spanning different plates or competing fronts. A front can lie far away on a different structure. Where it gives no direction, test the long axis of the local uplifted area or its mapped structure. Keep wind in world space. Take the sign of the offset from which side faces the trench, and let along-strike changes in uplift interrupt the range at passes. The trial only turns the range. It leaves the same bend, same offset sign relative to the front and same single band of uplift. The trial shows we can control direction. It leaves the accuracy of the geological proxy open.

## Where the relief is missing

I resampled six Japanese windows and formed all 83 islands around the starts of seeds 1–10, without forcing a kind. Each generated row gives medians across islands. The table uses **the upper fifth of the height**, all ground at least 80% as high as the island maximum. The share of land there and the slope there describe the breadth of a summit and how steeply it falls away. Relief is the median local vertical range in a square centred on each land cell, with sea at zero.

| Island or kind | Land km² | Top m | Upper fifth, % of land | Slope there | Relief in 240 m | Relief in 1,008 m | Land over 60° |
|---|---:|---:|---:|---:|---:|---:|---:|
| Toshima | 4.12 | 506 | 5.38 | 26.9° | 112 m | 414 m | 1.26% |
| Mikurajima | 20.52 | 848 | 8.39 | 24.3° | 155 m | 499 m | 2.52% |
| Cone × 8 | 14.30 | 802 | 2.13 | 34.7° | 133 m | 408 m | 0.70% |
| Aogashima | 5.96 | 420 | 4.54 | 21.7° | 162 m | 332 m | 2.93% |
| Crater × 5 | 3.88 | 311 | 2.44 | 39.1° | 157 m | 286 m | 1.29% |
| Kōzushima | 18.57 | 570 | 8.11 | 16.7° | 107 m | 292 m | 1.86% |
| Domes × 4 | 18.64 | 632 | 9.11 | 17.0° | 121 m | 398 m | 0.31% |
| Hahajima window | 17.75 | 458 | 3.10 | 27.4° | 118 m | 281 m | 1.90% |
| Ridge × 7 | 27.85 | 552 | 2.11 | 28.5° | 122 m | 314 m | 1.34% |
| Chichijima window | 24.50 | 320 | 4.47 | 19.4° | 96 m | 233 m | 0.80% |
| Inlets × 31 | 21.73 | 455 | 1.62 | 28.0° | 112 m | 289 m | 1.13% |

The [first comparison](real-islands.md) measured a different generator. Since then the sea has cut the coasts, the vents have built the volcanoes and ash has softened their crests. Raising every peak or sharpening every ridge now would make several kinds worse. The two arc windows are contextual comparisons. Hahajima runs off the square, Chichijima includes nearby land and the inlets kind also aims at part of Tsushima.

### A cone that passes every startup test

Look south to north from the sea at [seed 3 island 7](../../../out/mountain-review/shots/s3i7-sea.png) and [Mikurajima in its place](../../../out/mountain-review/realshots/s3i7-sea.png). The first climbs to a small double point. The second has a long high shoulder, several intervening saddles and a high wall at the sea. The respective summits are only 37 m apart in elevation. Above four fifths of each summit there are **0.33 versus 1.72 km²**. The volumes above sea level are **4.23 versus 8.06 km³**. Across all eight cones the high share runs from 1.63% to 2.66%. The two Japanese examples differ greatly in size. Keep both in view when deciding which shapes are missing.

[JMA describes Mikurajima](https://www.data.jma.go.jp/vois/data/tokyo/337_Mikurajima/337_index.html) as a dissected main volcano with a group of younger domes to the southeast, sea cliffs reaching 500 m and about 8.2 km³ above water. [Toshima](https://www.data.jma.go.jp/vois/data/filing/souran_eng/volcanoes/059_toshima.pdf) has distinct late lava flows going north-northwest and northeast. The current `cone` row builds once at one vent. Both the construction in `vent_top` and the later swelling in `uplift_at` favour the same centre with the same radial exponent.

I changed one input per run on those same eight sites. Each run repeated all the erosion, so the channels and occasional slide could move.

| Trial, medians | Summit | Land | Upper fifth | Slope there | Crest drop | Over 60° | Livable |
|---|---:|---:|---:|---:|---:|---:|---:|
| Current | 802 m | 14.30 km² | 2.13% | 34.7° | 0.82 m | 0.70% | 3.5% |
| Ash creep minimum 0.35 → 0.70 | 846 m | 14.23 km² | 2.19% | 34.0° | 0.49 m | 0.44% | 4% |
| Vent exponent 0.7–0.9 → 1.1–1.3, affects both stages | 821 m | 18.04 km² | 3.22% | 27.4° | 0.90 m | 1.04% | 3% |
| Swelling exponent alone set to 1.5 | 863 m | 14.34 km² | 3.42% | 29.4° | 0.85 m | 1.13% | 2% |

[More creep](../../../out/mountain-review/softshots/s3i7-sea.png) rounds the individual divides yet leaves a pointed peak. [Changing both exponents](../../../out/mountain-review/roundshots/s3i7-sea.png) gives this seed almost exactly Mikurajima's area and height, 20.64 km² and 854 m. It still has less than half as much high ground, 0.74 km². [Changing swelling alone](../../../out/mountain-review/swellshots/s3i7-sea.png) improves the high share at a cost in livable ground. None of these trials holds erupted volume or integrated uplift constant.

**Next experiment.** Keep a simple young cone. At an older centre use some of the same eruptive budget on a flank vent, or a later group of domes where the eruptive history supports them. Let the first drainage develop before the next pulse fills part of it. Compare equal above-water volume as a control, measure the width and asymmetry of the high ground, and look for a buried valley ending against the younger shoulder. Two code details matter here.

- Vent reach, separation and crater radius all scale with the region's width while build height stays in metres. Double the region side and a given build reaches twice as far, at half the nominal grade. Test physical vent dimensions separately from the region that contains them.
- `uplift_at` sums every planned vent when each grid is made. A later dome can contribute to swelling before it opens. If this is meant to be early intrusion, give it a start time. Otherwise activate its contribution in its phase and keep `built`, future rock offsets in `wear` and refinement consistent.

### The crater can become an inland sea

[Seed 3 island 2](../../../out/mountain-review/shots/s3i2-overview.png) has a wooded islet in a nearly circular ring of water. [Seed 1 island 2](../../../out/mountain-review/shots/s1i2-overview.png) has a wooded floor. Compare [Aogashima](../../../out/mountain-review/realshots/s3i2-overview.png) at the same span. There the high wall occupies one part of a longer island, with substantial older ground beyond it. [JMA records](https://www.data.jma.go.jp/vois/data/tokyo/322_Aogashima/322_index.html) an older northern volcano, a large crater 1.5–1.7 km across, then eruptions in 1780–85 that built the inner cone and buried two lakes with lava.

On 3/2, the sampled low rim minus the collapse depth gives a floor at **−44.7 m**, before the final sea rise. `land_form` sets cells at or below zero to sea. I dumped the final sea mask and flooded it from the region edge with eight neighbours. **5,154 sea cells, 1.319 km², have no surface path to the ocean.** The lowest route out crosses ground at about +24.5 m on this grid. Startup says the deepest hollow is 14 m because it treats the inner water as a sea boundary. This was the only one of the five craters with a kilometre-scale enclosed sea. The appearance of a lake is plausible. A connection through the rock, or an independent lake level and water supply, has yet to be established.

In scratch I divided only the first edifice's flank range by 1.2, increasing its nominal reach 20%. [The same view](../../../out/mountain-review/broadshots/s3i2-overview.png) now has a dry floor, 4.54 km² of land and a 300 m summit. Across five craters median area rose from 3.88 to 5.92 km² and summit from 311 to 410 m. Yet upper slopes still ran 36.6° against 21.7°, land over 60° fell to 0.81%, and 3/5 grew to 640 m. A bigger base alone preserves the circular plan.

**I would first distinguish an ocean connection, a porous sink and an enclosed basin.** Test connectivity at collapse and changes of sea level before wave cutting. Recheck the unconditional sea surface in [ground](../../../src/gen.odin) and local water too. For a first small change restricted to dry craters, require a physically supported floor above the anticipated sea and allow a breach where the actual sill is cut. Then test a surviving older flank, an offset collapse and a late lava flow that fills part of the basin. Compare floor elevation, lowest escape saddle, wall relief by sector and the inner cone's prominence. A single hollow depth can hide the entire failure.

### Domes and the ground underfoot

On [2/6 from above](../../../out/mountain-review/shots/s2i6-plan.png) the vents are legible as overlapping round lobes, with a conspicuous pale scar. [Kōzushima](../../../out/mountain-review/realshots/s2i6-plan.png) has narrow connections and deeply indented bays. The upper slopes already agree well in the table. The gap is how the masses join and how much sea reaches between them. [JMA's sequence for Tenjōsan](https://www.data.jma.go.jp/vois/data/filing/souran_eng/volcanoes/061_kozushima.pdf#page=4) includes pyroclastic flows and surges, then a cone, then a dome. Try separating the ages of the older four to six simultaneous vents and letting the sea and streams work between groups. Check that occasional sheltered landings survive. The Japanese model also contains human shore works.

From the default [East Top at 320 m span](../../../out/mountain-review/shots/s7i0-top.png), the broken crest and steep side read well together. [From 180 m south](../../../out/mountain-review/shots/s7i0-shoulder.png) broad, smooth, banded faces meet the trees with little interruption. [Looking back from the top](../../../out/mountain-review/shots/s7i0-foot.png) a gap frames the valley, spur and bay. On [the 811 m cone](../../../out/mountain-review/shots/s3i7-foot.png) and [the GSI summit](../../../out/mountain-review/realshots/s3i7-foot.png) the same view mostly gives trunks and litter. [Hiding leaves](../../../out/mountain-review/shots/s3i7-bare.png) still leaves a forest of trunks. These are single fixed points. They say little about a whole walk.

The scale matters. At a distance the game reads successively averaged versions of the formed relief. Near the player, [ground](../../../src/gen.odin) interpolates it, shapes ledges within beds, shifts exposed faces by up to a metre along joints and adds small rises and hollows. [Slope lighting](../../adr/0002-faces-are-lit-by-the-slope-they-are-cut-from.md) helps the steps read as a slope. This explains why a very broad face can look smooth despite detailed blocks. The paired pictures suggest two separate tests, one for the silhouette across a strait and one for interruptions along a face over the last hundred metres.

[The erosion loop](../../../src/erosion.odin) routes to one of eight neighbours after priority flooding. It cuts with rock-dependent stream power proportional to square root of effective area times slope, limits the drop along the receiver, diffuses the surface with four neighbours and works the coast. It runs on 64, 32 and 16 m cells for these high islands. Rain on the final relief comes later. There is no channel threshold in ordinary incision. The 0.12 km² comparison and 0.02 km² stream tracing thresholds serve other purposes. The median ratio of time on the finest grid to estimated response time among the 73 islands reporting it is 0.14. The final valleys inherit much of their shape. That is intentional.

**A change a walker could see.** Test small shallow failures in converging heads above streams. [The existing slide](../../../src/events.odin) picks at most one major failure through a strong cap. [Field work on Izu Ōshima](https://www.jstage.jst.go.jp/article/tjgu/38/3/38_265/_article/-char/en) found a shallow slip in tephra above less permeable loess and measured positive pressure during a later storm. This supports a separate shallow process. It supplies no universal rainfall threshold.

Use the thickness of the loose mantle, permeability contrast, convergence, slope and a dated storm to select connected scars on one flank. Route the displaced material down the existing drainage to a local break of slope or the channel. Keep a thickness and age so the cut, a narrow tongue of debris, wet ground and regrowth all agree. Limit removal by available mantle and account for what leaves the reach. Let the metre-scale [ledges and scree](../../../src/gen.odin) show where the mantle was stripped. Check from above and along a walk whether a person can follow the deposit back to the scar. Keep old erosion separate from the present-day [valley water balance](natural-processes.md).

## How to repeat the comparison

- Source for real relief is **国土地理院 (Geospatial Information Authority of Japan)**, processed from [PNG elevation tiles](https://maps.gsi.go.jp/development/demtile.html), DEM10B zoom 14. I used the six centres in [real-islands.md](real-islands.md), local WGS84 metre offsets, bilinear samples every 4 m and area averages to 16 m, dropping pixels with at most half valid weight. This run kept the window edges. Resolution smooths narrow crests and cliffs. Six windows give examples only.
- [Extraction](../../../out/mountain-review/dem.py), [measurements](../../../out/mountain-review/metrics.py), [summary](../../../out/mountain-review/result.log), [axis trial](../../../out/mountain-review/rotate.py) and [Japanese relief substitution](../../../out/mountain-review/landscape.py) are in scratch. A survey-only copy dumped `land.z[0]` after forming. The island, slope and comparison lines matched the earlier reports on all 83. The geometry mask is positive elevation. Four sub-metre cells on three ridge islands were positive despite a sea flag. Slope is the centred gradient away from sea neighbours. The startup line labelled median slope uses steepest descent instead. Crest drop is the game's reported four-neighbour measure for divides over 5°.
- In the three Japanese renders I substituted elevations before final routing, kept the host island's generated rock and climate, skipped its artificial slide, supplied a synthetic offshore slope and gave Aogashima a sink at the measured low floor. The game still adds its own ledges, rivers, soil and trees. The sink location was a choice for rendering. Read the large shapes only. No block-scale surface was surveyed.
- All shots used hidden `--shot`, `--day=80 --hour=9 --pace=0 --weather=0 --size=1440x810`. Sea views are 4,500 m south of the region centre at `--pos` height 14, looking north at +3°. Above views point north with span and tilt 5,100 m / 56°, 12,500 or 16,600 m / 79°, or 320 m / 42° over the highest cell. The summit view uses `--above=x,1,z --look=180,-12` at that cell. The shoulder uses 32 m above ground 180 m south, looking north at +8°. The above camera follows local height, so two equal spans can have different eye heights. All 72 frames were taken unseen. The exact trial inputs are in [the crater and creep script](../../../out/mountain-review/exp.py) and [the vent and swell script](../../../out/mountain-review/exp2.py).
