#include <metal_stdlib>
using namespace metal;

// Every position in here is relative to the camera, so precision does not depend on where
// in the world the player stands.

struct WaterOptics {
    float4 sigma_a;   // xyz: spectral absorption (m^-1), w: Henyey-Greenstein phase g
    float4 sigma_s;   // xyz: volume scattering (m^-1),   w: caustic turbidity attenuation (m^-1)
};

struct Frame {
    float4x4 view_proj;
    float4 shadow_m[12]; // 4 cascades x 3 rows (pre-baked UV scale/offset and depth bias)
    float4 cascade_r;    // radius of each shadow cascade, metres
    float4 sun;          // xyz: direction to the sun, w: seconds
    float4 cam;          // xyz: camera world position (x and z wrapped), w: sea level
    float4 target;       // xyz: aimed block, camera-relative, w: 1 when there is one
    float4 cam_r;        // camera right * tan(half horizontal fov)
    float4 cam_u;        // camera up * tan(half vertical fov)
    float4 cam_f;        // camera forward
    float4 screen;       // xy: size in pixels, z: crosshair, w: calendar day
    float4 cloud;        // xy: camera in the drifting cloud field, zw: camera from the region's corner
    float4 cloud_map;    // xy: camera XZ offset from baked cloud_map centre, z: 0.5 / CLOUD_MAP_R, w: valid half-extent
    float4 weather;      // x: cover 0..1, y: cloud base, z: depth of the deck, w: region size, metres
    float4 focus;        // xyz: the point the shadows and the ground plants are centred on, from the eye; w: 1 in the view from above
    float4 cut;          // x: the level above which nothing is drawn, from the eye (far above everything for none); y: 1 where leaves are not drawn, zw: birch and alder leaf materials
    float4 mark;         // xyz: the low corner of the marked box of blocks, from the eye; w: 1 when there is one
    float4 mark_size;    // xyz: its size in blocks
    float4 sunlight, skylight, bounce;   // daylight_colours, render.odin
    int4   eye_i;        // floor(eye) in world metres, for exact camera-relative integer origins
    float4 eye_f;        // fract(eye) in [0, 1)
    float4 sky_zenith;   // xyz: zenith colour, w: daylight factor
    float4 sky_horizon;  // xyz: horizon colour, w: dusk factor
    float4 sky_misc;     // x: haze scale, y: cloud threshold level, z: 0.6 * cover, w: 1 when clouds can exist
    // Tier 0-2 water uniforms (all 32-bit float4 aligned):
    float4 cam_world;   // xy: exact eye.xz mod 1024 (0..1024), z: sim_radius (236 or 0), w: collar (16.0)
    float4 water_phase; // x: fft_t (mod 256), y: flow_t (mod 1.8), z: fall_t (mod 64), w: surf_enabled (0/1)
    float4 gerstner0;   // f64-wrapped coastal Gerstner phases 0..3
    float4 gerstner1;   // f64-wrapped coastal Gerstner phases 4..7
    float4 water_win;   // xy: eye.xz - ripple_origin.xz (for 128 m 512^2 compute grid), zw: unit swell_dir.xz
    float4 submerged;   // x: camera underwater depth (>0 underwater), y: cam water_type (0..5), z: wind_speed, w: rain_wet (0..1)
    WaterOptics optics[6];
    float4 outcrop; // absolute eye xz and inclusive range of rock and scree materials
};

struct Draw { float4 origin; };   // xyz: chunk origin, w: cell size in metres

constant float SHADOW_RES = 2048.0;
constant float LEAF_FAR = 72.0;   // as in render.odin
constant float DARK = 150.0;      // metres under the sea past which the ground is black (fs_terrain); as in render.odin
constant float EARTH = 7.4e6;     // metres: the Earth's radius lengthened for ordinary refraction, the surveyors' figure; as in render.odin
// Tier 2 compute & mist structs (strictly 32-bit aligned for Metal + Vulkan parity):
struct FftU {
    float4 patch_wind;  // x: patch L (m), y: wind speed (m/s), zw: wind dir xz
    float4 time_param;  // x: fft_t, y: cascade_idx (0,1,2), z: choppiness, w: swell_blend
    float4 band;        // x: k_min, y: k_max, z: water_depth, w: seed_offset
};

struct RippleU {
    float4 origin_shift; // xy: ripple_origin.xz (world m), zw: texel shift (dx*4, dz*4)
    float4 params;       // x: dt, y: rain_strength, z: time_sec, w: impulse_count
    float4 eye_mod;      // xy: ripple_origin mod 1024 (0..1024), zw: swell_dir.xz
};

struct GpuImpulse {
    float4 pos_rad_str;  // xy: world xz, z: radius (m), w: strength
    float4 dir_kind;     // xy: unit dir, z: kind (0=wake,1=splash,2=fall,3=swash), w: pad
};

struct SprayU {
    float4 origin_dt;    // xy: mist_origin.xz (world m), z: unused, w: dt
    float4 wind_time;    // xy: wind vel xz (m/s), z: fall_t, w: unused
    uint4  counts;       // x: max_particles, y: emitter_count, z: tick seed, w: number of particles to retain
};

struct GpuSprayEmitter {
    float4 lip_half;     // xyz: lip pos rel mist_origin, w: lip half-width
    float4 land_h;       // xyz: land pos rel mist_origin, w: fall height h
    float4 dir_speed;    // xy: unit dir xz, z: lip exit speed, w: discharge_scale (0..2.5)
};

struct GpuParticle {
    float4 pos_life;     // xyz: pos rel mist_origin, w: remaining life (<= 0 dead)
    float4 vel_size;     // xyz: velocity (m/s), w: +size for mist puff, -size for fine spray droplet
};

constant uint  SEA_GRID = 128u;   // high nearshore density to eliminate drawn() chord mismatch at 256 m
constant uint  FFT_N = 256u;
constant float TAU_F = 6.28318530718;
constant float FFT_PATCH_L[3] = { 250.0, 47.0, 9.0 };
constant float FFT_INV_L[3]   = { 1.0 / 250.0, 1.0 / 47.0, 1.0 / 9.0 };

// Where a point at `rel` from the eye is drawn on a round world: lower by the square of its distance
// over twice the radius, 15 m at 15 km and 280 m at 64 km, so the sea has a horizon and far land sinks
// under it. Only where things are drawn changes: every shader lights, shades, textures and hazes
// them where they stand on the flat world, so the shadow maps are drawn flat and nothing near moves.
static float4 drawn(float3 rel, constant Frame &f) {
    return f.view_proj * float4(rel.x, rel.y - dot(rel.xz, rel.xz) / (2.0 * EARTH), rel.z, 1.0);
}

constant float3 FACE_N[6] = { float3(1,0,0), float3(-1,0,0), float3(0,1,0), float3(0,-1,0), float3(0,0,1), float3(0,0,-1) };
constant float3 FACE_U[6] = { float3(0,1,0), float3(0,0,1), float3(0,0,1), float3(1,0,0), float3(1,0,0), float3(0,1,0) };
constant float3 FACE_V[6] = { float3(0,0,1), float3(0,1,0), float3(1,0,0), float3(0,0,1), float3(0,1,0), float3(1,0,0) };

// ---- shared -----------------------------------------------------------------------------

static float hash21(float2 p) {
    float3 q = fract(float3(p.xyx) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

// Vectorized 4-corner value noise: bit-identical to 4 scalar hash21 calls while sharing
// x/y fract coordinates (4 fracts instead of 12) and evaluating all 4 corners in float4 ALU.
static float vnoise(float2 p) {
    float2 i = floor(p), t = fract(p);
    t = t * t * (3.0 - 2.0 * t);
    float2 fx = fract(float2(i.x, i.x + 1.0) * 0.1031);
    float2 fy = fract(float2(i.y, i.y + 1.0) * 0.1031);
    float4 qx = fx.xyxy;
    float4 qy = fy.xxyy;
    float4 d = qx * (qy + 33.33) + qy * (qx + 33.33) + qx * (qx + 33.33);
    float4 h = fract(((qx + d) + (qy + d)) * (qx + d));
    float2 row = mix(h.xz, h.yw, t.x);
    return mix(row.x, row.y, t.y);
}

// Sky radiance in direction d. Directions below the horizon return the horizon, which is
// also what distant terrain fades into. Under cloud it greys.
static float3 sky_color(float3 d, constant Frame &f) {
    float3 c;
    float u1, toward;
    if (d.y <= 0.0) {
        u1 = 1.0;
        c = f.sky_horizon.xyz;
        float inv_h = rsqrt(max(dot(d.xz, d.xz), 1e-8));
        toward = saturate(dot(d.xz * inv_h, f.sun.xz));
    } else {
        float up = min(d.y, 1.0);
        u1 = 1.0 - up;
        float u2 = u1 * u1;
        c = mix(f.sky_horizon.xyz, f.sky_zenith.xyz, 1.0 - u2 * u2);
        toward = saturate(dot(normalize(float3(d.x, up, d.z)), f.sun.xyz));
    }
    // A clear low sun warms the horizon more on its own side of the sky.
    c = mix(c, float3(0.23, 0.28, 0.49), f.sky_horizon.w * (1.0 - toward) * u1);
    if (toward > 0.1) {
        float t2 = toward * toward;
        float t6 = t2 * t2 * t2;
        float glow = 0.05 * t6;
        if (toward > 0.85) {
            float t12 = t6 * t6;
            float t24 = t12 * t12;
            float t48 = t24 * t24;
            glow += 0.25 * (t48 * t48);
        }
        c += f.sunlight.xyz * glow;
    }
    return mix(c, dot(c, float3(0.3, 0.5, 0.2)) * float3(1.0, 1.03, 1.08), f.sky_misc.z);
}

static float3 sky_ambient(float3 N, constant Frame &f) {
    return mix(f.bounce.xyz, f.skylight.xyz, N.y * 0.5 + 0.5);
}

// Haze that thins with altitude, integrated along the view ray: how much of the sky's colour
// there is in what lies at `rel`. Past a few kilometres it thickens more slowly than near by, as
// if the air out over the sea were clearer than the island's own (CLEAR), so land 30 to 60 km off
// still shows its skyline on a clear day. The denser layer near the viewer
// separates the nearer spurs, adding little to a long sightline over water.
constant float CLEAR = 10000.0;
static float haze_d(float3 rel, float dist, constant Frame &f) {
    float falloff = 0.0011;
    float y0 = max(f.cam.y - f.cam.w, 0.0);
    float y1 = max(f.cam.y + rel.y - f.cam.w, 0.0);
    float a = falloff * y0;
    float b = falloff * y1;
    float dy = b - a;
    float density = abs(dy) < 1e-3 ? exp(-0.5 * (a + b)) : (exp(-a) - exp(-b)) / dy;
    // On a high flight most of the sight line lies above that sea mist.
    // Integrate the thinner air too, with an 8 km scale height.
    float high = (y1 - y0) / 8000.0;
    float air = abs(high) < 1e-3 ? exp(-(y0 + y1) / 16000.0) : (exp(-y0 / 8000.0) - exp(-y1 / 8000.0)) / high;
    float depth = 0.00006 * density * CLEAR * log(1.0 + dist / CLEAR);
    if (f.focus.w < 0.5) depth += 0.000008 * air * dist;
    return 1.0 - exp(-depth) * (1.0 - smoothstep(460000.0, 1080000.0, dist));
}

static float haze(float3 rel, constant Frame &f) {
    return haze_d(rel, length(rel), f);
}

// ---- clouds -------------------------------------------------------------------------------

// Height-aware cloud top with precomputed UV coordinates for linear stepping in fs_clouds.
static float cloud_top_uv(float2 luv, float2 q, constant Frame &f, texture2d<float> lifted, sampler smp, float fine, float need) {
    float level = f.sky_misc.y;
    float rise = -f.weather.y;
    if (luv.x >= 0.0 && luv.x <= 1.0 && luv.y >= 0.0 && luv.y <= 1.0) {
        rise = lifted.sample(smp, luv).r - f.weather.y;
    }
    level -= 0.14 * smoothstep(-30.0, 270.0, rise) * smoothstep(0.0, 0.55, f.weather.x);
    float more = 0.125 * fine;
    if (need >= f.weather.z || 0.875 + more <= level) return 0.0;
    float n = 0.5 * vnoise(q);
    if ((n + 0.375 + more <= level || (need > 0.0 && f.weather.z * smoothstep(0.0, 0.35, n + 0.375 + more - level) <= need))) return 0.0;
    n += 0.25 * vnoise(q * 2.03 + 7.1);
    if ((n + 0.125 + more <= level || (need > 0.0 && f.weather.z * smoothstep(0.0, 0.35, n + 0.125 + more - level) <= need))) return 0.0;
    if (fine > 0.0) {
        n += fine * (0.15 * vnoise(q * 4.1 + 3.7) - 0.125) + 0.125;
        if ((n + 0.1 * fine <= level || (need > 0.0 && f.weather.z * smoothstep(0.0, 0.35, n + 0.1 * fine - level) <= need))) return 0.0;
        n += fine * (0.1 * vnoise(q * 8.3 + 1.3));
    } else {
        n += 0.125;
    }
    return f.weather.z * smoothstep(0.0, 0.35, n - level);
}

static float cloud_top(float2 rel, constant Frame &f, texture2d<float> lifted, sampler smp, float fine, float need) {
    return cloud_top_uv((rel + f.cloud.zw) / f.weather.w, (rel + f.cloud.xy) / 1200.0, f, lifted, smp, fine, need);
}

// Fast 2D lookup of cloud_top(fine=0) from the pre-baked 512x512 R16F cloud_map texture (48 m/texel
// across a 24.6 km window around the camera). Keeping cloud_top out of terrain/leaf/sea fragment
// shaders avoids inlining vnoise into their register budgets.
static float cloud_top_2d(float2 p, constant Frame &f, texture2d<float> cmap, sampler smp) {
    float2 uv = (p + f.cloud_map.xy) * f.cloud_map.z + 0.5;
    return cmap.sample(smp, uv).r;
}

// The share of the sun's light that reaches a point through the cloud over where its ray
// crosses the deck.
static float cloud_shade(float3 rel, constant Frame &f, texture2d<float> cmap, sampler smp) {
    if (f.focus.w > 0.5 || f.sky_misc.w < 0.5) return 1.0;
    float above_base = max(f.cam.y + rel.y - f.weather.y, 0.0);
    if (above_base >= f.weather.z) return 1.0;
    float up = max(f.weather.y + 100.0 - f.cam.y - rel.y, 0.0) / max(f.sun.y, 0.05);
    return 1.0 - 0.85 * smoothstep(0.0, 60.0, cloud_top_2d(rel.xz + f.sun.xz * up, f, cmap, smp) - above_base);
}

// Where a ray from the camera enters and leaves the layer the clouds can fill, 0 and 0 if it never does.
// The layer is round as the world is (drawn): a ray's height over the eye's level is a t² + b t, the
// bend lifting it off the layer as it goes, so a ray along the horizon meets the cloud base at last.
static float2 cloud_span(float3 rd, constant Frame &f) {
    float lo = f.weather.y - f.cam.y, hi = lo + 300.0;
    float a = max(dot(rd.xz, rd.xz), 1e-6) / (2.0 * EARTH), b = rd.y;
    float dlo = b * b + 4.0 * a * lo, dhi = b * b + 4.0 * a * hi;   // under 0 where the ray never comes down to that height
    float t0 = 0.0, t1;
    if (lo > 0.0) {   // from under the layer, rising into it
        t0 = 2.0 * lo / (b + sqrt(dlo));
        t1 = 2.0 * hi / (b + sqrt(dhi));
    } else {
        if (hi < 0.0) {   // from over it, coming down into it
            if (b >= 0.0 || dhi < 0.0) return float2(0.0);
            t0 = 2.0 * hi / (b - sqrt(dhi));
        }
        t1 = b < 0.0 && dlo >= 0.0 ? 2.0 * lo / (b - sqrt(dlo)) : hi >= 0.0 ? 2.0 * hi / (b + sqrt(dhi)) : (sqrt(dhi) - b) / (2.0 * a);   // out through the base, or the top
    }
    return t0 > 150000.0 ? float2(0.0) : float2(t0, min(t1, t0 + 25000.0));
}

// The cloud along a ray from the camera out to `far`, using precomputed `span` and linear UV stepping.
static float4 clouds_span(float3 rd, float far, int steps, float start, float2 span, constant Frame &f, texture2d<float> lifted, sampler smp) {
    if (f.focus.w > 0.5 || f.sky_misc.w < 0.5) return float4(0, 0, 0, 1);
    float lo = f.weather.y - f.cam.y, t0 = span.x, t1 = min(span.y, far);
    if (t1 <= t0) return float4(0, 0, 0, 1);
    float3 lit = f.sunlight.xyz, sky = f.skylight.xyz;
    float dt = (t1 - t0) / float(steps), trans = 1.0, first = -1.0, t = t0 + dt * start;
    float bend = dot(rd.xz, rd.xz) / (2.0 * EARTH);   // the layer is round (cloud_span)
    float inv_w = 1.0 / f.weather.w;
    float inv_1200 = 1.0 / 1200.0;
    float2 luv = (rd.xz * t + f.cloud.zw) * inv_w;
    float2 dl = (rd.xz * dt) * inv_w;
    float2 q = (rd.xz * t + f.cloud.xy) * inv_1200;
    float2 dq = (rd.xz * dt) * inv_1200;
    float min_dt_k = min(dt, 80.0) * 0.02;
    float3 col = float3(0.0);
    for (int i = 0; i < steps && trans > 0.03; i++, t += dt, luv += dl, q += dq) {
        float h = (rd.y + bend * t) * t - lo;
        float step_h = max(abs(rd.y + 2.0 * bend * t) * dt, 20.0);
        float top = cloud_top_uv(luv, q, f, lifted, smp, saturate(2.0 - t * 0.00025), h - 0.5 * step_h);
        if (top <= 0.0) continue;
        float frac = saturate((top - h) / step_h + 0.5);
        if (frac <= 0.0) continue;
        float a = 1.0 - exp(-frac * min_dt_k);
        if (a <= 0.0) continue;
        float3 light = lit * exp(-0.012 * (top - h)) * mix(0.55, 1.0, saturate(top * 0.004)) + sky * (0.45 + 0.35 * saturate(h / max(top, 1.0)));
        col += trans * a * light;
        trans *= 1.0 - a;
        if (first < 0.0) first = t;
    }
    if (first > 0.0) col = mix(col, sky_color(float3(rd.x, max(rd.y, 0.0), rd.z), f) * (1.0 - trans), haze_d(rd * first, first, f));
    return float4(col, trans);
}

// The cloud layer along the line of sight through a pixel, from `seen`, where fs_clouds drew it
// at half size: four readings a pixel apart, which cancel the pattern its steps started in.
static float4 clouds_seen(float2 pixel, constant Frame &f, texture2d<float> seen, sampler smp) {
    float4 c = float4(0.0);
    for (int i = 0; i < 4; i++) c += 0.25 * seen.sample(smp, (pixel + float2(i & 1, i >> 1) * 2.0 - 1.0) / f.screen.xy);
    return c;
}

// Low-register cloud integration using pre-baked 512x512 R16F cloud_map (zero vnoise/cloud_top_uv inlined
// into terrain, leaf, plant, box, and water fragment shaders -> dramatically higher GPU warp occupancy!).
static float4 clouds_span_map(float3 rd, float far, int steps, float start, float2 span, constant Frame &f, texture2d<float> cmap, sampler smp) {
    if (f.focus.w > 0.5 || f.sky_misc.w < 0.5) return float4(0, 0, 0, 1);
    float lo = f.weather.y - f.cam.y, t0 = span.x, t1 = min(span.y, far);
    if (t1 <= t0) return float4(0, 0, 0, 1);
    float3 lit = f.sunlight.xyz, sky = f.skylight.xyz;
    float dt = (t1 - t0) / float(steps), trans = 1.0, first = -1.0, t = t0 + dt * start;
    float bend = dot(rd.xz, rd.xz) / (2.0 * EARTH);
    float2 uv = (rd.xz * t + f.cloud_map.xy) * f.cloud_map.z + 0.5;
    float2 duv = (rd.xz * dt) * f.cloud_map.z;
    float min_dt_k = min(dt, 80.0) * 0.02;
    float3 col = float3(0.0);
    for (int i = 0; i < steps && trans > 0.03; i++, t += dt, uv += duv) {
        float h = (rd.y + bend * t) * t - lo;
        float step_h = max(abs(rd.y + 2.0 * bend * t) * dt, 20.0);
        float top = cmap.sample(smp, uv).r;
        if (top <= 0.0) continue;
        float frac = saturate((top - h) / step_h + 0.5);
        if (frac <= 0.0) continue;
        float a = 1.0 - exp(-frac * min_dt_k);
        if (a <= 0.0) continue;
        float3 light = lit * exp(-0.012 * (top - h)) * mix(0.55, 1.0, saturate(top * 0.004)) + sky * (0.45 + 0.35 * saturate(h / max(top, 1.0)));
        col += trans * a * light;
        trans *= 1.0 - a;
        if (first < 0.0) first = t;
    }
    if (first > 0.0) col = mix(col, sky_color(float3(rd.x, max(rd.y, 0.0), rd.z), f) * (1.0 - trans), haze_d(rd * first, first, f));
    return float4(col, trans);
}

// What lies at `rel`, seen through the haze and the clouds between it and the camera. What lies
// beyond the whole cloud layer reads the layer from `seen`; only what stands inside the layer has
// its own cloud counted (via pre-baked `cmap` to keep terrain/water register counts low).
static float3 apply_fog_d(float3 col, float3 rel, float dist, float2 pixel, constant Frame &f, texture2d<float> cmap, sampler smp, texture2d<float> seen) {
    float3 rd = rel / max(dist, 1e-4);
    float hz = haze_d(rel, dist, f);
    if (hz > 1e-5) col = mix(col, sky_color(float3(rd.x, max(rd.y, 0.0), rd.z), f), hz);
    if (f.focus.w > 0.5 || f.sky_misc.w < 0.5) return col;
    float lo = f.weather.y - f.cam.y;
    if (lo > 0.0 && rel.y + dot(rel.xz, rel.xz) / (2.0 * EARTH) <= lo) return col;
    float2 span = cloud_span(rd, f);
    if (dist <= span.x || span.y <= span.x) return col;
    float4 c = clouds_seen(pixel, f, seen, smp);
    if (dist < span.y) {
        if (c.w >= 0.999) return col;   // whole cloud layer along this ray is clear
        c = clouds_span_map(rd, dist, 16, hash21(pixel + 17.0), span, f, cmap, smp);
    }
    return col * c.w + c.rgb;
}

static float3 apply_fog(float3 col, float3 rel, float2 pixel, constant Frame &f, texture2d<float> cmap, sampler smp, texture2d<float> seen) {
    return apply_fog_d(col, rel, length(rel), pixel, f, cmap, smp, seen);
}

static float4 apply_fog_premul_d(float3 L_add, float alpha, float3 rel, float dist, float3 rd, float2 pixel, constant Frame &f,
                                 texture2d<float> cmap, sampler smp, texture2d<float> seen) {
    float h = haze_d(rel, dist, f);
    float3 rgb = L_add;
    if (h > 1e-5) {
        float3 L_sky = sky_color(float3(rd.x, max(rd.y, 0.0), rd.z), f);
        rgb = (1.0 - h) * L_add + alpha * h * L_sky;
    }
    if (f.focus.w > 0.5 || f.sky_misc.w < 0.5) return float4(rgb, alpha);
    float lo = f.weather.y - f.cam.y;
    if (lo > 0.0 && rel.y + dot(rel.xz, rel.xz) / (2.0 * EARTH) <= lo) return float4(rgb, alpha);
    float2 span = cloud_span(rd, f);
    if (dist <= span.x || span.y <= span.x) return float4(rgb, alpha);
    float4 c = clouds_seen(pixel, f, seen, smp);
    if (dist < span.y) {
        if (c.w >= 0.999) return float4(rgb, alpha);
        c = clouds_span_map(rd, dist, 16, hash21(pixel + 17.0), span, f, cmap, smp);
    }
    return float4(c.w * rgb + alpha * c.rgb, alpha);
}

static float4 apply_fog_premul_nocld(float3 L_add, float alpha, float3 rel, float dist, float3 rd, float2 pixel, constant Frame &f,
                                     texture2d<float> seen, sampler smp) {
    float h = haze_d(rel, dist, f);
    float3 rgb = L_add;
    if (h > 1e-5) {
        float3 L_sky = sky_color(float3(rd.x, max(rd.y, 0.0), rd.z), f);
        rgb = (1.0 - h) * L_add + alpha * h * L_sky;
    }
    if (f.focus.w > 0.5 || f.sky_misc.w < 0.5) return float4(rgb, alpha);
    float lo = f.weather.y - f.cam.y;
    if (lo > 0.0 && rel.y + dot(rel.xz, rel.xz) / (2.0 * EARTH) <= lo) return float4(rgb, alpha);
    float2 span = cloud_span(rd, f);
    if (dist <= span.x || span.y <= span.x) return float4(rgb, alpha);
    float4 c = clouds_seen(pixel, f, seen, smp);
    return float4(c.w * rgb + alpha * c.rgb, alpha);
}

static float4 apply_fog_premul(float3 L_add, float alpha, float3 rel, float2 pixel, constant Frame &f,
                               texture2d<float> cmap, sampler smp, texture2d<float> seen) {
    float dist = length(rel);
    return apply_fog_premul_d(L_add, alpha, rel, dist, rel / max(dist, 1e-4), pixel, f, cmap, smp, seen);
}

// ---- water optics helpers ---------------------------------------------------------------

static float2 unpack_foam_turb(float v) {
    float p = max(v, 0.0);
    float bucket = floor(p * 0.5);
    float turb = clamp(bucket / 15.0, 0.0, 1.0);
    float foam = saturate(p - bucket * 2.0);
    return float2(foam, turb);
}

static float hg_phase(float cos_theta, float g) {
    float g2 = g * g;
    float denom = max(1.0 + g2 - 2.0 * g * cos_theta, 0.05);
    return (1.0 - g2) / (4.0 * M_PI_F * pow(denom, 1.5));
}

// Single-scattering underwater radiance when camera is submerged.
static float3 underwater_fog_base(float3 col, float3 rel, constant Frame &f) {
    float dist = length(rel);
    float3 rd = rel / max(dist, 1e-4);
    uint wt = min(uint(f.submerged.y + 0.5), 5u);
    WaterOptics opt = f.optics[wt];
    float3 sigma_t = opt.sigma_a.xyz + opt.sigma_s.xyz;
    float3 trans = exp(-sigma_t * dist);
    float sun_depth = max(f.submerged.x, 0.05);
    float3 sun_att = exp(-sigma_t * (sun_depth / max(f.sun.y, 0.25)));
    float ph = 0.35 + 0.65 * saturate(hg_phase(dot(rd, f.sun.xyz), opt.sigma_a.w) * 1.4);
    float3 albedo_s = (opt.sigma_s.xyz * 0.55) / max(sigma_t, float3(1e-4));
    float3 L_in = albedo_s * (f.sunlight.xyz * sun_att * ph * 0.45 + f.skylight.xyz * 0.55) * (0.15 + 0.85 * f.sky_zenith.w);
    return col * trans + L_in * (1.0 - trans);
}

// Subtle 4-step sunlit volumetric caustic shafts when camera is underwater.
static float3 underwater_shafts(float3 rel, float2 pixel, constant Frame &f,
                                depth2d_array<float> shadow_map, sampler shadow_smp,
                                texture2d<float> caustics, sampler caust_smp) {
    if (f.sun.y <= 0.05 || f.submerged.x <= 0.01) return float3(0.0);
    float dist = min(length(rel), 24.0);
    float3 rd = rel / max(length(rel), 1e-4);
    uint wt = min(uint(f.submerged.y + 0.5), 5u);
    WaterOptics opt = f.optics[wt];
    float3 sigma_t = opt.sigma_a.xyz + opt.sigma_s.xyz;
    float jitter = hash21(pixel);
    float t_steps[4] = { 2.0, 5.5, 11.0, 18.0 };
    float3 accum = float3(0.0);
    float ph = 0.25 + 1.2 * hg_phase(dot(rd, f.sun.xyz), opt.sigma_a.w);
    float3 sun = f.sun.xyz;
    float cos_s = sqrt(max(1.0 - (1.0 - sun.y * sun.y) / (1.333 * 1.333), 0.18));
    for (int i = 0; i < 4; i++) {
        float t = t_steps[i] * (0.7 + 0.6 * jitter);
        if (t >= dist) break;
        float3 p = rd * t;
        float d_surf = max(f.submerged.x - p.y, 0.05);
        float2 w_xz = p.xz + f.cam.xz - sun.xz * (d_surf / (cos_s * 1.333));
        float c0 = caustics.sample(caust_smp, w_xz * 0.24 + f.water_phase.z * float2(4.0, -3.0) / 64.0, level(1.5)).r;
        float c1 = caustics.sample(caust_smp, w_xz * 0.19 - f.water_phase.z * float2(3.0, 5.0) / 64.0, level(1.5)).r;
        float beam = pow(saturate(c0 * c1 * 2.2), 1.3);
        float4 wp = float4(p, 1.0);
        float2 suv = float2(dot(f.shadow_m[0], wp), dot(f.shadow_m[1], wp));
        float sh = (suv.x > 0.01 && suv.x < 0.99 && suv.y > 0.01 && suv.y < 0.99)
            ? shadow_map.sample_compare(shadow_smp, suv, 0u, dot(f.shadow_m[2], wp) - 0.001) : 1.0;
        float3 att = exp(-sigma_t * (t + d_surf / cos_s));
        accum += att * beam * sh * opt.sigma_s.xyz;
    }
    return accum * f.sunlight.xyz * ph * 0.35;
}

// ---- terrain ----------------------------------------------------------------------------

struct QuadIn {
    short4  a;   // origin x, y, z and extent along U
    ushort4 b;   // extent along V, corner occlusion, face | flip | sky, ground slope
    ushort2 m;   // material, then growth on near faces or the floor beneath a distant canopy
};

// Direct component addition along U/V without FACE_U/FACE_V array gather.
static float3 face_pos(float3 org_pos, uint face, float du, float dv) {
    if (face < 2u) {
        org_pos.y += face == 0u ? du : dv;
        org_pos.z += face == 0u ? dv : du;
    } else if (face < 4u) {
        org_pos.x += face == 2u ? dv : du;
        org_pos.z += face == 2u ? du : dv;
    } else {
        org_pos.x += face == 4u ? du : dv;
        org_pos.y += face == 4u ? dv : du;
    }
    return org_pos;
}

// Leaf depth prepass corner position: preserves exact diagonal flip so reversed-Z depth matches
// vs_terrain bit-for-bit on >= depth test.
static float3 quad_pos_flip(float3 p0, float a_w, float b_x, uint info, uint vid) {
    uint c = vid;
    if ((info & 8u) != 0u) { c = vid == 0u ? 1u : vid == 1u ? 3u : vid == 2u ? 0u : 2u; }
    return face_pos(p0, info & 7u, float(c & 1u) * a_w, float(c >> 1u) * b_x);
}

struct Corner { float3 pos; float ao; };

// One quad per instance; the four strip vertices are its corners. Bit 3 of the info word
// turns the diagonal so occlusion interpolates the same way on every face.
// At cell >= 8.0, horizontal coordinates and extents are stored in cell units (mesh.odin)
// so 16-bit Quad fields never overflow up to 2,048 m cells.
static float3 quad_scale(int cell) {
    float h = cell >= 8 ? float(cell) : 1.0;
    return float3(h, 1.0, h);
}

static Corner quad_corner(QuadIn q, uint vid) {
    uint info = q.b.z;
    uint face = info & 7u;
    uint c = vid;
    if ((info & 8u) != 0u) { c = vid == 0u ? 1u : vid == 1u ? 3u : vid == 2u ? 0u : 2u; }
    Corner r;
    r.pos = face_pos(float3(q.a.xyz), face, float(c & 1u) * float(q.a.w), float(c >> 1u) * float(q.b.x));
    r.ao = float((uint(q.b.y) >> (4u * c)) & 15u) / 15.0;
    return r;
}

// The cut (above.odin, docs/adr/0007): nothing above its level is drawn.
constant uint HUNG = 0x4000u;   // in a quad's info, as in mesh.odin
constant uint CAP = 0x8000u;

struct Cut { float y; float clip; uint mark; };

static Cut cut_corner(QuadIn q, float y, float base, float cell, float4 cut) {
    uint info = q.b.z, face = info & 7u, canopy = (info >> 8u) & 63u;
    Cut o;
    o.y = y;
    o.mark = (info & CAP) != 0u ? 4u : 0u;
    o.clip = cut.x - y + 0.002;   // a face lying in the level itself is kept
    if (cell < 1.5) return o;
    if ((info & HUNG) != 0u) {
        if (canopy != 0u && cut.y > 0.5) o.clip = -1.0;
        return o;
    }
    o.clip = 1.0;
    o.y = min(y, cut.x);
    float top = base + float(q.a.y) + FACE_U[face].y * float(q.a.w) + FACE_V[face].y * float(q.b.x);   // the quad's upper edge
    if (canopy != 0u && (cut.y > 0.5 || top > cut.x)) o.mark = face == 2u && top - float(canopy) >= cut.x ? 1u : 2u;
    else if (face == 2u && top > cut.x) o.mark = 1u;
    return o;
}

// Ultra-lean 2-slot terrain vertex interface (only 6 scalars total: 1 interpolated float4 + 1 flat uint2).
// Moves slope sqrt/normalize and lighting ALU out of the 4M-vertex stage into visible Early-Z pixels.
struct TerrainV {
    float4 position [[position]];
    float4 rel_ao [[centroid_perspective]];          // xyz: rel, w: mix(0.5, 1.0, ao)
    uint2  flat_u [[flat]]; // x: info | mat<<8 | mark<<24 | lighting<<27, y: packed_slope | (cell or tagged growth)<<16
    float  clip [[clip_distance]];
};

struct TerrainV_NoCut {
    float4 position [[position]];
    float4 rel_ao [[centroid_perspective]];
    uint2  flat_u [[flat]];
};

vertex TerrainV vs_terrain(uint vid [[vertex_id]],
                           constant Frame &f [[buffer(0)]], const device uint *quads [[buffer(1)]], const device int4 *origins [[buffer(2)]]) {
    uint qi = vid >> 2u;
    uint corner = vid & 3u;
    uint qb = qi * 5u;
    uint w0 = quads[qb + 0u], w1 = quads[qb + 1u], w2 = quads[qb + 2u], w3 = quads[qb + 3u], w4 = quads[qb + 4u];
    QuadIn q;
    q.a = short4(int(w0 << 16u) >> 16, int(w0) >> 16, int(w1 << 16u) >> 16, int(w1) >> 16);
    q.b = ushort4(w2 & 0xFFFFu, w2 >> 16u, w3 & 0xFFFFu, w3 >> 16u);
    q.m = ushort2(w4 & 0xFFFFu, w4 >> 16u);
    int4 co = origins[qi >> 6u];
    float3 org = float3(co.xyz - f.eye_i.xyz) - f.eye_f.xyz;
    uint cell_u = uint(co.w);
    Corner c = quad_corner(q, corner);
    float3 rel = org + c.pos * quad_scale(co.w);
    Cut k = cut_corner(q, rel.y, org.y, float(cell_u), f.cut);
    rel.y = k.y;
    uint mark = k.mark;
    uint mat = uint(mark == 2u ? q.m.y : q.m.x);
    uint lighting = cell_u == 1u ? (uint(q.b.z) >> 8u) & 31u : 0u;
    uint growth = cell_u == 1u ? (uint(q.m.y) & 63u) : 0u;
    uint slope_bits = mark == 1u ? 0u : uint(q.b.w);
    TerrainV o;
    o.position = drawn(rel, f);
    o.rel_ao = float4(rel, mix(0.5, 1.0, c.ao));
    o.flat_u = uint2((uint(q.b.z) & 255u) | (mat << 8u) | (mark << 24u) | (lighting << 27u),
                     slope_bits | ((cell_u == 1u ? 32768u | growth : cell_u) << 16u));
    o.clip = k.clip;
    return o;
}

// Non-cut variant: ultra-lean ~12-instruction vertex shader with zero sqrt, normalize, or clip_distance.
vertex TerrainV_NoCut vs_terrain_nocut(uint vid [[vertex_id]],
                                       constant Frame &f [[buffer(0)]], const device uint *quads [[buffer(1)]], const device int4 *origins [[buffer(2)]]) {
    uint qi = vid >> 2u;
    uint corner = vid & 3u;
    uint qb = qi * 5u;
    uint w0 = quads[qb + 0u], w1 = quads[qb + 1u], w2 = quads[qb + 2u], w3 = quads[qb + 3u], w4 = quads[qb + 4u];
    float3 p0 = float3(int(w0 << 16u) >> 16, int(w0) >> 16, int(w1 << 16u) >> 16);
    float a_w = float(int(w1) >> 16);
    float b_x = float(w2 & 0xFFFFu);
    uint ao_bits = w2 >> 16u;
    uint info = w3 & 0xFFFFu;
    uint slope_bits = w3 >> 16u;
    uint mat = w4 & 0xFFFFu;
    uint c = corner;
    if ((info & 8u) != 0u) { c = corner == 0u ? 1u : corner == 1u ? 3u : corner == 2u ? 0u : 2u; }
    int4 co = origins[qi >> 6u];
    float3 org = float3(co.xyz - f.eye_i.xyz) - f.eye_f.xyz;
    float3 rel = org + face_pos(p0, info & 7u, float(c & 1u) * a_w, float(c >> 1u) * b_x) * quad_scale(co.w);
    uint cell_u = uint(co.w);
    uint lighting = cell_u == 1u ? (info >> 8u) & 31u : 0u;
    uint growth = cell_u == 1u ? ((w4 >> 16u) & 63u) : 0u;
    float ao = float((ao_bits >> (4u * c)) & 15u) * (1.0 / 15.0);
    TerrainV_NoCut o;
    o.position = drawn(rel, f);
    o.rel_ao = float4(rel, mix(0.5, 1.0, ao));
    o.flat_u = uint2((info & 255u) | (mat << 8u) | (lighting << 27u),
                     slope_bits | ((cell_u == 1u ? 32768u | growth : cell_u) << 16u));
    return o;
}

// A top turns in its tile. Its anisotropic sample footprint turns with it.
static float2 turn_tile(float2 v, uint quarter) {
    return quarter == 1u ? float2(-v.y, v.x) : quarter == 2u ? -v : quarter == 3u ? float2(v.y, -v.x) : v;
}

struct LeafDepthV {
    float4 position [[position]];
    float3 rel;
    uint info [[flat]];
    float clip [[clip_distance]];
};

struct LeafDepthV_NoCut {
    float4 position [[position]];
    float3 rel;
    uint info [[flat]];
};

// Opaque-core depth prepass for near lacy leaves: exact same clip position as vs_terrain,
// writing depth only where alpha-to-coverage covers all 4 MSAA samples (cut >= 0.99).
vertex LeafDepthV vs_leaf_depth(uint vid [[vertex_id]],
                                constant Frame &f [[buffer(0)]], const device uint *quads [[buffer(1)]], const device int4 *origins [[buffer(2)]]) {
    uint qi = vid >> 2u;
    uint corner = vid & 3u;
    uint qb = qi * 5u;
    uint w0 = quads[qb + 0u], w1 = quads[qb + 1u], w2 = quads[qb + 2u], w3 = quads[qb + 3u], w4 = quads[qb + 4u];
    QuadIn q;
    q.a = short4(int(w0 << 16u) >> 16, int(w0) >> 16, int(w1 << 16u) >> 16, int(w1) >> 16);
    q.b = ushort4(w2 & 0xFFFFu, w2 >> 16u, w3 & 0xFFFFu, w3 >> 16u);
    q.m = ushort2(w4 & 0xFFFFu, w4 >> 16u);
    int4 co = origins[qi >> 6u];
    float3 org = float3(co.xyz - f.eye_i.xyz) - f.eye_f.xyz;
    uint info = uint(q.b.z);
    uint face = info & 7u;
    float3 rel = org + quad_pos_flip(float3(q.a.xyz), float(q.a.w), float(q.b.x), info, corner) * quad_scale(co.w);
    Cut k = cut_corner(q, rel.y, org.y, float(co.w), f.cut);
    uint mat = uint(k.mark == 2u ? q.m.y : q.m.x);
    LeafDepthV o;
    o.rel = float3(rel.x, k.y, rel.z);
    o.clip = k.clip;
    o.info = face | ((mat * 2u + (face == 2u || face == 3u ? 0u : 1u)) << 8u);
    o.position = drawn(o.rel, f);
    return o;
}

vertex LeafDepthV_NoCut vs_leaf_depth_nocut(uint vid [[vertex_id]],
                                            constant Frame &f [[buffer(0)]], const device uint *quads [[buffer(1)]], const device int4 *origins [[buffer(2)]]) {
    uint qi = vid >> 2u;
    uint corner = vid & 3u;
    uint qb = qi * 5u;
    uint w0 = quads[qb + 0u], w1 = quads[qb + 1u], w2 = quads[qb + 2u], w3 = quads[qb + 3u], w4 = quads[qb + 4u];
    float3 p0 = float3(int(w0 << 16u) >> 16, int(w0) >> 16, int(w1 << 16u) >> 16);
    float a_w = float(int(w1) >> 16);
    float b_x = float(w2 & 0xFFFFu);
    uint info = w3 & 0xFFFFu;
    uint face = info & 7u;
    uint mat = w4 & 0xFFFFu;
    int4 co = origins[qi >> 6u];
    float3 org = float3(co.xyz - f.eye_i.xyz) - f.eye_f.xyz;
    LeafDepthV_NoCut o;
    o.rel = org + quad_pos_flip(p0, a_w, b_x, info, corner);
    o.info = face | ((mat * 2u + (face == 2u || face == 3u ? 0u : 1u)) << 8u);
    o.position = drawn(o.rel, f);
    return o;
}

fragment void fs_leaf_depth(LeafDepthV_NoCut in [[stage_in]], constant Frame &f [[buffer(0)]],
                            texture2d_array<float> blocks [[texture(0)]], sampler block_smp [[sampler(0)]]) {
    float dist_sq = dot(in.rel, in.rel);
    if (dist_sq >= LEAF_FAR * LEAF_FAR) return;   // cut == 1.0 >= 0.99 unconditionally
    uint face = in.info & 7u;
    uint layer = in.info >> 8u;
    float3 world = in.rel + f.cam.xyz;
    float2 uv = face < 2u ? float2(world.z, -world.y) : face < 4u ? world.xz : float2(world.x, -world.y);
    float2 dx = dfdx(uv), dy = dfdy(uv);
    if (face == 2u || face == 3u) {
        float2 turned = fract(uv) - 0.5;
        uint quarter = uint(hash21(floor(world.xz) + 3.0) * 4.0);
        uv = turn_tile(turned, quarter) + 0.5;
        dx = turn_tile(dx, quarter);
        dy = turn_tile(dy, quarter);
    }
    float a = blocks.sample(block_smp, uv, layer, gradient2d(dx, dy)).a;
    float cut = max(saturate((a - 0.5) / max(fwidth(a), 1e-4) + 0.5), smoothstep(0.6 * LEAF_FAR, LEAF_FAR, sqrt(dist_sq)));
    if (cut < 0.99) discard_fragment();
}

struct ShadowU { float4x4 vp; float4 cut; int4 eye_i; float4 eye_f; };
struct ShadowV { float4 position [[position]]; float clip [[clip_distance]]; };
struct ShadowV_NoCut { float4 position [[position]]; };

// Drawn flat, not lowered as the view is (drawn): every shader looks shadows up where a thing stands on the flat world.
// What the cut takes away casts no shadow.
vertex ShadowV vs_shadow(uint vid [[vertex_id]],
                         constant ShadowU &s [[buffer(0)]], const device uint *quads [[buffer(1)]], const device int4 *origins [[buffer(2)]]) {
    uint qi = vid >> 2u;
    uint corner = vid & 3u;
    uint qb = qi * 5u;
    uint w0 = quads[qb + 0u], w1 = quads[qb + 1u], w2 = quads[qb + 2u], w3 = quads[qb + 3u];
    QuadIn q;
    q.a = short4(int(w0 << 16u) >> 16, int(w0) >> 16, int(w1 << 16u) >> 16, int(w1) >> 16);
    q.b = ushort4(w2 & 0xFFFFu, w2 >> 16u, w3 & 0xFFFFu, w3 >> 16u);
    q.m = ushort2(0u, 0u);
    int4 co = origins[qi >> 6u];
    float3 org = float3(co.xyz - s.eye_i.xyz) - s.eye_f.xyz;
    float3 rel = org + quad_pos_flip(float3(q.a.xyz), float(q.a.w), float(q.b.x), uint(q.b.z), corner) * quad_scale(co.w);
    Cut k = cut_corner(q, rel.y, org.y, float(co.w), s.cut);
    ShadowV o;
    o.position = s.vp * float4(rel.x, k.y, rel.z, 1.0);
    o.clip = k.clip;
    return o;
}

vertex ShadowV_NoCut vs_shadow_nocut(uint vid [[vertex_id]],
                                     constant ShadowU &s [[buffer(0)]], const device uint *quads [[buffer(1)]], const device int4 *origins [[buffer(2)]]) {
    uint qi = vid >> 2u;
    uint corner = vid & 3u;
    uint qb = qi * 5u;
    uint w0 = quads[qb + 0u], w1 = quads[qb + 1u], w2 = quads[qb + 2u], w3 = quads[qb + 3u];
    float3 p0 = float3(int(w0 << 16u) >> 16, int(w0) >> 16, int(w1 << 16u) >> 16);
    float a_w = float(int(w1) >> 16);
    float b_x = float(w2 & 0xFFFFu);
    int4 co = origins[qi >> 6u];
    float3 org = float3(co.xyz - s.eye_i.xyz) - s.eye_f.xyz;
    float3 rel = org + quad_pos_flip(p0, a_w, b_x, w3 & 0xFFFFu, corner) * quad_scale(co.w);
    ShadowV_NoCut o;
    o.position = s.vp * float4(rel, 1.0);
    return o;
}

fragment void fs_shadow() {}

static float shadow_layer(float3 rel, float3 N, uint c, constant Frame &f, depth2d_array<float> map, sampler smp, bool fast_pcf) {
    float texel = f.cascade_r[c] * (3.0 / SHADOW_RES);
    float4 wp = float4(rel + N * texel, 1.0);
    uint m = c * 3u;
    float2 uv = float2(dot(f.shadow_m[m], wp), dot(f.shadow_m[m + 1u], wp));
    float z = dot(f.shadow_m[m + 2u], wp);
    if (fast_pcf || c >= 2u) return map.sample_compare(smp, uv, c, z);

    // Nine bilinear depth comparisons give weights (1-t, 1, 1, t)
    // along each axis. Combine adjacent pairs in the hardware filter.
    float2 p = uv * SHADOW_RES - 0.5, t = fract(p);
    float2 a = 2.0 - t, b = 1.0 + t;
    float2 fp = floor(p);
    float2 lo = (fp - 0.5 + 1.0 / a) * (1.0 / SHADOW_RES);
    float2 hi = (fp + 1.5 + t / b) * (1.0 / SHADOW_RES);
    float ll = map.sample_compare(smp, lo, c, z);
    float hl = map.sample_compare(smp, float2(hi.x, lo.y), c, z);
    float lh = map.sample_compare(smp, float2(lo.x, hi.y), c, z);
    float hh = map.sample_compare(smp, hi, c, z);
    return (a.y * (a.x * ll + b.x * hl) + b.y * (a.x * lh + b.x * hh)) * (1.0 / 9.0);
}

static float shadow_at(float3 rel, float3 N, constant Frame &f, depth2d_array<float> map, sampler smp, bool water, bool fast_pcf) {
    if (f.sun.y <= -0.04) return 0.0;
    float dist = length(rel - f.focus.xyz);
    uint c = dist < f.cascade_r.x * 0.9 ? 0u : dist < f.cascade_r.y * 0.9 ? 1u : dist < f.cascade_r.z * 0.9 ? 2u : 3u;
    if (water && c >= 2u) return 1.0;   // far maps no longer resolve a river bank
    float r = f.cascade_r[c];
    if (dist > r * 0.9) return 1.0;
    float lit = shadow_layer(rel, N, c, f, map, smp, water || fast_pcf);
    if (c == 3u || (water && c == 1u)) return mix(lit, 1.0, smoothstep(0.75, 0.9, dist / r));
    if (dist > r * 0.84) {
        float next = shadow_layer(rel, N, c + 1u, f, map, smp, water || fast_pcf);
        lit = mix(lit, next, smoothstep(0.84, 0.9, dist / r));
    }
    return lit;
}

// A box of blocks shown on the faces of the blocks inside it: tinted, and lined where they meet
// the box's sides, the line no thinner than a pixel and a half.
static float3 outlined(float3 col, float3 rel, float3 N, float4 box, float3 size, float3 line, float tint) {
    if (box.w < 0.5) return col;
    float3 local = rel - N * 0.5 - box.xyz;
    if (any(local < -0.001) || any(local > size + 0.001)) return col;
    float3 p = rel - box.xyz, e = min(p, size - p);   // how far from the box's sides
    float3 w = max(1.5 * fwidth(p), float3(0.03));
    float3 near = 1.0 - smoothstep(0.6 * w, w, e);
    float edge = abs(N.x) > 0.5 ? max(near.y, near.z) : abs(N.y) > 0.5 ? max(near.x, near.z) : max(near.x, near.y);
    return mix(col, line, max(tint, 0.85 * edge));
}

// The cut opens a roof and bare mode removes the crowns. Fade their
// diffuse shade before the near volume gives way to columns.
static float open_sky(float sky, uint shelter, float3 rel, constant Frame &f) {
    if (f.cut.x < 1e8) return 1.0;
    if (shelter == 0u || f.cut.y > 0.5) return sky;
    float near = 1.0 - smoothstep(128.0, 224.0, length(rel - f.focus.xyz));
    return sky * (1.0 - 0.065 * float(shelter) * near);
}

// when it wraps. The phase varies continuously along a reach, so there
// are no square patches changing direction as a whole.
static float3 flow_phases(float2 xz, constant Frame &f) {
    float t = f.water_phase.y / 1.8 + 0.28 * sin(dot(xz, float2(0.31, 0.19)));
    float2 phases = fract(float2(t, t + 0.5));
    float weight = 1.0 - abs(2.0 * phases.x - 1.0);
    return float3((phases - 0.5) * 1.8, weight * weight * (3.0 - 2.0 * weight));
}

// Inline 2-tap counter-drifting flow-advected projected caustics (submerged sunlit faces <120 m).
static float3 sample_caustics(float2 w_xz, float sub_depth, float2 flow, float dist, float3 sun, float turb_atten,
                              constant Frame &f, texture2d<float> caustics, sampler caust_smp) {
    if (dist > 120.0 || sub_depth <= 0.015 || sun.y <= 0.04) return float3(0.0);
    float cos_s = sqrt(max(1.0 - (1.0 - sun.y * sun.y) / (1.333 * 1.333), 0.18));
    float2 proj = w_xz - sun.xz * (sub_depth / (cos_s * 1.333));
    float3 ph = flow_phases(w_xz, f);
    float2 adv = flow * 0.18;
    float2 uv0 = proj * 0.31 + f.water_phase.z * float2(5.0, -4.0) / 64.0 - adv * ph.x;
    float2 uv1 = proj * 0.23 - f.water_phase.z * float2(4.0, 6.0) / 64.0 - adv * ph.y;
    float px = max(length(dfdx(proj)), length(dfdy(proj)));
    float lod = clamp(log2(max(px * 32.0, 1.0)), 0.0, 6.0);
    float3 c_rgb;
    if (dist < 28.0) {
        // Subtle chromatic dispersion on shallow sunlit stone/sand beds close up.
        float2 disp = sun.xz * (0.014 * min(sub_depth, 2.5));
        float r0 = caustics.sample(caust_smp, uv0 + disp, level(lod)).r;
        float g0 = caustics.sample(caust_smp, uv0,        level(lod)).r;
        float b0 = caustics.sample(caust_smp, uv0 - disp, level(lod)).r;
        float r1 = caustics.sample(caust_smp, uv1 - disp, level(lod)).r;
        float g1 = caustics.sample(caust_smp, uv1,        level(lod)).r;
        float b1 = caustics.sample(caust_smp, uv1 + disp, level(lod)).r;
        c_rgb = mix(float3(r1, g1, b1), float3(r0, g0, b0), ph.z);
    } else {
        float c0 = caustics.sample(caust_smp, uv0, level(lod)).r;
        float c1 = caustics.sample(caust_smp, uv1, level(lod)).r;
        c_rgb = float3(mix(c1, c0, ph.z));
    }
    float fade = smoothstep(0.015, 0.14, sub_depth) * exp(-turb_atten * sub_depth) * (1.0 - smoothstep(70.0, 120.0, dist));
    float sharp = 1.0 - smoothstep(0.12, 0.55, px);
    return pow(saturate(c_rgb * 1.45), float3(2.3)) * (1.35 * fade * (0.25 + 0.75 * sharp));
}

fragment float4 fs_terrain(TerrainV_NoCut in [[stage_in]], constant Frame &f [[buffer(0)]],
                           depth2d_array<float> shadow_map [[texture(0)]], sampler shadow_smp [[sampler(0)]],
                           texture2d_array<float> blocks [[texture(1)]], sampler block_smp [[sampler(1)]],
                           texture2d<float> lifted [[texture(2)]], sampler smp [[sampler(2)]], texture2d<float> seen [[texture(3)]],
                           texture2d<float> water_floor [[texture(4)]], sampler wf_smp [[sampler(4)]],
                           texture2d<float> water_dyn [[texture(5)]], sampler wd_smp [[sampler(5)]],
                           texture2d<uint>  water_flags [[texture(6)]], sampler wfl_smp [[sampler(6)]],
                           texture2d<float> water_sub_floor [[texture(7)]], sampler wsf_smp [[sampler(7)]],
                           texture2d<float> water_sub_depth [[texture(8)]], sampler wsd_smp [[sampler(8)]],
                           texture2d<float> caustics [[texture(9)]], sampler caust_smp [[sampler(9)]],
                           texture2d<float> porosity_lut [[texture(10)]], sampler por_smp [[sampler(10)]],
                           texture2d<float> secondary [[texture(11)]], sampler sec_smp [[sampler(11)]],
                           texture2d<float> cmap [[texture(12)]]) {
    uint info = in.flat_u.x;
    uint aux = in.flat_u.y;
    uint face = info & 7u;
    uint mat = (info >> 8u) & 0xFFFFu;
    uint lighting = info >> 27u;
    uint made = (info >> 24u) & 7u;   // what the cut made of this face (cut_corner)
    float3 rel = in.rel_ao.xyz;
    float3 N = FACE_N[face];
    float dist = length(rel);
    float3 world = rel + f.cam.xyz;
    // Ground this deep under the sea is black: the water takes all its light (below), so none of it is worked out.
    if (f.cam.w - world.y > DARK && f.submerged.x <= 0.0) return float4(apply_fog_d(float3(0.0), rel, dist, in.position.xy, f, cmap, smp, seen), 1.0);

    bool is_near = (aux >> 31u) != 0u;
    uint cell_u = is_near ? 1u : aux >> 16u;
    uint growth = is_near ? (aux >> 16u) & 63u : 0u;
    float cell = float(cell_u);
    float inv_cell = 1.0 / cell;
    bool outcrop = mat >= uint(f.outcrop.z) && mat <= uint(f.outcrop.w);
    uint slope_bits = aux & 0xFFFFu;
    float3 soft = N;
    if (slope_bits != 0u) {
        float2 g = (float2(slope_bits & 255u, slope_bits >> 8u) - 128.0) * (1.0 / 127.0);
        float far_n = outcrop ? smoothstep(1.0, 2.3, cell) : smoothstep(2.0, 12.0, cell);
        soft = normalize(N * (1.0 - far_n) + float3(g.x, sqrt(max(1.0 - dot(g, g), 0.0)), g.y));
    }
    float3 albedo;
    if ((made & 1u) != 0u) {
        albedo = float3(0.062, 0.060, 0.058);
    } else {
        float3 inside = world - N * (0.5 * cell);   // a point safely inside the cell this face belongs to
        float2 uv = face < 2u ? float2(world.z, -world.y) : face < 4u ? world.xz : float2(world.x, -world.y);
        float2 dx = dfdx(uv), dy = dfdy(uv);
        uint layer = mat * 2u + (face == 2u || face == 3u ? 0u : 1u);
        float d2x = dot(dx, dx), d2y = dot(dy, dy);
        // On far terrain where 4x anisotropic footprint already resolves to the 1x1 mip 4, skip
        // tile turning + hash21 + 4x aniso and read the L1-resident 1x1 mip directly.
        if (min(d2x, d2y) >= 1.0 || max(d2x, d2y) >= 16.0) {
            albedo = blocks.sample(block_smp, float2(0.5), layer, level(4.0)).rgb;
        } else {
            if (face == 2u || face == 3u) {
                float2 turned = fract(uv) - 0.5;
                uint quarter = uint(hash21(floor(world.xz) + 3.0) * 4.0);
                uv = turn_tile(turned, quarter) + 0.5;
                if ((growth & 32u) != 0u) {
                    float2 offset = float2(hash21(floor(inside.xz)),  hash21(floor(inside.xz) + 81.0));
                    uv = fract(uv + floor(offset * 16.0) / 16.0);
                }
                dx = turn_tile(dx, quarter);
                dy = turn_tile(dy, quarter);
            }
            albedo = blocks.sample(block_smp, uv, layer, gradient2d(dx, dy)).rgb;
        }
        float patches = vnoise(inside.xz * (1.0 / 41.0)) * 0.6 + vnoise(inside.xz * (1.0 / 11.0)) * 0.4;
        float bfade = saturate(1.0 - dist * (inv_cell * 0.005));
        bool is_decid = mat == uint(f.cut.z) || mat == uint(f.cut.w);
        float block = (bfade > 0.0 || is_decid) ? hash21(floor(inside.xz * inv_cell) + floor(inside.y * inv_cell) * 31.0) : 0.5;
        // Macro-scale geological & ecological mottling (280 m, 1,200 m, 5,200 m) fades in past walking
        // distance so mid-to-orbital continental views show organic multi-km tonal structure rather than
        // flat uniform swatches while 1 m blocks stay crisp up close.
        float2 mp = inside.xz;
        float m1 = vnoise(mp / 280.0 + float2(13.7, 29.1));
        float m2 = vnoise(float2(mp.x * 0.8 - mp.y * 0.6, mp.x * 0.6 + mp.y * 0.8) / 1200.0 + float2(47.3, 19.4));
        float m3 = vnoise(float2(mp.x * 0.6 + mp.y * 0.8, -mp.x * 0.8 + mp.y * 0.6) / 5200.0 + float2(81.2, 63.8));
        float macro_v = m1 * 0.45 + m2 * 0.35 + m3 * 0.20;
        float macro_w = smoothstep(80.0, 600.0, dist);
        float micro_w = 1.0 - 0.45 * smoothstep(200.0, 2400.0, dist);
        albedo *= 1.0 + (patches - 0.5) * 0.24 * micro_w
                      + (macro_v - 0.5) * 0.22 * macro_w
                      + (block - 0.5) * 0.10 * saturate(1.0 - dist / (cell * 200.0));
        // Subtle warm/cool mineral-moisture mottling, steep-face crevice contrast and equatorward/poleward
        // slope-aspect microclimate tinting (masked off bright snow and near 1 m vertical block sides).
        float lum = dot(albedo, float3(0.30, 0.59, 0.11));
        float non_snow = 1.0 - smoothstep(0.55, 0.78, lum);
        float3 macro_tint = mix(float3(0.94, 0.98, 1.04), float3(1.07, 1.01, 0.92), m2 * 0.65 + m3 * 0.35);
        albedo *= mix(float3(1.0), macro_tint, 0.55 * macro_w * non_snow);
        float slope_mask = face == 2u ? 1.0 : smoothstep(2.0, 16.0, cell);
        float steep_crev = smoothstep(0.06, 0.38, saturate(1.0 - soft.y)) * slope_mask * non_snow;
        // The stone is visible up close. Farther away read the weathered
        // surface across several beds. Upright dark joints meet the washes
        // crossing the face. Use the same point on both sides of a step.
        albedo = mix(albedo, float3(lum) * 0.84, 0.22 * steep_crev);
        if (outcrop) {
            float wall = smoothstep(0.14, 0.68, length(soft.xz));
            float wash = smoothstep(24.0, 405.0, dist) * wall;
            float2 p = rel.xz + f.outcrop.xy;
            float2 u = float2(0.92 * p.x + 0.39 * p.y, 0.92 * p.y - 0.39 * p.x);
            float via_x = smoothstep(0.16, 0.86, abs(soft.z));
            float2 grain = p + float2(0.073, -0.037) * world.y;
            float stone = vnoise((u + float2(0.085, -0.032) * world.y) / float2(228.0, 132.0));
            float seam = vnoise((u + float2(-0.35, 0.46) * world.y) / 61.0);
            float2 streaks = grain + 9.0 * seam;
            float split = mix(vnoise(float2(streaks.y / 29.0, world.y / 210.0)),
                              vnoise(float2(streaks.x / 29.0, world.y / 210.0)), via_x);
            float detail = 1.0 - smoothstep(6.0, 25.0, cell);
            float streak = vnoise((grain + float2(0.05, 0.18) * world.y) / float2(11.0, 16.0));
            float crack = 1.0 - smoothstep(0.16, 0.45, 0.76 * split + 0.24 * streak);
            float stain = smoothstep(0.19, 0.71, 0.55 * stone + 0.30 * split + 0.15 * seam);
            float3 dust = mix(float3(0.052, 0.062, 0.080), float3(0.194, 0.170, 0.148), stain);
            dust *= 0.65 + 0.43 * seam + 0.24 * patches;
            float weather = 1.0 + detail * (0.36 * (streak - 0.5) - crack * (0.28 + 0.24 * seam));
            dust *= weather;
            albedo *= mix(1.0, weather * (0.65 + 0.63 * stain), wall * smoothstep(4.0, 35.0, dist));
            albedo = mix(albedo, dust, 0.92 * wash);
        }
        float aspect_strength = smoothstep(0.04, 0.30, length(soft.xz)) * slope_mask * non_snow;
        float3 aspect_tint = mix(float3(0.94, 0.99, 1.05), float3(1.06, 1.01, 0.93), saturate(soft.z * 0.5 + 0.5));
        albedo *= mix(float3(1.0), aspect_tint, 0.65 * aspect_strength);
        // Deciduous crowns turn in patches. The clock changes colour, never occupancy.
        if (is_decid) {
            bool birch = mat == uint(f.cut.z);
            float day = f.screen.w + (patches - 0.5) * 32.0 + (block - 0.5) * 6.0;
            float green = smoothstep(65.0, 111.0, day) * (1.0 - smoothstep(253.0, 296.0, day));
            float gold = smoothstep(252.0, 279.0, day) * (1.0 - smoothstep(296.0, 331.0, day));
            float3 late = mix(float3(0.57, 0.42, 0.23), birch ? float3(1.62, 1.03, 0.15) : float3(0.94, 0.81, 0.26), gold);
            albedo = mix(albedo.g * late, albedo, green);
        }
        if ((growth & 32u) != 0u) {
            float stain = vnoise(world.xz * 0.41 + world.y * 0.21);
            albedo *= mix(float3(0.62, 0.68, 0.71), float3(1.18, 1.05, 0.89), stain);
        }
        if ((growth & 31u) != 0u) {
            if ((growth & 16u) != 0u) albedo *= float3(0.61, 0.58, 0.48);
            float moss = float(growth & 15u) * (1.0 / 15.0);
            float3 pixel = floor(world * 16.0) * (1.0 / 16.0);
            float2 at = pixel.xz + float2(0.71, 0.63) * pixel.y;
            float patch = vnoise(at * 3.5) * 0.8 + hash21(at) * 0.2;
            float cover = smoothstep(0.88, 1.13, patch + moss * (N.y > 0.0 ? 0.82 : 0.60));
            albedo = mix(albedo, float3(0.46, 0.86, 0.19) * (0.045 + albedo.g), cover);
        }
        if ((made & 4u) != 0u) {
            float px = max(fwidth(world.x), fwidth(world.z));
            float2 e = min(fract(world.xz), 1.0 - fract(world.xz));
            albedo *= 1.0 - 0.22 * (1.0 - smoothstep(0.4 * px, 1.2 * px, min(e.x, e.y))) * saturate(1.5 - 10.0 * px);
        }
    }

    float3 rd = rel / max(dist, 1e-4);
    float shelter = float((info >> 4u) & 15u) * (1.0 / 15.0);
    float sky = open_sky(1.0 - shelter, lighting >> 2u, rel, f);
    // ---- Mine-Safe Toroidal Water Lookup, Lagarde Wetness, Beer-Lambert & Caustics ----
    // Skip all water/porosity/sub/secondary texture fetches on leaf faces ((lighting & 1u) != 0u)!
    bool is_leaf = (lighting & 1u) != 0u;
    float porosity = 0.0;
    float wet_darken = 1.0;
    float wet_rough = 0.35;
    float sub_depth = 0.0;
    uint water_type = 0u;
    float2 water_flow = float2(0.0);
    float water_turb = 0.0;
    float wetness = 0.0;

    if (!is_leaf) {
        bool is_vert_face = abs(N.y) < 0.5;
        float floor_tol = is_vert_face ? 1.0 : 0.5;
        float2 rel_focus = abs(rel.xz - f.focus.xz);
        bool in_sim = f.cam_world.z > 1.0 && is_near && rel_focus.x < 288.0 && rel_focus.y < 288.0;
        float2 sample_xz = rel.xz + (is_vert_face ? N.xz * 0.5 : float2(0.0));

        // Fast dry-terrain path: read 1-byte water_flags first; skip water_floor (4B),
        // water_dyn (8B), secondary (32B), and porosity_lut (16B) on dry hillsides (~95% of pixels!).
        bool has_sim_cell = false;
        float wick_above = -1.0;
        if (in_sim) {
            int2 cell_i = int2(floor(sample_xz + f.cam_world.xy)) & 1023;
            uint2 tc = uint2(cell_i);
            uint flg = water_flags.read(tc).r;
            bool cell_wet = (flg & 1u) != 0u;
            float2 ruv = (sample_xz + f.water_win.xy) * (1.0 / 128.0);
            bool in_sec = ruv.x > 0.02 && ruv.x < 0.98 && ruv.y > 0.02 && ruv.y < 0.98;
            bool need_fl = cell_wet || in_sec || (world.y < f.cam.w && sky > 0.01) || (f.mark_size.w > 0.5);
            if (need_fl) {
                float fl = water_floor.read(tc).r;
                if (fl < 5e5) {
                    has_sim_cell = true;
                    if (cell_wet) {
                        float4 dyn = water_dyn.read(tc);
                        float d0 = dyn.x;
                        if (d0 > 0.015) {
                            float surf = fl + d0;
                            // Gate strictly on world.y >= fl - floor_tol so dry mines under rivers stay untinted;
                            // allow a small 3 m tolerance ONLY when sky-exposed (sky > 0.01) so 4x MSAA pixel-center
                            // extrapolation across 1 m submerged sea-floor/riverbed steps never misses Beer-Lambert.
                            if ((world.y >= fl - floor_tol || (sky > 0.01 && fl - world.y <= 3.0)) && world.y < surf) {
                                sub_depth = surf - world.y;
                                water_type = (flg >> 4u) & 7u;
                                water_flow = dyn.yz;
                                water_turb = unpack_foam_turb(dyn.w).y;
                                wetness = 1.0;
                            } else if (world.y >= fl - 0.5 && world.y < surf + 0.70) {
                                // Capillary wicking band on banks immediately above the waterline (por.a*0.55 <= 0.55).
                                wick_above = max(world.y - surf, 0.0);
                            }
                        }
                    }
                    // Check sparse active-cut-band underground override ONLY when active sub spans exist (f.mark_size.w > 0.5).
                    if (sub_depth <= 0.0 && f.mark_size.w > 0.5) {
                        float sfl = water_sub_floor.read(tc).r;
                        float sd = water_sub_depth.read(tc).r;
                        if (sfl < 5e5 && sd > 0.015) {
                            float ssurf = sfl + sd;
                            if (world.y >= sfl - floor_tol && world.y < ssurf) {
                                sub_depth = ssurf - world.y;
                                water_type = 2u; // Karst / subterranean groundwater
                                wetness = 1.0;
                            } else if (world.y >= sfl - 0.5 && world.y < ssurf + 0.55) {
                                float aw = max(world.y - ssurf, 0.0);
                                wick_above = wick_above < 0.0 ? aw : min(wick_above, aw);
                            }
                        }
                    }
                    // GPU advected receding swash / splash wetness within the 128 m secondary window (surface-exposed only).
                    if (in_sec && abs(world.y - fl) < 1.6) {
                        float adv_wet = secondary.sample(sec_smp, ruv, level(0.0)).b;
                        wetness = max(wetness, adv_wet * (1.0 - smoothstep(0.5, 1.6, abs(world.y - fl))));
                    }
                }
            }
        }
        if (!has_sim_cell && world.y < f.cam.w && sky > 0.01) {
            // Level 1+ or unloaded Level-0 slot: exposed sea bed only (never dry caves below sea level).
            sub_depth = f.cam.w - world.y;
            water_type = 0u;
            wetness = 1.0;
        }

        // Legacy static shore wetness fallback & light rain sheen on sky-exposed surfaces.
        if ((lighting & 2u) != 0u && dist < 120.0) {
            wetness = max(wetness, 0.72 * (1.0 - smoothstep(60.0, 120.0, dist)));
        }
        if (f.submerged.w > 0.01 && N.y > 0.1 && sky > 0.45 && (made & 5u) == 0u) {
            wetness = max(wetness, f.submerged.w * 0.55 * saturate(N.y));
        }

        if (wetness > 0.001 || wick_above >= 0.0) {
            float4 por = porosity_lut.read(uint2(mat & 255u, 0u));
            porosity = por.r;
            wet_darken = por.g;
            wet_rough = max(por.b, 0.10);
            if (wick_above >= 0.0) {
                float wick_m = por.a * 0.55;
                if (wick_above < wick_m + 0.15) {
                    wetness = max(wetness, 1.0 - smoothstep(0.0, max(wick_m, 0.06), wick_above));
                }
            }
        }
    }

    // Apply Lagarde (2012) physically based porosity darkening before lighting.
    float wet_eff = wetness * (1.0 - smoothstep(140.0, 260.0, dist));
    albedo *= mix(1.0, wet_darken, wet_eff * porosity);

    float3 sun = f.sun.xyz;
    float ndl = saturate(dot(soft, sun));
    bool turned = dot(N, sun) <= 0.0;
    float offset = turned ? 1.5 : (outcrop ? 0.75 * smoothstep(1.0, 2.0, cell) : 0.0);
    float3 probe = rel + soft * (offset * cell);
    float shade = cloud_shade(rel, f, cmap, smp);
    bool through = (lighting & 1u) != 0u && turned && dist < LEAF_FAR;
    if (through) {
        ndl = 0.42 * saturate(-dot(N, sun)) * (1.0 - smoothstep(32.0, LEAF_FAR, dist));
        probe = rel + sun * 1.35;
    }
    float lit = ndl > 0.0 ? shadow_at(probe, through ? sun : turned ? soft : N, f, shadow_map, shadow_smp, false, false) * shade : 0.0;
    float ao = mix(in.rel_ao.w, 1.0, 0.83 * (outcrop ? smoothstep(1.0, 2.5, cell) : smoothstep(2.0, 16.0, cell)));
    // The mesher measures the sky in the air beside this face. Under
    // rock the ground outside contributes less bounce than the stone
    // around us. Keep the direction of openings and the time of day.
    float3 ambient = sky_ambient(soft, f) * sky;
    if (is_near && shelter > 0.0) {
        if (f.cut.x < 1e8) {
            // A ledge several blocks below the cut should read below
            // the cap, even if both are the same pale limestone.
            float well = shelter * smoothstep(0.0, 7.0, f.cut.x - rel.y);
            lit *= 1.0 - 0.56 * well;
            ambient *= 1.0 - 0.42 * well;
        } else {
            float3 bounce = f.skylight.xyz * float3(0.63, 0.68, 0.74) * (0.85 + 0.15 * N.y);
            ambient = mix(ambient, bounce * (sky + 0.11 * shelter), shelter);
        }
    }
    float3 direct_light = f.sunlight.xyz * ndl * lit * mix(1.0, ao, 0.45) * (cell > 1.0 ? sky : 1.0);
    float3 amb_light = ambient * ao * mix(0.7, 1.0, shade);

    // Add inline refracted caustics on sunlit submerged beds (<120 m).
    if (sub_depth > 0.015 && lit > 0.01 && N.y > -0.2) {
        WaterOptics copt = f.optics[min(water_type, 5u)];
        float3 caust = sample_caustics(world.xz, sub_depth, water_flow, dist, sun, copt.sigma_s.w + water_turb * 1.2, f, caustics, caust_smp);
        direct_light += f.sunlight.xyz * caust * lit * saturate(dot(soft, sun) * 0.8 + 0.2);
    }

    float3 col = albedo * (direct_light + amb_light);

    // Wet water-film GGX specular sheen on exposed wet banks (above water only).
    if (wet_eff > 0.02 && sub_depth <= 0.0 && dist < 140.0 && porosity > 0.15) {
        float3 V = -rd;
        float3 H = normalize(V + sun);
        float ndh = saturate(dot(soft, H));
        float ndv = saturate(dot(soft, V));
        float a = mix(0.65, wet_rough, wet_eff);
        float a2 = a * a;
        float d_den = ndh * ndh * (a2 - 1.0) + 1.0;
        float D = a2 / max(M_PI_F * d_den * d_den, 1e-4);
        float F = 0.02 + 0.98 * pow(1.0 - saturate(dot(H, V)), 5.0);
        float spec = D * F * 0.25 / max(ndv * ndl + 0.15, 0.15);
        col += f.sunlight.xyz * min(spec, 3.0) * wet_eff * lit * saturate(dot(N, sun));
        // Subtle sky reflection on slick wet stone/silt
        float F_sky = 0.02 + 0.98 * pow(1.0 - ndv, 5.0);
        col += sky_color(reflect(rd, soft), f) * (F_sky * 0.22 * wet_eff * sky);
    }

    // Two-way Snell-refracted Beer-Lambert extinction for submerged surfaces (exact #14).
    if (sub_depth > 0.0 && f.submerged.x <= 0.0) {
        WaterOptics opt = f.optics[min(water_type, 5u)];
        float3 sigma_t = opt.sigma_a.xyz + opt.sigma_s.xyz + float3(0.45, 0.38, 0.28) * water_turb;
        float cos_s = sqrt(max(1.0 - (1.0 - sun.y * sun.y) / (1.333 * 1.333), 0.18));
        float cos_v = sqrt(max(1.0 - (1.0 - rd.y * rd.y) / (1.333 * 1.333), 0.18));
        float d_sun = sub_depth / cos_s;
        float d_view = sub_depth / cos_v;
        col *= exp(-sigma_t * (d_sun + d_view));
    }

    if (cell < 1.5) {
        col = outlined(col, rel, N, f.target, float3(1.0), f.target.w > 1.5 ? float3(2.2, 2.0, 1.2) : float3(0.0), 0.0);
        col = outlined(col, rel, N, f.mark, f.mark_size.xyz, float3(1.9, 1.2, 0.25), 0.12);
    }

    if (f.submerged.x > 0.0) {
        col = underwater_fog_base(col, rel, f) + underwater_shafts(rel, in.position.xy, f, shadow_map, shadow_smp, caustics, caust_smp);
        return float4(col, 1.0);
    }
    return float4(apply_fog_d(col, rel, dist, in.position.xy, f, cmap, smp, seen), 1.0);
}

// Near leaves: alpha-to-coverage with early discard of clear gaps before noise, shadows, and fog.
fragment float4 fs_leaf(TerrainV_NoCut in [[stage_in]], constant Frame &f [[buffer(0)]],
                        depth2d_array<float> shadow_map [[texture(0)]], sampler shadow_smp [[sampler(0)]],
                        texture2d_array<float> blocks [[texture(1)]], sampler block_smp [[sampler(1)]],
                        texture2d<float> lifted [[texture(2)]], sampler smp [[sampler(2)]], texture2d<float> seen [[texture(3)]],
                        texture2d<float> cmap [[texture(4)]],
                        bool outside [[front_facing]]) {
    uint info = in.flat_u.x;
    uint aux = in.flat_u.y;
    uint face = info & 7u;
    uint mat = (info >> 8u) & 0xFFFFu;
    uint lighting = info >> 27u;
    float3 rel = in.rel_ao.xyz;
    float3 N = FACE_N[face];
    float dist = length(rel);
    float3 world = rel + f.cam.xyz;
    float2 uv = face < 2u ? float2(world.z, -world.y) : face < 4u ? world.xz : float2(world.x, -world.y);
    float2 dx = dfdx(uv), dy = dfdy(uv);
    if (face == 2u || face == 3u) {
        float2 turned = fract(uv) - 0.5;
        uint quarter = uint(hash21(floor(world.xz) + 3.0) * 4.0);
        uv = turn_tile(turned, quarter) + 0.5;
        dx = turn_tile(dx, quarter);
        dy = turn_tile(dy, quarter);
    }
    float4 tile = blocks.sample(block_smp, uv, mat * 2u + (face == 2u || face == 3u ? 0u : 1u), gradient2d(dx, dy));
    float cut = max(saturate((tile.a - 0.5) / max(fwidth(tile.a), 1e-4) + 0.5), smoothstep(0.6 * LEAF_FAR, LEAF_FAR, dist));
    if (cut < 0.02) discard_fragment();

    float3 inside = world - N * 0.5;
    float block = hash21(floor(inside.xz) + floor(inside.y) * 31.0);
    float3 albedo = tile.rgb;
    float patches = vnoise(inside.xz * (1.0 / 41.0)) * 0.6 + vnoise(inside.xz * (1.0 / 11.0)) * 0.4;
    albedo *= 1.0 + (patches - 0.5) * 0.24 + (block - 0.5) * 0.10 * saturate(1.0 - dist * 0.005);
    if (mat == uint(f.cut.z) || mat == uint(f.cut.w)) {
        bool birch = mat == uint(f.cut.z);
        float day = f.screen.w + (patches - 0.5) * 32.0 + (block - 0.5) * 6.0;
        float green = smoothstep(65.0, 111.0, day) * (1.0 - smoothstep(253.0, 296.0, day));
        float gold = smoothstep(252.0, 279.0, day) * (1.0 - smoothstep(296.0, 331.0, day));
        float3 late = mix(float3(0.57, 0.42, 0.23), birch ? float3(1.62, 1.03, 0.15) : float3(0.94, 0.81, 0.26), gold);
        albedo = mix(albedo.g * late, albedo, green);
    }

    uint slope_bits = aux & 0xFFFFu;
    float3 soft = N;
    if (slope_bits != 0u) {
        float2 g = (float2(slope_bits & 255u, slope_bits >> 8u) - 128.0) * (1.0 / 127.0);
        soft = normalize(N + float3(g.x, sqrt(max(1.0 - dot(g, g), 0.0)), g.y));
    }
    float3 sun = f.sun.xyz;
    float ndl = saturate(dot(soft, sun));
    bool turned = dot(N, sun) <= 0.0;
    float3 probe = turned ? rel + soft * 1.5 : rel;
    float shade = cloud_shade(rel, f, cmap, smp);
    bool through = (lighting & 1u) != 0u && turned && outside;
    if (through) {
        ndl = 0.42 * saturate(-dot(N, sun)) * (1.0 - smoothstep(32.0, LEAF_FAR, dist));
        probe = rel + sun * 1.35;
    }
    float lit = ndl > 0.0 && outside ? shadow_at(probe, through ? sun : turned ? soft : N, f, shadow_map, shadow_smp, false, true) * shade : 0.0;
    float ao = in.rel_ao.w;
    float sky = 1.0 - float((info >> 4u) & 15u) * (1.0 / 15.0);
    sky = open_sky(sky, lighting >> 2u, rel, f);
    float3 col = albedo * (f.sunlight.xyz * ndl * lit * mix(1.0, ao, 0.45) + sky_ambient(soft, f) * ao * sky * mix(0.7, 1.0, shade));

    col = outlined(col, rel, N, f.target, float3(1.0), f.target.w > 1.5 ? float3(2.2, 2.0, 1.2) : float3(0.0), 0.0);
    col = outlined(col, rel, N, f.mark, f.mark_size.xyz, float3(1.9, 1.2, 0.25), 0.12);
    if (f.submerged.x > 0.0) return float4(underwater_fog_base(col, rel, f), cut);
    return float4(apply_fog_d(col, rel, dist, in.position.xy, f, cmap, smp, seen), cut);
}

// ---- ground plants ------------------------------------------------------------------------

// Two pictures crossed in an X over a column (plants.odin), set off its middle, turned and sized
// by its hash. They thin out from PLANT_NEAR to PLANT_FAR, each sinking into the ground as it
// reaches its own distance, so the edge of where they are drawn is never a line.
constant float PLANT_NEAR = 70.0, PLANT_FAR = 190.0, PLANT_ABOVE = 256.0;   // render.odin skips chunks beyond PLANT_FAR, or from above PLANT_ABOVE

struct PlantV {
    float4 position [[position]];
    float4 rel_up;              // xyz: rel, w: rise (metres over ground)
    float2 uv;                  // across the picture, and up the plant in pictures
    uint2  flat_u [[flat]];     // x: layer, y: info
    float4 flat_amb_ndl [[flat]]; // xyz: sky_ambient(soft), w: ndl
    float4 flat_soft_straw [[flat]]; // xyz: soft, w: straw factor (0 when not straw)
    float  clip [[clip_distance]];
};

struct PlantV_NoCut {
    float4 position [[position]];
    float4 rel_up;
    float2 uv;
    uint2  flat_u [[flat]];
    float4 flat_amb_ndl [[flat]];
    float4 flat_soft_straw [[flat]];
};

vertex PlantV vs_plant(uint vid [[vertex_id]],
                       constant Frame &f [[buffer(0)]], const device uint *quads [[buffer(1)]], const device int4 *origins [[buffer(2)]]) {
    uint pi = vid >> 3u;
    uint plane = (vid >> 2u) & 1u;
    uint c = vid & 3u;
    uint qb = pi * 5u;
    uint w0 = quads[qb + 0u], w1 = quads[qb + 1u], w2 = quads[qb + 2u], w3 = quads[qb + 3u];
    float3 qpos = float3(int(w0 << 16u) >> 16, int(w0) >> 16, int(w1 << 16u) >> 16);
    uint h = w2 & 0xFFFFu;
    int4 co = origins[pi >> 6u];
    float3 org = float3(co.xyz - f.eye_i.xyz) - f.eye_f.xyz;
    float r0 = float(h & 255u) * (1.0 / 255.0), r1 = float(h >> 8u) * (1.0 / 255.0);
    float3 foot = org + qpos + float3(0.2 + 0.6 * r0, 0.0, 0.2 + 0.6 * r1);
    float clip_v = f.cut.x - foot.y + 0.002;
    float reach = f.focus.w > 0.5 ? mix(PLANT_FAR, PLANT_ABOVE, fract(r0 * 13.7 + r1 * 5.3)) : mix(PLANT_NEAR, PLANT_FAR, fract(r0 * 13.7 + r1 * 5.3));
    float size = float(w2 >> 16u) * 0.01 * (1.0 - smoothstep(0.8 * reach, reach, length(foot - f.focus.xyz)));
    PlantV o;
    if (size <= 0.0 || clip_v < 0.0) {
        o.position = float4(0.0, 0.0, -1.0, 1.0);
        o.rel_up = float4(0.0);
        o.uv = float2(0.0);
        o.flat_u = uint2(0u);
        o.flat_amb_ndl = float4(0.0);
        o.flat_soft_straw = float4(0.0);
        o.clip = -1.0;
        return o;
    }
    uint kind = w1 >> 16u;
    uint qbz = w3 & 0xFFFFu;
    uint packed = w3 >> 16u;
    float pictures = (kind >> 8u) != 0u ? 2.0 : 1.0;
    float turn = float(plane) * 1.571 + fract(r0 * 7.1 + r1 * 3.3) * 1.571;
    float ct = cos(turn), st = sin(turn);
    float across = float(c & 1u) * 2.0 - 1.0, rise = float(c >> 1u) * pictures * size;
    float3 p = foot + float3(ct, 0.0, st) * (0.7071 * size * across) + float3(0.0, rise, 0.0);
    float3 world = foot + f.cam.xyz;
    p.xz += rise * 0.03 * sin(f.sun.w * 1.6 + world.x * 0.35 + world.z * 0.27) * float2(0.8, 0.6);
    float2 g = (float2(packed & 255u, packed >> 8u) - 128.0) / 127.0;
    float3 soft = packed == 0u ? float3(0, 1, 0) : normalize(float3(0, 1, 0) + float3(g.x, sqrt(max(1.0 - dot(g, g), 0.0)), g.y));
    float2 facing = float2(-st, ct);
    float ndl = saturate(dot(soft, f.sun.xyz)) * mix(0.55, 1.15, abs(dot(facing, normalize(f.sun.xz + 1e-4))));
    float straw = (qbz & 256u) != 0u ? (1.0 - smoothstep(45.0, 106.0, f.screen.w) + smoothstep(253.0, 315.0, f.screen.w)) : 0.0;
    o.position = drawn(p, f);
    o.rel_up = float4(p, rise);
    o.uv = float2(float(c & 1u), float(c >> 1u) * pictures);
    o.flat_u = uint2((kind & 255u) * 2u, qbz);
    o.flat_amb_ndl = float4(sky_ambient(soft, f), ndl);
    o.flat_soft_straw = float4(soft, straw);
    o.clip = clip_v;
    return o;
}

vertex PlantV_NoCut vs_plant_nocut(uint vid [[vertex_id]],
                                   constant Frame &f [[buffer(0)]], const device uint *quads [[buffer(1)]], const device int4 *origins [[buffer(2)]]) {
    uint pi = vid >> 3u;
    uint plane = (vid >> 2u) & 1u;
    uint c = vid & 3u;
    uint qb = pi * 5u;
    uint w0 = quads[qb + 0u], w1 = quads[qb + 1u], w2 = quads[qb + 2u], w3 = quads[qb + 3u];
    float3 qpos = float3(int(w0 << 16u) >> 16, int(w0) >> 16, int(w1 << 16u) >> 16);
    uint h = w2 & 0xFFFFu;
    int4 co = origins[pi >> 6u];
    float3 org = float3(co.xyz - f.eye_i.xyz) - f.eye_f.xyz;
    float r0 = float(h & 255u) * (1.0 / 255.0), r1 = float(h >> 8u) * (1.0 / 255.0);
    float3 foot = org + qpos + float3(0.2 + 0.6 * r0, 0.0, 0.2 + 0.6 * r1);
    float reach = f.focus.w > 0.5 ? mix(PLANT_FAR, PLANT_ABOVE, fract(r0 * 13.7 + r1 * 5.3)) : mix(PLANT_NEAR, PLANT_FAR, fract(r0 * 13.7 + r1 * 5.3));
    float size = float(w2 >> 16u) * 0.01 * (1.0 - smoothstep(0.8 * reach, reach, length(foot - f.focus.xyz)));
    PlantV_NoCut o;
    if (size <= 0.0) {
        o.position = float4(0.0, 0.0, -1.0, 1.0);
        o.rel_up = float4(0.0);
        o.uv = float2(0.0);
        o.flat_u = uint2(0u);
        o.flat_amb_ndl = float4(0.0);
        o.flat_soft_straw = float4(0.0);
        return o;
    }
    uint kind = w1 >> 16u;
    uint qbz = w3 & 0xFFFFu;
    uint packed = w3 >> 16u;
    float pictures = (kind >> 8u) != 0u ? 2.0 : 1.0;
    float turn = float(plane) * 1.571 + fract(r0 * 7.1 + r1 * 3.3) * 1.571;
    float ct = cos(turn), st = sin(turn);
    float across = float(c & 1u) * 2.0 - 1.0, rise = float(c >> 1u) * pictures * size;
    float3 p = foot + float3(ct, 0.0, st) * (0.7071 * size * across) + float3(0.0, rise, 0.0);
    float3 world = foot + f.cam.xyz;
    p.xz += rise * 0.03 * sin(f.sun.w * 1.6 + world.x * 0.35 + world.z * 0.27) * float2(0.8, 0.6);
    float2 g = (float2(packed & 255u, packed >> 8u) - 128.0) / 127.0;
    float3 soft = packed == 0u ? float3(0, 1, 0) : normalize(float3(0, 1, 0) + float3(g.x, sqrt(max(1.0 - dot(g, g), 0.0)), g.y));
    float2 facing = float2(-st, ct);
    float ndl = saturate(dot(soft, f.sun.xyz)) * mix(0.55, 1.15, abs(dot(facing, normalize(f.sun.xz + 1e-4))));
    float straw = (qbz & 256u) != 0u ? (1.0 - smoothstep(45.0, 106.0, f.screen.w) + smoothstep(253.0, 315.0, f.screen.w)) : 0.0;
    o.position = drawn(p, f);
    o.rel_up = float4(p, rise);
    o.uv = float2(float(c & 1u), float(c >> 1u) * pictures);
    o.flat_u = uint2((kind & 255u) * 2u, qbz);
    o.flat_amb_ndl = float4(sky_ambient(soft, f), ndl);
    o.flat_soft_straw = float4(soft, straw);
    return o;
}

fragment float4 fs_plant(PlantV_NoCut in [[stage_in]], constant Frame &f [[buffer(0)]],
                         depth2d_array<float> shadow_map [[texture(0)]], sampler shadow_smp [[sampler(0)]],
                         texture2d_array<float> pictures [[texture(1)]], sampler pic_smp [[sampler(1)]],
                         texture2d<float> lifted [[texture(2)]], sampler smp [[sampler(2)]], texture2d<float> seen [[texture(3)]],
                         texture2d<float> cmap [[texture(4)]]) {
    uint upper = in.uv.y >= 1.0 ? 1u : 0u;
    float2 uv = float2(in.uv.x, 1.0 - (in.uv.y - float(upper)));
    float2 dx = dfdx(in.uv), dy = dfdy(in.uv);   // from the whole plant, so the seam between its pictures is not a jump
    dx.y = -dx.y;
    dy.y = -dy.y;
    float4 tex = pictures.sample(pic_smp, uv, in.flat_u.x + upper, gradient2d(dx, dy));
    // Near by sharpen the edge to a pixel. When several texels fit in a
    // pixel their mean alpha already measures coverage, even for a thin stem.
    float footprint = max(length(dx), length(dy)) * 16.0;
    float edge = saturate((tex.a - 0.5) / max(fwidth(tex.a), 1e-4) + 0.5);
    float a = mix(edge, tex.a, smoothstep(1.0, 3.0, footprint));
    if (a < 0.02) discard_fragment();

    float straw = in.flat_soft_straw.w;
    if (straw > 0.0) {
        tex.rgb = mix(tex.rgb, tex.g * float3(1.12, 0.82, 0.37), straw);
    }

    float3 rel = in.rel_up.xyz;
    float ndl = in.flat_amb_ndl.w;
    float shade = cloud_shade(rel, f, cmap, smp);
    float lit = ndl > 0.0 ? shadow_at(rel, in.flat_soft_straw.xyz, f, shadow_map, shadow_smp, false, true) * shade : 0.0;
    uint info = in.flat_u.y;
    float ao = mix(0.5, 1.0, float(info & 15u) * (1.0 / 15.0)) * mix(0.6, 1.0, saturate(in.rel_up.w * (1.0 / 0.6)));
    float sky = 1.0 - float((info >> 4u) & 15u) * (1.0 / 15.0);
    sky = open_sky(sky, info >> 10u, rel, f);
    float3 col = tex.rgb * (f.sunlight.xyz * ndl * lit * mix(1.0, ao, 0.45) + in.flat_amb_ndl.xyz * ao * sky * mix(0.7, 1.0, shade));
    if (f.submerged.x > 0.0) return float4(underwater_fog_base(col, rel, f), a);
    return float4(apply_fog(col, rel, in.position.xy, f, cmap, smp, seen), a);
}

// ---- creatures ----------------------------------------------------------------------------

// A box of a creature's body (creatures.odin): its middle from the eye and its three half axes,
// with its colour above and beneath and the depth of water over it in the spare places. The
// fourteen corners of a strip that wraps a cube are read from three words of bits.
struct BoxIn {
    float4 c [[attribute(0)]];   // middle, colour of its top face as 0xRRGGBB
    float4 x [[attribute(1)]];   // half axes; colour of its other faces
    float4 y [[attribute(2)]];   //            water over it, metres
    float4 z [[attribute(3)]];
};

struct BoxV {
    float4 position [[position]];
    float3 rel;
    float3 local;               // -1 to 1 across the box
    float3 upper [[flat]];
    float3 under [[flat]];
    float wet [[flat]];
    float clip [[clip_distance]];
};

struct BoxF {
    float4 position [[position]];
    float3 rel;
    float3 local;
    float3 upper [[flat]];
    float3 under [[flat]];
    float wet [[flat]];
};

static float3 unpack_rgb(float c) {
    uint u = uint(c);
    return pow(float3((u >> 16u) & 255u, (u >> 8u) & 255u, u & 255u) / 255.0, float3(2.2));
}

vertex BoxV vs_box(BoxIn b [[stage_in]], uint vid [[vertex_id]], constant Frame &f [[buffer(0)]]) {
    float3 s = float3((0x287au >> vid) & 1u, (0x02afu >> vid) & 1u, (0x31e3u >> vid) & 1u) * 2.0 - 1.0;
    BoxV o;
    o.rel = b.c.xyz + b.x.xyz * s.x + b.y.xyz * s.y + b.z.xyz * s.z;
    o.position = drawn(o.rel, f);
    o.clip = f.cut.x - o.rel.y;
    o.local = s;
    o.upper = unpack_rgb(b.c.w);
    o.under = unpack_rgb(b.x.w);
    o.wet = b.y.w;
    return o;
}

fragment float4 fs_box(BoxF in [[stage_in]], constant Frame &f [[buffer(0)]],
                       depth2d_array<float> shadow_map [[texture(0)]], sampler shadow_smp [[sampler(0)]],
                       texture2d<float> lifted [[texture(1)]], sampler smp [[sampler(1)]],
                       texture2d<float> seen [[texture(2)]], sampler seen_smp [[sampler(2)]],
                       texture2d<float> water_floor [[texture(3)]], sampler wf_smp [[sampler(3)]],
                       texture2d<float> water_dyn [[texture(4)]], sampler wd_smp [[sampler(4)]],
                       texture2d<uint>  water_flags [[texture(5)]], sampler wfl_smp [[sampler(5)]],
                       texture2d<float> caustics [[texture(6)]], sampler caust_smp [[sampler(6)]],
                       texture2d<float> cmap [[texture(7)]]) {
    float3 N = normalize(cross(dfdx(in.rel), dfdy(in.rel)));
    if (dot(N, in.rel) > 0.0) N = -N;
    float3 albedo = in.local.y >= max(abs(in.local.x), abs(in.local.z)) ? in.upper : in.under;
    float3 sun = f.sun.xyz;
    float ndl = saturate(dot(N, sun));
    float shade = cloud_shade(in.rel, f, cmap, smp);
    float lit = ndl > 0.0 ? shadow_at(in.rel, N, f, shadow_map, shadow_smp, false, false) * shade : 0.0;
    float3 world = in.rel + f.cam.xyz;
    float dist = length(in.rel);
    float3 rd = in.rel / max(dist, 1e-4);

    float sub_d = in.wet;
    uint wtype = 1u;
    float2 wflow = float2(0.0);
    float wturb = 0.0;
    float2 rf = abs(in.rel.xz - f.focus.xz);
    if (f.cam_world.z > 1.0 && rf.x < 284.0 && rf.y < 284.0) {
        uint2 tc = uint2(int2(floor(in.rel.xz + f.cam_world.xy)) & 1023);
        float fl = water_floor.read(tc).r;
        float4 dyn = water_dyn.read(tc);
        uint flg = water_flags.read(tc).r;
        if (fl < 5e5 && dyn.x > 0.015 && world.y >= fl - 0.5 && world.y < fl + dyn.x) {
            sub_d = max(sub_d, fl + dyn.x - world.y);
            wtype = (flg >> 4u) & 7u;
            wflow = dyn.yz;
            wturb = unpack_foam_turb(dyn.w).y;
        }
    }
    float3 direct = f.sunlight.xyz * ndl * lit;
    if (sub_d > 0.015 && lit > 0.01) {
        WaterOptics opt = f.optics[min(wtype, 5u)];
        direct += f.sunlight.xyz * sample_caustics(world.xz, sub_d, wflow, dist, sun, opt.sigma_s.w + wturb, f, caustics, caust_smp) * lit;
    }
    float3 col = albedo * (direct + sky_ambient(N, f) * mix(0.7, 1.0, shade));
    if (sub_d > 0.0 && f.submerged.x <= 0.0) {
        WaterOptics opt = f.optics[min(wtype, 5u)];
        float3 sigma_t = opt.sigma_a.xyz + opt.sigma_s.xyz + float3(0.45, 0.38, 0.28) * wturb;
        float cos_s = sqrt(max(1.0 - (1.0 - sun.y * sun.y) / (1.333 * 1.333), 0.18));
        float cos_v = sqrt(max(1.0 - (1.0 - rd.y * rd.y) / (1.333 * 1.333), 0.18));
        col *= exp(-sigma_t * (sub_d / cos_s + sub_d / cos_v));
    }
    if (f.submerged.x > 0.0) {
        col = underwater_fog_base(col, in.rel, f) + underwater_shafts(in.rel, in.position.xy, f, shadow_map, shadow_smp, caustics, caust_smp);
        return float4(col, 1.0);
    }
    return float4(apply_fog(col, in.rel, in.position.xy, f, cmap, smp, seen), 1.0);
}

// ---- sky, clouds, present -----------------------------------------------------------------

struct ScreenV {
    float4 position [[position]];
    float2 uv;
};

vertex ScreenV vs_screen(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1u) & 2u, vid & 2u);
    ScreenV o;
    o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

fragment float4 fs_sky(ScreenV in [[stage_in]], constant Frame &f [[buffer(0)]],
                       texture2d<float> seen [[texture(0)]], sampler smp [[sampler(0)]]) {
    float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    float3 d = normalize(f.cam_f.xyz + f.cam_r.xyz * ndc.x + f.cam_u.xyz * ndc.y);
    float3 col = sky_color(d, f);
    col += f.sunlight.xyz * 6.0 * smoothstep(0.99955, 0.9998, dot(d, f.sun.xyz)) * step(0.0, d.y);
    if (f.submerged.x > 0.0) {
        // Underwater far background: deep water scatter (water surface above renders Snell's window).
        return float4(underwater_fog_base(col * 0.2, d * 80.0, f), 1.0);
    }
    if (f.focus.w > 0.5) {
        // In overhead view, rays pointing below the horizon only hit sky through sub-pixel terrain T-junctions;
        // darken nadir sky smoothly so bright horizon sky never pokes as pale specks through submerged beds!
        col = mix(col, f.bounce.xyz * 0.35, (1.0 - smoothstep(-0.18, -0.02, d.y)));
        return float4(col, 1.0);
    }
    if (f.sky_misc.w < 0.5) return float4(col, 1.0);
    float4 c = clouds_seen(in.position.xy, f, seen, smp);
    return float4(col * c.w + c.rgb, 1.0);
}

// Pre-bake 2D cloud_top(fine=0) into a 512x512 R16F map around the camera for O(1) cloud_shade
// and water reflection lookups across all terrain/leaf/plant/water pixels.
fragment float4 fs_cloud_map(ScreenV in [[stage_in]], constant Frame &f [[buffer(0)]],
                             texture2d<float> lifted [[texture(0)]], sampler smp [[sampler(0)]]) {
    float2 p = (in.uv - 0.5) / f.cloud_map.z;
    return float4(cloud_top(p, f, lifted, smp, 0.0, 0.0), 0.0, 0.0, 1.0);
}

// The clouds along each line of sight through the whole layer, drawn once a frame at half size
// for the sky and for everything seen through the layer.
fragment float4 fs_clouds(ScreenV in [[stage_in]], constant Frame &f [[buffer(0)]],
                          texture2d<float> lifted [[texture(0)]], sampler smp [[sampler(0)]]) {
    float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    uint2 p = uint2(in.position.xy) & 1u;
    float3 rd = normalize(f.cam_f.xyz + f.cam_r.xyz * ndc.x + f.cam_u.xyz * ndc.y);
    return clouds_span(rd, 1e6, 24, (float(p.x ^ p.y) * 2.0 + float(p.y) + hash21(in.position.xy + 17.0)) * 0.25, cloud_span(rd, f), f, lifted, smp);
}

// Final single-pass linear HDR -> ACES filmic tone map -> gamma 1/2.2 -> dither -> SDR output.
fragment float4 fs_present(ScreenV in [[stage_in]], constant Frame &f [[buffer(0)]],
                           texture2d<float> scene [[texture(0)]], sampler smp [[sampler(0)]]) {
    float3 c = max(scene.sample(smp, in.uv).rgb, float3(0.0));
    c = saturate((c * (2.51 * c + 0.03)) / (c * (2.43 * c + 0.59) + 0.14));
    c = pow(c, float3(1.0 / 2.2));
    c += (hash21(in.position.xy) - 0.5) / 255.0;
    c = saturate(c);
    float2 p = abs(in.position.xy - f.screen.xy * 0.5);
    float arm = f.screen.y / 90.0, thick = max(1.0, f.screen.y / 720.0);
    if (f.screen.z > 0.5 && ((p.x < arm && p.y < thick) || (p.y < arm && p.x < thick))) c = 1.0 - c;
    return float4(c, 1.0);
}

// ---- shared water surface shading helpers (half math + exact #14 optics) ------------------

// Sample 3-cascade Horvath TMA FFT displacement scaled by coastal exposure & shallow depth.
// Smoothly fades vertex displacement to 0 before the 256 m simulated-ring border (160..230 m from focus)
// so far sea has zero vertex popping and meets g.pool watertightly while keeping 100% FFT normal detail!
static float4 sample_fft_disp(float2 w_xz, float3 rel, float exposure, float depth,
                              constant Frame &f, texture2d_array<float> fft_disp, sampler smp) {
    float shoal = smoothstep(0.35, 4.5, depth);
    float r_focus = max(abs(rel.x - f.focus.x), abs(rel.z - f.focus.z));
    float near_fade = f.cam_world.z > 1.0 ? (1.0 - smoothstep(155.0, 225.0, r_focus)) : 0.0;
    float amp = (0.12 + 0.88 * exposure) * shoal * near_fade;
    if (amp <= 0.005) return float4(0.0);
    float dist = length(rel);
    float w0 = 1.0 - smoothstep(1400.0, 5000.0, dist);
    float w1 = 1.0 - smoothstep(260.0, 950.0, dist);
    float w2 = 1.0 - smoothstep(55.0, 220.0, dist);
    float4 d0 = w0 > 0.001 ? fft_disp.sample(smp, w_xz * FFT_INV_L[0], 0u, level(0.0)) * w0 : float4(0.0);
    float4 d1 = w1 > 0.001 ? fft_disp.sample(smp, w_xz * FFT_INV_L[1], 1u, level(0.0)) * w1 : float4(0.0);
    float4 d2 = w2 > 0.001 ? fft_disp.sample(smp, w_xz * FFT_INV_L[2], 2u, level(0.0)) * w2 : float4(0.0);
    float4 sum = d0 + d1 + d2;
    // Clamp vertical displacement cleanly to never expose dry sea bed or pop harshly.
    float max_y = min(depth * 0.35, 1.4);
    return float4(sum.x * amp * 0.65, clamp(sum.y * amp, -max_y, max_y), sum.z * amp * 0.65, saturate(sum.w * amp));
}

// Sample 3-cascade FFT analytical slopes with pixel-footprint anti-aliasing & Bruneton variance transfer.
static half3 sample_fft_slope_var(float2 w_xz, float px, float exposure, float depth,
                                  texture2d_array<float> fft_grad, sampler smp) {
    float shoal = smoothstep(0.15, 3.0, depth);
    float amp = (0.15 + 0.85 * exposure) * shoal;
    if (amp <= 0.005) return half3(0.0h);
    float2 slope = float2(0.0);
    float var_lost = 0.0;
    // Per-cascade wavelength attenuation based on pixel footprint px (m/pixel) -> zero shimmer!
    float k_cell[3] = { FFT_PATCH_L[0] / 256.0, FFT_PATCH_L[1] / 256.0, FFT_PATCH_L[2] / 256.0 };
    float k_var[3]  = { 0.0045, 0.0085, 0.0110 };
    for (uint i = 0u; i < 3u; i++) {
        float keep = 1.0 - smoothstep(0.55 * k_cell[i], 2.6 * k_cell[i], px);
        if (keep > 0.005) {
            float2 s = fft_grad.sample(smp, w_xz * FFT_INV_L[i], i, level(0.0)).xy;
            slope += s * (keep * amp);
        }
        var_lost += (1.0 - keep * keep) * k_var[i] * amp * amp;
    }
    return half3(half(slope.x), half(slope.y), half(var_lost));
}

// Jittered dual-phase Valve flow-advected sampling of wt.waves (256^2 9-mip Toksvig/Bruneton atlas).
// Returns (slope.x, slope.z, accumulated_slope_variance, crest_height).
static half4 sample_wave_atlas_flow(float2 w_xz, float2 flow, float px, float scale_m,
                                    constant Frame &f, texture2d<float> wave_atlas, sampler smp) {
    // A velocity changes only the short displacement of a parcel. Rotating
    // or scaling the whole world by local velocity made small eddies flicker
    // wildly kilometres from the origin. Wind supplies the drift in still water.
    float3 ph = flow_phases(w_xz, f);
    float2 drift = f.water_win.zw * 0.26 + flow * 0.80;
    float2 uv0 = (w_xz - drift * ph.x) / scale_m;
    float2 uv1 = (w_xz - drift * ph.y) / scale_m + float2(0.37, 0.61);
    float lod = clamp(log2(max(px * (256.0 / scale_m), 1.0)), 0.0, 8.0);
    float4 s0 = wave_atlas.sample(smp, uv0, level(lod));
    float4 s1 = wave_atlas.sample(smp, uv1, level(lod));

    float4 wave = mix(s1, s0, ph.z);
    float2 slope = (wave.xy * 2.0 - 1.0) * rsqrt(1.0 - 2.0 * ph.z * (1.0 - ph.z));
    return half4(half2(slope), half(wave.a), half(wave.b));
}

// A pixel seen along the surface can be metres long but only centimetres
// wide. Keep some cross-wave detail and limit the anisotropy to four.
static float water_footprint(float2 rel) {
    float a = length(dfdx(rel)), b = length(dfdy(rel));
    return max(sqrt(a * b), 0.5 * max(a, b));
}

// 6-8 step heightfield gorge/cliff/forest reflection raymarcher using upgraded RGBA16F f.lifted
// (G = terrain+canopy top height, A = linear reflection albedo luminance) + near water_floor gorge taps.
static half3 trace_water_reflection(float3 rel, float3 r, float roof, bool in_sim, float cloud_s,
                                    constant Frame &f, texture2d<float> lifted, sampler smp,
                                    texture2d<float> water_floor, texture2d<float> cmap) {
    float3 sky = sky_color(float3(r.x, max(r.y, 0.0), r.z), f);
    // Cloud reflections (suppressed in top-down view to avoid ghost clouds on overhead water).
    if (f.focus.w < 0.5 && f.sky_misc.w > 0.5 && r.y > 0.02) {
        float above = (f.weather.y - f.cam.y - rel.y) / max(r.y, 0.03);
        if (above > 0.0 && above < 45000.0) {
            float ct = cloud_top_2d(rel.xz + r.xz * above, f, cmap, smp);
            float cw = 0.72 * smoothstep(0.0, 200.0, ct) * (1.0 - haze(r * above, f));
            sky = mix(sky, f.skylight.xyz * 0.9 + f.sunlight.xyz * 0.3, cw);
        }
    }
    if (roof >= 0.95) return half3(f.bounce.xyz * 0.25);

    float3 reflected = sky;
    float world_y0 = rel.y + f.cam.y;
    float coverage = 0.0;
    float hit_t = 0.0;
    float hit_albedo = 0.12;
    float hit_y = world_y0;

    if (r.y < 0.78) {
        // Exact height ceiling: once a rising ray passes min(island_max_h, cut_y), occ is strictly 0.
        float max_h = min(f.cloud_map.w, f.cut.x + f.cam.y);
        // 3 short near taps against exact 1 m toroidal water_floor for narrow gorges & riverbanks.
        if (in_sim && world_y0 + r.y * 2.0 <= max_h + 0.08) {
            float near_ts[3] = { 2.0, 5.0, 10.0 };
            for (int i = 0; i < 3; i++) {
                float t = near_ts[i];
                float ray_y = world_y0 + r.y * t;
                if (ray_y > max_h + 0.08) break;
                float3 p = rel + r * t;
                float2 pf = abs(p.xz - f.focus.xz);
                if (pf.x < 270.0 && pf.y < 270.0) {
                    uint2 tc = uint2(int2(floor(p.xz + f.cam_world.xy)) & 1023);
                    float fl = water_floor.read(tc).r;
                    float height = min(fl, f.cut.x + f.cam.y);
                    float occ = smoothstep(0.08, 0.75 + 0.06 * t, height - ray_y);
                    if (fl < 5e5 && occ > coverage) {
                        coverage = occ;
                        hit_t = t;
                        hit_y = height;
                        float2 uv_l = (p.xz + f.cloud.zw) / f.weather.w;
                        hit_albedo = (uv_l.x > 0.005 && uv_l.x < 0.995 && uv_l.y > 0.005 && uv_l.y < 0.995)
                            ? lifted.sample(smp, uv_l, level(0.0)).a : 0.14;
                        if (coverage >= 0.99) break;
                    }
                }
            }
        }
        // 7 exponentially-spaced heightfield taps against upgraded f.lifted (G = terrain+canopy, A = albedo Y).
        if (coverage < 0.99 && world_y0 + r.y * 16.0 <= max_h + 0.15) {
            float far_ts[7] = { 16.0, 32.0, 56.0, 94.0, 180.0, 430.0, 1050.0 };
            for (int i = 0; i < 7; i++) {
                float t = far_ts[i];
                float ray_y = world_y0 + r.y * t;
                if (ray_y > max_h + 0.15) break;
                float2 p_xz = rel.xz + r.xz * t;
                float2 uv_l = (p_xz + f.cloud.zw) / f.weather.w;
                if (uv_l.x <= 0.005 || uv_l.x >= 0.995 || uv_l.y <= 0.005 || uv_l.y >= 0.995) break;
                float4 lm = lifted.sample(smp, uv_l, level(0.0));
                // Fade grazing hits over the footprint of the reflected sky.
                // A binary intersection draws the height map's contour on the water.
                float height = min(lm.g, f.cut.x + f.cam.y);
                float occ = smoothstep(0.15, 2.5 + t * 0.065, height - ray_y);
                if (occ > coverage) {
                    coverage = occ;
                    hit_t = t;
                    hit_y = height;
                    hit_albedo = lm.a;
                    if (coverage >= 0.99) break;
                }
            }
        }
    }

    if (coverage > 0.0) {
        // Tint dark vegetated hills slightly green-olive and rocky cliffs cool neutral.
        float veg = (1.0 - smoothstep(0.06, 0.22, hit_albedo)) * smoothstep(1.5, 8.0, hit_y);
        float3 tint = mix(float3(0.80, 0.89, 1.0), float3(0.66, 0.94, 0.56), veg);
        float silhouette = saturate((hit_y - world_y0 - hit_t*r.y) / max(hit_y - world_y0, 1.0));
        hit_albedo *= mix(0.86, 0.44, silhouette);
        float3 hit_col = hit_albedo * tint * (f.skylight.xyz * 0.72 + f.sunlight.xyz * 0.32 * cloud_s + f.bounce.xyz * 0.45);
        float h_ref = haze(r * hit_t, f);
        reflected = mix(sky, hit_col, coverage * (1.0 - h_ref) * (1.0 - smoothstep(0.55, 0.78, r.y)));
    }

    // Darken smoothly under cave roofs / bridges.
    reflected = mix(reflected, f.bounce.xyz * 0.25, 0.92 * roof);
    return half3(reflected);
}

// GGX + Bruneton variance roughness + Kaplanyan/Filament derivative AA + moonlight specular.
static half3 water_specular_ggx(half3 N, half3 V, float3 sun, half alpha2, float shade, half roof, constant Frame &f) {
    half ndv = max(dot(N, V), 0.005h);
    half3 total = half3(0.0h);

    // Sun GGX specular
    if (sun.y > -0.04 && shade > 0.001) {
        half3 L = half3(sun);
        half ndl = saturate(dot(N, L));
        if (ndl > 0.001h) {
            half3 H = normalize(V + L);
            half ndh = saturate(dot(N, H));
            half vdh = saturate(dot(V, H));
            half d_den = ndh * ndh * (alpha2 - 1.0h) + 1.0h;
            float D = float(alpha2) / max(M_PI_F * float(d_den) * float(d_den), 1e-5);
            float k = sqrt(float(alpha2));
            float Gv = float(ndv) / (float(ndv) * (1.0 - 0.5 * k) + 0.5 * k);
            float Gl = float(ndl) / (float(ndl) * (1.0 - 0.5 * k) + 0.5 * k);
            float F = 0.02 + 0.98 * pow(1.0 - float(vdh), 5.0);
            float spec = min(D * Gv * Gl * F / max(4.0 * float(ndv) * float(ndl), 0.02), 18.0);
            total += half3(f.sunlight.xyz * (spec * float(ndl) * shade));
        }
    }

    // Silver moonlight specular at night
    float night = 1.0 - f.sky_zenith.w;
    if (night > 0.02) {
        float3 moon_dir = normalize(float3(-sun.x, max(-sun.y, 0.28), -sun.z));
        half3 Lm = half3(moon_dir);
        half ndlm = saturate(dot(N, Lm));
        if (ndlm > 0.001h) {
            half3 Hm = normalize(V + Lm);
            half ndhm = saturate(dot(N, Hm));
            half a2m = max(alpha2, 0.006h);
            half d_den = ndhm * ndhm * (a2m - 1.0h) + 1.0h;
            float Dm = float(a2m) / max(M_PI_F * float(d_den * d_den), 1e-5);
            float moon_rad = night * (1.0 - 0.72 * f.weather.x);
            total += half3(float3(0.14, 0.18, 0.28) * min(Dm * 0.06, 2.5) * moon_rad * float(ndlm));
        }
    }

    return total * (1.0h - roof);
}

// Evaluate complete single-pass premultiplied-alpha surface water radiance (exact #14 equations).
static float4 shade_water_surface(
    float3 rel, float3 rd, float dist, float2 pixel, float2 w_xz,
    float depth, uint water_type, float2 flow, float churn, float turb, float roof,
    bool is_sea, float exposure, float3 N_in, float var_slope, float foam_cov,
    float cloud_s, float direct_s, bool in_sim,
    constant Frame &f, texture2d<float> lifted, sampler smp, texture2d<float> seen,
    texture2d<float> water_floor, texture2d<float> foam_atlas, sampler foam_smp, texture2d<float> cmap
) {
    // ---- Underwater camera looking UP at water surface: Snell's Window & TIR ----
    if (f.submerged.x > 0.0 && rd.y > 0.0) {
        float3 N_up = N_in.y < 0.0 ? -N_in : N_in;
        float cos_w = saturate(dot(rd, N_up));
        float sin2_w = max(1.0 - cos_w * cos_w, 0.0);
        float eta = 1.3333;
        float sin2_a = eta * eta * sin2_w;
        uint wt = min(water_type, 5u);
        WaterOptics opt = f.optics[wt];
        float3 sigma_t = opt.sigma_a.xyz + opt.sigma_s.xyz;

        float3 L_surf;
        if (sin2_a < 0.999) {
            // Inside Snell's window (cos_w > 0.6614): refracted sky + bright sun disc!
            float cos_a = sqrt(max(1.0 - sin2_a, 0.001));
            float3 r_air = normalize(eta * rd + (cos_a - eta * cos_w) * N_up);
            float F_int = 0.02 + 0.98 * pow(1.0 - cos_a, 5.0);
            float3 sky_above = sky_color(r_air, f);
            sky_above += f.sunlight.xyz * 8.0 * smoothstep(0.9985, 0.9997, dot(r_air, f.sun.xyz));
            float3 tir_col = ((opt.sigma_s.xyz * 0.55) / max(sigma_t, float3(1e-4))) * (f.skylight.xyz * 0.55 + f.sunlight.xyz * 0.22) * (0.15 + 0.85 * f.sky_zenith.w);
            L_surf = mix(sky_above, tir_col, F_int);
        } else {
            // Total Internal Reflection outside critical cone: deep rich underwater mirror, NO milky white wall!
            float3 r_dn = reflect(rd, -N_up);
            float3 albedo_s = (opt.sigma_s.xyz * 0.55) / max(sigma_t, float3(1e-4));
            float shimmer = 0.75 + 0.25 * saturate(N_up.x * 3.0 + N_up.z * 3.0 + 0.5);
            L_surf = albedo_s * (f.skylight.xyz * 0.52 + f.sunlight.xyz * 0.22 * saturate(-r_dn.y + 0.3)) * (0.15 + 0.85 * f.sky_zenith.w) * shimmer;
        }
        float3 uw = underwater_fog_base(L_surf, rel, f);
        return float4(uw, 1.0);
    }

    // ---- Above-water view ----
    float3 N = N_in;
    // Kaplanyan / Filament screen-space normal derivative AA -> zero subpixel sparkle!
    float3 dndx = dfdx(N), dndy = dfdy(N);
    float kaplanyan = clamp(0.25 * (dot(dndx, dndx) + dot(dndy, dndy)), 0.0, 0.16);
    float far_rough = is_sea ? 0.06 * smoothstep(1800.0, 8000.0, dist) : 0.0;
    half alpha2 = half(clamp(0.0012 + 2.2 * var_slope + kaplanyan + far_rough * far_rough, 0.0012, 0.65));

    half3 Nh = half3(N);
    half3 Vh = half3(-rd);
    float ndv = clamp(dot(N, -rd), 0.001, 1.0);
    float rough_fres = max(ndv, far_rough);
    float fresnel = 0.02 + 0.98 * pow(1.0 - rough_fres, 5.0);
    // Slightly soften grazing Fresnel on rough distant waves (Bruneton energy conservation).
    fresnel *= 1.0 - 0.32 * float(alpha2) * (1.0 - ndv);

    // Heightfield + sky reflection.
    float3 r = reflect(rd, N);
    r.y = max(r.y, 0.01 + 1.5 * far_rough);
    half3 L_reflect = trace_water_reflection(rel, r, roof, in_sim, cloud_s, f, lifted, smp, water_floor, cmap);

    // GGX specular (sun + moon).
    half3 L_spec = water_specular_ggx(Nh, Vh, f.sun.xyz, alpha2, cloud_s * direct_s, half(roof), f);

    // Volume in-scattering using geological WaterOptics[water_type] + turbidity.
    // Physically calibrated backscattering fraction driven by Henyey-Greenstein anisotropy g:
    // clear forward-peaked water (g=0.75) backscatters ~11% -> rich deep sapphire ocean & emerald rivers;
    // turbid mineral / glacial water (g=0.62..0.65) backscatters ~32-38% -> opaque silt / glacial milk.
    WaterOptics opt = f.optics[min(water_type, 5u)];
    float3 sigma_s = opt.sigma_s.xyz + float3(0.20, 0.16, 0.11) * turb;
    float3 sigma_t = opt.sigma_a.xyz + opt.sigma_s.xyz + float3(0.45, 0.38, 0.28) * turb;
    float cos_v = sqrt(max(1.0 - (1.0 - rd.y * rd.y) / (1.333 * 1.333), 0.18));
    float d_view = max(depth, 0.02) / cos_v;
    float bb_ratio = mix(0.11, 0.40, saturate((0.75 - opt.sigma_a.w) / 0.14));
    bb_ratio = mix(bb_ratio, 0.34, saturate(turb * 0.7));
    float3 scatter_albedo = (sigma_s * bb_ratio) / max(sigma_t, float3(1e-4));
    float3 T_view = exp(-sigma_t * d_view);
    float3 inscatter_frac = 1.0 - T_view;
    float day_f = 0.14 + 0.86 * f.sky_zenith.w;
    float shade_eff = 0.45 + 0.55 * cloud_s * mix(1.0, direct_s, 0.65);
    float3 sun_back = f.sunlight.xyz * (0.28 + 0.28 * hg_phase(dot(rd, f.sun.xyz), opt.sigma_a.w)) * cloud_s * direct_s;
    float3 L_inscatter = scatter_albedo * inscatter_frac * (sun_back + f.skylight.xyz * 0.58 + f.bounce.xyz * 0.16) * day_f * shade_eff * (1.0 - 0.75 * roof);

    // Scattered skylight fills the dark side of shallow stream beds. Let the
    // suspended material set the colour, keeping the pebbles visible beneath it.
    if (!is_sea && water_type == 1u) {
        L_inscatter += scatter_albedo * inscatter_frac * (f.skylight.xyz * 1.9) * day_f * (1.0 - roof);
    }

    // Keep foam in the same moving parcels as the small wave normals.
    float phi = 0.0;
    float web = 0.5;
    if (foam_cov > 0.001) {
        float3 ph = flow_phases(w_xz, f);
        float2 drift = flow * 0.80 + f.water_win.zw * 0.15;
        float lod = clamp(log2(max(dist * 0.055, 1.0)), 0.0, 8.0);
        float2 a = foam_atlas.sample(foam_smp, (w_xz - drift * ph.x) * 0.38, level(lod)).rg;
        float2 b = foam_atlas.sample(foam_smp, (w_xz - drift * ph.y) * 0.38 + 0.37, level(lod)).rg;
        float2 foam = mix(b, a, ph.z);
        web = foam.x;
        float lacy = smoothstep(0.24, 0.76, mix(foam.y, web, 0.74) + (foam_cov - 0.5) * 0.45);
        phi = saturate(foam_cov * (0.30 + 0.92 * lacy));
    }
    float3 sky_n = mix(f.skylight.xyz, float3(dot(f.skylight.xyz, float3(0.333))), 0.62);
    float3 L_foam = float3(0.84, 0.87, 0.90) * (f.sunlight.xyz * 0.34 * cloud_s * direct_s + sky_n * 0.85) * (0.78 + 0.28 * web) * (1.0 - 0.65 * roof);

    // ---- EXACT #14 Premultiplied-Alpha Transmittance (ZERO double-attenuation!) ----
    // Where Beer-Lambert seafloor transmittance max_T drops below 0.4% (optically black deep abyss),
    // smoothly close alpha to 1.0 so 1/4 MSAA HDR sky never leaks through deep seafloor T-junctions!
    float shore_fade = smoothstep(0.0, 0.08, depth);
    float F_eff = fresnel * shore_fade;
    float phi_eff = phi * shore_fade;
    float max_T = max(T_view.r, max(T_view.g, T_view.b));
    float far_opaque = is_sea ? smoothstep(8000.0, 16000.0, dist) : 0.0;
    far_opaque = max(far_opaque, (1.0 - smoothstep(0.004, 0.03, max_T)));
    float k_dst = (1.0 - phi_eff) * (1.0 - F_eff) * (1.0 - far_opaque);
    float alpha = 1.0 - k_dst;

    float3 L_add = (1.0 - phi_eff) * ((1.0 - F_eff) * L_inscatter + F_eff * float3(L_reflect) + float3(L_spec) * shore_fade)
                 + phi_eff * L_foam;

    return apply_fog_premul_d(L_add, alpha, rel, dist, rd, pixel, f, cmap, smp, seen);
}

// ---- 1. g.pool: Batched Zero-VB GPU-Instanced Simulated Water Quads (depth_write = true, 0 discard) ----

struct PoolV {
    float4 position [[position]];
    float3 rel;
    half2  flow;
    half2  bank_exp; // x: bank (0 or 1), y: pre-sampled coastal exposure from lifted.b
    half4  meta;     // x: depth, y: churn/foam, z: turb, w: roof
    uint   flags [[flat]];   // water_flags of the surface cell
    float  clip [[clip_distance]];
};

vertex PoolV vs_pool(uint vid [[vertex_id]], uint iid [[instance_id]],
                     constant Frame &f [[buffer(0)]], constant Draw &d [[buffer(1)]],
                     device const float4 *pool_draws [[buffer(2)]],
                     texture2d<float> water_floor [[texture(0)]], sampler s0 [[sampler(0)]],
                     texture2d<float> water_dyn [[texture(1)]], sampler s1 [[sampler(1)]],
                     texture2d<uint>  water_flags [[texture(2)]], sampler s2 [[sampler(2)]],
                     texture2d_array<float> fft_disp [[texture(3)]], sampler s3 [[sampler(3)]],
                     texture2d<float> lifted [[texture(4)]], sampler s4 [[sampler(4)]]) {
    PoolV o;
    o.flow = half2(0.0h);
    o.bank_exp = half2(0.0h);
    o.meta = half4(0.0h);
    o.flags = 0u;
    o.clip = 1.0;

    // d.origin.x = base entry index in pool_draws[], d.origin.y = mode (0: wet 8x8 blocks, 1: calm 32x32 chunks).
    // Calm chunks have a 6x6 interior of four-metre quads + 4x32 border fans (164 quads total).
    uint2 corner = uint2(vid & 1u, vid >> 1u);
    uint2 local_cell;
    float4 org;
    bool calm_interior = false;
    if (d.origin.y > 0.5) {
        uint chunk_i = iid / 164u;
        uint local_i = iid - chunk_i * 164u;
        org = pool_draws[uint(d.origin.x) + chunk_i];
        uint2 point;
        if (local_i < 36u) {
            point = (uint2(local_i % 6u, local_i / 6u) + 1u + corner) * 4u;
        } else {
            uint edge = (local_i - 36u) >> 5u;
            uint along = ((local_i - 36u) & 31u) + corner.x;
            uint inner = clamp((along + 2u) & 60u, 4u, 28u);
            uint a = corner.y == 0u ? along : inner;
            uint b = corner.y * 4u;
            point = edge == 0u ? uint2(a, b) : edge == 1u ? uint2(32u-b, a)
                  : edge == 2u ? uint2(32u-a, 32u-b) : uint2(b, 32u-a);
        }
        calm_interior = point.x > 0u && point.x < 32u && point.y > 0u && point.y < 32u;
        local_cell = min(point, uint2(31u));
        corner = point - local_cell;
    } else {
        uint blk = uint(d.origin.x) + (iid >> 6u);
        uint sub = iid & 63u;
        org = pool_draws[blk];
        local_cell = uint2(sub & 7u, sub >> 3u);
    }

    // The two fractional camera offsets cancel to an integer, up to
    // float roundoff. Flooring that sum can shift an entire tile by 1 m.
    int2 base_cell = int2(round(org.xz + f.cam_world.xy)) + int2(local_cell);
    uint2 tc0 = uint2(base_cell & 1023);
    float fl0 = water_floor.read(tc0).r;
    float4 dyn0 = water_dyn.read(tc0);
    uint flg0 = water_flags.read(tc0).r;

    if (fl0 > 5e5 || dyn0.x <= 0.015) {
        o.rel = float3(0.0);
        o.position = float4(0.0, 0.0, -1.0, 1.0);
        o.clip = -1.0;
        return o;
    }

    float y, depth, foam, turb, roof, cnt;
    float2 vel;
    bool is_sea;
    // Deep open-sea calm interior vertices are surrounded by 4 deep calm sea cells: skip 12 neighbor reads!
    if (calm_interior && dyn0.x > 10.0) {
        y = f.cam.w;
        depth = dyn0.x;
        vel = float2(0.0);
        foam = 0.0;
        turb = 0.0;
        roof = 0.0;
        cnt = 4.0;
        is_sea = true;
    } else {
        int u = int(corner.x);
        int v = int(corner.y);
        // Use the same four columns in the same order on both sides of a tile edge.
        float sum_y = 0.0, sum_d = 0.0, sum_roof = 0.0, sum_foam = 0.0, sum_turb = 0.0;
        cnt = 0.0;
        float lo_y = 1e6, hi_y = -1e6;
        bool open_sea = true;
        float2 sum_vel = float2(0.0);
        for (int dz = v - 1; dz <= v; dz++) {
            for (int dx = u - 1; dx <= u; dx++) {
                uint2 tc = uint2((base_cell + int2(dx, dz)) & 1023);
                float fl = water_floor.read(tc).r;
                float4 dn = water_dyn.read(tc);
                if (fl < 5e5 && dn.x > 0.015) {
                    uint fg = water_flags.read(tc).r;
                    open_sea = open_sea && (fg & 10u) == 2u;
                    float top = fl + dn.x;
                    sum_y += top;
                    cnt += 1.0;
                    lo_y = min(lo_y, top);
                    hi_y = max(hi_y, top);
                    sum_d += dn.x;
                    sum_roof += (fg & 8u) != 0u ? 1.0 : 0.0;
                    sum_vel += dn.yz;
                    float2 ft = unpack_foam_turb(dn.w);
                    sum_foam += ft.x;
                    sum_turb += ft.y;
                }
            }
        }

        y = cnt > 0.0 ? clamp(sum_y / cnt, fl0 + 0.01, fl0 + dyn0.x + 0.25) : (fl0 + dyn0.x);
        depth = cnt > 0.0 ? sum_d / cnt : dyn0.x;
        vel = cnt > 0.0 ? sum_vel / cnt : dyn0.yz;
        // Scale slope-foam threshold above IEEE-754 f16 ULP (~depth/1024) so deep sea never draws quantization contours!
        float q_tol = max(0.05, depth * 0.0025);
        foam = cnt > 0.0 ? max(clamp((hi_y - lo_y - q_tol) / 0.6, 0.0, 1.0), sum_foam / cnt) : 0.0;
        turb = cnt > 0.0 ? sum_turb / cnt : 0.0;
        roof = cnt > 0.0 ? sum_roof / cnt : ((flg0 & 8u) != 0u ? 1.0 : 0.0);
        if (fl0 + dyn0.x > y + 0.12) foam = 0.0;

        is_sea = open_sea && cnt == 4.0;
        // Deep open sea (> 8 m) uses exact sea surface height before FFT displacement (avoiding f16 depth stair-steps).
        if (is_sea && depth > 8.0) {
            y = f.cam.w;
            foam = 0.0;
        }
    }

    float2 xz = org.xz + float2(local_cell + corner);
    float3 rel = float3(xz.x, y - f.cam.y, xz.y);

    // At a bank or a cave mouth the rim must stay against the block.
    // All cells meeting at one corner must agree on its displacement.
    float exp_v = 0.0;
    if ((flg0 & 2u) != 0u) {
        float2 uv_l = (rel.xz + f.cloud.zw) / f.weather.w;
        exp_v = (uv_l.x > 0.002 && uv_l.x < 0.998 && uv_l.y > 0.002 && uv_l.y < 0.998)
            ? lifted.sample(s4, uv_l, level(0.0)).b : 0.85;
        if (is_sea) {
            float2 w_xz = rel.xz + f.cam.xz;
            float4 disp = sample_fft_disp(w_xz, rel, exp_v, depth, f, fft_disp, s3);
            rel.xyz += disp.xyz;
        }
    }

    o.rel = rel;
    o.bank_exp = half2(cnt < 4.0 ? 1.0h : 0.0h, half(exp_v));
    o.flow = half2(vel);
    o.meta = half4(half(depth), half(foam), half(turb), half(roof));
    o.flags = flg0;
    o.position = drawn(o.rel, f);
    o.clip = f.cut.x - o.rel.y + 0.002;
    return o;
}

fragment float4 fs_pool(PoolV in [[stage_in]], constant Frame &f [[buffer(0)]],
                        texture2d<float> lifted [[texture(0)]], sampler smp [[sampler(0)]],
                        texture2d<float> seen [[texture(1)]], sampler seen_smp [[sampler(1)]],
                        depth2d_array<float> shadow_map [[texture(2)]], sampler shadow_smp [[sampler(2)]],
                        texture2d<float> wave_atlas [[texture(3)]], sampler wave_smp [[sampler(3)]],
                        texture2d<float> foam_atlas [[texture(4)]], sampler foam_smp [[sampler(4)]],
                        texture2d<float> water_floor [[texture(5)]], sampler wf_smp [[sampler(5)]],
                        texture2d_array<float> fft_disp [[texture(6)]], sampler fft_d_smp [[sampler(6)]],
                        texture2d_array<float> fft_grad [[texture(7)]], sampler fft_g_smp [[sampler(7)]],
                        texture2d<float> ripple_cur [[texture(8)]], sampler rip_smp [[sampler(8)]],
                        texture2d<float> secondary [[texture(9)]], sampler sec_smp [[sampler(9)]],
                         texture2d<float> cmap [[texture(10)]]) {
    float dist = length(in.rel);
    float3 rd = in.rel / max(dist, 1e-4);
    float2 w_xz = in.rel.xz + f.cam.xz;
    float px = water_footprint(in.rel.xz);

    bool is_sea = (in.flags & 2u) != 0u;
    uint water_type = (in.flags >> 4u) & 7u;
    float depth = float(in.meta.x);
    float2 flow = float2(in.flow);
    float foam_in = float(in.meta.y);
    float turb = float(in.meta.z);
    float roof = float(in.meta.w);

    float exposure = float(in.bank_exp.y);

    // Combine multi-scale wave normals: FFT (sea) + wt.waves Toksvig atlas + 0.25 m GPU ripple PDE!
    half2 slope = half2(0.0h);
    half var_slope = 0.0h;

    if (is_sea && roof < 0.3) {
        half3 fft_sv = sample_fft_slope_var(w_xz, px, exposure, depth, fft_grad, fft_g_smp);
        slope += fft_sv.xy;
        var_slope += fft_sv.z;
    }

    // Jittered dual-phase wt.waves atlas (micro ripples on sea, flow-stretched waves on rivers).
    float speed = length(flow);
    float wave_scale = is_sea ? 11.0 : 6.5;
    half4 wa = sample_wave_atlas_flow(w_xz, flow, px, wave_scale, f, wave_atlas, wave_smp);
    float wa_amp = is_sea ? (0.14 + 0.16 * exposure) : (0.13 + 0.33 * saturate(speed * 0.65) + 0.15 * foam_in);
    float px_fade = (1.0 - smoothstep(0.06, 1.2, px));
    slope += wa.xy * half(wa_amp * px_fade);
    var_slope += wa.z * half(wa_amp * wa_amp);

    // Sample 512^2 (0.25 m/cell) interactive local ripple PDE & secondary advected fields!
    float2 ruv = (in.rel.xz + f.water_win.xy) / 128.0;
    float adv_foam = 0.0;
    if (ruv.x > 0.015 && ruv.x < 0.985 && ruv.y > 0.015 && ruv.y < 0.985) {
        float window_fade = smoothstep(0.015, 0.10, min(min(ruv.x, ruv.y), min(1.0-ruv.x, 1.0-ruv.y)));
        if (f.cam_world.w > 0.5) {
            float inv512 = 1.0 / 512.0;
            float hL = ripple_cur.sample(rip_smp, ruv - float2(inv512, 0.0), level(0.0)).x;
            float hR = ripple_cur.sample(rip_smp, ruv + float2(inv512, 0.0), level(0.0)).x;
            float hD = ripple_cur.sample(rip_smp, ruv - float2(0.0, inv512), level(0.0)).x;
            float hU = ripple_cur.sample(rip_smp, ruv + float2(0.0, inv512), level(0.0)).x;
            float rip_fade = (1.0 - smoothstep(0.12, 0.65, px)) * window_fade;
            slope += half2(float2(hR - hL, hU - hD) * (2.6 * rip_fade));
        }

        float4 sec = secondary.sample(sec_smp, ruv, level(0.0));
        adv_foam = sec.r * window_fade;
        turb = max(turb, sec.g * 0.75 * window_fade);
    }

    float3 N = normalize(float3(-float(slope.x), 1.0, -float(slope.y)));

    // Foam sources: SWE hydraulic jump/churn + GPU advected bubbles + optional coastal surf/swash.
    float foam_cov = max(foam_in * 0.85, adv_foam * 0.75);
    foam_cov = max(foam_cov, smoothstep(1.5, 3.6, speed) * 0.65);

    if (is_sea && f.water_phase.w > 0.5 && roof < 0.25) {
        // Owner-gated coastal swash & breaking surf foam (only on exposed shores, calm in sheltered coves!).
        float swash_zone = (1.0 - smoothstep(0.12, 2.6, depth)) * smoothstep(0.02, 0.12, depth) * smoothstep(0.10, 0.42, exposure);
        float phase_s = dot(w_xz, f.water_win.zw) * (TAU_F / 24.0) - f.water_phase.x * (TAU_F * 61.0 / 256.0);
        float wave_band = pow(0.5 + 0.5 * sin(phase_s + float(wa.w) * 2.2), 3.0);
        float shore_line = float(in.bank_exp.x) * smoothstep(0.06, 0.30, exposure)
                         * (0.45 + 0.55 * wave_band) * (0.55 + 0.85 * float(wa.w));
        foam_cov = max(foam_cov, saturate(swash_zone * wave_band * 0.85 + shore_line * 0.95));
        // Open-ocean whitecap folding foam
        float4 fd0 = fft_disp.sample(fft_d_smp, w_xz * FFT_INV_L[0], 0u, level(0.0));
        float4 fd1 = fft_disp.sample(fft_d_smp, w_xz * FFT_INV_L[1], 1u, level(0.0));
        float fold = saturate((fd0.w + fd1.w) * exposure - 0.18);
        foam_cov = max(foam_cov, fold * 0.75);
    }

    float cloud_s = cloud_shade(in.rel, f, cmap, smp);
    float direct_s = f.gerstner0.x > 0.5 ? shadow_at(in.rel, float3(0, 1, 0), f, shadow_map, shadow_smp, true, true) : (f.sun.y <= -0.04 ? 0.0 : 1.0);

    return shade_water_surface(
        in.rel, rd, dist, in.position.xy, w_xz,
        depth, water_type, flow, foam_in, turb, roof,
        is_sea, exposure, N, float(var_slope), foam_cov,
        cloud_s, direct_s, true,
        f, lifted, smp, seen, water_floor, foam_atlas, foam_smp, cmap
    );
}

// ---- 2. g.river: Far island rivers and lakes ----

struct RiverIn {
    float4 p  [[attribute(0)]];   // xyz rel region origin, w: -1..1 across river or 2+depth for lake
    float4 fl [[attribute(1)]];   // xy: flow m/s, z: depth m, w: slope churn 0..1
};

struct RiverV {
    float survey [[flat]];
    float4 position [[position]];
    float3 rel;
    half2  flow;
    half4  meta;     // x: depth, y: churn, z: across (-1..1), w: is_lake (1 or 0)
    float  clip [[clip_distance]];
};

vertex RiverV vs_river(RiverIn in [[stage_in]], constant Frame &f [[buffer(0)]], constant Draw &d [[buffer(1)]]) {
    RiverV o;
    o.survey = d.origin.w;
    o.rel = in.p.xyz + d.origin.xyz;
    bool lake = in.p.w >= 2.0;
    o.flow = half2(in.fl.xy);
    float depth = lake ? max(in.p.w - 2.0, 0.25) : max(in.fl.z, 0.45);
    o.meta = half4(half(depth), half(in.fl.w), half(lake ? 0.0 : in.p.w), half(lake ? 1.0 : 0.0));
    o.position = drawn(o.rel, f);

    o.clip = f.cut.x - o.rel.y + 0.002;
    return o;
}

fragment float4 fs_river(RiverV in [[stage_in]], constant Frame &f [[buffer(0)]],
                         texture2d<float> lifted [[texture(0)]], sampler smp [[sampler(0)]],
                         texture2d<float> seen [[texture(1)]], sampler seen_smp [[sampler(1)]],
                         depth2d_array<float> shadow_map [[texture(2)]], sampler shadow_smp [[sampler(2)]],
                         texture2d<float> wave_atlas [[texture(3)]], sampler wave_smp [[sampler(3)]],
                         texture2d<float> foam_atlas [[texture(4)]], sampler foam_smp [[sampler(4)]],
                         texture2d<float> water_floor [[texture(5)]], sampler wf_smp [[sampler(5)]],
                         texture2d<float> simulated [[texture(6)]], sampler sim_smp [[sampler(6)]],
                         texture2d<float> cmap [[texture(7)]]) {
    // An arriving mesh, not just a resident simulation tile, takes over the river.
    if (in.survey != 0.0) {
        int2 detail = int2(floor((in.rel.xz + f.cam.xz) / 128.0));
        int2 delta_tile = detail - int2(floor((f.cam.xz + f.focus.xz) / 128.0));
        bool local = max(abs(delta_tile.x), abs(delta_tile.y)) < 16 && (uint(simulated.read(uint2(detail & 31)).r * 255.0 + 0.5) & 1u) != 0u;
        if (local != (in.survey < 0.0)) discard_fragment();
    }
    // A triangle can straddle loaded and unloaded chunks. Test ownership
    // per pixel. A transparent return would still write depth over the sea.
    float2 delta = abs(in.rel.xz - f.focus.xz);
    if (f.cam_world.z > 1.0 && max(delta.x, delta.y) < 320.0) {
        int2 ch = int2(floor((in.rel.xz + f.cam_world.xy) / 32.0));
        if (simulated.read(uint2(ch & 31)).r > 0.5) discard_fragment();
    }
    float dist = length(in.rel);
    float3 rd = in.rel / max(dist, 1e-4);
    float2 w_xz = in.rel.xz + f.cam.xz;
    float px = water_footprint(in.rel.xz);

    float depth = float(in.meta.x);
    float churn = float(in.meta.y);
    float across = float(in.meta.z);
    bool is_lake = float(in.meta.w) > 0.5;
    float2 flow = float2(in.flow);
    float speed = length(flow);

    // Smooth bank taper on far rivers (matches simulated shallow shore).
    if (!is_lake) depth *= 1.0 - 0.72 * smoothstep(0.45, 0.96, abs(across));

    float scale_m = 6.5;
    half4 wa = sample_wave_atlas_flow(w_xz, flow, px, scale_m, f, wave_atlas, wave_smp);
    float amp = is_lake ? 0.14 : (0.12 + 0.28 * saturate(speed * 0.65) + 0.18 * churn);
    float px_fade = (1.0 - smoothstep(0.08, 2.0, px));
    half2 slope = wa.xy * half(amp * px_fade);
    float3 N = normalize(float3(-float(slope.x), 1.0, -float(slope.y)));

    float foam_cov = max(churn * 0.75, smoothstep(1.5, 3.6, speed) * 0.62);
    float cloud_s = cloud_shade(in.rel, f, cmap, smp);
    float direct_s = shadow_at(in.rel, float3(0, 1, 0), f, shadow_map, shadow_smp, true, true);
    uint wtype = (in.rel.y + f.cam.y - f.cam.w) < 0.5 ? 0u : 1u;

    return shade_water_surface(
        in.rel, rd, dist, in.position.xy, w_xz,
        depth, wtype, flow, churn, 0.0, 0.0,
        false, 0.15, N, float(wa.z) * amp * amp, foam_cov,
        cloud_s, direct_s, false,
        f, lifted, smp, seen, water_floor, foam_atlas, foam_smp, cmap
    );
}

// ---- 3. g.water: Far Ocean (depth_write = false, high nearshore ring density, 0 discard) ----

struct SeaV {
    float4 position [[position]];
    float3 rel;
    float2 base_xz;  // undisplaced rel.xz for exact simulated-chunk mask test (zero crack with displaced g.pool!)
    uint   slice [[flat]];
    float  clip [[clip_distance]];
};

// High nearshore density mapping: dense 4-12 m cells near 0..400 m, expanding smoothly to reach.
static float sea_grid_coord(float u, float reach) {
    float a = abs(u);
    float d = 420.0 * a * a + (reach - 420.0) * a * a * a * a;
    return (u < 0.0 ? -d : d);
}

// Shared translucent Beer-Lambert water cut-plane cross-section shading (identical inside & outside Level-0).
static float4 water_cut_slice_rgba(float sub_depth, uint wtype, float roof, constant Frame &f) {
    WaterOptics opt = f.optics[min(wtype, 5u)];
    float3 sigma_t = opt.sigma_a.xyz + opt.sigma_s.xyz;
    float3 att = exp(-sigma_t * min(sub_depth, 8.0));
    float bb_ratio = mix(0.24, 0.48, saturate((0.75 - opt.sigma_a.w) / 0.14));
    float3 scatter = (opt.sigma_s.xyz * bb_ratio) / max(sigma_t, float3(1e-4));
    float day_f = 0.20 + 0.80 * f.sky_zenith.w;
    float3 col = mix(scatter * 1.35, float3(0.035, 0.13, 0.22), 0.35) * (f.skylight.xyz * 0.85 + f.sunlight.xyz * 0.22) * (0.45 + 0.55 * att) * day_f * (1.0 - 0.55 * roof);
    float alpha = clamp(0.34 + 0.44 * (1.0 - exp(-0.30 * sub_depth)), 0.34, 0.80);
    return float4(col, alpha);
}

vertex SeaV vs_water(uint vid [[vertex_id]], uint cell [[instance_id]], constant Frame &f [[buffer(0)]],
                     texture2d_array<float> fft_disp [[texture(0)]], sampler s0 [[sampler(0)]],
                     texture2d<float> lifted [[texture(1)]], sampler s1 [[sampler(1)]]) {
    float reach = max(80000.0, 1.3 * sqrt(2.0 * EARTH * max(f.cam.y - f.cam.w, 1.0)));
    float2 u = float2(float(cell % SEA_GRID + (vid & 1u)), float(cell / SEA_GRID + (vid >> 1u))) / float(SEA_GRID) * 2.0 - 1.0;
    float2 c = float2(sea_grid_coord(u.x, reach), sea_grid_coord(u.y, reach));
    float sea_y = f.cam.w - f.cam.y;
    bool cut_below_sea = f.cut.x < sea_y - 0.004;

    float3 rel = float3(c.x, cut_below_sea ? (f.cut.x - 0.002) : sea_y, c.y);
    float2 w_xz = rel.xz + f.cam.xz;
    float2 uv_l = (rel.xz + f.cloud.zw) / f.weather.w;
    float4 lm = (uv_l.x > 0.002 && uv_l.x < 0.998 && uv_l.y > 0.002 && uv_l.y < 0.998)
        ? lifted.sample(s1, uv_l, level(0.0)) : float4(0.0, -50.0, 0.9, 0.03);
    float depth = max((cut_below_sea ? (f.cam.y + f.cut.x) : f.cam.w) - lm.g, 0.0);
    float exposure = lm.b;

    if (!cut_below_sea) {
        // Near-focus vertex displacement fades to 0 before 225 m so far sea meets g.pool flush at sea_y;
        // smooth 2.5 cm depth bias behind g.pool across 0..420 m guarantees ALL straddling far-sea quad
        // vertices stay strictly behind g.pool's exact depth buffer while sealing every outer MSAA sample!
        float4 disp = sample_fft_disp(w_xz, rel, exposure, depth, f, fft_disp, s0);
        rel.xyz += disp.xyz;
        if (f.cam_world.z > 1.0) {
            float r_foc = max(abs(rel.x - f.focus.x), abs(rel.z - f.focus.z));
            float bias = 0.025 * (1.0 - smoothstep(285.0, 420.0, r_foc));
            if (f.gerstner0.y > 0.5) {
                // Deep Early-Z sink strictly inside the fully simulated L0 ring so coarse far-sea
                // chords never poke above displaced g.pool waves and trigger wasted fs_sea overdraw!
                bias += 1.8 * (1.0 - smoothstep(160.0, 200.0, r_foc));
            }
            rel.y += (f.submerged.x > 0.0 ? bias : -bias);
        }
    }

    SeaV o;
    o.rel = rel;
    o.base_xz = c;
    o.slice = cut_below_sea ? 1u : 0u;
    o.position = drawn(o.rel, f);
    o.clip = f.cut.x - o.rel.y + 0.004;
    return o;
}

fragment float4 fs_sea(SeaV in [[stage_in]], constant Frame &f [[buffer(0)]],
                       texture2d<float> lifted [[texture(0)]], sampler smp [[sampler(0)]],
                       texture2d<float> seen [[texture(1)]], sampler seen_smp [[sampler(1)]],
                       depth2d_array<float> shadow_map [[texture(2)]], sampler shadow_smp [[sampler(2)]],
                       texture2d<float> wave_atlas [[texture(3)]], sampler wave_smp [[sampler(3)]],
                       texture2d<float> foam_atlas [[texture(4)]], sampler foam_smp [[sampler(4)]],
                       texture2d<float> water_floor [[texture(5)]], sampler wf_smp [[sampler(5)]],
                       texture2d_array<float> fft_disp [[texture(6)]], sampler fft_d_smp [[sampler(6)]],
                       texture2d_array<float> fft_grad [[texture(7)]], sampler fft_g_smp [[sampler(7)]],
                       texture2d<float> simulated [[texture(8)]], sampler sim_smp [[sampler(8)]],
                         texture2d<float> cmap [[texture(9)]]) {
    bool cut_slice = in.slice != 0u;

    // Suppress the far sea inside the loaded block volume BEFORE sampling lifted.
    if (f.cam_world.z > 1.0) {
        int2 ch = int2(floor((in.base_xz + f.cam_world.xy) / 32.0));
        int2 fch = int2(floor((f.focus.xz + f.cam_world.xy) / 32.0));
        if (abs(ch.x - fch.x) < 12 && abs(ch.y - fch.y) < 12) {
            bool sim_c = simulated.read(uint2(ch & 31)).r > 0.5;
            if (cut_slice) {
                if (sim_c) return float4(0.0);
            } else if (sim_c &&
                       simulated.read(uint2((ch + int2( 1, 0)) & 31)).r > 0.5 &&
                       simulated.read(uint2((ch + int2(-1, 0)) & 31)).r > 0.5 &&
                       simulated.read(uint2((ch + int2( 0, 1)) & 31)).r > 0.5 &&
                       simulated.read(uint2((ch + int2( 0,-1)) & 31)).r > 0.5) {
                return float4(0.0);
            }
        }
    }

    float dist = length(in.rel);
    float3 rd = in.rel / max(dist, 1e-4);
    float2 w_xz = in.rel.xz + f.cam.xz;
    // The ocean grid expands to spans of hundreds of metres. Interpolating
    // a depth from its corners paints triangles across bays and shallows.
    float2 map_uv = (in.rel.xz + f.cloud.zw) / f.weather.w;
    float4 coast = lifted.sample(smp, map_uv, level(0.0));
    float edge = min(min(map_uv.x, map_uv.y), min(1.0 - map_uv.x, 1.0 - map_uv.y));
    float inside = smoothstep(0.0, 0.01, edge);
    float depth = mix(120.0, max(in.rel.y + f.cam.y - coast.g, 0.0), inside);
    float exposure = mix(0.85, coast.b, inside);

    // Far sea cut cross-section when cut plane is below sea level: matches g.water_cap seamlessly!
    if (cut_slice) {
        if (depth <= 0.01) return float4(0.0);
        float sub_above = max(f.cam.w - (f.cam.y + in.rel.y), 0.05);
        float4 sl = water_cut_slice_rgba(sub_above, 0u, 0.0, f);
        return apply_fog_premul_nocld(sl.rgb * sl.a, sl.a, in.rel, dist, rd, in.position.xy, f, seen, smp);
    }

    float px = water_footprint(in.rel.xz);
    half3 fft_sv = sample_fft_slope_var(w_xz, px, exposure, max(depth, 0.5), fft_grad, fft_g_smp);
    half4 wa = sample_wave_atlas_flow(w_xz, float2(0.0), px, 11.0, f, wave_atlas, wave_smp);
    float wa_amp = 0.14 + 0.16 * exposure;
    float px_fade = (1.0 - smoothstep(0.06, 1.2, px));
    half2 slope = fft_sv.xy + wa.xy * half(wa_amp * px_fade);
    float var_slope = float(fft_sv.z) + float(wa.z) * wa_amp * wa_amp;
    float3 N = normalize(float3(-float(slope.x), 1.0, -float(slope.y)));

    float foam_cov = 0.0;
    if (f.water_phase.w > 0.5) {
        float swash_zone = (1.0 - smoothstep(0.12, 2.6, depth)) * smoothstep(0.02, 0.12, depth) * smoothstep(0.10, 0.42, exposure);
        float phase_s = dot(w_xz, f.water_win.zw) * (TAU_F / 24.0) - f.water_phase.x * (TAU_F * 61.0 / 256.0);
        float wave_band = pow(0.5 + 0.5 * sin(phase_s + float(wa.w) * 2.2), 3.0);
        float shore_line = (1.0 - smoothstep(0.05, 0.65, depth)) * smoothstep(0.06, 0.28, exposure);
        foam_cov = saturate(swash_zone * wave_band * 0.85 + shore_line * 0.55);
        float4 fd0 = fft_disp.sample(fft_d_smp, w_xz * FFT_INV_L[0], 0u, level(0.0));
        float4 fd1 = fft_disp.sample(fft_d_smp, w_xz * FFT_INV_L[1], 1u, level(0.0));
        foam_cov = max(foam_cov, saturate((fd0.w + fd1.w) * exposure - 0.18) * 0.75);
    }

    float cloud_s = cloud_shade(in.rel, f, cmap, smp);
    float direct_s = f.gerstner0.x > 0.5 ? shadow_at(in.rel, float3(0, 1, 0), f, shadow_map, shadow_smp, true, true) : (f.sun.y <= -0.04 ? 0.0 : 1.0);

    return shade_water_surface(
        in.rel, rd, dist, in.position.xy, w_xz,
        max(depth, 0.15), 0u, float2(0.0), 0.0, 0.0, 0.0,
        true, exposure, N, var_slope, foam_cov,
        cloud_s, direct_s, false,
        f, lifted, smp, seen, water_floor, foam_atlas, foam_smp, cmap
    );
}

// ---- 4. g.water_cap: Zero-VB GPU-Instanced ADR 0007 Cut-Plane Water Caps (depth_write = false) ----

struct WaterCapV {
    float4 position [[position]];
    float3 rel;
    float2 uv;        // 0..1 within 1x1 m cell (exact shared corners -> zero T-junction specks!)
    half4  meta;      // x: sub_depth, y: roofed, z: 1.0, w: unused
    uint   info [[flat]]; // low 3 bits = water_type, bits 8..11 = solid_mask (+X,-X,+Z,-Z)
    float  clip [[clip_distance]];
};

vertex WaterCapV vs_water_cap(uint vid [[vertex_id]], uint iid [[instance_id]],
                              constant Frame &f [[buffer(0)]], constant Draw &d [[buffer(1)]],
                              device const float4 *pool_draws [[buffer(2)]],
                              texture2d<float> water_floor [[texture(0)]], sampler s0 [[sampler(0)]],
                              texture2d<float> water_dyn [[texture(1)]], sampler s1 [[sampler(1)]],
                              texture2d<uint>  water_flags [[texture(2)]], sampler s2 [[sampler(2)]],
                              texture2d<float> water_sub_floor [[texture(3)]], sampler s3 [[sampler(3)]],
                              texture2d<float> water_sub_depth [[texture(4)]], sampler s4 [[sampler(4)]]) {
    WaterCapV o;
    o.uv = float2(0.0);
    o.meta = half4(0.0h);
    o.info = 0u;
    o.clip = -1.0;

    uint blk = uint(d.origin.x) + (iid >> 6u);
    uint sub = iid & 63u;
    float4 org = pool_draws[blk];
    uint lx = sub & 7u;
    uint lz = sub >> 3u;
    int2 cell = int2(round(org.xz + f.cam_world.xy)) + int2(int(lx), int(lz));
    uint2 tc = uint2(cell & 1023);
    float cut_y = f.cut.x + f.cam.y;

    float fl = water_floor.read(tc).r;
    float4 dn = water_dyn.read(tc);
    uint flg = water_flags.read(tc).r;

    bool hit = false;
    bool is_sub = false;
    float sub_d = 0.0;
    uint wtype = 0u;
    float roof = 0.0;

    if (fl < 5e5 && dn.x > 0.015) {
        float top = fl + dn.x;
        if (cut_y > fl + 0.005 && cut_y <= top + 0.005) {
            hit = true;
            sub_d = max(top - cut_y, 0.05);
            wtype = (flg >> 4u) & 7u;
            roof = (flg & 8u) != 0u ? 1.0 : 0.0;
        }
    }
    if (!hit && f.mark_size.w > 0.5) {
        float sfl = water_sub_floor.read(tc).r;
        float sd = water_sub_depth.read(tc).r;
        if (sfl < 5e5 && sd > 0.015 && cut_y > sfl + 0.005 && cut_y <= sfl + sd + 0.005) {
            hit = true;
            is_sub = true;
            sub_d = max(sfl + sd - cut_y, 0.05);
            wtype = 2u;
            roof = 1.0;
        }
    }

    if (!hit) {
        o.rel = float3(0.0);
        o.position = float4(0.0, 0.0, -1.0, 1.0);
        return o;
    }

    // 4-bit solid-neighbor meniscus mask (+X, -X, +Z, -Z) read directly from toroidal water_floor!
    uint mask = 0u;
    int2 nb[4] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
    for (uint i = 0u; i < 4u; i++) {
        uint2 ntc = uint2((cell + nb[i]) & 1023);
        float nfl = water_floor.read(ntc).r;
        if (nfl < 5e5 && nfl >= cut_y - 0.01) {
            if (is_sub) {
                float nsfl = water_sub_floor.read(ntc).r;
                float nsd = water_sub_depth.read(ntc).r;
                bool n_wet = nsfl < 5e5 && nsd > 0.015 && cut_y > nsfl + 0.005 && cut_y <= nsfl + nsd + 0.005;
                if (!n_wet) mask |= (1u << i);
            } else {
                mask |= (1u << i);
            }
        }
    }

    uint cx_off = vid & 1u;
    uint cz_off = vid >> 1u;
    o.rel = float3(org.x + float(lx + cx_off), f.cut.x - 0.002, org.z + float(lz + cz_off));
    o.uv = float2(float(cx_off), float(cz_off));
    o.meta = half4(half(sub_d), half(roof), 1.0h, 0.0h);
    o.info = (wtype & 7u) | (mask << 8u);
    o.position = drawn(o.rel, f);
    o.clip = 1.0;
    return o;
}

fragment float4 fs_water_cap(WaterCapV in [[stage_in]], constant Frame &f [[buffer(0)]],
                             texture2d<float> lifted [[texture(0)]], sampler smp [[sampler(0)]],
                             texture2d<float> seen [[texture(1)]], sampler seen_smp [[sampler(1)]]) {
    uint wtype = in.info & 7u;
    uint mask = (in.info >> 8u) & 15u;
    float sub_depth = max(float(in.meta.x), 0.05);
    float roof = float(in.meta.y);
    float run_x = float(in.meta.z);

    // Translucent Beer-Lambert depth-tinted water slice with ZERO specular glare (matches fs_sea cut).
    float4 sl = water_cut_slice_rgba(sub_depth, wtype, roof, f);
    float3 slice_col = sl.rgb;
    float day_f = 0.20 + 0.80 * f.sky_zenith.w;

    // Subtle 1 m block grid rule at close zoom matching solid rock caps.
    float2 px = max(fwidth(in.uv), float2(1e-4));
    float2 edge = min(fract(in.uv), 1.0 - fract(in.uv));
    float grid = (1.0 - smoothstep(0.4 * max(px.x, px.y), 1.2 * max(px.x, px.y), min(edge.x, edge.y))) * saturate(1.2 - 8.0 * max(px.x, px.y));
    slice_col *= 1.0 - 0.08 * grid;

    // Crisp 1.5 px meniscus border wherever this water cell touches an adjacent solid block!
    float meniscus = 0.0;
    float w_x = max(1.5 * px.x, 0.035);
    float w_z = max(1.5 * px.y, 0.035);
    if ((mask & 1u) != 0u) meniscus = max(meniscus, 1.0 - smoothstep(0.5 * w_x, w_x, run_x - in.uv.x));
    if ((mask & 2u) != 0u) meniscus = max(meniscus, 1.0 - smoothstep(0.5 * w_x, w_x, in.uv.x));
    if ((mask & 4u) != 0u) meniscus = max(meniscus, 1.0 - smoothstep(0.5 * w_z, w_z, 1.0 - in.uv.y));
    if ((mask & 8u) != 0u) meniscus = max(meniscus, 1.0 - smoothstep(0.5 * w_z, w_z, in.uv.y));

    float alpha = sl.a;
    float3 men_col = float3(0.75, 0.88, 0.95) * (f.skylight.xyz + f.sunlight.xyz * 0.35) * day_f;
    float3 L_add = mix(slice_col * alpha, men_col, meniscus * 0.85);
    float a_out = max(alpha, meniscus * 0.90);
    float dist = length(in.rel);
    return apply_fog_premul_nocld(L_add, a_out, in.rel, dist, in.rel / max(dist, 1e-4), in.position.xy, f, seen, seen_smp);
}

// ---- 5. g.falls: Curved 3D Waterfalls, Impact Foam, Step Sheets & Sub-Quads (depth_write = false) ----

struct PoolIn {
    float3 p0 [[attribute(0)]];
    float3 p1 [[attribute(1)]];
    float3 p2 [[attribute(2)]];
    float3 p3 [[attribute(3)]];
    float4 m0 [[attribute(4)]];
    float4 m1 [[attribute(5)]];
    float4 m2 [[attribute(6)]];
    float4 m3 [[attribute(7)]];
};

struct FallsV {
    float4 position [[position]];
    float3 rel;
    float2 flow;
    half4  kind;     // x: mode (0=sheet/sub, 1=impact, 2=fall), y: churn/foam/unit_q, z: depth/lip_half, w: roof
    float  clip [[clip_distance]];
};

vertex FallsV vs_falls(PoolIn in [[stage_in]], uint vid [[vertex_id]],
                       constant Frame &f [[buffer(0)]], constant Draw &d [[buffer(1)]]) {
    float3 p = vid == 0u ? in.p0 : vid == 1u ? in.p1 : vid == 2u ? in.p2 : in.p3;
    float4 m = vid == 0u ? in.m0 : vid == 1u ? in.m1 : vid == 2u ? in.m2 : in.m3;
    FallsV o;
    o.rel = p + d.origin.xyz;
    o.flow = m.xy;
    float quarters = max(floor(m.w * 0.5), 0.0);
    float mw = m.w < 0.0 ? -m.w : (m.w - 2.0 * quarters);
    float mode = mw > 3.5 ? 2.0 : mw > 1.5 ? 1.0 : 0.0;
    o.kind = half4(half(mode), half(mw), half(m.z), half(m.w < 0.0 ? 0.0 : quarters * 0.25));
    o.position = drawn(o.rel, f);
    o.clip = f.cut.x - o.rel.y + 0.002;
    return o;
}

fragment float4 fs_falls(FallsV in [[stage_in]], constant Frame &f [[buffer(0)]],
                         texture2d<float> lifted [[texture(0)]], sampler smp [[sampler(0)]],
                         texture2d<float> seen [[texture(1)]], sampler seen_smp [[sampler(1)]],
                         depth2d_array<float> shadow_map [[texture(2)]], sampler shadow_smp [[sampler(2)]],
                         texture2d<float> wave_atlas [[texture(3)]], sampler wave_smp [[sampler(3)]],
                         texture2d<float> foam_atlas [[texture(4)]], sampler foam_smp [[sampler(4)]],
                         texture2d<float> water_floor [[texture(5)]], sampler wf_smp [[sampler(5)]],
                         texture2d<float> cmap [[texture(6)]]) {
    float dist = length(in.rel);
    float3 rd = in.rel / max(dist, 1e-4);
    float2 w_xz = in.rel.xz + f.cam.xz;
    float t_fall = f.water_phase.z;
    float mode = float(in.kind.x);
    float mw = float(in.kind.y);
    float param = float(in.kind.z);
    float roof = float(in.kind.w);

    float cloud_s = cloud_shade(in.rel, f, cmap, smp);
    float direct_s = shadow_at(in.rel, float3(0, 1, 0), f, shadow_map, shadow_smp, true, true);
    float shade = cloud_s * direct_s;
    float3 sky_n = mix(f.skylight.xyz, float3(dot(f.skylight.xyz, float3(0.333))), 0.62);

    // (a) Curved 3D waterfall curtain & parallax veil (mode == 2): glassy lip -> backlit aerated streaks!
    if (mode > 1.5) {
        float age = float(in.flow.y);
        float left = t_fall - age;
        float u = float(in.flow.x) * param;
        float seed_v = fract(param * 0.371);
        float broken = smoothstep(0.18, 2.2, age);
        float unit_q = max(mw - 4.0, 0.0);

        // "left" follows a parcel from the lip. Stretch the foam as it accelerates
        // and let the edges separate into drifting tufts. All rates loop in 64 s.
        float2 parcel = float2(u * 0.22 + seed_v, left * (29.0 / 64.0));
        float4 plume = foam_atlas.sample(foam_smp, parcel);
        float warp = (plume.a - 0.45) * (0.07 + 0.72 * broken);
        float4 curls = foam_atlas.sample(foam_smp, float2((u + warp) * 0.47, left * (75.0 / 64.0) + seed_v));
        float strand = u + warp + (curls.a - 0.45) * 0.26 * broken;
        float4 detail = foam_atlas.sample(foam_smp, float2(strand * 0.92, left * (126.0 / 64.0)));
        float discharge = smoothstep(0.0, 0.055, unit_q);
        float streaks = mix(curls.b, detail.b, 0.38);
        float billow = mix(plume.a, curls.a, 0.46);
        float body = mix(streaks, billow, 0.24 + broken * 0.42) + 0.13 * detail.r;
        float rim = abs(float(in.flow.x)) + (0.08 + 0.55 * broken) * (0.5 - billow);
        float edge = 1.0 - smoothstep(0.68 - 0.23 * broken, 1.01, rim);
        float air = smoothstep(-0.08, 0.55, age);
        float density = smoothstep(0.19, 0.73, body + 0.10 * discharge - 0.11 * rim);
        float opacity = edge * mix(0.68, density, air) * mix(0.24, 0.92, discharge);

        // Glassy Fresnel crest at the lip transitioning into backlit forward-scattered aerated white water!
        float3 geom_n = normalize(cross(dfdx(in.rel), dfdy(in.rel)));
        if (dot(geom_n, rd) > 0.0) geom_n = -geom_n;
        float fres = 0.02 + 0.98 * pow(1.0 - saturate(dot(-rd, geom_n)), 5.0);
        float back_scatter = 0.30 + 0.70 * hg_phase(dot(rd, f.sun.xyz), 0.55);
        float3 white = float3(0.78, 0.85, 0.89) * (f.sunlight.xyz * (0.28 + 0.22 * back_scatter) * shade + sky_n * 0.95);
        float3 glassy = mix(float3(0.02, 0.08, 0.09) * (0.2 + 0.8 * f.sky_zenith.w), sky_color(reflect(rd, geom_n), f), fres);
        float luminance = 0.66 + 0.55 * billow + 0.17 * detail.g;
        float3 col = mix(glassy, white * luminance, saturate(air * 0.67 + (body - 0.14) * 0.55));
        return apply_fog_premul_d(col * opacity, opacity, in.rel, dist, rd, in.position.xy, f, cmap, smp, seen);
    }

    // (b) Circular expanding plunge-pool impact foam shockwaves (mode == 1):
    if (mode > 0.5) {
        float ring_strength = saturate(mw - 2.0);
        float2 out_dir = normalize(float2(in.flow) + float2(1e-5, 0.0));
        float3 ph = flow_phases(w_xz, f);
        float2 uv_ring = w_xz * 0.34 - out_dir * (ph.x * 0.75);
        float4 ft0 = foam_atlas.sample(foam_smp, uv_ring);
        float4 ft1 = foam_atlas.sample(foam_smp, w_xz * 0.21 - out_dir * (ph.y * 0.42) + 0.31);
        float pulse = 0.5 + 0.5 * sin(ring_strength * 12.0 - t_fall * (TAU_F * 46.0 / 64.0) + mix(ft1.g, ft0.r, ph.z) * 3.0);
        float cov = smoothstep(0.18, 0.65, mix(ft1.g, ft0.r, ph.z) + 0.55 * ring_strength + 0.14 * pulse) * ring_strength;
        float alpha = saturate(cov * 0.92);
        if (alpha <= 0.005) return float4(0.0);
        float3 white = float3(0.86, 0.89, 0.92) * (f.sunlight.xyz * 0.36 * shade + sky_n * 0.92);
        float3 col = white * (0.76 + 0.32 * ft0.r);
        return apply_fog_premul_d(col * alpha, alpha, in.rel, dist, rd, in.position.xy, f, cmap, smp, seen);
    }

    // (c) Lean-out step sheets & wet underground Extra_Span quads (mode == 0):
    float3 geom_n = normalize(cross(dfdx(in.rel), dfdy(in.rel)));
    float sheet = smoothstep(0.45, 0.85, 1.0 - abs(geom_n.y));
    float px = water_footprint(in.rel.xz);
    half4 wa = sample_wave_atlas_flow(w_xz, float2(in.flow), px, 5.0, f, wave_atlas, wave_smp);
    float3 N = normalize(mix(float3(-float(wa.x) * 0.25, 1.0, -float(wa.y) * 0.25), geom_n, sheet * 0.7));

    float streak = foam_atlas.sample(foam_smp, float2((w_xz.x + w_xz.y) * 0.65, (in.rel.y + f.cam.y) * 0.35 + t_fall * (54.0 / 64.0))).b;
    float foam_cov = mix(mw * 0.75, mw * 0.82 * smoothstep(0.32, 0.78, streak), sheet);
    uint wtype = roof > 0.5 ? 2u : 1u;

    return shade_water_surface(
        in.rel, rd, dist, in.position.xy, w_xz,
        max(param, 0.12), wtype, float2(in.flow), mw, 0.0, roof,
        false, 0.1, N, float(wa.z) * 0.08, foam_cov,
        cloud_s, direct_s, true,
        f, lifted, smp, seen, water_floor, foam_atlas, foam_smp, cmap
    );
}

// ---- 6. g.mist: 16K GPU Ballistic Waterfall Spray & Rising Plunge Mist (depth_write = false) ----

struct MistV {
    float4 position [[position]];
    float3 rel;
    half2  uv;
    half3  meta;     // x: life_fade, y: is_spray (1=droplet, 0=mist puff), z: seed
    float  clip [[clip_distance]];
};

vertex MistV vs_mist(uint vid [[vertex_id]], uint iid [[instance_id]],
                     constant Frame &f [[buffer(0)]], constant Draw &d [[buffer(1)]],
                     device const GpuParticle *particles [[buffer(2)]]) {
    MistV o;
    o.uv = half2(0.0h);
    o.meta = half3(0.0h);
    o.clip = -1.0;

    GpuParticle pt = particles[iid];
    if (pt.pos_life.w <= 0.001) {
        o.rel = float3(0.0);
        o.position = float4(0.0, 0.0, -1.0, 1.0);
        return o;
    }

    bool is_spray = pt.vel_size.w < 0.0;
    float sz = abs(pt.vel_size.w);
    float life_norm = saturate(pt.pos_life.w / (is_spray ? 1.1 : 2.6));
    float fade = sin(life_norm * M_PI_F) * smoothstep(0.6, 3.4, length(d.origin.xyz + pt.pos_life.xyz));
    // Mist puffs expand softly as they rise.
    float radius = is_spray ? sz : (sz * (0.65 + 0.85 * (1.0 - life_norm)));

    float3 center = d.origin.xyz + pt.pos_life.xyz;
    float3 right_v = normalize(f.cam_r.xyz);
    float3 up_v = normalize(f.cam_u.xyz);
    float2 q = float2(float(vid & 1u) * 2.0 - 1.0, float(vid >> 1u) * 2.0 - 1.0);
    float3 rel = center + (right_v * q.x + up_v * q.y) * radius;

    o.rel = rel;
    o.uv = half2(half(vid & 1u), half(vid >> 1u));
    o.meta = half3(half(fade), half(is_spray ? 1.0 : 0.0), half(fract(float(iid) * 0.6180339)));
    o.position = drawn(rel, f);
    o.clip = f.cut.x - rel.y + 0.002;
    return o;
}

fragment float4 fs_mist(MistV in [[stage_in]], constant Frame &f [[buffer(0)]],
                        texture2d<float> lifted [[texture(0)]], sampler smp [[sampler(0)]],
                        texture2d<float> seen [[texture(1)]], sampler seen_smp [[sampler(1)]],
                        depth2d_array<float> shadow_map [[texture(2)]], sampler shadow_smp [[sampler(2)]],
                        texture2d<float> foam_atlas [[texture(3)]], sampler foam_smp [[sampler(3)]],
                         texture2d<float> cmap [[texture(4)]]) {
    float2 c = float2(in.uv) * 2.0 - 1.0;
    float r2 = dot(c, c);
    if (r2 >= 1.0) return float4(0.0);

    float fade = float(in.meta.x);
    bool is_spray = float(in.meta.y) > 0.5;
    float seed_v = float(in.meta.z);
    float radial = 1.0 - r2;

    float alpha;
    if (is_spray) {
        alpha = saturate(radial * radial * fade * 0.72);
    } else {
        float2 m_uv = float2(in.uv) * 0.85 + float2(seed_v, seed_v * 1.7 + f.water_phase.z * (5.0 / 64.0));
        float noise_m = foam_atlas.sample(foam_smp, m_uv).a;
        alpha = saturate(radial * radial * noise_m * fade * 0.10);
    }
    if (alpha <= 0.004) return float4(0.0);

    float dist = length(in.rel);
    float3 rd = in.rel / max(dist, 1e-4);
    float cloud_s = cloud_shade(in.rel, f, cmap, smp);
    float direct_s = shadow_at(in.rel, float3(0, 1, 0), f, shadow_map, shadow_smp, true, true);
    float forward_s = 0.25 + 0.95 * hg_phase(dot(rd, f.sun.xyz), 0.62);
    float3 sky_n = mix(f.skylight.xyz, float3(dot(f.skylight.xyz, float3(0.333))), 0.65);
    float3 col = float3(0.84, 0.89, 0.92) * (f.sunlight.xyz * (0.25 + 0.32 * forward_s) * cloud_s * direct_s + sky_n * 0.92);

    return apply_fog_premul_d(col * alpha, alpha, in.rel, dist, rd, in.position.xy, f, cmap, smp, seen);
}

// ===========================================================================================
// TIER 2 GPU COMPUTE KERNELS (Pure MSL 2.3+ -> tools/spirv.py GLSL 450 / Vulkan SPIR-V)
// ===========================================================================================

static float2 cmul(float2 a, float2 b) {
    return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
}

static float2 cconj(float2 a) { return float2(a.x, -a.y); }

static float2 cpack_real(float2 a, float2 b) {
    // Pack two Hermitian spectra A(k), B(k) as A(k) + i * B(k) -> IFFT yields (a(x), b(x)).
    return float2(a.x - b.y, a.y + b.x);
}

static float2 gauss_h0(int2 m, float seed_off) {
    float2 p = float2(m) + float2(seed_off * 17.3, seed_off * 31.7);
    float u1 = max(hash21(p + float2(13.1, 7.3)), 1e-5);
    float u2 = hash21(p + float2(29.7, 53.9));
    float r = sqrt(-2.0 * log(u1));
    float a = TAU_F * u2;
    return float2(r * cos(a), r * sin(a));
}

// Horvath (2015) TMA wave energy density S(kx, kz) * dkx * dkz for cascade parameters.
static float tma_spectrum_c(float2 kvec, float patch_l, float wind_spd, float2 wind_dir, float swell_blend,
                            float k_min, float k_max, float depth_m) {
    float k = length(kvec);
    if (k < k_min * 0.5 || k > k_max * 1.5 || k < 1e-4) return 0.0;

    float g = 9.81;
    float depth = max(depth_m, 2.0);
    float kh = min(k * depth, 20.0);
    float th = tanh(kh);
    float omega = sqrt(g * k * th);
    float domega_dk = (g * (th + kh * (1.0 - th * th))) / max(2.0 * omega, 1e-4);

    float U = max(wind_spd, 1.5);
    float F = 75000.0; // fetch (m)
    float alpha = 0.0081 * pow(max(U * U / (g * F), 1e-5), 0.22);
    float omega_p = 22.0 * pow(max((g * g) / (U * F), 1e-6), 1.0 / 3.0);

    float ratio = omega_p / max(omega, 1e-3);
    float sigma = omega <= omega_p ? 0.07 : 0.09;
    float delta = (omega - omega_p) / max(sigma * omega_p, 1e-3);
    float r_exp = exp(-0.5 * delta * delta);
    float jonswap = (alpha * g * g / pow(max(omega, 0.05), 5.0)) * exp(-1.25 * pow(ratio, 4.0)) * pow(3.3, r_exp);

    // Kitaigorodskii shallow-water TMA attenuation factor.
    float wh = omega * sqrt(depth / g);
    float tma_phi = wh <= 1.0 ? (0.5 * wh * wh) : (wh < 2.0 ? (1.0 - 0.5 * (2.0 - wh) * (2.0 - wh)) : 1.0);

    // Directional Hasselmann/Donelan spreading aligned with island wind/swell direction.
    float2 wdir = normalize(wind_dir + float2(1e-5, 0.0));
    float cos_t = dot(kvec / k, wdir);
    float spread = pow(max(cos_t, 0.0), 4.0) * 0.82 + 0.18 * pow(0.5 + 0.5 * cos_t, 2.0);
    float dir_w = mix(spread, max(cos_t, 0.0) * max(cos_t, 0.0), swell_blend) / M_PI_F;

    // Non-overlapping band window across the 3 cascades (L = 250, 47, 9 m).
    float win = smoothstep(k_min * 0.7, k_min * 1.25, k) * (1.0 - smoothstep(k_max * 0.85, k_max * 1.25, k));
    float dk = TAU_F / patch_l;
    float s_k = jonswap * tma_phi * (domega_dk / max(k, 1e-4)) * dir_w * win;
    return max(s_k * dk * dk * 0.55, 0.0);
}

// Compute 1a: Precompute static 3-cascade Horvath TMA H0(+k), H0(-k) & wavevector/dispersion
// once whenever wind speed or swell direction changes (768x256 packed atlas across cascades 0..2).
// @local_size(16, 16, 1)
// @format(spec0, rgba32f)
// @format(spec1, rgba32f)
kernel void cs_fft_spectrum(
    texture2d<float, access::write> spec0 [[texture(0)]],
    texture2d<float, access::write> spec1 [[texture(1)]],
    constant FftU &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= FFT_N * 3u || gid.y >= FFT_N) return;
    uint casc = gid.x >> 8u;
    uint gx = gid.x & 255u;
    uint gy = gid.y;

    float k_min_a[3] = { 0.015, 0.24, 1.30 };
    float k_max_a[3] = { 0.28,  1.45, 18.0 };
    float depth_a[3] = { 80.0,  30.0, 12.0 };
    float patch_l = FFT_PATCH_L[casc];
    float k_min = k_min_a[casc];
    float k_max = k_max_a[casc];
    float depth_m = depth_a[casc];
    float seed_off = float(casc + 1u) * 11.7;

    int mx = gx < (FFT_N >> 1u) ? int(gx) : int(gx) - int(FFT_N);
    int mz = gy < (FFT_N >> 1u) ? int(gy) : int(gy) - int(FFT_N);
    float dk = TAU_F / patch_l;
    float2 kv = float2(float(mx), float(mz)) * dk;
    float k = length(kv);

    if (k < 1e-4) {
        spec0.write(float4(0.0), gid);
        spec1.write(float4(0.0), gid);
        return;
    }

    float g = 9.81;
    float omega = sqrt(g * k * tanh(min(k * max(depth_m, 2.0), 20.0)));
    float w0 = TAU_F / 256.0;
    float omega_q = max(round(omega / w0), 1.0) * w0;

    float s_pos = tma_spectrum_c( kv, patch_l, u.patch_wind.y, u.patch_wind.zw, u.time_param.w, k_min, k_max, depth_m);
    float s_neg = tma_spectrum_c(-kv, patch_l, u.patch_wind.y, u.patch_wind.zw, u.time_param.w, k_min, k_max, depth_m);
    float2 h0_p = gauss_h0(int2( mx,  mz), seed_off) * sqrt(0.5 * s_pos);
    float2 h0_n = gauss_h0(int2(-mx, -mz), seed_off) * sqrt(0.5 * s_neg);

    spec0.write(float4(h0_p, h0_n), gid);
    spec1.write(float4(kv.x, kv.y, 1.0 / k, omega_q), gid);
}

// Compute 1b: Fused time-evolution H(k,t) + lockstep 2-pass 3-cascade Radix-4 Stockham horizontal IFFT!
// Runs Pass A & Pass B together in 16 KB shared mem -> 4 barriers instead of 9, 1x twiddle trig, rgba16f tmp!
// @local_size(64, 1, 1)
// @format(spec0, rgba32f)
// @format(spec1, rgba32f)
// @format(tmp0, rgba16f)
// @format(tmp1, rgba16f)
kernel void cs_fft_horiz(
    texture2d<float, access::read>  spec0 [[texture(0)]],
    texture2d<float, access::read>  spec1 [[texture(1)]],
    texture2d<float, access::write> tmp0  [[texture(2)]],
    texture2d<float, access::write> tmp1  [[texture(3)]],
    constant FftU &u [[buffer(0)]],
    uint  tid [[thread_index_in_threadgroup]],
    uint3 gid [[threadgroup_position_in_grid]]
) {
    threadgroup float4 s_a[2][288];
    threadgroup float4 s_b[2][288];
    uint x_off = gid.x << 8u;
    uint y = gid.y;
    float fft_t = u.time_param.x;

    // Load precomputed H0 & wavevectors for 4 elements per thread, evolve in time, stage Pass A & B together.
    // Pad indices by idx + (idx >> 3u) to eliminate 4-way/16-way float4 shared-memory bank conflicts!
    for (uint p = 0u; p < 4u; p++) {
        uint idx = tid + (p << 6u);
        uint2 coord = uint2(x_off + idx, y);
        float4 h0 = spec0.read(coord);
        float4 km = spec1.read(coord);
        float c;
        float s = sincos(km.w * fft_t, c);
        float2 hy = cmul(h0.xy, float2(c, s)) + cmul(cconj(h0.zw), float2(c, -s));
        float kx = km.x, kz = km.y, inv_k = km.z;
        float2 h_dx  = float2( hy.y, -hy.x) * (kx * inv_k);
        float2 h_dz  = float2( hy.y, -hy.x) * (kz * inv_k);
        float2 h_dxz = hy * (kx * kz * inv_k);
        float2 h_sx  = float2(-hy.y,  hy.x) * kx;
        float2 h_sz  = float2(-hy.y,  hy.x) * kz;
        float2 h_dxx = hy * (kx * kx * inv_k);
        float2 h_dzz = hy * (kz * kz * inv_k);
        uint si = idx + (idx >> 3u);
        s_a[0][si] = float4(cpack_real(hy, h_dxz), cpack_real(h_dx, h_dz));
        s_b[0][si] = float4(cpack_real(h_sx, h_sz), cpack_real(h_dxx, h_dzz));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Lockstep Pass A & B: 4-stage Radix-4 Stockham horizontal IFFT (4 barriers total, shared twiddles!).
    uint src_i = 0u;
    for (uint s = 1u; s < FFT_N; s <<= 2u) {
        uint dst_i = 1u - src_i;
        uint j = tid & (s - 1u);
        uint k = tid - j;
        uint o0 = (k << 2u) + j;
        uint i0 = tid, i1 = tid + 64u, i2 = tid + 128u, i3 = tid + 192u;
        uint p0 = i0 + (i0 >> 3u), p1 = i1 + (i1 >> 3u), p2 = i2 + (i2 >> 3u), p3 = i3 + (i3 >> 3u);
        float4 ax0 = s_a[src_i][p0], bx0 = s_b[src_i][p0];
        float4 ax1 = s_a[src_i][p1], bx1 = s_b[src_i][p1];
        float4 ax2 = s_a[src_i][p2], bx2 = s_b[src_i][p2];
        float4 ax3 = s_a[src_i][p3], bx3 = s_b[src_i][p3];
        if (s > 1u) {
            float angle = (0.5 * M_PI_F) * float(j) / float(s);
            float cw;
            float sw = sincos(angle, cw);
            float2 w1 = float2(cw, sw);
            float2 w2 = cmul(w1, w1);
            float2 w3 = cmul(w2, w1);
            ax1 = float4(cmul(ax1.xy, w1), cmul(ax1.zw, w1));
            ax2 = float4(cmul(ax2.xy, w2), cmul(ax2.zw, w2));
            ax3 = float4(cmul(ax3.xy, w3), cmul(ax3.zw, w3));
            bx1 = float4(cmul(bx1.xy, w1), cmul(bx1.zw, w1));
            bx2 = float4(cmul(bx2.xy, w2), cmul(bx2.zw, w2));
            bx3 = float4(cmul(bx3.xy, w3), cmul(bx3.zw, w3));
        }
        uint d0 = o0, d1 = o0 + s, d2 = o0 + s * 2u, d3 = o0 + s * 3u;
        uint q0 = d0 + (d0 >> 3u), q1 = d1 + (d1 >> 3u), q2 = d2 + (d2 >> 3u), q3 = d3 + (d3 >> 3u);
        {
            float4 t0 = ax0 + ax2, t1 = ax0 - ax2, t2 = ax1 + ax3, t3 = ax1 - ax3;
            float4 t3i = float4(-t3.y, t3.x, -t3.w, t3.z);
            s_a[dst_i][q0] = t0 + t2;
            s_a[dst_i][q1] = t1 + t3i;
            s_a[dst_i][q2] = t0 - t2;
            s_a[dst_i][q3] = t1 - t3i;
        }
        {
            float4 t0 = bx0 + bx2, t1 = bx0 - bx2, t2 = bx1 + bx3, t3 = bx1 - bx3;
            float4 t3i = float4(-t3.y, t3.x, -t3.w, t3.z);
            s_b[dst_i][q0] = t0 + t2;
            s_b[dst_i][q1] = t1 + t3i;
            s_b[dst_i][q2] = t0 - t2;
            s_b[dst_i][q3] = t1 - t3i;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        src_i = dst_i;
    }
    for (uint p = 0u; p < 4u; p++) {
        uint idx = tid + (p << 6u);
        uint si = idx + (idx >> 3u);
        uint2 oc = uint2(x_off + idx, y);
        tmp0.write(s_a[src_i][si], oc);
        tmp1.write(s_b[src_i][si], oc);
    }
}

// Compute 1c: Lockstep 2-pass 3-cascade batched 256-point Radix-4 Stockham vertical IFFT -> 768x256 disp & grad.
// @local_size(64, 1, 1)
// @format(tmp0, rgba16f)
// @format(tmp1, rgba16f)
// @format(disp_out, rgba16f)
// @format(grad_out, rgba16f)
kernel void cs_fft_vert(
    texture2d<float, access::read>  tmp0     [[texture(0)]],
    texture2d<float, access::read>  tmp1     [[texture(1)]],
    texture2d<float, access::write> disp_out [[texture(2)]],
    texture2d<float, access::write> grad_out [[texture(3)]],
    uint  tid [[thread_index_in_threadgroup]],
    uint3 gid [[threadgroup_position_in_grid]]
) {
    threadgroup float4 s_a[2][288];
    threadgroup float4 s_b[2][288];
    uint casc = gid.x;
    uint x = (casc << 8u) + gid.y;
    float chop_a[3] = { 0.95, 0.85, 0.55 };
    float lam = chop_a[casc];

    for (uint p = 0u; p < 4u; p++) {
        uint idx = tid + (p << 6u);
        uint si = idx + (idx >> 3u);
        uint2 ic = uint2(x, idx);
        s_a[0][si] = tmp0.read(ic);
        s_b[0][si] = tmp1.read(ic);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint src_i = 0u;
    for (uint s = 1u; s < FFT_N; s <<= 2u) {
        uint dst_i = 1u - src_i;
        uint j = tid & (s - 1u);
        uint k = tid - j;
        uint o0 = (k << 2u) + j;
        uint i0 = tid, i1 = tid + 64u, i2 = tid + 128u, i3 = tid + 192u;
        uint p0 = i0 + (i0 >> 3u), p1 = i1 + (i1 >> 3u), p2 = i2 + (i2 >> 3u), p3 = i3 + (i3 >> 3u);
        float4 ax0 = s_a[src_i][p0], bx0 = s_b[src_i][p0];
        float4 ax1 = s_a[src_i][p1], bx1 = s_b[src_i][p1];
        float4 ax2 = s_a[src_i][p2], bx2 = s_b[src_i][p2];
        float4 ax3 = s_a[src_i][p3], bx3 = s_b[src_i][p3];
        if (s > 1u) {
            float angle = (0.5 * M_PI_F) * float(j) / float(s);
            float cw;
            float sw = sincos(angle, cw);
            float2 w1 = float2(cw, sw);
            float2 w2 = cmul(w1, w1);
            float2 w3 = cmul(w2, w1);
            ax1 = float4(cmul(ax1.xy, w1), cmul(ax1.zw, w1));
            ax2 = float4(cmul(ax2.xy, w2), cmul(ax2.zw, w2));
            ax3 = float4(cmul(ax3.xy, w3), cmul(ax3.zw, w3));
            bx1 = float4(cmul(bx1.xy, w1), cmul(bx1.zw, w1));
            bx2 = float4(cmul(bx2.xy, w2), cmul(bx2.zw, w2));
            bx3 = float4(cmul(bx3.xy, w3), cmul(bx3.zw, w3));
        }
        uint d0 = o0, d1 = o0 + s, d2 = o0 + s * 2u, d3 = o0 + s * 3u;
        uint q0 = d0 + (d0 >> 3u), q1 = d1 + (d1 >> 3u), q2 = d2 + (d2 >> 3u), q3 = d3 + (d3 >> 3u);
        {
            float4 t0 = ax0 + ax2, t1 = ax0 - ax2, t2 = ax1 + ax3, t3 = ax1 - ax3;
            float4 t3i = float4(-t3.y, t3.x, -t3.w, t3.z);
            s_a[dst_i][q0] = t0 + t2;
            s_a[dst_i][q1] = t1 + t3i;
            s_a[dst_i][q2] = t0 - t2;
            s_a[dst_i][q3] = t1 - t3i;
        }
        {
            float4 t0 = bx0 + bx2, t1 = bx0 - bx2, t2 = bx1 + bx3, t3 = bx1 - bx3;
            float4 t3i = float4(-t3.y, t3.x, -t3.w, t3.z);
            s_b[dst_i][q0] = t0 + t2;
            s_b[dst_i][q1] = t1 + t3i;
            s_b[dst_i][q2] = t0 - t2;
            s_b[dst_i][q3] = t1 - t3i;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        src_i = dst_i;
    }

    for (uint p = 0u; p < 4u; p++) {
        uint idx = tid + (p << 6u);
        uint si = idx + (idx >> 3u);
        float4 a = s_a[src_i][si];
        float4 b = s_b[src_i][si];
        float eta = a.x;
        float dxz = lam * a.y;
        float Dx  = lam * a.z;
        float Dz  = lam * a.w;
        float sx  = b.x;
        float sz  = b.y;
        float dxx = lam * b.z;
        float dzz = lam * b.w;
        float J = (1.0 + dxx) * (1.0 + dzz) - dxz * dxz;
        float fold = saturate(0.88 - J);
        disp_out.write(float4(Dx, eta, Dz, fold), uint2(x, idx));
        grad_out.write(float4(sx, sz, dxx, dzz), uint2(x, idx));
    }
}

// Compute 2: 512x512 (0.25 m/cell) Flow-Advected Local Wave/Ripple PDE with 6x6 shared-memory
// 1 m water tile cache (16x fewer global texture fetches!) + Neumann reflection + impulses + rain.
// @local_size(16, 16, 1)
// @format(ripple_out, rg16f)
kernel void cs_ripple_step(
    texture2d<float> ripple_prev [[texture(0)]], sampler rip_smp [[sampler(0)]],
    texture2d<float> water_floor [[texture(1)]], sampler wf_smp [[sampler(1)]],
    texture2d<float> water_dyn   [[texture(2)]], sampler wd_smp [[sampler(2)]],
    texture2d<uint>  water_flags [[texture(3)]], sampler wfl_smp [[sampler(3)]],
    texture2d<float, access::write> ripple_out [[texture(4)]],
    constant RippleU &u [[buffer(0)]],
    device const GpuImpulse *impulses [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]],
    uint3 wgid [[threadgroup_position_in_grid]],
    uint2 lid [[thread_position_in_threadgroup]],
    uint  lidx [[thread_index_in_threadgroup]]
) {
    threadgroup float4 s_dyn[36];
    threadgroup uint   s_fl[36];

    // Load 6x6 1 m cell neighborhood ONCE per 16x16 workgroup (36 reads instead of 768+ reads!).
    if (lidx < 36u) {
        uint sx = lidx % 6u;
        uint sy = lidx / 6u;
        int2 c = (int2(u.eye_mod.xy) + int2(wgid.xy * 4u) + int2(int(sx) - 1, int(sy) - 1)) & 1023;
        uint2 tc = uint2(c);
        float fl = water_floor.read(tc).r;
        float4 dn = water_dyn.read(tc);
        uint fg = water_flags.read(tc).r;
        s_dyn[lidx] = dn;
        s_fl[lidx] = fg | (fl < 5e5 ? 0x100u : 0u);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid.x >= 512u || gid.y >= 512u) return;
    uint sidx = (1u + (lid.y >> 2u)) * 6u + (1u + (lid.x >> 2u));
    float4 dyn = s_dyn[sidx];
    uint fl_fg = s_fl[sidx];

    if ((fl_fg & 0x100u) == 0u || dyn.x <= 0.015) {
        ripple_out.write(float4(0.0), gid);
        return;
    }

    float2 local_m = (float2(gid) + 0.5) * 0.25;
    float2 world_xz = u.origin_shift.xy + local_m;
    float dt = clamp(u.params.x, 0.0, 0.033);
    float2 vel = dyn.yz;
    // Semi-Lagrangian backtrace along SWE flow velocity + camera window shift.
    float2 back_tex = float2(gid) + 0.5 + u.origin_shift.zw - vel * (dt * 4.0);
    float2 uv = back_tex / 512.0;
    float h_now = 0.0, h_next = 0.0;
    if (uv.x > 0.002 && uv.x < 0.998 && uv.y > 0.002 && uv.y < 0.998) {
        float2 prev_state = ripple_prev.sample(rip_smp, uv, level(0.0)).xy;
        h_now = prev_state.x;
        float h_prev = prev_state.y;

        // 5-point Laplacian with Neumann reflection from shared 6x6 tile cache!
        float inv512 = 1.0 / 512.0;
        float hL = ripple_prev.sample(rip_smp, uv + float2(-inv512, 0.0), level(0.0)).x;
        float hR = ripple_prev.sample(rip_smp, uv + float2( inv512, 0.0), level(0.0)).x;
        float hD = ripple_prev.sample(rip_smp, uv + float2(0.0, -inv512), level(0.0)).x;
        float hU = ripple_prev.sample(rip_smp, uv + float2(0.0,  inv512), level(0.0)).x;

        if ((gid.x & 3u) == 0u && s_dyn[sidx - 1u].x <= 0.015) hL = h_now;
        if ((gid.x & 3u) == 3u && s_dyn[sidx + 1u].x <= 0.015) hR = h_now;
        if ((gid.y & 3u) == 0u && s_dyn[sidx - 6u].x <= 0.015) hD = h_now;
        if ((gid.y & 3u) == 3u && s_dyn[sidx + 6u].x <= 0.015) hU = h_now;

        float lap = hL + hR + hD + hU - 4.0 * h_now;
        h_next = 2.0 * h_now - h_prev + 0.19 * lap;
    }
    float edge_d = min(min(float(gid.x), float(511u - gid.x)), min(float(gid.y), float(511u - gid.y)));
    float sponge = smoothstep(0.0, 24.0, edge_d);
    float damp = mix(0.84, 0.984, sponge);
    h_next *= damp;

    // Stamp wakes, splashes, waterfall impacts, and swash pulses.
    uint n_imp = min(uint(max(u.params.w, 0.0) + 0.5), 256u);
    for (uint i = 0u; i < n_imp; i++) {
        GpuImpulse imp = impulses[i];
        float2 dv = world_xz - imp.pos_rad_str.xy;
        float rad = max(imp.pos_rad_str.z, 0.25);
        float d2 = dot(dv, dv);
        if (d2 < rad * rad * 4.0) {
            float r = sqrt(d2) / rad;
            float g_w = exp(-r * r * 1.8);
            if (imp.dir_kind.z < 0.5) {
                float ahead = dot(dv, imp.dir_kind.xy) / rad;
                h_next += imp.pos_rad_str.w * ahead * g_w;
            } else {
                h_next += imp.pos_rad_str.w * cos(r * 2.4) * g_w;
            }
        }
    }

    // Procedural GPU raindrops when overcast/raining (on open-sky water only).
    if (u.params.y > 0.01 && (fl_fg & 8u) == 0u) {
        float t_bucket = round(u.params.z * 60.0);
        float rn = hash21(floor(world_xz * 2.0) + float2(t_bucket * 3.17, t_bucket * 7.31));
        if (rn > 1.0 - 0.0028 * u.params.y) {
            h_next -= 0.045 * u.params.y;
        }
    }

    h_next = clamp(h_next, -0.18, 0.18);
    ripple_out.write(float4(h_next, h_now, 0.0, 0.0), gid);
}

// Compute 3: 512x512 GPU Advected Secondary Fields (R=foam, G=sediment/turb, B=wet-bank sat, A=tint)
// using 6x6 shared-memory 1 m water tile cache (16x-30x fewer global texture fetches!).
// @local_size(16, 16, 1)
// @format(sec_out, rgba16f)
kernel void cs_secondary_advect(
    texture2d<float> sec_prev    [[texture(0)]], sampler sec_smp [[sampler(0)]],
    texture2d<float> water_floor [[texture(1)]], sampler wf_smp  [[sampler(1)]],
    texture2d<float> water_dyn   [[texture(2)]], sampler wd_smp  [[sampler(2)]],
    texture2d<uint>  water_flags [[texture(3)]], sampler wfl_smp [[sampler(3)]],
    texture2d<float> ripple_cur  [[texture(4)]], sampler rip_smp [[sampler(4)]],
    texture2d<float, access::write> sec_out [[texture(5)]],
    constant RippleU &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]],
    uint3 wgid [[threadgroup_position_in_grid]],
    uint2 lid [[thread_position_in_threadgroup]],
    uint  lidx [[thread_index_in_threadgroup]]
) {
    threadgroup float4 s_dyn[36];
    threadgroup uint   s_fl[36];

    if (lidx < 36u) {
        uint sx = lidx % 6u;
        uint sy = lidx / 6u;
        int2 c = (int2(u.eye_mod.xy) + int2(wgid.xy * 4u) + int2(int(sx) - 1, int(sy) - 1)) & 1023;
        uint2 tc = uint2(c);
        float fl = water_floor.read(tc).r;
        float4 dn = water_dyn.read(tc);
        uint fg = water_flags.read(tc).r;
        s_dyn[lidx] = dn;
        s_fl[lidx] = fg | (fl < 5e5 ? 0x100u : 0u);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (gid.x >= 512u || gid.y >= 512u) return;
    uint sidx = (1u + (lid.y >> 2u)) * 6u + (1u + (lid.x >> 2u));
    float4 dyn = s_dyn[sidx];
    uint fl_fg = s_fl[sidx];
    if ((fl_fg & 0x100u) == 0u) {
        sec_out.write(float4(0.0), gid);
        return;
    }

    float dt = clamp(u.params.x, 0.0, 0.05);
    if (dyn.x > 0.015) {
        float2 back_uv = (float2(gid) + 0.5 + u.origin_shift.zw - dyn.yz * (dt * 4.0)) / 512.0;
        float4 adv = (back_uv.x > 0.002 && back_uv.x < 0.998 && back_uv.y > 0.002 && back_uv.y < 0.998)
            ? sec_prev.sample(sec_smp, back_uv, level(0.0)) : float4(0.0);
        float2 ft = unpack_foam_turb(dyn.w);
        float rip_e = u.params.w >= 0.0 ? abs(ripple_cur.sample(rip_smp, (float2(gid) + 0.5) / 512.0, level(0.0)).x) : 0.0;
        float spd = length(dyn.yz);
        float open_f = (fl_fg & 8u) == 0u ? 1.0 : 0.35;
        float foam = max(adv.r * exp(-dt * 0.35), ft.x);
        foam = saturate(foam + (rip_e * 1.8 * open_f + smoothstep(1.8, 4.0, spd) * 0.45) * dt);
        float turb = saturate(max(adv.g * exp(-dt * 0.12), ft.y) + smoothstep(2.0, 5.0, spd) * 0.12 * dt);
        float tint = saturate(mix(adv.a, turb * 0.6 + foam * 0.4, dt * 0.5));
        sec_out.write(float4(foam, turb, 1.0, tint), gid);
    } else {
        float2 shift_uv = (float2(gid) + 0.5 + u.origin_shift.zw) / 512.0;
        float prev_wet = (shift_uv.x > 0.002 && shift_uv.x < 0.998 && shift_uv.y > 0.002 && shift_uv.y < 0.998)
            ? sec_prev.sample(sec_smp, shift_uv, level(0.0)).b : 0.0;
        float wet = prev_wet * exp(-dt * 0.055);
        // Capillary splash from shared 6x6 cache (0 global reads!)
        bool near_wet = s_dyn[sidx + 1u].x > 0.02 ||
                        s_dyn[sidx - 1u].x > 0.02 ||
                        s_dyn[sidx + 6u].x > 0.02 ||
                        s_dyn[sidx - 6u].x > 0.02;
        if (near_wet) wet = max(wet, 0.75);
        sec_out.write(float4(0.0, 0.0, saturate(wet), 0.0), gid);
    }
}

// Compute 4: 16K GPU Ballistic Waterfall Spray & Rising Plunge Mist Particles (RW SSBO).
// @local_size(64, 1, 1)
kernel void cs_spray_particles(
    texture2d<float> water_floor [[texture(0)]], sampler wf_smp [[sampler(0)]],
    texture2d<float> water_dyn   [[texture(1)]], sampler wd_smp [[sampler(1)]],
    constant SprayU &u [[buffer(0)]],
    device const GpuSprayEmitter *emitters [[buffer(1)]],
    device GpuParticle *particles [[buffer(2)]],
    uint id [[thread_position_in_grid]]
) {
    if (id >= u.counts.x) return;
    GpuParticle pt = particles[id];
    float dt = clamp(u.origin_dt.w, 0.0, 0.05);

    if (id >= u.counts.w || pt.pos_life.w <= 0.0) {
        if (u.counts.y == 0u) {
            pt.pos_life.w = 0.0;
            particles[id] = pt;
            return;
        }
        uint em_idx = id % u.counts.y;
        GpuSprayEmitter em = emitters[em_idx];
        float q_s = em.dir_speed.w;
        float h = max(em.land_h.w, 2.5);
        float h_scale = smoothstep(2.5, 22.0, h);
        // A stable subset lives at each discharge. Rerolling this each tick
        // eventually filled the entire pool even for a trickle.
        float r0 = hash21(float2(float(id & 1023u), float(id >> 10u) + 17.3));
        if (q_s < 0.03 || r0 > saturate(q_s * mix(0.28, 0.85, h_scale))) {
            pt.pos_life.w = 0.0;
            particles[id] = pt;
            return;
        }
        float r1 = hash21(float2(float(id) * 0.13 + 3.1, float(u.counts.z) * 1.73));
        float r2 = hash21(float2(float(id) * 0.27 + 7.7, float(u.counts.z) * 2.91));
        float r3 = hash21(float2(float(id) * 0.41 + 11.3, float(u.counts.z) * 4.17));
        float r4 = hash21(float2(float(id) * 0.59 + 19.1, float(u.counts.z) * 5.43));
        float2 dir = em.dir_speed.xy;
        float2 side = float2(-dir.y, dir.x);
        float half_w = max(em.lip_half.w, 0.5);

        // Distribute droplets within each emitter, including multiples of three.
        if (((id / u.counts.y) % 3u) == 0u) {
            // Fine spray droplet shed along the falling sheet edge (ballistic gravity).
            float fall_t = sqrt(2.0 * h / 9.81);
            float t_along = fall_t * r1;
            float side_s = (r2 < 0.5 ? -1.0 : 1.0) * (half_w + 0.15 + 0.45 * r3);
            float2 xz = em.lip_half.xz + dir * (em.dir_speed.z * t_along + 0.35 * r4) + side * side_s;
            float y = em.lip_half.y - 4.905 * t_along * t_along;
            pt.pos_life = float4(xz.x, y, xz.y, 0.45 + 0.65 * r4);
            pt.vel_size = float4(dir.x * em.dir_speed.z + (r3 - 0.5) * 1.4, -9.81 * t_along + 0.8 * r2, dir.y * em.dir_speed.z + (r4 - 0.5) * 1.4, -(0.05 + 0.07 * r2));
        } else {
            // Rising billowy plunge-pool mist puff + thrown impact spray (scaled smoothly with drop height h).
            float ang = TAU_F * r1;
            float spread = (0.45 + 0.065 * h) * (0.3 + 0.7 * r2);
            float2 rad_d = float2(cos(ang), sin(ang));
            float2 xz = em.land_h.xz + side * ((2.0 * r3 - 1.0) * half_w) + rad_d * spread;
            float y = em.land_h.y + 0.15 + 0.5 * r4;
            float up_v = (0.9 + 1.9 * r2) * mix(0.45, 1.9, h_scale);
            float2 h_v = rad_d * (0.5 + 1.2 * r3) + dir * 0.65 + u.wind_time.xy * 0.35;
            float life = mix(0.8, 1.5, h_scale) + mix(0.7, 2.0, h_scale) * r4;
            float sz = (0.40 + 0.65 * r3) * mix(0.42, 2.0, h_scale);
            // Stagger initial ages to avoid a single puff when a fall enters view.
            float age = id >= u.counts.w ? life * hash21(float2(float(id), 7.1)) : 0.0;
            float2 wind = u.wind_time.xy * 0.45;
            float2 drift = h_v - wind;
            float drag = exp(-0.85 * age);
            float rise = exp(-0.65 * age);
            xz += wind * age + drift * ((1.0 - drag) / 0.85);
            y += 0.55 * age + (up_v - 0.55) * ((1.0 - rise) / 0.65);
            h_v = wind + drift * drag;
            up_v = mix(0.55, up_v, rise);
            pt.pos_life = float4(xz.x, y, xz.y, life - age);
            pt.vel_size = float4(h_v.x, up_v, h_v.y, sz);
        }
    } else if (dt > 0.0) {
        bool is_spray = pt.vel_size.w < 0.0;
        if (is_spray) {
            pt.vel_size.y -= 9.81 * dt;
            pt.vel_size.xz += (u.wind_time.xy - pt.vel_size.xz) * (0.35 * dt);
        } else {
            // Buoyant billowy mist drag + island wind drift.
            pt.vel_size.y += (0.55 - pt.vel_size.y) * (0.65 * dt);
            pt.vel_size.xz += (u.wind_time.xy * 0.45 - pt.vel_size.xz) * (0.85 * dt);
        }
        pt.pos_life.xyz += pt.vel_size.xyz * dt;
        pt.pos_life.w -= dt;
        // Terminate spray droplets once they strike the water surface or ground bed.
        int2 cell = int2(floor(u.origin_dt.xy + pt.pos_life.xz)) & 1023;
        float fl = water_floor.read(uint2(cell)).r;
        float wd = water_dyn.read(uint2(cell)).x;
        if (is_spray && fl < 5e5 && pt.pos_life.y < fl + wd - 0.15) {
            pt.pos_life.w = 0.0;
        }
    }

    particles[id] = pt;
}
