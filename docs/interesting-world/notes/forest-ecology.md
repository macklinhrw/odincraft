# Reading a storm in the forest

Follow the five metres of fallen shii at 612, −2554 on island 7/0. The stump marks the old tree's root. The stem lies south of it in a gap about 34 years old. The bark has darkened, a patch of moss has reached it and young stems are closing the opening. This is a generated history. The player can dig the wood and the older rock underneath.

The field references, earlier experiment and their limitations are in [Woods up close](woods-up-close.md). The following thresholds are game rules, with no claim of local field calibration.

## What grows in the gap

A candidate storm must be younger than the stand it hit. Where two gaps overlap, the latest event wins. Some suppressed stems have a head start, others establish after the storm. The seed offsets each stem's effective age by up to eight years in either direction. Young stems use the stand's growth curve and can enter the layer between the canopy trees after 26 years. The community limits recruitment even in a gap.

A fallen tree can leave a stump alone or a stump and a length of trunk. Scrub and tree ferns leave neither sort of log. A stem tries the grid axis nearest the storm direction and sometimes a second axis in an oblique wind. A ledge can catch it one metre below its stump. The supported piece must be at least two metres long, stay clear of trails and have solid ground under its blocks. Other stems or terrain may interrupt the final visible span. The remaining length and the odds of wood surviving decrease with age. Moist sites accelerate decay. The colour, grain, cut ends and moss all share a bark block that remains wood.

Trees grow before the ground plants. Each column records whether leaves stand at least three metres above its own ground. Nine neighbouring columns, including the centre, determine local cover. One column with five layers of leaves contributes once. The one metre border already present for meshing supplies the neighbours across chunk boundaries. This costs one temporary eight-byte record per column in the nearest level. The map still uses the stand estimate. A point inspection reconstructs the near chunk to describe the generated floor.

Local cover admits bracken in openings, ferns at intermediate cover and manryō under more closed crowns. Alder swamp reeds need light and saturation. Spring fen sedges respond to seepage, bog sedges to peat and tidal herbs to salt. A flooded passage beneath an intact roof leaves plants above it dry. Moss can colonise damp wood, exposed stone and wet ground in fens and bogs, with salt and standing water limiting it.

## Check on the development build

On seed 7, island 0, sample chunk coordinates with `hash(cx,cz,1729)%97 == 0` and a community at the middle. Ignore the two outermost chunk rows on each side of the region. The sample had 312 chunks. In each, take the central 28 × 28 metres of ground with soil cover, an air block immediately above and a valley, slope or ridge community. Compare the stand estimate and local cover to the fraction of columns holding leaves on the wider 5 × 5 metre square. The two local squares overlap. This checks agreement with generated crowns. It cannot validate actual light levels.

| Measurement | Result |
|---|---:|
| Eligible metres | 158,353 |
| Mean absolute error of the stand estimate | 30.67 percentage points |
| Mean absolute error of the nine-column estimate | 7.56 percentage points |
| Bracken below one third cover | 12,513 of 51,991 |
| Bracken above two thirds cover | 0 of 73,532 |
| Manryō above two thirds cover | 2,186 of 73,532 |
| Generated wood blocks with recorded decay in the full chunks | 161, all supported |

A separate tree census swept the same island in 128 m bands, counting each root in its own band. It found 2,721 trunks of at least two metres plus 1,872 separate stump records. The mean height of living recruits rose from 2.48 m in openings under ten years old to 7.54 m in openings 40–50 years old. These are different stands sampled at one time. Changes to island relief and drainage can move the sites.

## Looking in game

The matched control in `out/living-forest/stand-log.png` uses the same terrain, trees and camera as `fallen.png`. It restores the stand estimate and grass on fallen trunks and disables the moss and rot tint. Compare `stand-cut.png` and `growth-cut.png` above the same opening. The cut uses `--over=612,-2551 --turn=303 --span=47 --tilt=64 --cut=19`. On the middle of the stem, `--why=612,-2550` reports leaves over five of nine columns and moss strength 11 of 15.

```sh
build/odincraft --shot=out/fallen.png --seed=7 --above=617.5,0.1,-2547.5 --look=303,-20 --day=190 --near=0 --hour=10 --weather=0.1,1100 --pace=0 --size=800x500
build/odincraft --why=612,-2554 --seed=7 --near=0
for day in 190 290 10; do
  build/odincraft --shot="out/season-$day.png" --seed=6 --over=592,816 --span=90 --turn=196 --tilt=38 --day="$day" --near=0 --hour=10 --weather=0.1,1100 --pace=0 --size=800x500
done
```

Birch turns gold, alder dulls to olive and fir stays green. Reeds, sedges, susuki, bracken, short grass and knotweed take a straw colour. The material IDs come from the game's material enum. The calendar uses the selected day and hour plus elapsed world time. Colour changes while the clock runs. Winter leaves retain their geometry, opacity and contribution to shade. The timing is shared across climates. Regeneration, rot and moss are generated once from history. Cutting a tree does not yet start a new succession cycle.
