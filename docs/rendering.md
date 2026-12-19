# Sharper ground, better light and a quieter Mac

19 December 2026 · The review below describes `098bdb8`. The first pass implements the following changes, pending a visual check and power measurements on Apple Silicon.

## First pass

- At native resolution with 4× MSAA, the block and plant samplers can now reach all five levels. The sample footprint turns with the tile. Close plant edges use a one-pixel threshold, more distant ones the average coverage of the tile.
- The four sun maps keep their schedule during motion. In a stationary view each layer gets one last update after the last change. Mesh arrivals and removals at any scale count. Newly lit mornings refresh all four. The paused game waits for input once the camera, shadows, water and uploads settle, checking periodically for islands still forming. The view from above skips the cloud pass. Night skips sun comparisons.
- The 3×3 shadow filter uses four bilinear comparisons. Along one axis the original three samples give texel weights `(1−t, 1, 1, t)` for fractional position `t`. A pair of linear samples with weights `2−t` and `1+t` gives the same result before hardware rounding. Adjacent maps blend over the last 6% of the radius before each switch. Water uses one filtered comparison per map and fades out the effect by 230 m. Banks can shade glints and spray while the sky reflection stays bright.
- Sun, sky and ground colours are computed once per frame. A low sun warms the horizon towards it. Clouds soften direct light. Local tree cover reduces diffuse light, a thin crown can catch backlight and damp stone near a persistent waterline has a broad highlight. These use five spare bits on near faces. A cut clears overhead shade, and bare mode clears crown shade. The waterline comes from the loaded columns and does not track player-made puddles.
- No extra render target, temporal history, change to the clock or new generation rule. The sign-off criteria are [below](#what-would-count-as-a-win-on-the-mac). The earlier Mac measurements are historical.

### What ran here

The development Linux bridge translated all 16 entry points for Vulkan. It drew unseen on a shared RTX 3090 with other compute work active. The Apple Silicon Odin target passed type checking. Metal shader compilation, display pacing, the interactive wait and wake path, sustained power and fan noise remain Mac checks.

With the clock running at 1×, `--bench=32 --over=1958,-183 --span=110 --speed=0 --pace=1 --near=0` recorded 298 layer updates. **2,791 of 2,928 measured frames needed none.** The old daylight schedule would submit 6,588 layers over that many frames. This measures submissions in a still view, including loading after the two-second warm-up. The sun does not move automatically yet. A moving sun invalidates the cache, as does a moving camera.

All three standard routes missed the 12.5 ms goal. The forest, cloud and overhead runs had 264/374, 197/276 and 246/277 late intervals respectively. Every moving frame updated shadows on the original schedule. The Linux seed 7 plate history here generates five islands and the forest flight ends below ground, so neither these timings nor those coordinates transfer reliably to the Mac. No timing advantage over the parent is inferred.

For the visual comparison, use the same build of SDL and the same plate history in both runs. On this host the sunrise view (`--fly --above=1300,90,-190 --look=94,-12 --hour=6.6 --weather=0.34,980 --size=1280x720 --day=95 --pace=0 --near=0`) shows the change most clearly on the far crowns and rock bands. The cut at `--over=1958,-183 --cut=ground --span=80 --turn=225 --bare --hour=10 --cursor=445,215,565,295 --size=1056x594 --day=95 --weather=0 --pace=0 --near=0` picked the same basalt block and marked the same 26 blocks. The seed 7 maps matched byte for byte. The four renderer tests pass. The Linux formation hash differs from the Mac golden values in the parent and here. The parent and change agree with each other. With a separately cached eleven-island Linux ARM64 plate history, both builds also report the same drainage assertions and the same hashes as each other. The checked-in reference is untouched.

## Review at `098bdb8`

**Keep 4× MSAA. First let the GPU use the smaller textures the game already builds. Then stop repeating unchanged shadow work. The first new lighting effect I'd spend time on is a shadow crossing a stream.** A tree, a cliff and, on foot, a passing cloud should each affect the light on both banks and on the water between them.

## What the picture tells us

In the [saved starting view](interesting-world/real/above-start.jpg) the dark forest edge is clear, while the open ground on the left has fine diagonal bands. In the [marked cut](interesting-world/real/above-marked.jpg) the selection is easy to read against a very busy rock surface. [On foot](interesting-world/real/above-bay-head-on-foot.jpg) the square tips of the grass are part of the look worth keeping. The [gorge](interesting-world/real/falls.jpg) is a good test of whether bright water belongs to a dark wall. These are older JPEGs. They tell us where to look. Only a slow pan at native resolution can establish what shimmers today.

The [renderer](../src/render.odin) already uses camera-relative positions, reversed floating-point depth, nine terrain scales and culling by facing and view. It resolves the multisampled scene in the same pass. The [shaders](../src/shaders.metal) combine the slope and the face normal, corner occlusion, sky visibility under rock, directional sunlight, a sky and ground fill, altitude-dependent haze, a half-resolution cloud layer, Fresnel reflection on water and a filmic curve. Near leaves on foot and ground plants use alpha-to-coverage. From above, crowns are deliberately solid. Keep the crisp style, the long view and the ability to count blocks through a cut.

## 1. Separate texture shimmer from silhouette edges

[MSAA](https://developer.apple.com/documentation/metal/improving-edge-rendering-quality-with-multisample-antialiasing-msaa) gives multiple coverage samples at an edge. A pixel entirely inside a gravel face can still sample the wrong handful of stones.

`atlas_layers` builds five sRGB levels from 16×16 down to 1×1. Both `block_sampler` and `plant_sampler` request linear mip filtering and 4× anisotropy but omit `max_lod`, leaving it zero. [SDL defines this as an upper bound](https://wiki.libsdl.org/SDL3/SDL_GPUSamplerCreateInfo). Its [Metal backend](https://github.com/libsdl-org/SDL/blob/release-3.4.0/src/gpu/metal/SDL_gpu_metal.m#L1271-L1277) writes it straight to `lodMaxClamp`. That clamps sampling to the full-size tile on this path. Check the bound sampler in a Mac frame capture to confirm the installed build.

**Offline check.** At 2,560 pixels across 640 m looking straight down, a pixel at the focus covers 4×4 texels on a level surface. I compared a bilinear sample of the original tile and one of mip 2 against the exact mean of those 16 texels. Over 117 opaque top tiles the median error went from **15.1% to 6.4%** of mean tile brightness. Gravel went from 28.3% to 9.9%. This measures the potential to suppress false detail. It excludes geometry, perspective, anisotropic filtering, lighting, alpha and hardware rounding. It predicts neither frame time nor a percentage improvement in the finished image.

<details>
<summary>Repeat the tile test from the repository root with Pillow and NumPy</summary>

Each tile repeats. Move a square footprint through all 256 integer origins. Sample at its centre, in linear light. Report the root mean square error per tile divided by its mean luminance, then take the median. The first row is air.

```python
import numpy as np
from PIL import Image

tiles = np.asarray(Image.open("assets/blocks.png").convert("RGBA"), float)
tops = tiles.reshape(-1, 16, 32, 4)[1:, :, :16] / 255
rgb = tops[(tops[..., 3] == 1).all(axis=(1, 2))][..., :3]
linear = np.where(rgb <= 0.04045, rgb / 12.92, ((rgb + 0.055) / 1.055)**2.4)
light = linear @ np.array([0.2126, 0.7152, 0.0722])

def box(offsets):
    return sum(np.roll(light, (-y, -x), (1, 2))
               for y in offsets for x in offsets) / len(offsets)**2

reference = box(range(4))
mip = reference[:, ::4, ::4]
y, x = np.indices((16, 16))
filtered = sum(mip[:, (y//4 + j) % 4, (x//4 + i) % 4]
               * (1 - abs(y%4 / 4 - j)) * (1 - abs(x%4 / 4 - i))
               for j in range(2) for i in range(2))
for sample in (box(range(1, 3)), filtered):
    rms = np.sqrt(((sample - reference)**2).mean(axis=(1, 2)))
    print(len(rms), np.median(100 * rms / light.mean(axis=(1, 2))))
```
</details>

**First Mac trial.** Change only `block_sampler` to `max_lod = 4`. Keep nearest magnification. Repeat with the plant sampler enabled separately. Look for disappearing flowers and thickened grass because `fs_plant` already boosts alpha by estimated mip level. Flowers cover just 44 of 256 texels in their lower tile. Check leaves on both sides of 72 m. Then test a grazing view of a slope. Top UVs rotate by quarter turns but their explicit gradients stay fixed. Plant V flips without flipping its gradients. If oblique detail still crawls, transform the gradients by the same rotation or flip before sampling. Keep derivatives ahead of `fract`.

## 2. Recover GPU time where the player lingers

- **Standing over the hold.** Four 2,048² sun maps cover radii of 64, 256, 1,024 and 4,096 m. Their update intervals are 1, 2, 2 and 4 frames. With daylight and everything stationary that still averages 2.25 layer updates per frame, or 270 layer updates per second at 120 fps. [Epic's shadow caching](https://dev.epicgames.com/documentation/unreal-engine/virtual-shadow-maps-in-unreal-engine?application_version=5.9) suggests a smaller experiment here. Reuse a whole layer after it has been drawn for the current stationary view. Keep the existing schedule while moving. Track validity per layer, including sun, view direction and projection because caster culling uses them, focus, cut, bare mode, caps, mesh arrivals, replacements and removals at **all** levels. [The volume counter](../src/world.odin) only covers the nearest level. Test a turn, an edit, a change of cut and night returning to dawn for stale shadows. Water, the pointer and drifting clouds do not cast geometry into these maps.
- **Paused and untouched.** [Apple recommends avoiding redundant draws](https://developer.apple.com/library/archive/documentation/Performance/Conceptual/power_efficiency_guidelines_osx/UsingEfficientGraphics.html). The [loop](../src/main.odin) still submits frames while paused. Once streaming, uploads, water meshes, shadows and camera easing settle, wait for events or worker completion. Wake on pointer movement, selection, camera, edits, exposure of the window, resize or resume. Reset elapsed time on wake. Keep shots and timed benches running. This helps long planning sessions. A stationary camera over a running river still needs frames.
- **Small cleanups to measure.** From above, the cloud shader immediately returns transparent sky but the half-size RGBA16F pass still runs. Skip it only after bypassing the sky's read of that texture too. The water's reflected weather is separate. At night, bypass shadow lookups when direct sun is zero. The depth maps already stop updating. Count shadow faces separately because `render` subtracts them before the bench reports faces.

## 3. The lighting experiments

**A continuous shadow across water.** Today the bed receives the terrain shadow. The surface, foam and falling sheet use cloud shade and have no sun map bound. First bind the existing comparison sampler to the three water pipelines and test one filtered comparison near shore on the direct sun terms. Start with glints and the sunlit part of white water. Keep reflected sky, ambient light and the already shaded bed independent. Use flat positions before curvature. Fade to the existing result outside the trial range. Compare a shaded gorge, a cut through its bank and a sea filling the screen. Reject a dark halo or a seam where simulated and distant water meet.

**Depth in woods and caves.** [The mesh](../src/mesh.odin) already counts thirteen sky rays under a roof. Outdoors, two equally tilted walls with the same corner shade get the same ambient light even if one faces a dark grove. The sky turns orange at dawn but the daytime ground fill is fixed. First derive the fill from the same sky, using a few colours computed once per frame. Test for a warm rim and cool open shade at dawn, softer contrast under cloud and a dark interior behind a bright cave mouth. Then try a short local sky visibility estimate from the loaded block neighbourhood, on the worker, if sheltered places still look flat. Keep the [open cut](adr/0007-the-view-from-above-cuts-the-world-at-a-level.md) readable. Check chunk seams, remeshing after digging and the transition to distant columns. Avoid stacking full-screen occlusion over the existing corner shade.

**Low sun and materials.** Compare a narrow blend at the first cascade boundary (57.6 m) against today's hard switch, sampling both layers only in the overlap. Test sparse, broad highlights on damp rock and gentle backlighting on exposed leaves. Keep dry stone matte and silhouettes square. [Filament's specular filtering](https://google.github.io/filament/main/materials.html) is useful when highlights get smaller than a pixel. If bright edges or shallow water still look dirty, isolate compositing. `finish` currently tone maps and gamma encodes **before** blending water and resolving MSAA. Compare blending in linear light with one display transform in the existing present pass. Price the higher precision target on [Apple's tile GPU](https://developer.apple.com/documentation/metal/tailor-your-apps-for-apple-gpus-and-tile-based-deferred-rendering) and route screenshot readback through the same transform. Hidden shots currently read the resolved scene directly.

## What to borrow from newer engines

| Technique | Useful lesson for Odincraft |
|---|---|
| [Unreal 5.9 culling](https://www.unrealengine.com/news/unreal-engine-5-9-is-now-available) and [Nanite foliage](https://dev.epicgames.com/documentation/en-us/unreal-engine/nanite-foliage) | Separate simple and expensive geometry. Preserve the apparent density of a crown as many small shapes become one. Measure the current whole-crown transition and the cost of interior leaf faces before adding geometry. |
| [Sky Atmosphere](https://dev.epicgames.com/documentation/unreal-engine/sky-atmosphere-component-in-unreal-engine) | Share sky luminance between the horizon, haze and water. Test a small lookup table indexed by direction and updated with sun and weather if the analytic sky proves expensive or the colours disagree. Keep distant islands visible. |
| [Lumen](https://dev.epicgames.com/documentation/unreal-engine/lumen-performance-guide-for-unreal-engine?lang=en-US) and [irradiance probes](https://jcgt.org/published/0008/02/01/) | Epic budgets 4 ms at 1080p for its 60 fps console lighting, reflections and fog target. That is a different machine and workload. For a future torch-lit hold, try sparse, visibility-aware light samples near occupied rooms. The hard test is a bright room beside a dark one separated by one block, then opening a door. |
| [MegaLights](https://dev.epicgames.com/documentation/unreal-engine/megalights-in-unreal-engine?lang=en-US) | It budgets rays across many local lights. Today's main light is the sun. Start future lanterns with a short list of lights affecting each visible chunk. Consider a more complex solution when actual rooms exhaust that budget. |
| [Temporal Super Resolution](https://dev.epicgames.com/documentation/unreal-engine/temporal-super-resolution-in-unreal-engine) and [MetalFX](https://developer.apple.com/documentation/MetalFX) | Consider upscaling if native full screen proves pixel-bound. Temporal reconstruction needs motion information, retained depth and history handling for cuts, edits, wind and water. Currently depth is discarded. Keep selections and UI at display resolution. [Apple's neural denoising](https://developer.apple.com/videos/play/wwdc2026/359/) addresses noise from sampled lighting. It has little to solve in this raster renderer. |

## What would count as a win on the Mac

The [M3 Max reference](ideas.md) is 120 fps at 2,560 × 1,440, an 8.33 ms display interval. The [earlier Metal traces](foundations.md) measured about 5 ms GPU time on two flights. A [later bench report](interesting-world/notes/world-generation-review.md#repeatable-checks) recorded 18 intervals over 12.5 ms in 4,062 frames despite game work staying under 12.5 ms. Those runs cannot establish today's power, noise or spare GPU time. The [paced bench](../src/render.odin) waits on fences and simulates 120 Hz. It can skip the present pass when hidden. The CPU work line excludes display waits.

1. Alternate baseline and one change on the same quiet Mac. Keep power mode, display, brightness and actual drawable pixels fixed. Check the default and full screen separately. Run the [three standard benches](../AGENTS.md) at least three times each. Report median, p99, worst and counts over 12.5 ms for both work and interval. Keep the zero-late-frame goal. Use [Metal System Trace](https://developer.apple.com/documentation/xcode/analyzing-the-performance-of-your-metal-app/) to separate scene, shadow and cloud work. On macOS 27 [metalperftrace](https://developer.apple.com/videos/play/wwdc2026/388/) can also summarize a play session.
2. Measure a stationary running hold, a paused hold, a slow pan and a forest flight separately. In a normal play session after warm-up, spend ten minutes over the same active hold per build, then pause. Compare GPU busy time per second, CPU use, average system power if available, thermal state and audible fan onset. Repeat in reverse order from a similar starting temperature. Active play should stay as smooth with no sustained power or fan increase. Idle work should drop. A faster frame alone cannot establish either result.
3. Keep 120 Hz as the comparison. A selectable 60 fps cap is a separate comfort experiment if the Mac still runs hot. Check input feel and 4× play. At 60 fps [water](../src/water.odin) needs both allowed steps every frame at 4×, leaving no margin for a miss. `--pace` controls world time, never the display rate.

For matched stills, use `--pace=0`, the same seed, day, weather and camera, then repeat at normal speed in motion. These [existing locations](interesting-world/notes/world-generation-review.md#repeatable-checks) need rechecking as the world changes. Confirm the PNG width in pixels since the window size is given in points. The first two shots test the same patch at different sampling scales. The final two separate the cost of a still view from the cost of a stopped clock.

```sh
mkdir -p out
build/odincraft --shot=out/hold.png --pace=0 --seed=7 --day=95 --hour=9 --weather=0 --over=-2500,-600 --turn=0 --tilt=90 --span=160
build/odincraft --shot=out/wide.png --pace=0 --seed=7 --day=95 --hour=9 --weather=0 --over=-2500,-600 --turn=0 --tilt=90 --span=640
build/odincraft --shot=out/gorge.png --pace=0 --seed=7 --day=80 --hour=9 --weather=0 --fly --pos=-1257,41,-2109 --look=189,15
build/odincraft --shot=out/cave.png --pace=0 --seed=3 --day=95 --hour=8 --weather=0 --fly --pos=3373,2,1371.5 --look=-81,5
build/odincraft --bench=30 --over=-2500,-600 --span=160 --speed=0 --pace=1
build/odincraft --bench=30 --over=-2500,-600 --span=160 --speed=0 --pace=0
```
