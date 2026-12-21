#!/usr/bin/env python3
"""Compare equally sized mountain windows in the flight terrain and Mapzen Terrain Tiles.

Run from the project root. See tools/README.md for the survey and limitations.
"""

import argparse
import csv
from pathlib import Path
import subprocess

import numpy as np
from PIL import Image
from scipy.ndimage import gaussian_filter, map_coordinates
from scipy.signal import find_peaks

from continents_compare import (
    fetch_mosaic, laea_inverse, latlon_to_merc_px, load_or_build_libgeom,
)

N, CELL = 512, 64
EARTH = {
    "glacier": (48.73, -113.71),
    "montblanc": (45.87, 6.90),
    "cook": (-43.64, 170.18),
    "yosemite": (37.74, -119.59),
    "lauterbrunnen": (46.563, 7.901),
}
# Fixed game coordinates in metres on seed 7, Linux x86-64.
GAME = {
    "north": (153780, -718970),
    "west": (-83900, -651330),
    "valley": (222382, -705666),
    "south": (-175000, -95000),
}


def earth_grid(cache, lat, lon):
    axis = (np.arange(N) - (N - 1) / 2) * CELL
    x, y = np.meshgrid(axis, -axis)
    lat, lon = laea_inverse(x, y, lat, lon)
    z = 12
    x, y = latlon_to_merc_px(lat, lon, z)
    pixels, ox, oy = fetch_mosaic(
        x, y, z,
        lambda z, i, j: f"https://s3.amazonaws.com/elevation-tiles-prod/terrarium/{z}/{i}/{j}.png",
        cache / "tile_cache" / "terrarium12",
    )
    # Terrarium stores height + 32768 as a 16.8 fixed-point number.
    height = (pixels[:, :, 0].astype("f") * 256 + pixels[:, :, 1]
              + pixels[:, :, 2] / 256 - 32768).astype("f")
    if height.min() < -500:
        raise ValueError("Incomplete elevation tiles in an inland mountain window")
    return map_coordinates(gaussian_filter(height, 0.85), [y - oy - .5, x - ox - .5], order=1)


def measure(h, lib):
    """All percentages refer to area in the window, except flat_upper_pct."""
    gy, gx = np.gradient(h, CELL)
    slope = np.hypot(gx, gy)
    high = slope[h > np.percentile(h, 75)]
    # Count independent profile crossings, not distinct summits. Exclude the
    # outer 512 m to leave room to measure both sides of each crest.
    z = gaussian_filter(h, 1)
    lines = np.vstack([z[::8], z.T[::8]])
    drops = []
    for line in lines:
        peaks, _ = find_peaks(line, prominence=400)
        p = peaks[(peaks >= 8) & (peaks < N - 8)]
        drops.extend(line[p] - 0.5 * (line[p - 8] + line[p + 8]))
    metrics = {
        "max_m": h.max(),
        "steep_pct": 100 * np.mean(slope > np.tan(np.deg2rad(30))),
        "flat_upper_pct": 100 * np.mean(high < np.tan(np.deg2rad(10))) if high.size else 0,
        "crests_per_100km": 100000 * len(drops) / (len(lines) * CELL * (N - 16)),
        "median_drop_m": np.median(drops) if drops else np.nan,
    }
    if lib:
        # Flood to the window edge. Natural enclosed lakes count here too.
        fill = np.zeros_like(h)
        lib.run_hydrology(N, CELL, h, np.zeros_like(h, "B"), fill, np.zeros_like(h, "i"),
                          *[np.zeros_like(h) for _ in range(5)])
        metrics["enclosed_pct"] = 100 * np.mean(fill - h > 20)
    return {k: round(float(v), 3) for k, v in metrics.items()}


def relief(h):
    """Give every map the same northwest light and local contrast, no height stretch."""
    gy, gx = np.gradient(h, CELL)
    light = (.55 + .68 * gx + .49 * gy) / np.sqrt(1 + gx * gx + gy * gy)
    shade = (.12 + .68 * light + .12 * (h - gaussian_filter(h, 18)) / 220
             + .09 * (h - gaussian_filter(h, 4)) / 65)
    palette = np.array([[25, 33, 52], [66, 81, 97], [129, 149, 151],
                        [205, 204, 183], [255, 251, 234]])
    rgb = np.stack([np.interp(shade, np.linspace(0, 1, 5), c) for c in palette.T], -1)
    return Image.fromarray(rgb.astype("uint8"))


def valley_widths(h, name):
    """First crossing of each contour on either side of the local bed."""
    # Move the line 120 m between sections. For the game, cross the
    # north-south trunk at z = -712500. In Yosemite cross the Merced
    # approximately north-south, 9 degrees west of the southward axis.
    along = np.arange(-1200, 1201, 120)[:, None]
    across = np.arange(-2880, 2881, 16)[None, :]
    if name == "north":
        x, z = np.broadcast_arrays(across, along - 712500 - GAME[name][1])
    elif name == "yosemite":
        angle = np.deg2rad(99)
        x, z = np.broadcast_arrays(along + across * np.cos(angle), across * np.sin(angle))
    elif name == "lauterbrunnen":
        # Follow the valley 17 degrees west of south. The bed at
        # mid-transect lies 350 m east of the window centre.
        angle = np.deg2rad(17)
        x = across * np.cos(angle) - along * np.sin(angle) + 350
        z = across * np.sin(angle) + along * np.cos(angle)
    else:
        raise ValueError(name)
    sections = map_coordinates(h, (N - 1) / 2 + np.array([z, x]) / CELL, order=1)
    # The last band checks whether a gentler shoulder merely moves the
    # steepest part of a wall uphill. Some valleys end below that contour.
    rises = (15, 50, 150, 400, 800, 1200, 1600)
    for offset, line in zip(along[:, 0], sections):
        # A tributary beyond the nearest divide may be lower.
        bed = np.argmin(np.where(abs(across[0]) <= 560, line, np.inf))
        row = {"window": name, "offset_m": offset}
        # Keep the outward-rounded widths for comparison with the earlier
        # survey. For angles, interpolate within the last 16 m interval on
        # each bank. Adding the widths would hide one very steep wall.
        banks = ("west_or_north", "east_or_south")
        reaches = {}
        for rise in rises:
            width = 0
            for bank, side in zip(banks, (line[bed::-1], line[bed:])):
                level = line[bed] + rise
                hits = np.flatnonzero(side > level)
                if not len(hits):
                    width = np.nan
                    reaches[bank, rise] = np.nan
                    continue
                k = hits[0]
                width += 16 * k
                fraction = (level - side[k - 1]) / (side[k] - side[k - 1])
                reaches[bank, rise] = 16 * (k - 1 + fraction)
            row[f"width_at_{rise}m"] = width
        for low, high in zip(rises[1:], rises[2:]):
            for bank in banks:
                run = reaches[bank, high] - reaches[bank, low]
                angle = np.degrees(np.arctan2(high - low, run))
                row[f"{bank}_{low}_{high}_deg"] = round(float(angle), 2)
        yield row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("cache", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    args.cache.mkdir(parents=True, exist_ok=True)
    lib = load_or_build_libgeom(str(args.cache))
    rows, widths = [], []
    for name, (a, b) in {**EARTH, **GAME}.items():
        if name in EARTH:
            h = earth_grid(args.cache, a, b)
        else:
            path = args.output / (name + ".f32")
            subprocess.run([args.binary.resolve(), "--seed=7", f"--over={a},{b}",
                            f"--relief-grid={path}"], check=True)
            h = np.fromfile(path, dtype="f").reshape(N, N)
        relief(h).save(args.output / (name + ".png"))
        rows.append({"window": name, **measure(h, lib)})
        if name in ("yosemite", "lauterbrunnen", "north"):
            widths.extend(valley_widths(h, name))
    with (args.output / "valleys.csv").open("w", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=widths[0])
        writer.writeheader()
        writer.writerows(widths)
    with (args.output / "metrics.csv").open("w", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)


if __name__ == "__main__":
    main()
