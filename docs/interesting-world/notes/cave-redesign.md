# Sea caves, from the sea and under the hill

2026-12-19. The owner found the old caves particularly poor. I changed the sea cave in [events.odin](../../../src/events.odin) and tested it against `3714ab6` in isolation. The owner has the visual call. The last section covers connected caves, which are still to come in [N3 and N4](../../plan.md).

**Look first at seed 3, then seed 5.** From the water the first has a high, leaning opening with a low shelf running out to the left. A cut reveals a recess beyond the first turn. The second has a much wider opening under a low roof, with a bench beside the water. Previously both looked like vertical doorways into straight, flooded corridors. The low light at the back still hides much of the floor in first person.

## What was going wrong

The [step 14 assessment](../../foundations.md#step-14-as-built) already noted the regular doorway. I looked first at cuts through six caves on five seeds. They all ended in a point. Two caves on the default island even run the same way, which is reasonable given their rock. Both had almost the same cross section and the same flat, flooded floor.

- The old cave drew a length of 18–40 m, a width of 4–7 m and a height of 8–14 m. It followed one joint. At the entrance it multiplied the width by a factor centred on 0.8. A half-ellipse over a level floor narrowed and lowered toward the back. The waves could never widen a room beyond a constriction. The last few metres often broke into diagonal dots in a level cut.
- The rock already supplied a direction. Its crack spacing was even printed by `--why`, though the cave shape ignored it. The shelter beside a weak bed made much better use of the actual rock.
- The old code counted volume removed, including rock cut away with the sky above. It could announce a cave without a roof. Even outside the joint it set the roof equal to the floor at −2 m, then knocked out a thin roof wherever the top happened to be −1 m. That could shave seabed out to the limits of the square.
- A step in the water floor matters. The engine supplies every cut below sea level as sea. An isolated pocket excavated behind a sill therefore fills itself. Conversely, a rock bench that stands at zero is dry since the sea stands at −0.15 m.

## Field evidence and scale

[Shinohara, Ito, Ogura and Matsuoka (2023)](https://www.jstage.jst.go.jp/article/jgeography/132/1/132_132.33/_article/-char/en/) measured 76 coastal hollows in six areas of Pacific Honshu. **Figure 4c–d** shows how different two openings can be even in Izu. The leaning edges of IZ-21 follow the rock through the face. The deeper forms tend to develop along steep weaknesses running into the coast. Gentler structures favour lateral erosion. Strength alone is a poor predictor. Their Schmidt hammer readings have no direct conversion to the game's strength scale.

I took the rows marked C in [table 1, printed pages 39–40](https://www.jstage.jst.go.jp/article/jgeography/132/1/132_132.33/_pdf/-char/en). These are closed cavities at least as deep as wide. The authors separate notches, arches and through tunnels. The deep subset is a comparison for the large places the game deliberately picks. The sample gives no frequency per kilometre of coast.

| Survey subset | Width, m | Height, m | Depth, m | Median depth / width |
|---|---|---|---|---|
| All 25 C rows, median (range) | 3.0 (0.3–22.0) | 4.6 (0.8–17.0) | 5.7 (0.5–31.5) | 1.75 |
| Seven at least 15 m deep | 9.8 (6.5–22.0) | 12.0 (5.6–17.0) | 20.0 (17.4–31.5) | 2.09 |

The seven are IZ-06, 16, 21, 24, 26, 32 and KI-04. IZ-21 in lava and tuff breccia is 6.5 m wide, 7.5 m high and 20 m deep. IZ-16 in tuff breccia and sandstone is 22 m wide, 12 m high and 26 m deep. IZ-05 in basalt is only 2.3 m wide under an 8.3 m roof. A narrow cleft still belongs on this coast. Making every opening a broad arch would lose it.

[Waterstrat et al. (2010), figure 5 and the Santa Cruz comparison](https://www.caves.org/pub/journal/PDF/v72/cave-72-02-61.pdf) reproduce a survey of Fry's Harbor Cave with sections along the passage. In their Santa Cruz sample a narrow entry can lead to a larger space at a fault intersection. Many other caves simply taper. The [Apostle Islands sandstone study](https://www.sciencedirect.com/science/article/pii/S0380133023002447) is useful for the distinction between abrasion and detaching whole pieces along fractures. It is a lake shore in sandstone, so I used no island dimensions from it.

## What changed in the blocks

1. **Keep the headland.** The host still ranks exposure to swell, share of sea nearby, slope and strength. The joint still runs along or across the local strike, whichever runs further into the coast. The nominal length still begins where that line meets water about two metres deep. Some of this run is approach across open water. The length reported by the survey and inspector is the designed run, longer than the roofed passage on a shelving shore.
2. **Give the waves two ways to work.** The nominal width is now 7–13 m and the height from the −2 m floor is 8–16 m. An outer flare gives way to a throat. At a cross-joint the waves can remove more rock from one wall and continue inland along an offset parallel crack. The side, offset, crossing and lean are seeded at the host. This represents the two joint directions used for the cliff face. Individual joint intersections are inferred, since the island keeps no surveyed fracture network.
3. **Let the beds set the edges.** Each side breaks separately in lengths based on crack spacing, grouped at 2–5 m so the breaks survive metre blocks. A weak waterline bed widens the opening and stronger swell raises the low undercut. The high opening leans. If a sufficiently stronger bed starts within about 3 m above the proposed crown, the weak rock can come away up to its underside. A roof under two metres thick still falls in. The floor varies with the breaks, leaving submerged steps, low shelves and dry rock near the back. These response curves and the strength contrast of 0.2 are design choices.
4. **Check the actual opening.** Flood from underwater ground on the square's rim through edge-adjacent flooded cells. Grow from those onto dry shelves, never back across a dry sill into another pool. Discard the unreachable parts. All candidate sections overlap at the block from 1 to 2 m. Require at least 12 m² of reached water with a ceiling at least 3 m above datum and at least 2 m of rock over it. This small area test rejects open gullies. It does not test that a person can walk the whole way. Mark the nearest such block to the nominal centre, so the coordinates printed for a bend can be passed back to `--why`.
5. **Keep one outline.** The new shape is sampled just once while forming. Each metre still keeps three 16-bit values for the floor, roof and uncut top. Submerged tops round as in `gen_columns`. Only real sections enter the cave's collapse rule. Blocks, the cut, the light rays and the far cliff read the same spans. No extra noise lookup, network or flood pass runs while drawing. The notch and the shelter still use the old distance sweeps.

The first attempt let the full joint spacing control vertical steps. On seed 5's second cave a dry step across the middle interrupted the water. That moved the cave and two stacks. Limiting the size of the step restored the waterway and both stacks. A second issue arose on seed 1, where the old rounded midpoint landed in a wall beside a bend. The printed block moved one metre to (3986, −1299).

## Evidence in the running game

The baseline is `out/nature-review/odincraft`. The candidate is `out/cave-review/odincraft`, built from the same tree with just the hollow changes. The pictures and scratch checks live under the ignored `out/cave-review/`. The other natural-world edits under way on main are excluded from these comparisons. All pictures are hidden `--shot` frames. The first pass without `--fly` let gravity take the camera underwater. I repeated the pairs with a fixed flying eye.

Use `before-3-face.png` and `after-3-face.png`, replacing the seed and suffix as below. The common flags are `--seed=N --near=0 --size=720x450 --day=95 --weather=0 --pace=0`. For each first-person view add `--fly --pos=x,y,z --look=yaw,pitch --hour=h`. Positions are feet, with the eye 1.62 m higher.

| Seed | Hour | face, position and look | sea, looking out | back, looking in | cut, centre and span |
|---|---|---|---|---|---|
| 3 | 8 | 3373,2,1371.5 / -81,5 | 3346.5,0.4,1366.5 / 99,6 | 3356.5,0.5,1368.5 / -81,6 | 3347,1367 / 49 |
| 7 | 16 | 2012.5,1,-2407 / 141,5 | 2030.5,0.4,-2384.5 / -40,4 | 2026.5,0.4,-2388.5 / 141,6 | 2030,-2385 / 58 |
| 5 | 10 | -3550,1,-1149 / 165,5 | -3542.5,0.4,-1123.5 / -15,4 | -3544.5,0.4,-1129.5 / 165,4 | -3543,-1126 / 44 |
| 2 | 9 | -390,1.5,-1987 / -41,6 | -413.5,0.3,-2013.5 / 139,6 | -404.5,0.4,-2003.5 / -41,6 | -412,-2013 / 67 |

For the cuts use `--over=x,z --span=m --turn=0 --tilt=82 --cut=2 --bare --hour=12`. The low cut shows the shelves beside the sea. For the far pair, `before-3-far.png` and `after-3-far.png`, use `--fly --pos=3670,6,1420 --look=-81,0 --hour=8`.

- **3** shows the strongest change in section. The sun and the horizon show together past the new shelf. Looking in, the far water bends out of sight to the right. The cut shows the extra space at the intersection. From about 315 m the mouth is still a small dark mark. [ADR 0001](../../adr/0001-one-generator-sampled-at-a-cell-size.md) substitutes darkened risers for an actual opening out there.
- **7** is the test on a low, wooded point. The new opening is broader and lower. At eye height a ledge frames each side of the view to sea. From above the water widens after the throat and the back stands dry.
- **5** exposes several ledges under a much lower lintel. Looking in, a dry margin is visible behind the pool. The roof still has some very square hanging corners.
- **2** keeps a high cleft. The low opening continues beneath the brighter wall. The crown's steps and the repetition in the cliff texture are conspicuous in direct sun.

## What the measurements caught

I logged every carved span with an instrumented build of each revision. The first table covers all 16 caves on the ten starting islands of seeds 1–10, with identical counts before and after. Fifteen are at the same headlands. All areas are plan areas at metre resolution.

| Across the 16 places | Before | After |
|---|---:|---:|
| Median area with rock overhead | 62.5 m² | 161.5 m² |
| Median area of sea under that rock | 58 m² | 98 m² |
| Median dry area with at least 2 m clear | 6 m² | 57 m² |
| Median highest roof over sea datum | 8.5 m | 10 m |
| Roofed columns unreachable from a carved opening, total | 12 | 0 |
| Cuts reaching the edge of the saved square, total columns | 76 | 0 |

I counted a column as roofed where floor < roof < original top. A dry floor is at zero or higher. Clear height is roof minus floor. The connectivity check began at the carved columns open to the sky, crossed shared sides where two vertical air intervals overlapped, and counted remaining roofed columns. This catches diagonal contacts at the tail. It measures connected space, including crawls and submerged space. It says nothing about whether a walker can reach a ledge. On a sloping face the opening spans several different sections. I would avoid comparing the widest scattered blocks on that face to a field survey's single cross section. The reported maximum roof height also includes the inner chamber.

**The beach trench.** The biggest change of address on a start is seed 9. Its old Greyhole at (−3414, −82) cut through 171 above-water columns open to the sky. Only six wet columns had rock overhead, three with 3 m of clearance above datum. The next qualifying headland has 97 wet columns under the roof at (2992, −1145), now named Grey Hole. Compare `before-9-old.png`, `after-9-old.png`, `before-9-new.png` and `after-9-new.png`. Use the cut options above with tilt 81° and span 64 m.

**A wider check.** I formed all 83 islands of the same ten worlds, with each world's non-start islands distributed over three worker threads. Baseline counts are from the matching per-island surveys in `out/nature-review/`. The baseline had 119 sea cave records. The candidate has 106 on 66 islands. Of the 119 old locations, 99 still have a cave within 20 m. Seven moved farther and 13 dropped out on nine outlying islands. Twelve of the dropped records were on reefs, one on a raised island. I inspected their old spans separately. Ten had **no roofed column at all**, two had one each, and one had two. The cut at (6687, −87083) on seed 7, island 8, shows the result particularly well. The channel through open reef disappears. See `before-reef.png` and `after-reef.png` at tilt 81°, span 72 m and cut 2.

- The 166 notches and 215 shelters kept their counts on each island. Stacks are picked afterwards. The separation rule checks earlier features and the stack draw uses the current feature count. On the 15 outlying islands checked for a removed or moved cave, 11 changed stack coordinates or skerry counts, including a new stack on seed 3, island 3. All ten starts retained their listed stacks. No stack rule changed.
- The ten starting maps were byte-identical for seeds 1, 2, 5, 6, 7, 8 and 10. Pixel comparison on seeds 3 and 4 found 11 and 10 differences respectively, every one a red cave ring shifting as the marker settled on an integer block. Seed 9 moved the named location and changed its label. The [real islands comparison](real-islands.md) measures the 16 m relief, with a target of 40–80% of exposed shore rising 30 m in 50 m. The caves change the blocks after the relief, so that comparison cannot see these voids.
- A scratch check compared each metre returned by `hollow_at` with the floor and clipped roof, and independently grouped metres in world-aligned 2, 4 and 8 m cells by lowest floor and highest roof under surviving rock. All 24,595 carved columns and 9,058 nonempty far cells agreed. Of 19,040 roofed columns, 11,865 held sea. No cut touched the square's rim. Every marker addressed a wet section under at least 2 m of rock with at least 3 m of air above datum. The far check verifies the values sent to the risers. It cannot promise that a riser is visible at every angle.
- I formed island 1 of each seed again on the calling thread and compared every hollow's corner, size and span array against the worker result. All ten matched, including 11 caves. The existing forming test hashes land fields and would miss a change confined to hollow spans. `odin check src -vet-unused` and the isolated speed build passed.
- Seed 3's outward view at the inside camera was also run with `--after=10 --probe=3332,1355,3360,1375` and the clock running. All 99 wet roofed columns of this cave reported a supplied depth equal to −0.15 m minus the recorded floor. At (3346, 1366) the water was 0.85 m deep. `--why=3346,1366` reported a floor at −1 m, a roof 9 m over it and basalt above.

## Where a bigger cave should come from

The cross-joint is a first taste of a turn hiding a space from the entrance. Repeating sea chambers all through the hill would miss three important differences.

### Limestone, an inlet and a way out

[Palmer's analysis of limestone cave patterns](https://digitalcommons.usf.edu/kip_articles/4015/) explains why a stream swallowed at a sink develops merging tributaries. Diffuse recharge, flooding or mixing can instead enlarge many paths at comparable rates. Bed contacts and fractures guide the paths. The source of the water helps decide the pattern. A cave stream may also leave an abandoned higher passage as the outlet drops over time.

There is a particularly good Japanese example. [The Okinoerabu study, section 4.4 and figure 25](https://www.mdpi.com/2076-3263/15/10/393) maps caves, springs and dry valleys together. The show cave at Shōryūdō is 490 m long. The authors group it with upstream and downstream caves into a system over 4.2 km long, probably divided by roof collapses. The cave opens at the bottom of a doline. Reef limestone roofs it, with sandstone and conglomerate in the walls. This clarifies the earlier 3.5 km estimate in the [N3 working notes](../../foundations.md). A single entrance neither describes nor measures that system.

A first experiment on the raised reef could trace one dry valley to a spring at the low edge of the same soluble body. On layered rock, try a sinking stream and a lower outcrop where the soluble bed meets a less permeable one. Check the actual rock along the whole route. The existing trait for passing water also admits sandstone and fractured igneous rock. It cannot establish solubility. The existing depth-to-water estimate has a sentinel where water sinks, so a passage cannot simply follow its value there. Record how much water leaves the surface and where it comes out before showing an active stream at both ends.

### A tube belongs to a lava flow

[Kauahikaua et al. (1998)](https://pubs.usgs.gov/publication/70020452) observed an active Kīlauea flow field. On 4–10° slopes, roofed channels were typically about 3 m wide by 5 m high. In inflated sheets on a coastal plain below 1°, tubes could be tens of metres across but only 1–2 m high. Those are local active conduits. They give useful contrasting sections for a test. [Hawaiian Volcano Observatory's account of the ‘Ailā‘au flow](https://www.usgs.gov/observatories/hvo/news/volcano-watch-ailaau-largest-subaerial-kilauea-lava-flow) describes drainage at the end of the eruption and the surviving skylights, braided paths, levels and lava falls.

Start with a young fluid basalt flow whose vent, downhill course, thickness and later cover can be identified. The current vent builds an edifice. It does not preserve the route of each flow. A straight cut under every cone or a tube following today's eroded drainage would invent that missing history. Test a single drained run in a recorded flow, narrow on the slope and low on the flatter reach, with daylight where the roof fails. Its solidified flow margins, ledges and drop belong at different heights from the standing water and benches of a sea cave.

### Connected passages and the cut

[Paris et al. (2021)](https://perso.liris.cnrs.fr/apeytavi/website/publication/hal-03331697/) find routes from known inlets and outlets using fracture directions, permeability contrasts and favourable horizons. For this world I would first try two inlets sharing one outlet, reporting the host and the connected route. Check the passage graph after conversion to blocks by following face-connected cells at the intended headroom. A chain of diagonally touching blocks already failed at the end of a single sea cave.

There are two concrete limits to settle before enlarging that test. One floor/roof pair cannot keep a bridge of solid rock between two passages at different levels. A 4 km square of the current three 16-bit values per metre would cost 96 MB for one cave alone. Short, spatially indexed reaches with multiple vertical intervals where they overlap would allow a long cave to cross the edge of the current block volume. Verify the same stone from the upper and lower cuts and from a mined opening between them. [ADR 0004](../../adr/0004-water-near-the-player-is-a-depth-in-every-column.md) currently gives one water depth per column and a sea-level exception. A stream under a roof with another stream overhead needs a separate water decision. No such underground flow, karst network or lava tube is included in this change.
