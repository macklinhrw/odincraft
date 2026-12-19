# Mountain trials · checkpoint

Stopped at the owner's request. The game source is untouched. The scratch build, maps, logs and height grids live in the original checkout under `out/ranges/`. The paired Linux results are in `results.csv`. The owner has yet to see matched views. No visual choice was made. The newer upstream mountain work is outside the baseline.

- `blocks` splits the uplift belt into three offset sections and preserves the original total on each grid.
- `pulse` shifts 12% of the early uplift into the last 90 kyr before drowning. `surge` combines this with blocks.
- `heads` reduces small catchment incision and increases it in larger channels. `both` combines heads with blocks. Livable ground suffered.
- `graded` uses a drainage area exponent of 0.3. `shoulders` combines that with blocks and a 5% pulse. These runs were interrupted. Only compare paired sites. Cone islands only get the erosion trials.

Start with seeds 2 and 3, island 0, and seed 7, island 1. Seed 7 island 0 here is a cone. The Mac study had different plate histories. The site list is specific to the Linux run. The initial island printout predates the pulse adjustment. The erosion response time diagnostic still uses the stock exponent.

## Reproduce on Linux

Use Odin dev-2026-11a, GCC, Python with NumPy and SciPy, and a fresh scratch directory. Run from the repository root. The setup script replaces the entry point in the scratch copy only.

```sh
mkdir -p out/replay
git archive 098bdb8 src assets | tar -x -C out/replay
cp tools/ranges/{setup.py,run.py,metrics.py,promin.cpp,sites} out/replay/
cd out/replay
python3 setup.py
odin build src -build-mode:obj -o:speed -vet-unused -out:control.o
gcc control.o -o control -lpthread -lm -pie
patch -p1 < ../../tools/ranges/forming.patch
cp ../../tools/ranges/ranges.odin src/
odin build src -build-mode:obj -o:speed -vet-unused -out:trial.o
gcc trial.o -o trial -lpthread -lm -pie
python3 run.py base blocks heads both pulse surge graded shoulders
g++ -O3 promin.cpp -o promin
python3 metrics.py
```

For game shots on Mac apply just the patch and copy the Odin file into a scratch copy of the baseline with the original main. Build normally. Set the environment variable `RANGES=blocks` or another mode before invoking the game with `--shot`. Unset it for the control.

Heights are metres on 16 m cells. Area is km². Upper is the percentage of land above 80% of summit height. Sky is the mean absolute difference in the south skyline in metres. Change100 is the percentage of shared land that moved vertically by over 100 m. Drop is the largest prominence among other summits at least half as high as the highest on its connected landmass. Peaks includes the highest and counts those with at least a quarter of its height in prominence. Coordinates are grid indices.
