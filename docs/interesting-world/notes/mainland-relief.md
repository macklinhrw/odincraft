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
