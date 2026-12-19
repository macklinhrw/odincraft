# Natural world checkpoint, 19 December

The second pass connects [mountain evolution](mountain-evolution.md), [underground streams and lava tubes](inland-caves.md) and [forest ecology](forest-ecology.md) to the water and sediment in a valley. Those notes include camera positions for rebuilding the views. Pictures and scratch surveys under `out/` stay local.

## Follow the water

In `catchment.odin`, two equal seasons fill and drain a local store. Groundwater follows the surface drainage as an approximation. A spring or a channel takes it once. The remaining water can leave the island underground. The tests account for both outlets and check the budgets of gravel and fines separately. Weathering shifts the supply towards fines. Recent sediment is an estimate over a century, separate from the much longer erosion run.

A bend can move into a low bank where floods leave sediment. One earlier course survives in the blocks, with silt over gravel where soil covers the bed. The selected day raises existing river sources and the local solver spreads the flood. Distant water stays at its ordinary level. Channel migration, peat growth and forest succession happen during generation. The flood, salinity and saturation maps estimate habitat conditions at 16 m resolution. They do not measure water in individual blocks.

## Resume here

Build with `./build.sh` and create `out/`. Check the same seed 7 bend on two dates. Look for breaks in the channel, water standing on the wrong side of a bank, and a jump where local water meets the distant surface.

```sh
mkdir -p out
for day in 130 180; do
  build/odincraft --seed=7 --near=0 --size=640x400 --weather=0 --hour=12 --day=$day --after=8 --over=3196,-923 --tilt=53 --turn=22 --span=96 --bare --shot=out/bend-$day.png --probe=3157,-963,3235,-883 >out/bend-$day.log
done
build/odincraft --why=3196,-923
```

Other seed 7 survey sites are a flooded wood at 376,504, spring fen at 2920,−632, reed marsh at 2200,328 and tidal marsh at −872,1048. For the bog on island 10 use `--island=10 --over=-89506,-36064`. These are candidate views from community assignments. Finish the matched water probes, compare maps with the parent, inspect the integrated pictures and run the three standard benches before judging the result.
