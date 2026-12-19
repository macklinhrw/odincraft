# Where the forest changes

Field notes on `3714ab6`, 19 December 2026. All sites came from the ordinary island draw. The clearest boundary I could follow from above and then recognise on foot was **inside one climate zone**. On 2/8 the pale susuki of the crater lip gives way to a dark, sheltered wood on the floor, 90 m below. Both get over 5,700 mm of rain. Keep that contrast when changing what grows in the wood.

## What the climate map misses

Two west-facing slopes, 33° and 32°, each have 0.9 m of ash soil. On 10/5 the game calls the site too dry for tall closed wood (27.0 °C, 1,486 mm a year). On 2/8 it describes moss hanging from the forest (14.4 °C, 4,954 mm). Both use the same planting rule. Trees take 85% of canopy places, split 70% shii, 15% tabu and 15% camellia. By chance the nearest tree in each is a 17 m shii three metres away. At walking height I could tell them apart by the sea through a gap. The brown litter steps, green undergrowth and bright crowns gave little clue to the rainfall. These are deliberately matched examples. Elevation, history and shelter differ.

Across all 83 islands near the starts of seeds 1–10, I counted the [community](../../../src/communities.odin) winner against `zone_at` at each 16 m land cell centre. These are 7,333,047 draws before displaced edges, bare rock and canopy gaps. Visible forest area will differ.

| Climate | Share of land | Laurel forest wins within it |
| --- | ---: | ---: |
| Warm-temperate | 60.10% | 47.5% |
| Subtropical | 31.57% | 47.1% |
| Wet evergreen | 7.43% | 63.3% |
| Cool-temperate | 0.845% | 44.5% |
| Dry evergreen | 0.052% | 50.4% |

Just 3,796 cells were dry. None were subalpine. On 6/1 alone the same forest wins 39.8% of cool ground and 40.3% of warm. Two sites 120 m apart cross from 86 to 83 on Kira's warmth index (monthly degrees above 5 °C, summed). Both have the same forest and litter.

[Climate](../../../src/climate.odin) sets sea temperature and rain from latitude, cools the air by 0.65 °C per 100 m and sweeps one wind across the relief for rain. The first matching zone supplies a description. Cool takes precedence over wet, as does subtropical. The [race](../../../src/fields.odin) instead tests each site's conditions. Only ridge wood reads climatic dryness. On very wet ridges it drops out, leaving the always eligible laurel forest more room. No [ground plant](../../../src/plants.odin) tests climate directly. Wetness measures contributing land and Cold measures height above drainage.

## First trial on the wet climb

On 2/8 sample east every 132 m from `-39639,57120` to `-39111,57120`. The five sites climb from 403 to 527 m, warmth falls from 125 to 115 and rain rises from 4,109 to 4,911 mm. All five draw laurel forest over litter. On Mikurajima, [Kamijo et al., pp. 18–19](https://www.jstage.jst.go.jp/article/vegsci/18/1/18_KJ00006916465/_article/-char/en) found shii grading into a shorter mixed wood including *Eurya* around warmth 125. The authors suggest wind stress. Treat the overlap as a place to test, with no fixed altitude line.

1. Keep the named site draw and stand age. Renaming a row changes its noise seed. Within slope wood, try overlapping warmth and exposure windows that increase the share of hisakaki on cool wet shoulders. Leave tall refuges down sheltered gullies. In damp shade try continuous patches of moss on the ground with fern margins. The lower canopy should trace the shoulders from a kilometre away and the floor should give the walker a second clue.
2. Follow [flora, site and age](../../foundations/vegetation.md). Check reach and a viable host before drawing each plant from an island's pool. [Ando et al.](https://doi.org/10.1111/oik.08068) found wood pigeons moved between islands 4 km apart and dispersed mostly small seeds. Give dispersal modes separate chances and report failed crossings. Never fill an empty draw with absent shii.
3. Keep the resolved mix in `Formed`. Use it for [near trees and cover](../../../src/trees.odin), [distant columns](../../../src/gen.odin), shade, place names and `--why`. Compare the climb blind at 1 km, 200 m, on foot and with `--bare`. Check that the crater rim stays open and a single colour band never follows the 85 or 125 contour.

## Two further checks

On 6/1, test whether any deciduous wood can establish before promising beech in the description. [Yagihashi et al.](https://www.jstage.jst.go.jp/article/seitai/53/2/53_KJ00000883860/_article/-char/ja/) distinguish Japanese beech and oak ranges using winter cold and precipitation in both seasons alongside warmth.

For the dry slope, measure summer water shortage first. [Yoshida et al.'s twelve Chichijima sites](https://doi.org/10.5026/jgeography.111.5_711) link shorter forest to depleted summer soil water. The scrub station actually received more annual rain than the western observatory. Try one monthly water balance at forming, using rainfall fractions from [JMA monthly normals](https://www.data.jma.go.jp/tcc/tcc/products/climate/climatview/graph_mkhtml_nrm.php?m=1&n=47971), demand and storage limited by soil depth. Test for open scrub on thin crests with sheltered green fingers reaching uphill along seeps.

## What a cut can tell the player

On 10/0 the red soil row favours dry humps where soil thins. Its description promises red clay. With 0.6 m of soil the actual column is litter, loam, broken breccia. At 1.1 m the second block below the surface really is red clay. [`gen_volume` and `block_below`](../../../src/gen.odin) need over a metre to reach that horizon. Describe only the layers present.

An estimate from paired [soil and soil-depth maps](../../../src/land_report.odin) puts 61,080 of 61,380 red samples on 10/0 below 1 m depth, 99.5%. The same check gives 96.4% on 5/0 and 98.4% on 8/4. Exclude the legend, match the shaded red swatch allowing byte rounding, then count depth pixels with blue divided by (red + 1) above 0.864. This bounds the ratio conservatively on the depth ramp. Only the cuts check individual blocks.

## Repeat the views

Use the baseline binary with `--seed=S --island=I --near=0 --day=80 --hour=10 --weather=0 --pace=0 --shot=out/biomes-review/NAME.png`. Each row gives separate views. For a site report run `--why=X,Z` separately with the same seed and island.

| S/I | From above | On foot |
| --- | --- | --- |
| 10/5 | `--over=-84721,-33943 --span=200 --tilt=55 --turn=325` | `--above=-84721,0,-33943 --look=213,-7` |
| 2/8 | `--over=-38811,57820 --span=200 --tilt=55 --turn=325` | `--above=-38811,0,57820 --look=213,-7` |
| 2/8 | `--over=-39639,57120 --span=1020 --tilt=65 --turn=0` | `--above=X,0,57120 --look=157,-8` at either end |
| 2/8 | `--over=-37925,58400 --span=1250 --tilt=65 --turn=0` | `--above=-37650,0,58500 --look=279,-6` then `--above=-37980,0,58300 --look=270,-6` |
| 6/1 | `--over=70381,-26677 --span=320 --tilt=80 --turn=90` | `--above=70381,0,Z --look=60,-7` at Z = `-26737` and `-26617` |

For 10/0 at 2560 × 1440 add `--span=36 --tilt=90 --turn=0 --cursor=1280,720 --why`. At `--over=-1547.5,-1475.5` step `--cut` from 59 to 58 to 57. Compare `--over=-1251.5,-691.5 --cut=188`.
