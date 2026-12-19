# Underground streams and empty lava tubes

Try seed 7, island 8. Face north under the reef near (7547, −85112). The water comes towards you on both sides of a pier. One arm catches the sun through a fallen roof. Walk downstream, then cut the hill at 34 m to see where the arms meet. The other drain on the same island has a smaller collapse. From inside you can see the trees on its rim.

Seed 3, island 7 has a different descent. A dry basalt floor drops about 21 m along an 81 m run. Look out through the broken roof from the upper end. On island 4 of that world, tubes survive in two different generations of lava.

## Why here

The [sea cave investigation](cave-redesign.md) collected the field evidence behind these two trials, including the [mapped catchments and collapsed passages on Okinoerabu](https://www.mdpi.com/2076-3263/15/10/393) and [observations of active tubes on Kīlauea](https://pubs.usgs.gov/publication/70020452). The sizes, screening thresholds and limits below are generation choices. Their fit to real island populations is still open.

**Soluble beds.** A low point must have more than 0.4 L/s passing underground and soluble rock at the surface. The route traces actual groundwater transfers upstream, taking the strongest feeder and looking for a second arm. A spring or a transfer to surface runoff ends the search. The two arms meet at the same height. The shaped section follows a gentler gradient than the valley above. More water widens both the channel and chamber. Where the navigable void ends, water continues along the island's existing subsurface route. The two cave ends do not create another spring or add discharge to the water budget.

**Fluid basalt.** Work from the youngest vent back. Trace a descending run on its flank at the time of emplacement, at a depth within that eruption's thickness. Include subsequent uplift and changes in sea level. Discard reaches removed by erosion, too deeply buried, or cut through by other rock. The age is elapsed time since that phase. This reconstructs a possible path on a preserved edifice. The history does not store individual lava channels.

**Getting in.** Every metre of the opening must fit in reef or limestone for a drain, basalt for a tube. This tests the underlying geology before soil, loose rock and weathering are painted onto the blocks. Thin sections fail, leaving a slope of fragments. Require at least 8 m² open to daylight, over 120 m² under cover, and over twice as much covered ground as open. Walk from the low end to every arm and to the surface in the block outline. Cross shared faces with at least two blocks of common headroom and at most one step up or down. Do a separate traversal restricted to the stream. Trim isolated fragments. The map ring and the survey coordinates mark a step out of the collapse.

The near water solver gets the stage of the underground stream only at wet blocks. The stage sets a maintained level like a river's. Flow in litres per second sizes the section and the solver moves water according to the resulting levels. The simulated velocity does not enforce that annual discharge. Each column still supports one water surface and one hollow. Reject places already wet at the surface. The wider views inherit the existing dark treatment of roofed mouths. Looking down a skylight and seeing the underground stream requires the near blocks.

## Checks on seeds 1–10

A scratch build formed 83 islands with three workers. The survey ran separately on the 23 reef, cone and crater islands. Both passes used the new throughflow and cone histories. All 36 sets of carved coordinates, floors, roofs, ground and wet levels printed to 0.1 mm matched between the two passes.

| Measure | Solution caves | Lava tubes |
| --- | ---: | ---: |
| Systems | 20 on 10 reefs | 16 on 8 cones |
| Combined arm length per system | 262–324 m | 54–135 m |
| Carved square metres | 53,096 | 8,628 |
| Square metres under a roof | 44,034 | 7,109 |
| Wet square metres | 19,204 | 0 |
| Wet square metres under a roof | 14,421 | 0 |
| Annual mean at the downstream end | 11.59–20.12 L/s | dry |
| Time since the eruption | — | 5,000–654,000 years |

I checked the host at every excavated metre, the ground height and distance from the edge of the saved square. An independent traversal of the printed outlines reached every carved column from the marked entrance, and all wet columns from the first wet one. These checks precede tree growth and player edits. The two tests in `src/passages_test.odin` also check a severed tributary, a blocked climb and the difference between water on and under a roof.

The search currently stops after two successes per kind per island or 32 viable route trials. Every sampled reef and cone reached that cap. Counts are a sampling budget. A next check should compare frequency, length and separation by exposed area, recharge and eruption history. The branching systems still have a conspicuously narrow length range. Both runs of a stacked passage, a stream disappearing through a sinkhole and returning at an outcrop, and the time taken to dissolve a conduit remain open.

## Looking again

All of these use hidden shots. The seed and island select the same coordinates as the survey. From the repository root, with `out/living-caves` present, use the following commands.

```sh
game=build/odincraft
out=out/living-caves
"$game" --seed=7 --island=8 --why=7556,-85046
"$game" --seed=3 --island=7 --why=63578,-50357
"$game" --seed=7 --island=8 --near=0 --shot="$out/branch.png" --size=960x544 --day=110 --hour=12 --weather=0 --after=10 --fly --pos=7547.5,31.1,-85112.5 --look=8,1 --probe=7530,-85210,7650,-85035
"$game" --seed=7 --island=8 --near=0 --shot="$out/fork.png" --size=912x544 --day=110 --hour=12 --weather=0 --after=2 --over=7550,-85123 --span=115 --tilt=82 --cut=34 --bare
"$game" --seed=7 --island=8 --near=0 --shot="$out/stream.png" --size=912x544 --day=110 --hour=12 --weather=0 --after=2 --fly --pos=7873.5,17.13,-86942.5 --look=317,1
"$game" --seed=7 --island=8 --near=0 --shot="$out/upstream.png" --size=960x544 --day=110 --hour=12 --weather=0 --after=10 --fly --pos=7867.5,17.1,-86949.5 --look=138,2 --probe=7810,-86960,7900,-86780
"$game" --seed=3 --island=7 --near=0 --shot="$out/entrance.png" --size=960x544 --day=110 --hour=12 --weather=0 --after=2 --fly --pos=63589.5,537.4,-50360.5 --look=224,-13
```

After 10 s the two water probes found all 935 and 977 designed stream columns supplied at the correct bed height, with 621 and 877 under rock. The reported depths spanned 0.15–1.15 m. This checks that the solver reached the right blocks. It leaves the appearance of the light and water to the owner's judgment.
