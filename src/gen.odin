package main

import "core:math"
import "core:math/linalg"
import "core:sync"
import "core:time"

// The world generator. Everything the engine knows about the world comes through
// gen_columns and gen_volume, which read the land formed in land.odin and the rivers
// traced in rivers.odin. Those two take a chunk in the world; everything below them works
// relative to the region's middle (region.origin), so the island is the same wherever it lies.
//
// One block is one metre, y is up and sea level is y = 0. The generator is asked for the
// ground at a cell size: 1 m beside the player, up to 64 m at the horizon. Detail finer
// than the cell fades out, so a coarse answer is the average of the fine one and distant
// terrain shows the same hills as near terrain.

// A block is an index into one table of materials, 16 bits wide wherever it is kept, meshed and
// drawn, so the table can grow to many kinds of rock in their forms and the bark and leaf of many
// species. The atlas of tiles is written from it (tools/blocks.py). Each kind of rock has four forms
// (geology.md, D5): the solid rock; its scree, fallen from a face; the rock broken in place under the
// soil; and its gravel, rounded by a river. Each form's rows follow the solid ones in their order.
Mat :: enum u16 {
	Air, Grass, Dirt, Stone, Sand, Snow, Wood, Leaves, Gravel,
	Shii_Bark, Shii_Leaves, Grey_Bark, Camellia_Leaves, Hisakaki_Leaves, Pine_Bark, Pine_Needles, Scrub_Leaves,   // each species' bark and leaf (SPECIES); the tabu's are Wood and Leaves
	Wood_End, Shii_End, Grey_End, Pine_End,               // a trunk cut across: its rings. Only faces are these, never blocks (grain, mesh.odin)
	Wood_Across, Shii_Across, Grey_Across, Pine_Across,   // and the bark of a lying trunk, turned to run along it
	Litter, Susuki, Dune,             // what covers the ground between the trees (COMMUNITIES)
	Black_Sand,                       // a beach ground from dark lava
	Shingle, Black_Shingle,           // the stones the waves round and throw up where they leave no sand
	Loam, Silt, Red_Clay, Ash,        // the soils under it (SOILS)
	Mudstone, Siltstone, Sandstone, Grit, Limestone, Basalt, Scoria, Rhyolite, Tuff, Reef,
	Red_Sandstone, Chalk, Coal, Breccia, Dolerite, Granite, Slate, Schist, Gneiss, Quartzite, Hornfels, Marble,
	Mudstone_Scree, Siltstone_Scree, Sandstone_Scree, Grit_Scree, Limestone_Scree, Basalt_Scree, Scoria_Scree, Rhyolite_Scree, Tuff_Scree, Reef_Scree,
	Red_Sandstone_Scree, Chalk_Scree, Coal_Scree, Breccia_Scree, Dolerite_Scree, Granite_Scree, Slate_Scree, Schist_Scree, Gneiss_Scree, Quartzite_Scree, Hornfels_Scree, Marble_Scree,
	Mudstone_Broken, Siltstone_Broken, Sandstone_Broken, Grit_Broken, Limestone_Broken, Basalt_Broken, Scoria_Broken, Rhyolite_Broken, Tuff_Broken, Reef_Broken,
	Red_Sandstone_Broken, Chalk_Broken, Coal_Broken, Breccia_Broken, Dolerite_Broken, Granite_Broken, Slate_Broken, Schist_Broken, Gneiss_Broken, Quartzite_Broken, Hornfels_Broken, Marble_Broken,
	Mudstone_Gravel, Siltstone_Gravel, Sandstone_Gravel, Grit_Gravel, Limestone_Gravel, Basalt_Gravel, Scoria_Gravel, Rhyolite_Gravel, Tuff_Gravel, Reef_Gravel,
	Red_Sandstone_Gravel, Chalk_Gravel, Coal_Gravel, Breccia_Gravel, Dolerite_Gravel, Granite_Gravel, Slate_Gravel, Schist_Gravel, Gneiss_Gravel, Quartzite_Gravel, Hornfels_Gravel, Marble_Gravel,
	Birch_Leaves, Alder_Leaves, Peat,
}

Material :: struct {
	colour:   [3]f32,   // albedo, linear
	strength: f32,      // of a rock, 0..1 (rock.odin); zero for anything else
	crack:    f32,      // metres between the cracks that break a face of it, along the strike
	loose:    Mat,      // what it is once fallen from a face
}

MATERIALS := [Mat]Material{
	.Air       = {{1.0, 0.0, 1.0}, 0, 0, .Air},
	.Grass     = {{0.070, 0.135, 0.032}, 0, 0, .Air},
	.Dirt      = {{0.130, 0.085, 0.048}, 0, 0, .Air},
	.Stone     = {{0.165, 0.155, 0.140}, 0, 0, .Air},
	.Sand      = {{0.330, 0.285, 0.180}, 0, 0, .Air},
	.Snow      = {{0.780, 0.800, 0.840}, 0, 0, .Air},
	.Wood      = {{0.105, 0.068, 0.036}, 0, 0, .Air},
	.Leaves    = {{0.021, 0.074, 0.017}, 0, 0, .Air},   // tabu: dark and glossy
	.Gravel    = {{0.105, 0.097, 0.085}, 0, 0, .Air},
	.Shii_Bark       = {{0.087, 0.070, 0.055}, 0, 0, .Air},   // dark grey-brown, furrowed
	.Shii_Leaves     = {{0.074, 0.139, 0.021}, 0, 0, .Air},  // olive with a yellow cast
	.Grey_Bark       = {{0.184, 0.177, 0.151}, 0, 0, .Air},   // smooth and pale, on camellia and hisakaki
	.Camellia_Leaves = {{0.010, 0.048, 0.013}, 0, 0, .Air},   // the darkest, with red flowers
	.Hisakaki_Leaves = {{0.045, 0.087, 0.023}, 0, 0, .Air},   // small, dull
	.Pine_Bark       = {{0.106, 0.087, 0.074}, 0, 0, .Air},   // black pine: dark plates
	.Pine_Needles    = {{0.015, 0.058, 0.028}, 0, 0, .Air},
	.Scrub_Leaves    = {{0.058, 0.128, 0.030}, 0, 0, .Air},  // tobira and its like: glossy mid green
	.Wood_End        = {{0.300, 0.190, 0.105}, 0, 0, .Air},   // the wood inside: tabu's is reddish
	.Shii_End        = {{0.330, 0.240, 0.140}, 0, 0, .Air},
	.Grey_End        = {{0.400, 0.320, 0.210}, 0, 0, .Air},   // camellia's pale and fine
	.Pine_End        = {{0.380, 0.260, 0.120}, 0, 0, .Air},   // pine's yellow with resin
	.Wood_Across     = {{0.105, 0.068, 0.036}, 0, 0, .Air},
	.Shii_Across     = {{0.087, 0.070, 0.055}, 0, 0, .Air},
	.Grey_Across     = {{0.184, 0.177, 0.151}, 0, 0, .Air},
	.Pine_Across     = {{0.106, 0.087, 0.074}, 0, 0, .Air},
	.Litter    = {{0.096, 0.058, 0.025}, 0, 0, .Air},      // fallen evergreen leaves
	.Susuki    = {{0.096, 0.157, 0.038}, 0, 0, .Air},    // susuki grass and dwarf bamboo
	.Dune      = {{0.128, 0.139, 0.062}, 0, 0, .Air},   // dune grass, straw
	.Black_Sand = {{0.060, 0.057, 0.054}, 0, 0, .Air},   // basalt and cinder sand, dark grey
	.Shingle       = {{0.128, 0.120, 0.108}, 0, 0, .Air},   // sea-worn pebbles, paler than the rock they came from
	.Black_Shingle = {{0.075, 0.072, 0.070}, 0, 0, .Air},
	.Loam      = {{0.058, 0.040, 0.026}, 0, 0, .Air},   // dark topsoil
	.Silt      = {{0.050, 0.046, 0.038}, 0, 0, .Air},   // grey river silt
	.Red_Clay  = {{0.184, 0.062, 0.030}, 0, 0, .Air},     // the red clay long rain leaves on old ground
	.Ash       = {{0.019, 0.013, 0.010}, 0, 0, .Air},      // black soil weathered from ash and cinders
	.Mudstone  = {{0.062, 0.064, 0.074}, 0.25, 0.1, .Mudstone_Scree},   // dark blue-grey, crumbles into flakes; never holds a face
	.Siltstone = {{0.098, 0.082, 0.062}, 0.4, 0.3, .Siltstone_Scree},   // grey-brown flags, thin ledges
	.Sandstone = {{0.136, 0.108, 0.074}, 0.6, 1.5, .Sandstone_Scree},   // warm buff rectangular blocks
	.Grit      = {{0.150, 0.134, 0.128}, 0.8, 4, .Grit_Scree},          // pinkish grey pebbly rock that caps the hills, in huge blocks
	.Limestone = {{0.178, 0.180, 0.178}, 0.65, 1, .Limestone_Scree},    // pale grey
	.Basalt    = {{0.050, 0.047, 0.045}, 0.75, 1, .Basalt_Scree},       // black-grey lava flows, jointed into columns
	.Scoria    = {{0.085, 0.043, 0.033}, 0.25, 0.1, .Scoria_Scree},     // red-brown cinders and ash between the flows; crumbles
	.Rhyolite  = {{0.200, 0.186, 0.172}, 0.7, 2, .Rhyolite_Scree},      // pale grey-pink stiff lava, in sheeted crags
	.Tuff      = {{0.215, 0.200, 0.160}, 0.3, 0.1, .Tuff_Scree},        // cream pumice and ash
	.Reef      = {{0.235, 0.225, 0.190}, 0.8, 2, .Reef_Scree},          // coral, shells and their sand, raised from the sea: pale cream, rough and full of holes
	.Red_Sandstone = {{0.150, 0.068, 0.045}, 0.55, 2, .Red_Sandstone_Scree},   // laid in a dry past: red faces of rectangular blocks, red gravel and sand
	.Chalk     = {{0.330, 0.325, 0.300}, 0.35, 0.5, .Chalk_Scree},     // white and crumbly: rounded downs, cliffs that fall as they are cut
	.Coal      = {{0.018, 0.017, 0.016}, 0.15, 0.1, .Coal_Scree},     // a black seam a metre or two thick in a cut
	.Breccia   = {{0.062, 0.068, 0.055}, 0.35, 0.5, .Breccia_Scree},       // lava shattered as it met the sea, set in its own ash: green-grey and lumpy, between the pillow lavas of an old arc
	.Dolerite  = {{0.042, 0.047, 0.045}, 0.9, 1, .Dolerite_Scree},      // the dark rock of dikes and plugs, in blocks and rough columns
	.Granite   = {{0.190, 0.160, 0.150}, 0.65, 5, .Granite_Scree},        // pink-grey and coarse, its cracks wide apart: stacked blocks, domes, boulders
	.Slate     = {{0.058, 0.064, 0.078}, 0.6, 0.3, .Slate_Scree},   // mudstone squeezed in a fold belt: blue-grey, split into sheets standing on edge
	.Schist    = {{0.112, 0.106, 0.094}, 0.5, 0.3, .Schist_Scree},          // glittering wavy bands, slabby
	.Gneiss    = {{0.150, 0.128, 0.118}, 0.7, 3, .Gneiss_Scree},          // banded grey and pink, in knobs
	.Quartzite = {{0.250, 0.245, 0.230}, 0.95, 1, .Quartzite_Scree},  // sandstone baked or squeezed hard: white, sharp-edged
	.Hornfels  = {{0.055, 0.051, 0.049}, 0.85, 1, .Hornfels_Scree},    // mudstone baked beside a pluton: dark, hard and splintery
	.Marble    = {{0.290, 0.286, 0.272}, 0.6, 1.5, .Marble_Scree},        // limestone baked beside a pluton: white and crystalline
	.Mudstone_Scree  = {{0.066, 0.068, 0.079}, 0, 0, .Air},   // fresh broken rock is a little paler than the weathered face
	.Siltstone_Scree = {{0.105, 0.088, 0.066}, 0, 0, .Air},
	.Sandstone_Scree = {{0.146, 0.116, 0.079}, 0, 0, .Air},
	.Grit_Scree      = {{0.160, 0.143, 0.137}, 0, 0, .Air},
	.Limestone_Scree = {{0.190, 0.193, 0.190}, 0, 0, .Air},
	.Basalt_Scree    = {{0.058, 0.054, 0.051}, 0, 0, .Air},
	.Scoria_Scree    = {{0.093, 0.047, 0.036}, 0, 0, .Air},
	.Rhyolite_Scree  = {{0.214, 0.200, 0.185}, 0, 0, .Air},
	.Tuff_Scree      = {{0.228, 0.212, 0.170}, 0, 0, .Air},
	.Reef_Scree      = {{0.250, 0.240, 0.205}, 0, 0, .Air},
	.Red_Sandstone_Scree   = {{0.161, 0.073, 0.048}, 0, 0, .Air},
	.Chalk_Scree           = {{0.353, 0.348, 0.321}, 0, 0, .Air},
	.Coal_Scree            = {{0.019, 0.018, 0.017}, 0, 0, .Air},
	.Breccia_Scree         = {{0.066, 0.073, 0.059}, 0, 0, .Air},
	.Dolerite_Scree        = {{0.045, 0.050, 0.048}, 0, 0, .Air},
	.Granite_Scree         = {{0.203, 0.171, 0.161}, 0, 0, .Air},
	.Slate_Scree           = {{0.062, 0.068, 0.083}, 0, 0, .Air},
	.Schist_Scree          = {{0.120, 0.113, 0.101}, 0, 0, .Air},
	.Gneiss_Scree          = {{0.161, 0.137, 0.126}, 0, 0, .Air},
	.Quartzite_Scree       = {{0.268, 0.262, 0.246}, 0, 0, .Air},
	.Hornfels_Scree        = {{0.059, 0.055, 0.052}, 0, 0, .Air},
	.Marble_Scree          = {{0.310, 0.306, 0.291}, 0, 0, .Air},
	// broken in place, weathered a little browner than the face
	.Mudstone_Broken       = {{0.073, 0.071, 0.078}, 0, 0, .Air},
	.Siltstone_Broken      = {{0.111, 0.090, 0.065}, 0, 0, .Air},
	.Sandstone_Broken      = {{0.151, 0.117, 0.078}, 0, 0, .Air},
	.Grit_Broken           = {{0.166, 0.145, 0.134}, 0, 0, .Air},
	.Limestone_Broken      = {{0.195, 0.193, 0.187}, 0, 0, .Air},
	.Basalt_Broken         = {{0.061, 0.053, 0.047}, 0, 0, .Air},
	.Scoria_Broken         = {{0.097, 0.049, 0.035}, 0, 0, .Air},
	.Rhyolite_Broken       = {{0.218, 0.199, 0.181}, 0, 0, .Air},
	.Tuff_Broken           = {{0.234, 0.214, 0.168}, 0, 0, .Air},
	.Reef_Broken           = {{0.255, 0.240, 0.200}, 0, 0, .Air},
	.Red_Sandstone_Broken  = {{0.166, 0.075, 0.047}, 0, 0, .Air},
	.Chalk_Broken          = {{0.355, 0.345, 0.315}, 0, 0, .Air},
	.Coal_Broken           = {{0.027, 0.022, 0.017}, 0, 0, .Air},
	.Breccia_Broken        = {{0.073, 0.075, 0.058}, 0, 0, .Air},
	.Dolerite_Broken       = {{0.052, 0.053, 0.047}, 0, 0, .Air},
	.Granite_Broken        = {{0.208, 0.172, 0.158}, 0, 0, .Air},
	.Slate_Broken          = {{0.069, 0.071, 0.082}, 0, 0, .Air},
	.Schist_Broken         = {{0.126, 0.115, 0.099}, 0, 0, .Air},
	.Gneiss_Broken         = {{0.166, 0.138, 0.124}, 0, 0, .Air},
	.Quartzite_Broken      = {{0.271, 0.261, 0.242}, 0, 0, .Air},
	.Hornfels_Broken       = {{0.066, 0.058, 0.051}, 0, 0, .Air},
	.Marble_Broken         = {{0.312, 0.304, 0.286}, 0, 0, .Air},
	// river gravel, washed paler
	.Mudstone_Gravel       = {{0.075, 0.078, 0.089}, 0, 0, .Air},
	.Siltstone_Gravel      = {{0.117, 0.098, 0.075}, 0, 0, .Air},
	.Sandstone_Gravel      = {{0.160, 0.128, 0.089}, 0, 0, .Air},
	.Grit_Gravel           = {{0.176, 0.158, 0.151}, 0, 0, .Air},
	.Limestone_Gravel      = {{0.209, 0.211, 0.209}, 0, 0, .Air},
	.Basalt_Gravel         = {{0.061, 0.058, 0.056}, 0, 0, .Air},
	.Scoria_Gravel         = {{0.102, 0.053, 0.042}, 0, 0, .Air},
	.Rhyolite_Gravel       = {{0.234, 0.218, 0.202}, 0, 0, .Air},
	.Tuff_Gravel           = {{0.251, 0.234, 0.188}, 0, 0, .Air},
	.Reef_Gravel           = {{0.274, 0.263, 0.222}, 0, 0, .Air},
	.Red_Sandstone_Gravel  = {{0.176, 0.082, 0.056}, 0, 0, .Air},
	.Chalk_Gravel          = {{0.384, 0.378, 0.349}, 0, 0, .Air},
	.Coal_Gravel           = {{0.025, 0.024, 0.022}, 0, 0, .Air},
	.Breccia_Gravel        = {{0.075, 0.082, 0.067}, 0, 0, .Air},
	.Dolerite_Gravel       = {{0.052, 0.058, 0.056}, 0, 0, .Air},
	.Granite_Gravel        = {{0.222, 0.188, 0.176}, 0, 0, .Air},
	.Slate_Gravel          = {{0.071, 0.078, 0.094}, 0, 0, .Air},
	.Schist_Gravel         = {{0.133, 0.126, 0.112}, 0, 0, .Air},
	.Gneiss_Gravel         = {{0.176, 0.151, 0.140}, 0, 0, .Air},
	.Quartzite_Gravel      = {{0.291, 0.286, 0.269}, 0, 0, .Air},
	.Hornfels_Gravel       = {{0.067, 0.063, 0.060}, 0, 0, .Air},
	.Birch_Leaves = {{0.090, 0.166, 0.031}, 0, 0, .Air},
	.Alder_Leaves = {{0.038, 0.109, 0.035}, 0, 0, .Air},
	.Peat         = {{0.042, 0.022, 0.012}, 0, 0, .Air},
	.Marble_Gravel         = {{0.337, 0.333, 0.317}, 0, 0, .Air},
}

// A rock's broken and gravel forms (its scree is its `loose` in MATERIALS), and the rock it becomes
// where a pluton baked it (AUREOLE, rock.odin): mudstone to hornfels, sandstone to quartzite,
// limestone to marble. A rock not baked into another keeps its own.
Rock_Forms :: struct { broken, gravel, baked: Mat }
FORMS := #partial [Mat]Rock_Forms{
	.Mudstone = {.Mudstone_Broken, .Mudstone_Gravel, .Hornfels}, .Siltstone = {.Siltstone_Broken, .Siltstone_Gravel, .Hornfels},
	.Sandstone = {.Sandstone_Broken, .Sandstone_Gravel, .Quartzite}, .Grit = {.Grit_Broken, .Grit_Gravel, .Quartzite},
	.Limestone = {.Limestone_Broken, .Limestone_Gravel, .Marble}, .Basalt = {.Basalt_Broken, .Basalt_Gravel, .Air}, .Scoria = {.Scoria_Broken, .Scoria_Gravel, .Air},
	.Rhyolite = {.Rhyolite_Broken, .Rhyolite_Gravel, .Air}, .Tuff = {.Tuff_Broken, .Tuff_Gravel, .Air}, .Reef = {.Reef_Broken, .Reef_Gravel, .Air},
	.Red_Sandstone = {.Red_Sandstone_Broken, .Red_Sandstone_Gravel, .Quartzite}, .Chalk = {.Chalk_Broken, .Chalk_Gravel, .Marble},
	.Coal = {.Coal_Broken, .Coal_Gravel, .Hornfels}, .Breccia = {.Breccia_Broken, .Breccia_Gravel, .Air}, .Dolerite = {.Dolerite_Broken, .Dolerite_Gravel, .Air},
	.Granite = {.Granite_Broken, .Granite_Gravel, .Air}, .Slate = {.Slate_Broken, .Slate_Gravel, .Hornfels}, .Schist = {.Schist_Broken, .Schist_Gravel, .Air},
	.Gneiss = {.Gneiss_Broken, .Gneiss_Gravel, .Air}, .Quartzite = {.Quartzite_Broken, .Quartzite_Gravel, .Air}, .Hornfels = {.Hornfels_Broken, .Hornfels_Gravel, .Air},
	.Marble = {.Marble_Broken, .Marble_Gravel, .Air},
}

// What the rules ask of a material besides its row, a set of traits for each: a bit_set of
// materials holds no more than 128 of them. A rule asks `is(m, LEAVES)`, true if the material
// has any trait of the set.
Trait :: enum u8 {
	Leaf,     // seen through, near by: the gaps in its tile are clear
	Bark,     // a stem or limb. Bark and leaf are a plant's, which the sky, the water and a column's ground see past
	Cover,    // covers the ground over a soil (block_below)
	Passes,   // a rock water passes through, so a spring rises where it lies on one that holds it (rivers.odin)
	Sinks,    // a rock the rain sinks into rather than running off it, so few streams cut it (SOAKS, rock.odin)
	Pebbles,  // a river's gravel, which lies two blocks deep on its bed (block_below)
	Grass, Litter, Susuki, Dune, Silt, Sand, Rubble,   // the grounds a ground plant grows on (GROUND_PLANTS.on)
}
@(rodata) TRAITS := #partial [Mat]bit_set[Trait]{
	.Grass = {.Cover, .Grass}, .Litter = {.Cover, .Litter}, .Susuki = {.Cover, .Susuki}, .Dune = {.Cover, .Dune}, .Dirt = {.Cover},   // the dirt is the earth of a trail
	.Sand = {.Sand}, .Silt = {.Silt},
	.Wood = {.Bark}, .Shii_Bark = {.Bark}, .Grey_Bark = {.Bark}, .Pine_Bark = {.Bark},
	.Leaves = {.Leaf}, .Shii_Leaves = {.Leaf}, .Camellia_Leaves = {.Leaf}, .Hisakaki_Leaves = {.Leaf}, .Pine_Needles = {.Leaf}, .Scrub_Leaves = {.Leaf}, .Birch_Leaves = {.Leaf}, .Alder_Leaves = {.Leaf},
	.Sandstone = {.Passes}, .Grit = {.Passes}, .Limestone = {.Passes}, .Basalt = {.Passes}, .Scoria = {.Passes}, .Tuff = {.Passes}, .Reef = {.Passes, .Sinks},
	.Red_Sandstone = {.Passes}, .Chalk = {.Passes}, .Granite = {.Passes}, .Gneiss = {.Passes}, .Quartzite = {.Passes}, .Marble = {.Passes},   // through their pores, or the cracks of the hard ones
	.Mudstone_Scree = {.Rubble}, .Siltstone_Scree = {.Rubble}, .Sandstone_Scree = {.Rubble}, .Grit_Scree = {.Rubble}, .Limestone_Scree = {.Rubble},
	.Basalt_Scree = {.Rubble}, .Scoria_Scree = {.Rubble}, .Rhyolite_Scree = {.Rubble}, .Tuff_Scree = {.Rubble}, .Reef_Scree = {.Rubble},
	.Red_Sandstone_Scree = {.Rubble}, .Chalk_Scree = {.Rubble}, .Coal_Scree = {.Rubble}, .Breccia_Scree = {.Rubble}, .Dolerite_Scree = {.Rubble}, .Granite_Scree = {.Rubble},
	.Slate_Scree = {.Rubble}, .Schist_Scree = {.Rubble}, .Gneiss_Scree = {.Rubble}, .Quartzite_Scree = {.Rubble}, .Hornfels_Scree = {.Rubble}, .Marble_Scree = {.Rubble},
	.Mudstone_Broken = {.Rubble}, .Siltstone_Broken = {.Rubble}, .Sandstone_Broken = {.Rubble}, .Grit_Broken = {.Rubble}, .Limestone_Broken = {.Rubble}, .Basalt_Broken = {.Rubble},
	.Scoria_Broken = {.Rubble}, .Rhyolite_Broken = {.Rubble}, .Tuff_Broken = {.Rubble}, .Reef_Broken = {.Rubble}, .Red_Sandstone_Broken = {.Rubble}, .Chalk_Broken = {.Rubble},
	.Coal_Broken = {.Rubble}, .Breccia_Broken = {.Rubble}, .Dolerite_Broken = {.Rubble}, .Granite_Broken = {.Rubble}, .Slate_Broken = {.Rubble}, .Schist_Broken = {.Rubble},
	.Gneiss_Broken = {.Rubble}, .Quartzite_Broken = {.Rubble}, .Hornfels_Broken = {.Rubble}, .Marble_Broken = {.Rubble},
	.Gravel = {.Pebbles},
	.Mudstone_Gravel = {.Pebbles}, .Siltstone_Gravel = {.Pebbles}, .Sandstone_Gravel = {.Pebbles}, .Grit_Gravel = {.Pebbles}, .Limestone_Gravel = {.Pebbles}, .Basalt_Gravel = {.Pebbles},
	.Scoria_Gravel = {.Pebbles}, .Rhyolite_Gravel = {.Pebbles}, .Tuff_Gravel = {.Pebbles}, .Reef_Gravel = {.Pebbles}, .Red_Sandstone_Gravel = {.Pebbles}, .Chalk_Gravel = {.Pebbles},
	.Coal_Gravel = {.Pebbles}, .Breccia_Gravel = {.Pebbles}, .Dolerite_Gravel = {.Pebbles}, .Granite_Gravel = {.Pebbles}, .Slate_Gravel = {.Pebbles}, .Schist_Gravel = {.Pebbles},
	.Gneiss_Gravel = {.Pebbles}, .Quartzite_Gravel = {.Pebbles}, .Hornfels_Gravel = {.Pebbles}, .Marble_Gravel = {.Pebbles},
}
is :: #force_inline proc "contextless" (m: Mat, traits: bit_set[Trait]) -> bool { return TRAITS[m] & traits != {} }
LEAVES       :: bit_set[Trait]{.Leaf}
PLANT_BLOCKS :: bit_set[Trait]{.Bark, .Leaf}
COVERS       :: bit_set[Trait]{.Cover}
PEBBLES      :: bit_set[Trait]{.Pebbles}

CHUNK       :: 32               // cells along a chunk side
CHUNK_SHIFT :: 5
P           :: CHUNK + 2        // a chunk plus a one-cell border, which meshing needs
SEA_LEVEL   :: 0
SEA_SURFACE :: SEA_LEVEL - 0.15   // where the sea stands, a little under the block tops at the shore
COARSE      :: 64               // metres: a column wider than this, 16 km off and more, is the mean of the land, with no stream cut or stack in it
NO_WATER    :: -1e6
@(thread_local) seed: u32   // every random choice in a region is keyed from this: its island's seed (bind)

// The ground under one chunk and its border.
Columns :: struct {
	still:  [P*P]bool,  // finite lake or pond water
	former: [P*P]f32,   // old channel beneath silt
	top:    [P*P]i32,   // elevation of the top face, metres
	ground: [P*P]i32,   // elevation of the ground, which is lower than the top under a canopy
	crown:  [P*P][2]i32, // the underside and top of a single tree's crown over the ground, where one hangs here
	stem:   [P*P]u8,    // where a trunk stands in the cell: 1 + its x + 4 times its z in metres from the cell's corner, or 0
	kind:   [P*P]Tree_Kind, // the species of that crown and trunk
	water:  [P*P]f32,   // level of the river or sea standing here, or NO_WATER
	mat:    [P*P]Mat,   // what the surface is made of
	floor:  [P*P]Mat,   // what the ground is made of: the same, but under a canopy that is part of the column, whose surface is leaf
	under:  [P*P]Under, // what lies under the ground: the rock stack's base, which places the beds, and any cover or body (rock.odin)
	slope:  [P*P][2]u8, // the smooth ground normal's x and z, packed; zero in the border
	stage:  [P*P]f32,   // positive where a stream is supplied inside the hollow
	hollow: [P*P][2]i32, // the floor and roof of a hollow carved under the top here (events.odin); far off, of its mouth
	forest: ^[P*P]Forest_Floor, // nearest level only, until meshing
	plant:  [P*P]u8,    // at the nearest level, 1 + the ground plant standing here (plants.odin), or 0
	lo, hi: i32,        // lowest ground and highest top
}

hash :: #force_inline proc "contextless" (x, y: i32, seed: u32) -> u32 {
	h := u32(x)*0x9E3779B1 ~ u32(y)*0x85EBCA77 ~ seed*0xC2B2AE3D
	h ~= h >> 15; h *= 0x2C1B3C6D
	h ~= h >> 12; h *= 0x297A2D39
	h ~= h >> 15
	return h
}

hash01 :: #force_inline proc "contextless" (x, y: i32, seed: u32) -> f32 {
	return f32(hash(x, y, seed) >> 8)*(1.0/16777216.0)
}

// Fast inline floor for values within (-2^31, 2^31), bit-for-bit identical to math.floor
// without libm call overhead on baseline x86-64.
fast_floor_i32 :: #force_inline proc "contextless" (x: f64) -> (i32, f64) {
	i := i32(x)
	fi := f64(i)
	if x < fi {
		i -= 1
		fi -= 1
	}
	return i, fi
}

// Smooth value noise in 0..1 (without unused gradient math).
noise1 :: #force_inline proc "contextless" (x, y: f64, seed: u32) -> f32 {
	ix, fx := fast_floor_i32(x)
	iy, fy := fast_floor_i32(y)
	tx, ty := f32(x - fx), f32(y - fy)
	ux := tx*tx*tx*(tx*(tx*6 - 15) + 10)
	uy := ty*ty*ty*(ty*(ty*6 - 15) + 10)
	a, b := hash01(ix, iy, seed), hash01(ix + 1, iy, seed)
	c, d := hash01(ix, iy + 1, seed), hash01(ix + 1, iy + 1, seed)
	k1, k2, k4 := b - a, c - a, a - b - c + d
	return a + k1*ux + k2*uy + k4*ux*uy
}

// 16-slot direct-mapped noise lattice cache for chunk-coherent fbm queries (stack-local, thread-safe).
// Eliminates 95%-99% of corner hashes when sampling adjacent columns inside a chunk.
Noise_Slot :: struct {
	ix, iy:        i32,
	a, k1, k2, k4: f32,
}
Noise_Cache :: struct {
	slots: [16]Noise_Slot,
}

noise_cache_init :: #force_inline proc "contextless" (nc: ^Noise_Cache) {
	for &s in nc.slots do s.ix = min(i32)
}

noise1_cached :: #force_inline proc "contextless" (nc: ^Noise_Cache, x, y: f64, seed: u32) -> f32 {
	ix, fx := fast_floor_i32(x)
	iy, fy := fast_floor_i32(y)
	tx, ty := f32(x - fx), f32(y - fy)
	ux := tx*tx*tx*(tx*(tx*6 - 15) + 10)
	uy := ty*ty*ty*(ty*(ty*6 - 15) + 10)
	idx := (u32(ix) & 3) | ((u32(iy) & 3) << 2)
	s := &nc.slots[idx]
	if s.ix != ix || s.iy != iy {
		a, b := hash01(ix, iy, seed), hash01(ix + 1, iy, seed)
		c, d := hash01(ix, iy + 1, seed), hash01(ix + 1, iy + 1, seed)
		s^ = {ix, iy, a, b - a, c - a, a - b - c + d}
	}
	return s.a + s.k1*ux + s.k2*uy + s.k4*ux*uy
}

fbm2_cached :: #force_inline proc "contextless" (nc: ^[2]Noise_Cache, x, z, wavelength, cell: f64, seed: u32) -> f32 {
	if wavelength <= 2*cell do return 0
	sum: f32 = 0
	if w0 := band(wavelength, cell); w0 > 0 {
		v0 := noise1_cached(&nc[0], x/wavelength, z/wavelength, seed)
		sum += w0*(v0*2 - 1)
		wl1 := wavelength*0.5
		if w1 := band(wl1, cell); w1 > 0 {
			px, pz := 0.8*x - 0.6*z, 0.6*x + 0.8*z
			v1 := noise1_cached(&nc[1], px/wl1, pz/wl1, seed + 1)
			sum += w1*0.5*(v1*2 - 1)
		}
	}
	return sum/1.5
}

fbm3_cached :: #force_inline proc "contextless" (nc: ^[3]Noise_Cache, x, z, wavelength, cell: f64, seed: u32) -> f32 {
	if wavelength <= 2*cell do return 0
	sum: f32 = 0
	if w0 := band(wavelength, cell); w0 > 0 {
		v0 := noise1_cached(&nc[0], x/wavelength, z/wavelength, seed)
		sum += w0*(v0*2 - 1)
		wl1 := wavelength*0.5
		if w1 := band(wl1, cell); w1 > 0 {
			px, pz := 0.8*x - 0.6*z, 0.6*x + 0.8*z
			v1 := noise1_cached(&nc[1], px/wl1, pz/wl1, seed + 1)
			sum += w1*0.5*(v1*2 - 1)
			wl2 := wl1*0.5
			if w2 := band(wl2, cell); w2 > 0 {
				px, pz = 0.8*px - 0.6*pz, 0.6*px + 0.8*pz
				v2 := noise1_cached(&nc[2], px/wl2, pz/wl2, seed + 2)
				sum += w2*0.25*(v2*2 - 1)
			}
		}
	}
	return sum/1.75
}

// Smooth noise in 0..1 (3-return signature kept for callers in erosion.odin and rivers.odin).
noise :: #force_inline proc "contextless" (x, y: f64, seed: u32) -> (v, dx, dy: f32) {
	return noise1(x, y, seed), 0, 0
}

// How much of a wave survives at a cell size: all of it at four cells per wavelength,
// none at two.
band :: #force_inline proc "contextless" (wavelength, cell: f64) -> f32 {
	return f32(clamp(wavelength/cell*0.5 - 1, 0, 1))
}

// Layered noise in -1..1.
fbm :: #force_inline proc "contextless" (x, z, wavelength, cell: f64, octaves: int, seed: u32) -> f32 {
	if wavelength <= 2*cell do return 0
	sum, amp, total: f32 = 0, 1, 0
	px, pz, wl := x, z, wavelength
	for i in 0..<octaves {
		total += amp
		if w := band(wl, cell); w > 0 {
			v := noise1(px/wl, pz/wl, seed + u32(i))
			sum += w*amp*(v*2 - 1)
		} else {
			for j := i + 1; j < octaves; j += 1 {
				amp *= 0.5
				total += amp
			}
			break
		}
		if i + 1 < octaves {
			amp *= 0.5
			wl *= 0.5
			px, pz = 0.8*px - 0.6*pz, 0.6*px + 0.8*pz
		}
	}
	return sum/total
}

smoothstep :: #force_inline proc "contextless" (a, b, x: f32) -> f32 {
	t := clamp((x - a)/(b - a), 0, 1)
	return t*t*(3 - 2*t)
}

// Form an island's land and its rivers, and all that lies and lives on them, from its record and
// seed alone (regions.odin), on whichever thread calls. Nothing asks about the island before.
gen_init :: proc(f: ^Formed) {
	bound(f)
	if !alone do sync.atomic_add(&helping.active_islands, 1)
	defer if !alone do sync.atomic_sub(&helping.active_islands, 1)
	started := time.now()
	f.region.origin, f.region.size, f.landslide = f.island.origin, f.island.size, {box = {1e9, 1e9, -1e9, -1e9}}
	record := record_of(f.island)
	region_init(KINDS[f.island.kind].name, f.island.size, &record)
	region.shape.swell = world_frame.wind   // every island's swell comes from the one wind (archipelago.odin); the start island's is the one it drew
	climate_init(f.island)
	story, read := story_for(f.island)
	region.story = story
	rock_init(read)
	land_form()
	rivers_trace()
	plants_init()
	climate_say()
	hollows_make()
	arrivals_say()
	trails_make()
	places_make()
	creatures_make()
	f.seconds = time.duration_seconds(time.since(started))
	sync.atomic_store_explicit(&f.ready, true, .Release)
}

Ground :: struct {
	still: bool, // a lake or pond supplies this water
	former, rise: f32, // old bed strength and river rise at the height of the wet season
	h, steep: f32,   // elevation, and how steep the ground is there, rise over run
	under:    Under, // what lies under it: the rock stack's base and any cover or body (rock.odin)
	water:    f32,   // level of the river or sea standing here, or NO_WATER
	cover:    Mat,   // river gravel, the loose rock lying under a face, or the stones of a shore; Air for none
	fallen:   f32,   // depth of the loose rock fallen from a face, under any gravel
	laid:     f32,   // depth of the sand or stones the waves have laid on a shore
}

REPOSE     :: 0.67   // loose rock comes to rest at about 34°
SOIL_HOLDS :: 1.3    // and soil holds on ground up to about 52°, rise over run: forest to 45° and scrub clinging above it

// How strongly a bed of `lo` under a bed of `hi` stands as a ledge on a hillside this steep:
// a riser at the foot of `lo` and a tread on its top. Only a stronger bed under a weaker one,
// and only where the land forming left the stronger near the steepest slope it holds.
ledge :: #force_inline proc(lo, hi: Mat, steep: f32) -> f32 {
	ds := MATERIALS[lo].strength - MATERIALS[hi].strength
	if ds <= 0.05 do return 0
	return smoothstep(0.05, 0.3, ds)*smoothstep(0.5, 0.9, steep/rocks.law[lo].limit)
}

Ledge :: struct {
	h, rise: f32,   // height, and how many times steeper than the smooth hillside the ground is
	lift:    f32,   // depth of the loose rock lying there
	face:    Mat,   // the rock of the face above, if this bed lies under one
}

// The beds in a hillside (docs/foundations/ground-and-underground.md, §5). The land forming
// leaves a face as a smooth slope through its beds. Here the height within each bed is pushed
// toward its contact with a weaker bed above, from both sides, so a strong bed stands as a
// riser with a tread on its top and the weak bed above begins on that tread. The contacts
// stay where the rock has them; only the ground between them moves, and the change fades
// once a cell is too coarse to hold a riser. Under a riser, rock fallen from it lies at its
// angle of rest.
ledges :: proc(h, steep: f32, u: Under, x, z, cell: f64) -> (l: Ledge) {
	l.h, l.rise = h, 1
	if h < u.roof do return   // a dike, plug or pluton stands whole, with no beds to step
	y := stack_position(h, u)
	n := int(rocks.bed[clamp(int(y), 0, STACK_LEN - 1)])
	if n == 0 || n + 2 >= len(rocks.beds) do return
	bed, floor := rocks.beds[n], rocks.floor[n]
	fade := band(2*f64(bed.thick/max(steep, 0.1)), cell)
	if fade == 0 do return
	// A bed is not equally strong all along: it stands as a face only in stretches, most of the
	// way along the strongest rocks and about a third of the way along the least of the strong, and
	// between them the hillside runs smooth through it under scrub. So a hill wears crags and
	// bluffs, not a wall round it at every strong bed.
	stands :: #force_inline proc(n: int, x, z, cell: f64) -> f32 {
		return smoothstep(0, 0.15, fbm(x, z, 320, cell, 2, seed + 420 + u32(n)) - 0.25 + 2*(MATERIALS[rocks.beds[n].kind].strength - 0.6))
	}
	// A tread on this bed's top: under a weaker bed, or on a thick hard bed standing at the
	// steepest slope it holds, which breaks as a face whatever lies above it.
	above := rocks.beds[n + 1].kind
	top_base := ledge(bed.kind, above, steep)
	if bed.thick > 25 && MATERIALS[bed.kind].strength > 0.4 {
		massive := smoothstep(0.4, 0.6, MATERIALS[bed.kind].strength)*smoothstep(25, 40, bed.thick)*smoothstep(0.85, 1, steep/rocks.law[bed.kind].limit)
		top_base = max(top_base, massive)
	}
	top := fade*top_base*stands(n, x, z, cell) if top_base > 0 else 0
	below := rocks.beds[n - 1].kind if n != rocks.cover_from else rock_in(h - (y - floor) - 0.5, u, 0)   // a cover's first bed lies on whatever bed the worn surface cut
	foot_base := ledge(below, bed.kind, steep)
	foot := fade*foot_base*stands(n - 1, x, z, cell) if foot_base > 0 else 0   // a tread at its foot, on the bed below's top
	q := f32(0)
	have_q := false
	if top > 0 || foot > 0 {
		if top + foot > 1 do top, foot = top/(top + foot), foot/(top + foot)   // so the ground never folds back over itself
		q = clamp((y - floor)/bed.thick, 0, 1)
		have_q = true
		p := 1 - q
		SHARP :: 8   // how abruptly a riser turns into its tread
		g := q
		rise := f32(1)
		if top > 0 {
			p2 := p*p
			p4 := p2*p2
			p7 := p4*p2*p
			p8 := p4*p4
			g += top*(1 - p8 - q)
			rise += top*(SHARP*p7 - 1)
		}
		if foot > 0 {
			q2 := q*q
			q4 := q2*q2
			q7 := q4*q2*q
			q8 := q4*q4
			g += foot*(q8 - q)
			rise += foot*(SHARP*q7 - 1)
		}
		l.rise = rise
		l.h = h + bed.thick*(g - q)
	}
	// Under the riser of the bed above: rock fallen from it, lying from the contact down at its
	// angle of rest, or where the hillside is steeper than that, no steeper than the hillside,
	// so it always comes to ground within this bed.
	face_base := max(ledge(above, rocks.beds[n + 2].kind, steep), smoothstep(0.9, 1.1, steep/max(rocks.law[above].limit, SOIL_HOLDS)))
	if face_base > 0 {
		if face := fade*face_base*stands(n + 1, x, z, cell); face > 0 {
			l.face = above
			fall := max(REPOSE/max(steep, 0.01), 1)   // its fall per metre of the smooth hillside's
			p := 1 - (q if have_q else clamp((y - floor)/bed.thick, 0, 1))
			if lift := face*(h + bed.thick*p*(1 - fall) - l.h); lift > 0 {
				l.h, l.lift, l.rise = l.h + lift, lift, fall
			}
		}
	}
	return
}

land_level :: #force_inline proc(cell: f64) -> int {
	if cell < 32 do return 0
	if cell < 64 do return min(1, len(land.z) - 1)
	if cell < 128 do return min(2, len(land.z) - 1)
	if cell < 256 do return min(3, len(land.z) - 1)
	return clamp(int(math.log2(cell)) - 4, 0, len(land.z) - 1)
}

// The ground the land forming left at a point, shaped by its beds, read `back` metres up the
// hillside from where it stands.
shaped :: proc(x, z, cell: f64, back: f32 = 0) -> (l: Ledge, steep: f32, under: Under) {
	level := land_level(cell)   // the land's grid as coarse as the cell, or its finest
	steep = max(land_at(land.slope, land.n, x, z), 0)
	under = rock_base(x, z, cell)
	l = ledges(land_at(land.z[level], land.n >> uint(level), x, z) - back*steep, steep, under, x, z, cell)
	return
}

// ---- chunk-level river culling & exact fast river queries ----------------------------------
// rivers.buckets files every segment out to RIVER_REACH = 96 m, so each 64 m bucket holds
// hundreds of segments whose actual cut reach is ~8-12 m. Filtering segments once per chunk
// against the chunk AABB + tight cut reach eliminates ~98% of segment evaluations bit-for-bit.

River_Seg_Fast :: struct {
	id:                         i32,
	ax, az:                     f32,
	abx, abz, ab2:              f32,
	min_x, max_x, min_z, max_z: f32,
	cut_r:                      f32,
	cut_r2:                     f32,
	max_half:                   f32,
}

River_Old_Fast :: struct {
	ax, az:                     f32,
	abx, abz, ab2:              f32,
	min_x, max_x, min_z, max_z: f32,
	r2:                         f32,
}

RIV_GRID :: 8
RIV_CELLS :: RIV_GRID * RIV_GRID
River_Cell_Span :: struct { off, count: u32 }

Chunk_Rivers :: struct {
	island:        ^Formed,
	x0, z0, x1, z1: f64,
	fx0, fz0:      f32,
	inv_w, inv_h:  f32,
	cell:          f64,
	min_reach:     f32,
	fallback:      bool,
	has_grid:      bool,
	has_cut:       u64,
	cut_segs:      []River_Seg_Fast,
	near_segs:     []River_Seg_Fast,
	moved_segs:    []River_Old_Fast,
	cut_cells:     [RIV_CELLS]River_Cell_Span,
	near_cells:    [RIV_CELLS]River_Cell_Span,
	cell_cut_ids:  []u16,
	cell_near_ids: []u16,
}

@(thread_local) chunk_rivers: Chunk_Rivers

seg_cut_reach :: #force_inline proc(s: ^Segment, max_h: f32, cell: f64, min_reach: f32) -> (cut_reach, mh: f32) {
	mh = max(s.half_a, s.half_b)
	mb := max(s.bed_a, s.bed_b)
	max_bar := max(abs(s.bend_a), abs(s.bend_b))
	max_edge := mh*(1.2 + 0.6*max_bar)
	max_stones := max_edge if s.gorge else max(mb*(1 + 0.3*max_bar), max_edge)
	max_top := max_stones + (0.3 if s.gorge else 1.5)
	min_bank := min(s.bank_a, s.bank_b)
	max_floor := max_top + (max(1.5, 0.3*max(max_h - min_bank, 0)) if s.gorge else mh*2 + 5)
	d_pad := 0.71*f32(cell) if cell > 1 else 0.22*mh
	cut_reach = max(max_floor + d_pad, 0.71*f32(cell) + 0.05) + 0.05
	if min_reach > 0 do cut_reach = max(cut_reach, min_reach + mh)
	return
}

chunk_rivers_begin :: proc(x0, z0, x1, z1, cell: f64, max_h: f32, min_reach: f32 = 0) -> (prev: Chunk_Rivers) {
	prev = chunk_rivers
	chunk_rivers = {
		island    = here,
		x0        = x0,
		z0        = z0,
		x1        = x1,
		z1        = z1,
		cell      = cell,
		min_reach = min_reach,
	}
	if len(rivers.buckets) == 0 || len(rivers.segments) == 0 || (cell > COARSE && min_reach <= 0) do return

	rim := f32(region.size/2)
	fx0, fz0, fx1, fz1 := f32(x0), f32(z0), f32(x1), f32(z1)
	if fx1 < -rim || fz1 < -rim do return
	bx0 := clamp(int(max(fx0 + rim, 0))/BUCKET, 0, rivers.side - 1)
	bx1 := clamp(int(max(fx1 + rim, 0))/BUCKET, 0, rivers.side - 1)
	bz0 := clamp(int(max(fz0 + rim, 0))/BUCKET, 0, rivers.side - 1)
	bz1 := clamp(int(max(fz1 + rim, 0))/BUCKET, 0, rivers.side - 1)

	num_buckets := (bx1 - bx0 + 1)*(bz1 - bz0 + 1)
	seen: []u32
	if num_buckets > 1 {
		seen = make([]u32, (len(rivers.segments) + 31)/32, context.temp_allocator)
	}

	cut_list: [dynamic]River_Seg_Fast
	moved_list: [dynamic]River_Old_Fast
	cut_list.allocator = context.temp_allocator
	moved_list.allocator = context.temp_allocator
	max_r := f32(0)

	for bz in bz0..=bz1 do for bx in bx0..=bx1 {
		for id in rivers.buckets[bz*rivers.side + bx] {
			if num_buckets > 1 {
				w := uint(id) >> 5
				bit := u32(1) << (uint(id) & 31)
				if seen[w] & bit != 0 do continue
				seen[w] |= bit
			}
			s := &rivers.segments[id]
			sx0, sx1 := min(s.a.x, s.b.x), max(s.a.x, s.b.x)
			sz0, sz1 := min(s.a.y, s.b.y), max(s.a.y, s.b.y)
			cut_r, mh := seg_cut_reach(s, max_h, cell, min_reach)
			if fx1 >= sx0 - cut_r && fx0 <= sx1 + cut_r && fz1 >= sz0 - cut_r && fz0 <= sz1 + cut_r {
				abx, abz := s.b.x - s.a.x, s.b.y - s.a.y
				append(&cut_list, River_Seg_Fast{
					id = id, ax = s.a.x, az = s.a.y, abx = abx, abz = abz, ab2 = abx*abx + abz*abz,
					min_x = sx0 - cut_r, max_x = sx1 + cut_r, min_z = sz0 - cut_r, max_z = sz1 + cut_r,
					cut_r = cut_r, cut_r2 = cut_r*cut_r, max_half = mh,
				})
				if cut_r > max_r do max_r = cut_r
			}
			if s.moved {
				or := max(1.3, mh) + 0.05
				ox0, ox1 := min(s.old_a.x, s.old_b.x), max(s.old_a.x, s.old_b.x)
				oz0, oz1 := min(s.old_a.y, s.old_b.y), max(s.old_a.y, s.old_b.y)
				if fx1 >= ox0 - or && fx0 <= ox1 + or && fz1 >= oz0 - or && fz0 <= oz1 + or {
					oabx, oabz := s.old_b.x - s.old_a.x, s.old_b.y - s.old_a.y
					append(&moved_list, River_Old_Fast{
						ax = s.old_a.x, az = s.old_a.y, abx = oabx, abz = oabz, ab2 = max(0.0001, oabx*oabx + oabz*oabz),
						min_x = ox0 - or, max_x = ox1 + or, min_z = oz0 - or, max_z = oz1 + or,
						r2 = or*or,
					})
				}
			}
		}
	}

	chunk_rivers.cut_segs = cut_list[:]
	chunk_rivers.moved_segs = moved_list[:]
	if len(cut_list) == 0 do return
	if max_r >= RIVER_REACH - 2 {
		chunk_rivers.fallback = true
		return
	}

	// Collect all segments that could beat any cutting segment in river_near, sorted in exact
	// ascending id order (matching rivers.buckets order).
	near_list: [dynamic]River_Seg_Fast
	near_list.allocator = context.temp_allocator
	if num_buckets > 1 {
		for &v in seen do v = 0
	}
	for bz in bz0..=bz1 do for bx in bx0..=bx1 {
		for id in rivers.buckets[bz*rivers.side + bx] {
			if num_buckets > 1 {
				w := uint(id) >> 5
				bit := u32(1) << (uint(id) & 31)
				if seen[w] & bit != 0 do continue
				seen[w] |= bit
			}
			s := &rivers.segments[id]
			mh := max(s.half_a, s.half_b)
			pad := max_r + mh + 0.1
			sx0, sx1 := min(s.a.x, s.b.x), max(s.a.x, s.b.x)
			sz0, sz1 := min(s.a.y, s.b.y), max(s.a.y, s.b.y)
			if fx1 >= sx0 - pad && fx0 <= sx1 + pad && fz1 >= sz0 - pad && fz0 <= sz1 + pad {
				abx, abz := s.b.x - s.a.x, s.b.y - s.a.y
				append(&near_list, River_Seg_Fast{
					id = id, ax = s.a.x, az = s.a.y, abx = abx, abz = abz, ab2 = abx*abx + abz*abz,
					min_x = sx0, max_x = sx1, min_z = sz0, max_z = sz1,
					max_half = mh,
				})
			}
		}
	}
	// Insertion sort near_list by ascending id (already nearly sorted; preserves bucket tie order).
	for i := 1; i < len(near_list); i += 1 {
		key := near_list[i]
		j := i - 1
		for j >= 0 && near_list[j].id > key.id {
			near_list[j + 1] = near_list[j]
			j -= 1
		}
		near_list[j + 1] = key
	}
	chunk_rivers.near_segs = near_list[:]

	// Build an 8x8 spatial sub-grid over [fx0..fx1, fz0..fz1] so non-river columns reject in 1 bit-test
	// and river-adjacent columns only inspect the few segments overlapping their sub-cell.
	if len(cut_list) <= 65535 && len(near_list) <= 65535 {
		span_x := max(fx1 - fx0, 1)
		span_z := max(fz1 - fz0, 1)
		cell_w := span_x / RIV_GRID
		cell_h := span_z / RIV_GRID
		inv_w := f32(RIV_GRID) / span_x
		inv_h := f32(RIV_GRID) / span_z
		chunk_rivers.fx0, chunk_rivers.fz0 = fx0, fz0
		chunk_rivers.inv_w, chunk_rivers.inv_h = inv_w, inv_h

		cut_counts: [RIV_CELLS]u32
		cell_max_r: [RIV_CELLS]f32
		has_cut := u64(0)
		for cs in cut_list {
			gx0 := clamp(int((cs.min_x - fx0 - 0.05)*inv_w), 0, RIV_GRID - 1)
			gx1 := clamp(int((cs.max_x - fx0 + 0.05)*inv_w), 0, RIV_GRID - 1)
			gz0 := clamp(int((cs.min_z - fz0 - 0.05)*inv_h), 0, RIV_GRID - 1)
			gz1 := clamp(int((cs.max_z - fz0 + 0.05)*inv_h), 0, RIV_GRID - 1)
			for gz in gz0..=gz1 do for gx in gx0..=gx1 {
				ci := gz*RIV_GRID + gx
				cut_counts[ci] += 1
				if cs.cut_r > cell_max_r[ci] do cell_max_r[ci] = cs.cut_r
				has_cut |= u64(1) << uint(ci)
			}
		}
		chunk_rivers.has_cut = has_cut
		total_cut := u32(0)
		for ci in 0..<RIV_CELLS {
			chunk_rivers.cut_cells[ci] = {off = total_cut, count = cut_counts[ci]}
			total_cut += cut_counts[ci]
			cut_counts[ci] = 0
		}
		cut_ids := make([]u16, int(total_cut), context.temp_allocator)
		for cs, idx in cut_list {
			gx0 := clamp(int((cs.min_x - fx0 - 0.05)*inv_w), 0, RIV_GRID - 1)
			gx1 := clamp(int((cs.max_x - fx0 + 0.05)*inv_w), 0, RIV_GRID - 1)
			gz0 := clamp(int((cs.min_z - fz0 - 0.05)*inv_h), 0, RIV_GRID - 1)
			gz1 := clamp(int((cs.max_z - fz0 + 0.05)*inv_h), 0, RIV_GRID - 1)
			for gz in gz0..=gz1 do for gx in gx0..=gx1 {
				ci := gz*RIV_GRID + gx
				cut_ids[chunk_rivers.cut_cells[ci].off + cut_counts[ci]] = u16(idx)
				cut_counts[ci] += 1
			}
		}
		chunk_rivers.cell_cut_ids = cut_ids

		// Build per-sub-cell near_segs lists only for active sub-cells (preserving ascending id order).
		near_counts: [RIV_CELLS]u32
		cx0_arr, cx1_arr, cz0_arr, cz1_arr: [RIV_CELLS]f32
		for ci in 0..<RIV_CELLS {
			if chunk_rivers.cut_cells[ci].count == 0 do continue
			gx, gz := ci % RIV_GRID, ci / RIV_GRID
			cx0_arr[ci] = fx0 + f32(gx)*cell_w - 0.05
			cx1_arr[ci] = fx0 + f32(gx + 1)*cell_w + 0.05
			cz0_arr[ci] = fz0 + f32(gz)*cell_h - 0.05
			cz1_arr[ci] = fz0 + f32(gz + 1)*cell_h + 0.05
			cell_max_r[ci] = max(cell_max_r[ci], min_reach, 0.72)
		}
		for ns in near_list {
			for ci in 0..<RIV_CELLS {
				if chunk_rivers.cut_cells[ci].count == 0 do continue
				pad := cell_max_r[ci] + ns.max_half + 0.1
				if cx1_arr[ci] >= ns.min_x - pad && cx0_arr[ci] <= ns.max_x + pad && cz1_arr[ci] >= ns.min_z - pad && cz0_arr[ci] <= ns.max_z + pad {
					near_counts[ci] += 1
				}
			}
		}
		total_near := u32(0)
		for ci in 0..<RIV_CELLS {
			chunk_rivers.near_cells[ci] = {off = total_near, count = near_counts[ci]}
			total_near += near_counts[ci]
			near_counts[ci] = 0
		}
		near_ids := make([]u16, int(total_near), context.temp_allocator)
		for ns, idx in near_list {
			for ci in 0..<RIV_CELLS {
				if chunk_rivers.cut_cells[ci].count == 0 do continue
				pad := cell_max_r[ci] + ns.max_half + 0.1
				if cx1_arr[ci] >= ns.min_x - pad && cx0_arr[ci] <= ns.max_x + pad && cz1_arr[ci] >= ns.min_z - pad && cz0_arr[ci] <= ns.max_z + pad {
					near_ids[chunk_rivers.near_cells[ci].off + near_counts[ci]] = u16(idx)
					near_counts[ci] += 1
				}
			}
		}
		chunk_rivers.cell_near_ids = near_ids
		chunk_rivers.has_grid = true
	}
	return
}

chunk_rivers_end :: #force_inline proc(prev: Chunk_Rivers) {
	chunk_rivers = prev
}

chunk_river_cell :: #force_inline proc(fx, fz: f32) -> int {
	gx := clamp(int((fx - chunk_rivers.fx0)*chunk_rivers.inv_w), 0, RIV_GRID - 1)
	gz := clamp(int((fz - chunk_rivers.fz0)*chunk_rivers.inv_h), 0, RIV_GRID - 1)
	return gz*RIV_GRID + gx
}

// Fast exact river_near over pre-culled near_segs (requires no moved_seg hit at (x, z)).
river_near_culled :: #force_inline proc(segs: []River_Seg_Fast, x, z, init_nearest: f32) -> (r: River_Near, ok: bool) {
	p := [2]f32{x, z}
	nearest := init_nearest
	for seg in segs {
		lim := max(nearest, 0.72) + seg.max_half
		if x < seg.min_x - lim || x > seg.max_x + lim || z < seg.min_z - lim || z > seg.max_z + lim do continue
		apx, apz := x - seg.ax, z - seg.az
		t := clamp((apx*seg.abx + apz*seg.abz)/seg.ab2, 0, 1)
		dx, dz := apx - seg.abx*t, apz - seg.abz*t
		d2 := dx*dx + dz*dz
		if d2 >= lim*lim do continue
		d := math.sqrt(d2)
		s := &rivers.segments[seg.id]
		half := math.lerp(s.half_a, s.half_b, t)
		distance := d - half
		if s.drop > FALL_MIN && d < half + 0.71 && t > 0 {
			dir := linalg.normalize0(rivers.segments[seg.id + 1].b - s.a)
			if along := linalg.dot(p - s.b, dir); along <= 0 && along > -max(1.6, half) do distance -= RIVER_REACH
		}
		if distance < nearest {
			nearest = distance
			side: f32 = 1 if seg.abx*apz - seg.abz*apx > 0 else -1
			ab_len := math.sqrt(seg.ab2)
			lip := s.drop > 0.01 && (1 - t)*ab_len < 1.6
			pool := s.pool*smoothstep(s.half_a*1.5, 0, t*ab_len)
			r, ok = {d, half, math.lerp(s.bank_a, s.bank_b, t), side*math.lerp(s.bend_a, s.bend_b, t), lip, lip && s.drop > FALL_MIN, pool, s.gorge, math.lerp(s.bed_a, s.bed_b, t), math.lerp(s.rise_a, s.rise_b, t), 0}, true
		}
	}
	return
}

river_near_culled_ids :: #force_inline proc(segs: []River_Seg_Fast, ids: []u16, x, z, init_nearest: f32) -> (r: River_Near, ok: bool) {
	p := [2]f32{x, z}
	nearest := init_nearest
	for idx in ids {
		seg := segs[idx]
		lim := max(nearest, 0.72) + seg.max_half
		if x < seg.min_x - lim || x > seg.max_x + lim || z < seg.min_z - lim || z > seg.max_z + lim do continue
		apx, apz := x - seg.ax, z - seg.az
		t := clamp((apx*seg.abx + apz*seg.abz)/seg.ab2, 0, 1)
		dx, dz := apx - seg.abx*t, apz - seg.abz*t
		d2 := dx*dx + dz*dz
		if d2 >= lim*lim do continue
		d := math.sqrt(d2)
		s := &rivers.segments[seg.id]
		half := math.lerp(s.half_a, s.half_b, t)
		distance := d - half
		if s.drop > FALL_MIN && d < half + 0.71 && t > 0 {
			dir := linalg.normalize0(rivers.segments[seg.id + 1].b - s.a)
			if along := linalg.dot(p - s.b, dir); along <= 0 && along > -max(1.6, half) do distance -= RIVER_REACH
		}
		if distance < nearest {
			nearest = distance
			side: f32 = 1 if seg.abx*apz - seg.abz*apx > 0 else -1
			ab_len := math.sqrt(seg.ab2)
			lip := s.drop > 0.01 && (1 - t)*ab_len < 1.6
			pool := s.pool*smoothstep(s.half_a*1.5, 0, t*ab_len)
			r, ok = {d, half, math.lerp(s.bank_a, s.bank_b, t), side*math.lerp(s.bend_a, s.bend_b, t), lip, lip && s.drop > FALL_MIN, pool, s.gorge, math.lerp(s.bed_a, s.bed_b, t), math.lerp(s.rise_a, s.rise_b, t), 0}, true
		}
	}
	return
}

// Fast exact river_near for over_water (only cares if r.d - r.half <= 8).
river_near_within8 :: proc(x, z: f32) -> (r: River_Near, ok: bool) {
	if chunk_rivers.island == here && chunk_rivers.min_reach >= 8 &&
	   f64(x) >= chunk_rivers.x0 && f64(x) <= chunk_rivers.x1 &&
	   f64(z) >= chunk_rivers.z0 && f64(z) <= chunk_rivers.z1 {
		if len(chunk_rivers.cut_segs) == 0 do return {}, false
		if chunk_rivers.has_grid {
			ci := chunk_river_cell(x, z)
			if (chunk_rivers.has_cut & (u64(1) << uint(ci))) == 0 do return {}, false
			sp := chunk_rivers.near_cells[ci]
			return river_near_culled_ids(chunk_rivers.near_segs, chunk_rivers.cell_near_ids[sp.off : sp.off + sp.count], x, z, 8.001)
		}
		if !chunk_rivers.fallback {
			return river_near_culled(chunk_rivers.near_segs, x, z, 8.001)
		}
	}
	return river_near(x, z)
}

// Exact bit-for-bit fast path for river_cut using Chunk_Rivers when active.
river_cut_fast :: proc(h: f32, x, z, cell: f64, site: ^Ground) -> (cut: f32, gravel: bool, water: f32) {
	if cell > COARSE do return h, false, NO_WATER
	if chunk_rivers.island == here && cell == chunk_rivers.cell &&
	   x >= chunk_rivers.x0 && x <= chunk_rivers.x1 &&
	   z >= chunk_rivers.z0 && z <= chunk_rivers.z1 {
		if len(chunk_rivers.cut_segs) == 0 && len(chunk_rivers.moved_segs) == 0 {
			return h, false, NO_WATER
		}
		fx, fz := f32(x), f32(z)
		if len(chunk_rivers.moved_segs) > 0 {
			for ms in chunk_rivers.moved_segs {
				if fx < ms.min_x || fx > ms.max_x || fz < ms.min_z || fz > ms.max_z do continue
				wx, wz := fx - ms.ax, fz - ms.az
				u := clamp((wx*ms.abx + wz*ms.abz)/ms.ab2, 0, 1)
				dx, dz := wx - u*ms.abx, wz - u*ms.abz
				if dx*dx + dz*dz < ms.r2 do return river_cut(h, x, z, cell, site)
			}
		}
		r: River_Near
		ok: bool
		if chunk_rivers.has_grid {
			ci := chunk_river_cell(fx, fz)
			if (chunk_rivers.has_cut & (u64(1) << uint(ci))) == 0 do return h, false, NO_WATER
			hit := false
			csp := chunk_rivers.cut_cells[ci]
			for idx in chunk_rivers.cell_cut_ids[csp.off : csp.off + csp.count] {
				cs := chunk_rivers.cut_segs[idx]
				if fx < cs.min_x || fx > cs.max_x || fz < cs.min_z || fz > cs.max_z do continue
				apx, apz := fx - cs.ax, fz - cs.az
				t := clamp((apx*cs.abx + apz*cs.abz)/cs.ab2, 0, 1)
				dx, dz := apx - cs.abx*t, apz - cs.abz*t
				if dx*dx + dz*dz < cs.cut_r2 {
					hit = true
					break
				}
			}
			if !hit do return h, false, NO_WATER
			nsp := chunk_rivers.near_cells[ci]
			r, ok = river_near_culled_ids(chunk_rivers.near_segs, chunk_rivers.cell_near_ids[nsp.off : nsp.off + nsp.count], fx, fz, RIVER_REACH)
		} else {
			hit := false
			for cs in chunk_rivers.cut_segs {
				if fx < cs.min_x || fx > cs.max_x || fz < cs.min_z || fz > cs.max_z do continue
				apx, apz := fx - cs.ax, fz - cs.az
				t := clamp((apx*cs.abx + apz*cs.abz)/cs.ab2, 0, 1)
				dx, dz := apx - cs.abx*t, apz - cs.abz*t
				if dx*dx + dz*dz < cs.cut_r2 {
					hit = true
					break
				}
			}
			if !hit do return h, false, NO_WATER
			if chunk_rivers.fallback do return river_cut(h, x, z, cell, site)
			r, ok = river_near_culled(chunk_rivers.near_segs, fx, fz, RIVER_REACH)
		}
		if !ok do return h, false, NO_WATER
		bar, undercut := max(r.inside, 0), max(-r.inside, 0)
		edge := r.half*(1.2 + 0.6*bar)
		stones_w := edge if r.gorge else max(r.bed*(1 + 0.3*bar), edge)
		top := stones_w + (0.3 if r.gorge else 1.5)
		floor := top + (max(1.5, 0.3*(h - r.bank)) if r.gorge else r.half*2 + 5)
		d := r.d
		if cell > 1 {
			d = max(d - 0.71*f32(cell), 0)
		} else {
			if d - 0.22*r.half >= floor do return h, false, NO_WATER
			d = max(d + 0.22*r.half*fbm(x, z, 9, 1, 2, seed + 210), 0)
		}
		if d >= floor do return h, false, NO_WATER
		level := r.bank - FREEBOARD
		bed := level - (0.15 if r.lip else river_depth(r.half) + r.pool)
		if level <= SEA_SURFACE {
			if h <= bed do return h, false, NO_WATER
			core := max(0.6*r.half, 0.71)
			across := r.d if h < SEA_SURFACE else d
			return math.lerp(bed, h, smoothstep(core, core + r.half, across)), false, NO_WATER
		}
		crest := math.ceil(level + 0.3)
		thread := r.d <= 0.71*f32(cell) || r.fall && d <= 0.8*r.half
		if thread do d = min(d, 0.5*r.half)
		if d < edge {
			site.rise = r.rise
			steep := bed + (crest - bed)*smoothstep(r.half*(0.55 + 0.3*undercut), r.half*1.2, d)
			ramp := bed + (crest - bed)*d/edge
			cut = math.lerp(steep, ramp, bar)
			if thread && math.round(cut) >= level - 0.05 do cut = math.floor(level - 0.05) + 0.49
			return cut, !r.fall && (bar > 0.35 || math.round(cut) < level - 0.05), level
		}
		if d < stones_w do return crest, true, NO_WATER
		return math.lerp(crest, h, smoothstep(top, floor, d)), false, NO_WATER
	}
	return river_cut(h, x, z, cell, site)
}

// Shared ground implementation with optional pre-sampled land.z/land.slope and chunk-level flags.
Ground_Hints :: struct {
	has_samples: bool,
	base_z:      f32,
	raw_slope:   f32,
	no_surf:     bool,
	no_slide:    bool,
	no_pillars:  bool,
	no_fans:     bool,
	no_marsh:    bool,
	no_trails:   bool,
	fold_nc:     ^[2]Noise_Cache,
	cover_nc:    ^[2]Noise_Cache,
	hill_nc:     ^[3]Noise_Cache,
}

ground_core :: proc(x, z, cell: f64, hints: Ground_Hints, p_out: ^Point = nil) -> (g: Ground) {
	level := land_level(cell)
	raw_slope := hints.raw_slope if hints.has_samples else land_at(land.slope, land.n, x, z)
	steep := max(raw_slope, 0)
	under := rock_base_cached(x, z, cell, hints.fold_nc, hints.cover_nc)
	base_z := hints.base_z if hints.has_samples else land_at(land.z[level], land.n >> uint(level), x, z)
	l := ledges(base_z, steep, under, x, z, cell)
	g.under = under
	near := band(8, cell)   // cracks are gone by 4 m cells
	// A face that breaks along its cracks: each block between two cracks stands up to a metre
	// forward of the face or back from it, so the face breaks into prisms. One set of cracks
	// runs along the strike of the beds and the other across it, each bed with its own.
	if near > 0 && l.lift == 0 {
		n := bed_at(l.h - 0.5, under)
		kind := rocks.beds[n].kind if n >= 0 else under.body
		if gap := MATERIALS[kind].crack; gap >= 1 {
			if bare := near*smoothstep(1, 1.5, steep*l.rise/rocks.law[kind].limit); bare > 0 {
				strike := rock_strike(x, z)
				u, v := (x*strike.x + z*strike.y)/f64(gap), (z*strike.x - x*strike.y)/f64(2.5*gap)
				across, _ := fast_floor_i32(v + f64(hash01(i32(n), 1, seed + 401)))
				along, _ := fast_floor_i32(u + f64(hash01(across, i32(n), seed + 402)))
				back := 2*bare*(hash01(along, across, seed + 403 + u32(n)) - 0.5)
				l = ledges(base_z - back*steep, steep, under, x, z, cell)
			}
		}
	}
	if l.lift > 0 do g.cover, g.fallen = MATERIALS[l.face].loose, l.lift
	// Small rises and hollows the simulation is too coarse to hold: more on slopes, none at
	// the shore, and none on a ledged face or loose rock, whose shapes have their own causes.
	h := l.h
	if l.h > 0 && l.lift < 1 && l.rise > 0 && cell < 35 {
		hn := fbm3_cached(hints.hill_nc, x, z, 70, cell, seed + 80) if hints.hill_nc != nil else fbm(x, z, 70, cell, 3, seed + 80)
		h += hn*(0.5 + 2.2*min(steep, 1))*smoothstep(0, 3, l.h)*min(l.rise, 1)*(1 - smoothstep(0, 1, l.lift))
	}
	// Let the formed lake floor and its sill survive the small rises and
	// hollows above. A notch in the sill would drain the lake. Only the
	// stream leaving it cuts the outlet, below.
	lake: ^Feature
	if !hints.no_slide {
		lake = lake_near(x, z)
		if lake != nil && cell <= LAND_CELL {
			bed := base_z if level == 0 else land_at(land.z[0], land.n, x, z)
			h = math.lerp(bed, h, smoothstep(0, 2, bed - lake.level))
		}
		// Blocks of the cap lie where the slide left them, as large as a room or a house: one in
		// about six of the 7 m squares of its debris, more where it lies thick.
		if cell <= 2 {
			if t := slid_at(x, z); t > 2 {
				gx, _ := fast_floor_i32(x/7)
				gz, _ := fast_floor_i32(z/7)
				if r := hash(gx, gz, seed + 710); f32(r & 0xFF)/255 < min(t/60, 0.3) {
					size := 2 + f64((r >> 8)%4)
					bx, bz := f64(gx)*7 + size/2 + f64((r >> 12)%u32(8 - size)), f64(gz)*7 + size/2 + f64((r >> 16)%u32(8 - size))
					// Its corners are worn and its top is humped, longer one way than the other: a box reads as built.
					u, v := (x - bx)/(size/2), (z - bz)/(size/2)*(1.5 if (r >> 28) & 1 == 0 else 0.7)
					if q := f32(u*u*u*u + v*v*v*v); q < 1 do h, g.cover, g.fallen = h + f32(1 + (r >> 20)%u32(size))*math.sqrt(1 - q) + 0.5, landslide.rock, 1
				}
			}
		}
	}
	surf_val: f32
	has_surf: bool
	h, g.laid, surf_val, has_surf = waters_edge(h, steep, x, z, cell, hints.no_surf)
	gravel: bool
	if cell <= COARSE {
		g.h, gravel, g.water = river_cut_fast(h, x, z, cell, &g)
	} else {
		g.h, g.water = h, NO_WATER
	}
	if !hints.no_marsh && g.water == NO_WATER && cell <= 2 do if bed, level_m, ok := marsh_pool(x, z); ok && bed < g.h do g.h, g.water = bed, level_m
	if lake != nil && h < lake.level {
		// Where a stream crosses the lake, keep the lower bed.
		g.former, g.rise = 0, 0
		g.h, gravel = min(g.h, h), false
		g.water, g.still = lake.level, true
	}
	g.steep = steep*l.rise
	rl := rock_level(cell)
	if g.laid > 0 do g.cover = MATERIALS[rock_in(g.h - g.laid - 0.5, under, rl)].loose
	if gravel do g.cover = .Gravel
	// At the mouth of a short steep stream, the blocks its floods rolled there, as large as its rock
	// breaks and the thickest nearest the mouth, with cobbles of its rock between them.
	if !hints.no_fans && g.h > -3 && g.h < 4 {
		if f, near_f := fan_at(x, z); f != nil {
			if p_out != nil {
				p_out.fan_feat, p_out.fan_near = f, near_f
				p_out.cached += {.Fan}
			}
			if f.measured[1].value > BLOCKS_GRADE && land_at(land.inland, land.n, x, z) < 40 {
				rock_m := mouth_rock(f^)
				g.cover = FORMS[rock_m].gravel if FORMS[rock_m].gravel != .Air else .Gravel
				if cell <= 2 do if b := stones(x, z, 0.55*near_f*smoothstep(BLOCKS_GRADE, 3*BLOCKS_GRADE, f.measured[1].value), clamp(0.4*MATERIALS[rock_m].crack, 0.8, 1.8)); b > 0 {
					g.h, g.laid, g.cover = g.h + b, g.laid + b, MATERIALS[rock_m].loose if MATERIALS[rock_m].loose != .Air else rock_m
				}
			}
		} else if p_out != nil {
			p_out.fan_feat, p_out.fan_near = nil, 0
			p_out.cached += {.Fan}
		}
	}
	if !hints.no_pillars && cell <= COARSE {
		if t, rubble := stack_at(x, z, cell, g.h, under); t > g.h {   // a stack is bare rock to its top
			if rubble do g.laid, g.cover = g.laid + t - g.h, MATERIALS[rock_in(g.h - 0.5, under, rl)].loose
			else do g.steep = 3
			g.h, g.water = t, NO_WATER
		}
	}
	if g.h < SEA_SURFACE do g.water = max(g.water, SEA_SURFACE)
	if p_out != nil {
		if cell != LAND_CELL {
			p_out.slope_val = raw_slope
			p_out.cached += {.Slope}
			if level == 0 {
				p_out.land_z_val = base_z
				p_out.cached += {.Land_Z}
			}
			if has_surf {
				p_out.surf_val = surf_val
				p_out.cached += {.Surf}
			} else if hints.no_surf {
				p_out.surf_val = 0
				p_out.cached += {.Surf}
			}
		}
	}
	return
}

ground_point :: proc(p: ^Point) -> Ground {
	return ground_core(p.x, p.z, p.cell, {}, p)
}

// The ground at a point as seen at a cell size.
ground :: proc(x, z, cell: f64) -> Ground {
	return ground_core(x, z, cell, {})
}

// ---- the shore -----------------------------------------------------------------------------

// What the waves leave at the water's edge (ground-and-underground.md §4, the beach and platform
// rows), from how open the shore is to the swell (`surf`) and how much of the sand its rivers bring
// they leave it (`sand-kept`). Where they leave sand, it lies as a beach: a flat berm as high as
// the waves run up, wider the more sand there is, and a face falling to the sea at the angle sand
// rests at under them. Where they leave none, they throw stones into a bank that is higher and
// steeper the more open the shore. Either is laid over the ground the forming left where that is
// steeper than its face, and neither stands under a sheer cliff or on a shore the swell breaks on.
// There the waves have cut the rock flat at the sea's level, with pools where it is worn deeper,
// and boulders too large for them to move lie along the foot of what stands over it.
SHORE_BASE :: -8 // below this the beach cannot raise the bed, where a mouth can end
CARRY :: 2.5 // the sand a shore loses to the swell, against the supply from a mouth (land_local)

sand_kept :: proc(x, z: f64) -> f32 {
	return land_at(land.supply, land.n, x, z) - CARRY*land_at(land.surf, land.n, x, z)
}

waters_edge :: proc(h, steep: f32, x, z, cell: f64, no_surf := false) -> (top, laid, surf_out: f32, has_surf: bool) {
	top = h
	if no_surf || h > 6 || h < SHORE_BASE do return
	// Fast 4-corner monotone check on land.surf before running 16-tap bicubic.
	{
		n := land.n
		d := region.size/f64(n)
		u, w := (x + region.size/2)/d - 0.5, (z + region.size/2)/d - 0.5
		iu, iw := int(math.floor(u)), int(math.floor(w))
		i0, i1 := clamp(iu, 0, n - 1), clamp(iu + 1, 0, n - 1)
		j0, j1 := clamp(iw, 0, n - 1)*n, clamp(iw + 1, 0, n - 1)*n
		mx := max(land.surf[j0 + i0], land.surf[j0 + i1], land.surf[j1 + i0], land.surf[j1 + i1])
		if mx == 0 {
			surf_out, has_surf = 0, true
			return
		}
		if mx < 0.01 - 1e-5 do return
	}
	surf := land_at(land.surf, land.n, x, z)
	surf_out, has_surf = surf, true
	if surf < 0.01 do return
	slope := max(steep, 0.02)
	// A bench at the sea's level under steep ground, where the waves cut the foot of a cliff back,
	// with gullies and pools along the strike of the beds, where they found a weakness. A gentle
	// shore has none: the land runs down into the sea, and the rock the forming cut lies under it.
	if surf > 0.1 && slope > 0.45 && h > -4.5 {
		if open := smoothstep(0.1, 0.2, surf)*smoothstep(0.45, 0.8, slope); open > 0 {
			along := rock_strike(x, z)
			u, v := x*along.x + z*along.y, z*along.x - x*along.y
			flat := 0.2 + 0.9*fbm(u/2, v, 10, cell, 3, seed + 740) - (1.3 if fbm(u/4, v, 5, cell, 2, seed + 741) < -0.2 else 0)
			top += open*smoothstep(-4.5, -2.5, h)*max(flat - h, 0)
		}
	}
	if slope < 1.5 && surf < 0.3 {
		kept := land_at(land.supply, land.n, x, z) - CARRY*surf
		sand := smoothstep(-0.05, 0.05, kept)
		berm := 1.2 + 6*surf*(1 - sand) + 0.3*fbm(x, z, 60, cell, 2, seed + 742)
		face := math.lerp(f32(0.22), 0.06, sand)
		out := max(berm - top, 0)/slope - 30*sand*clamp(kept, 0, 0.5)   // metres seaward of the berm's edge
		TOE :: -2.5   // the face reaches down to here, and the bank ends in a steep front under the water
		s := berm - face*max(out, 0)
		if s < TOE do s = TOE - 0.6*(TOE - s)/face
		if s > top do laid = (s - top)*(1 - smoothstep(0.8, 1.5, slope))*(1 - smoothstep(0.2, 0.3, surf))
		top += laid
	}
	if cell <= 2 && surf > 0.15 && top > 0.6 && top < 6 {
		// Boulders lie in heaps along the foot of what stands over the platform, larger under a cliff.
		base_c := smoothstep(0.15, 0.3, surf)*smoothstep(0.6, 1.2, top)*(1 - smoothstep(3, 6, top))
		if base_c > 0 {
			chance := base_c*smoothstep(-0.3, 0.1, fbm(x, z, 40, cell, 2, seed + 743))
			if b := stones(x, z, 0.45*chance, 1 + 0.6*smoothstep(0.4, 1.5, slope)); b > 0 do top, laid = top + b, laid + b
		}
	}
	return
}

// Stones on a 3 m grid: in each square, with this chance, one of about this radius in metres,
// rounded, the tallest where two meet, so that they lie in heaps.
stones :: proc(x, z: f64, chance, size: f32) -> (h: f32) {
	if chance <= 0 do return
	gx, gz := i32(math.floor(x/3)), i32(math.floor(z/3))
	for j in gz - 1..=gz + 1 do for i in gx - 1..=gx + 1 {
		r := hash(i, j, seed + 730)
		if f32(r & 0xFF)/255 >= chance do continue
		rad := size*(1.3 + f32((r >> 8) & 0xFF)/255)   // none so small that it is one block, which reads as a box
		dx, dz := f32(x) - (f32(i)*3 + 3*f32((r >> 16) & 0xFF)/255), f32(z) - (f32(j)*3 + 3*f32(r >> 24)/255)
		if q := (dx*dx + dz*dz)/(rad*rad); q < 1 do h = max(h, rad*math.sqrt(1 - q))
	}
	return
}

// Open water in a reed marsh, where the ground dips under the water standing in it (over_water,
// plants.odin): on a 12 m grid, in each square with this chance, a pool about this wide, its water
// level with the water in the ground at its middle, which must lie far enough under the ground round
// it to hold it. Their shapes are a guess; the water's level is the land's.
POOL_COMMUNITIES :: bit_set[Community_Kind]{.Marsh, .Fen, .Bog, .Swamp}
pool_site :: #force_inline proc(x, z: f64) -> bool {
	c := land.community[land_cell(x, z)]
	return c != 255 && Community_Kind(c) in POOL_COMMUNITIES
}
POOLS :: 0.55
marsh_pool :: proc(x, z: f64) -> (bed, level: f32, ok: bool) {
	if len(land.community) == 0 || !pool_site(x, z) do return
	gx, gz := i32(math.floor(x/12)), i32(math.floor(z/12))
	have_wobble := false
	wobble: f32
	for j in gz - 1..=gz + 1 do for i in gx - 1..=gx + 1 {
		r := hash(i, j, seed + 760)
		if f32(r & 0xFF)/255 >= POOLS do continue
		cx, cz := f64(i)*12 + 12*f64((r >> 8) & 0xFF)/255, f64(j)*12 + 12*f64((r >> 16) & 0xFF)/255
		if !pool_site(cx, cz) do continue
		above := land_at(land.table, land.n, cx, cz)
		if above < 0 || above > 1.2 do continue
		rad := 3 + 5*f32(r >> 24)/255
		base_q := f32((x - cx)*(x - cx) + (z - cz)*(z - cz))/(rad*rad)
		if base_q >= 1.7 do continue   // wobble >= 0.6, so q >= 1.02 >= 1
		if !have_wobble {
			wobble = 1 + 0.4*fbm(x, z, 6, 1, 2, seed + 761)
			have_wobble = true
		}
		q := base_q*wobble
		if q >= 1 do continue
		w := land_at(land.z[0], land.n, cx, cz) - above
		if !ok || w > level do bed, level, ok = w - 0.25 - 0.6*(1 - q), w, true
	}
	return
}

height_at :: proc(x, z, cell: f64) -> f32 {
	return ground(x, z, cell).h
}

// What covers the ground, as an ordered catalogue: the first row whose host holds is the
// surface. Air brings the rock itself: what has fallen there, or else the bed.
// Forest holds on ground up to about 45° and scrub clings to about 52°, as on real flanks in a
// wet climate; only a face steeper than that is bare, which a weak rock makes only where the sea
// undercuts it or as the riser of a ledge.
Surface :: struct {
	name, why: string,
	brings:    Mat,
	host:      []Window,
}

SURFACES := [?]Surface{
	{"river gravel", "a river lays gravel on its bars and its bed", .Gravel, {{.Gravel, 0, ANY, 0}}},
	// What a stream lays where it meets the sea (mouths_make, rivers.odin), before what the waves make of the shore.
	{"blocks at a mouth", "the floods of a short steep stream roll blocks down to its mouth, too large for the waves to move, with cobbles between them", .Air, {{.Fan, 0, ANY, 0}, {.Grade, BLOCKS_GRADE, ANY, 0}, {.Height, -3, 4, 0}, {.Inland, -ANY, 40, 0}}},
	{"gravel at a mouth", "a stream falling between 1 in 60 and 1 in 400 to the sea lays its gravel where it meets it", .Gravel, {{.Fan, 0.5, ANY, 0}, {.Grade, SAND_GRADE, BLOCKS_GRADE, 0}, {.Height, -1.5, 1.5, 0}, {.Inland, -ANY, 24, 0}}},
	{"tidal mud", "the silt a stream carries settles where the bay is sheltered, a flat of mud at the water's edge", .Silt, {{.Fan, 0, ANY, 0}, {.Surf, -ANY, SHELTER, 0}, {.Slope, -ANY, 0.05, 0}, {.Height, -1.5, 0.6, 0}}},
	{"sand", "the waves keep the sand the rivers bring where the shore is sheltered enough", .Sand, {{.Beach, 0.3, ANY, 0}, {.Sand_Kept, 0, ANY, 0}}},
	{"boulders", "the swell breaks on this shore and leaves only stones too large for it to move", .Air, {{.Beach, 0.3, ANY, 0}, {.Surf, 0.25, ANY, 0}}},
	{"shingle", "the waves round the stones the shore gives them and throw them up in a bank", .Shingle, {{.Beach, 0.3, ANY, 0}}},
	{"washed rock", "the waves wash the rock bare to this height, and a little way under the sea, where sand cannot settle for them", .Air, {{.Surf, 0.1, ANY, 0}, {.Washed, 0, ANY, 0}, {.Height, -1.5, ANY, 0}}},
	{"lake bed", "silt settles out of the still water of a lake or pond", .Silt, {{.Under_Water, 0, ANY, 0}}},
	{"loose rock", "rock fallen from the face above lies at its angle of rest", .Air, {{.Fallen, 0, ANY, 0}}},
	{"bare rock", "soil cannot hold on ground this steep, so the beds show", .Air, {{.Too_Steep, 0, ANY, 0}}},
	{"sea floor", "sand settles under the sea where the waves do not stir it", .Sand, {{.Height, -ANY, 0.5, 0}}},
	{"bare scar", "a slide stripped the hillside to the rock, and no soil has yet weathered back", .Air, {{.Disturbed, -ANY, 1e4, 0}, {.Slid, -ANY, -0.5, 0}, {.Soil_Depth, -ANY, 0.15, 0}}},
	{"trail", "animals have trodden a path through the plants to the earth", .Dirt, {{.Trail, -ANY, 0.75, 0}}},
	{"soil", "soil holds, and the plants cover it", .Grass, {}},   // the plant community brings what covers it
}

// Sand and shingle are ground from the island's rock: black from basalt and scoria (Miyakejima,
// Ōshima), pale from every other (Kōzushima's rhyolite, Kikaijima's coral, sandstone).
shore_of :: proc(m, bed: Mat) -> Mat {
	if bed != .Basalt && bed != .Scoria do return m
	return .Black_Sand if m == .Sand else .Black_Shingle if m == .Shingle else m
}

// Exact fast evaluator for SURFACES (same order and strict window bounds as SURFACES).
surface_row_fast :: proc(p: ^Point, no_fans, no_trails, no_slide: bool) -> int {
	if p.cover == .Gravel do return 0
	// Rows 1-3 all require Fan > 0 and Height in (-3, 4].
	if !no_fans && p.h > -3 && p.h <= 4 {
		f, near := point_fan(p)
		if near > 0 {
			grade := f.measured[1].value if f != nil else f32(0)
			if grade > BLOCKS_GRADE && grid_le(land.inland, p, 40) do return 1
			if near > 0.5 && grade > SAND_GRADE && grade <= BLOCKS_GRADE && p.h > -1.5 && p.h <= 1.5 && grid_le(land.inland, p, 24) do return 2
			if p.h > -1.5 && p.h <= 0.6 && point_surf(p) <= SHELTER && point_slope(p) <= 0.05 do return 3
		}
	}
	// Rows 4-6 all require Beach (p.laid) > 0.3.
	if p.laid > 0.3 {
		sk := (land_at(land.supply, land.n, p.x, p.z) - CARRY*point_surf(p)) if p.cell != LAND_CELL else sand_kept(p.x, p.z)
		if sk > 0 do return 4
		if point_surf(p) > 0.25 do return 5
		return 6
	}
	// Row 7: washed rock (surf <= 1 everywhere, so 1 + 8*surf <= 9).
	if p.h > -1.5 && p.h < 9 {
		if .Surf in p.cached || grid_gt(land.surf, p, 0.1) {
			surf := point_surf(p)
			if surf > 0.1 && 1 + 8*surf - p.h > 0 do return 7
		}
	}
	// Row 8: lake bed.
	if !no_slide && in_slide(p.x, p.z) {
		if l := lake_near(p.x, p.z); l != nil && l.level > p.h do return 8
	}
	// Row 9: loose rock.
	if p.fallen > 0 do return 9
	// Row 10: bare rock. p.vary is strictly in [-1.7, 1.7], so SOIL_HOLDS + 0.15*vary is in [1.045, 1.555].
	if p.steep > 1.555 do return 10
	if p.steep > 1.045 && p.steep - (SOIL_HOLDS + 0.15*point_vary(p)) > 0 do return 10
	// Row 11: sea floor.
	if p.h <= 0.5 do return 11
	// Row 12: bare scar.
	if !no_slide && in_slide(p.x, p.z) && region.features[landslide.feature].age <= 1e4 {
		if s := grid_at(land.slid, p); s < -0.5 && grid_le(land.soil, p, 0.15) do return 12
	}
	// Row 13: trail.
	if !no_trails && p.cell <= 2 && trail_near(p.x, p.z) - 0.5*f32(p.cell - 1) <= 0.75 do return 13
	return len(SURFACES) - 1
}

surface_row :: proc(p: ^Point) -> int {
	return surface_row_fast(p, false, false, false)
}

// What the ground is at a point, what covers it, and the plant community growing there, if
// soil holds.
surface_at_core :: proc(x, z, cell: f64, hints: Ground_Hints, uniform_com: i16, com_nc: ^[2][2]Noise_Cache = nil, at: ^Point = nil) -> (g: Ground, m: Mat, plants: Maybe(Community_Kind)) {
	p := Point{x = x, z = z, cell = cell}
	p.g = ground_core(x, z, cell, hints, &p)
	defer if at != nil do at^ = p
	row := surface_row_fast(&p, hints.no_fans, hints.no_trails, hints.no_slide)
	m = SURFACES[row].brings
	if row == len(SURFACES) - 1 {
		k := Community_Kind(uniform_com) if uniform_com >= 0 else community_kind_cached(x, z, cell, com_nc)
		m, plants = COMMUNITIES[k].cover, k
	}
	rl := rock_level(cell)
	if m == .Air do m = p.cover if p.cover != .Air else block_rock(p.h - 0.5, p.under, rl)
	if m == .Sand || m == .Shingle {
		// Waves mix a narrow dike's grains into those of the beds it
		// cuts. Its outline shows in bare rock but not through the sand.
		source := p.under
		if source.narrow do source.roof = NO_ROOF
		m = shore_of(m, rock_in(p.h - p.laid - 0.5, source, rl))
	}
	if m == .Gravel && len(land.pebble) > 0 do if k := land.pebble[land_cell(x, z)]; k != .Air do m = FORMS[k].gravel   // of the rock upstream
	return p.g, m, plants
}

surface_at :: proc(x, z, cell: f64, at: ^Point = nil) -> (g: Ground, m: Mat, plants: Maybe(Community_Kind)) {
	return surface_at_core(x, z, cell, {}, -1, nil, at)
}

// ---- what the engine asks for -------------------------------------------------------------

// Whether a chunk of columns wider than COARSE lies wholly outside every island's region, in the open
// sea between them: under the sea such columns have no faces (mesh_columns), so nothing need be
// worked out for it.
open_sea :: proc(key: Key) -> bool {
	s := f64(i32(1) << u32(key.level))
	if s <= COARSE do return false
	lo := [2]f64{f64(key.x), f64(key.z)}*CHUNK*s
	for &f in formed {
		o, h := [2]f64{f64(f.island.origin.x), f64(f.island.origin.y)}, f.island.size/2
		if lo.x < o.x + h && lo.x + CHUNK*s > o.x - h && lo.y < o.y + h && lo.y + CHUNK*s > o.y - h do return false
	}
	return true
}

// Check a chunk's world-space column-centre AABB against all islands once at chunk entry.
// Returns whole_island != nil when every column lies inside one island, or any_island == false
// when every column lies in the open sea.
chunk_island :: proc(wx_min, wz_min, wx_max, wz_max: f64) -> (whole: ^Formed, any_hit: bool) {
	overlaps := 0
	for &f in formed {
		ox, oz, h := f64(f.island.origin.x), f64(f.island.origin.y), f.island.size/2
		if wx_max >= ox - h && wx_min < ox + h && wz_max >= oz - h && wz_min < oz + h {
			any_hit = true
			overlaps += 1
			if wx_min >= ox - h && wx_max < ox + h && wz_min >= oz - h && wz_max < oz + h {
				whole = &f
			}
		}
	}
	if overlaps != 1 do whole = nil
	return
}

// Exact bit-for-bit separable batch evaluation of land_at(v, n, x, z) across a chunk's P×P grid.
// Because horizontal cubic rows depend only on (x, grid_row), evaluating each touched grid row once
// and reusing horizontal cubic coefficients across runs of identical iu cuts cubic work by 4x-22x.
grid_sample_chunk :: proc(v: []f32, n: int, cx, cz: i32, cell, ox, oz: f64, out: ^[P*P]f32) {
	cubic_slope :: #force_inline proc "contextless" (a, b: f32) -> f32 {
		if a*b <= 0 do return 0
		return math.sign(a)*min(abs(a), abs(b), 0.25*abs(a + b))*2
	}
	cubic_eval :: #force_inline proc "contextless" (p: [4]f32, t: f32) -> f32 {
		s0, s1, s2 := p[1] - p[0], p[2] - p[1], p[3] - p[2]
		m1, m2 := cubic_slope(s0, s1), cubic_slope(s1, s2)
		return p[1] + t*(m1 + t*(3*s1 - 2*m1 - m2 + t*(m1 + m2 - 2*s1)))
	}
	d := region.size/f64(n)
	half := region.size/2
	iu_arr, iw_arr: [P]int
	tu_arr, tw_arr: [P]f32
	for i in 0..<i32(P) {
		x := (f64(cx*CHUNK + i - 1) + 0.5)*cell - ox
		u := (x + half)/d - 0.5
		fu := math.floor(u)
		iu_arr[i], tu_arr[i] = int(fu), f32(u - fu)
	}
	for j in 0..<i32(P) {
		z := (f64(cz*CHUNK + j - 1) + 0.5)*cell - oz
		w := (z + half)/d - 0.5
		fw := math.floor(w)
		iw_arr[j], tw_arr[j] = int(fw), f32(w - fw)
	}
	r_lo := clamp(iw_arr[0] - 1, 0, n - 1)
	r_hi := clamp(iw_arr[P - 1] + 2, 0, n - 1)
	span := r_hi - r_lo + 1
	if span <= 48 {
		hrows: [48][P]f32
		for r in r_lo..=r_hi {
			row := v[r*n:]
			dst := &hrows[r - r_lo]
			last_iu := min(int)
			a0, a1, a2, a3: f32
			for i in 0..<P {
				iu := iu_arr[i]
				if iu != last_iu {
					last_iu = iu
					p0 := row[clamp(iu - 1, 0, n - 1)]
					p1 := row[clamp(iu, 0, n - 1)]
					p2 := row[clamp(iu + 1, 0, n - 1)]
					p3 := row[clamp(iu + 2, 0, n - 1)]
					s0, s1, s2 := p1 - p0, p2 - p1, p3 - p2
					m1, m2 := cubic_slope(s0, s1), cubic_slope(s1, s2)
					a0, a1, a2, a3 = p1, m1, 3*s1 - 2*m1 - m2, m1 + m2 - 2*s1
				}
				t := tu_arr[i]
				dst[i] = a0 + t*(a1 + t*(a2 + t*a3))
			}
		}
		for j in 0..<P {
			iw, tw := iw_arr[j], tw_arr[j]
			r0 := &hrows[clamp(iw - 1, 0, n - 1) - r_lo]
			r1 := &hrows[clamp(iw, 0, n - 1) - r_lo]
			r2 := &hrows[clamp(iw + 1, 0, n - 1) - r_lo]
			r3 := &hrows[clamp(iw + 2, 0, n - 1) - r_lo]
			base := j*P
			for i in 0..<P {
				out[base + i] = cubic_eval({r0[i], r1[i], r2[i], r3[i]}, tw)
			}
		}
		return
	}
	// Coarse level sampling a finer grid (e.g. land.slope at level >= 5).
	for j in 0..<P {
		iw, tw := iw_arr[j], tw_arr[j]
		r0 := clamp(iw - 1, 0, n - 1)*n
		r1 := clamp(iw, 0, n - 1)*n
		r2 := clamp(iw + 1, 0, n - 1)*n
		r3 := clamp(iw + 2, 0, n - 1)*n
		base := j*P
		for i in 0..<P {
			iu, tu := iu_arr[i], tu_arr[i]
			c0, c1, c2, c3 := clamp(iu - 1, 0, n - 1), clamp(iu, 0, n - 1), clamp(iu + 1, 0, n - 1), clamp(iu + 2, 0, n - 1)
			rows := [4]f32{
				cubic_eval({v[r0 + c0], v[r0 + c1], v[r0 + c2], v[r0 + c3]}, tu),
				cubic_eval({v[r1 + c0], v[r1 + c1], v[r1 + c2], v[r1 + c3]}, tu),
				cubic_eval({v[r2 + c0], v[r2 + c1], v[r2 + c2], v[r2 + c3]}, tu),
				cubic_eval({v[r3 + c0], v[r3 + c1], v[r3 + c2], v[r3 + c3]}, tu),
			}
			out[base + i] = cubic_eval(rows, tw)
		}
	}
}

// The ground under a chunk at a level of detail. Beyond the nearest level, single trees are
// crowns hung over the ground on their trunks while cells are small enough to show them, then
// a canopy that is part of the columns. Each column is the island's whose region holds it, or
// the open sea's, whose floor lies level with every region's rim.
gen_columns :: proc(level, cx, cz: i32, c: ^Columns, flood: f32 = 0) {
	s := i32(1) << u32(level)
	cell := f64(s)
	if level == 0 do c.forest = new([P*P]Forest_Floor, context.temp_allocator)

	wx_min := (f64(cx*CHUNK - 1) + 0.5)*cell
	wz_min := (f64(cz*CHUNK - 1) + 0.5)*cell
	wx_max := (f64(cx*CHUNK + P - 2) + 0.5)*cell
	wz_max := (f64(cz*CHUNK + P - 2) + 0.5)*cell
	whole, any_island := chunk_island(wx_min, wz_min, wx_max, wz_max)

	// Wholly open sea: fill directly in O(P*P) without per-column bind_at or surface_at.
	if !any_island {
		for k in 0..<P*P {
			c.water[k], c.mat[k], c.top[k], c.ground[k] = SEA_SURFACE, .Sand, SEA_BED, SEA_BED
		}
		for j in 1..<P - 1 do for i in 1..<P - 1 do c.slope[j*P + i] = {128, 128}
		c.lo, c.hi = SEA_BED, SEA_BED
		return
	}

	heights: [P*P]f32
	if whole != nil {
		if whole != here do bind(whole)
		ox, oz := f64(region.origin.x), f64(region.origin.y)
		x_min, z_min := wx_min - ox, wz_min - oz
		x_max, z_max := wx_max - ox, wz_max - oz

		land_lvl := land_level(cell)
		chunk_z, chunk_slope: [P*P]f32
		grid_sample_chunk(land.z[land_lvl], land.n >> uint(land_lvl), cx, cz, cell, ox, oz, &chunk_z)
		grid_sample_chunk(land.slope, land.n, cx, cz, cell, ox, oz, &chunk_slope)

		max_chunk_z := chunk_z[0]
		for k in 1..<P*P do max_chunk_z = max(max_chunk_z, chunk_z[k])

		prev_cull := rock_cull_begin(x_min, z_min, x_max, z_max, cell)
		defer rock_cull_end(prev_cull)

		prev_riv := chunk_rivers_begin(x_min, z_min, x_max, z_max, cell, max_chunk_z + 50)
		defer chunk_rivers_end(prev_riv)

		// Chunk-level culling of hollows, stacks, landslide, shore surf, fans, marsh, trails, and uniform communities.
		has_hollows := false
		if s <= 8 {
			pad := f64(s)
			for h in hollows {
				if x_max + pad >= f64(h.x0) && x_min - pad <= f64(h.x0 + h.w) && z_max + pad >= f64(h.z0) && z_min - pad <= f64(h.z0 + h.w) {
					has_hollows = true
					break
				}
			}
		}
		has_pillars := false
		if s <= COARSE {
			for pl in pillars {
				reach := f64(pl.r*pl.long*2 + 8)
				if x_max >= pl.at.x - reach && x_min <= pl.at.x + reach && z_max >= pl.at.y - reach && z_min <= pl.at.y + reach {
					has_pillars = true
					break
				}
			}
		}
		has_slide := x_max > landslide.box[0] && x_min < landslide.box[2] && z_max > landslide.box[1] && z_min < landslide.box[3]

		no_trails := true
		if s <= 2 && len(trails.segments) > 0 && len(trails.buckets) > 0 {
			rim := region.size/2
			if x_max >= -rim && z_max >= -rim {
				tbx0 := clamp(int(max(x_min + rim, 0))/BUCKET, 0, rivers.side - 1)
				tbx1 := clamp(int(max(x_max + rim, 0))/BUCKET, 0, rivers.side - 1)
				tbz0 := clamp(int(max(z_min + rim, 0))/BUCKET, 0, rivers.side - 1)
				tbz1 := clamp(int(max(z_max + rim, 0))/BUCKET, 0, rivers.side - 1)
				check_trails: for bz in tbz0..=tbz1 do for bx in tbx0..=tbx1 {
					if len(trails.buckets[bz*rivers.side + bx]) > 0 {
						no_trails = false
						break check_trails
					}
				}
			}
		}

		no_surf := false
		no_fans := false
		no_marsh := s > 2 || len(land.community) == 0
		uniform_com := i16(-1)
		if level <= 4 {
			n := land.n
			half := region.size/2
			ix0 := clamp(int(math.floor((x_min + half)/LAND_CELL - 0.5)), 0, n - 1)
			ix1 := clamp(int(math.floor((x_max + half)/LAND_CELL - 0.5)) + 1, 0, n - 1)
			iz0 := clamp(int(math.floor((z_min + half)/LAND_CELL - 0.5)), 0, n - 1)
			iz1 := clamp(int(math.floor((z_max + half)/LAND_CELL - 0.5)) + 1, 0, n - 1)
			any_surf := false
			any_fan := false
			any_marsh := false
			for iz in iz0..=iz1 {
				row := iz*n
				for ix in ix0..=ix1 {
					idx := row + ix
					if land.surf[idx] > 0 do any_surf = true
					if land.mouth[idx] != 0 do any_fan = true
					if !no_marsh {
						cv := land.community[idx]
						if cv != 255 && Community_Kind(cv) in POOL_COMMUNITIES do any_marsh = true
					}
				}
			}
			no_surf = !any_surf
			no_fans = !any_fan
			if !no_marsh do no_marsh = !any_marsh

			cx0 := clamp(int((x_min - 24 + half)/LAND_CELL), 0, n - 1)
			cx1 := clamp(int((x_max + 24 + half)/LAND_CELL), 0, n - 1)
			cz0 := clamp(int((z_min - 24 + half)/LAND_CELL), 0, n - 1)
			cz1 := clamp(int((z_max + 24 + half)/LAND_CELL), 0, n - 1)
			k0 := land.community[cz0*n + cx0]
			if k0 != 255 {
				same := true
				check_com: for iz in cz0..=cz1 {
					row := iz*n
					for ix in cx0..=cx1 do if land.community[row + ix] != k0 {
						same = false
						break check_com
					}
				}
				if same do uniform_com = i16(k0)
			}
		}

		fold_nc: [2]Noise_Cache
		cover_nc: [2]Noise_Cache
		hill_nc: [3]Noise_Cache
		com_nc: [2][2]Noise_Cache
		noise_cache_init(&fold_nc[0]); noise_cache_init(&fold_nc[1])
		if rocks.cover != nil { noise_cache_init(&cover_nc[0]); noise_cache_init(&cover_nc[1]) }
		noise_cache_init(&hill_nc[0]); noise_cache_init(&hill_nc[1]); noise_cache_init(&hill_nc[2])
		if uniform_com < 0 {
			noise_cache_init(&com_nc[0][0]); noise_cache_init(&com_nc[0][1])
			noise_cache_init(&com_nc[1][0]); noise_cache_init(&com_nc[1][1])
		}

		base_hints := Ground_Hints{
			has_samples = true,
			no_surf     = no_surf,
			no_slide    = !has_slide,
			no_pillars  = !has_pillars,
			no_fans     = no_fans,
			no_marsh    = no_marsh,
			no_trails   = no_trails,
			fold_nc     = &fold_nc,
			cover_nc    = &cover_nc if rocks.cover != nil else nil,
			hill_nc     = &hill_nc,
		}
		canopy_gt: Gap_Table
		if s >= 8 do canopy_gt = gap_table_make(x_min, z_min, x_max, z_max)
		last_age := f32(-1)
		last_spacing, last_tall, last_old: f32
		for j in 0..<i32(P) {
			z := (f64(cz*CHUNK + j - 1) + 0.5)*cell - oz
			row_k := j*P
			for i in 0..<i32(P) {
				x := (f64(cx*CHUNK + i - 1) + 0.5)*cell - ox
				k := row_k + i
				hints := base_hints
				hints.base_z = chunk_z[k]
				hints.raw_slope = chunk_slope[k]
				g, m, plants := surface_at_core(x, z, cell, hints, uniform_com, &com_nc if uniform_com < 0 else nil)
				heights[k], c.water[k], c.under[k], c.mat[k], c.floor[k] = g.h, g.water, g.under, m, m
				if s == 1 {
					c.former[k], c.still[k] = g.former, g.still
					// Only a normally wet river column supplies high water. The
					// local solver moves it onto banks and into old channels.
					if flood > 0 && g.water > 0 && g.water > math.round(g.h) do c.water[k] += flood*g.rise
					c.forest[k].height = g.h
					c.forest[k].slope = chunk_slope[k]
					c.forest[k].land_z = chunk_z[k]
					c.forest[k].has_grid = true
					if com, ok := plants.?; ok do c.forest[k].community = 1 + u8(com)
				}
				c.top[k] = i32(math.round(heights[k]))
				if heights[k] < SEA_SURFACE do c.top[k] = min(c.top[k], SEA_LEVEL - 1)   // what the land says is under the sea is drawn under it: a shoal is a shallow, not a raft of sand
				c.ground[k] = c.top[k]
				if has_hollows {
					c.hollow[k] = hollow_at(x, z, cell, &c.stage[k])
				}
				// The canopy: a cell is the leaf of a tree its community would grow, raised to about
				// the height of that tree's crown.
				if com, ok := plants.?; ok && s >= 8 {
					rx, _ := fast_floor_i32(x/cell)
					rz, _ := fast_floor_i32(z/cell)
					r := hash(rx, rz, seed + 160 + u32(level))
					at := dithered(x, z, r)
					if land.community[at] != 255 do com = Community_Kind(land.community[at])
					age := land.age[at]
					if age != last_age {
						last_age = age
						last_spacing, last_tall, last_old = stand(age)
					}
					spacing, tall, old := last_spacing, last_tall, last_old
					gap, ago, _, _ := gap_check_table(&canopy_gt, x, z, old, age)
					if gap do tall *= 1 - math.exp(-ago/STANDS.grows)
					if (!gap || ago > 26) && f32(r & 0xFFFF)/65536 < cover(com, at, spacing) {
						sp := SPECIES[pick_species(com, at, f32((r >> 16) & 0xFF)/256)]
						c.top[k] += i32(f32(sp.height[0] + i32((r >> 24) % u32(sp.height[1] - sp.height[0] + 1)))*tall) - 1
						c.mat[k] = sp.leaf
					}
				}
			}
		}
	} else {
		// Rare chunk straddling an island boundary: bind column by column.
		for j in 0..<i32(P) {
			for i in 0..<i32(P) {
				ix, iz := cx*CHUNK + i - 1, cz*CHUNK + j - 1   // cell coordinates at this level, in the world
				k := j*P + i
				if !bind_at((f64(ix) + 0.5)*cell, (f64(iz) + 0.5)*cell) {
					heights[k], c.water[k], c.mat[k], c.top[k], c.ground[k] = SEA_BED, SEA_SURFACE, .Sand, SEA_BED, SEA_BED
					continue
				}
				x, z := (f64(ix) + 0.5)*cell - f64(region.origin.x), (f64(iz) + 0.5)*cell - f64(region.origin.y)
				p: Point
				g, m, plants := surface_at(x, z, cell, &p)
				heights[k], c.water[k], c.under[k], c.mat[k], c.floor[k] = g.h, g.water, g.under, m, m
				if s == 1 {
					c.former[k], c.still[k] = g.former, g.still
					if flood > 0 && g.water > 0 && g.water > math.round(g.h) do c.water[k] += flood*g.rise
					c.forest[k].height = g.h
					if .Slope in p.cached && .Land_Z in p.cached {
						c.forest[k].slope, c.forest[k].land_z, c.forest[k].has_grid = p.slope_val, p.land_z_val, true
					}
					if com, ok := plants.?; ok do c.forest[k].community = 1 + u8(com)
				}
				c.top[k] = i32(math.round(heights[k]))
				if heights[k] < SEA_SURFACE do c.top[k] = min(c.top[k], SEA_LEVEL - 1)
				c.ground[k] = c.top[k]
				if s <= 8 {
					c.hollow[k] = hollow_at(x, z, cell, &c.stage[k])
				}
				if com, ok := plants.?; ok && s >= 8 {
					r := hash(i32(math.floor(x/cell)), i32(math.floor(z/cell)), seed + 160 + u32(level))
					at := dithered(x, z, r)
					if land.community[at] != 255 do com = Community_Kind(land.community[at])
					spacing, tall, old := stand(land.age[at])
					gap, ago, _, _ := gap_check(x, z, old, land.age[at])
					if gap do tall *= 1 - math.exp(-ago/STANDS.grows)
					if (!gap || ago > 26) && f32(r & 0xFFFF)/65536 < cover(com, at, spacing) {
						sp := SPECIES[pick_species(com, at, f32((r >> 16) & 0xFF)/256)]
						c.top[k] += i32(f32(sp.height[0] + i32((r >> 24) % u32(sp.height[1] - sp.height[0] + 1)))*tall) - 1
						c.mat[k] = sp.leaf
					}
				}
			}
		}
	}
	// The slope of the ground before it was cut into blocks. Light uses it so that a
	// hillside shades as a hillside and not only as a staircase. Crowns keep zero.
	inv_2s := 1/f32(2*s)
	for j in 1..<P - 1 {
		for i in 1..<P - 1 {
			k := j*P + i
			if c.top[k] > c.ground[k] do continue
			gx := (heights[k + 1] - heights[k - 1])*inv_2s
			gz := (heights[k + P] - heights[k - P])*inv_2s
			inv := 127/math.sqrt(gx*gx + gz*gz + 1)
			c.slope[k] = {u8(128 - gx*inv), u8(128 - gz*inv)}
		}
	}
	if level == 1 || level == 2 {
		bound_mid := whole != nil || bind_at(f64((cx*CHUNK + CHUNK/2)*s), f64((cz*CHUNK + CHUNK/2)*s))
		if bound_mid {   // the trees of the island under the chunk's middle
			trees := make([dynamic]Tree, context.temp_allocator)
			x0, z0 := (cx*CHUNK - 1)*s - region.origin.x, (cz*CHUNK - 1)*s - region.origin.y
			mf := Tree_Form.Between if level == 1 else Tree_Form.Canopy
			trees_in(x0 - TREE_REACH, z0 - TREE_REACH, x0 + P*s + TREE_REACH, z0 + P*s + TREE_REACH, &trees, false, nil, 0, 0, mf)
			for t in trees {
				if t.form > mf do continue   // past half a kilometre only the canopy trees: the ones between them are smaller than a cell there
				mid := crown_at(t)
				for j in max((t.z - TREE_REACH - z0)/s, 0)..=min((t.z + TREE_REACH - z0)/s, P - 1) {
					for i in max((t.x - TREE_REACH - x0)/s, 0)..=min((t.x + TREE_REACH - x0)/s, P - 1) {
						dx := f32(x0 + i*s) + f32(s)/2 - mid.x
						dz := f32(z0 + j*s) + f32(s)/2 - mid.y
						k := j*P + i
						lo, hi := envelope(t, math.sqrt(dx*dx + dz*dz))
						under, over := max(t.base + i32(math.round(lo)), c.ground[k]), t.base + i32(math.round(hi))
						if over <= under do continue
						if c.crown[k][1] > c.crown[k][0] do under, over = min(under, c.crown[k][0]), max(over, c.crown[k][1])
						c.crown[k], c.kind[k] = {under, over}, t.kind
					}
				}
				// The trunk's own cell always carries crown, so a small tree is never lost between cells.
				if i, j := (t.x - x0)/s, (t.z - z0)/s; t.x >= x0 && t.z >= z0 && i < P && j < P {
					k := j*P + i
					c.stem[k], c.kind[k] = u8(1 + (t.x - x0 - i*s) + 4*(t.z - z0 - j*s)), t.kind
					if lo, hi := envelope(t, 0); c.crown[k][1] <= c.crown[k][0] do c.crown[k] = {max(t.base + i32(math.round(lo)), c.ground[k]), t.base + i32(math.round(hi))}
				}
			}
		}
	}
	c.lo, c.hi = max(i32), min(i32)
	for k in 0..<P*P {
		c.lo = min(c.lo, c.ground[k], c.hollow[k][0] if c.hollow[k][1] > c.hollow[k][0] else max(i32))
		c.hi = max(c.hi, c.top[k], c.crown[k][1] if c.crown[k][1] > c.crown[k][0] else c.top[k])   // a column with no crown has {0, 0}, which over the sea is no top
	}
}

// The block at a depth below the surface of a column, where `bed` is the rock at that
// height. Bare rock is rock all the way down, so a face and a hole show the same beds. Under a
// plant cover lie `deep` blocks of the soil, counting the cover, and some may be stones, then,
// where the rock was read from the island's setting, BROKEN blocks of the rock broken in place.
BROKEN :: 2

// The faults displace only the lower stack. Their crushed cores stop
// where the younger cover was laid on the worn surface.
block_rock :: #force_inline proc(y: f32, u: Under, level: int) -> Mat {
	m := rock_in(y, u, level)
	if u.crush && y < u.cover do if b := FORMS[m].broken; b != .Air do return b
	return m
}

block_below :: #force_inline proc(surface: Mat, depth: i32, bed: Mat, soil: ^Soil, deep: i32, stone: bool) -> Mat {
	if is(surface, COVERS) {
		if depth == 0 do return surface
		if depth >= deep + BROKEN || depth >= deep && !rocks.full do return bed
		if depth >= deep do return FORMS[bed].broken if FORMS[bed].broken != .Air else bed
		if stone && MATERIALS[bed].loose != .Air do return MATERIALS[bed].loose
		return soil.top if depth == 1 else soil.foot if depth == deep - 1 && deep > 2 else soil.sub
	}
	#partial switch surface {
	case .Sand, .Silt, .Black_Sand, .Shingle, .Black_Shingle: return surface if depth < 4 else bed
	case .Snow:  return .Snow if depth < 2 else bed
	}
	if is(surface, PEBBLES) do return surface if depth < 2 else bed
	if is(surface, RUBBLE) do return surface if depth < 5 else bed   // loose rock lies on the bed
	return bed
}

// The blocks of a nearest-level chunk and its border, in layers from y_base up. `lo` and
// `hi` widen the vertical range, for edits that reach outside the generated ground. They are
// the island's under the chunk's middle, which stays bound for meshing; a column of the open sea
// is sand to the bottom.
gen_volume :: proc(cx, cz: i32, c: ^Columns, lo, hi: i32) -> (blocks: []Mat, y_base, h: i32) {
	wx_min, wz_min := f64(cx*CHUNK - 1) + 0.5, f64(cz*CHUNK - 1) + 0.5
	wx_max, wz_max := f64(cx*CHUNK + P - 2) + 0.5, f64(cz*CHUNK + P - 2) + 0.5
	whole, _ := chunk_island(wx_min, wz_min, wx_max, wz_max)

	sea: bool
	if whole != nil {
		if whole != here do bind(whole)
		sea = false
	} else {
		sea = !bind_at(f64(cx*CHUNK + CHUNK/2), f64(cz*CHUNK + CHUNK/2))
	}

	y_base = min(lo, c.lo) - 4   // room below for the rim faces and corner light
	if sea {
		top := max(hi, c.hi)
		h = top - y_base + 1
		blocks = make([]Mat, P*P*int(h))
		for z in 0..<P {
			row_k := z*P
			row_max := y_base
			for x in 0..<P do row_max = max(row_max, c.top[row_k + x])
			for y in y_base..<row_max {
				dst := blocks[int(y - y_base)*P*P + row_k:]
				for x in 0..<P do if y < c.top[row_k + x] do dst[x] = .Sand
			}
		}
		return
	}

	trees := make([dynamic]Tree, context.temp_allocator)
	x0, z0 := cx*CHUNK - 1 - region.origin.x, cz*CHUNK - 1 - region.origin.y
	trees_in(x0 - TREE_REACH, z0 - TREE_REACH, x0 + P + TREE_REACH, z0 + P + TREE_REACH, &trees, true, c if whole != nil else nil, x0, z0)
	top := max(hi, c.hi)
	for t in trees do top = max(top, t.base + t.height + 1)

	h = top - y_base + 1
	blocks = make([]Mat, P*P*int(h))

	x_min, z_min := f64(x0) + 0.5, f64(z0) + 0.5
	x_max, z_max := f64(x0 + P - 1) + 0.5, f64(z0 + P - 1) + 0.5
	has_slide := x_max > landslide.box[0] && x_min < landslide.box[2] && z_max > landslide.box[1] && z_min < landslide.box[3]

	// Pre-sample land.soil across the chunk once when wholly inside one island and above sea floor.
	chunk_soil: [P*P]f32
	has_chunk_soil := false
	if whole != nil && c.hi > 0 {
		grid_sample_chunk(land.soil, land.n, cx, cz, 1, f64(region.origin.x), f64(region.origin.y), &chunk_soil)
		has_chunk_soil = true
	}

	Col_Meta :: struct {
		soil:     ^Soil,
		deep:     i32,
		debris:   f32,
		cap_deep: i32,   // non-cover surface thickness (Sand/Silt: 4, Snow/Pebbles: 2, Rubble: 5, else 0)
		is_sea:   bool,
		is_cover: bool,
	}
	meta: [P*P]Col_Meta
	has_hollow := false
	has_debris := false
	full_rock := rocks.full
	broken_depth := i32(BROKEN) if full_rock else 0

	for k in 0..<P*P {
		if c.hollow[k][1] > c.hollow[k][0] do has_hollow = true
		x, z := x0 + i32(k%P), z0 + i32(k/P)
		if whole == nil && island_at(f64(x + region.origin.x) + 0.5, f64(z + region.origin.y) + 0.5) == nil {
			meta[k].is_sea = true
			continue
		}
		mat := c.mat[k]
		if is(mat, COVERS) {
			px, pz := f64(x) + 0.5, f64(z) + 0.5
			lc := land_cell(px, pz)
			p := Point{x = px, z = pz, cell = 1, land_c = lc, cached = {.Cell}}
			p.former = c.former[k]
			if c.forest != nil && c.forest[k].has_grid {
				p.slope_val, p.land_z_val = c.forest[k].slope, c.forest[k].land_z
				p.cached += {.Slope, .Land_Z}
			}
			row := soil_row(&p)
			depth: f32
			if row == 0 do depth = 2
			else if row == 1 do depth = land.hydro[lc].peat
			else do depth = chunk_soil[k] if has_chunk_soil else land_at(land.soil, land.n, p.x, p.z)
			meta[k].soil = &SOILS[row]
			meta[k].deep = 1 + i32(math.ceil(depth))
			meta[k].is_cover = true
		} else {
			meta[k].soil = &SOILS[0]
			#partial switch mat {
			case .Sand, .Silt, .Black_Sand, .Shingle, .Black_Shingle: meta[k].cap_deep = 4
			case .Snow:                                               meta[k].cap_deep = 2
			case:
				if is(mat, PEBBLES) do meta[k].cap_deep = 2
				else if is(mat, RUBBLE) do meta[k].cap_deep = 5
			}
		}
		if has_slide {
			deb := slid_at(f64(x) + 0.5, f64(z) + 0.5)
			if deb > 0 {
				meta[k].debris = deb
				has_debris = true
			}
		}
	}

	// Fill one z-row (34 columns) at a time in y-major order: working set stays < 2 KB in L1 cache
	// while every write sweep is a contiguous 68-byte burst along x.
	for lz in 0..<P {
		row_k := lz*P
		wz := z0 + i32(lz)
		row_max := y_base
		for lx in 0..<P do row_max = max(row_max, c.top[row_k + lx])
		for y in y_base..<row_max {
			fy := f32(y) + 0.5
			dst := blocks[int(y - y_base)*P*P + row_k:]
			for lx in 0..<P {
				k := row_k + lx
				t := c.top[k]
				if y >= t do continue
				cm := meta[k]
				if cm.is_sea {
					dst[lx] = .Sand
					continue
				}
				depth := t - 1 - y
				mat := c.mat[k]
				if !cm.is_cover {
					if depth < cm.cap_deep {
						dst[lx] = mat
					} else if has_debris && f32(t - y) <= cm.debris {
						dst[lx] = landslide.rock if mat == landslide.rock && t - y <= 6 else MATERIALS[landslide.rock].loose
					} else {
						dst[lx] = block_rock(fy, c.under[k], 0)
					}
					continue
				}
				// Plant-covered column:
				if depth == 0 {
					dst[lx] = mat
					continue
				}
				deep := cm.deep
				if depth >= deep + broken_depth {
					if has_debris && f32(t - y) <= cm.debris {
						dst[lx] = landslide.rock if mat == landslide.rock && t - y <= 6 else MATERIALS[landslide.rock].loose
					} else {
						dst[lx] = block_rock(fy, c.under[k], 0)
					}
					continue
				}
				soil := cm.soil
				if depth >= deep {
					bed := (landslide.rock if mat == landslide.rock && t - y <= 6 else MATERIALS[landslide.rock].loose) if has_debris && f32(t - y) <= cm.debris else block_rock(fy, c.under[k], 0)
					b := FORMS[bed].broken if FORMS[bed].broken != .Air else bed
					dst[lx] = b   // broken rock is never Sand or Shingle, so shore_of is a no-op
					continue
				}
				// Soil layer (1 <= depth < deep): only evaluate stone hash when soil.stones > 0.
				stone := soil.stones > 0 && hash01(x0 + i32(lx) + y*131, wz, seed + 190) < soil.stones
				if stone {
					bed := (landslide.rock if mat == landslide.rock && t - y <= 6 else MATERIALS[landslide.rock].loose) if has_debris && f32(t - y) <= cm.debris else block_rock(fy, c.under[k], 0)
					if loose := MATERIALS[bed].loose; loose != .Air {
						dst[lx] = loose
						continue
					}
					b := soil.top if depth == 1 else soil.foot if depth == deep - 1 && deep > 2 else soil.sub
					dst[lx] = shore_of(b, bed)
				} else {
					b := soil.top if depth == 1 else soil.foot if depth == deep - 1 && deep > 2 else soil.sub
					if b == .Sand || b == .Shingle {
						bed := (landslide.rock if mat == landslide.rock && t - y <= 6 else MATERIALS[landslide.rock].loose) if has_debris && f32(t - y) <= cm.debris else block_rock(fy, c.under[k], 0)
						dst[lx] = shore_of(b, bed)
					} else {
						dst[lx] = b
					}
				}
			}
		}
	}

	if has_hollow {
		for k in 0..<P*P {
			if span := c.hollow[k]; span[1] > span[0] {
				if meta[k].is_sea do continue
				t := c.top[k]
				for y in span[0]..<min(span[1], t) do blocks[k + int(y - y_base)*P*P] = .Air
				// Fragments collect on the floor of a collapsed roof.
				x, z := x0 + i32(k%P), z0 + i32(k/P)
				if span[1] >= t && span[0] > y_base && opened_hollow(x, z) {
					m := rock_in(f32(span[0]) - 0.5, c.under[k], 0)
					if loose := MATERIALS[m].loose; loose != .Air do blocks[k + int(span[0] - 1 - y_base)*P*P] = loose
				}
			}
		}
	}

	has_leaves := false
	for t in trees {
		if t.form == .Fallen || t.form == .Stump do fallen_blocks(blocks, t, {x0, y_base, z0}, c)
		else {
			if t.form != .Dead do has_leaves = true
			grow(blocks, t, {x0, y_base, z0}, c)
		}
	}
	need_riv8 := false
	check_riv8: for z in 1..<P - 1 {
		row_k := z*P
		for x in 1..<P - 1 {
			ff := c.forest[row_k + x]
			if ff.height >= SEA_SURFACE && (!ff.has_grid || ff.slope <= 0.2) {
				need_riv8 = true
				break check_riv8
			}
		}
	}
	prev_riv_vol: Chunk_Rivers
	if need_riv8 do prev_riv_vol = chunk_rivers_begin(x_min, z_min, x_max, z_max, 1, f32(c.hi) + 50, 8.05)
	defer if need_riv8 do chunk_rivers_end(prev_riv_vol)
	chunk_rain: [P*P]f32
	rain_ptr: ^[P*P]f32
	if whole != nil && c.hi >= SEA_LEVEL && len(land.rain) > 0 {
		grid_sample_chunk(land.rain, land.n >> 2, cx, cz, 1, f64(region.origin.x), f64(region.origin.y), &chunk_rain)
		rain_ptr = &chunk_rain
	}
	forest_floor(blocks, c, {x0, y_base, z0}, has_leaves, rain_ptr)
	return
}
