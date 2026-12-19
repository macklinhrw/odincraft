# Natural world checkpoint, 19 December

The second pass connects [mountain evolution](mountain-evolution.md), [underground streams and lava tubes](inland-caves.md) and [forest ecology](forest-ecology.md) to the water and sediment in a valley. Those notes include camera positions for rebuilding the views. Pictures and scratch surveys under `out/` stay local.

## Follow the water

In `catchment.odin`, two equal seasons fill and drain a local store. Groundwater follows the surface drainage as an approximation. A spring or a channel takes it once. The remaining water can leave the island underground. The tests account for both outlets and check the budgets of gravel and fines separately. Weathering shifts the supply towards fines. Recent sediment is an estimate over a century, separate from the much longer erosion run.

A bend can move into a low bank where floods leave sediment. One earlier course survives in the blocks, with silt over gravel where soil covers the bed. The selected day raises existing river sources and the local solver spreads the flood. The distant surface takes the same rise at each channel section, tapering to sea level and meeting fixed drops and gorges. The far strip keeps its width. Only the local solver can show water spreading beyond it.

Channel migration, peat growth and forest succession happen during generation. The flood, salinity and saturation maps estimate habitat conditions at 16 m resolution. They do not measure water in individual blocks.

## Checking the bend

Use `./build.sh` on Apple Silicon. For the [Linux checks](../../../tools/README.md#linux-checks) on the i7-7700K, use `./build.sh native` and set `game=build/native/odincraft`. The first lines of the log should say 11 islands and an inlet start. Confirm the abandoned bed at 3196, −923 before comparing.

```sh
mkdir -p out
game=build/odincraft
if [ "$(uname -s)" = Linux ]; then game=build/native/odincraft; fi
"$game" --seed=7 --why=3196,-923
for day in 130 180; do
  "$game" --seed=7 --near=0 --size=640x400 --weather=0 --hour=12 --day=$day --after=8 --over=3196,-923 --tilt=53 --turn=22 --span=96 --bare --shot=out/bend-$day.png --probe=3157,-963,3235,-883 >out/bend-$day.log
done
```

## Linux observations, 19 December

With Odin 9a69916 and glibc 2.36 the default x86-64 build starts seed 7 on a cone among five islands. The river coordinates are at sea. For the inlet shots and benches I ran this executable with a separate Linux ARM64 plate history. A fresh CPU-specific build on the same x86 host then reproduced that history and the seed 7 map byte for byte. The starting geography matches the earlier Apple sites. The final land hashes still differ from Apple Silicon.

Each probe covered 6,399 one-metre columns. Count depths printed as 0.02 m or more. The two runs at each site kept exactly the same set of supplied columns. None of the wet columns dried. Treat the extent of transient water as a snapshot, since loading and solver time can vary.

| Site | Day 130 wet | Day 180 wet | Supplied on both dates |
|---|---:|---:|---:|
| Seed 7, 3196, −923, inlet history | 1,827 | 3,071 | 1,739 |
| Seed 1, 534, −2003, default build | 1,014 | 1,922 | 987 |

At z = −923 the active stream at x = 3209 deepened from 1.40 to 3.06 m. Three unsupplied bank columns at x = 3204 through 3206 went from dry to 0.58, 0.82 and 0.97 m deep. The old bed at x = 3196 already held 0.81 m on both dates. The bend stayed continuous in both pictures. The second site uses `--over=534,-2003 --tilt=65 --turn=22 --span=96 --probe=495,-2043,573,-1963`. For the handoff to the distant river, use `--over=536,-2002 --span=860 --tilt=75 --turn=0 --bare --pace=0 --day=180`. The main channel stayed connected in that view. Overbank width can still change where detailed water ends.

The [underground fork](inland-caves.md) on seed 7, island 8 had one connected stream. All 935 designed columns were supplied at the designed floor. Of these, 621 were under rock. The daylight opening lights one arm around the pier. The bog view uses `--island=10 --over=-89506,-36064 --span=75 --tilt=36 --turn=38`. Earlier inlet survey sites include flooded wood at 376,504, spring fen at 2920,−632, reed marsh at 2200,328 and tidal marsh at −872,1048.

On default Linux seed 1, look for a fallen shii beside its stump with `--fly --above=742.5,0.8,-737.5 --look=311,-20 --day=190`. The reed marsh at −248,−2440 is dense enough to hide the ground at eye height. From above, the alder wood at 1160,1096 has trees between pools, the spring fen at −2472,−184 has a short run of open water, and the tidal marsh at 1224,1432 has clumps of herbs over exposed silt.

Maps for default Linux seeds 7 and 1 both differ between `098bdb8` and the natural world checkpoint `2ee5769`. Both remain byte-identical to the checkpoint after the river and runner changes. The cone rose from 622 to 630 m and land steeper than 60° grew from 0.6% to 1.0%, still below the 1.2–2.5% of the [two reference cones](real-islands.md). The seed 1 inlet changed from 2.4% to 2.0% above 60°, still above the reference range of 0–0.8%.

All three standard routes missed the 12.5 ms budget on this shared RTX 3090. GPU utilization before each run was 74–98%. Median frame intervals were 8.34 ms on the forest flank, 8.82 ms down through cloud and 41.60 ms following the cut. Respectively 175 of 607, 117 of 260 and 158 of 188 frames went over budget. These timings describe the loaded Linux host. Performance on Apple Silicon remains unmeasured here.
