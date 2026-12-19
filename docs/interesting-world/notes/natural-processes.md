# What a valley remembers

Baseline research on `main` at `3714ab6`, 2026-12-19. For the changes made since these measurements, see the [combined review](world-generation-review.md). The longer horizon is in [the plan](../../plan.md).

**Follow one catchment from the divide to the sea.** On the way down, a player should be able to guess where water will first run year round, which side of the valley floods, why the forest changes there and what a cut through the flat will expose. Then let the player check. I would start by giving each stream the water its valley receives. I expect the biggest visible return from letting that water and the climate change what grows.

## Two experiments on the current world

### Give the same island another climate

I held seed 7's start island, including rock, relief, exposure, wind, distance offshore and random draws, fixed. I replaced the mean air temperature at sea level, annual swing and offshore rain with the [climate functions](../../../src/climate.odin) evaluated at 26° N, repeated the rain sweep and scored the [communities](../../../src/communities.odin) again. This isolates those three inputs. I left sunlight, weather, soil depth and drainage alone.

- All 108,006 land cells changed climate zone, from warm-temperate or wet evergreen to subtropical. Only 4,679 (4.33%) changed plant community. All 2,863 reed marsh cells stayed put, with no new ones.
- On seed 6's start island the same test changed every zone and 1.12% of communities. The reverse test on seed 5's start, with a 40° N climate, changed every zone and 1.00% of communities.
- Repeating the original climate gave zero changed cells on all three starts and on seed 2, island 8. The default plant map matched the unmodified executable byte for byte.

This measures winners on the 16 m grid, before boundaries wander and individual trees and plants are placed. Keeping a valley a valley across climates makes sense. **The issue is that the valley brings the same trees with it.** Its row always asks for 80% tabu and 20% shii. The slope row always has the same three species. Ridge wood responds to dryness, and red soil to warmth. Counting climate zones overstates the variety you can walk through.

### Follow each mouth's rain upstream

I formed all 83 islands near the starts of seeds 1–10 separately, a total of 7,333,047 land cells. Of **5,210 river mouths, 855 on 42 islands** have an assigned annual runoff volume greater than all the rain on their upstream land. Even among catchments of at least 1 km², 22 of 409 do. On seed 6 it happens at every one of 126 mouths. Seed 7 alone would have hidden most of it, with six of 861.

Method in a scratch build, after `gen_init` and bound to that island, using the [final drainage](../../../src/erosion.odin) and the exact [mouth test](../../../src/rivers.odin) from `mouths_make`.

```text
Start each land cell with 256 m² and rain_at(cell centre) × 256.
In reverse g.order, add both totals to g.next if it is another cell.
At each outlet to sea with g.area >= HEAD_AREA and no lake on that cell,
compare 2,000 mm × g.area with the accumulated rain total.
```

The rain side counts every square metre, including ground where water sinks. The runoff side uses the game's effective area, already discounted on sinking rock. Mouth counts agreed with the game's report. This is a check of the generator's implied long-term supply. [Local water](../../adr/0004-water-near-the-player-is-a-depth-in-every-column.md) tops up a level and has no such volume budget. A real valley can import groundwater, and the game currently records no such transfer.

**A useful pair to keep.** On seed 2, island 8, two catchments differ by just one 16 m cell. Coordinates below are local to the island. Its world origin is (−39,213, 58,014).

| At the sea | Wetter valley | Drier valley |
|---|---:|---:|
| Local x, z | −1,272, −2,728 | −680, 1,832 |
| Area | 0.154880 km² | 0.155136 km² |
| Mean annual rain | 4,020 mm | 1,730 mm |
| Mean air temperature | 16.14 °C | 17.75 °C |
| Today's assigned flow | 9.81 L/s | 9.83 L/s |
| Trial water balance | 15.40 L/s | 3.92 L/s |
| Trial water width from the current rule | 1.74 m | 1.00 m minimum |

For a sensitivity test I used [Komatsu, Maita and Otsuki's 43 Japanese forest catchment datasets](https://kyushu-u.elsevierpure.com/en/publications/a-model-to-estimate-annual-forest-evapotranspiration-in-japan-fro/). Estimated annual loss in mm is 376 + 31.4 times mean °C. Subtract it from basin rain, multiply by area in m² and divide by 31,560,000 seconds to get L/s. In each basin, the effective area equals the geometric area. I assumed forest throughout, no net change of storage and no underground exchange. These are illustrative annual means. They cannot predict a flood, a dry month or the permanence of a brook. Width is the nominal value before local variation. The one-metre floor hides some of the difference.

## What to try, one change at a time

### 1. Give the bed and its water different histories

Keep the [traced rivers](../../adr/0003-rivers-are-traced-from-the-simulation-and-cut-by-design.md), their downstream levels, the bare stone bed and the erosion grid fixed for the first experiment. After `land_rain`, accumulate water alongside area in drainage order. Initially let it drive the ordinary flow and wetted width only. Keep the flood-scoured width independently visible. A [previous experiment](../../open-decisions.md#decided) narrowed the whole gravel bed and ferns hid the stream. Check both the ribbon and the blocks, especially starts, confluences and lips above falls.

Next, use seasonal rain and temperature to split water between soil, quick runoff and slow release through rock. Route the slow share to a spring or the coast and debit it once. A dry bed above a spring, a permanently running reach below it and a stony torrent after a storm should be three possible outcomes. Only classify permanence once there is a dry-season estimate. Track losses and storage separately from discharge. A [study of 14 Japanese volcanic catchments](https://hess.copernicus.org/articles/20/1133/2016/) found younger catchments tended to have steadier flows. Use that as a test of permeability and storage, with exceptions allowed. Volcanic age alone cannot specify a river network.

### 2. Make a change of country visible in the trees

Keep valley, slope, ridge, shore, storm gap and wet ground as local sites. Give them a regional pool of plants that could arrive, using the [animal arrival rules](../../../src/arrivals.odin) as precedent. Filter species by winter cold, warmth, summer water deficit, root saturation and exposure, with overlap. Let stand age and shade decide which establish. A site with no eligible tall tree should be able to stay open.

Start with a warm evergreen slope and a cool mixed wood. Change crown outline, height, spacing, understory and litter together. [Yakushima's vegetation survey](https://www.env.go.jp/nature/isan/worldheritage/english/yakushima/plant.html) describes overlap between broadleaf and conifer woods, then scrub and bamboo high up. Judge a climb by the transitions it actually crosses. A low island may never reach the upper belts. Repeat the climate swap and count **which species replace one another within the same site**, then compare the skyline and a walk under the canopy.

### 3. Let the river build the valley floor

[The erosion pass](../../../src/erosion.odin) already totals rock removed and passes it downstream. Sheltered water receives a share. [Slide lakes](../../../src/events.odin) use a separate silt estimate. Along the way the river has designed bars and banks, but it leaves little record of its earlier courses. On seed 6 at (616, −3,752), several nearly straight strips cross the mud beside the outlet. This is a good place to check whether that changes.

First try a late forming pass on gentle reaches with room between rock walls. Split the load into gravel and fines, deposit what a reach cannot carry, allow later scour and subtract stored material from what reaches the sea. Account for lake trapping in the same budget. Keep thickness above bedrock so the cut tells the same story as the surface. [SPACE](https://gmd.copernicus.org/articles/10/4577/2017/) gives the conservation principle. Measure sediment supplied, stored and exported before attempting channel movement.

Then let a few dated floods shift the stream where the bank is erodible. Keep the old bed as buried gravel. A low ridge beside the new channel can shelter a wet hollow. Test a spill from the river over connected ground, including the route back in from downstream. A narrow rock gorge with comparable flow should stay narrow.

### 4. Let the wet ground explain itself

Today [wetness](../../../src/land.odin) is smoothed drainage area and the water table approximates height over a stream or the sea, with exclusions for sinks. Of 92,883 grid cells won by marsh, 73.7% are below 2 m elevation. That says little about salinity or time underwater. Keep the existing dry crater and porous reef as controls.

Use water source, time the roots stay wet, flood access, salt exposure and material underfoot. A flooded wood can stand on hummocks where water recedes. Reeds can take a more persistently flooded opening. A seep can feed a fen away from a stream. A rain-fed bog needs a history of peat accumulation. [Field evidence and five tests](wetlands-and-floodplains.md) include a mountain wetland on Yakushima where a tributary fan changed the drainage. That is the most interesting test here. Let a fan obstruct a small valley and see whether a wetland appears upstream and drains again when the outlet cuts down.

### 5. Give mountains a weathered surface and a recent past

The five crater islands have a median crest fall of **1.34 m** against Aogashima's **0.63 m**, yet **1.3%** of their interior is steeper than 60° against **2.9%** there. Those are medians of the rounded start-up figures against [the same 16 m measures](real-islands.md). One reference and five examples make this a diagnostic. More reference islands would be needed to set a target.

Test mobile ash or weathered rock over intact beds. Let it accumulate and creep on a shoulder, strip off a scarp and collect at its foot. Try it first on the existing ash mantle. On granite, test whether the same distinction rounds divides while leaving jointed rock exposed in gorges. [Measured soil production](https://www.nature.com/articles/41056) supports testing thickness-dependent weathering. The measurements are Californian, so fit no Japanese rates from them. For a second experiment replace the single best slide with a dated set of failures where the host permits them. The same storms should leave scars, debris fans, dammed water and patches of recovering forest.

Keep the [failed height-weighted erosion experiment](../../foundations.md#step-25-as-built-climate-per-island) in mind. It lowered summits by 7–47 m and barely moved drainage density. For truly large rivers the missing ingredient is catchment size. The largest effective basin at a mouth here was 11.98 km², against [86 km² on Yakushima](real-hydrology.md). The [larger-land work](continents-forming.md) has a separate implementation on `play`. Evaluate what can be reused independently on `main` before repeating it.

## Where that leaves the rest of the world

- **Plates and coasts.** Use the timing and direction of deformation to drive a sequence of uplift and drowning. For the raised rock coast, compare terrace widths and heights along [Sado's Ogi Peninsula](https://www.jstage.jst.go.jp/article/zisin1948/29/1/29_1_55/_article/-char/ja/), where an earthquake exposed a wave-cut bench. Compare matched shoreline sections. Keep reef-built Kikaijima for reef islands. Test tidal access and sediment movement along sheltered bays before adding new shore plants.
- **Underground.** Let some of the water lost into limestone form a freshwater lens, as observed [on Tarama](https://www.jstage.jst.go.jp/article/jsidre/84/2/84_I_159/_article/-char/en), or emerge at a contact where the rock allows it. Give a solution passage an inlet and an outlet. A [lava tube](https://volcano.wr.usgs.gov/volcanic_ash/glossary/lava_tube.html) instead follows the buried slope of a flow that drained. Test both in the cut. Flowing water at two heights in one column needs a separate change to local water.
- **Climate and disturbance.** Fit wet and dry seasons from [station records](real-climate.md). Keep the prevailing swell separate from seasonal rain winds for the first test so every coast does not move. Where the cold season warrants it, store snow and release meltwater. Require evidence of past ice before carving glacial valleys. Let animals use the resulting perennial pools, connected reaches, fruiting woods and gaps only where they could arrive.

## How to judge the first change

Use the two valleys above, seed 6's mud flat, seed 7's south inlet (424, 808), its slide (−2,044, −1,984) and its reef neighbour, island 8. Hold back seeds 11–40. For changes confined to present-day water, compare raw heights and drainage separately from maps that paint the new river. Check each confluence, each sink and the total water budget. Recheck the old island measures after any change to relief.

Keep state in [Formed](../../../src/regions.odin), put conditions on named [fields](../../../src/fields.odin), expose causes through `--why` and keep the same [generator at every cell size](../../adr/0001-one-generator-sampled-at-a-cell-size.md). Extend the determinism check to the new fields. Time forming and run the three benches. Review matched overhead, cut and walking views. The decisive question for the owner is whether you can tell what happened to a valley before reading its explanation.
