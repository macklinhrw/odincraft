# Terrain from the water, on foot and under a roof

Review of the 45 terrain experiments on 20 December 2026. Each ID is the prefix of an `exp/` branch. The branches start at `2def2b5`. The comparison for the revised generator is `fda2e43`, including the newer parallel forming, chunk queries and renderer.

I read the changes and inspected the saved renders for each experiment. I rendered the comparison and the revisions in the Linux offscreen game. The old gallery is useful for choosing a shape, but a good viewpoint can hide an impassable channel, unsupported ceiling or lost shoreline. I looked at silhouettes from the water, the country between summits, the default start, the view up a brook, the back of a fall, and the same underground passages in a cut and from the floor. When a landform moved I located it again. The camera recipes below distinguish those views.

## Ranges and vents

| Trial | What survived review |
| --- | --- |
| M01 Fault blocks | The abrupt scarps made it easy to see the structure, but the same three breaks would recur. Use existing bends and the island's own strike. |
| M02 Sharp divides | Keep sharp changes of slope near the crest. The proposed change to creep moves material differently on either side of a divide. Leave that solver alone. |
| M03 Volcanic massifs | Keep lobes flowing out from a common vent and a later shoulder. Sample around the rim to avoid an angular seam. The same function locates the flows when tracing a tube. |
| M04 Cirques and strata | Layered walls are worth keeping. A height threshold does not establish that ice occupied a valley. Defer cirques. |
| M05 Macro splines | The two peaks read well at sea. The repeated profile and excess of very steep ground cost too much of the flanks. Let drainage shape the saddle. |
| M06 Forked ranges | Strongest starting silhouette. Give the two limbs a shared, narrower summit and let them part in either direction. The current noise function no longer supplies the derivatives the experiment uses for warping. |
| M07 Cuestas | The run changed dip, incision and uplift together. Keep the effect of resistant beds at the face. A change of stream power needs an isolated drainage comparison. |
| M08 Necks and talus | The aprons help a cliff meet the ground. A second slump or droplet pass would need to participate in the sediment budget. Keep the existing ledges and debris. |
| M09 Forks and cuestas | Keep an asymmetric front. Taper uplift away from the junction to preserve gentle slopes. |
| M10 Alpine fjords | Drowned valleys work best when the sea can get between ridges. Lower the broad floor of inlet islands. Omit the ice pass. |
| M11 Volcanic complex | Give the late vent more room to sit off centre. Keep the volcanic history and the caldera floor. |
| M12 Combined | Its high-ground ice rule could reshape a warm island. Keep the two geological families distinct. Compare against the real shores and catchments below. |

## Streams

| Trial | What survived review |
| --- | --- |
| S01 Asymmetric meanders | Use the existing signed bend. Scour toward the outside and spread gravel on the inside. Keep the centre line shared with the water. |
| S02 Bedrock gorges | Pinch the bank against high ground. Blocks on the bed hid a small brook. Exclude new fan stones from live water. |
| S03 Waterfalls | Put the recess behind a strong jet into the existing hollow store. Keep the pool level and the lip. Check that air connects to the front of the fall. |
| S04 Oxbows and confluences | Keep the depression where a channel moved. A detached oxbow needs its own source and spill level. |
| S05 Headwaters | A bowl around every spring can perch water on a slope. Keep the existing groundwater outlets. |
| S06 Braids | An island of gravel should divide the discharge. A second visible ribbon with no second wet path fails that check. |
| S07 Terraces | Fixed shelves at two heights follow too many small channels. Keep the bank tied to the local bed width and confinement. |
| S08 Riffles and slots | Keep a deeper outer pool and the rock lip. Slots made by removing rock underneath active water need two vertical water levels. |
| S09 Spits and grains | The broad pale apron obscured the shore. Retain the mouth's existing load and material selection, with an open way through it. |
| S10 Mountain torrents | The dramatic parts were the pools, falls and close gorge walls. Limit recesses to the strongest broad jets and retain the river's freeboard. |
| S11 Combined | The shifted cut and the protected wet thread could follow different lines. Use a single section after both the point search and the culled chunk search. |

## Underground

| Trial | What survived review |
| --- | --- |
| C01 Noise pockets | Reject isolated voids. A cut should reveal a route you can follow in the volume. |
| C02 Karst halls | Widen the actual meeting of feeder and drain. Leave ledges around the deeper part of the channel. |
| C03 Skylights | Leave openings where a thin roof fails. Do this before checking the exit, water and standing space. |
| C04 Stone and light | Use the sky visible beside each face, cooler bounce in shade and a wet contact at the supplied stage. Avoid changing the mineral of a roof for contrast. |
| C05 Rimstone pools | Lower the bed at a junction. Preserve the water gradient through all arms. Defer mineral dams until there is deposition. |
| C06 Lava tubes | Keep a broad, flatter floor beneath a curved crust. A second storey requires more than one span in the same column. |
| C07 Fault rifts | Use the joint direction where a weaker bed retreats beneath a stronger cap. A leaning open rift needs a supported, traversable section over its whole length. |
| C08 Sponge caverns | A large mask in plan can leave islands of disconnected air. Keep the current face-connected walk and water tests. |
| C09 Karst combination | Keep the junction chamber and daylight. Carve only where the host is soluble, including every metre up to the roof. |
| C10 Volcanic combination | Follow the original lava surface under the present hill. Stop the opening at other rock. |
| C11 Combined | Avoid the late volume edits and separate outside-the-chunk predicates. One outline supplies blocks, sky, collision, the cut and underground water. |

## Cliff and coast

| Trial | What survived review |
| --- | --- |
| T01 Overhangs | Extend the existing rock shelters at strong contacts. A blanket overhang pass also cuts across chunk boundaries and water. |
| T02 Columns and dikes | Group joints at two scales. Keep the individual breaks related to the bed's spacing. Avoid a uniform polygon pattern on every cliff. |
| T03 Small relief | Use a broad, aligned pattern on exposed rock. Leave marsh surfaces and spill heights alone. |
| T04 Tors and arches | Keep an occasional through arch. Check the bearing rock and both openings. Leave the existing loose rock around the foot. |
| T05 Curvature | Let convex faces shed soil sooner and hollows hold it longer. Apply the same rule to the field catalogue, chunk surface and tree placement. |
| T06 Crags | Group smaller fractures along broad ribs. Fade detail by cell size and avoid projecting a changing strike across an entire volcanic flank. |
| T07 Hoodoos | The repeated inland bridges read as structures. Use a wave-cut opening in an existing stack where two feet and a lintel survive. |
| T08 Coastal slots | Use an offset joint across the waist. Work in island coordinates once, including away from the starting island. Keep the existing shoreline water queries. |
| T09 Combined | Many simultaneous boulders, columns and hard edges competed for attention. Concentrate detail where bare rock is exposed. |
| T10 Terrain and ranges | The quieter flanks make the crest easier to read. Keep the regional uplift separate from metre-scale rock. |
| T11 All four tracks | The stream changes here are only part of the stream set. Integrate the selected effects into the current generator, including its optimised paths, and test them together. |

## Limits

Each column can still hold one opening and one supplied water level. A tall cave may have a balcony where its wall steps back, but two independent passages cannot cross vertically. Only the near volume shows a real interior. Far cells show the mouth. The new recess behind a fall has a dry floor above the pool. The arch test checks bearing geometry and open water. It does not simulate structural failure.

## Scale check

These are the standard Linux build's maps and forming logs. The kinds without an island number are forced variants of island 0. Each cell gives the old value followed by the revised one. I compared each PNG byte for byte. All twelve changed against the parent. All twelve were identical in a second run of the revision. The maps include more than relief, so a changed PNG can have an unchanged peak. The figures and the comparisons in the log follow [the real islands](real-islands.md).

| World | Peak in m | Land steeper than 60° | Livable share | Sheltered landings |
| --- | ---: | ---: | ---: | ---: |
| 7, starting cone | 630 → 646 | 1.0 → 1.2% | 17 → 20% | 0 → 0 |
| 7, island 1 | 440 → 520 | 2.2 → 2.0% | 33 → 36% | 24 → 26 |
| 7, ridge | 314 → 435 | 0.5 → 0.8% | 56 → 48% | 13 → 8 |
| 7, inlets | 604 → 632 | 1.3 → 1.4% | 29 → 26% | 26 → 23 |
| 7, crater | 478 → 490 | 1.0 → 1.3% | 21 → 21% | 0 → 0 |
| 7, domes | 607 → 607 | 0.1 → 0.1% | 22 → 22% | 3 → 3 |
| 7, reef | 161 → 161 | 0.0 → 0.0% | 92 → 92% | 1 → 1 |
| 1, start | 682 → 756 | 2.0 → 1.9% | 10 → 11% | 23 → 17 |
| 19, ridge | 698 → 744 | 1.3 → 1.9% | 23 → 16% | 9 → 14 |
| 19, inlets | 553 → 568 | 0.9 → 1.2% | 26 → 24% | 41 → 43 |
| 19, cone | 707 → 622 | 1.1 → 1.3% | 31 → 29% | 0 → 0 |
| 19, reef | 159 → 159 | 0.0 → 0.0% | 94 → 94% | 3 → 3 |

The first broad uplift raised the seed 19 ridge to 854 m and left only 14% livable. Concentrating the uplift recovered some of the low ground. The final 1.9% above 60° matches Hahajima and the shore rises 67 m within 100 m against its 85 m. The largest catchment is still too big at 5.9 km² against 1.9 and a closed hollow is 25 m deep against 9. On the seed 7 ridge the shore is still too low at 44 m. Island 1 retains too much land above 60° against the 0–0.8% reference range. These are trade-offs to keep watching. The seed 19 cone formed one accessible lava tube, down from two in the parent.

## Looking again

Standard Linux build, seed 7 except where shown. Append `--shot=out/view.png --near=0 --size=1280x720 --day=160` to the game command and use one row at a time. Give the water a few frames to settle. Native builds can place a different island at the origin.

| View | Arguments |
| --- | --- |
| First light, same camera on both builds | `--island=1 --fly --pos=21500,14,5920 --look=54,3 --hour=5.93 --weather=0.36,760 --after=3` |
| Inlet skyline, same camera on both builds | `--island=1 --fly --pos=21500,8,5920 --look=54,4 --hour=6.35 --weather=0.43,640 --after=2` |
| Uplift above the inlet, same camera | `--island=1 --fly --pos=25500,390,3050 --look=208,-5 --hour=7.5 --weather=0.41,660 --after=2` |
| Starting bank, chosen on each build | `--hour=10 --weather=0 --after=1` and again with `--first --fly` |
| Up a narrow stream | `--seed=1 --fly --pos=-503,24,-1505 --look=157,-5 --hour=10 --weather=0 --after=1` |
| Behind the fall | `--fly --pos=668.5,232,-169.5 --look=36,7 --hour=9 --weather=0 --after=2` |
| Through the sea stack | `--fly --pos=1222,2.2,2151 --look=161,13 --hour=16.8 --weather=0 --after=2` |
| Solution cave, revised | `--kind=reef --fly --pos=1251.5,29.2,989.5 --look=215,3 --hour=12 --weather=0 --after=1` |
| Same junction in the cut | `--kind=reef --over=1249,996 --turn=152 --span=98 --tilt=62 --cut=32 --bare --hour=11 --weather=0 --after=1` |
| Solution cave, parent | `--kind=reef --fly --pos=-2164,8.2,-1191 --look=135,2 --hour=12 --weather=0 --after=5` |
| Inside a drained flow | `--fly --pos=586,319.5,-489.5 --look=143,15 --hour=11.5 --weather=0 --after=2` |

## Time to draw

Offscreen Vulkan on a GeForce RTX 3090. Times below are milliseconds of the game's own work from one run, with other work on the host. They show where the budget was missed. World geometry and visibility changed, so these numbers cannot isolate the cost of a single algorithm.

| Route | Parent median / p99 / worst | Revised median / p99 / worst | Revised frames over 12.5 ms |
| --- | ---: | ---: | ---: |
| Forest command | 0.34 / 21.84 / 58.81 | 0.41 / 7.54 / 16.57 | 5 of 1543 |
| Cloud | 0.35 / 2.67 / 25.82 | 0.35 / 5.85 / 26.53 | 3 of 949 |
| Following the cut | 0.48 / 10.93 / 35.74 | 0.42 / 1.60 / 14.86 | 1 of 1544 |
| West flank | 0.34 / 1.19 / 18.80 | 0.30 / 0.83 / 9.84 | 0 of 959 |

The three standard commands are in the agent notes. The forest flight starts offshore below sea level and ends inside the hill on these Linux worlds. For a view down over the forest I also used `--bench=10 --fly --speed=60 --pos=-1700,255,-1200 --look=180,-22`. This crosses the west flank with the camera still above the trees at the end. The three standard runs still miss the frame budget. These measurements cover Linux and Vulkan only.
