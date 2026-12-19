"""Draw the 16 m height fields, with common cameras for all trials of a site."""
from pathlib import Path
import csv
import sys

import numpy as np
from numba import njit
from PIL import Image
from scipy.ndimage import gaussian_filter

from metrics import grid


def shade(h):
    # Sun from the west at 30 degrees. Track the highest shadow caster
    # down each scan line. Smooth the shadow edge over about one cell.
    land = h.clip(min=0)
    ray = land + np.arange(h.shape[1], dtype='f') * (16 / np.sqrt(3))
    shadow = np.maximum.accumulate(ray, axis=1) - ray
    light = gaussian_filter(np.clip(1 - shadow / 8, 0, 1), .65)
    dz, dx = np.gradient(land, 16)
    slope = np.hypot(dx, dz)
    sun = light * np.maximum(.5 + .866 * dx, 0) / np.hypot(1, slope)
    sky = np.clip(.9 + (land - gaussian_filter(land, 5)) / 140, .35, 1)
    # The tints describe height, slope and depth only.
    rock = np.clip((slope - .65) * .95 + land / 1050, 0, 1)
    colors = np.empty((*h.shape, 3), 'f')
    for j, (grass, cliff, ambient, sea, shallows) in enumerate([
            (145, 231, 37, 32, 107), (166, 208, 63, 90, 174), (102, 177, 77, 112, 161)]):
        lit = ambient * sky + (grass + (cliff - grass) * rock) * (.13 * sky + .78 * sun)
        colors[:, :, j] = np.where(h > 0, lit, sea + (shallows - sea) * np.exp(h.clip(max=0) / 9))
    return colors


def frame(heights, air):
    # Look north. Offshore is a level perspective camera with an off-axis
    # crop. From above use orthographic projection tilted down by 36 degrees.
    n = len(heights[0])
    side = n * 16
    z, x = np.mgrid[:n, :n] * 16 + 8 - side / 2
    low, high = np.minimum.reduce(heights), np.maximum.reduce(heights)
    land = high > 0
    if air:
        depth, eye, tilt = np.ones_like(z), 0, np.radians(36)
    else:
        depth, eye, tilt = side * 1.18 - z, side * .022, 0
    u = (x / depth)[land]
    bottom = ((low.clip(min=0) - eye) * np.cos(tilt) - z * np.sin(tilt)) / depth
    top = ((high - eye) * np.cos(tilt) - z * np.sin(tilt)) / depth
    a, b = bottom[land].min(), top[land].max()
    ratio = .54 if air else .21
    span = max(np.ptp(u) * 1.09, (b - a) * 1.19 / ratio)
    return (ratio, span, (u.min()+u.max())/2, (a+b)/2, eye, tilt)


@njit(cache=True)
def project(h, color, camera, width):
    ratio, span, cx, cy, eye, tilt = camera
    height = int(width * ratio)
    pixels = np.empty((height, width, 3), np.uint8)
    side = len(h) * 16
    cos, sin = np.cos(tilt), np.sin(tilt)
    focal = width / span
    horizon = height/2 + cy*focal
    mist = (210., 227., 230.)
    sky = (110., 171., 199.)
    sea = (32., 90., 112.)
    for col in range(width):
        u = (col+.5-width/2)/focal + cx
        # Track the visible horizon from front to back. Intersect each
        # exposed strip with pixel centres and interpolate between samples.
        edge = height
        prev = np.zeros(3)
        sample = np.empty(3)
        last = 0.
        for row in range(len(h)-1, -1, -1):
            z = (row+.5)*16 - side/2
            depth = 1.18*side-z if eye else 1.
            x = (u*depth+side/2)/16 - .5
            i = int(np.floor(x))
            t = x-i
            if 0 <= i < len(h)-1:
                y = max(0., (1-t)*h[row, i] + t*h[row, i+1])
                for j in range(3):
                    sample[j] = (1-t)*color[row,i,j] + t*color[row,i+1,j]
            else:
                y = 0.
                for j in range(3):
                    sample[j] = sea[j]
            fog = (.5-z/side) * (.48 if eye else .14)
            for j in range(3):
                sample[j] += fog * (mist[j]-sample[j])
            screen = horizon - ((y-eye)*cos-z*sin)*focal/depth
            if row == len(h)-1:
                last = screen
                prev[:] = sample
            while edge > 0 and edge-.5 >= screen:
                edge -= 1
                f = min(1., (edge+.5-screen)/max(1e-8, last-screen))
                for j in range(3):
                    pixels[edge,col,j] = min(255., sample[j]+f*(prev[j]-sample[j]))
            prev[:] = sample
            last = screen
        far_water = horizon + eye*focal/(1.68*side-8)
        for line in range(edge):
            f = (line+.5-horizon)/height
            for j in range(3):
                if eye and f <= 0:
                    pixels[line,col,j] = sky[j]+(mist[j]-sky[j])*np.exp(f*1.4)
                elif eye:
                    haze = 1 - .52*(line+.5-horizon)/(far_water-horizon)
                    pixels[line,col,j] = sea[j]+(mist[j]-sea[j])*haze
                else:
                    pixels[line,col,j] = sea[j]+.14*(mist[j]-sea[j])
    return pixels


def draw(folder, sites):
    dest = folder / 'views'
    dest.mkdir(exist_ok=True)
    groups = {}
    with (folder / 'data.csv').open() as f:
        for r in csv.DictReader(f):
            groups.setdefault(r['site'], []).append(r['mode'])
    for site in sites or groups:
        print(folder, site, flush=True)
        grids = {m: grid(folder/m/(site+'.png.f32')) for m in groups[site]}
        cameras = {view: frame(list(grids.values()), view == 'air') for view in ('sea', 'air')}
        for m, h in grids.items():
            color = shade(h)
            for view, camera in cameras.items():
                pixels = project(h, color, camera, 3200)
                image = Image.fromarray(pixels).reduce(2)
                image.save(dest / f'{site}-{m}-{view}.jpg', quality=93, subsampling=0)


if __name__ == '__main__':
    draw(Path(sys.argv[1]), sys.argv[2:])
