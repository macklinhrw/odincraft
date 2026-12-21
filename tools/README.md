# Tools

## Linux checks

Use Odin with its SDL3 bindings, a C linker driver (Clang or GCC) and SDL3 with its development symlink. For rendering, use an SDL3 build with the offscreen driver, a Vulkan GPU and driver, Python 3.8+ and `glslangValidator` on `PATH`. Tested on x86-64 with Odin dev-2026-11a, SDL 3.4.8, glslang 12 and an RTX 3090. The Python shader build uses only the standard library.

```sh
mkdir -p out
./build.sh test
./build.sh
build/odincraft --map=out/map.png
build/odincraft --shot=out/bend.png --seed=1 --over=534,-2003 --tilt=65 --turn=22 --span=96 --day=180 --after=8 --bare --near=0 --weather=0 --hour=12
build/odincraft --bench=15 --fly --speed=120 --above=-2500,60,-600 --look=90,0
```

Set `SDL3_LIB_DIR` to the directory containing `libSDL3.so` for a non-system install. Worktrees can share tools in `${XDG_CACHE_HOME:-$HOME/.cache}/odincraft/linux/`. The build looks for `odin/odin` and `bin/glslangValidator` there after searching `PATH`, and uses `sdl/libSDL3.so` there if present and no directory was specified. With GCC alone it makes a local `build/bin/clang` link for Odin. No system changes are needed.

The Linux build draws unseen. Use `--fly` to keep a first-person camera at its requested height. SDL may report a missing `VK_EXT_headless_surface`. The renderer draws to a texture without a presentation surface and prints the device name on success. Compare times only on the same hardware and route.

`./build.sh shaders` rebuilds just the shader modules. [spirv.py](spirv.py) translates the subset of Metal used in [shaders.metal](../src/shaders.metal), including SDL's uniform and texture bindings. When adding shader syntax, check the generated GLSL in `build/spirv/` and extend the translator as needed. Keep that directory beside the executable when copying a build. The macOS build still reads Metal directly.

Floating-point differences can change the plate history. Seed 7 on x86-64 glibc starts on a cone, while the Apple Silicon start is an inlet island. Check the opening lines of each log before comparing coordinates. To try a history from another platform, put a copy of the executable, its `spirv/` and the imported `worlds/` together in a separate directory under `out/`. Keep native test caches separate. See the [landscape checks](../docs/interesting-world/notes/living-landscapes.md).

On the i7-7700K used for those checks, `./build.sh native` builds with `-microarch:native` in `build/native/`. Run `build/native/odincraft --seed=7 --why=3196,-923` to check for the 11-island start and the abandoned bed. This depends on the CPU and compiler. The default build and tests keep using the default Odin target and their own cache.

## Recording video

Install FFmpeg with 10-bit `libx265` on your path. Build the game as usual, then give it a new output filename. These examples orbit the ground and fly over the trees.

```sh
mkdir -p out
build/odincraft --video=out/orbit.mp4 --over=534,-2003 --seed=1 --span=96 --tilt=65 --turn=12 --sweep=20 --day=180 --after=4 --bare
build/odincraft --video=out/dawn.mp4 --duration=8 --above=1300,90,-190 --look=86,-12 --hour=6.6 --speed=14 --sweep=16
```

The default recording is a silent 1920×1080 MP4 with 10-bit HEVC, including on Retina displays. Constant quality lets fast movement through trees use more bits than open sky. Use `--size=1600x900` to change the dimensions. Odd sizes are padded to even dimensions. Existing commands with `--compact` select this same format.

The game waits for the view to load, then streams the frames to FFmpeg without opening a window or saving temporary images. It alternates two buffers so the GPU can draw the next frame while the previous one goes to FFmpeg. If the encoder falls behind, capture waits without dropping frames. HEVC uses x265's `veryfast` preset at CRF 23.

The duration defaults to six seconds. The camera starts still unless you set a forward speed in metres per second or a sweep in degrees. Positive angles turn right. From above, the view orbits its focus. In first person, the camera flies at a fixed altitude and turns about the eye.

Use `--after` for seconds of simulation warm-up at the selected pace before the camera moves. Use `--pace=0` to move through a frozen scene. The game advances at 30 frames per second of video, or 60 at 4×. The time it takes to encode a frame does not affect the clock. Use `--bench` separately for timings.

For older players or an FFmpeg build without 10-bit HEVC, add `--h264` to use the previous `libx264` mode. This records at the drawable size, padding odd dimensions to even ones.

For pixel comparisons, use `--lossless` with an FFmpeg build that includes `libx264rgb`. This keeps all three colour channels at full resolution and leaves odd pixel dimensions intact. The files are large. Use a player with RGB H.264 support such as mpv or VLC. For a still, `--shot` writes the resolved RGB pixels directly to PNG.

```sh
build/odincraft --video=out/trees.mp4 --lossless --duration=6 --size=2000x1125 --fly --above=1718,17,511 --look=5,-2 --sweep=14 --hour=9.5
```

## Offline tools

The three scripts below are optional for building and playing.

```sh
python3 -m venv .venv && .venv/bin/pip install -r tools/requirements.txt   # Python 3.12
```

`blocks.py` needs only Pillow; `continents_compare.py` needs NumPy, SciPy and Pillow; the remaining packages are for `plates_compare.py`. Run all three from the repository root.

## `blocks.py`: the texture atlases

```sh
.venv/bin/python tools/blocks.py            # rewrites assets/blocks.png and assets/plants.png
.venv/bin/python tools/blocks.py out/sheet.jpg   # also writes an enlarged sheet to look at (mkdir -p out)
```

It takes the Pixel Perfection tiles in `assets/pixel-perfection/` (CC BY-SA 4.0, see [`assets/LICENSE.md`](../assets/LICENSE.md)), recolours each to a material's colour and lays them out in the order of `Mat` in `src/gen.odin` and `Plant_Kind` in `src/plants.odin`. The game embeds the atlases at compile time, so rebuild after running it. Run on an unchanged checkout, it reproduces both atlases byte for byte.

## `plates_compare.py`: the plate history against the real Earth

```sh
mkdir -p out && ./build.sh && build/odincraft --plates=out/plates   # the game's plate history, as raw grids
.venv/bin/python tools/plates_compare.py out/plates ~/plate-data out/compare
```

One seed's history is chaotic, so a figure is judged over many seeds: run the two lines above for each seed into its own folders, then

```sh
.venv/bin/python tools/plates_compare.py --summary out/compare-* [--before out/before-*]
```

prints the median and range over the seeds beside the real Earth, as a Markdown table, with the median of another set of runs as "ours before".

The second argument of the first form is a folder outside the repository where the reference data is downloaded on the first run (about 270 MB; it needs a network connection): the plate model and ocean-floor age grids of Müller et al. 2019, through `plate-model-manager`, and the PALEOMAP PaleoDEMs of Scotese & Wright 2018, from EarthByte. All are CC BY 4.0. The output folder gets `measures.csv`, a sheet per frame comparing the two Earths and `measures.png`, the figures through time. Speeds are measured in a frame with no net rotation of the whole surface, ours by construction and the real Earth's by taking out the net rotation of Müller's mantle frame. It draws its labels with macOS's Arial, so, like the game, it runs only on macOS as written. See [`docs/interesting-world/notes/real-plates.md`](../docs/interesting-world/notes/real-plates.md) for what the measures mean.

## `continents_compare.py`: the 1,049 km continents against the real Earth

```sh
for s in 7 1 2 3 4; do build/odincraft --seed=$s --continent-info; done
python3 tools/continents_compare.py build/worlds /tmp/odincraft-earth-data out/continents-compare --seeds=7,1,2,3,4
```

Pass `--before=<prev_out_dir>` to print a before/after delta table and target-band pass count alongside a grey baseline curve on `curves.png`:

```sh
python3 tools/continents_compare.py build/worlds /tmp/odincraft-earth-data out/continents-after --seeds=7,1,2,3,4 --before=out/continents-before
```

The second argument (`<data_dir>`) is a cache folder strictly outside the repository. On its first run it downloads and resamples four real 1,048.576 km × 1,048.576 km Earth windows onto an exact 2048×2048 (512 m) spherical Lambert Azimuthal Equal-Area grid — **New Zealand (Southern Alps)**, **Pacific Northwest (Cascades + Columbia Basin)**, **Central Honshu (Japan Alps)**, and **Northern Patagonia (Andes + Steppe)** — from public AWS Mapzen Terrarium elevation tiles (`z=9`), NASA GIBS MODIS Combined L3 IGBP 2020 land cover (`z=8`), and Esri World Imagery true-color satellite tiles (`z=8`). If `gcc`, `clang`, or `cc` is on `PATH`, it compiles its embedded Barnes priority-flood + D8 hydrology engine once into `<data_dir>/libgeom.so` (automatically falling back to a pure Python/SciPy implementation otherwise).

The tool reads `continent-<seed>-*.bin` directly from `<worlds_dir>`, supporting v1 (`0x434f4e31`) and future bumped `CONTINENT_MAGIC` caches with extra `f32` macro arrays (such as `wave_exp` and `glacial`), and parses `Biome_Kind` dynamically from `src/climate.odin`. The output directory receives `measures.csv`, `summary.md` (with 5-seed median target bands and optional `--before` deltas), `metrics.json`, and four side-by-side comparison PNGs: `relief-grid.png`, `satellite-vs-natural.png`, `crops-128km.png`, and `curves.png`.

When the game binary uses the same worlds directory, the tool reads the cache named by the game for each rendered seed. Without that information it falls back to the newest cache for the seed. A run with `--before` reuses saved mountain crop coordinates by seed, so a shifting peak stays in the same frame. A baseline without coordinates starts a new set of windows.

Crest spacing measures the distance between successive peaks of at least 200 m prominence on east–west and north–south profiles spaced 4.096 km apart. The profiles are smoothed over roughly one cell. A break at or below sea level excludes that interval. The three quartiles describe the scale and spread of relief along those profiles. A long ridge contributes to many profiles, so this measure cannot count independent mountain ranges. It is separate from the 25 target bands.

## Alpine terrain at 64 m

Compare the same four mainland windows each time with five real mountain regions. Use the standard Linux build for the seed 7 locations in this survey. The comparison uses NumPy, SciPy and Pillow and the same C hydrology helper as the continent comparison. Without a C compiler it omits the enclosed-area column.

```sh
python3 tools/alpine_compare.py build/odincraft /tmp/odincraft-earth-data out/alpine
build/odincraft --relief-grid=out/alpine/north.f32 --over=153780,-718970 --seed=7
build/odincraft --fly --near=0 --above=153780,80,-712850 --look=12,6 --hour=8.4 --weather=0.12 --shot=out/alpine/valley.png
build/odincraft --fly --near=0 --pos=158500,3270,-720210 --look=100,-8 --hour=15.6 --weather=0.07 --shot=out/alpine/ridge.png
```

The survey writes 512 × 512 native float32 heights in metres, north row first. It samples the 64 m flight columns before integer rounding and vegetation. The other windows sample [Mapzen Terrain Tiles](https://registry.opendata.aws/terrain-tiles/) in Terrarium format at zoom 12, smoothed at 0.85 source pixels and resampled on a local equal-area grid. See the [source data attribution](https://github.com/tilezen/joerd/blob/master/docs/attribution.md). Each image covers 32.768 km square under the same light. Individual windows illustrate mountain types and do not represent whole continents.

In `metrics.csv`, steep ground exceeds 30° and flat upper ground is the fraction of the highest quarter below 10°. A crest is a profile peak of at least 400 m prominence after smoothing at one sample. The tool takes east-west and north-south profiles every 512 m, excluding peaks within 512 m of either end. It reports crossings per 100 km of profile and the median drop to the mean of the two points 512 m either side. Enclosed area measures the fraction more than 20 m below a spill path to the window boundary, including natural lake beds. It is a check on drainage in the sampled heights. It does not measure the water volume or the detailed stream simulation.

In `valleys.csv`, each row measures one cross section in the northern game valley, Yosemite or Lauterbrunnen. The sections are 120 m apart along 2.4 km of each valley. The game lines run east–west at z = −713700 through −711300. Yosemite lines cross the Merced at 9° west of south, stepping east from 1.2 km west of the window centre. In Lauterbrunnen the valley axis runs 17° west of south through a point 350 m east of the window centre. Each section starts at the lowest point within 560 m of its centre. Width is the distance between the first samples higher than the bed by the given amount. A missing crossing within 2.88 km of the section centre gives `nan`. Samples are 16 m apart by bilinear interpolation of the same 64 m grid. The last ten columns give each wall’s angle in degrees from horizontal, measured between pairs of contours. These use linearly interpolated crossing distances within the last 16 m interval. The width columns retain the first whole sample above each contour. Read west and east for the game and Lauterbrunnen, north and south for Yosemite. The 800–1,200 m and 1,200–1,600 m bands check for a new steep face above the shoulder. Report the number of crossings when comparing these bands since many ridges never reach the higher contour. Treat individual measurements as approximate to at least a grid cell. The [valley notes](../docs/interesting-world/notes/mainland-relief.md#glacial-valleys-and-rock-faces) compare the medians.
