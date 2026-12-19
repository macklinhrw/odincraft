# Wetlands and floodplains on wet temperate islands

[Real hydrology](real-hydrology.md) follows streams to their beds of stones. Beyond the bed, a river can build a floodplain with a dry sandy bank, a wet wood and a peat-filled old channel side by side. [Defra and Environment Agency, *Guidebook of Applied Fluvial Geomorphology*, pp. 53–56][rivers]

**Where can floodwater get in? What keeps roots wet between floods? What has accumulated underfoot?**

## What keeps the ground wet

Peat builds where plant remains accumulate faster than they decay. Persistent saturation limits oxygen and slows decay. Dark soil alone tells little about peat depth. [New Zealand Department of Conservation, §4.3][peat]

| Ground | Water supply and clues in a cut |
|---|---|
| **Fen** | Water that has passed through mineral ground reaches the rooting layer, often as a seep or spring. Look for sedges and mosses over peat in a basin or on a gentle slope. The supply can be acidic or lime-rich. [Irish wetland survey manual, type 4][fen] |
| **Raised bog** | Peat can build above a former fen until rain feeds the living surface. A gentle dome holds water above the surrounding water table. The deepest peat can be in the middle, with a narrow fen round the foot. [JNCC, §§1.1–1.3][bog] |
| **Blanket bog** | In cool, persistently wet oceanic country such as western Ireland and Scotland, peat can follow the shape of the uplands across gentle slopes. It needs neither a basin nor a nearby stream. [JNCC, §1.4][bog] |
| **Swamp and marsh** | Both can have fluctuating water over mineral or well-decayed organic soil. In [British Columbia’s classification][swamp], trees or shrubs often root on hummocks in a swamp. Reeds and other emergent herbs dominate a marsh. [Ireland’s type 5][fen] includes reed swamps. |

**How long the water stays matters.** At Kushiro, Hokkaido, Japanese alder colonised bare ground exposed after an experimental flood drained. Typhoons in 2016 flooded the site for over a month. By 2019 more than half the trees counted in 2015 had died. [Fujita, Kaneko and Sato, 14 years of observations][alder]

## How the river leaves a plain

- **Sideways.** Rock walls limit channel migration. On erodible ground a moving bend cuts the outer bank and leaves a point bar inside. A shortcut across the bend can leave an oxbow. A breach can divert the river onto another course (avulsion). Downcutting can strand the older plain as a terrace. [Defra, ch. 2][rivers] and [Japan’s GSI, former channels and levees][gsi]
- **Upwards.** Floods spilling over the banks tend to leave thicker, sandier deposits close to the channel, building low natural levees. Finer silt and clay travel farther into the low backswamp. Old channels and gaps in the levee concentrate flow, so equal distances from the river can receive different loads. [Defra, pp. 53–56 and 111–112][rivers]
- **Across a gravel bed.** Abundant moving gravel can build bars that split the flow into braids. On New Zealand’s Waimakariri a flood scoured deepest where channels shifted sideways. Gravel filled other channels. Most change lay in the central belt. Slope alone cannot pick a channel pattern. [NIWA’s repeat surveys][braids] and [Defra, pp. 60–65][rivers]

## What Japanese surveys found below ground

1. **A fan can dam a wetland.** At Hananoego on Yakushima, a side stream’s fan pushed the channel west. Surveyors suspect downcutting weakened the dam. One earlier core showed moss peat to 25 cm, sandy peat to 60 cm, then alternating gravelly and organic layers. [Kyushu Regional Forest Office, pp. 2 and 7][fan] and [Sohma, fig. 2, 40 m station][core]
2. **Mineral load and total thickness can vary independently.** In Kushiro’s Kuchoro backswamp, cores 150 and 250 m from the channel recorded 0.521 and 0.098 kg/m² a year of mineral matter since 1963. Yet total deposits averaged 3.7 and 3.4 mm a year respectively. [Fujimura et al., p. 157][kushiro]
3. **Floods still reach abandoned channels.** Four Ishikari oxbows had coarse bed material beneath fine flood deposits. Only one had thick intervening layers of alternating sand and mud. [Hori and Ishii, text and two cores in fig. 4][oxbow] On the same plain, researchers linked widespread peat formation to shallower summer water and a drop in river sedimentation below 0.6 mm a year. That figure is specific to their sites. [Ishii et al., pp. 2 and 18–19][ishikari]

## What the maps can tell us

On `main` at `3714ab6`, the [field overlays](../../../src/fields.odin) draw on [16 m terrain](../../../src/land.odin) and [64 m rainfall](../../../src/climate.odin).

- `wetness` smooths the area draining through a cell. It finds converging flow. Annual `rain` and `dryness` give climate context. None measures how long roots stay saturated or whether mineral water reaches them.
- `cold` measures height above the stream or shore reached along the drainage path, a variant of height above nearest drainage (HAND). Its 0.12 km² threshold skips some [drawn brooks](../../../src/rivers.odin). `water-table` reuses that height except where water sinks. Agreement is built in. Neither gives flood stage. On flats, small stage errors can produce large errors in flooded area. [Johnson et al., §4.2.3][hand]
- [River silt and reed marsh](../../../src/communities.odin) already use relative height or estimated water depth and slope. A low flat draining straight to sea can pass the silt test without any river having crossed it.

## Checks in metre blocks

Proposed checks for ground where each feature occurs.

1. **Compare reaches draining similar areas.** Measure valley-floor width outside the stone bed at several sections. Flag a floodplain that stays equally wide in a rock gorge and an open valley.
2. **Trace a spill.** On a short, nearly level reach, pick two low spots at the same height, one behind a ridge. Trace paths from the river over ground below a trial flood level, including approaches from downstream. Only connected ground is reachable by overflow. Duration remains unknown.
3. **Read the layers.** Follow an old bend with `--why` and successive cuts. Look for buried bed gravel along its course and finer cover beyond the bank. Check whether an older terrace lies above the spill.
4. **Check the water source.** Compare a seep-fed slope, rain-fed upland peat and a flooded hollow. Can the terrain and soil explain which stays wet after the river falls? Record unknowns where only a wetness score distinguishes them.
5. **Check scale.** Compare the 16 m map with 1 m columns. [JNCC’s table 3][bog] puts bog lawns only 1–10 cm above mean water level. A block of relief at each wet edge would exaggerate that step.

[rivers]: https://assets.publishing.service.gov.uk/media/6026a189e90e070561b313ff/Guidebook_of_Applied_Fluvial_Geomorphology_technical_report.pdf
[peat]: https://www.doc.govt.nz/globalassets/documents/science-and-technical/wetlandtypes.pdf
[fen]: https://www.npws.ie/sites/default/files/files/irish-wetlands-guide.pdf
[bog]: https://data.jncc.gov.uk/data/20534790-bb45-4f33-9a6c-2fe795fb48ce/SSSIs-Chapter08.pdf
[swamp]: https://www2.gov.bc.ca/assets/gov/farming-natural-resources-and-industry/forestry/frep/frep-docs/reports/frep_wetlands_tech_guidance_supp_mar2022-v2.pdf#page=48
[alder]: https://www.jstage.jst.go.jp/article/seitai/76/1/76_2505/_html/-char/en
[gsi]: https://www.gsi.go.jp/bousaichiri/Photo_reading_00015.html
[braids]: https://niwa.co.nz/water-atmosphere/vol11-no1-march-2003/birds-eye-assessment-gravel-movement-large-braided-rivers
[fan]: https://www.env.go.jp/park/yakushima/ywhcc/common/data/kaigi/kagaku/26/220715-8.pdf
[core]: https://www.jstage.jst.go.jp/article/jgeography1889/93/6/93_6_371/_pdf/-char/ja#page=4
[kushiro]: https://www.jstage.jst.go.jp/article/seitai/60/2/60_KJ00006538423/_pdf
[oxbow]: https://www.med.nagoya-u.ac.jp/isotope/Shisetsu/PdfTracer/Tracer58.pdf#page=7
[ishikari]: https://nagoya.repo.nii.ac.jp/record/23346/files/ishii2016.pdf
[hand]: https://nhess.copernicus.org/articles/19/2405/2019/nhess-19-2405-2019.html
