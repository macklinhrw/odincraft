# A valley from its river and from its divide

20 December 2026, seed 7 on Linux x86-64. The original is `9087072`. This review changes the mainland between the continental survey and the blocks. The 512 m continent map and the starting island map both reproduced byte for byte.

The [Garden Wall and Flinsch Peak photographs](https://www.nps.gov/articles/nunataksareteshorns.htm) by Jacob W. Frank show a long serrated divide, a saddle and a peak with several steep faces. The [Tunnel View photograph](https://www.nps.gov/places/000/tunnel-view.htm) shows forest continuing between the walls of Yosemite Valley. I used those views to choose what to look for. The measurements come independently from [Mapzen elevation tiles](https://registry.opendata.aws/terrain-tiles/), with [source credits](https://github.com/tilezen/joerd/blob/master/docs/attribution.md).

## What changed

The northern mountains already had steep flanks. Close to the divide the slope approached zero, and with it almost all the smaller relief disappeared. The new height function uses the height above eight surrounding samples 1.8 km away and the area draining through the point. Opposing faces meet along bent contours, and smaller notches break up the crest. The local erosion starts on this same ground. This models the shape of a divided ridge. It cannot reconstruct a glacier's history from that shape.

The first longer ridges left 6.2% of the northern sample in hollows over 20 m deep. Tapering them into channels, limiting the depth of the intervening cuts and carrying tributary floors into the flight view brought that to 0.17%. This measure includes lakes and depends on where the window ends.

There was also a separate failure in the valley. Over 294 samples around the river camera the local surface fell as much as 859 m below the flight surface. A 16 m overlap left open sky. The local simulation now works above a resistant floor under high ground. Drawing allows for the remaining difference at the 4 m to 8 m handoff. The seam test samples both levels on either side of a tile boundary.

## What the numbers can tell us

Each window covers 32.768 km square. The [survey procedure](../../../tools/README.md#alpine-terrain-at-64-m) defines the profiles, prominence and slopes. These are crossings of prominent crests on profiles. One long ridge can contribute many crossings.

| Window | Crossings per 100 km | Drop at 512 m | Flatter than 10° in upper quarter | Ground in hollows deeper than 20 m |
| --- | ---: | ---: | ---: | ---: |
| Northern massif, original | 11.0 | 95 m | 29.3% | 2.77% |
| Northern massif, revised | 13.1 | 231 m | 10.0% | 0.17% |
| Western range, original | 7.2 | 108 m | 15.4% | 2.39% |
| Western range, revised | 8.2 | 199 m | 9.6% | 0.13% |
| Starting valley, original | 7.0 | 77 m | 27.7% | 1.78% |
| Starting valley, revised | 7.7 | 118 m | 18.1% | 0.44% |
| Southern highlands, original | 5.2 | 67 m | 23.7% | 1.49% |
| Southern highlands, revised | 6.5 | 155 m | 13.7% | 0.27% |
| Glacier National Park | 12.8 | 252 m | 4.7% | <0.01% |
| Mont Blanc | 10.8 | 223 m | 5.5% | 0.08% |
| Aoraki / Mount Cook | 13.1 | 255 m | 8.2% | 0.03% |
| Yosemite | 3.9 | 117 m | 27.0% | <0.01% |

The original shortfall was clearest in how slowly the ground fell away from a crest. The northern range now has a similar drop to the high alpine examples but still has more gently sloping high ground. The western sample includes foothills and has fewer crest crossings. The real windows themselves vary widely. These are selected examples on one game seed.

## Repeat the views

Use the standard build with `--seed=7 --near=0 --fly --size=1440x810 --shot=out/view.png` and one camera line. Each pair uses the same lens, time and weather. The river camera follows the ground. The two high cameras stay at the same absolute elevation.

| View | Camera |
| --- | --- |
| Northern ridge | `--pos=158500,3270,-720210 --look=100,-8 --hour=15.6 --weather=0.07` |
| Western wall | `--pos=-75100,2850,-655600 --look=241,-14 --hour=8.7 --weather=0.09` |
| Above the river | `--above=153780,80,-712850 --look=12,6 --hour=8.4 --weather=0.12` |
| Riverbank | `--above=153780,3,-712850 --look=11,12 --hour=8.4 --weather=0.16` |
| Cirque | `--above=163156,14,-723546 --look=178,3 --hour=7.7 --weather=0.24` |
| First light | `--pos=163720,2995,-724030 --look=190,-3 --hour=6.64 --weather=0.32` |
| Valley from the south | `--pos=153480,1610,-711930 --look=11,-8 --hour=7.95 --weather=0.06` |

## Checks on this machine

The Linux offscreen build on the RTX 3090 passed all 28 tests. At the four-tile cluster the 4 m and 8 m ground samples differed by at most 25.3 m. There were no additional hollows deeper than 2 m along the shared edges. The island hashes stayed the same.

The three standard routes missed the 12.5 ms frame-interval goal. Across two runs the medians stayed at 8.33–8.34 ms. The worst frames were 99–195 ms over the forest, 25–84 ms through cloud and 73–85 ms from above. The previous build also missed the target on every route. A single timing comparison cannot establish how much of the variation came from this change.

## Glacial valleys and rock faces

The next pass starts from `be20a41`. In the northern sample the old ice survey already showed strong scour, but the detailed ground gave the small stream a V-shaped channel. The [Yosemite geology exhibits](https://www.nps.gov/yose/learn/nature/geology-exhibits.htm) describe sediment filling the valley floor and fractures guiding the shape of the walls. The [National Park Service account of hanging valleys](https://home.nps.gov/articles/ushapedvalleysfjordshangingvalleys.htm) explains why smaller tributaries can meet the side of a deeper trunk well above its floor.

The detailed ground now follows the surveyed drainage, rounding bends toward the larger upstream arm. Scour and contributing area govern how much rock can be removed. A gently inclined floor meets a steeper apron and a curved wall. A deeper trunk can truncate a side spur. Two scales of fractures vary the wall position. On the blocks, major joints follow the regional strike and cross the beds. The slate on the west wall splits at 0.3 m intervals, so it can have large clefts even where its individual slabs are too small to draw. The surface shading follows the exposed stone and scree. This is a terrain model based on earlier scour. It does not evolve ice thickness or transport glacial sediment in play.

### Cross sections

The [survey](../../../tools/README.md#alpine-terrain-at-64-m) measures the width between the walls at five heights above each section's own bed. Each entry is a median in metres across 21 sections, except for two missing crossings at 800 m in Yosemite. These are dimensions of the selected stretches. The game valley is smaller. All widths come from the 64 m terrain and are rounded outward to the next pair of interpolated samples.

| Valley | +15 m | +50 m | +150 m | +400 m | +800 m |
| --- | ---: | ---: | ---: | ---: | ---: |
| Northern valley before this pass | 208 | 336 | 576 | 1,072 | 2,112 |
| Northern valley after this pass | 752 | 896 | 1,104 | 1,376 | 2,176 |
| Yosemite | 1,136 | 1,424 | 1,664 | 2,352 | 3,696 |

The ratio of median widths at 50 m and 800 m rose from 16% to 41%. In Yosemite it is 39%. The game still has a steeper middle wall. The wider floor had little effect on the upper divide. Across the northern window the crest count went from 13.1 to 12.9 per 100 km, the median drop from 231 to 234 m and the area in hollows deeper than 20 m stayed at 0.17%.

For the same light and lens, repeat the valley, river and riverbank cameras above. To see the outcrop up close use `--above=153077,24,-712856 --look=353,6 --hour=8.4 --weather=0.01`. Look across at the upper wall with `--pos=153744,895,-712805 --look=334,16 --hour=7.85 --weather=0.02`.

For the view compared with the [Tunnel View photograph](https://www.nps.gov/places/000/tunnel-view.htm), use `--pos=153655,839,-711788 --look=12,5 --hour=7.56 --weather=0.42,3480`. The game camera looks up its own valley. Its side gullies look more regular than those in the reference.

### Regressions checked

An early cut gave a gently flowing mapped river a second low path. The southern four-tile test lost its crossing. Tapering the ice cut on these reaches with the existing floodplain-to-gorge transition restored the 12.6 m³/s crossing. The two sides differed by 0.010 m in stage. The 95th percentile soil-depth difference fell from 0.655 to 0.081 m. All 30 tests passed, including the unchanged island hashes and terrain overlap limits. The starting island and 512 m continent maps matched the previous build byte for byte.

On Linux offscreen Vulkan with the RTX 3090, all three standard routes had 8.33 ms median frame intervals. The worst frames were 95.85 ms over the forest, 37.06 ms through cloud and 61.48 ms with the cut from above. All three still exceeded the 12.5 ms goal. These routes test the starting region. They do not measure a flight through the new valley.

A separate flight over 1.2 km of the northern valley gave an 8.33 ms median on both builds. The 99th percentile changed from 33.11 to 17.73 ms and the worst frame from 66.69 to 26.60 ms. The new build still had 46 of 913 measured frames over 12.5 ms. The visible face and creature counts differed between builds, so this one run per build cannot isolate the cost of the terrain changes.

```sh
build/odincraft --fly --size=1440x810 --near=0 --pos=153480,1610,-711930 --look=11,-8 --hour=7.95 --weather=0.06 --speed=120 --bench=10
```

## Middle slopes

The west wall in `c3ef4fb` rose almost straight out of the valley. The [Yosemite geology exhibits](https://www.nps.gov/yose/learn/nature/geology-exhibits.htm) show fallen rock at the feet of cliffs. In the game a spur now has a short apron and a fractured wall can have a long one. Its starting grade is the same as the rubble below a ledge, about 34°. A curved section joins it to a steeper face. Continuing along the tangent keeps the middle of the wall from turning into another cliff farther up.

The drainage grooves on the uncut hillside also cut the wall. They fade out on the lower apron. Where the ice cut exposes a wall, loose stone from the local beds spreads farther below the grooves. More ground keeps its soil in the gaps. The resulting scree is a surface estimate. The model does not track the volume of rock transported down each chute.

### Angles of the two walls

Take the first crossing of each contour on each side of a section. Subtract the distances of two crossings on the same side and use that run with the height difference to get the angle from horizontal. The [survey](../../../tools/README.md#alpine-terrain-at-64-m) uses the same 21 sections and 64 m grids as above. Each cell below gives the median and, in parentheses, the 25th and 75th percentiles for the two sides pooled. There are 42 measurements per band, except for 40 in Yosemite's highest band.

| Height over the bed | Original wall | Revised wall | Yosemite |
| --- | ---: | ---: | ---: |
| 50–150 m | 44.8° (39.8–48.6°) | 34.0° (28.3–38.3°) | 37.4° (25.2–42.3°) |
| 150–400 m | 56.3° (49.6–62.7°) | 39.7° (31.9–49.7°) | 42.1° (31.1–51.5°) |
| 400–800 m | 49.8° (38.9–64.9°) | 46.8° (35.0–57.5°) | 36.5° (29.2–52.5°) |

The middle band is much closer to the reference. The upper slopes are still steeper and the valley is narrower. Median widths at 15, 50, 150, 400 and 800 m are now 720, 880, 1,200, 1,680 and 2,672 m. The 50 to 800 m width ratio is 33%. At 50 m the difference from the last build is one 16 m sample. Across all four game windows the fraction of terrain enclosed in hollows deeper than 20 m changed by less than 0.01 percentage point in each.

### Repeat the views

Use seed 7 on Linux. The first two cameras keep their altitude as the wall retreats. The last follows the ground. Distant rock now uses the hillside normal sooner for lighting and samples shadows above the block steps. At 1 and 2 m per block the original face lighting remains.

```sh
build/odincraft --fly --near=0 --size=1440x810 --pos=153369,993,-712807 --look=331,5 --hour=8.9 --weather=0.18,3270 --shot=out/west.png
build/odincraft --fly --near=0 --size=1440x810 --pos=153480,1610,-711930 --look=11,-8 --hour=7.95 --weather=0.06 --shot=out/valley.png
build/odincraft --fly --near=0 --size=1440x810 --above=153035,88,-712970 --look=354,0 --hour=8.48 --weather=0.1,3350 --shot=out/falls.png
```

### Checks after the middle slopes changed

All 31 tests passed. The tile test kept its river crossing, with a 0.010 m difference in stage, and found no closed hollows deeper than 2 m along the sampled tile boundaries after stitching. The starting island and continent maps matched `c3ef4fb` byte for byte. The survey reproduced the old widths on the old grids. A synthetic valley with a 1 in 1 slope and a 1 in 2 slope gave 45° and 26.57°. Removing an upper crossing left the opposite wall's angle intact.

On Linux offscreen Vulkan on the RTX 3090, median frame intervals were 8.33 ms on all three standard routes. Worst intervals were 100.10 ms over forest, 58.45 ms through cloud and 88.54 ms over the moving cut. All three missed the 12.5 ms target.

The first flight up the valley peaked at 84.60 ms. Running the old and new builds back to back on the same route gave medians of 8.33 ms, 99th percentiles of 16.10 and 17.06 ms and worst intervals of 33.50 and 40.00 ms respectively. The old build missed the target on 20 of 938 frames and the new build on 21 of 934. The different visible terrain and the variation between runs limit the comparison.

## Upper cliffs

The west wall in `5008062` had a long, nearly continuous steep face. In the [USGS photograph of the north face of Glacier Point](https://pubs.usgs.gov/of/1999/ofr-99-0385/fig4a.html) several sets of joints run obliquely across the cliff. The [field report](https://pubs.usgs.gov/of/1999/ofr-99-0385/) identifies a set that forms ledges. The game uses these as a reference for the shape of exposed rock. The model does not assume that the valley's slate fractures at the same angles as Yosemite granite.

A resistant spur keeps its lip. Above it, the more broken the rock, the farther the face recedes toward the ridge. Two sets of inclined joints expose shorter ledges where slabs break away. At their intersections the deeper cut wins. These shelves change block heights. The finest cuts fade out by the 64 m survey scale, where the survey sees the broader shoulder.

### How much of the cliff moved uphill

The [survey](../../../tools/README.md#alpine-terrain-at-64-m) now also checks the next 400 m up. Each entry is a median angle from horizontal, pooling the two walls of 21 sections. The first three rows use 42 measurements per valley except for 40 above 400 m in Yosemite. The 1,200 m contour was present on 39 game walls and only three Yosemite walls. The higher bands are useful for comparing builds. There are too few Yosemite crossings to set a reference angle there.

| Height above the bed | Before | Revised | Yosemite |
| --- | ---: | ---: | ---: |
| 50–150 m | 34.0° | 34.0° | 37.4° |
| 150–400 m | 39.7° | 42.8° | 42.1° |
| 400–800 m | 46.8° | 42.7° | 36.5° |
| 800–1,200 m | 44.8° | 50.8° | — |
| 400–1,200 m together | 40.8° | 38.7° | — |

For the combined climb, add the two horizontal runs on each wall before computing the angle. The west wall changed most. Its combined median fell from 57.7° to 54.4°. The east stayed at 32.6°. The revised terrain still has a steeper band higher up. A wider trial brought the 400–800 m band closer to Yosemite at 37.8° but pushed the band above it to 59.1°. The final cut keeps the original reach of the ice and the same 880 m median valley width at 50 m above the bed.

The highest points of all four survey windows stayed the same. The area in hollows over 20 m deep went from 0.171% to 0.172% in the northern sample and from 0.266% to 0.268% in the southern sample. It stayed at 0.126% in the west and 0.439% in the starting valley.

### Cameras on the west face

Seed 7 on Linux. Both positions are fixed in space.

```sh
build/odincraft --fly --near=0 --size=1440x810 --pos=153744,895,-712805 --look=334,16 --hour=7.85 --weather=0.02 --shot=out/west-wall.png
build/odincraft --fly --near=0 --size=1440x810 --pos=152710,1435,-712918 --look=343,7 --hour=8.1 --weather=0.12,3070 --shot=out/upper-falls.png
```

### Checks after the upper cliffs changed

All 32 tests passed, including the new checks on the lip, shoulder and ledges. The starting island and 512 m continent maps matched `5008062` byte for byte, and the four 64 m survey windows each reproduced on a second run. The extended survey reproduced all earlier columns on the old grids and handled a synthetic section where only one wall reached 1,200 m.

The same 1.2 km flight as above on Linux offscreen Vulkan on the RTX 3090 gave an 8.33 ms median on both builds. The 99th percentile was 25.00 ms before and 16.67 ms after. The revised build still exceeded 12.5 ms on 21 of 937 measured frames, with a worst interval of 41.67 ms. One run per build cannot establish a performance gain.

## Higher slopes at the rim

The steep band above the new shoulder came partly from the end of the valley cut. In the northern valley, between x = 152340 and 152404 near z = −712500, the ground climbed 234 m in one 64 m interval. The ice had to give way to the full height of the uncut hillside by 1,840 m from the centre line.

The glacier still stops cutting there. Higher up, a second slope represents the rock left after the wall retreats. It rises at a grade of 0.8 behind the shoulder. Only rock above that slope can be removed. The cut takes up to 48% of the excess on a resistant rib and 75% on broken rock. It fades away by 2,750 m from the valley axis and closes around the ends of each reach. The same grooves and dipping joint planes pass through the upper face. Shorter fractures divide the high ribs where the grid can resolve them. The original 234 m climb now measures 104 m. The strongest trial lowered one point in the northern window by 571 m and left little of the near ridge. The final version lowers at most 443 m in that window.

At two and four metres, a narrow shelf sampled along the grid axes alone can leave a dotted line of shading. For rock, include diagonal neighbours in the slope used for light. Start the transition to slope lighting on the two-metre outcrops. The one-metre lighting and the shape of individual blocks are unchanged by these lighting adjustments. Some thin lines remain in the close views.

### Comparing the two sides

The [description of the glacial terraces at Lauterbrunnen](https://www.jungfrau.ch/en-gb/lauterbrunnen-valley-made-by-glaciers/) and [Strunden et al. on observed rockfall](https://agupubs.onlinelibrary.wiley.com/doi/full/10.1002/2014JF003274) informed the choice of a second, deeper reference valley. The cut approximates a shape. It does not calculate a rate of retreat. Heights come from the [same terrain survey](../../../tools/README.md#alpine-terrain-at-64-m) as Yosemite.

Median angle from horizontal, with the number of wall sections reaching the upper contour in parentheses. Each valley has 21 sections and two walls.

| Height above bed | Northern valley before | Northern valley after | Lauterbrunnen |
| --- | ---: | ---: | ---: |
| 400–800 m | 42.7° (42) | 41.7° (42) | 51.9° (40) |
| 800–1,200 m, west | 64.0° (21) | 53.1° (21) | 14.2° (21) |
| 800–1,200 m, east | 29.5° (18) | 29.5° (18) | 51.7° (14) |
| 1,200–1,600 m | 57.3° (19) | 48.9° (15) | 27.8° (9) |

The Swiss west wall gives way to a much broader terrace. The steeper side of the game valley is the west. All 15 game walls that still reach 1,600 m are on that side. Comparing only those same 15 sections gives the same pair of medians in the last row. All 21 game widths at 400 m stayed the same. The median width 50 m above the bed stayed at 880 m.

The highest point in each of the four game windows stayed unchanged. In the north the share of land more than 20 m below a spill path moved from 0.172% to 0.174%. The other three windows agreed to three decimal places. The four final height grids reproduced byte for byte. The survey also reproduced the old columns on the parent grids and handled a synthetic section where only one side reached 1,600 m.

### Cameras along the rim

Seed 7 on Linux, using the same valley as the west face cameras above.

```sh
build/odincraft --fly --near=0 --size=1440x810 --pos=152550,2020,-712108 --look=332,-1 --hour=8.36 --weather=0.15,3180 --shot=out/rim.png
build/odincraft --fly --near=0 --size=1440x810 --pos=152711,2330,-711955 --look=332,-12 --hour=8.25 --weather=0.2,3330 --shot=out/crest.png
```

### Checks after the rim changed

All 33 tests passed on Linux, including the new checks for high ribs, grooves and the extent of the cut. The starting island and the 512 m continent maps matched `f551462` byte for byte. The sampled tile borders had no hollows deeper than 2 m and no spurious river mouths.

Offscreen Vulkan on the RTX 3090 gave an 8.33 ms median on each route. All exceeded the 12.5 ms frame target. The valley flights cover the same 1.2 km as the earlier checks. The revised flight had fewer slow frames and a longer worst interval in this pair of runs. One pass per build cannot establish a speed change.

| Route | Frames over 12.5 ms | 99th percentile | Worst |
| --- | ---: | ---: | ---: |
| Forest | 183 / 1,288 | 33.30 ms | 90.21 ms |
| Cloud | 27 / 927 | 17.52 ms | 61.78 ms |
| Cut from above | 211 / 1,236 | 33.31 ms | 106.32 ms |
| Valley before | 30 / 917 | 19.03 ms | 41.67 ms |
| Valley after | 16 / 937 | 16.66 ms | 56.73 ms |
