# Mountain trials

[Open the local comparison](../../out/compare.html) · [Regional strike measurements](strike.csv) · [Earlier measurements](results.csv)

Start on **seed 7, island 1** and drag across the picture. In the control a wooded ridge runs across the view. In the split trial the sea shows through the middle. The pass connecting the most prominent secondary summit to higher land is at 83 m, down from 291 m in the control. The summit reaches 538 m instead of 440 m. The two passes are in different places.

Try **4 / 6** next. The split brings a wall of rock up on the left and puts the camera over a valley. The highest point actually *falls* from 574 to 548 m. The largest patch of livable land also shrinks, from 557 to 114 ha. On **3 / 0** the right side of the ridge rises. Switch to the offshore or aerial view to see the whole island. The game shots use a fixed flight camera on Linux Vulkan. The relief views show the generator's 16 m grid at true scale. All pictures and raw grids are local under `out/`.

## What changed

The experiment moves uplift **before** erosion, keeping the sum of rates on each grid and the total scheduled rise to floating-point precision. The starting shore, island record, rock and weather inputs stay the same. Rivers, forests, cliffs and the final shore can all move. No trial changes the playable source or its golden hashes.

On `2ee5769`, the newer generator with regional range directions, all 27 long islands were compared with their own controls. These are seven ridges and twenty inlet islands in ten Linux worlds. The four cone controls are excluded here. Columns after the count are medians across the 27 islands.

| Trial | Islands with multiple prominent peaks | Summit | Secondary prominence | Mean skyline change from south | Shared land moving over 100 m | Livable | Sheltered landings |
|---|---:|---:|---:|---:|---:|---:|---:|
| Control | 10 | 520 m | 117 m | — | — | 26% | 14 |
| Forked range | 13 | 519 m | 131 m | 54 m | 24% | 25% | 13 |
| Split range | 20 | 595 m | 229 m | 99 m | 43% | 24% | 14 |
| Split + late rise | 24 | 869 m | 335 m | 227 m | 54% | 25% | 7 |

- **Split** (`blocks`) puts the main uplift into two offset lengths and a shorter strand on the long flank. This is the first one I'd review. Thirteen islands lost some landings, but all 26 that started with at least one kept a landing. The median slope in the top fifth of the height rose from 31° to 40°. The peaks can look narrow.
- **Fork** (`fork`) gradually separates one belt into two narrower arms along strike. The largest loss of livable share was five percentage points, compared with fifteen for the split. It changes the skyline less.
- **Split + late rise** (`surge`) defers 12% of the first phase's rise to the last 90,000 years before drowning. Five of seven ridges now have no sheltered landing, up from one. Four lost their last landing. This is an extreme case.

The [Japanese grids](../../docs/interesting-world/notes/real-islands.md) put the scale in context. Hahajima's ridge window reaches 458 m, with 16% of land under 50 m and a crest fall of 0.81 m. The seven split ridges give 609 m, 17% and 0.95 m. With late rise they give 905 m, 5% and 1.08 m. The split inlet islands already rise higher than their examples, a median of 568 m against 320 m on Chichijima and 173 m in the Tsushima window. More prominent peaks alone cannot establish a closer match.

## The other seed 7 start

The [separate starting-island check](arm.csv) uses a Linux ARM64 plate history and the same x86-64 forming code as the regional trials. The start is an inlet island with 31 landings, like the earlier Mac report. Exact agreement with the Mac is unverified. These four runs are outside the counts above.

The control's highest point is 434 m. Splitting the range moves the summit 2.16 km, from the north to the south, and raises it to 518 m. One prominent peak becomes three. Landings fall to 22 and livable ground from 38% to 30%. The fork gives two peaks, 27 landings and 35% livable ground. With the large late rise the summit reaches 770 m and the island grows from 28.7 to 38.5 km².

## Earlier trials

The 228 rows on `098bdb8` include the original 175 and the 53 unfinished cases. On the same 27 long islands, the split went from 6 to 26 islands with multiple prominent peaks. It is less uniform on the newer terrain. The earlier control's median livable share was 27%.

- `pulse` changes only the timing as in `surge`. It raised the median summit from 535 to 757 m, with multiple prominent peaks on just three islands.
- `heads` weakens incision at small drainage areas and strengthens it in large channels. `both` adds the split. Each left a median of 9% livable.
- `graded` changes the area exponent from 0.5 to 0.3 at equal incision at six hectares. `shoulders` adds the split and a 5% late rise. Median livable shares reached 49% and 46%, but three ridges lost their last landing under `shoulders`.
- Only `heads` and `graded` apply to cones. On the ordinary Linux start, 7 / 0, the summit went from 622 to 583 and 748 m respectively. The Mac study used different plate histories. Island numbers and cameras are specific to these Linux worlds.

## Reproduce

Run from the repository root with fresh output directories. Use Odin dev-2026-11-nightly `9a69916`, GCC, Python 3.11, NumPy and SciPy. The relief views also use Numba and Pillow. The site check catches a different plate history before comparing runs. The two builds in each directory share the world cache next to the executables.

```sh
set -e
tools="$PWD/tools/ranges"
mkdir -p out
form_ranges() (
    revision=$1 folder=$2
    shift 2
    mkdir "out/$folder"
    git archive "$revision" src assets | tar -x -C "out/$folder"
    cd "out/$folder"
    python3 "$tools/setup.py" export
    for binary in control trial; do
        if [ "$binary" = trial ]; then python3 "$tools/setup.py" trial; fi
        odin build src -build-mode:obj -o:speed -vet-unused -out:"$binary.o"
        gcc "$binary.o" -o "$binary" -lpthread -lm -pie
    done
    for seed in $(seq 1 10); do ./control --seed="$seed" | grep '^SITE '; done >sites
    diff -u "$tools/sites" sites
    python3 "$tools/run.py" base "$@"
    g++ -O3 "$tools/promin.cpp" -o promin
    python3 "$tools/metrics.py"
    python3 "$tools/relief.py" .
)
form_ranges 098bdb8 ranges blocks heads both pulse surge graded shoulders
form_ranges 2ee5769 strike blocks fork surge
python3 tools/ranges/gallery.py
```

To resume, rerun `run.py` with the same modes inside the matching directory, then repeat the measurements and views. Use `SITES='3-0 7-1'` to limit sites and `JOBS=2` to limit concurrent runs. Use a fresh directory after changing a recipe.

For game shots, extract `2ee5769` with its assets and build script to `out/2ee5769`. Run only `python3 ../../tools/ranges/setup.py trial` there so the game keeps its entry point. Build normally on macOS or with the shared Linux offscreen runner. Copy the matching `out/strike/worlds` to the executable's `build/worlds` on Linux. Run `../../tools/ranges/shots.sh build/odincraft-linux` there, substituting the actual binary path. Rebuild the gallery from the repository root. The Linux shots used SDL 3.4.8 on an RTX 3090. The local Linux runner is at `~/.cache/odincraft/linux/runner/use-linux.sh`. With `--near=0`, distant islands can finish loading at different times.

The optional ARM64 history needs a separate `out/arm` directory with the same `control`, `trial` and `promin` binaries as `out/strike`. The cache there is `worlds/known-7-2459e1fb.bin` (SHA-256 `0029d8469cf5ded770a1c47533baf37329df2b01092965a3566b0f4a5ce8889a`). Get its site list with `./control --seed=7 | grep '^SITE ' >sites`. Run `run.py` for `base blocks fork surge` with `SITES=7-0`, then the measurements and views. For the shots put the game binary and shaders beside the other executables and run `../../tools/ranges/shots.sh ./odincraft-linux arm` before rebuilding the gallery.

On this i7-7700K the Linux tooling work also reproduced that history with `use-linux.sh native` and an empty `build/native/worlds`. Check the hash before copying that cache. Keep the two caches separate, since their filenames are identical.

## Reading the measurements

Heights are metres, area is km² and mass is volume above sea level in km³. Upper is the percentage of land above 80% of summit height. Sky measures the mean absolute difference between column maxima, looking north over the union of the two skylines. Change100 uses the area of land common to both grids. Lift ratio compares sums of the fine grid's **rates**, before the phase multipliers.

Keep the incision multiplier after the time step and stream length in `erode`. Moving it inside the runoff term gave different height grids in every erosion trial when replaying the checkpoint. The response-time diagnostic now includes that multiplier, and the island report includes the timing changes.

Peaks counts the highest summit and others on the same eight-connected landmass at least half as high with a prominence of at least a quarter of the island's height. Drop is the greatest prominence of another summit above half height, even if it misses the quarter-height threshold. Second and saddle are its elevation and the highest pass to higher ground. Coordinates are grid indices. Livable and sheltered landings use the game's own report. Livable means a patch of at least a hectare, at least 2 m above sea level and no steeper than 20°.
