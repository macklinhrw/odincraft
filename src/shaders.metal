#include <metal_stdlib>
using namespace metal;

// Every position in here is relative to the camera, so precision does not depend on where
// in the world the player stands.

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
    float4 sky_zenith;   // xyz: zenith colour, w: daylight(sun)
    float4 sky_horizon;  // xyz: horizon colour, w: dusk factor
    float4 sky_misc;     // x: haze scale, y: cloud threshold level, z: 0.6 * cover, w: 1 when clouds can exist
};

struct Draw { float4 origin; };   // xyz: chunk origin, w: cell size in metres

constant float SHADOW_RES = 2048.0;
constant float LEAF_FAR = 72.0;   // as in render.odin
constant float DARK = 150.0;      // metres under the sea past which the ground is black (fs_terrain); as in render.odin
constant float EARTH = 7.4e6;     // metres: the Earth's radius lengthened for ordinary refraction, the surveyors' figure; as in render.odin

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
    float t = 0.0011 * rel.y;
    float through = abs(t) < 0.05 ? (1.0 - t * (0.5 - t * (0.16666667 - t * 0.04166667))) : (1.0 - exp(-t)) / t;
    float local_air = 1.0 + 1.15 / (1.0 + dist / 2400.0);
    return 1.0 - exp(f.sky_misc.x * log(1.0 + dist / CLEAR) * through * local_air);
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
    float more = fine > 0.0 ? 0.125 * fine : 0.0;   // the most the fine octaves can add
    bool deck_only = rise <= -30.0;
    if (deck_only) {
        if (need >= f.weather.z || 0.875 + more <= level) return 0.0;
        if (need > 0.0 && f.weather.z * smoothstep(0.0, 0.35, 0.875 + more - level) <= need) return 0.0;
    } else if (need > 0.0) {
        float cap_hi = saturate((rise + 30.0) / 60.0) * (rise + 150.0) * (1.375 + more);
        if (need >= max(f.weather.z, cap_hi)) return 0.0;
    }
    float n = 0.5 * vnoise(q);
    if (deck_only && (n + 0.375 + more <= level || (need > 0.0 && f.weather.z * smoothstep(0.0, 0.35, n + 0.375 + more - level) <= need))) return 0.0;
    n += 0.25 * vnoise(q * 2.03 + 7.1);
    if (deck_only && (n + 0.125 + more <= level || (need > 0.0 && f.weather.z * smoothstep(0.0, 0.35, n + 0.125 + more - level) <= need))) return 0.0;
    n += (fine > 0.0 ? fine * (0.15 * vnoise(q * 4.1 + 3.7) + 0.1 * vnoise(q * 8.3 + 1.3) - 0.125) : 0.0) + 0.125;
    return max(f.weather.z * smoothstep(0.0, 0.35, n - level), saturate((rise + 30.0) / 60.0) * (rise + 150.0) * (0.5 + n));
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
    float up = max(f.weather.y + 100.0 - f.cam.y - rel.y, 0.0) / max(f.sun.y, 0.05);
    return 1.0 - 0.85 * smoothstep(0.0, 60.0, cloud_top_2d(rel.xz + f.sun.xz * up, f, cmap, smp));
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
    return t0 > 60000.0 ? float2(0.0) : float2(t0, min(t1, t0 + 20000.0));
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

// What lies at `rel`, seen through the haze and the clouds between it and the camera. What lies
// beyond the whole cloud layer reads the layer from `seen`; only what stands inside the layer has
// its own cloud counted.
static float3 apply_fog_d(float3 col, float3 rel, float dist, float2 pixel, constant Frame &f, texture2d<float> lifted, sampler smp, texture2d<float> seen) {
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
        c = clouds_span(rd, dist, 16, hash21(pixel + 17.0), span, f, lifted, smp);
    }
    return col * c.w + c.rgb;
}

static float3 apply_fog(float3 col, float3 rel, float2 pixel, constant Frame &f, texture2d<float> lifted, sampler smp, texture2d<float> seen) {
    return apply_fog_d(col, rel, length(rel), pixel, f, lifted, smp, seen);
}

// Tone map, encode for the display and break up banding.
static float4 finish(float3 c, float2 pixel, float alpha) {
    c = saturate((c * (2.51 * c + 0.03)) / (c * (2.43 * c + 0.59) + 0.14));   // filmic curve (Narkowicz ACES fit)
    c = pow(c, float3(1.0 / 2.2));
    c += (hash21(pixel) - 0.5) / 255.0;
    return float4(c, alpha);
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
    float4 rel_ao;          // xyz: rel, w: mix(0.5, 1.0, ao)
    uint2  flat_u [[flat]]; // x: info | mat<<8 | mark<<24 | lighting<<27, y: packed_slope | growth<<16 | cell_u<<21
    float  clip [[clip_distance]];
};

struct TerrainV_NoCut {
    float4 position [[position]];
    float4 rel_ao;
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
    float3 rel = org + c.pos;
    Cut k = cut_corner(q, rel.y, org.y, float(cell_u), f.cut);
    rel.y = k.y;
    uint mark = k.mark;
    uint mat = uint(mark == 2u ? q.m.y : q.m.x);
    uint lighting = cell_u == 1u ? (uint(q.b.z) >> 8u) & 31u : 0u;
    uint growth = cell_u == 1u ? (uint(q.m.y) & 31u) : 0u;
    uint slope_bits = mark == 1u ? 0u : uint(q.b.w);
    TerrainV o;
    o.position = drawn(rel, f);
    o.rel_ao = float4(rel, mix(0.5, 1.0, c.ao));
    o.flat_u = uint2((uint(q.b.z) & 255u) | (mat << 8u) | (mark << 24u) | (lighting << 27u),
                     slope_bits | (growth << 16u) | (cell_u << 21u));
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
    float3 rel = org + face_pos(p0, info & 7u, float(c & 1u) * a_w, float(c >> 1u) * b_x);
    uint cell_u = uint(co.w);
    uint lighting = cell_u == 1u ? (info >> 8u) & 31u : 0u;
    uint growth = cell_u == 1u ? ((w4 >> 16u) & 31u) : 0u;
    float ao = float((ao_bits >> (4u * c)) & 15u) * (1.0 / 15.0);
    TerrainV_NoCut o;
    o.position = drawn(rel, f);
    o.rel_ao = float4(rel, mix(0.5, 1.0, ao));
    o.flat_u = uint2((info & 255u) | (mat << 8u) | (lighting << 27u),
                     slope_bits | (growth << 16u) | (cell_u << 21u));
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
    float3 rel = org + quad_pos_flip(float3(q.a.xyz), float(q.a.w), float(q.b.x), info, corner);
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
    float3 rel = org + quad_pos_flip(float3(q.a.xyz), float(q.a.w), float(q.b.x), uint(q.b.z), corner);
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
    float3 rel = org + quad_pos_flip(p0, a_w, b_x, w3 & 0xFFFFu, corner);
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

fragment float4 fs_terrain(TerrainV_NoCut in [[stage_in]], constant Frame &f [[buffer(0)]],
                           depth2d_array<float> shadow_map [[texture(0)]], sampler shadow_smp [[sampler(0)]],
                           texture2d_array<float> blocks [[texture(1)]], sampler block_smp [[sampler(1)]],
                           texture2d<float> lifted [[texture(2)]], sampler smp [[sampler(2)]], texture2d<float> seen [[texture(3)]],
                           texture2d<float> cmap [[texture(4)]]) {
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
    if (f.cam.w - world.y > DARK) return finish(apply_fog_d(float3(0.0), rel, dist, in.position.xy, f, lifted, smp, seen), in.position.xy, 1.0);

    uint cell_u = aux >> 21u;
    float cell = float(cell_u);
    float inv_cell = 1.0 / cell;
    bool is_near = cell_u == 1u;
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
                dx = turn_tile(dx, quarter);
                dy = turn_tile(dy, quarter);
            }
            albedo = blocks.sample(block_smp, uv, layer, gradient2d(dx, dy)).rgb;
        }
        float patches = vnoise(inside.xz * (1.0 / 41.0)) * 0.6 + vnoise(inside.xz * (1.0 / 11.0)) * 0.4;
        float bfade = saturate(1.0 - dist * (inv_cell * 0.005));
        bool is_decid = mat == uint(f.cut.z) || mat == uint(f.cut.w);
        float block = (bfade > 0.0 || is_decid) ? hash21(floor(inside.xz * inv_cell) + floor(inside.y * inv_cell) * 31.0) : 0.5;
        albedo *= 1.0 + (patches - 0.5) * 0.24 + (block - 0.5) * 0.10 * bfade;
        // Deciduous crowns turn in patches. The clock changes colour, never occupancy.
        if (is_decid) {
            bool birch = mat == uint(f.cut.z);
            float day = f.screen.w + (patches - 0.5) * 32.0 + (block - 0.5) * 6.0;
            float green = smoothstep(65.0, 111.0, day) * (1.0 - smoothstep(253.0, 296.0, day));
            float gold = smoothstep(252.0, 279.0, day) * (1.0 - smoothstep(296.0, 331.0, day));
            float3 late = mix(float3(0.57, 0.42, 0.23), birch ? float3(1.62, 1.03, 0.15) : float3(0.94, 0.81, 0.26), gold);
            albedo = mix(albedo.g * late, albedo, green);
        }
        uint growth = (aux >> 16u) & 31u;
        if (growth != 0u) {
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

    uint slope_bits = aux & 0xFFFFu;
    float3 soft = N;
    if (slope_bits != 0u) {
        float2 g = (float2(slope_bits & 255u, slope_bits >> 8u) - 128.0) * (1.0 / 127.0);
        soft = normalize(N + float3(g.x, sqrt(max(1.0 - dot(g, g), 0.0)), g.y));
    }
    float3 sun = f.sun.xyz;
    float ndl = saturate(dot(soft, sun));
    bool turned = dot(N, sun) <= 0.0;
    float3 probe = turned ? rel + soft * (1.5 * cell) : rel;
    float shade = cloud_shade(rel, f, cmap, smp);
    bool through = (lighting & 1u) != 0u && turned && dist < LEAF_FAR;
    if (through) {
        ndl = 0.26 * saturate(-dot(N, sun)) * (1.0 - smoothstep(32.0, LEAF_FAR, dist));
        probe = rel + sun * 1.35;
    }
    float lit = ndl > 0.0 ? shadow_at(probe, through ? sun : turned ? soft : N, f, shadow_map, shadow_smp, false, false) * shade : 0.0;
    float ao = in.rel_ao.w;
    // The mesher measures the sky in the air beside this face. Under
    // rock the ground outside contributes less bounce than the stone
    // around us. Keep the direction of openings and the time of day.
    float shelter = float((info >> 4u) & 15u) * (1.0 / 15.0);
    float sky = open_sky(1.0 - shelter, lighting >> 2u, rel, f);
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
    float3 col = albedo * (f.sunlight.xyz * ndl * lit * mix(1.0, ao, 0.45) * (is_near ? 1.0 : sky) + ambient * ao * mix(0.7, 1.0, shade));

    if ((lighting & 2u) != 0u && dist < 120.0) {
        float damp = 1.0 - smoothstep(60.0, 120.0, dist);
        float sdot = saturate(dot(reflect(rel / max(dist, 1e-4), N), sun));
        float g3 = sdot * sdot * sdot;
        float g6 = g3 * g3;
        float g12 = g6 * g6;
        float gloss = g12 * g12;
        col = col * (1.0 - 0.16 * damp) + f.sunlight.xyz * (0.12 * damp * gloss * lit * saturate(dot(N, sun)));
    }

    float depth = f.cam.w - world.y;
    if (depth > 0.0) col *= exp(-depth * float3(0.30, 0.11, 0.08));

    if (is_near) {
        col = outlined(col, rel, N, f.target, float3(1.0), f.target.w > 1.5 ? float3(2.2, 2.0, 1.2) : float3(0.0), 0.0);
        col = outlined(col, rel, N, f.mark, f.mark_size.xyz, float3(1.9, 1.2, 0.25), 0.12);
    }

    return finish(apply_fog_d(col, rel, dist, in.position.xy, f, lifted, smp, seen), in.position.xy, 1.0);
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
        ndl = 0.26 * saturate(-dot(N, sun)) * (1.0 - smoothstep(32.0, LEAF_FAR, dist));
        probe = rel + sun * 1.35;
    }
    float lit = ndl > 0.0 && outside ? shadow_at(probe, through ? sun : turned ? soft : N, f, shadow_map, shadow_smp, false, true) * shade : 0.0;
    float ao = in.rel_ao.w;
    float sky = 1.0 - float((info >> 4u) & 15u) * (1.0 / 15.0);
    sky = open_sky(sky, lighting >> 2u, rel, f);
    float3 col = albedo * (f.sunlight.xyz * ndl * lit * mix(1.0, ao, 0.45) + sky_ambient(soft, f) * ao * sky * mix(0.7, 1.0, shade));

    col = outlined(col, rel, N, f.target, float3(1.0), f.target.w > 1.5 ? float3(2.2, 2.0, 1.2) : float3(0.0), 0.0);
    col = outlined(col, rel, N, f.mark, f.mark_size.xyz, float3(1.9, 1.2, 0.25), 0.12);
    return finish(apply_fog_d(col, rel, dist, in.position.xy, f, lifted, smp, seen), in.position.xy, cut);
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
    return finish(apply_fog(col, rel, in.position.xy, f, lifted, smp, seen), in.position.xy, a);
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
                       texture2d<float> lifted [[texture(1)]], sampler smp [[sampler(1)]], texture2d<float> seen [[texture(2)]],
                       texture2d<float> cmap [[texture(3)]]) {
    float3 N = normalize(cross(dfdx(in.rel), dfdy(in.rel)));
    if (dot(N, in.rel) > 0.0) N = -N;
    float3 albedo = in.local.y >= max(abs(in.local.x), abs(in.local.z)) ? in.upper : in.under;   // the back, and the flanks and belly
    float3 sun = f.sun.xyz;
    float ndl = saturate(dot(N, sun));
    float shade = cloud_shade(in.rel, f, cmap, smp);
    float lit = ndl > 0.0 ? shadow_at(in.rel, N, f, shadow_map, shadow_smp, false, false) * shade : 0.0;
    float3 col = albedo * (f.sunlight.xyz * ndl * lit + sky_ambient(N, f) * mix(0.7, 1.0, shade));
    col *= exp(-in.wet * float3(0.30, 0.11, 0.08));   // light lost on the way down through water
    return finish(apply_fog(col, in.rel, in.position.xy, f, lifted, smp, seen), in.position.xy, 1.0);
}

// ---- sky, water, present ------------------------------------------------------------------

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
    if (f.focus.w > 0.5 || f.sky_misc.w < 0.5) return finish(col, in.position.xy, 1.0);
    float4 c = clouds_seen(in.position.xy, f, seen, smp);
    return finish(col * c.w + c.rgb, in.position.xy, 1.0);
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

struct WaterV {
    float4 position [[position]];
    float3 rel;
    float2 river;   // x: -1 to 1 across a river ribbon, y: 1 for river water down to 0 for the sea
    float2 flow;    // metres a second, where the water is simulated
    float3 kind;    // x: -1 sea or lake, 0 river, 1 local, y: 0..1 churn, 2..3 impact foam, 4+ discharge per metre, z: depth or lip half-width
    float roof;     // the share of it under a roof of rock
    float clip [[clip_distance]];
};

struct WaterF {
    float4 position [[position]];
    float3 rel;
    float2 river;
    float2 flow;
    float3 kind;
    float roof;
};

// The sea beyond the simulated water: a sheet at sea level round the eye, as a grid of SEA_GRID
// squared quads (one an instance) that widen with distance, so it bends with the world out to past
// the horizon.
constant uint SEA_GRID = 64;   // as in render.odin
vertex WaterV vs_water(uint vid [[vertex_id]], uint cell [[instance_id]], constant Frame &f [[buffer(0)]]) {
    float reach = max(80000.0, 1.3 * sqrt(2.0 * EARTH * max(f.cam.y - f.cam.w, 1.0)));
    float2 u = float2(cell % SEA_GRID + (vid & 1u), cell / SEA_GRID + (vid >> 1u)) / float(SEA_GRID) * 2.0 - 1.0;
    float2 c = sign(u) * u * u * reach;
    WaterV o;
    o.rel = float3(c.x, f.cam.w - f.cam.y, c.y);
    o.river = float2(0.0);
    o.flow = float2(0.0);
    o.kind = float3(-1.0, 0.0, 10.0);
    o.roof = 0.0;
    o.position = drawn(o.rel, f);
    o.clip = f.cut.x - o.rel.y + 0.002;
    return o;
}

// Rivers beyond the simulated water: a strip of positions relative to the region's middle,
// with where each lies across the channel.
struct RiverIn { float4 p [[attribute(0)]]; };

vertex WaterV vs_river(RiverIn in [[stage_in]], constant Frame &f [[buffer(0)]], constant Draw &d [[buffer(1)]]) {
    WaterV o;
    o.rel = in.p.xyz + d.origin.xyz;
    bool lake = in.p.w >= 2.0;   // a lake carries 2 + depth in place of the channel coordinate
    o.river = float2(lake ? 0.0 : in.p.w, smoothstep(0.0, 1.2, in.p.y - f.cam.w));   // near sea level a river takes on the sea's look
    o.flow = float2(0.0);
    o.kind = float3(lake ? -1.0 : 0.0, 0.0, lake ? in.p.w - 2.0 : 1.5);
    o.roof = 0.0;
    o.position = drawn(o.rel, f);
    o.clip = f.cut.x - o.rel.y + 0.002;
    return o;
}

// Simulated water: one quad for each instance, as built in water.odin.
struct PoolIn {
    float3 p0 [[attribute(0)]];
    float3 p1 [[attribute(1)]];
    float3 p2 [[attribute(2)]];
    float3 p3 [[attribute(3)]];
    float4 m0 [[attribute(4)]];   // at each corner: flow x, flow z, depth, falling
    float4 m1 [[attribute(5)]];
    float4 m2 [[attribute(6)]];
    float4 m3 [[attribute(7)]];
};

vertex WaterV vs_pool(PoolIn in [[stage_in]], uint vid [[vertex_id]], uint iid [[instance_id]],
                      constant Frame &f [[buffer(0)]], const device int4 *origins [[buffer(1)]]) {
    int4 co = origins[iid >> 5u];
    float3 org = float3(co.xyz - f.eye_i.xyz) - f.eye_f.xyz;
    float3 p = vid == 0u ? in.p0 : vid == 1u ? in.p1 : vid == 2u ? in.p2 : in.p3;
    float4 m = vid == 0u ? in.m0 : vid == 1u ? in.m1 : vid == 2u ? in.m2 : in.m3;
    WaterV o;
    o.rel = p + org;
    o.river = float2(0.0, smoothstep(0.0, 1.2, p.y - f.cam.w));
    o.flow = m.xy;
    float quarters = max(floor(m.w * 0.5), 0.0);   // water.odin packs the share under a roof in whole twos over the falling
    if (m.w < 0.0) m.w = -m.w;   // a fall's own water (falls_make, rivers.odin) is under no roof, and says what it is below zero
    o.kind = float3(1.0, m.w - 2.0 * quarters, m.z);
    o.roof = quarters * 0.25;
    o.position = drawn(o.rel, f);
    o.clip = f.cut.x - o.rel.y + 0.002;
    return o;
}

// Slope of a field of small ripples at a point.
static float2 ripples(float2 p) {
    float e = 0.12;
    return float2(vnoise(p + float2(e, 0.0)) - vnoise(p - float2(e, 0.0)),
                  vnoise(p + float2(0.0, e)) - vnoise(p - float2(0.0, e))) / (2.0 * e);
}

static float4 water_shade(WaterF in, constant Frame &f, texture2d<float> lifted, sampler smp, texture2d<float> seen,
                          depth2d_array<float> shadow_map, sampler shadow_smp, texture2d<float> cmap) {
    float dist = length(in.rel);
    float3 rd = in.rel / max(dist, 1e-4);
    float2 w = in.rel.xz + f.cam.xz;
    float t = f.sun.w;

    float cloud = cloud_shade(in.rel, f, cmap, smp);
    float direct = shadow_at(in.rel, float3(0, 1, 0), f, shadow_map, shadow_smp, true, true);
    float shade = cloud * direct;

    // A sheet carries position across the lip, seconds since leaving it,
    // lip half-width and discharge per metre. Sample the instant a parcel
    // left, so the strands accelerate with the falling sheet and spray.
    if (in.kind.y > 3.5) {
        float age = in.flow.y, left = t - age;
        float u = in.flow.x * in.kind.z;
        float seed = in.kind.z * 43.3;
        float broken = smoothstep(0.2, 2.7, age);
        float swell = vnoise(float2(u * 2.9 + seed, left * 2.7));
        u += 0.085 * (swell - 0.5) * (1.0 + broken);
        float feeds = vnoise(float2(u * 2.8 + seed, left * 0.43));
        float strands = vnoise(float2(u * 13.0, left * 6.6 + seed));
        float fine = mix(vnoise(float2(u * 28.0 + seed, left * 17.1)), 0.5, smoothstep(0.012, 0.045, fwidth(u)));
        float body = feeds * 0.38 + swell * 0.22 + strands * 0.25 + fine * 0.15;
        body += 0.10 * smoothstep(0.004, 0.03, in.kind.y - 4.0);
        float edge = 1.0 - smoothstep(0.76, 1.03, abs(in.flow.x) + 0.2 * (swell - 0.5));
        float air = smoothstep(-0.05, 0.57, age);
        float opacity = edge * mix(0.55, smoothstep(0.22 + 0.16 * broken, 0.69, body), air);
        float3 sky = f.skylight.xyz;
        float3 white = float3(0.71, 0.79, 0.83) * (f.sunlight.xyz * 0.23 * shade + mix(sky, float3(dot(sky, float3(0.333))), 0.6));
        float3 fresh = 0.13 * white + float3(0.018, 0.060, 0.059) * f.sky_zenith.w;
        float3 col = mix(fresh, white, saturate(air * 0.69 + (body - 0.24) * 0.55));
        return finish(apply_fog(col, in.rel, in.position.xy, f, lifted, smp, seen), in.position.xy, opacity);
    }

    // Still water: a few crossing ripples.
    float2 slope = float2(0.0);
    slope += float2(0.8, 0.6) * cos(dot(w, float2(0.8, 0.6)) * 0.9 + t * 1.3) * 0.030;
    slope += float2(-0.5, 0.86) * cos(dot(w, float2(-0.5, 0.86)) * 1.7 - t * 1.9) * 0.022;
    slope += float2(0.2, -0.98) * cos(dot(w, float2(0.2, -0.98)) * 3.1 + t * 2.6) * 0.014;

    // Only evaluate moving-water noise when water is actually flowing or churning.
    float speed = length(in.flow);
    float running = saturate(speed);
    float carried = 0.0;
    if (running > 0.001 || in.kind.y > 0.001) {
        float2 turn = float2(fract(t / 1.8), fract(t / 1.8 + 0.5));
        float2 weight = 1.0 - abs(2.0 * turn - 1.0);
        float2 q0 = w - in.flow * (turn.x - 0.5) * 1.8;
        float2 q1 = w - in.flow * (turn.y - 0.5) * 1.8 + 37.0;
        if (running > 0.001) slope += (ripples(q0 * 1.9) * weight.x + ripples(q1 * 1.9) * weight.y) * 0.16 * running;
        carried = vnoise(q0 * 2.3) * weight.x + vnoise(q1 * 2.3) * weight.y;
    }

    slope /= 1.0 + dist * 0.03;   // flatter with distance, so it never shimmers
    float3 N = normalize(float3(-slope.x, 1.0, -slope.y));
    if (rd.y > 0.0) N = -N;   // seen from below

    float3 sun = f.sun.xyz;
    float3 r = reflect(rd, N);
    float rough = 0.08 * smoothstep(2000.0, 8000.0, dist) * (1.0 - in.river.y);
    float f1 = 1.0 - max(saturate(dot(-rd, N)), rough);
    float f2 = f1 * f1;
    float fresnel = 0.02 + 0.98 * (f2 * f2 * f1);
    float3 body = mix(float3(0.010, 0.045, 0.060), float3(0.022, 0.070, 0.058), in.river.y);
    float3 mirrored = sky_color(float3(r.x, max(abs(r.y), 2.0 * rough), r.z), f) * (1.0 - 0.35 * in.river.y);
    if (f.sky_misc.w >= 0.5) {
        float above = (f.weather.y - f.cam.y - in.rel.y) / max(abs(r.y), 0.02);
        if (above > 0.0) {
            float ctop = cloud_top_2d(in.rel.xz + r.xz * above, f, cmap, smp);
            if (ctop > 0.0) mirrored = mix(mirrored, f.skylight.xyz * 0.9 + f.sunlight.xyz * 0.3,
                                           0.7 * smoothstep(0.0, 200.0, ctop) * (1.0 - haze_d(r * above, above, f)));
        }
    }
    mirrored *= 1.0 - 0.9 * in.roof;
    float3 col = mix(body * (0.15 + 0.85 * f.sky_zenith.w) * (0.5 + 0.5 * cloud * mix(1.0, direct, f.sunlight.x / 1.7)) * (1.0 - 0.7 * in.roof), mirrored, fresnel);
    float rsun = saturate(dot(r, sun));
    if (rsun > 0.9) col += f.sunlight.xyz * 2.5 * shade * pow(rsun, 600.0) * (1.0 - in.roof);
    float alpha = mix(mix(0.80, 0.62, in.river.y), 1.0, max(fresnel, smoothstep(8000.0, 16000.0, dist) * (1.0 - in.river.y)));
    alpha = mix(alpha, 0.96, in.river.y * smoothstep(1.5, 7.0, in.kind.z));
    alpha *= 1.0 - 0.8 * in.river.y * smoothstep(0.35, 0.85, abs(in.river.x));
    alpha *= 0.25 + 0.75 * smoothstep(0.0, 0.35, in.kind.z);

    if (in.kind.y > 1.5) {
        float a = smoothstep(0.2, 0.5, carried - 0.6 + 0.8 * (in.kind.y - 2.0)) * (in.kind.y - 2.0);
        float3 sky = f.skylight.xyz;
        float3 white = float3(0.86, 0.89, 0.91) * (f.sunlight.xyz * 0.35 * shade + mix(sky, float3(dot(sky, float3(0.333))), 0.6));
        return finish(apply_fog(white * (0.75 + 0.35 * carried), in.rel, in.position.xy, f, lifted, smp, seen), in.position.xy, 0.92 * a);
    }

    if (speed > 1.3 || in.kind.y > 0.001) {
        float3 geometric = normalize(cross(dfdx(in.rel), dfdy(in.rel)));
        float3 whitish = float3(0.55, 0.62, 0.68) * (f.sunlight.xyz * 0.3 * shade + f.skylight.xyz);
        float sheet = smoothstep(0.5, 0.9, 1.0 - abs(geometric.y));
        float streaks = sheet > 0.001 ? vnoise(float2((w.x + w.y) * 7.0, (in.rel.y + f.cam.y) * 0.7 + t * 3.5)) : 0.0;
        float churn = max(smoothstep(1.3, 3.2, speed), in.kind.y);
        float foam = smoothstep(0.0, 0.3, carried - (1.05 - 0.8 * churn));
        float white = mix(foam * 0.85, in.kind.y * 0.6 * smoothstep(0.45, 0.8, streaks), sheet);
        col = mix(col, whitish * (0.75 + 0.35 * carried), white);
        alpha = mix(alpha, 0.9, max(white, 0.8 * sheet * saturate(in.kind.y)));
    }
    return finish(apply_fog_d(col, in.rel, dist, in.position.xy, f, lifted, smp, seen), in.position.xy, alpha);
}

// Simulated water and falls: no mask discard, so hardware Early-Z remains enabled.
fragment float4 fs_pool(WaterF in [[stage_in]], constant Frame &f [[buffer(0)]],
                        texture2d<float> simulated [[texture(0)]],
                        texture2d<float> lifted [[texture(1)]], sampler smp [[sampler(1)]], texture2d<float> seen [[texture(2)]],
                        depth2d_array<float> shadow_map [[texture(3)]], sampler shadow_smp [[sampler(3)]],
                        texture2d<float> cmap [[texture(4)]]) {
    return water_shade(in, f, lifted, smp, seen, shadow_map, shadow_smp, cmap);
}

// Distant ocean sheet: depth_write is disabled, so early_fragment_tests rejects all
// occluded pixels behind terrain before running wave/reflection/fog math, while still
// discarding the inner 512 m patch handled by simulated water.
[[early_fragment_tests]]
fragment float4 fs_sea(WaterF in [[stage_in]], constant Frame &f [[buffer(0)]],
                       texture2d<float> simulated [[texture(0)]],
                       texture2d<float> lifted [[texture(1)]], sampler smp [[sampler(1)]], texture2d<float> seen [[texture(2)]],
                       depth2d_array<float> shadow_map [[texture(3)]], sampler shadow_smp [[sampler(3)]],
                       texture2d<float> cmap [[texture(4)]]) {
    float2 w = in.rel.xz + f.cam.xz;
    float2 fw = fwidth(w);
    float2 df = in.rel.xz - f.focus.xz;
    if (abs(df.x) < 544.0 && abs(df.y) < 544.0) {
        float2 edge = sign(df) * min(fw * 0.5, float2(1.0));
        int2 chunk = int2(floor((w + edge) / 32.0));
        int2 away = chunk - int2(floor((f.cam.xz + f.focus.xz) / 32.0));
        if (all(abs(away) < 16) && simulated.read(uint2(chunk & 31)).r > 0.5) discard_fragment();
    }
    float dist = length(in.rel);
    float3 rd = in.rel / max(dist, 1e-4);
    float t = f.sun.w;

    float cloud = cloud_shade(in.rel, f, cmap, smp);
    float direct = shadow_at(in.rel, float3(0, 1, 0), f, shadow_map, shadow_smp, true, true);
    float shade = cloud * direct;

    float2 slope = float2(0.0);
    slope += float2(0.8, 0.6) * cos(dot(w, float2(0.8, 0.6)) * 0.9 + t * 1.3) * 0.030;
    slope += float2(-0.5, 0.86) * cos(dot(w, float2(-0.5, 0.86)) * 1.7 - t * 1.9) * 0.022;
    slope += float2(0.2, -0.98) * cos(dot(w, float2(0.2, -0.98)) * 3.1 + t * 2.6) * 0.014;
    slope /= 1.0 + dist * 0.03;
    float3 N = normalize(float3(-slope.x, 1.0, -slope.y));
    if (rd.y > 0.0) N = -N;

    float3 sun = f.sun.xyz;
    float3 r = reflect(rd, N);
    float rough = 0.08 * smoothstep(2000.0, 8000.0, dist);
    float f1 = 1.0 - max(saturate(dot(-rd, N)), rough);
    float f2 = f1 * f1;
    float fresnel = 0.02 + 0.98 * (f2 * f2 * f1);
    float3 body = float3(0.010, 0.045, 0.060);
    float3 mirrored = sky_color(float3(r.x, max(abs(r.y), 2.0 * rough), r.z), f);
    if (f.sky_misc.w >= 0.5) {
        float above = (f.weather.y - f.cam.y - in.rel.y) / max(abs(r.y), 0.02);
        if (above > 0.0) {
            float ctop = cloud_top_2d(in.rel.xz + r.xz * above, f, cmap, smp);
            if (ctop > 0.0) mirrored = mix(mirrored, f.skylight.xyz * 0.9 + f.sunlight.xyz * 0.3,
                                           0.7 * smoothstep(0.0, 200.0, ctop) * (1.0 - haze_d(r * above, above, f)));
        }
    }
    float3 col = mix(body * (0.15 + 0.85 * f.sky_zenith.w) * (0.5 + 0.5 * cloud * mix(1.0, direct, f.sunlight.x / 1.7)), mirrored, fresnel);
    float rsun = saturate(dot(r, sun));
    if (rsun > 0.9) col += f.sunlight.xyz * 2.5 * shade * pow(rsun, 600.0);
    float alpha = mix(0.80, 1.0, max(fresnel, smoothstep(8000.0, 16000.0, dist)));
    return finish(apply_fog_d(col, in.rel, dist, in.position.xy, f, lifted, smp, seen), in.position.xy, alpha);
}

fragment float4 fs_water(WaterF in [[stage_in]], constant Frame &f [[buffer(0)]],
                         texture2d<float> simulated [[texture(0)]],
                         texture2d<float> lifted [[texture(1)]], sampler smp [[sampler(1)]], texture2d<float> seen [[texture(2)]],
                         depth2d_array<float> shadow_map [[texture(3)]], sampler shadow_smp [[sampler(3)]],
                         texture2d<float> cmap [[texture(4)]]) {
    float2 w = in.rel.xz + f.cam.xz;
    // Drawn water gives way to simulated water, chunk by chunk.
    float2 edge = in.kind.x < 0.0 ? sign(in.rel.xz - f.focus.xz) * min(fwidth(w) * 0.5, float2(1.0)) : float2(0.0);
    int2 chunk = int2(floor((w + edge) / 32.0));
    int2 away = chunk - int2(floor((f.cam.xz + f.focus.xz) / 32.0));
    if (all(abs(away) < 16) && simulated.read(uint2(chunk & 31)).r > 0.5) discard_fragment();
    return water_shade(in, f, lifted, smp, seen, shadow_map, shadow_smp, cmap);
}

fragment float4 fs_present(ScreenV in [[stage_in]], constant Frame &f [[buffer(0)]],
                           texture2d<float> scene [[texture(0)]], sampler smp [[sampler(0)]]) {
    float4 c = scene.sample(smp, in.uv);
    // Crosshair: a small cross that inverts what is behind it.
    float2 p = abs(in.position.xy - f.screen.xy * 0.5);
    float arm = f.screen.y / 90.0, thick = max(1.0, f.screen.y / 720.0);
    if (f.screen.z > 0.5 && ((p.x < arm && p.y < thick) || (p.y < arm && p.x < thick))) c.rgb = 1.0 - c.rgb;
    return float4(c.rgb, 1.0);
}

struct CrossV { float4 position [[position]]; };

// Direct-to-swapchain crosshair: 3 non-overlapping integer-snapped screen quads inverted via
// ONE_MINUS_DST_COLOR blending inside the scene pass, eliminating the full-screen present pass.
vertex CrossV vs_crosshair(uint vid [[vertex_id]], constant Frame &f [[buffer(0)]]) {
    uint box = vid / 6u;
    uint k = vid - box * 6u;
    uint c = k < 3u ? k : (k == 3u ? 2u : (k == 4u ? 1u : 3u));
    float2 mid = f.screen.xy * 0.5;
    float arm = f.screen.y / 90.0;
    float thick = max(1.0, f.screen.y / 720.0);
    float2 a0 = floor(mid - arm - 0.5) + 1.0, a1 = ceil(mid + arm - 0.5);
    float2 t0 = floor(mid - thick - 0.5) + 1.0, t1 = ceil(mid + thick - 0.5);
    float2 lo = box == 0u ? float2(a0.x, t0.y) : box == 1u ? float2(t0.x, a0.y) : float2(t0.x, t1.y);
    float2 hi = box == 0u ? float2(a1.x, t1.y) : box == 1u ? float2(t1.x, t0.y) : float2(t1.x, a1.y);
    float2 px = float2((c & 1u) != 0u ? hi.x : lo.x, (c >> 1u) != 0u ? hi.y : lo.y);
    CrossV o;
    o.position = float4(px.x / f.screen.x * 2.0 - 1.0, 1.0 - px.y / f.screen.y * 2.0, 0.0, 1.0);
    return o;
}

fragment float4 fs_crosshair() {
    return float4(1.0);
}
