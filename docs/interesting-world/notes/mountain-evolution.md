# How an island acquires its skyline

[Ten paired views](../../../out/living-mountains/compare.html) · [Camera commands](../../../out/living-mountains/cameras.log) · [Earlier study](mountains-in-game.md) · [Japanese comparisons](real-islands.md)

On seed 3, approach island 7 from the south. Before, the cone climbed to two little points. Now a second shoulder stands to the right. Its vent opened 724 m from the first, after 490,000 years of uplift and incision. It laid 122 m at its centre on ground already cut by streams. From the same strait, the long islands run nearly north to south. The wind and swell still come from their old directions.

These comparisons isolate the mountain changes against the local snapshot in `out/living-world/before`. They exclude the concurrent drainage, cave and forest changes. The pictures are for the owner to judge. All local outputs are ignored by Git.

## What sets a range's direction

On ridge and inlet islands, sample the signed distance to the volcanic front 12 km east, west, north and south. Require all samples to be on the same plate and the gradient length to be between 0.25 and 1.5. A distance field away from sharp bends would give 1. Take the tangent as the strike. Where that fails, use the direction of equal crustal thickness if the paired differences exceed 100 m in combination. Repeat over 6 km if needed. In the remaining cases draw an angle from the island seed. The startup line gives the source and angle.

The original shore, ground and uplift occupy the same rotated frame. The centre of uplift wanders along strike. On a clear front the crest lies towards the trench. The outer flank gives up 6–16% of its width to the back slope. Waves, runoff and local rock then act in world coordinates. The strike estimates a regional tendency. It does not measure a fault or the local bedding.

For seeds 1–10 I measured the principal axis of all 16 m cells at least half as high as the summit. Thirty islands had a front direction, five a crustal direction and three used the local draw. Across the **35 with regional evidence**, median deviation from strike fell from **32.6° to 7.1°**. Of all 38, 19 now run within 30° of east–west, down from 38. On 3/1 the axis turned from 4.8° south of east to 78.3° north of east. Sheltered landing sites there fell from 13 to five.

All 38 retained sheltered landing sites, with at least four each. Median absolute area change was 3.74%, worst 15.9% lost on 8/4. Median crest drop was 0.88 m versus 0.90 m before. Stream density stayed at 1.36 km/km². On the home island 7/0 ([old map](../../../out/living-mountains/original-7.png), [new map](../../../out/living-mountains/final_bin-7.png)) the summit moved 1.63 km west and sheltered sites increased from 26 to 31.

## Two volcanic histories

A cone begins with a wider high shoulder and slower, broader uplift. A smaller vent erupts off centre at 16 m resolution before the final sea rise. Only the original vents contribute to uplift. That also keeps a future dome from raising the older rock before it opens. The later deposit uses the actual ground at eruption time. The growth parameters are estimates. Above-sea rock volume changes with them.

| Cone measurements | Earlier median, 8 | Now, 8 | Toshima | Mikurajima |
|---|---:|---:|---:|---:|
| Land, km² | 14.30 | 15.51 | 4.12 | 20.52 |
| Summit, m | 802 | 717 | 506 | 848 |
| Mean height / summit | 0.31 | 0.37 | 0.35 | 0.46 |
| Land above 80% of summit | 2.13% | 4.59% | 5.38% | 8.39% |
| Median slope there | 34.7° | 25.1° | 26.9° | 24.3° |
| Median relief in 240 m, m | 133 | 141 | 112 | 155 |
| Land over 60° | 0.70% | 0.88% | 1.26% | 2.52% |

Japanese figures use [国土地理院 elevation tiles](https://maps.gsi.go.jp/development/demtile.html) resampled and processed in the earlier study. The new median slope fits those examples. The area high on the mountain still falls short, and the cliffs are scarce. Island 3/7 alone reaches 7.91%. Median above-sea cone volume grew from 3.50 to 4.42 km³.

For crater islands a wider original volcano supports the rim before collapse. The five islands' median area rose from 3.88 to 5.47 km² and summit from 311 to 441 m. Aogashima measures 5.96 km² and 420 m. The largest change was **3/2, from 1.71 to 4.45 km²**. The floor rose from −44.7 to +98.6 m before sea rise. Its enclosed sea disappeared. The rim is still very circular, and the model still treats ground below sea level as ocean at sea rise. Other seeds may have disconnected water.

## What survives weathering

The erosion grid carries a weathered fraction of the upper two metres. Each step grows it towards one at the existing bare-rock soil formation rate, modulated by erodibility. Incision replaces weathered material with fresh rock. With growth and cut in metres, the implicit update is `(2 × old + growth) / (2 + growth + cut)`. Fresh volcanic deposits and wave-cut platforms start at zero. Refinement carries the fraction down to the finer grid. On ranges and ash-covered volcanoes the resulting mantle increases creep on gentle ground. Soil made in place scales from 55% to 100% of its earlier depth. Flood silt is independent. These are working estimates, without explicit soil transport or a mineral balance.

I compared [83 paired grids](../../../out/living-mountains/final.csv) across the ten seeds. All 28 worn, raised and reef elevation arrays were byte-identical. Soil can still differ. The 55 mountain grids all matched on repeat. Across their 5,001,926 positive cells the median weathered fraction was 0.749, with the middle half between 0.561 and 0.870. Every value was finite and within bounds. No island lost its last sheltered landing. The eight cones and five craters had none in either run.

Reproduce the views with `--day=80 --weather=0 --hour=9 --pace=0 --size=1440x810 --near=0` and a hidden `--shot=out/view.png`. Use `--seed=3 --island=7 --pos=63973,14,-46129 --look=0,3` for the cone or `--seed=3 --island=2 --over=56359,-1671 --span=5100 --tilt=56 --turn=0` for the crater. The two summit views on 7/0 follow the highest block, so their world positions differ.
