# Follow the water over the lip

Research on `main` at `3714ab6`, 2026-12-19. These are observations and trials for the owner to judge. The measurements predate changes to runoff. All pictures, films, logs and experimental builds are local in `out/flow-review/`.

**Start with the direction of the strands. Then make the bed, the sheet and the receiving pool meet.** A one-line shader trial made the downward movement measurable in a shot where the baseline looked like static. It also exposed the straight sides of the sheet. A change to discharge alone would leave both problems in place.

Watch `gorge-compare.mp4` and `pool-compare.mp4` left to right. The three panels show today's water, a stable direction, then a trial that follows time since leaving the lip. Look at `widecrest.png` next. The last few metres of the river are missing under much of that white rectangle.

## Where the sheet starts

[Drainage locates the stream](../../adr/0003-rivers-are-traced-from-the-simulation-and-cut-by-design.md). On a steep run, enough drainage, a resistant bed and what stands below it can give a gorge. [Every jump in the designed surface over 2.5 m](../../../src/rivers.odin) gets its own fall, including jumps between steps. Smaller drops use [the local water's side faces](../../../src/water.odin). Compare the 3 m `short.png` with `step.png`. One has a bright flat lid and a vertical curtain in front of another spill. The other has a row of blue teeth. Their reflection normal still points up. Try tipping it toward the actual face on steep sheets and keeping the white close to the toe.

In `falls_make` the sheet starts 0.6 m past the designed break, with a flat 1.6 m connector reaching back and 14 intervals of free fall. In `reach_build` the **lower** segment gets wider at the pool. In `river_near` the nearest edge wins, so that wider segment can claim ground upstream of the break. Even a winning upper segment can lose water where the lip bed, only 15 cm below design level, rounds to whole blocks. The sheet knows neither result.

I sampled all 480 falls on the ten start islands of seeds 1–10. I took 33 positions across the connector at each of 17 stations along it, queried [ground](../../../src/gen.odin) at the containing metre's centre, rounded as in `gen_columns`, applied the sea rule and required over 15 mm of designed water. I counted a match within 0.5 m of the upper level. I repeated across the final row against the lower level.

| Screen for a bad join | All 480 | 86 over 30 m |
|---|---:|---:|
| No upper match under the connector | 228 | 60 |
| No upper match even allowing 1 m | 164 | 39 |
| More than half the connector samples at the lower level | 370 | 85 |
| Fewer than half the landing samples match the pool | 145 | 58 |

These are footprint tests. Samples repeat columns and omit later spreading, corner interpolation, roofs and edits. A steep approach can miss the height tolerance. They cannot count visible gaps. See `contacts.txt`, `metrics.txt`, `check*.log` and `audit-src/observe.odin`.

**Seed 6 gives a clear case.** The 28.90 m fall is fed by an 8.18 m channel. Only 10 of 561 samples find the upper water and 551 find the pool. In the running game at x = −2018, z = 1197 the water stands at 41.49 m. One metre south it stands at 12.15 m. The sheet starts near z = 1200 at 41.10 m (`widecrest.log`, `survey6.log`). A player looking downstream sees the valley through the join.

**Trial to make next.** Within the channel, give the last upstream and first downstream cross sections a shared boundary perpendicular to flow. Let the pool widen downstream of it. Sample the resulting wet edge across the lip at 1 m through the generator, retaining contiguous openings and intervening rock. Launch each tongue from its actual upper edge and end it at the first rock or water it hits. A hit on a ledge becomes a short run and another spill. Carry the same openings into the far strip and exclude only those edges from ordinary side sheets. Keep these records per island, independent of chunk loading. Re-evaluate affected outlets locally after edits. Check that clamping a steep lip hasn't erected a dam upstream.

## Why the fall looks frozen

[The water shader](../../../src/shaders.metal) projects world x,z onto a sideways axis recovered from per-pixel position derivatives. Small changes of axis multiply by kilometres of position. On the horizontal connector the normal has almost no horizontal component, so the added epsilon chooses a diagonal. The two noise bands descend at fixed 12 and 10 m/s. The geometry and [spray](../../../src/rivers.odin) follow gravity. On seed 7's 54.26 m fall they take 3.33 s and reach about 32.6 m/s vertically. The bands take 4.52 and 5.43 s.

I captured 61 frames at 30 fps from a fixed eye in the gorge. For each pair I subtracted the temporal mean image and searched −15 to +40 rows for the vertical shift giving the least squared error, pooled over the film. Three 21 × 72 px windows start at x = 501 and y = 65, 225 and 365 in the uncropped 1024 × 576 frames. A second measure is mean absolute brightness change between adjacent rows across the sheet (8-bit grey, x = 493–526, y = 90–389).

| Trial | Best downward shift, upper / middle / lower (px per frame) | Adjacent rows |
|---|---:|---:|
| Original | 0 / 0 / 0 | 23.05 |
| Replace the sideways axis with `normalize(float2(-in.flow.y, in.flow.x))` | 6 / 8 / 9 | 2.29 |
| Local coordinates and time of departure | 8 / 14 / 23 | 3.55 |

Zero means a fixed pattern dominates this test. Perspective also changes pixel speeds. The middle trial changes only the axis. The last uses the existing four floats per fall vertex for signed position across the stream, flight time at that row, half-width and a tag carrying discharge per metre. It samples at world time minus flight time, fades the margins, and breaks a clear core into aerated strands. It changes contrast too. Some bands still look silky, the broad fall approaches solid white, and the pool and cubic spray remain detached. See `displacement.txt`, `pixels.txt`, `phase.py` and `wide-phase.mp4`.

### Two further trials

- **Give the lip low and high points.** Let a small stream thread the lowest gaps and a larger one join them. In the sample, 199 falls hit the 0.4 m/s launch floor. The shader's `smoothstep(0.4, 1.3, speed)` mixing weight has median 0.00047 and maximum 0.199. Use discharge per *wet* width and flight time to vary coverage. [Carrillo et al.'s weir measurements](https://www.mdpi.com/2073-4441/13/11/1593) show an intact inner core giving way to increasing aeration. Their laboratory thresholds need testing on irregular lips.
- **Put the white at impacts.** Today four quads sit 6 cm above the pool and receive a unit flow vector. Instead spread a short-lived foam trace from each actual impact onto connected wet tops, turn it downstream at the outlet and let the sides recirculate. Darken wet rock within splash reach. Shade direct light with the existing terrain shadows where affordable. Water currently sees cloud shade and sky, even in a tight gorge. [Wilcox and Wohl's field measurements](https://www.umt.edu/wilcox/documents/publications/wilcox-and-wohl-2007-geomorph.pdf) found faster streamwise flow above steps and stronger turbulence in pools. Treat speed and turbulence separately. [Scheingross et al.](https://lamb.caltech.edu/documents/19674/Scheingross_et_al-2017-GRL.pdf) observed drilling and sediment armouring in homogeneous model rock. Try a scoured pocket under the jet and sediment on quieter margins before cutting an overhang into every wall.

## The stream between falls

[The 30 Hz step](../../../src/water.odin) transfers depth by surface difference, with no retained momentum. It resets supplied river cells both ways, holds sea and loaded rims, leaves lake interiors free and blocks direct exchange between supplied surfaces more than 2.5 m apart. The fall mesh transfers no water. In `bank.png` → `dig1.png` → `dig5.png` the far end of a new ditch fills from dry to 0.01 to 1.07 m. Deepening an adjacent supplied bed by 4 m immediately adds 4 m of water at the same surface level. Preserve the visible advancing front. A working diversion needs an inlet, outlet and a transfer across the fall as envisaged in [Water D7](../../foundations/water.md). [Chentanez and Müller](https://matthias-research.github.io/pages/publications/hfFluid.pdf) demonstrate exchanging mass and momentum across a height field and free flight. A timed transfer per opening is a smaller trial here.

### Where the current disappears

1. **No gradient.** In the stepped reach, 125 of 197 visible-depth supplied freshwater cells within 22 m of (−2660, −141) had zero centre velocity at 2 s to six decimals. The fixed pools lose throughflow. Keep a downstream tangent from the reach, constrained by wet neighbours and openings, for drawing transport through connected pools. Let real spills take over and suppress the hint at blockages, in lakes and in isolated edits.
2. **Stale mesh.** Rebuilds depend on depth changing by over 4 mm. Velocity and newly available neighbours can change with depth fixed. In three ordinary timed loads near (−90, 247), 11–13 of 118 supplied cells within 14 m retained a zero first-corner vector on the mesh while the recomputed vector exceeded 0.01 m/s. All 118 were meshed once. Invalidate shared edges on load and unload, and refresh after the first solved step and material flow changes within the existing rebuild budget (`mesh.txt`).
3. **Too little contrast.** Median centre speed there was 0.075 m/s. Sky ripples dominate the weak normal perturbation and foam begins at 1.3 m/s unless the surface breaks. In `slow-compare.mp4` the median pixel's brightness range over two seconds was 0/255, still 0 after a forced rebuild, then 3 with a small highlight carried by that velocity (x = 378–515, y = 346–464). The trial is too speckled and stretches over long times. Try sparse flecks confined to shear lines or leaf litter. Keep the shader's two staggered phases and vary their start locally to avoid a common pulse, as in [Vlachos's flow experiments](https://cdn.fastly.steamstatic.com/apps/valve/2010/siggraph2010_vlachos_waterflow.pdf).

## The view from above

The broad fall survives at spans 115, 300, 850 and 1650 m. At 850 the lip still has [local water](../../adr/0004-water-near-the-player-is-a-depth-in-every-column.md). At 1650 the probe reports the unloaded wall. The [far strip](../../../src/shaders.metal) supplies zero velocity, constant stream depth and feathered edges. [The fall stays](../../../src/render.odin), but the last ordinary step loses its white. Retain an averaged streak at breaks where it spans pixels, filter strand detail by pixel footprint and fade the 220 m spray cutoff. Test with trees present as well as bare. The narrow gorge is often hidden by its rim.

**A separate mask error.** [Streaming](../../../src/world.odin) centres on the [ground focus](../../../src/above.odin). The far-water discard checks the 32-chunk wrapping mask only within 15 chunks of the *eye*. At the mask camera below, increasing span from 590 to 592 m moves the eye from chunk x = −99 to −100. The centre stays in −84 and is still loaded. The far strip can draw there too. Changing only the guard to use `f.cam.xz + f.focus.xz` changed zero pixels at 590 and 14 by at least four codes in one channel at 592 in the same 48 × 32 px patch starting at (936, 540). A repeated baseline at 592 matched throughout that patch. Small here, worth fixing independently. See `mask-metrics.txt`. Preserve the wrap guard and test large origins.

## Recheck on the same ground

Use `out/nature-review/odincraft --shot=out/flow-review/test.png --day=80 --weather=0 --hour=12 --size=800x450` plus one row. Seed 7 unless specified. Exact commands and probe boxes are in `recipes.txt` with the common flags in `shots.sh`.

| Picture | Additional arguments |
|---|---|
| Broad lip, then below | `--seed=6 --fly --pos=-2018,44,1195 --look=200,-48 --after=4` then `--seed=6 --fly --pos=-2026,18,1219 --look=23,15 --after=4` |
| Broad fall across scales | `--seed=6 --over=-2018,1200 --turn=23 --tilt=50 --bare --span=115`, then 300, 850, 1650 |
| Narrow lip, gorge, foot | `--fly --pos=-1259.6,76,-2096 --look=180,-17`, `--fly --pos=-1257,41,-2109 --look=189,15`, `--fly --pos=-1258.8,21.7,-2097 --look=189,-19` |
| Short fall, step, slow reach | `--fly --pos=-979,36.8,-370 --look=72,0`, `--fly --pos=-2671,29,-148 --look=128,-19`, `--fly --pos=-91,2.7,241 --look=179,-20` |
| Mask, then cut | `--over=-2660,-141 --turn=90 --tilt=35 --bare --pace=0 --size=960x540 --span=592`, `--over=-1260,-2092 --turn=180 --tilt=41 --span=92 --cut=48` |

The stock [shot path](../../../src/main.odin) uses elapsed time for the shader and `--after` for posed spray. Separate shots cannot time the strands. The scratch recorder held time until loaded, stepped [the clock](../../adr/0008-one-clock-for-everything-that-moves.md) at 60 Hz and recorded every second frame from 1 to 3 s with the same elapsed time for spray. This can freeze an early mesh, hence the ordinary-load checks. `restore.sh` restores lossless PNG frames for the measurements. No timing claims from recording.

Before adopting a change, repeat at pause, 1× and 4× through a pan and cut. Check a still lake, a blocked lip, a breached bank, a negative chunk boundary and both sides of 2.5 m. Compare maps and all three frame benches. Compare drop records and quad bytes formed alone and together, since [the baseline determinism test](../../../src/forming_test.odin) hashes only height, wetness, age and community. Ask the owner to point downstream on a still and follow one streak from wet rock to the pool in motion.
