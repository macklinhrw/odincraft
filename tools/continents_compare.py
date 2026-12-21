#!/usr/bin/env python3
"""Measure Odincraft's 1,049 km continents (2048x2048 @ 512 m) against four real Earth regions,
and render side-by-side relief, true-color satellite, 128 km detail crop, and metric curve sheets.

    python3 tools/continents_compare.py <worlds_dir> <data_dir> <out_dir> \\
        [--seeds=7,1,2,3,4] [--before=<prev_out_dir>] [--binary=<path>]

Arguments:
    worlds_dir   Folder containing continent-<seed>-*.bin caches (e.g. build/worlds).
    data_dir     Folder OUTSIDE the repository where real-Earth tiles, resampled DEM/MODIS/satellite
                 grids, and the compiled C hydrology accelerator (libgeom.so) are cached.
    out_dir      Output folder receiving:
                   - measures.csv             (all scalar metrics: 4 Real Earth + each Odincraft seed)
                   - summary.md               (Markdown comparison table with target bands & --before deltas)
                   - metrics.json             (full metrics + curves for --before comparisons)
                   - relief-grid.png          (1,049 km identical hypsometric + NW hillshade + drainage maps)
                   - satellite-vs-natural.png (Esri real satellite true-color vs Odincraft natural maps)
                   - crops-128km.png          (128 km high-detail landform hillshade crops)
                   - curves.png               (6-panel hypsometry, slope, roughness, relief, fractal, land cover)

Real-Earth reference windows (exact 1,048.576 km x 1,048.576 km spherical Lambert Azimuthal
Equal-Area projection, 2048x2048 @ 512 m cells — zero Mercator area distortion):
    1. New Zealand      (-43.0,  171.2)  Southern Alps, Fiordland, Canterbury plains, Otago steppe
    2. Pacific NW       ( 45.8, -120.5)  Cascades arc, Puget Sound, Columbia Gorge & arid Basin
    3. Honshu, Japan    ( 35.8,  137.4)  Japanese Alps, Mt Fuji, Lake Biwa, Seto Inland Sea rias
    4. N. Patagonia     (-41.5,  -71.5)  Chile Trench, fjords, Andes, piedmont lakes, Patagonian steppe

Public data sources (cached strictly in <data_dir>, never inside the repository):
    - AWS Mapzen Terrarium elevation tiles (z=9, ~220-260 m native, 2x2 averaged to 512 m)
    - NASA GIBS MODIS Combined L3 IGBP Land Cover Annual 2020 (z=8, ~500 m native, 17 IGBP classes)
    - Esri World Imagery true-color satellite tiles (z=8, ~450-500 m native)

Binary cache compatibility (continent-<seed>-*.bin):
    Reads v1 (CONTINENT_MAGIC 0x434f4e31, 10 float32 arrays) and automatically adapts to bumped
    magic versions (0x434f4e31..0x434f4e39) with additional float32/uint8 arrays (e.g. wave_exp,
    glacial, aridity) inserted either before `next` or after `province`. Parses `Biome_Kind` names
    dynamically from `src/climate.odin` when present so added biomes classify accurately.

Dependencies: numpy, scipy, Pillow (no matplotlib required). Optional gcc/clang/cc compiles the
embedded Barnes priority-flood + D8 C accelerator into <data_dir>/libgeom.so; falls back
automatically to a pure Python/SciPy hydrology implementation when no C compiler is available.
"""
import argparse
import concurrent.futures
import csv
import ctypes
import glob
import hashlib
import heapq
import json
import math
import os
import platform
import re
import shutil
import statistics
import struct
import subprocess
import sys
import time
import urllib.request

import numpy as np
from PIL import Image, ImageDraw, ImageFont
from scipy import ndimage, signal

N = 2048
CELL_M = 512.0
CELL_KM = CELL_M / 1000.0
CELL_KM2 = CELL_KM * CELL_KM
SIDE_M = N * CELL_M               # 1,048,576 m (exact CONTINENT_SIDE)
R_EARTH = 6371008.8               # WGS84 mean authalic radius, m
REAL_CACHE_VER = "v1"

REGIONS = [
    ("nz",        "New Zealand",   -43.0,  171.2, "REAL NZ: Southern Alps + Plains"),
    ("pnw",       "Pacific NW",     45.8, -120.5, "REAL PNW: Cascades + Gorge/Basin"),
    ("honshu",    "Honshu, Japan",  35.8,  137.4, "REAL Honshu: Japan Alps + Valleys"),
    ("patagonia", "N. Patagonia",  -41.5,  -71.5, "REAL Patagonia: Andes + Lakes"),
]

# Official NASA GIBS MODIS_IGBP_Land_Cover_Type.xml RGB -> IGBP class ID (1..17)
MODIS_RGB_TO_CLASS = {
    (33, 138, 33):   1,   # Evergreen Needleleaf Forests
    (49, 204, 49):   2,   # Evergreen Broadleaf Forests
    (152, 204, 49):  3,   # Deciduous Needleleaf Forests
    (150, 250, 150): 4,   # Deciduous Broadleaf Forests
    (141, 186, 141): 5,   # Mixed Forests
    (186, 141, 141): 6,   # Closed Shrublands
    (245, 222, 179): 7,   # Open Shrublands
    (218, 235, 157): 8,   # Woody Savannas
    (255, 213, 0):   9,   # Savannas
    (240, 185, 103): 10,  # Grasslands
    (71, 131, 181):  11,  # Permanent Wetlands
    (250, 239, 115): 12,  # Croplands
    (255, 0, 0):     13,  # Urban and Built-up Lands
    (153, 147, 86):  14,  # Cropland/Natural Vegetation Mosaics
    (255, 255, 255): 15,  # Permanent Snow and Ice
    (191, 191, 189): 16,  # Barren
    (134, 202, 227): 17,  # Water Bodies
    (100, 100, 100): 0,   # Unclassified
}
MODIS_PALETTE = np.array(list(MODIS_RGB_TO_CLASS.keys()), dtype=np.int32)
MODIS_IDS = np.array(list(MODIS_RGB_TO_CLASS.values()), dtype=np.uint8)

# Fallback v1 Biome_Kind enum list & natural colors (overridden dynamically from src/climate.odin if found)
DEFAULT_BIOME_ENUM = [
    "Ocean", "Lake", "Glacier_Snow", "Alpine_Tundra", "Subalpine_Boreal",
    "Cool_Temperate", "Temperate_Rainforest", "Warm_Temperate", "Subtropical_Forest",
    "Dry_Woodland_Steppe", "Arid_Desert", "Wetland_Alluvial", "Coast_Beach",
]
DEFAULT_BIOME_NATURAL = {
    "Ocean":                (0.10, 0.25, 0.45),
    "Lake":                 (0.12, 0.40, 0.68),
    "Glacier_Snow":         (0.92, 0.94, 0.97),
    "Glacier_Ice":          (0.76, 0.86, 0.94),
    "Alpine_Tundra":        (0.56, 0.54, 0.49),
    "Subalpine_Boreal":     (0.24, 0.36, 0.27),
    "Cool_Temperate":       (0.34, 0.48, 0.26),
    "Temperate_Rainforest": (0.14, 0.36, 0.24),
    "Warm_Temperate":       (0.24, 0.44, 0.21),
    "Subtropical_Forest":   (0.19, 0.41, 0.16),
    "Dry_Woodland_Steppe":  (0.62, 0.56, 0.36),
    "Savanna_Woodland":     (0.58, 0.54, 0.33),
    "Sage_Shrubland":       (0.50, 0.50, 0.38),
    "Temperate_Grassland":  (0.66, 0.58, 0.34),
    "Arid_Desert":          (0.74, 0.64, 0.44),
    "Badlands_Red_Desert":  (0.68, 0.44, 0.30),
    "Wetland_Alluvial":     (0.35, 0.52, 0.29),
    "Delta_Marsh":          (0.36, 0.46, 0.26),
    "Tidal_Mudflat":        (0.42, 0.40, 0.34),
    "Coast_Beach":          (0.72, 0.67, 0.48),
}

# Target pass bands for 5-seed Odincraft median (grounded in Real NZ / PNW / Honshu / Patagonia)
TARGET_BANDS = {
    "land_pct":                  (20.0, 65.0),
    "elev_max_m":                (2800.0, 4600.0),
    "slope_p50_deg":             (2.0, 6.0),
    "slope_p90_deg":             (12.0, 22.0),
    "slope_flat_lt1_pct":        (14.0, 40.0),
    "slope_gentle_1_5_pct":      (28.0, 45.0),
    "slope_steep_gt10_pct":      (13.0, 34.0),
    "slope_steep_gt20_pct":      (2.5, 12.0),
    "slope_p90_over_p50":        (2.7, 8.0),
    "coast2km_h_p90_m":          (115.0, 180.0),
    "relief_2km_p90":            (480.0, 850.0),
    "relief_8km_p90":            (1000.0, 1600.0),
    "dog_05_1km_m":              (30.0, 55.0),
    "dog_1_2km_m":               (40.0, 70.0),
    "hurst_H_1_32km":            (0.12, 0.34),
    "ridge_drop_p90_m":          (55.0, 95.0),
    "valley_incision_8km_p90_m": (780.0, 1300.0),
    "drainage_density_25km2":    (0.125, 0.165),
    "drainage_density_100km2":   (0.058, 0.085),
    "floodplain_pct":            (7.0, 22.0),
    "lake_area_pct_of_land":     (1.1, 3.2),
    "coast_fractal_D_1_32km":    (1.06, 1.26),
    "lc_dense_forest_pct":       (18.0, 60.0),
    "lc_open_nonforest_veg_pct": (25.0, 70.0),
    "sat_green_dominant_pct":    (20.0, 70.0),
}

# ---- Embedded C Accelerator (Barnes Priority-Flood + D8 + HAND + Chamfer Inland) -----------

GEOM_C_SOURCE = r"""
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    float key;
    int32_t idx;
} HeapItem;

typedef struct {
    HeapItem *a;
    int n, cap;
} MinHeap;

static inline void heap_push(MinHeap *h, float key, int32_t idx) {
    if (h->n == h->cap) {
        h->cap = h->cap ? h->cap * 2 : 65536;
        h->a = (HeapItem *)realloc(h->a, (size_t)h->cap * sizeof(HeapItem));
    }
    int i = h->n++;
    while (i > 0) {
        int p = (i - 1) >> 1;
        if (h->a[p].key <= key) break;
        h->a[i] = h->a[p];
        i = p;
    }
    h->a[i].key = key;
    h->a[i].idx = idx;
}

static inline HeapItem heap_pop(MinHeap *h) {
    HeapItem top = h->a[0];
    HeapItem last = h->a[--h->n];
    int i = 0, n = h->n;
    while (1) {
        int l = (i << 1) + 1;
        if (l >= n) break;
        int r = l + 1;
        int best = (r < n && h->a[r].key < h->a[l].key) ? r : l;
        if (last.key <= h->a[best].key) break;
        h->a[i] = h->a[best];
        i = best;
    }
    h->a[i] = last;
    return top;
}

static const int DX8[8] = {1, -1, 0, 0, 1, 1, -1, -1};
static const int DY8[8] = {0, 0, 1, -1, 1, -1, 1, -1};
static const float DIST8[8] = {1.0f, 1.0f, 1.0f, 1.0f, 1.41421356f, 1.41421356f, 1.41421356f, 1.41421356f};
static const int DX4[4] = {1, -1, 0, 0};
static const int DY4[4] = {0, 0, 1, -1};

void run_hydrology(
    int n, float cell_m,
    const float *h,
    uint8_t *ocean,
    float *fill_out,
    int32_t *next_out,
    float *area_km2_out,
    float *hand_25_out,
    float *dist_25_km_out,
    float *hand_100_out,
    float *longest_km_out
) {
    int N = n * n;
    memset(ocean, 0, (size_t)N);

    int32_t *q = (int32_t *)malloc((size_t)N * sizeof(int32_t));
    int qh = 0, qt = 0;
    for (int x = 0; x < n; x++) {
        int c0 = x, c1 = (n - 1) * n + x;
        if (h[c0] <= 0.0f && !ocean[c0]) { ocean[c0] = 1; q[qt++] = c0; }
        if (h[c1] <= 0.0f && !ocean[c1]) { ocean[c1] = 1; q[qt++] = c1; }
    }
    for (int y = 1; y < n - 1; y++) {
        int c0 = y * n, c1 = y * n + (n - 1);
        if (h[c0] <= 0.0f && !ocean[c0]) { ocean[c0] = 1; q[qt++] = c0; }
        if (h[c1] <= 0.0f && !ocean[c1]) { ocean[c1] = 1; q[qt++] = c1; }
    }
    for (int c = 0; c < N; c++) {
        if (h[c] < -200.0f && !ocean[c]) { ocean[c] = 1; q[qt++] = c; }
    }
    while (qh < qt) {
        int c = q[qh++];
        int x = c % n, y = c / n;
        for (int k = 0; k < 4; k++) {
            int nx = x + DX4[k], ny = y + DY4[k];
            if (nx < 0 || ny < 0 || nx >= n || ny >= n) continue;
            int nb = ny * n + nx;
            if (!ocean[nb] && h[nb] <= 0.0f) {
                ocean[nb] = 1;
                q[qt++] = nb;
            }
        }
    }

    uint8_t *seen = (uint8_t *)malloc((size_t)N);
    memcpy(seen, ocean, (size_t)N);
    int32_t *rank = (int32_t *)malloc((size_t)N * sizeof(int32_t));
    int32_t *order = (int32_t *)malloc((size_t)N * sizeof(int32_t));
    int order_n = 0;

    for (int c = 0; c < N; c++) {
        fill_out[c] = h[c];
        next_out[c] = -1;
        rank[c] = -1;
        area_km2_out[c] = 0.0f;
        hand_25_out[c] = -1.0f;
        dist_25_km_out[c] = -1.0f;
        hand_100_out[c] = -1.0f;
        longest_km_out[c] = 0.0f;
    }

    MinHeap heap = {0};
    for (int y = 0; y < n; y++) {
        for (int x = 0; x < n; x++) {
            int c = y * n + x;
            if (ocean[c]) continue;
            int edge = (x == 0 || y == 0 || x == n - 1 || y == n - 1);
            int near_sea = 0;
            for (int k = 0; k < 8; k++) {
                int nx = x + DX8[k], ny = y + DY8[k];
                if (nx >= 0 && ny >= 0 && nx < n && ny < n && ocean[ny * n + nx]) {
                    near_sea = 1;
                    break;
                }
            }
            if (edge || near_sea) {
                fill_out[c] = near_sea ? fmaxf(h[c], 0.05f) : h[c];
                next_out[c] = near_sea ? -1 : -3;
                seen[c] = 1;
                heap_push(&heap, fill_out[c] + 10000.0f, c);
            }
        }
    }

    const float eps = 1e-4f;
    while (heap.n > 0) {
        HeapItem it = heap_pop(&heap);
        int c = it.idx;
        float hc = fill_out[c];
        rank[c] = order_n;
        order[order_n++] = c;
        int x = c % n, y = c / n;
        for (int k = 0; k < 8; k++) {
            int nx = x + DX8[k], ny = y + DY8[k];
            if (nx < 0 || ny < 0 || nx >= n || ny >= n) continue;
            int nb = ny * n + nx;
            if (seen[nb]) continue;
            seen[nb] = 1;
            float nf = fmaxf(h[nb], hc + eps * DIST8[k]);
            fill_out[nb] = nf;
            next_out[nb] = c;
            heap_push(&heap, nf + 10000.0f, nb);
        }
    }

    for (int i = 0; i < order_n; i++) {
        int c = order[i];
        int r = next_out[c];
        if (r == -3) continue;
        if (fill_out[c] > h[c] + 0.05f) continue;
        int x = c % n, y = c / n;
        int rc = rank[c];
        float best_s = (r < 0) ? (fill_out[c] / cell_m) : ((fill_out[c] - fill_out[r]) / (cell_m * ((abs((r % n) - x) + abs((r / n) - y) == 2) ? 1.41421356f : 1.0f)));
        int best = r;
        for (int k = 0; k < 8; k++) {
            int nx = x + DX8[k], ny = y + DY8[k];
            if (nx < 0 || ny < 0 || nx >= n || ny >= n) continue;
            int nb = ny * n + nx;
            if (!ocean[nb] && (rank[nb] >= rc || fill_out[nb] >= fill_out[c])) continue;
            float s = (fill_out[c] - (ocean[nb] ? 0.0f : fill_out[nb])) / (cell_m * DIST8[k]);
            if (s > best_s) {
                best_s = s;
                best = ocean[nb] ? -1 : nb;
            }
        }
        next_out[c] = best;
    }

    float cell_km = cell_m * 0.001f;
    float cell_km2 = cell_km * cell_km;
    for (int i = 0; i < order_n; i++) area_km2_out[order[i]] = cell_km2;
    for (int i = order_n - 1; i >= 0; i--) {
        int c = order[i];
        int r = next_out[c];
        if (r >= 0) {
            area_km2_out[r] += area_km2_out[c];
            int dx = abs((r % n) - (c % n));
            int dy = abs((r / n) - (c / n));
            float step_km = (dx + dy == 2) ? (cell_km * 1.41421356f) : cell_km;
            float cand = longest_km_out[c] + step_km;
            if (cand > longest_km_out[r]) longest_km_out[r] = cand;
        }
    }

    float *base25 = (float *)malloc((size_t)N * sizeof(float));
    float *base100 = (float *)malloc((size_t)N * sizeof(float));
    for (int i = 0; i < order_n; i++) {
        int c = order[i];
        int r = next_out[c];
        float step_km = cell_km;
        if (r >= 0) {
            int dx = abs((r % n) - (c % n));
            int dy = abs((r / n) - (c / n));
            step_km = (dx + dy == 2) ? (cell_km * 1.41421356f) : cell_km;
        }
        if (area_km2_out[c] >= 25.0f) {
            base25[c] = h[c];
            dist_25_km_out[c] = 0.0f;
        } else if (r < 0) {
            base25[c] = (r == -1) ? 0.0f : h[c];
            dist_25_km_out[c] = step_km;
        } else {
            base25[c] = base25[r];
            dist_25_km_out[c] = dist_25_km_out[r] + step_km;
        }
        hand_25_out[c] = fmaxf(h[c] - base25[c], 0.0f);

        if (area_km2_out[c] >= 100.0f) {
            base100[c] = h[c];
        } else if (r < 0) {
            base100[c] = (r == -1) ? 0.0f : h[c];
        } else {
            base100[c] = base100[r];
        }
        hand_100_out[c] = fmaxf(h[c] - base100[c], 0.0f);
    }

    free(base25);
    free(base100);
    free(heap.a);
    free(order);
    free(rank);
    free(seen);
    free(q);
}

void compute_inland_km(int n, float cell_m, const uint8_t *ocean, float *inland_km) {
    int N = n * n;
    float step_km = cell_m * 0.001f;
    for (int y = 0; y < n; y++) {
        for (int x = 0; x < n; x++) {
            int c = y * n + x;
            inland_km[c] = 1e4f;
            uint8_t o = ocean[c];
            for (int k = 0; k < 4; k++) {
                int nx = x + DX4[k], ny = y + DY4[k];
                if (nx >= 0 && ny >= 0 && nx < n && ny < n && ocean[ny * n + nx] != o) {
                    inland_km[c] = 0.5f * step_km;
                    break;
                }
            }
        }
    }
    const int sx[4] = {-1, 0, -1, 1};
    const int sy[4] = {0, -1, -1, -1};
    const float sw[4] = {1.0f, 1.0f, 1.41421356f, 1.41421356f};
    for (int pass = 0; pass < 2; pass++) {
        for (int i = 0; i < N; i++) {
            int c = (pass == 0) ? i : (N - 1 - i);
            int x = c % n, y = c / n;
            for (int k = 0; k < 4; k++) {
                int nx = x + (pass == 0 ? sx[k] : -sx[k]);
                int ny = y + (pass == 0 ? sy[k] : -sy[k]);
                if (nx >= 0 && ny >= 0 && nx < n && ny < n) {
                    float cand = inland_km[ny * n + nx] + sw[k] * step_km;
                    if (cand < inland_km[c]) inland_km[c] = cand;
                }
            }
        }
    }
    for (int c = 0; c < N; c++) {
        if (ocean[c]) inland_km[c] = -inland_km[c];
    }
}
"""


def load_or_build_libgeom(data_dir, disable_c=False):
    """Compile the embedded C Barnes/D8 accelerator into <data_dir>/libgeom.so, or return None."""
    if disable_c:
        return None
    os.makedirs(data_dir, exist_ok=True)
    so_path = os.path.join(data_dir, "libgeom.so")
    hash_path = os.path.join(data_dir, "libgeom.hash")
    src_hash = hashlib.sha256(GEOM_C_SOURCE.encode("utf-8")).hexdigest()[:16]
    need_build = True
    if os.path.exists(so_path) and os.path.exists(hash_path):
        try:
            if open(hash_path).read().strip() == src_hash:
                need_build = False
        except OSError:
            pass
    if need_build:
        cc = shutil.which("gcc") or shutil.which("clang") or shutil.which("cc")
        if not cc:
            print("[warn] no C compiler (gcc/clang/cc) found; using pure-Python/SciPy hydrology fallback", file=sys.stderr)
            return None
        c_path = os.path.join(data_dir, "libgeom.c")
        tmp_so = f"{so_path}.{os.getpid()}"
        with open(c_path, "w") as f:
            f.write(GEOM_C_SOURCE)
        cmd = [cc, "-O3", "-shared", "-fPIC", c_path, "-o", tmp_so, "-lm"]
        try:
            subprocess.run(cmd, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            os.replace(tmp_so, so_path)
            with open(hash_path, "w") as f:
                f.write(src_hash + "\n")
        except Exception as e:
            print(f"[warn] C accelerator build failed ({e}); using Python/SciPy fallback", file=sys.stderr)
            if os.path.exists(tmp_so):
                os.unlink(tmp_so)
            return None
    try:
        lib = ctypes.CDLL(so_path)
        f32p = np.ctypeslib.ndpointer(dtype=np.float32, flags="C_CONTIGUOUS")
        u8p = np.ctypeslib.ndpointer(dtype=np.uint8, flags="C_CONTIGUOUS")
        i32p = np.ctypeslib.ndpointer(dtype=np.int32, flags="C_CONTIGUOUS")
        lib.run_hydrology.argtypes = [
            ctypes.c_int, ctypes.c_float, f32p, u8p, f32p, i32p, f32p, f32p, f32p, f32p, f32p
        ]
        lib.compute_inland_km.argtypes = [ctypes.c_int, ctypes.c_float, u8p, f32p]
        return lib
    except Exception as e:
        print(f"[warn] could not load {so_path} ({e}); using Python/SciPy fallback", file=sys.stderr)
        return None


def run_hydrology_fallback(h):
    """Pure Python/SciPy hydrology fallback when no C compiler is present.
    Computes exact full-resolution ocean & Euclidean inland distance via SciPy, and runs
    Barnes priority-flood + D8 accumulation on a 2x-downsampled 1024^2 grid upsampled cleanly."""
    n = h.shape[0]
    sub_zero = h <= 0.0
    lbl, _ = ndimage.label(sub_zero)
    border_ids = set(np.unique(np.concatenate([lbl[0, :], lbl[-1, :], lbl[:, 0], lbl[:, -1]])))
    abyss_ids = set(np.unique(lbl[h < -200.0]))
    ocean_ids = (border_ids | abyss_ids) - {0}
    ocean = np.isin(lbl, list(ocean_ids))

    d_land = ndimage.distance_transform_edt(~ocean) * CELL_KM
    d_sea = ndimage.distance_transform_edt(ocean) * CELL_KM
    inland = np.where(ocean, -d_sea, d_land).astype(np.float32)

    # Run Barnes priority-flood + D8 on 1024x1024 (1,024 m cells) to stay fast (<3 s in pure Python)
    ds = 2
    m = n // ds
    cell_ds = CELL_M * ds
    cell_km_ds = cell_ds / 1000.0
    cell_km2_ds = cell_km_ds * cell_km_ds
    h_ds = h.reshape(m, ds, m, ds).mean(axis=(1, 3)).astype(np.float32)
    oc_ds = ocean.reshape(m, ds, m, ds).mean(axis=(1, 3)) >= 0.5

    seen = oc_ds.copy()
    fill_ds = h_ds.copy()
    nxt_ds = np.full((m, m), -1, dtype=np.int32)
    order = []
    heap = []

    near_sea = (~oc_ds) & ndimage.binary_dilation(oc_ds, structure=np.ones((3, 3)))
    edge = np.zeros((m, m), dtype=bool)
    edge[0, :] = edge[-1, :] = edge[:, 0] = edge[:, -1] = True
    seeds = (~oc_ds) & (near_sea | edge)
    sy_a, sx_a = np.nonzero(seeds)
    for y, x in zip(sy_a.tolist(), sx_a.tolist()):
        c = y * m + x
        ns = bool(near_sea[y, x])
        fv = max(float(h_ds[y, x]), 0.05) if ns else float(h_ds[y, x])
        fill_ds[y, x] = fv
        nxt_ds[y, x] = -1 if ns else -3
        seen[y, x] = True
        heapq.heappush(heap, (fv, c))

    offs = [(1, 0, 1.0), (-1, 0, 1.0), (0, 1, 1.0), (0, -1, 1.0),
            (1, 1, 1.41421356), (1, -1, 1.41421356), (-1, 1, 1.41421356), (-1, -1, 1.41421356)]
    h_flat = h_ds.ravel()
    f_flat = fill_ds.ravel()
    s_flat = seen.ravel()
    n_flat = nxt_ds.ravel()
    while heap:
        hc, c = heapq.heappop(heap)
        order.append(c)
        y, x = divmod(c, m)
        for dx, dy, dist in offs:
            nx, ny = x + dx, y + dy
            if 0 <= nx < m and 0 <= ny < m:
                nb = ny * m + nx
                if not s_flat[nb]:
                    s_flat[nb] = True
                    nf = max(float(h_flat[nb]), hc + 1e-4 * dist)
                    f_flat[nb] = nf
                    n_flat[nb] = c
                    heapq.heappush(heap, (nf, nb))

    area_ds = np.zeros(m * m, dtype=np.float32)
    longest_ds = np.zeros(m * m, dtype=np.float32)
    for c in order:
        area_ds[c] = cell_km2_ds
    for c in reversed(order):
        r = int(n_flat[c])
        if r >= 0:
            area_ds[r] += area_ds[c]
            dx = abs((r % m) - (c % m))
            dy = abs((r // m) - (c // m))
            sk = cell_km_ds * (1.41421356 if dx + dy == 2 else 1.0)
            cand = longest_ds[c] + sk
            if cand > longest_ds[r]:
                longest_ds[r] = cand

    hand25_ds = np.full(m * m, -1.0, dtype=np.float32)
    dist25_ds = np.full(m * m, -1.0, dtype=np.float32)
    hand100_ds = np.full(m * m, -1.0, dtype=np.float32)
    b25 = np.zeros(m * m, dtype=np.float32)
    b100 = np.zeros(m * m, dtype=np.float32)
    for c in order:
        r = int(n_flat[c])
        sk = cell_km_ds
        if r >= 0:
            dx = abs((r % m) - (c % m))
            dy = abs((r // m) - (c // m))
            sk = cell_km_ds * (1.41421356 if dx + dy == 2 else 1.0)
        if area_ds[c] >= 25.0:
            b25[c] = h_flat[c]
            dist25_ds[c] = 0.0
        elif r < 0:
            b25[c] = 0.0 if r == -1 else h_flat[c]
            dist25_ds[c] = sk
        else:
            b25[c] = b25[r]
            dist25_ds[c] = dist25_ds[r] + sk
        hand25_ds[c] = max(float(h_flat[c] - b25[c]), 0.0)
        if area_ds[c] >= 100.0:
            b100[c] = h_flat[c]
        elif r < 0:
            b100[c] = 0.0 if r == -1 else h_flat[c]
        else:
            b100[c] = b100[r]
        hand100_ds[c] = max(float(h_flat[c] - b100[c]), 0.0)

    up = lambda a: np.repeat(np.repeat(a.reshape(m, m), ds, axis=0), ds, axis=1)
    # Build lightweight full-res step-length proxy on ds grid (each ds stream cell contributes 1x cell_km_ds)
    return {
        "ocean": ocean,
        "inland": inland,
        "area": up(area_ds),
        "hand25": up(hand25_ds),
        "dist25": up(dist25_ds),
        "hand100": up(hand100_ds),
        "longest": up(longest_ds),
        "ds_next": n_flat.reshape(m, m),
        "ds_area": area_ds.reshape(m, m),
        "ds_ocean": oc_ds,
        "ds_factor": ds,
    }


# ---- Real-Earth Fetching & Exact LAEA Resampling -------------------------------------------

def laea_inverse(x_m, y_m, lat0_deg, lon0_deg):
    """Exact spherical Lambert Azimuthal Equal-Area inverse: (east m, north m) -> (lat, lon) deg."""
    lat0 = math.radians(lat0_deg)
    lon0 = math.radians(lon0_deg)
    rho = np.hypot(x_m, y_m)
    c = 2.0 * np.arcsin(np.clip(rho / (2.0 * R_EARTH), 0.0, 1.0))
    sin_c, cos_c = np.sin(c), np.cos(c)
    sin_lat0, cos_lat0 = math.sin(lat0), math.cos(lat0)
    with np.errstate(divide="ignore", invalid="ignore"):
        lat = np.where(rho > 1e-6, np.arcsin(np.clip(cos_c * sin_lat0 + (y_m * sin_c * cos_lat0) / rho, -1.0, 1.0)), lat0)
        lon = lon0 + np.where(rho > 1e-6, np.arctan2(x_m * sin_c, rho * cos_lat0 * cos_c - y_m * sin_lat0 * sin_c), 0.0)
    return np.degrees(lat), (np.degrees(lon) + 180.0) % 360.0 - 180.0


def latlon_to_merc_px(lat_deg, lon_deg, z):
    n_px = (1 << z) * 256.0
    px = (lon_deg + 180.0) / 360.0 * n_px
    lat_rad = np.radians(np.clip(lat_deg, -85.0511, 85.0511))
    py = (1.0 - np.log(np.tan(lat_rad) + 1.0 / np.cos(lat_rad)) / math.pi) * 0.5 * n_px
    return px, py


def fetch_tile(url, cache_path):
    if os.path.exists(cache_path) and os.path.getsize(cache_path) > 0:
        return cache_path
    os.makedirs(os.path.dirname(cache_path), exist_ok=True)
    for attempt in range(4):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "odincraft-continents-compare/1.0"})
            with urllib.request.urlopen(req, timeout=20) as resp:
                data = resp.read()
            tmp = f"{cache_path}.{os.getpid()}.{attempt}"
            with open(tmp, "wb") as f:
                f.write(data)
            os.replace(tmp, cache_path)
            return cache_path
        except Exception as e:
            if attempt == 3:
                print(f"[warn] tile fetch failed {url}: {e}", file=sys.stderr)
                return None
            time.sleep(0.5 * (attempt + 1))


def fetch_mosaic(px, py, z, url_fn, cache_dir, ext="png", mode="RGB"):
    nt = 1 << z
    txs = np.floor(px / 256.0).astype(np.int32) % nt
    tys = np.clip(np.floor(py / 256.0).astype(np.int32), 0, nt - 1)
    tx0, tx1 = int(txs.min()), int(txs.max())
    ty0, ty1 = int(tys.min()), int(tys.max())
    assert tx1 - tx0 < nt // 2, f"Antimeridian wrap unsupported: {tx0}..{tx1}"

    jobs = [(tx, ty, url_fn(z, tx, ty), os.path.join(cache_dir, f"{z}_{tx}_{ty}.{ext}"))
            for ty in range(ty0, ty1 + 1) for tx in range(tx0, tx1 + 1)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=24) as pool:
        futs = {pool.submit(fetch_tile, url, cpath): (tx, ty) for tx, ty, url, cpath in jobs}
        paths = {futs[f]: f.result() for f in concurrent.futures.as_completed(futs)}

    mw, mh = (tx1 - tx0 + 1) * 256, (ty1 - ty0 + 1) * 256
    ch = 3 if mode == "RGB" else 4
    mosaic = np.zeros((mh, mw, ch), dtype=np.uint8)
    for (tx, ty), cpath in paths.items():
        if not cpath:
            continue
        im = Image.open(cpath)
        if im.mode == "P":
            im = im.convert("RGBA")
        arr = np.array(im.convert(mode), dtype=np.uint8)
        ox, oy = (tx - tx0) * 256, (ty - ty0) * 256
        mosaic[oy:oy + 256, ox:ox + 256] = arr
    return mosaic, tx0 * 256, ty0 * 256


def bilinear_sample(grid, x, y):
    h, w = grid.shape[:2]
    x = np.clip(x, 0.0, w - 1.0001)
    y = np.clip(y, 0.0, h - 1.0001)
    x0, y0 = np.floor(x).astype(np.int32), np.floor(y).astype(np.int32)
    fx, fy = (x - x0).astype(np.float32), (y - y0).astype(np.float32)
    if grid.ndim == 3:
        fx, fy = fx[..., None], fy[..., None]
    return ((grid[y0, x0] * (1 - fx) + grid[y0, x0 + 1] * fx) * (1 - fy)
            + (grid[y0 + 1, x0] * (1 - fx) + grid[y0 + 1, x0 + 1] * fx) * fy)


def ensure_real_region(key, name, lat0, lon0, data_dir):
    out_dir = os.path.join(data_dir, "regions", key)
    dem_path = os.path.join(out_dir, "dem_2048.npy")
    lc_path = os.path.join(out_dir, "modis_lc_2048.npy")
    sat_path = os.path.join(out_dir, "sat_rgb_2048.npy")
    if os.path.exists(dem_path) and os.path.exists(lc_path) and os.path.exists(sat_path):
        return out_dir

    os.makedirs(out_dir, exist_ok=True)
    t0 = time.time()
    print(f"[fetch] {name} ({lat0}, {lon0}) -> {out_dir}", flush=True)
    xs = (np.arange(N, dtype=np.float64) + 0.5) * CELL_M - SIDE_M * 0.5
    ys = SIDE_M * 0.5 - (np.arange(N, dtype=np.float64) + 0.5) * CELL_M
    X, Y = np.meshgrid(xs, ys)
    lat_c, lon_c = laea_inverse(X, Y, lat0, lon0)

    # 1. Terrarium DEM z=9 with 2x2 sub-cell averaging onto 512 m LAEA cells
    px9_c, py9_c = latlon_to_merc_px(lat_c, lon_c, 9)
    terr_mosaic, tx0_9, ty0_9 = fetch_mosaic(
        np.array([px9_c.min() - 2, px9_c.max() + 2]),
        np.array([py9_c.min() - 2, py9_c.max() + 2]),
        9,
        lambda z, x, y: f"https://s3.amazonaws.com/elevation-tiles-prod/terrarium/{z}/{x}/{y}.png",
        os.path.join(data_dir, "tile_cache", "terrarium9"),
        ext="png", mode="RGB",
    )
    terr_elev = (terr_mosaic[:, :, 0].astype(np.float32) * 256.0
                 + terr_mosaic[:, :, 1].astype(np.float32)
                 + terr_mosaic[:, :, 2].astype(np.float32) / 256.0) - 32768.0
    del terr_mosaic

    dem_accum = np.zeros((N, N), dtype=np.float64)
    for dx, dy in [(-0.25 * CELL_M, -0.25 * CELL_M), (0.25 * CELL_M, -0.25 * CELL_M),
                   (-0.25 * CELL_M,  0.25 * CELL_M), (0.25 * CELL_M,  0.25 * CELL_M)]:
        lat_s, lon_s = laea_inverse(X + dx, Y + dy, lat0, lon0)
        px9, py9 = latlon_to_merc_px(lat_s, lon_s, 9)
        dem_accum += bilinear_sample(terr_elev, px9 - tx0_9, py9 - ty0_9)
    dem = (dem_accum * 0.25).astype(np.float32)
    del terr_elev, dem_accum
    np.save(dem_path, dem)

    # 2. NASA GIBS MODIS Combined L3 IGBP Land Cover 2020 (z=8, ~500 m native)
    px8, py8 = latlon_to_merc_px(lat_c, lon_c, 8)
    lc_mosaic, tx0_8, ty0_8 = fetch_mosaic(
        px8, py8, 8,
        lambda z, x, y: f"https://gibs.earthdata.nasa.gov/wmts/epsg3857/best/MODIS_Combined_L3_IGBP_Land_Cover_Type_Annual/default/2020-01-01/GoogleMapsCompatible_Level8/{z}/{y}/{x}.png",
        os.path.join(data_dir, "tile_cache", "modis_lc8"),
        ext="png", mode="RGB",
    )
    ix = np.clip(np.round(px8 - tx0_8).astype(np.int32), 0, lc_mosaic.shape[1] - 1)
    iy = np.clip(np.round(py8 - ty0_8).astype(np.int32), 0, lc_mosaic.shape[0] - 1)
    lc_rgb = lc_mosaic[iy, ix]
    del lc_mosaic
    packed_pal = (MODIS_PALETTE[:, 0] << 16) | (MODIS_PALETTE[:, 1] << 8) | MODIS_PALETTE[:, 2]
    packed_img = (lc_rgb[:, :, 0].astype(np.int32) << 16) | (lc_rgb[:, :, 1].astype(np.int32) << 8) | lc_rgb[:, :, 2].astype(np.int32)
    lc_cls = np.zeros((N, N), dtype=np.uint8)
    for code, cid in zip(packed_pal, MODIS_IDS):
        lc_cls[packed_img == code] = cid
    unmatched = (lc_cls == 0) & (packed_img != ((100 << 16) | (100 << 8) | 100)) & (packed_img != 0)
    if unmatched.any():
        pts = lc_rgb[unmatched].astype(np.int32)
        d2 = ((pts[:, None, :] - MODIS_PALETTE[None, :, :]) ** 2).sum(axis=2)
        lc_cls[unmatched] = MODIS_IDS[d2.argmin(axis=1)]
    np.save(lc_path, lc_cls)

    # 3. Esri World Imagery true-color satellite (z=8)
    sat_mosaic, stx0, sty0 = fetch_mosaic(
        px8, py8, 8,
        lambda z, x, y: f"https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}",
        os.path.join(data_dir, "tile_cache", "esri_sat8"),
        ext="jpg", mode="RGB",
    )
    sat_rgb = np.clip(bilinear_sample(sat_mosaic.astype(np.float32), px8 - stx0, py8 - sty0), 0, 255).astype(np.uint8)
    del sat_mosaic
    np.save(sat_path, sat_rgb)
    print(f"  [{key}] ready in {time.time() - t0:.1f}s", flush=True)
    return out_dir


def load_real_region(data_dir, key):
    d = os.path.join(data_dir, "regions", key)
    h = np.load(os.path.join(d, "dem_2048.npy")).astype(np.float32)
    # Despike isolated single-pixel SRTM/Terrarium artifacts (>800 m off 3x3 median)
    med3 = ndimage.median_filter(h, size=3)
    bad = np.abs(h - med3) > 800.0
    if bad.any():
        h = np.where(bad, med3, h)
    return {
        "h": h,
        "modis": np.load(os.path.join(d, "modis_lc_2048.npy")),
        "sat": np.load(os.path.join(d, "sat_rgb_2048.npy")),
    }


# ---- Dynamic Odincraft Biome Parsing & Forward-Compatible Binary Cache Reader --------------

def parse_climate_biomes(repo_root):
    """Parse `Biome_Kind :: enum u8 { ... }` and `BIOMES` natural RGBs from src/climate.odin.
    Falls back to DEFAULT_BIOME_ENUM when src/climate.odin is unavailable."""
    cpath = os.path.join(repo_root, "src", "climate.odin")
    names = list(DEFAULT_BIOME_ENUM)
    nat_colors = dict(DEFAULT_BIOME_NATURAL)
    if os.path.exists(cpath):
        txt = open(cpath, encoding="utf-8", errors="ignore").read()
        m = re.search(r"Biome_Kind\s*::\s*enum\s+u8\s*\{([^}]*)\}", txt, re.S)
        if m:
            parsed = []
            for line in m.group(1).splitlines():
                line = line.split("//", 1)[0].strip().rstrip(",")
                if line and re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", line):
                    parsed.append(line)
            if len(parsed) >= 5:
                names = parsed
        # Parse `.EnumName = {"...", {r,g,b}, {nr,ng,nb}}` natural colors when present
        for bm in re.finditer(
            r"\.([A-Za-z_][A-Za-z0-9_]*)\s*=\s*\{[^}]*\{[^}]+\}\s*,\s*\{\s*([0-9.]+)\s*,\s*([0-9.]+)\s*,\s*([0-9.]+)\s*\}",
            txt,
        ):
            nat_colors[bm.group(1)] = (float(bm.group(2)), float(bm.group(3)), float(bm.group(4)))
    return names, nat_colors


def classify_biome_name(name):
    """Map any Odincraft Biome_Kind enum name to the standardized MODIS comparison bucket."""
    s = name.lower()
    if "ocean" in s:
        return "ocean"
    if "lake" in s:
        return "lake"
    if "snow" in s or "glacier" in s or "ice" in s:
        return "snow_ice"
    if "wetland" in s or "alluvial" in s or "marsh" in s or "mudflat" in s or "delta" in s or "fen" in s:
        return "wetland"
    if "grass" in s or "meadow" in s or "prairie" in s or "tussock" in s:
        return "grassland"
    if "steppe" in s or "scrub" in s or "shrub" in s or "sage" in s or "savanna" in s or "chaparral" in s:
        return "shrub_savanna"
    if "arid" in s or "desert" in s or "badland" in s or "tundra" in s or "barren" in s or "beach" in s or "coast" in s or "rock" in s:
        return "barren_rock"
    if "forest" in s or "boreal" in s or "taiga" in s or "temperate" in s or "tropical" in s or "wood" in s:
        return "dense_forest"
    return "barren_rock"


def load_odincraft_continent(worlds_dir, seed, cache_name=None):
    """Load continent-<seed>-*.bin (newest mtime if no binary identified the file).
    Supports v1 (0x434f4e31, 10 f32 arrays) AND bumped magic versions (0x434f4e31..0x434f4e39)
    with extra trailing/inserted f32 or u8 macro arrays (e.g. wave_exp, glacial, aridity)."""
    matches = glob.glob(os.path.join(worlds_dir, f"continent-{seed}-*.bin"))
    if cache_name:
        matches = [path for path in matches if os.path.basename(path) == cache_name]
        if not matches:
            raise FileNotFoundError(f"Rendered cache {cache_name} missing from {worlds_dir}")
    if not matches:
        raise FileNotFoundError(f"No continent-{seed}-*.bin found in {worlds_dir}")
    path = max(matches, key=os.path.getmtime)
    fsize = os.path.getsize(path)
    with open(path, "rb") as f:
        hdr = f.read(24)
        magic, s_id, n, cell, n_lakes, n_rivers = struct.unpack("<IIifii", hdr)
        if (magic & 0xFFFFFF00) != 0x434F4E00:
            raise ValueError(f"Unrecognized CONTINENT_MAGIC 0x{magic:08x} in {path}")
        if n != N or abs(cell - CELL_M) > 1e-2:
            raise ValueError(f"Expected {N}x{N} @ {CELL_M} m in {path}, got {n} @ {cell}")
        NN = n * n
        # First 10 float32 arrays are guaranteed core macro fields across all versions
        core_names = ["h", "fill", "slope", "area", "flow", "lake", "sediment", "rain", "inland", "lifted"]
        arrays = {"_path": path, "_magic": f"0x{magic:08x}", "_n_lakes": n_lakes, "_n_rivers": n_rivers}
        for name in core_names:
            arrays[name] = np.fromfile(f, dtype=np.float32, count=NN).reshape(n, n)

        # Deduce extra arrays (e.g. wave_exp, glacial) from exact file size cleanly
        tail_bytes = n_lakes * 32 + n_rivers * 36
        v1_body = 24 + 10 * NN * 4 + NN * 4 + 2 * NN
        extra = fsize - (v1_body + tail_bytes)
        if extra < 0:
            raise ValueError(f"Truncated continent file {path}: extra={extra} bytes")

        extra_f32 = extra // (NN * 4) if (extra % (NN * 4) == 0) else 0
        arrays["_extra_f32"] = extra_f32

        # Locate `next` (i32*NN), `biome` (u8*NN), and `province` (u8*NN).
        # Case A (standard): extra f32 arrays sit right after `lifted`, before `next`.
        # Case B (append):   extra f32 arrays sit after `province`, before lakes/rivers.
        h = arrays["h"]
        deep_sea = h < -50.0

        def score_biome_offset(byte_off):
            if byte_off < 24 or byte_off + 2 * NN > fsize:
                return -1.0
            f.seek(byte_off)
            b = np.fromfile(f, dtype=np.uint8, count=NN).reshape(n, n)
            if b.max() > 64:
                return -1.0
            sea_zero = float((b[deep_sea] == 0).mean()) if deep_sea.any() else 1.0
            land_nz = float((b[h > 20.0] > 0).mean()) if (h > 20.0).any() else 1.0
            return sea_zero + land_nz

        off_a = 24 + (10 + extra_f32) * NN * 4 + NN * 4
        off_b = 24 + 10 * NN * 4 + NN * 4
        if extra == 0:
            biome_off, next_off = off_b, 24 + 10 * NN * 4
        else:
            sa = score_biome_offset(off_a)
            sb = score_biome_offset(off_b)
            if sa >= sb and sa > 1.5:
                biome_off, next_off = off_a, off_a - NN * 4
            elif sb > 1.5:
                biome_off, next_off = off_b, off_b - NN * 4
            else:
                # Fallback: assume Case A
                biome_off, next_off = off_a, off_a - NN * 4

        f.seek(next_off)
        arrays["next"] = np.fromfile(f, dtype=np.int32, count=NN).reshape(n, n)
        f.seek(biome_off)
        arrays["biome"] = np.fromfile(f, dtype=np.uint8, count=NN).reshape(n, n)
        arrays["province"] = np.fromfile(f, dtype=np.uint8, count=NN).reshape(n, n)
    return arrays


# ---- Identical Geomorphology, Hydrology, Fractal & Land-Cover Analysis ---------------------

def coastline_metrics(ocean):
    land = ~ocean
    n_land = int(land.sum())
    if n_land == 0:
        return {}
    h_edges = (land[:, :-1] != land[:, 1:]).sum()
    v_edges = (land[:-1, :] != land[1:, :]).sum()
    perim_512_km = (h_edges + v_edges) * CELL_KM
    area_km2 = n_land * CELL_KM2

    lbl, _ = ndimage.label(land)
    sizes = np.bincount(lbl.ravel())[1:]
    big = (lbl == (int(np.argmax(sizes)) + 1))
    big_area = float(big.sum()) * CELL_KM2
    big_perim = ((big[:, :-1] != big[:, 1:]).sum() + (big[:-1, :] != big[1:, :]).sum()) * CELL_KM
    big_compact = big_perim / (2.0 * math.sqrt(math.pi * max(big_area, 1e-6)))

    coast = land & (np.roll(ocean, 1, 0) | np.roll(ocean, -1, 0) | np.roll(ocean, 1, 1) | np.roll(ocean, -1, 1))
    coast[0, :] = coast[-1, :] = coast[:, 0] = coast[:, -1] = False

    scales_cells = [1, 2, 4, 8, 16, 32, 64, 128]
    scales_km = [k * CELL_KM for k in scales_cells]
    box_counts, coarse_perims = [], []
    for k in scales_cells:
        m = N // k
        box_counts.append(int(coast.reshape(m, k, m, k).any(axis=(1, 3)).sum()))
        cland = land.reshape(m, k, m, k).mean(axis=(1, 3)) >= 0.5
        cp = ((cland[:, :-1] != cland[:, 1:]).sum() + (cland[:-1, :] != cland[1:, :]).sum()) * (k * CELL_KM)
        coarse_perims.append(float(cp))

    def fit_d(lo, hi):
        xs = np.log(np.array(scales_km[lo:hi]))
        ys = np.log(np.maximum(np.array(box_counts[lo:hi], dtype=np.float64), 1.0))
        return float(-np.polyfit(xs, ys, 1)[0])

    return {
        "coast_perim_km": float(perim_512_km),
        "coast_perim_over_sqrtA": float(perim_512_km / math.sqrt(area_km2)),
        "largest_land_km2": float(big_area),
        "largest_land_compactness": float(big_compact),
        "coast_len_ratio_05km_to_8km": float(coarse_perims[0] / max(coarse_perims[4], 1e-6)),
        "coast_len_ratio_1km_to_16km": float(coarse_perims[1] / max(coarse_perims[5], 1e-6)),
        "coast_len_ratio_1km_to_64km": float(coarse_perims[1] / max(coarse_perims[7], 1e-6)),
        "coast_fractal_D_05_4km": fit_d(0, 4),
        "coast_fractal_D_1_32km": fit_d(1, 7),
        "coast_fractal_D_4_64km": fit_d(3, 8),
        "coast_scales_km": scales_km,
        "coast_box_counts": box_counts,
        "coast_coarse_perims_km": coarse_perims,
    }


def crest_spacing(h):
    """Spacing along profiles, not a count of independent mountain ranges.

    Take both east-west and north-south profiles every 4.096 km. Suppress
    one-cell roughness and count intervals between peaks rising 200 m or
    more above their saddles. Never bridge a stretch below sea level.
    """
    distances = []
    for grid in (h, h.T):
        for line in grid[4::8]:
            profile = ndimage.gaussian_filter1d(np.maximum(line, 0), sigma=0.88)
            peaks, _ = signal.find_peaks(profile, prominence=200.0)
            crossings = np.cumsum(line <= 0)
            distances.extend(np.diff(peaks)[np.diff(crossings[peaks]) == 0])
    if not distances:
        return {}
    q = np.percentile(distances, [25, 50, 75]) * CELL_KM
    return {f"crest_spacing_p{p}_km": float(d) for p, d in zip((25, 50, 75), q)}


def analyze_grid(name, world_kind, h, lib, modis=None, sat=None, odin=None, biome_enum=None):
    h = np.ascontiguousarray(h, dtype=np.float32)
    if lib is not None:
        ocean_u8 = np.zeros((N, N), dtype=np.uint8)
        fill = np.zeros((N, N), dtype=np.float32)
        nxt = np.zeros((N, N), dtype=np.int32)
        area = np.zeros((N, N), dtype=np.float32)
        hand25 = np.zeros((N, N), dtype=np.float32)
        dist25 = np.zeros((N, N), dtype=np.float32)
        hand100 = np.zeros((N, N), dtype=np.float32)
        longest = np.zeros((N, N), dtype=np.float32)
        inland = np.zeros((N, N), dtype=np.float32)
        lib.run_hydrology(N, np.float32(CELL_M), h, ocean_u8, fill, nxt, area, hand25, dist25, hand100, longest)
        lib.compute_inland_km(N, np.float32(CELL_M), ocean_u8, inland)
        oc = ocean_u8.astype(bool)
        fb = None
    else:
        fb = run_hydrology_fallback(h)
        oc, inland = fb["ocean"], fb["inland"]
        area, hand25, dist25, hand100, longest = fb["area"], fb["hand25"], fb["dist25"], fb["hand100"], fb["longest"]
        nxt = None

    land = ~oc
    land_n = int(land.sum())
    land_km2 = land_n * CELL_KM2
    land_pct = 100.0 * land_n / (N * N)

    if odin is not None:
        lake_mask = land & (odin["lake"] > -1e5) & (odin["lake"] > h)
    elif modis is not None:
        lake_mask = land & (modis == 17)
    else:
        lake_mask = np.zeros((N, N), dtype=bool)
    lake_pct_of_land = 100.0 * lake_mask.sum() / max(land_n, 1)

    # Hypsometry
    hl = np.maximum(h[land], 0.0)
    h_max, h_mean = float(hl.max()), float(hl.mean())
    h_p50, h_p75, h_p90, h_p95, h_p99, h_p995 = [float(x) for x in np.percentile(hl, [50, 75, 90, 95, 99, 99.5])]
    hypso_bands = {}
    for lo, hi, lbl in [(0, 100, "hypso_0_100m_pct"), (100, 300, "hypso_100_300m_pct"),
                        (300, 800, "hypso_300_800m_pct"), (800, 1500, "hypso_800_1500m_pct"),
                        (1500, 2500, "hypso_1500_2500m_pct"), (2500, 99999, "hypso_gt2500m_pct")]:
        hypso_bands[lbl] = float(100.0 * ((hl >= lo) & (hl < hi)).mean())
    hypso_curve = [float(x) for x in np.percentile(hl, np.linspace(0, 100, 101))]

    # Slope at 512 m (central differences on interior dry land)
    gx = np.zeros_like(h)
    gz = np.zeros_like(h)
    gx[:, 1:-1] = (h[:, 2:] - h[:, :-2]) / (2.0 * CELL_M)
    gz[1:-1, :] = (h[2:, :] - h[:-2, :]) / (2.0 * CELL_M)
    slope_deg = np.degrees(np.arctan(np.hypot(gx, gz)))
    eroded_land = ndimage.binary_erosion(land & (~lake_mask), structure=np.ones((3, 3)))
    sl = slope_deg[eroded_land]
    sl_p50, sl_p75, sl_p90, sl_p95, sl_p99 = [float(x) for x in np.percentile(sl, [50, 75, 90, 95, 99])]
    sl_max = float(sl.max())
    sl_bins = np.linspace(0, 30, 61)
    sl_ccdf = [float(100.0 * (sl >= b).mean()) for b in sl_bins]

    # Coastal relief (0..2 km & 0..5 km inland)
    coast2 = land & (inland > 0) & (inland <= 2.0)
    coast5 = land & (inland > 0) & (inland <= 5.0)
    coast2_h_med = float(np.median(h[coast2])) if coast2.any() else 0.0
    coast2_h_p90 = float(np.percentile(h[coast2], 90)) if coast2.any() else 0.0
    coast2_sl_med = float(np.median(slope_deg[coast2])) if coast2.any() else 0.0
    coast5_h_med = float(np.median(h[coast5])) if coast5.any() else 0.0

    # Multi-scale local elevation range (2, 8, 32, 128 km windows)
    h_land0 = np.where(land, np.maximum(h, 0.0), 0.0).astype(np.float32)
    relief_stats = {}
    for w_km, kpx in [(2, 5), (8, 17), (32, 65), (128, 251)]:
        if kpx <= 17:
            rng = (ndimage.maximum_filter(h_land0, size=kpx) - ndimage.minimum_filter(h_land0, size=kpx))[land]
        else:
            ds = 4
            m = N // ds
            h_ds_max = h_land0.reshape(m, ds, m, ds).max(axis=(1, 3))
            h_ds_min = h_land0.reshape(m, ds, m, ds).min(axis=(1, 3))
            k_ds = max(3, int(round(kpx / ds)))
            land_ds = land.reshape(m, ds, m, ds).any(axis=(1, 3))
            rng = (ndimage.maximum_filter(h_ds_max, size=k_ds) - ndimage.minimum_filter(h_ds_min, size=k_ds))[land_ds]
        relief_stats[f"relief_{w_km}km_med"] = float(np.median(rng))
        relief_stats[f"relief_{w_km}km_p90"] = float(np.percentile(rng, 90))

    # Multi-scale Difference-of-Gaussians (DoG) roughness spectrum on land
    sigmas = [1, 2, 4, 8, 16, 32, 64, 128]
    land_f = land.astype(np.float32)
    hl_masked = np.where(land, np.maximum(h, 0.0), 0.0).astype(np.float32)

    def norm_gauss(arr, w, s):
        if s <= 4:
            num = ndimage.gaussian_filter(arr, sigma=s, mode="nearest", truncate=3.0)
            den = ndimage.gaussian_filter(w, sigma=s, mode="nearest", truncate=3.0)
            return np.where(den > 1e-4, num / np.maximum(den, 1e-4), 0.0)
        ds = 2 if s <= 16 else 4
        m = N // ds
        num = ndimage.gaussian_filter(arr.reshape(m, ds, m, ds).mean(axis=(1, 3)), sigma=s / ds, mode="nearest", truncate=3.0)
        den = ndimage.gaussian_filter(w.reshape(m, ds, m, ds).mean(axis=(1, 3)), sigma=s / ds, mode="nearest", truncate=3.0)
        out_ds = np.where(den > 1e-4, num / np.maximum(den, 1e-4), 0.0)
        return np.repeat(np.repeat(out_ds, ds, axis=0), ds, axis=1)

    g_prev = None
    dog_rms, dog_bands_km = [], []
    for s in sigmas:
        gs = norm_gauss(hl_masked, land_f, s)
        if g_prev is not None:
            diff = (g_prev - gs)[land]
            dog_rms.append(float(np.sqrt(np.mean(diff * diff))))
            dog_bands_km.append((s // 2 * CELL_KM, s * CELL_KM))
        g_prev = gs
    mid_s = np.array([math.sqrt(a * b) for a, b in dog_bands_km[1:6]])
    hurst_H = float(np.polyfit(np.log(mid_s), np.log(np.maximum(dog_rms[1:6], 1e-6)), 1)[0])

    # Ridge crest sharpness (4-nbr Laplacian on divide crests) & 8 km valley incision depth
    lap = np.zeros_like(h)
    lap[1:-1, 1:-1] = h[1:-1, 1:-1] - 0.25 * (h[1:-1, :-2] + h[1:-1, 2:] + h[:-2, 1:-1] + h[2:, 1:-1])
    crest_area_cap = CELL_KM2 * (5.0 if fb is not None else 1.5)
    ridge_cells = eroded_land & (area <= crest_area_cap) & (slope_deg > 2.0)
    ridge_drop_med = float(np.median(lap[ridge_cells])) if ridge_cells.any() else 0.0
    ridge_drop_p90 = float(np.percentile(lap[ridge_cells], 90)) if ridge_cells.any() else 0.0
    env8 = ndimage.maximum_filter(h_land0, size=17)
    incision = env8 - h_land0
    val25 = land & (~lake_mask) & (area >= 25.0)
    val_incision_med = float(np.median(incision[val25])) if val25.any() else 0.0
    val_incision_p90 = float(np.percentile(incision[val25], 90)) if val25.any() else 0.0

    # Drainage densities, HAND, floodplains & largest basin
    valid_land = land & (~lake_mask)
    if fb is None:
        r_idx = nxt[valid_land]
        c_idx = np.flatnonzero(valid_land)
        dx_r = np.abs((r_idx % N) - (c_idx % N))
        dy_r = np.abs((r_idx // N) - (c_idx // N))
        step_km = np.where((r_idx >= 0) & ((dx_r + dy_r) == 2), CELL_KM * math.sqrt(2.0), CELL_KM)
        a_val = area[valid_land]
        dd_25 = float(step_km[a_val >= 25.0].sum() / max(land_km2, 1.0))
        dd_100 = float(step_km[a_val >= 100.0].sum() / max(land_km2, 1.0))
        dd_500 = float(step_km[a_val >= 500.0].sum() / max(land_km2, 1.0))
        outlets = land & (nxt < 0)
        max_basin_km2 = float(area[outlets].max()) if outlets.any() else 0.0
        max_river_km = float(longest[outlets].max()) if outlets.any() else 0.0
    else:
        ds_m = N // fb["ds_factor"]
        ds_km = CELL_KM * fb["ds_factor"]
        vl_ds = ~fb["ds_ocean"]
        r_idx = fb["ds_next"][vl_ds]
        c_idx = np.flatnonzero(vl_ds)
        dx_r = np.abs((r_idx % ds_m) - (c_idx % ds_m))
        dy_r = np.abs((r_idx // ds_m) - (c_idx // ds_m))
        step_km = np.where((r_idx >= 0) & ((dx_r + dy_r) == 2), ds_km * math.sqrt(2.0), ds_km)
        a_val = fb["ds_area"][vl_ds]
        dd_25 = float(step_km[a_val >= 25.0].sum() / max(land_km2, 1.0))
        dd_100 = float(step_km[a_val >= 100.0].sum() / max(land_km2, 1.0))
        dd_500 = float(step_km[a_val >= 500.0].sum() / max(land_km2, 1.0))
        outlets = vl_ds & (fb["ds_next"] < 0)
        max_basin_km2 = float(fb["ds_area"][outlets].max()) if outlets.any() else 0.0
        max_river_km = float(longest[land].max()) if land.any() else 0.0

    d25_vals = dist25[valid_land & (dist25 > 0)]
    h25_vals = hand25[valid_land & (hand25 >= 0)]
    h100_vals = hand100[valid_land & (hand100 >= 0)]
    fp_mask = valid_land & (hand25 >= 0) & (hand25 < 15.0) & (slope_deg < 1.0)

    coast = coastline_metrics(oc)

    # Land-cover breakdown (% of land)
    lc = {k: 0.0 for k in ["dense_forest_pct", "shrub_savanna_pct", "grassland_pct", "cropland_mosaic_pct",
                           "open_nonforest_veg_pct", "barren_rock_pct", "wetland_pct", "snow_ice_pct", "lake_pct"]}
    if modis is not None:
        m = modis[land]
        cnt = lambda ids: float(100.0 * np.isin(m, ids).mean())
        lc["dense_forest_pct"] = cnt([1, 2, 3, 4, 5])
        lc["shrub_savanna_pct"] = cnt([6, 7, 8, 9])
        lc["grassland_pct"] = cnt([10])
        lc["cropland_mosaic_pct"] = cnt([12, 14])
        lc["open_nonforest_veg_pct"] = cnt([6, 7, 8, 9, 10, 12, 14])
        lc["barren_rock_pct"] = cnt([16])
        lc["wetland_pct"] = cnt([11])
        lc["snow_ice_pct"] = cnt([15])
        lc["lake_pct"] = cnt([17])
    elif odin is not None:
        b = odin["biome"][land]
        enum_names = biome_enum or DEFAULT_BIOME_ENUM
        buckets = {"dense_forest": 0, "shrub_savanna": 0, "grassland": 0, "barren_rock": 0,
                   "wetland": 0, "snow_ice": 0, "lake": 0}
        uniq, cnts = np.unique(b, return_counts=True)
        total = max(int(b.size), 1)
        for bid, c in zip(uniq.tolist(), cnts.tolist()):
            bname = enum_names[bid] if 0 <= bid < len(enum_names) else f"Unknown_{bid}"
            bkt = classify_biome_name(bname)
            if bkt in buckets:
                buckets[bkt] += c
        for k, v in buckets.items():
            lc[f"{k}_pct"] = 100.0 * v / total
        lc["open_nonforest_veg_pct"] = lc["shrub_savanna_pct"] + lc["grassland_pct"]

    # Satellite RGB green-dominance & ochre share (computed for Esri sat or later filled for Odincraft natural map)
    sat_green, sat_ochre = float("nan"), float("nan")
    if sat is not None:
        sat_green, sat_ochre = measure_rgb_dominance(sat, land & (~lake_mask))

    res = {
        "world": world_kind,
        "name": name,
        "land_km2": float(land_km2),
        "land_pct": float(land_pct),
        "elev_max_m": h_max,
        "elev_mean_m": h_mean,
        "elev_p50_m": h_p50,
        "elev_p75_m": h_p75,
        "elev_p90_m": h_p90,
        "elev_p95_m": h_p95,
        "elev_p99_m": h_p99,
        "hypso_integral_max": float(h_mean / max(h_max, 1.0)),
        "hypso_integral_p995": float(h_mean / max(h_p995, 1.0)),
        **hypso_bands,
        "slope_p50_deg": sl_p50,
        "slope_p75_deg": sl_p75,
        "slope_p90_deg": sl_p90,
        "slope_p95_deg": sl_p95,
        "slope_p99_deg": sl_p99,
        "slope_max_deg": sl_max,
        "slope_p90_over_p50": float(sl_p90 / max(sl_p50, 0.05)),
        "slope_flat_lt1_pct": float(100.0 * (sl < 1.0).mean()),
        "slope_gentle_1_5_pct": float(100.0 * ((sl >= 1.0) & (sl < 5.0)).mean()),
        "slope_mod_5_10_pct": float(100.0 * ((sl >= 5.0) & (sl < 10.0)).mean()),
        "slope_steep_gt10_pct": float(100.0 * (sl >= 10.0).mean()),
        "slope_steep_gt20_pct": float(100.0 * (sl >= 20.0).mean()),
        "coast2km_h_med_m": coast2_h_med,
        "coast2km_h_p90_m": coast2_h_p90,
        "coast2km_slope_med_deg": coast2_sl_med,
        "coast5km_h_med_m": coast5_h_med,
        **relief_stats,
        "dog_05_1km_m": dog_rms[0],
        "dog_1_2km_m": dog_rms[1],
        "dog_2_4km_m": dog_rms[2],
        "dog_4_8km_m": dog_rms[3],
        "dog_8_16km_m": dog_rms[4],
        "dog_16_32km_m": dog_rms[5],
        "dog_32_64km_m": dog_rms[6],
        "hurst_H_1_32km": hurst_H,
        **crest_spacing(h),
        "ridge_drop_med_m": ridge_drop_med,
        "ridge_drop_p90_m": ridge_drop_p90,
        "valley_incision_8km_med_m": val_incision_med,
        "valley_incision_8km_p90_m": val_incision_p90,
        "drainage_density_25km2": dd_25,
        "drainage_density_100km2": dd_100,
        "drainage_density_500km2": dd_500,
        "divide_to_stream25_med_km": float(np.median(d25_vals)) if d25_vals.size else 0.0,
        "divide_to_stream25_cv": float(d25_vals.std() / max(d25_vals.mean(), 1e-6)) if d25_vals.size else 0.0,
        "hand_25km2_med_m": float(np.median(h25_vals)) if h25_vals.size else 0.0,
        "hand_25km2_p90_m": float(np.percentile(h25_vals, 90)) if h25_vals.size else 0.0,
        "hand_100km2_med_m": float(np.median(h100_vals)) if h100_vals.size else 0.0,
        "floodplain_pct": float(100.0 * fp_mask.sum() / max(land_n, 1)),
        "max_basin_km2": max_basin_km2,
        "max_river_km": max_river_km,
        "lake_area_pct_of_land": float(lake_pct_of_land),
        "coast_perim_over_sqrtA": coast["coast_perim_over_sqrtA"],
        "largest_land_km2": coast["largest_land_km2"],
        "largest_land_compactness": coast["largest_land_compactness"],
        "coast_len_ratio_05km_to_8km": coast["coast_len_ratio_05km_to_8km"],
        "coast_len_ratio_1km_to_16km": coast["coast_len_ratio_1km_to_16km"],
        "coast_len_ratio_1km_to_64km": coast["coast_len_ratio_1km_to_64km"],
        "coast_fractal_D_05_4km": coast["coast_fractal_D_05_4km"],
        "coast_fractal_D_1_32km": coast["coast_fractal_D_1_32km"],
        "coast_fractal_D_4_64km": coast["coast_fractal_D_4_64km"],
        **{f"lc_{k}": v for k, v in lc.items()},
        "sat_green_dominant_pct": sat_green,
        "sat_ochre_brown_pct": sat_ochre,
        # Nested curves for plotting & JSON archiving (stripped when writing flat CSV)
        "_curves": {
            "hypso_curve": hypso_curve,
            "slope_ccdf": sl_ccdf,
            "dog_bands_km": dog_bands_km,
            "dog_rms_m": dog_rms,
            "coast_scales_km": coast["coast_scales_km"],
            "coast_coarse_perims_km": coast["coast_coarse_perims_km"],
        },
    }
    return res, {"ocean": oc, "lake": lake_mask, "area": area, "slope_deg": slope_deg, "h": h}


def measure_rgb_dominance(rgb_u8, mask):
    rgb = rgb_u8[mask].astype(np.float32) / 255.0
    if rgb.shape[0] == 0:
        return float("nan"), float("nan")
    r, g, b = rgb[:, 0], rgb[:, 1], rgb[:, 2]
    gd = float(100.0 * ((g > r + 0.015) & (g > b + 0.015)).mean())
    oc = float(100.0 * ((r > g + 0.015) & (r > b + 0.030)).mean())
    return gd, oc


# ---- Identical Map & Chart Renderers -------------------------------------------------------

def compute_hillshade(h, exag=2.4):
    gx = np.zeros_like(h)
    gz = np.zeros_like(h)
    k = exag / (2.0 * CELL_M)
    gx[:, 1:-1] = (h[:, 2:] - h[:, :-2]) * k
    gz[1:-1, :] = (h[2:, :] - h[:-2, :]) * k
    inv_len = 1.0 / np.sqrt(gx * gx + 1.0 + gz * gz)
    sx, sy, sz = np.array([-0.65, 0.58, -0.49]) / math.sqrt(0.65**2 + 0.58**2 + 0.49**2)
    dot = np.maximum((-gx * sx + sy - gz * sz) * inv_len, 0.0)
    shade = np.clip(0.42 + 0.85 * dot, 0.25, 1.28)
    mean_nb = h.copy()
    mean_nb[1:-1, 1:-1] = 0.25 * (h[1:-1, :-2] + h[1:-1, 2:] + h[:-2, 1:-1] + h[2:, 1:-1])
    shade *= np.clip(1.0 + (h - mean_nb) / 320.0, 0.82, 1.14)
    return shade


def render_relief_map(h, ocean, lake_mask, area, out_size=512):
    shade = compute_hillshade(h, exag=2.4)
    depth = np.maximum(-h, 0.0)
    t_sh = np.clip(depth / 220.0, 0.0, 1.0)[..., None]
    shelf = (1 - t_sh) * np.array([0.34, 0.64, 0.76]) + t_sh * np.array([0.15, 0.38, 0.58])
    t_dp = np.clip(np.log(np.maximum(depth, 200.0) / 200.0) / math.log(35.0), 0.0, 1.0)[..., None]
    deep = (1 - t_dp) * np.array([0.15, 0.38, 0.58]) + t_dp * np.array([0.03, 0.09, 0.24])
    oc_col = np.where((depth < 220.0)[..., None], shelf, deep) * np.clip(0.85 + 0.28 * (shade - 0.75), 0.7, 1.15)[..., None]

    t = np.clip(np.maximum(h, 0.0) / 4200.0, 0.0, 1.0)
    w0 = np.clip(t * 4.0, 0.0, 1.0)[..., None]
    c0 = (1 - w0) * np.array([0.28, 0.54, 0.26]) + w0 * np.array([0.66, 0.60, 0.36])
    w1 = np.clip((t - 0.22) * 2.6, 0.0, 1.0)[..., None]
    c1 = (1 - w1) * c0 + w1 * np.array([0.54, 0.38, 0.26])
    w2 = np.clip((t - 0.62) * 3.0, 0.0, 1.0)[..., None]
    land_col = ((1 - w2) * c1 + w2 * np.array([0.94, 0.94, 0.96])) * shade[..., None]

    img = np.where(ocean[..., None], oc_col, land_col)
    riv = (~ocean) & (~lake_mask) & (area >= 120.0)
    r_str = np.where(riv, np.clip(np.log10(np.maximum(area, 120.0) / 60.0) / 2.8, 0.25, 1.0), 0.0)
    r_big = (~ocean) & (~lake_mask) & (area >= 1200.0)
    if r_big.any():
        r_str = np.maximum(r_str, ndimage.maximum_filter(np.where(r_big, r_str, 0.0), size=3) * 0.85)
    alpha = np.clip(r_str * 0.9, 0.0, 0.92)[..., None]
    img = img * (1 - alpha) + np.array([0.09, 0.32, 0.66]) * alpha
    img[lake_mask] = np.array([0.12, 0.48, 0.80])
    coast = (~ocean) & (np.roll(ocean, 1, 0) | np.roll(ocean, -1, 0) | np.roll(ocean, 1, 1) | np.roll(ocean, -1, 1))
    img[coast] *= 0.62
    pil = Image.fromarray((np.clip(img, 0, 1) * 255).astype(np.uint8))
    return pil.resize((out_size, out_size), Image.Resampling.LANCZOS) if out_size != N else pil


def render_fallback_natural_map(odin, ocean, lake_mask, area, biome_enum, nat_colors):
    """Render a naturalistic satellite-style map directly from continent-*.bin when no game binary is available."""
    h = odin["h"]
    shade = compute_hillshade(h, exag=2.4)
    depth = np.maximum(-h, 0.0)
    t_sh = np.clip(depth / 220.0, 0.0, 1.0)[..., None]
    shelf = (1 - t_sh) * np.array([0.34, 0.64, 0.76]) + t_sh * np.array([0.15, 0.38, 0.58])
    t_dp = np.clip(np.log(np.maximum(depth, 200.0) / 200.0) / math.log(35.0), 0.0, 1.0)[..., None]
    deep = (1 - t_dp) * np.array([0.15, 0.38, 0.58]) + t_dp * np.array([0.03, 0.09, 0.24])
    oc_col = np.where((depth < 220.0)[..., None], shelf, deep) * np.clip(0.85 + 0.28 * (shade - 0.75), 0.7, 1.15)[..., None]

    lut = np.zeros((256, 3), dtype=np.float32)
    lut[:] = (0.45, 0.48, 0.35)
    for i, bname in enumerate(biome_enum):
        lut[i] = nat_colors.get(bname, DEFAULT_BIOME_NATURAL.get(bname, (0.45, 0.48, 0.35)))
    land_col = lut[odin["biome"]] * shade[..., None]
    img = np.where(ocean[..., None], oc_col, land_col)
    riv = (~ocean) & (~lake_mask) & (area >= 120.0)
    alpha = np.where(riv, np.clip(np.log10(np.maximum(area, 120.0) / 60.0) / 2.8, 0.25, 0.90), 0.0)[..., None]
    img = img * (1 - alpha) + np.array([0.10, 0.30, 0.58]) * alpha
    img[lake_mask] = np.array([0.12, 0.44, 0.74])
    return (np.clip(img, 0, 1) * 255).astype(np.uint8)


def pick_mountain_crop(aux):
    sl, ar, h, oc = aux["slope_deg"], aux["area"], aux["h"], aux["ocean"]
    best_score, bx, by = -1.0, N // 2, N // 2
    for y in range(256, N - 256, 64):
        for x in range(256, N - 256, 64):
            if (~oc[y - 128:y + 128, x - 128:x + 128]).mean() < 0.45:
                continue
            s90 = float(np.percentile(sl[y - 128:y + 128, x - 128:x + 128], 90))
            rmax = float(h[y - 128:y + 128, x - 128:x + 128].max())
            rivs = int((ar[y - 128:y + 128, x - 128:x + 128] >= 200.0).sum())
            sc = s90 * 100.0 + rmax * 0.4 + min(rivs, 200) * 2.0
            if sc > best_score:
                best_score, bx, by = sc, x, y
    return bx, by


def render_hillshade_crop(h, ocean, lake_mask, area, cx, cy, half_px=128, out_size=512):
    x0 = max(0, min(N - 2 * half_px, cx - half_px))
    y0 = max(0, min(N - 2 * half_px, cy - half_px))
    sub_h = h[y0:y0 + 2 * half_px, x0:x0 + 2 * half_px]
    sub_oc = ocean[y0:y0 + 2 * half_px, x0:x0 + 2 * half_px]
    sub_lk = lake_mask[y0:y0 + 2 * half_px, x0:x0 + 2 * half_px]
    sub_ar = area[y0:y0 + 2 * half_px, x0:x0 + 2 * half_px]

    gx = np.zeros_like(sub_h)
    gz = np.zeros_like(sub_h)
    k = 2.0 / (2.0 * CELL_M)
    gx[:, 1:-1] = (sub_h[:, 2:] - sub_h[:, :-2]) * k
    gz[1:-1, :] = (sub_h[2:, :] - sub_h[:-2, :]) * k
    inv_len = 1.0 / np.sqrt(gx * gx + 1.0 + gz * gz)
    sx, sy, sz = np.array([-0.7, 0.55, -0.45]) / math.sqrt(0.7**2 + 0.55**2 + 0.45**2)
    shade = np.clip(0.32 + 0.80 * np.maximum((-gx * sx + sy - gz * sz) * inv_len, 0.0), 0.15, 1.05)

    t = np.clip(np.maximum(sub_h, 0.0) / 3600.0, 0.0, 1.0)[..., None]
    base = (1 - t) * np.array([0.84, 0.85, 0.78]) + t * np.array([0.97, 0.97, 0.99])
    mid = np.exp(-((sub_h - 1400.0) / 850.0) ** 2)[..., None] * 0.25
    col = (base * (1 - mid) + np.array([0.74, 0.62, 0.50]) * mid) * shade[..., None]
    col[sub_oc] = np.array([0.16, 0.34, 0.54]) * np.clip(0.85 + 0.25 * (shade[sub_oc] - 0.7), 0.7, 1.1)[..., None]
    col[sub_lk] = np.array([0.16, 0.50, 0.80])
    riv = (~sub_oc) & (~sub_lk) & (sub_ar >= 50.0)
    r_a = np.where(riv, np.clip(np.log10(np.maximum(sub_ar, 50.0) / 25.0) / 2.6, 0.28, 0.92), 0.0)[..., None]
    col = col * (1 - r_a) + np.array([0.08, 0.34, 0.72]) * r_a
    return Image.fromarray((np.clip(col, 0, 1) * 255).astype(np.uint8)).resize((out_size, out_size), Image.Resampling.BICUBIC)


def get_font(size, bold=False):
    candidates = (
        ["/usr/share/fonts/dejavu-sans-fonts/DejaVuSans-Bold.ttf",
         "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
         "/usr/share/fonts/liberation-sans/LiberationSans-Bold.ttf",
         "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
         "/Library/Fonts/Arial Bold.ttf"]
        if bold else
        ["/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
         "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
         "/usr/share/fonts/liberation-sans/LiberationSans-Regular.ttf",
         "/System/Library/Fonts/Supplemental/Arial.ttf",
         "/Library/Fonts/Arial.ttf"]
    )
    for p in candidates:
        if os.path.exists(p):
            try:
                return ImageFont.truetype(p, size)
            except OSError:
                pass
    return ImageFont.load_default()


def make_grid_sheet(tiles, labels, title, out_path, cols=4, rows=2, tile_sz=512):
    pad, hdr, lbl_h = 16, 52, 26
    W = pad + cols * (tile_sz + pad)
    H = hdr + rows * (tile_sz + lbl_h + pad) + pad
    sheet = Image.new("RGB", (W, H), (24, 26, 30))
    d = ImageDraw.Draw(sheet)
    d.text((pad, 14), title, fill=(242, 244, 248), font=get_font(22, bold=True))
    f_l = get_font(15, bold=True)
    for idx, (im, lbl) in enumerate(zip(tiles, labels)):
        r, c = divmod(idx, cols)
        x = pad + c * (tile_sz + pad)
        y = hdr + r * (tile_sz + lbl_h + pad)
        if im.size != (tile_sz, tile_sz):
            im = im.resize((tile_sz, tile_sz), Image.Resampling.LANCZOS)
        sheet.paste(im, (x, y + lbl_h))
        d.text((x + 4, y + 3), lbl, fill=(230, 234, 240), font=f_l)
    sheet.save(out_path, optimize=True)


def draw_6panel_charts(real_res, odin_res, out_path, before_json=None):
    W, H = 1920, 1260
    img = Image.new("RGB", (W, H), (252, 252, 250))
    d = ImageDraw.Draw(img)
    f_title, f_sub = get_font(22, bold=True), get_font(16, bold=True)
    f_lbl, f_sm = get_font(13, bold=False), get_font(11, bold=False)

    seed_str = ", ".join(o["name"].replace("Odincraft ", "") for o in odin_res)
    d.text((32, 16), f"Real Earth 1,049 km Continents (Terrarium + MODIS 500 m) vs. Odincraft 512 m ({seed_str})", fill=(15, 18, 22), font=f_title)

    REAL_COLORS = [(26, 110, 210), (0, 148, 130), (140, 62, 185), (195, 48, 72)]
    ODIN_COLOR = (232, 112, 36)
    ODIN_S7_COLOR = (210, 42, 18)
    BEFORE_COLOR = (130, 132, 136)

    # Optional before median curve record
    before_med = None
    if before_json and before_json.get("odincraft"):
        bo = before_json["odincraft"]
        if all("_curves" in r for r in bo):
            before_med = {
                "hypso_curve": np.median([r["_curves"]["hypso_curve"] for r in bo], axis=0).tolist(),
                "slope_ccdf": np.median([r["_curves"]["slope_ccdf"] for r in bo], axis=0).tolist(),
                "dog_bands_km": bo[0]["_curves"]["dog_bands_km"],
                "dog_rms_m": np.median([r["_curves"]["dog_rms_m"] for r in bo], axis=0).tolist(),
                "coast_scales_km": bo[0]["_curves"]["coast_scales_km"],
                "coast_coarse_perims_km": np.median([r["_curves"]["coast_coarse_perims_km"] for r in bo], axis=0).tolist(),
                "relief_p90": [float(np.median([r[f"relief_{w}km_p90"] for r in bo])) for w in (2, 8, 32, 128)],
            }

    def draw_dashed(pts, color, width=2, dash=8, gap=5):
        for i in range(len(pts) - 1):
            x0, y0 = pts[i]
            x1, y1 = pts[i + 1]
            dist = math.hypot(x1 - x0, y1 - y0)
            if dist < 1e-3:
                continue
            for s in range(int(dist / (dash + gap)) + 1):
                t0 = s * (dash + gap) / dist
                t1 = min((s * (dash + gap) + dash) / dist, 1.0)
                if t0 >= 1.0:
                    break
                d.line([(x0 + (x1 - x0) * t0, y0 + (y1 - y0) * t0),
                        (x0 + (x1 - x0) * t1, y0 + (y1 - y0) * t1)], fill=color, width=width)

    lx, ly = 32, 50
    for i, r in enumerate(real_res):
        d.line([(lx, ly + 8), (lx + 24, ly + 8)], fill=REAL_COLORS[i], width=3)
        d.text((lx + 30, ly), r["name"] + " (Real)", fill=(25, 25, 25), font=f_lbl)
        lx += 190
    d.line([(lx, ly + 8), (lx + 24, ly + 8)], fill=ODIN_S7_COLOR, width=3)
    d.text((lx + 30, ly), "Odincraft Seed 7", fill=(25, 25, 25), font=f_lbl)
    lx += 165
    draw_dashed([(lx, ly + 8), (lx + 24, ly + 8)], ODIN_COLOR, width=2, dash=5, gap=4)
    d.text((lx + 30, ly), "Other Odincraft seeds", fill=(25, 25, 25), font=f_lbl)
    if before_med is not None:
        lx += 195
        draw_dashed([(lx, ly + 8), (lx + 24, ly + 8)], BEFORE_COLOR, width=2, dash=3, gap=3)
        d.text((lx + 30, ly), "Before (med)", fill=(70, 70, 70), font=f_lbl)

    def panel_box(col, row):
        pw, ph = 595, 535
        x0, y0 = 32 + col * (pw + 36), 86 + row * (ph + 42)
        d.rectangle([x0, y0, x0 + pw, y0 + ph], fill=(255, 255, 255), outline=(215, 214, 208), width=1)
        return x0, y0, pw, ph

    def plot_frame(x0, y0, pw, ph, title, xlabel, ylabel):
        d.text((x0 + 14, y0 + 10), title, fill=(18, 22, 28), font=f_sub)
        px0, py0, px1, py1 = x0 + 72, y0 + 54, x0 + pw - 22, y0 + ph - 52
        d.rectangle([px0, py0, px1, py1], outline=(185, 184, 178), width=1)
        d.text((px0 + (px1 - px0) // 2 - 75, y0 + ph - 24), xlabel, fill=(70, 70, 70), font=f_lbl)
        d.text((x0 + 14, y0 + 34), ylabel, fill=(85, 85, 85), font=f_sm)
        return px0, py0, px1, py1

    # Panel A: Hypsometric Curve
    x0, y0, pw, ph = panel_box(0, 0)
    px0, py0, px1, py1 = plot_frame(x0, y0, pw, ph, "A. Hypsometric Curve (Land Elevation vs Area %)", "% of Land Higher Than Elevation", "Elev (m)")
    ymax = 4000.0
    for yv in [0, 500, 1000, 1500, 2000, 2500, 3000, 3500, 4000]:
        yy = py1 - (yv / ymax) * (py1 - py0)
        d.line([(px0, yy), (px1, yy)], fill=(238, 238, 234))
        d.text((px0 - 44, yy - 7), f"{yv}", fill=(95, 95, 95), font=f_sm)
    for xv in [0, 20, 40, 60, 80, 100]:
        xx = px0 + (xv / 100.0) * (px1 - px0)
        d.line([(xx, py0), (xx, py1)], fill=(238, 238, 234))
        d.text((xx - 10, py1 + 6), f"{xv}%", fill=(95, 95, 95), font=f_sm)
    hypso_pts = lambda hc: [(px0 + ((100 - q) / 100.0) * (px1 - px0), py1 - min(e / ymax, 1.0) * (py1 - py0)) for q, e in enumerate(hc)]
    if before_med:
        draw_dashed(hypso_pts(before_med["hypso_curve"]), BEFORE_COLOR, width=2, dash=3, gap=4)
    for i, r in enumerate(real_res):
        d.line(hypso_pts(r["_curves"]["hypso_curve"]), fill=REAL_COLORS[i], width=3)
    for o in odin_res:
        pts = hypso_pts(o["_curves"]["hypso_curve"])
        draw_dashed(pts, ODIN_S7_COLOR if "Seed 7" in o["name"] else ODIN_COLOR, width=3 if "Seed 7" in o["name"] else 2, dash=10 if "Seed 7" in o["name"] else 6, gap=4)

    # Panel B: Slope CCDF
    x0, y0, pw, ph = panel_box(1, 0)
    px0, py0, px1, py1 = plot_frame(x0, y0, pw, ph, "B. Slope Distribution at 512 m Cells (% Land >= Slope)", "Slope (degrees)", "% Land (log)")
    ly_min, ly_max = math.log10(0.05), math.log10(100.0)
    for yv in [0.1, 0.5, 1, 5, 10, 25, 50, 100]:
        yy = py1 - (math.log10(yv) - ly_min) / (ly_max - ly_min) * (py1 - py0)
        d.line([(px0, yy), (px1, yy)], fill=(238, 238, 234))
        d.text((px0 - 44, yy - 7), f"{yv}%", fill=(95, 95, 95), font=f_sm)
    for xv in [0, 5, 10, 15, 20, 25]:
        xx = px0 + (xv / 25.0) * (px1 - px0)
        d.line([(xx, py0), (xx, py1)], fill=(238, 238, 234))
        d.text((xx - 8, py1 + 6), f"{xv}°", fill=(95, 95, 95), font=f_sm)
    sl_bins = np.linspace(0, 30, 61)
    def sl_pts(ccdf):
        return [(px0 + (b / 25.0) * (px1 - px0), py1 - (math.log10(v) - ly_min) / (ly_max - ly_min) * (py1 - py0))
                for b, v in zip(sl_bins, ccdf) if b <= 25.0 and v >= 0.05]
    if before_med:
        draw_dashed(sl_pts(before_med["slope_ccdf"]), BEFORE_COLOR, width=2, dash=3, gap=4)
    for i, r in enumerate(real_res):
        d.line(sl_pts(r["_curves"]["slope_ccdf"]), fill=REAL_COLORS[i], width=3)
    for o in odin_res:
        pts = sl_pts(o["_curves"]["slope_ccdf"])
        draw_dashed(pts, ODIN_S7_COLOR if "Seed 7" in o["name"] else ODIN_COLOR, width=3 if "Seed 7" in o["name"] else 2, dash=10 if "Seed 7" in o["name"] else 6, gap=4)

    # Panel C: Multi-Scale DoG Roughness Spectrum
    x0, y0, pw, ph = panel_box(2, 0)
    px0, py0, px1, py1 = plot_frame(x0, y0, pw, ph, "C. Multi-Scale Roughness Spectrum (DoG RMS vs Scale)", "Wavelength Band Midpoint (km, log)", "RMS (m, log)")
    lx_min, lx_max = math.log10(0.5), math.log10(64.0)
    ly_min, ly_max = math.log10(2.0), math.log10(400.0)
    for yv in [5, 10, 20, 50, 100, 200, 400]:
        yy = py1 - (math.log10(yv) - ly_min) / (ly_max - ly_min) * (py1 - py0)
        d.line([(px0, yy), (px1, yy)], fill=(238, 238, 234))
        d.text((px0 - 40, yy - 7), f"{yv}", fill=(95, 95, 95), font=f_sm)
    for xv in [0.5, 1, 2, 4, 8, 16, 32, 64]:
        xx = px0 + (math.log10(xv) - lx_min) / (lx_max - lx_min) * (px1 - px0)
        d.line([(xx, py0), (xx, py1)], fill=(238, 238, 234))
        d.text((xx - 10, py1 + 6), f"{xv}", fill=(95, 95, 95), font=f_sm)
    def dog_pts(bands, rms):
        return [(px0 + (math.log10(math.sqrt(a * b)) - lx_min) / (lx_max - lx_min) * (px1 - px0),
                 py1 - (math.log10(max(v, 2.0)) - ly_min) / (ly_max - ly_min) * (py1 - py0))
                for (a, b), v in zip(bands, rms)]
    if before_med:
        draw_dashed(dog_pts(before_med["dog_bands_km"], before_med["dog_rms_m"]), BEFORE_COLOR, width=2, dash=3, gap=4)
    for i, r in enumerate(real_res):
        d.line(dog_pts(r["_curves"]["dog_bands_km"], r["_curves"]["dog_rms_m"]), fill=REAL_COLORS[i], width=3)
    for o in odin_res:
        pts = dog_pts(o["_curves"]["dog_bands_km"], o["_curves"]["dog_rms_m"])
        draw_dashed(pts, ODIN_S7_COLOR if "Seed 7" in o["name"] else ODIN_COLOR, width=3 if "Seed 7" in o["name"] else 2, dash=10 if "Seed 7" in o["name"] else 6, gap=4)

    # Panel D: Local Relief p90 Across Scales
    x0, y0, pw, ph = panel_box(0, 1)
    px0, py0, px1, py1 = plot_frame(x0, y0, pw, ph, "D. Local Relief (p90 Elev Range) Across Scales", "Window Size (km)", "p90 Relief (m)")
    ymax = 3200.0
    for yv in [0, 500, 1000, 1500, 2000, 2500, 3000]:
        yy = py1 - (yv / ymax) * (py1 - py0)
        d.line([(px0, yy), (px1, yy)], fill=(238, 238, 234))
        d.text((px0 - 44, yy - 7), f"{yv}", fill=(95, 95, 95), font=f_sm)
    ws = [2, 8, 32, 128]
    wx = [px0 + (i + 0.5) / 4.0 * (px1 - px0) for i in range(4)]
    for xx, w in zip(wx, ws):
        d.line([(xx, py0), (xx, py1)], fill=(238, 238, 234))
        d.text((xx - 16, py1 + 6), f"{w} km", fill=(95, 95, 95), font=f_sm)
    rel_pts = lambda vals: [(xx, py1 - min(v / ymax, 1.0) * (py1 - py0)) for xx, v in zip(wx, vals)]
    if before_med:
        draw_dashed(rel_pts(before_med["relief_p90"]), BEFORE_COLOR, width=2, dash=3, gap=4)
    for i, r in enumerate(real_res):
        pts = rel_pts([r[f"relief_{w}km_p90"] for w in ws])
        d.line(pts, fill=REAL_COLORS[i], width=3)
        for px, py in pts:
            d.ellipse([px - 4, py - 4, px + 4, py + 4], fill=REAL_COLORS[i])
    for o in odin_res:
        pts = rel_pts([o[f"relief_{w}km_p90"] for w in ws])
        draw_dashed(pts, ODIN_S7_COLOR if "Seed 7" in o["name"] else ODIN_COLOR, width=3 if "Seed 7" in o["name"] else 2, dash=10 if "Seed 7" in o["name"] else 6, gap=4)

    # Panel E: Coastline Fractal Scaling
    x0, y0, pw, ph = panel_box(1, 1)
    px0, py0, px1, py1 = plot_frame(x0, y0, pw, ph, "E. Coastline Fractal Scaling (Length vs 64 km Grid)", "Grid Ruler Scale (km, log)", "Length / L(64km)")
    lx_min, lx_max = math.log10(0.5), math.log10(65.536)
    ymax = 5.5
    for yv in [1, 2, 3, 4, 5]:
        yy = py1 - ((yv - 0.8) / (ymax - 0.8)) * (py1 - py0)
        d.line([(px0, yy), (px1, yy)], fill=(238, 238, 234))
        d.text((px0 - 34, yy - 7), f"{yv}.0x", fill=(95, 95, 95), font=f_sm)
    for xv in [0.5, 1, 2, 4, 8, 16, 32, 64]:
        xx = px0 + (math.log10(xv) - lx_min) / (lx_max - lx_min) * (px1 - px0)
        d.line([(xx, py0), (xx, py1)], fill=(238, 238, 234))
        d.text((xx - 10, py1 + 6), f"{xv}", fill=(95, 95, 95), font=f_sm)
    def coast_pts(scales, perims):
        base = max(perims[-1], 1.0)
        return [(px0 + (math.log10(s) - lx_min) / (lx_max - lx_min) * (px1 - px0),
                 py1 - ((min(p / base, ymax) - 0.8) / (ymax - 0.8)) * (py1 - py0))
                for s, p in zip(scales, perims)]
    if before_med:
        draw_dashed(coast_pts(before_med["coast_scales_km"], before_med["coast_coarse_perims_km"]), BEFORE_COLOR, width=2, dash=3, gap=4)
    for i, r in enumerate(real_res):
        d.line(coast_pts(r["_curves"]["coast_scales_km"], r["_curves"]["coast_coarse_perims_km"]), fill=REAL_COLORS[i], width=3)
    for o in odin_res:
        pts = coast_pts(o["_curves"]["coast_scales_km"], o["_curves"]["coast_coarse_perims_km"])
        draw_dashed(pts, ODIN_S7_COLOR if "Seed 7" in o["name"] else ODIN_COLOR, width=3 if "Seed 7" in o["name"] else 2, dash=10 if "Seed 7" in o["name"] else 6, gap=4)

    # Panel F: Land-Cover Stacked Bars
    x0, y0, pw, ph = panel_box(2, 1)
    px0, py0, px1, py1 = plot_frame(x0, y0, pw, ph, "F. Land Cover % of Land (Real MODIS 500 m vs Odincraft)", "Region / Seed", "% of Land")
    cats = [
        ("lc_dense_forest_pct",    "Forest",        (38, 125, 58)),
        ("lc_shrub_savanna_pct",   "Shrub/Steppe",  (178, 162, 92)),
        ("lc_grassland_pct",       "Grassland",     (218, 190, 108)),
        ("lc_cropland_mosaic_pct", "Plain/Crop",    (235, 224, 148)),
        ("lc_barren_rock_pct",     "Barren/Tundra", (166, 150, 134)),
        ("lc_wetland_pct",         "Wetland/Alluv", (82, 152, 138)),
        ("lc_snow_ice_pct",        "Snow/Ice",      (232, 238, 246)),
        ("lc_lake_pct",            "Inland Lake",   (45, 128, 205)),
    ]
    all_bars = real_res + odin_res[:min(len(odin_res), 5)]
    bar_w = (px1 - px0) / len(all_bars)
    d.line([(px0 + len(real_res) * bar_w, py0), (px0 + len(real_res) * bar_w, py1)], fill=(60, 60, 60), width=2)
    for yv in [0, 25, 50, 75, 100]:
        yy = py1 - (yv / 100.0) * (py1 - py0)
        d.line([(px0, yy), (px1, yy)], fill=(238, 238, 234))
        d.text((px0 - 38, yy - 7), f"{yv}%", fill=(95, 95, 95), font=f_sm)
    for bi, rec in enumerate(all_bars):
        bx0, bx1 = px0 + bi * bar_w + 6, px0 + (bi + 1) * bar_w - 6
        cur_y = py1
        for ck, _, col in cats:
            pct = rec.get(ck, 0.0)
            if pct <= 0.05:
                continue
            ny = max(py0, cur_y - (pct / 100.0) * (py1 - py0))
            d.rectangle([bx0, ny, bx1, cur_y], fill=col)
            cur_y = ny
        short = (rec["name"].replace("Odincraft ", "").replace(", Japan", "")
                 .replace("New Zealand", "NZ").replace("N. Patagonia", "Patag.").replace("Pacific NW", "PNW"))
        d.text((bx0, py1 + 6), short, fill=(35, 35, 35), font=f_sm)
    ly_f, lx_f = py0 + 4, px0 + 6
    d.rectangle([lx_f - 4, ly_f - 2, px1 - 4, ly_f + 36], fill=(255, 255, 255), outline=(210, 210, 205))
    for ci, (_, cname, col) in enumerate(cats):
        cx_l, cy_l = lx_f + (ci % 4) * 124, ly_f + (ci // 4) * 17
        d.rectangle([cx_l, cy_l + 2, cx_l + 11, cy_l + 13], fill=col, outline=(120, 120, 120))
        d.text((cx_l + 15, cy_l), cname, fill=(30, 30, 30), font=f_sm)

    img.save(out_path, optimize=True)


# ---- Summary Table & CSV Writer ------------------------------------------------------------

SUMMARY_ROWS = [
    ("Land area (km²)",                   "land_km2",                  "{:.0f}"),
    ("Land % of 1,099,512 km²",           "land_pct",                  "{:.1f}"),
    ("Peak elevation (m)",                "elev_max_m",                "{:.0f}"),
    ("Mean elevation (m)",                "elev_mean_m",               "{:.0f}"),
    ("Median elevation p50 (m)",          "elev_p50_m",                "{:.0f}"),
    ("p90 elevation (m)",                 "elev_p90_m",                "{:.0f}"),
    ("p99 elevation (m)",                 "elev_p99_m",                "{:.0f}"),
    ("Hypsometric integral (mean/max)",   "hypso_integral_max",        "{:.2f}"),
    ("Hypso 0–100 m (%)",                 "hypso_0_100m_pct",          "{:.1f}"),
    ("Hypso 100–300 m (%)",               "hypso_100_300m_pct",        "{:.1f}"),
    ("Hypso 300–800 m (%)",               "hypso_300_800m_pct",        "{:.1f}"),
    ("Hypso 800–1500 m (%)",              "hypso_800_1500m_pct",       "{:.1f}"),
    ("Hypso 1500–2500 m (%)",             "hypso_1500_2500m_pct",      "{:.1f}"),
    ("Hypso >2500 m (%)",                 "hypso_gt2500m_pct",         "{:.1f}"),
    ("Slope p50 (°)",                     "slope_p50_deg",             "{:.2f}"),
    ("Slope p90 (°)",                     "slope_p90_deg",             "{:.2f}"),
    ("Slope p99 (°)",                     "slope_p99_deg",             "{:.2f}"),
    ("Slope contrast p90/p50",            "slope_p90_over_p50",        "{:.2f}"),
    ("Flat land <1° (%)",                 "slope_flat_lt1_pct",        "{:.1f}"),
    ("Gentle rolling 1–5° (%)",           "slope_gentle_1_5_pct",      "{:.1f}"),
    ("Steep land >10° (%)",               "slope_steep_gt10_pct",      "{:.1f}"),
    ("Very steep land >20° (%)",          "slope_steep_gt20_pct",      "{:.1f}"),
    ("Coast 0–2 km height p90 (m)",       "coast2km_h_p90_m",          "{:.0f}"),
    ("Local relief 2 km p90 (m)",         "relief_2km_p90",            "{:.0f}"),
    ("Local relief 8 km p90 (m)",         "relief_8km_p90",            "{:.0f}"),
    ("Local relief 32 km p90 (m)",        "relief_32km_p90",           "{:.0f}"),
    ("Local relief 128 km p90 (m)",       "relief_128km_p90",          "{:.0f}"),
    ("DoG roughness 0.5–1 km RMS (m)",    "dog_05_1km_m",              "{:.1f}"),
    ("DoG roughness 1–2 km RMS (m)",      "dog_1_2km_m",               "{:.1f}"),
    ("DoG roughness 2–4 km RMS (m)",      "dog_2_4km_m",               "{:.1f}"),
    ("DoG roughness 8–16 km RMS (m)",     "dog_8_16km_m",              "{:.1f}"),
    ("DoG roughness 16–32 km RMS (m)",    "dog_16_32km_m",             "{:.1f}"),
    ("Crest spacing p25 (km, ≥200 m)",    "crest_spacing_p25_km",       "{:.1f}"),
    ("Crest spacing p50 (km, ≥200 m)",    "crest_spacing_p50_km",       "{:.1f}"),
    ("Crest spacing p75 (km, ≥200 m)",    "crest_spacing_p75_km",       "{:.1f}"),
    ("Roughness Hurst H (1–32 km)",       "hurst_H_1_32km",            "{:.2f}"),
    ("Ridge crest 4-nbr drop p90 (m)",    "ridge_drop_p90_m",          "{:.1f}"),
    ("Valley incision 8 km p90 (m)",      "valley_incision_8km_p90_m", "{:.0f}"),
    ("Drainage dens ≥25 km² (km/km²)",    "drainage_density_25km2",    "{:.3f}"),
    ("Drainage dens ≥100 km² (km/km²)",   "drainage_density_100km2",   "{:.3f}"),
    ("Divide→stream25 med (km)",          "divide_to_stream25_med_km", "{:.2f}"),
    ("HAND ≥25 km² p90 (m)",              "hand_25km2_p90_m",          "{:.0f}"),
    ("Floodplain (<15 m HAND, <1°) (%)",  "floodplain_pct",            "{:.1f}"),
    ("Max basin in window (km²)",         "max_basin_km2",             "{:.0f}"),
    ("Longest river in window (km)",      "max_river_km",              "{:.0f}"),
    ("Inland lake area (% of land)",      "lake_area_pct_of_land",     "{:.2f}"),
    ("Largest landmass compactness",      "largest_land_compactness",  "{:.2f}"),
    ("Coast len ratio 1 km / 64 km",      "coast_len_ratio_1km_to_64km", "{:.2f}"),
    ("Coast fractal D (1–32 km)",         "coast_fractal_D_1_32km",    "{:.2f}"),
    ("LC: Dense forest (%)",              "lc_dense_forest_pct",       "{:.1f}"),
    ("LC: Open non-forest veg (%)",       "lc_open_nonforest_veg_pct", "{:.1f}"),
    ("LC: Grassland (%)",                 "lc_grassland_pct",          "{:.1f}"),
    ("LC: Shrub/savanna/steppe (%)",      "lc_shrub_savanna_pct",      "{:.1f}"),
    ("LC: Barren/rock/tundra/arid (%)",   "lc_barren_rock_pct",        "{:.1f}"),
    ("LC: Wetland/alluvial (%)",          "lc_wetland_pct",            "{:.1f}"),
    ("LC: Permanent snow/ice (%)",        "lc_snow_ice_pct",           "{:.1f}"),
    ("Sat RGB green-dominant (%)",        "sat_green_dominant_pct",    "{:.1f}"),
    ("Sat RGB ochre/brown (%)",           "sat_ochre_brown_pct",       "{:.1f}"),
]


def load_before_csv(before_dir):
    csv_path = os.path.join(before_dir, "measures.csv")
    if not os.path.exists(csv_path):
        raise FileNotFoundError(f"--before measures.csv not found at {csv_path}")
    by_col = {}
    with open(csv_path, newline="") as f:
        for row in csv.DictReader(f):
            if row.get("world") != "odincraft":
                continue
            for k, v in row.items():
                if k in ("world", "name"):
                    continue
                try:
                    fv = float(v)
                    if not math.isnan(fv):
                        by_col.setdefault(k, []).append(fv)
                except (ValueError, TypeError):
                    pass
    return {k: statistics.median(vs) for k, vs in by_col.items() if vs}


def write_outputs(real_res, odin_res, out_dir, before_dir=None):
    # Read --before baseline before writing outputs (safe even if before_dir == out_dir).
    before_med = load_before_csv(before_dir) if before_dir else None

    # 1. Flat measures.csv
    flat_keys = [k for k in real_res[0].keys() if not k.startswith("_")]
    with open(os.path.join(out_dir, "measures.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=flat_keys)
        w.writeheader()
        for rec in real_res + odin_res:
            w.writerow({k: rec.get(k, "") for k in flat_keys})

    # 2. Full metrics.json (includes curves for future --before runs)
    with open(os.path.join(out_dir, "metrics.json"), "w") as f:
        json.dump({"real": real_res, "odincraft": odin_res}, f, indent=2)

    # 3. Markdown summary.md (with target pass/fail scorecard and optional --before delta columns)
    s7 = next((r for r in odin_res if r["name"] == "Odincraft Seed 7"), odin_res[0])
    s7_lbl = s7["name"].replace("Odincraft ", "")

    lines = ["# Real Earth vs. Odincraft 1,049 km Continent Comparison (512 m Grid)\n"]
    seeds_list = ", ".join(r["name"].replace("Odincraft ", "") for r in odin_res)
    lines.append(f"- **Real Earth references (LAEA 2048×2048 @ 512 m)**: New Zealand, Pacific NW, Honshu (Japan), N. Patagonia")
    lines.append(f"- **Odincraft seeds measured ({len(odin_res)})**: {seeds_list}")
    if before_dir:
        lines.append(f"- **Baseline (`--before`)**: `{before_dir}`")
    lines.append("")

    if before_med:
        lines.append(f"| Metric | NZ | PNW | Honshu | Patag. | {s7_lbl} | Odin med (min–max) | Before (med) | Delta | Target |")
        lines.append("|---|---:|---:|---:|---:|---:|---:|---:|---:|---|")
    else:
        lines.append(f"| Metric | NZ | PNW | Honshu | Patag. | {s7_lbl} | Odin med (min–max) | Target |")
        lines.append("|---|---:|---:|---:|---:|---:|---:|---|")

    n_pass, n_total = 0, 0
    for label, key, fmt in SUMMARY_ROWS:
        rv = [r.get(key, float("nan")) for r in real_res]
        ov = [r.get(key, float("nan")) for r in odin_res if not math.isnan(r.get(key, float("nan")))]
        s7v = s7.get(key, float("nan"))
        fval = lambda v: "–" if math.isnan(v) else fmt.format(v)
        if ov:
            med = statistics.median(ov)
            odin_cell = f"{fval(med)} ({fval(min(ov))}–{fval(max(ov))})" if len(ov) > 1 else fval(med)
        else:
            med = float("nan")
            odin_cell = "–"

        tgt_cell = ""
        if key in TARGET_BANDS and not math.isnan(med):
            lo, hi = TARGET_BANDS[key]
            n_total += 1
            if lo <= med <= hi:
                n_pass += 1
                tgt_cell = f"PASS ({fval(lo)}–{fval(hi)})"
            else:
                tgt_cell = f"**FAR** ({fval(lo)}–{fval(hi)})"

        row_cells = [label] + [fval(v) for v in rv] + [fval(s7v), odin_cell]
        if before_med:
            bv = before_med.get(key, float("nan"))
            delta = med - bv if (not math.isnan(med) and not math.isnan(bv)) else float("nan")
            dstr = "–" if math.isnan(delta) else (("+" if delta >= 0 else "") + fmt.format(delta))
            row_cells += [fval(bv), dstr]
        row_cells.append(tgt_cell)
        lines.append("| " + " | ".join(row_cells) + " |")

    lines.append("")
    scope_lbl = f"{len(odin_res)}-seed median" if len(odin_res) > 1 else s7_lbl
    score_line = f"**Target-band scorecard ({scope_lbl})**: **{n_pass} / {n_total} PASS**"
    if before_med:
        b_pass = sum(
            1 for k, (lo, hi) in TARGET_BANDS.items()
            if k in before_med and not math.isnan(before_med[k]) and lo <= before_med[k] <= hi
        )
        score_line += f" (before: **{b_pass} / {n_total} PASS**, change: **{n_pass - b_pass:+d}**)"
    lines.append(score_line)
    md = "\n".join(lines) + "\n"
    with open(os.path.join(out_dir, "summary.md"), "w") as f:
        f.write(md)
    return md


# ---- Main Entry Point ----------------------------------------------------------------------

def find_game_binary(worlds_dir, explicit_bin, repo_root):
    if explicit_bin:
        return explicit_bin if os.path.isfile(explicit_bin) and os.access(explicit_bin, os.X_OK) else None
    for cand in [
        os.path.join(os.path.dirname(os.path.abspath(worlds_dir)), "odincraft"),
        os.path.join(repo_root, "build", "odincraft"),
    ]:
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def main():
    parser = argparse.ArgumentParser(
        description="Compare Odincraft 512 m continents against 4 real Earth 1,049 km DEM+MODIS+Satellite regions."
    )
    parser.add_argument("worlds_dir", help="Directory containing continent-<seed>-*.bin caches (e.g. build/worlds)")
    parser.add_argument("data_dir", help="External cache directory (outside repo) for Terrarium/MODIS/Esri tiles & libgeom.so")
    parser.add_argument("out_dir", help="Output directory for measures.csv, summary.md, and comparison PNGs")
    parser.add_argument("--seeds", default="7,1,2,3,4", help="Comma-separated Odincraft seeds to compare (default: 7,1,2,3,4)")
    parser.add_argument("--before", default=None, help="Optional previous out_dir to compute before/after deltas")
    parser.add_argument("--binary", default=None, help="Optional path to build/odincraft for exact --continent natural maps")
    parser.add_argument("--no-c", action="store_true", help="Force pure-Python/SciPy hydrology fallback (no C compiler)")
    args = parser.parse_args()

    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    os.makedirs(args.data_dir, exist_ok=True)
    os.makedirs(args.out_dir, exist_ok=True)
    seeds = [int(s.strip()) for s in args.seeds.split(",") if s.strip()]
    assert seeds, "At least one seed must be provided via --seeds"

    lib = load_or_build_libgeom(args.data_dir, disable_c=args.no_c)
    biome_enum, nat_colors = parse_climate_biomes(repo_root)
    game_bin = find_game_binary(args.worlds_dir, args.binary, repo_root)

    # 1. Real Earth regions (download/resample once into data_dir, cache analyzed metrics + rendered tiles!)
    real_cache_dir = os.path.join(args.data_dir, f"real_cache_{REAL_CACHE_VER}_{'c' if lib else 'py'}")
    os.makedirs(real_cache_dir, exist_ok=True)
    real_res = []
    real_relief_tiles, real_sat_tiles, real_crop_tiles = [], [], []
    real_relief_lbls, real_sat_lbls, real_crop_lbls = [], [], []

    for key, name, lat0, lon0, crop_title in REGIONS:
        ensure_real_region(key, name, lat0, lon0, args.data_dir)
        m_cache = os.path.join(real_cache_dir, f"{key}_metrics.json")
        r_cache = os.path.join(real_cache_dir, f"{key}_relief.png")
        c_cache = os.path.join(real_cache_dir, f"{key}_crop.png")
        s_cache = os.path.join(real_cache_dir, f"{key}_sat.png")
        if all(os.path.exists(p) for p in (m_cache, r_cache, c_cache, s_cache)):
            rec = json.load(open(m_cache))
            if "crest_spacing_p50_km" not in rec:
                rec.update(crest_spacing(load_real_region(args.data_dir, key)["h"]))
            real_res.append(rec)
            real_relief_tiles.append(Image.open(r_cache).convert("RGB"))
            real_sat_tiles.append(Image.open(s_cache).convert("RGB"))
            real_crop_tiles.append(Image.open(c_cache).convert("RGB"))
            crop_p90 = rec.get("_crop_p90", 0.0)
        else:
            raw = load_real_region(args.data_dir, key)
            rec, aux = analyze_grid(name, "real", raw["h"], lib, modis=raw["modis"], sat=raw["sat"])
            rel_im = render_relief_map(aux["h"], aux["ocean"], aux["lake"], aux["area"], out_size=512)
            sat_im = Image.fromarray(raw["sat"]).resize((512, 512), Image.Resampling.LANCZOS)
            cx, cy = pick_mountain_crop(aux)
            crop_im = render_hillshade_crop(aux["h"], aux["ocean"], aux["lake"], aux["area"], cx, cy, 128, 512)
            crop_p90 = float(np.percentile(aux["slope_deg"][cy - 128:cy + 128, cx - 128:cx + 128], 90))
            rec["_crop_p90"] = crop_p90
            rel_im.save(r_cache, optimize=True)
            sat_im.save(s_cache, optimize=True)
            crop_im.save(c_cache, optimize=True)
            with open(m_cache, "w") as f:
                json.dump(rec, f)
            real_res.append(rec)
            real_relief_tiles.append(rel_im)
            real_sat_tiles.append(sat_im)
            real_crop_tiles.append(crop_im)
        real_relief_lbls.append(f"REAL: {name} ({rec['land_pct']:.0f}% land, {rec['elev_max_m']:.0f}m, >10°:{rec['slope_steep_gt10_pct']:.1f}%)")
        real_sat_lbls.append(f"REAL SAT: {name} (green {rec['sat_green_dominant_pct']:.0f}%, forest {rec['lc_dense_forest_pct']:.0f}%)")
        real_crop_lbls.append(f"{crop_title} [p90:{crop_p90:.1f}°]")
        print(f"Real [{name:14s}]: land={rec['land_pct']:4.1f}%, peak={rec['elev_max_m']:4.0f}m, "
              f"sl>10°={rec['slope_steep_gt10_pct']:4.1f}%, flat<1°={rec['slope_flat_lt1_pct']:4.1f}%, "
              f"DoG0.5-1={rec['dog_05_1km_m']:4.1f}m, forest={rec['lc_dense_forest_pct']:4.1f}%", flush=True)

    # Compare the same mountain window, even if the highest peak moves.
    before_json = None
    if args.before:
        bj_path = os.path.join(args.before, "metrics.json")
        if os.path.exists(bj_path):
            before_json = json.load(open(bj_path))
    windows = {r["name"]: r["_crop_xy"] for r in (before_json or {}).get("odincraft", [])
               if "_crop_xy" in r}

    # 2. Odincraft continent seeds
    odin_res = []
    odin_relief_tiles, odin_sat_tiles, odin_crop_tiles = [], [], []
    odin_relief_lbls, odin_sat_lbls, odin_crop_lbls = [], [], []

    for seed in seeds:
        # Ask the renderer which cache it used. Newest mtime can refer to
        # a different generator after switching branches or comparing builds.
        cache_name = None
        nat_rgb = None
        if game_bin:
            tmp_png = os.path.join(args.out_dir, f"_tmp_seed{seed}_all.png")
            # Ensure odincraft reads the same worlds_dir cache when possible
            bin_worlds = os.path.join(os.path.dirname(os.path.abspath(game_bin)), "worlds")
            if os.path.abspath(bin_worlds) == os.path.abspath(args.worlds_dir):
                try:
                    result = subprocess.run(
                        [game_bin, f"--seed={seed}", f"--continent={tmp_png}", "--overlay=all"],
                        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                    )
                    for line in result.stdout.splitlines():
                        if line.startswith("continent cache: "):
                            cache_name = os.path.basename(line.removeprefix("continent cache: "))
                    nat_rgb = np.array(Image.open(tmp_png).convert("RGB"), dtype=np.uint8)
                except Exception as e:
                    print(f"[warn] game --continent render failed for seed {seed}: {e}", file=sys.stderr)
                finally:
                    if os.path.exists(tmp_png):
                        os.unlink(tmp_png)
        raw = load_odincraft_continent(args.worlds_dir, seed, cache_name)
        rec, aux = analyze_grid(f"Odincraft Seed {seed}", "odincraft", raw["h"], lib, odin=raw, biome_enum=biome_enum)

        if nat_rgb is None:
            nat_rgb = render_fallback_natural_map(raw, aux["ocean"], aux["lake"], aux["area"], biome_enum, nat_colors)

        gd, oc_pct = measure_rgb_dominance(nat_rgb, (~aux["ocean"]) & (~aux["lake"]))
        rec["sat_green_dominant_pct"] = gd
        rec["sat_ochre_brown_pct"] = oc_pct
        odin_res.append(rec)

        if len(odin_relief_tiles) < 4:
            odin_relief_tiles.append(render_relief_map(aux["h"], aux["ocean"], aux["lake"], aux["area"], out_size=512))
            odin_relief_lbls.append(f"ODINCRAFT Seed {seed} ({rec['land_pct']:.0f}% land, {rec['elev_max_m']:.0f}m, >10°:{rec['slope_steep_gt10_pct']:.1f}%)")
            odin_sat_tiles.append(Image.fromarray(nat_rgb).resize((512, 512), Image.Resampling.LANCZOS))
            odin_sat_lbls.append(f"ODINCRAFT Seed {seed} (green {gd:.0f}%, forest {rec['lc_dense_forest_pct']:.0f}%)")
            cx, cy = windows.get(rec["name"]) or pick_mountain_crop(aux)
            rec["_crop_xy"] = [cx, cy]
            odin_crop_tiles.append(render_hillshade_crop(aux["h"], aux["ocean"], aux["lake"], aux["area"], cx, cy, 128, 512))
            cp90 = float(np.percentile(aux["slope_deg"][cy - 128:cy + 128, cx - 128:cx + 128], 90))
            odin_crop_lbls.append(f"ODINCRAFT Seed {seed}: Range (128 km) [p90:{cp90:.1f}°]")

        print(f"Odin [Seed {seed:9d}]: land={rec['land_pct']:4.1f}%, peak={rec['elev_max_m']:4.0f}m, "
              f"sl>10°={rec['slope_steep_gt10_pct']:4.1f}%, flat<1°={rec['slope_flat_lt1_pct']:4.1f}%, "
              f"DoG0.5-1={rec['dog_05_1km_m']:4.1f}m, forest={rec['lc_dense_forest_pct']:4.1f}% "
              f"(magic={raw['_magic']}, +f32={raw['_extra_f32']})", flush=True)

    # 3. Write the comparison sheets and measurements.
    md = write_outputs(real_res, odin_res, args.out_dir, before_dir=args.before)

    make_grid_sheet(
        real_relief_tiles + odin_relief_tiles,
        real_relief_lbls + odin_relief_lbls,
        "1,049 km Identical Hypsometric + NW Hillshade + Drainage Maps (512 m Grid): Real Earth (Top) vs. Odincraft (Bottom)",
        os.path.join(args.out_dir, "relief-grid.png"),
    )
    make_grid_sheet(
        real_sat_tiles + odin_sat_tiles,
        real_sat_lbls + odin_sat_lbls,
        "1,049 km True-Color Earth Satellite (Esri World Imagery, Top) vs. Odincraft Natural Map (Bottom)",
        os.path.join(args.out_dir, "satellite-vs-natural.png"),
    )
    make_grid_sheet(
        real_crop_tiles + odin_crop_tiles,
        real_crop_lbls + odin_crop_lbls,
        "128 km x 128 km High-Detail Relief Crops (Identical 2x Hillshade, 512 m Cells): Real Earth (Top) vs. Odincraft (Bottom)",
        os.path.join(args.out_dir, "crops-128km.png"),
    )
    draw_6panel_charts(real_res, odin_res, os.path.join(args.out_dir, "curves.png"), before_json=before_json)

    print("\n" + md)
    print(f"Wrote measures.csv, summary.md, metrics.json, relief-grid.png, satellite-vs-natural.png, crops-128km.png, curves.png -> {args.out_dir}")


if __name__ == "__main__":
    main()
