#!/usr/bin/env python3
"""Automated tests for tools/spirv.py (Metal -> GLSL 450 -> Vulkan SPIR-V).

Validates every Tier 0 / Tier 1 / Tier 2 shader feature by translating Metal
sources, compiling through glslangValidator -V, and inspecting the resulting
SPIR-V disassembly for exact SDL3 GPU descriptor sets, bindings, local sizes,
workgroup shared memory, and barriers.
"""

from pathlib import Path
import re
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import spirv


def parse_spirv_disasm(disasm: str) -> dict:
    """Parse glslangValidator -H disassembly for descriptor bindings and metadata."""
    names: dict[int, str] = {}
    member0: dict[int, str] = {}
    ptr_target: dict[int, int] = {}
    var_ptr: dict[int, int] = {}
    desc_set: dict[int, int] = {}
    binding: dict[int, int] = {}
    non_writable_structs: set[int] = set()
    workgroup_vars: list[str] = []
    local_size = None

    for line in disasm.splitlines():
        m = re.search(r'^\s*ExecutionMode\s+\d+\s+LocalSize\s+(\d+)\s+(\d+)\s+(\d+)', line)
        if m:
            local_size = (int(m[1]), int(m[2]), int(m[3]))
            continue
        m = re.search(r'^\s*Name\s+(\d+)\s+"([^"]*)"', line)
        if m:
            names[int(m[1])] = m[2]
            continue
        m = re.search(r'^\s*MemberName\s+(\d+)(?:\([^)]*\))?\s+0\s+"([^"]*)"', line)
        if m:
            member0[int(m[1])] = m[2]
            continue
        m = re.search(r'^\s*Decorate\s+(\d+)(?:\([^)]*\))?\s+DescriptorSet\s+(\d+)', line)
        if m:
            desc_set[int(m[1])] = int(m[2])
            continue
        m = re.search(r'^\s*Decorate\s+(\d+)(?:\([^)]*\))?\s+Binding\s+(\d+)', line)
        if m:
            binding[int(m[1])] = int(m[2])
            continue
        m = re.search(r'^\s*MemberDecorate\s+(\d+)(?:\([^)]*\))?\s+0\s+NonWritable\b', line)
        if m:
            non_writable_structs.add(int(m[1]))
            continue
        m = re.search(r'^\s*(\d+)(?:\([^)]*\))?:\s+TypePointer\s+\w+\s+(\d+)', line)
        if m:
            ptr_target[int(m[1])] = int(m[2])
            continue
        m = re.search(r'^\s*(\d+)(?:\(([^)]*)\))?:\s+(\d+)(?:\([^)]*\))?\s+Variable\s+(\w+)', line)
        if m:
            vid, vname, ptype, storage = int(m[1]), m[2], int(m[3]), m[4]
            var_ptr[vid] = ptype
            if storage == "Workgroup":
                workgroup_vars.append(vname or names.get(vid, f"%{vid}"))
            continue

    bindings: dict[str, tuple[int, int]] = {}
    readonly_buffers: set[str] = set()
    for vid in sorted(set(desc_set) | set(binding)):
        if vid not in desc_set or vid not in binding:
            continue
        label = names.get(vid, "")
        struct_id = ptr_target.get(var_ptr.get(vid, -1))
        if not label and struct_id is not None:
            label = member0.get(struct_id) or names.get(struct_id, f"%{vid}")
        if not label:
            label = f"%{vid}"
        bindings[label] = (desc_set[vid], binding[vid])
        if struct_id in non_writable_structs:
            readonly_buffers.add(label)

    return {
        "local_size": local_size,
        "bindings": bindings,
        "readonly_buffers": readonly_buffers,
        "workgroup_vars": workgroup_vars,
        "has_memory_barrier": "MemoryBarrier" in disasm,
        "has_control_barrier": "ControlBarrier" in disasm,
    }


def compile_and_inspect(metal_src: str) -> dict[str, tuple[str, str, dict]]:
    """Translate Metal source, compile every entry to SPIR-V, and parse disassembly."""
    translated = spirv.translate_source(metal_src)
    results: dict[str, tuple[str, str, dict]] = {}
    with tempfile.TemporaryDirectory(prefix="odincraft_spirv_test_") as td:
        tdir = Path(td)
        for name, (ext, glsl) in translated.items():
            glsl_path = tdir / f"{name}.{ext}"
            spv_path = tdir / f"{name}.spv"
            disasm = spirv.compile_glsl(glsl, ext, spv_path, glsl_path, disassemble=True)
            assert spv_path.exists() and spv_path.stat().st_size > 0, f"Empty SPIR-V for {name}"
            results[name] = (ext, glsl, parse_spirv_disasm(disasm))
    return results


def test_a_vertex_textures_and_ssbo():
    """(a) VS sampling R32F + RGBA16F + R8_UINT textures via set=0 texelFetch/textureLod + RO SSBO."""
    src = """
#include <metal_stdlib>
using namespace metal;

struct Frame { float4x4 view_proj; float4 cam; };
struct Draw { float4 origin; };
struct SideSheet { float4 a; float4 b; };

struct WaterV {
    float4 position [[position]];
    float3 rel;
    uint flags [[flat]];
    float clip [[clip_distance]];
};

vertex WaterV vs_pool_gpu(
    uint vid [[vertex_id]], uint iid [[instance_id]],
    constant Frame &f [[buffer(0)]],
    constant Draw &d [[buffer(1)]],
    device const SideSheet *sheets [[buffer(2)]],
    texture2d<float> water_floor [[texture(0)]], sampler s0 [[sampler(0)]],
    texture2d<float> water_dyn [[texture(1)]], sampler s1 [[sampler(1)]],
    texture2d<uint> water_flags [[texture(2)]], sampler s2 [[sampler(2)]],
    texture2d<float> fft_disp [[texture(3)]], sampler s3 [[sampler(3)]]
) {
    uint cx = iid & 31u;
    uint cz = iid >> 5u;
    int2 cell = int2(int(cx), int(cz));
    float fl = water_floor.read(uint2(cell & 1023)).r;
    float4 dyn = water_dyn.read(uint2(cx, cz), 0);
    uint flg = water_flags.read(uint2(cx, cz)).r;
    float3 disp = fft_disp.sample(s3, float2(cx, cz) / 32.0, level(0.0)).xyz;
    SideSheet sh = sheets[iid];
    WaterV o;
    o.rel = d.origin.xyz + sh.a.xyz + float3(float(vid & 1u), fl + dyn.x, float(vid >> 1u)) + disp;
    o.position = f.view_proj * float4(o.rel, 1.0);
    o.flags = flg;
    o.clip = 1.0;
    return o;
}
"""
    res = compile_and_inspect(src)
    ext, glsl, info = res["vs_pool_gpu"]
    assert ext == "vert"
    assert "texelFetch(water_floor," in glsl
    assert "texelFetch(water_dyn," in glsl
    assert "texelFetch(water_flags," in glsl
    assert "textureLod(fft_disp," in glsl
    assert "usampler2D water_flags" in glsl
    expected = {
        "water_floor": (0, 0),
        "water_dyn": (0, 1),
        "water_flags": (0, 2),
        "fft_disp": (0, 3),
        "sheets": (0, 4),
        "f": (1, 0),
        "d": (1, 1),
    }
    assert info["bindings"] == expected, f"Expected {expected}, got {info['bindings']}"
    assert "sheets" in info["readonly_buffers"]


def test_b_fragment_half_math_matrices_and_ro_ssbo():
    """(b) FS with half math/literals, float2x2/float3x3, boolN, textureLod, as_type, fmod, RO SSBO."""
    src = """
#include <metal_stdlib>
using namespace metal;

struct Frame { float4 sun; float4 screen; };
struct WaterOptics { float4 sigma_a; float4 sigma_s; };

struct WaterV {
    float4 position [[position]];
    float3 rel;
    half2 uv;
    uint water_type [[flat]];
};

static half3 fresnel_half(half ndv, half f0) {
    half x = saturate(1.0h - ndv);
    half x2 = x * x;
    return half3(f0 + (1.0h - f0) * x2 * x2 * x);
}

static half2 rotate_slope(half2 s, half angle) {
    half c = cos(angle);
    half sn = sin(angle);
    float2x2 rot = float2x2(float(c), -float(sn), float(sn), float(c));
    return half2(rot * float2(s));
}

fragment half4 fs_water_tier1(
    WaterV in [[stage_in]],
    constant Frame &f [[buffer(0)]],
    device const WaterOptics *optics [[buffer(1)]],
    texture2d<float> wave_atlas [[texture(0)]], sampler lin [[sampler(0)]],
    texture2d<uint> flags_tex [[texture(1)]], sampler pt [[sampler(1)]],
    texture2d_array<float> blocks [[texture(2)]], sampler blk [[sampler(2)]],
    depth2d_array<float> shadow_map [[texture(3)]], sampler sh_smp [[sampler(3)]]
) {
    float2 dx = dfdx(float2(in.uv));
    float2 dy = dfdy(float2(in.uv));
    float px = max(length(dx), length(dy));
    float lod = clamp(log2(max(px, 1e-4)), 0.0, 7.0);
    half4 wave = half4(wave_atlas.sample(lin, float2(in.uv), level(lod)));
    half2 slope = rotate_slope(wave.xy * 2.0h - 1.0h, .25h);
    half3 N = normalize(half3(-slope.x, 1.0h, -slope.y));
    float3x3 basis = float3x3(float3(1, 0, 0), float3(N), float3(0, 0, 1));
    float3 lit_dir = basis * f.sun.xyz;

    uint packed_u = as_type<uint>(lit_dir.x);
    float unpacked_f = as_type<float>(packed_u);
    uint flag_val = flags_tex.read(uint2(in.position.xy) & 255u).r;

    bool2 b2 = bool2(flag_val > 0u, px < 0.5);
    bool3 b3 = bool3(b2, unpacked_f > 0.0);
    bool4 b4 = bool4(b3, true);
    float mask = b4.x ? 1.0 : 0.5;

    // 4-tap PCF sample_compare inside an expression
    float2 suv = fract(float2(in.uv));
    float sh = 0.25 * (
        shadow_map.sample_compare(sh_smp, suv + float2(-0.001, 0.0), 0u, 0.5) +
        shadow_map.sample_compare(sh_smp, suv + float2( 0.001, 0.0), 0u, 0.5) +
        shadow_map.sample_compare(sh_smp, suv + float2(0.0, -0.001), 0u, 0.5) +
        shadow_map.sample_compare(sh_smp, suv + float2(0.0,  0.001), 0u, 0.5)
    );
    float3 blk_rgb = blocks.sample(blk, suv, 2u, gradient2d(dx, dy)).rgb;

    WaterOptics opt = optics[in.water_type];
    float3 ext = exp(-fma(opt.sigma_a.xyz, float3(2.0), opt.sigma_s.xyz));
    float3 gamma_v = pow(max(blk_rgb * ext, float3(1e-4)), 2.2) + pow(float3(0.5), float3(1.0 / 2.2));
    float phase = fmod(f.sun.w + float(in.uv.x), 6.2831853);
    float w_mod = mod(phase + 10.0, 1.0);

    half3 fr = fresnel_half(half(saturate(dot(float3(N), normalize(-in.rel)))), 0.02h);
    half3 col = half3(mix(gamma_v, float3(fr), smoothstep(0.0, 1.0, sh * mask))) * half(0.5 + 0.5 * w_mod);
    if (fwidth(px) > 100.0) discard_fragment();
    return half4(col, half(1h));
}
"""
    res = compile_and_inspect(src)
    ext, glsl, info = res["fs_water_tier1"]
    assert ext == "frag"
    assert "textureLod(wave_atlas," in glsl
    assert "texelFetch(flags_tex," in glsl
    assert "textureGrad(blocks," in glsl
    assert "mat2 rot =" in glsl
    assert "mat3 basis =" in glsl
    assert "bvec2 b2" in glsl and "bvec3 b3" in glsl and "bvec4 b4" in glsl
    assert "_as_uint(" in glsl and "_as_float(" in glsl
    expected = {
        "wave_atlas": (2, 0),
        "flags_tex": (2, 1),
        "blocks": (2, 2),
        "shadow_map": (2, 3),
        "optics": (2, 4),
        "f": (3, 0),
    }
    assert info["bindings"] == expected, f"Expected {expected}, got {info['bindings']}"
    assert "optics" in info["readonly_buffers"]


def test_c_stockham_fft_compute():
    """(c) 256-wide threadgroup shared-memory Stockham FFT compute kernel with threadgroup_barrier."""
    src = """
#include <metal_stdlib>
using namespace metal;

constant uint FFT_N = 256u;

struct FftParams {
    uint horizontal;
    uint inverse;
    float scale;
    float pad;
};

static float2 cmul(float2 a, float2 b) {
    return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
}

static void butterfly(thread float2 &a, thread float2 &b, float2 w) {
    float2 t = cmul(b, w);
    b = a - t;
    a = a + t;
}

// @local_size(256, 1, 1)
// @format(src, rg16f)
// @format(dst, rg16f)
kernel void cs_fft_256(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant FftParams &p [[buffer(0)]],
    uint tid [[thread_index_in_threadgroup]],
    uint3 lid [[thread_position_in_threadgroup]],
    uint3 gid [[threadgroup_position_in_grid]]
) {
    threadgroup float2 s_buf[2][FFT_N];

    uint row = gid.y;
    uint2 coord = p.horizontal != 0u ? uint2(tid, row) : uint2(row, tid);
    s_buf[0][tid] = src.read(coord).xy;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint src_idx = 0u;
    float dir = p.inverse != 0u ? 1.0 : -1.0;

    for (uint s = 1u; s < FFT_N; s <<= 1u) {
        uint dst_idx = 1u - src_idx;
        uint half_block = s;
        uint j = tid & (half_block - 1u);
        uint k = tid - j;
        uint i0 = (k >> 1u) + j;
        uint i1 = i0 + (FFT_N >> 1u);

        float angle = dir * M_PI_F * float(j) / float(half_block);
        float c;
        float sn = sincos(angle, c);
        float2 w = float2(c, sn);

        float2 a = s_buf[src_idx][i0];
        float2 b = s_buf[src_idx][i1];
        butterfly(a, b, w);

        uint out0 = (k) + j;
        uint out1 = out0 + half_block;
        if (tid < (FFT_N >> 1u)) {
            s_buf[dst_idx][out0] = a;
            s_buf[dst_idx][out1] = b;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        src_idx = dst_idx;
    }

    float2 val = s_buf[src_idx][lid.x] * p.scale;
    dst.write(float4(val, 0.0, 0.0), coord);
}
"""
    res = compile_and_inspect(src)
    ext, glsl, info = res["cs_fft_256"]
    assert ext == "comp"
    assert info["local_size"] == (256, 1, 1), f"Wrong local_size: {info['local_size']}"
    assert "s_buf" in info["workgroup_vars"], f"Missing Workgroup shared array: {info['workgroup_vars']}"
    assert info["has_memory_barrier"] and info["has_control_barrier"]
    assert "shared vec2 s_buf[2][FFT_N];" in glsl
    assert "inout vec2 a, inout vec2 b" in glsl
    assert "imageLoad(src," in glsl and "imageStore(dst," in glsl
    expected = {
        "src": (0, 0),
        "dst": (1, 0),
        "p": (2, 0),
    }
    assert info["bindings"] == expected, f"Expected {expected}, got {info['bindings']}"


def test_d_pingpong_wave_advection_compute():
    """(d) Ping-pong wave/advection compute kernel with set=0 RO + set=1 RW + set=2 UBO & all formats."""
    src = """
#include <metal_stdlib>
using namespace metal;

struct WaveParams {
    float4 origin_dt;
    float4 damping;
};

struct Impulses {
    float4 pos_strength;
};

// @local_size(16, 16, 1)
// @format(input, rgba16f)
// @format(mask_in, r8ui)
// @format(output, rgba16f)
// @format(foam_out, r8)
kernel void cs_wave_advect(
    texture2d<float> water_floor [[texture(0)]], sampler lin [[sampler(0)]],
    texture2d<float, access::read> input [[texture(1)]],
    texture2d<uint, access::read> mask_in [[texture(2)]],
    texture2d<float, access::read_write> output [[texture(3)]],
    texture2d<float, access::write> foam_out [[texture(4)]],
    texture2d<uint, access::write> flags_out [[texture(5)]], // @format(r8ui)
    texture2d<float, access::write> height_out [[texture(6)]], // @format(r16f)
    texture2d<float, access::write> color_out [[texture(7)]], // @format(rgba8)
    constant WaveParams &u0 [[buffer(0)]],
    constant float4 &u1 [[buffer(1)]],
    device const Impulses *imp [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = output.get_width();
    uint h = output.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float2 uv = (float2(gid) + 0.5) / float2(float(w), float(h));
    float bed = water_floor.sample(lin, uv, level(0.0)).r;
    float4 prev = input.read(gid);
    uint m = mask_in.read(gid).r;
    float4 cur = output.read(gid);

    uint2 l = uint2((gid.x + w - 1u) % w, gid.y);
    uint2 r = uint2((gid.x + 1u) % w, gid.y);
    float lap = input.read(l).x + input.read(r).x - 2.0 * prev.x;
    float next_h = (2.0 * cur.x - prev.x + lap * u0.origin_dt.w) * u0.damping.x + imp[0].pos_strength.w * u1.x;
    if (m == 0u || bed > 1e5) next_h = 0.0;

    output.write(float4(next_h, cur.x, prev.z, prev.w), gid);
    foam_out.write(float4(saturate(abs(next_h) * 4.0), 0.0, 0.0, 0.0), gid);
    flags_out.write(uint4(m & 255u, 0u, 0u, 0u), gid);
    height_out.write(float4(next_h, 0.0, 0.0, 0.0), gid);
    color_out.write(float4(saturate(next_h), 0.2, 0.5, 1.0), gid);
    threadgroup_barrier(mem_flags::mem_device);
}
"""
    res = compile_and_inspect(src)
    ext, glsl, info = res["cs_wave_advect"]
    assert ext == "comp"
    assert info["local_size"] == (16, 16, 1)
    assert info["has_memory_barrier"] and info["has_control_barrier"]
    assert "memoryBarrierBuffer(); memoryBarrierImage(); barrier();" in glsl
    assert "imageSize(outArg).x" in glsl and "imageSize(outArg).y" in glsl
    # Note: `input` -> `inArg`, `output` -> `outArg` (GLSL reserved word protection)
    expected = {
        "water_floor": (0, 0),
        "inArg": (0, 1),
        "mask_in": (0, 2),
        "imp": (0, 3),
        "outArg": (1, 0),
        "foam_out": (1, 1),
        "flags_out": (1, 2),
        "height_out": (1, 3),
        "color_out": (1, 4),
        "u0": (2, 0),
        "u1": (2, 1),
    }
    assert info["bindings"] == expected, f"Expected {expected}, got {info['bindings']}"
    assert "imp" in info["readonly_buffers"]


def test_e_ssbo_particle_compute():
    """(e) SSBO particle compute kernel with sampled texture + RO SSBO + RW SSBOs + atomics + UBO."""
    src = """
#include <metal_stdlib>
using namespace metal;

struct ParticleParams {
    float4 gravity_dt;
    uint max_particles;
    uint spawn_count;
    uint pad0;
    uint pad1;
};

struct SpawnEvent {
    float4 pos_life;
    float4 vel_size;
};

struct Particle {
    float4 pos_life;
    float4 vel_size;
};

// @local_size(64, 1, 1)
kernel void cs_spray_particles(
    texture2d<float> water_dyn [[texture(0)]], sampler smp [[sampler(0)]],
    constant ParticleParams &p [[buffer(0)]],
    device const SpawnEvent *spawns [[buffer(1)]],
    device Particle *particles [[buffer(2)]],
    device atomic_uint *counter [[buffer(3)]],
    uint id [[thread_position_in_grid]]
) {
    if (id >= p.max_particles) return;
    Particle pt = particles[id];
    float dt = p.gravity_dt.w;
    if (pt.pos_life.w <= 0.0 && id < p.spawn_count) {
        uint slot = atomic_fetch_add_explicit(&counter[0], 1u, memory_order_relaxed);
        SpawnEvent ev = spawns[slot % p.spawn_count];
        pt.pos_life = ev.pos_life;
        pt.vel_size = ev.vel_size;
    } else {
        float2 flow = water_dyn.sample(smp, fract(pt.pos_life.xz / 1024.0), level(0.0)).yz;
        pt.vel_size.xyz += p.gravity_dt.xyz * dt + float3(flow.x, 0.0, flow.y) * 0.1 * dt;
        pt.pos_life.xyz += pt.vel_size.xyz * dt;
        pt.pos_life.w -= dt;
    }
    particles[id] = pt;
}
"""
    res = compile_and_inspect(src)
    ext, glsl, info = res["cs_spray_particles"]
    assert ext == "comp"
    assert info["local_size"] == (64, 1, 1)
    assert "atomicAdd(counter[0], 1u)" in glsl
    expected = {
        "water_dyn": (0, 0),
        "spawns": (0, 1),
        "particles": (1, 0),
        "counter": (1, 1),
        "p": (2, 0),
    }
    assert info["bindings"] == expected, f"Expected {expected}, got {info['bindings']}"
    assert "spawns" in info["readonly_buffers"]
    assert "particles" not in info["readonly_buffers"]
    assert "counter" not in info["readonly_buffers"]


def test_f_existing_shaders_metal_regression():
    """(f) All entry points in src/shaders.metal compile cleanly with exact bindings."""
    repo_root = Path(__file__).resolve().parent.parent
    metal_src = (repo_root / "src/shaders.metal").read_text()
    res = compile_and_inspect(metal_src)
    expected_entries = {
        "vs_terrain", "vs_shadow", "fs_shadow", "fs_terrain",
        "vs_terrain_nocut", "vs_shadow_nocut", "vs_plant_nocut", "fs_cloud_map",
        "vs_leaf_depth", "vs_leaf_depth_nocut", "fs_leaf_depth", "fs_leaf",
        "vs_plant", "fs_plant", "vs_box", "fs_box",
        "vs_screen", "fs_sky", "fs_clouds", "fs_present",
        "vs_pool", "fs_pool", "vs_river", "fs_river",
        "vs_water", "fs_sea", "vs_water_cap", "fs_water_cap",
        "vs_falls", "fs_falls", "vs_mist", "fs_mist",
        "cs_fft_spectrum", "cs_fft_horiz", "cs_fft_vert",
        "cs_ripple_step", "cs_secondary_advect", "cs_spray_particles",
    }
    assert set(res.keys()) == expected_entries, f"Entry mismatch: {set(res.keys())}"
    for name in ("vs_terrain", "vs_terrain_nocut", "vs_leaf_depth", "vs_leaf_depth_nocut"):
        assert res[name][2]["bindings"] == {"f": (1, 0), "quads": (0, 0), "origins": (0, 1)}
    # Frame is read directly from its uniform block even in helpers.
    assert res["fs_terrain"][1].count("Frame f") == 1
    for name, slot in (("fs_sea", 9), ("fs_river", 7), ("fs_falls", 6), ("fs_mist", 4), ("fs_box", 7)):
        assert res[name][2]["bindings"]["cmap"] == (2, slot)
    assert res["vs_pool"][2]["bindings"] == {
        "water_floor": (0, 0), "water_dyn": (0, 1), "water_flags": (0, 2),
        "fft_disp": (0, 3), "lifted": (0, 4), "pool_draws": (0, 5), "f": (1, 0), "d": (1, 1),
    }
    assert res["vs_mist"][2]["bindings"] == {"particles": (0, 0), "f": (1, 0), "d": (1, 1)}
    assert "centroid out vec4 out_rel_ao" in res["vs_terrain"][1]
    assert "centroid in vec4 in_rel_ao" in res["fs_terrain"][1]
    assert "simulated" not in res["vs_river"][2]["bindings"]
    assert res["fs_river"][2]["bindings"]["simulated"] == (2, 6)
    assert res["fs_sea"][2]["bindings"]["simulated"] == (2, 8)
    assert res["fs_terrain"][2]["bindings"] == {
        "f": (3, 0), "shadow_map": (2, 0), "blocks": (2, 1), "lifted": (2, 2), "seen": (2, 3),
        "water_floor": (2, 4), "water_dyn": (2, 5), "water_flags": (2, 6),
        "water_sub_floor": (2, 7), "water_sub_depth": (2, 8), "caustics": (2, 9),
        "porosity_lut": (2, 10), "secondary": (2, 11), "cmap": (2, 12),
    }
    assert res["fs_pool"][2]["bindings"] == {
        "f": (3, 0), "lifted": (2, 0), "seen": (2, 1), "shadow_map": (2, 2),
        "wave_atlas": (2, 3), "foam_atlas": (2, 4), "water_floor": (2, 5),
        "fft_disp": (2, 6), "fft_grad": (2, 7), "ripple_cur": (2, 8), "secondary": (2, 9), "cmap": (2, 10),
    }
    assert res["fs_present"][2]["bindings"] == {"f": (3, 0), "scene": (2, 0)}
    assert res["cs_fft_horiz"][2]["local_size"] == (64, 1, 1)
    assert res["cs_fft_vert"][2]["local_size"] == (64, 1, 1)
    assert res["cs_ripple_step"][2]["bindings"] == {
        "ripple_prev": (0, 0), "water_floor": (0, 1), "water_dyn": (0, 2), "water_flags": (0, 3),
        "impulses": (0, 4), "ripple_out": (1, 0), "u": (2, 0),
    }
    assert res["cs_spray_particles"][2]["bindings"] == {
        "water_floor": (0, 0), "water_dyn": (0, 1), "emitters": (0, 2),
        "particles": (1, 0), "u": (2, 0),
    }


def test_g_combined_multistage_file():
    """(g) Single Metal file with VS + FS + Compute + frag-only & comp-only helpers + #define."""
    src = """
#include <metal_stdlib>
using namespace metal;

#define WATER_EPS 1e-4

struct Frame { float4x4 vp; float4 sun; };
struct VOut { float4 position [[position]]; float2 uv; };

static float frag_aa(float2 p) {
    return max(length(dfdx(p)), length(dfdy(p)));
}

static float frag_wrapper(float2 p) {
    return frag_aa(p) + fwidth(p.x);
}

static void comp_sync() {
    threadgroup_barrier(mem_flags::mem_threadgroup);
}

static float sample_helper(texture2d<float> t, sampler custom_samp, float2 uv) {
    return t.sample(custom_samp, uv, level(0.0)).r;
}

vertex VOut vs_combo(uint vid [[vertex_id]], constant Frame &f [[buffer(0)]],
                     texture2d<float> hmap [[texture(0)]], sampler custom_samp [[sampler(0)]]) {
    VOut o;
    float h = sample_helper(hmap, custom_samp, float2(0.5));
    o.position = f.vp * float4(float(vid), h + WATER_EPS, 0.0, 1.0);
    o.uv = float2(0.5);
    return o;
}

fragment float4 fs_combo(VOut in [[stage_in]], constant Frame &f [[buffer(0)]],
                         texture2d<float> hmap [[texture(0)]], sampler custom_samp [[sampler(0)]]) {
    float a = frag_wrapper(in.uv);
    float h = sample_helper(hmap, custom_samp, in.uv);
    return float4(a, h, f.sun.y, 1.0);
}

// @local_size(8, 8, 1)
// @format(dst, r32f)
kernel void cs_combo(texture2d<float> hmap [[texture(0)]], sampler custom_samp [[sampler(0)]],
                     texture2d<float, access::write> dst [[texture(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    threadgroup float tile[64];
    tile[gid.x & 63u] = sample_helper(hmap, custom_samp, float2(gid) / 64.0);
    comp_sync();
    dst.write(float4(tile[gid.x & 63u], 0.0, 0.0, 0.0), gid);
}
"""
    res = compile_and_inspect(src)
    assert set(res.keys()) == {"vs_combo", "fs_combo", "cs_combo"}
    assert "frag_aa" not in res["vs_combo"][1] and "comp_sync" not in res["vs_combo"][1]
    assert "frag_aa" in res["fs_combo"][1] and "comp_sync" not in res["fs_combo"][1]
    assert "frag_aa" not in res["cs_combo"][1] and "comp_sync" in res["cs_combo"][1]
    assert res["vs_combo"][2]["bindings"] == {"hmap": (0, 0), "f": (1, 0)}
    assert res["fs_combo"][2]["bindings"] == {"hmap": (2, 0), "f": (3, 0)}
    assert res["cs_combo"][2]["bindings"] == {"hmap": (0, 0), "dst": (1, 0)}


def test_h_validation_errors():
    """(h) Invalid annotations or SDL3 slot ordering produce clear ValueErrors."""
    bad_cases = [
        ("missing @local_size", """
kernel void cs_bad(uint gid [[thread_position_in_grid]]) {}
"""),
        ("missing @format", """
// @local_size(8, 8, 1)
kernel void cs_bad(texture2d<float, access::write> dst [[texture(0)]], uint2 gid [[thread_position_in_grid]]) {
    dst.write(float4(0.0), gid);
}
"""),
        ("mismatched @format type", """
// @local_size(8, 8, 1)
// @format(dst, rgba16f)
kernel void cs_bad(texture2d<uint, access::write> dst [[texture(0)]], uint2 gid [[thread_position_in_grid]]) {
    dst.write(uint4(0u), gid);
}
"""),
        ("SDL3 MSL buffer order violation", """
struct U { float4 x; };
// @local_size(8, 1, 1)
kernel void cs_bad(device const float4 *ro [[buffer(0)]], constant U &u [[buffer(1)]],
                   uint gid [[thread_position_in_grid]]) {}
"""),
        ("RW buffer in fragment shader", """
fragment float4 fs_bad(device float4 *rw [[buffer(0)]]) { return rw[0]; }
"""),
    ]
    for label, metal_src in bad_cases:
        try:
            spirv.translate_source(metal_src)
        except ValueError:
            continue
        raise AssertionError(f"Expected ValueError for: {label}")


def test_i_fft_cascade_array_and_half2_pack():
    """(i) 3-cascade texture2d_array storage/sampled FFT + textureOffset + half2 bit packing."""
    src = """
#include <metal_stdlib>
using namespace metal;

static constant float3 CASCADE_SCALES[3] = { float3(1.0), float3(0.5), float3(0.25) };

static float2 helper_ref(thread const float2 &v) {
    uint pk = as_type<uint>(half2(v));
    half2 up = as_type<half2>(pk);
    return float2(up);
}

// @local_size(16, 16, 1)
// @format(spec_in, rgba16f)
// @format(disp_out, rgba16f)
kernel void cs_fft_cascade_array(
    texture2d_array<float, access::read> spec_in [[texture(0)]],
    texture2d_array<float, access::write> disp_out [[texture(1)]],
    uint3 gid [[thread_position_in_grid]]
) {
    float4 s = spec_in.read(gid.xy, gid.z);
    float2 v = helper_ref(s.xy) * CASCADE_SCALES[gid.z].x;
    disp_out.write(float4(v, s.zw), gid.xy, gid.z);
}

struct V { float4 position [[position]]; float2 uv; };

vertex V vs_fft_array(uint vid [[vertex_id]],
                      texture2d_array<float> disp [[texture(0)]], sampler lin [[sampler(0)]]) {
    V o;
    float2 uv = float2(float(vid & 1u), float(vid >> 1u));
    float3 d0 = disp.sample(lin, uv, 0u, level(0.0)).xyz;
    float3 d1 = disp.sample(lin, uv, 1u, level(0.0), int2(1, 0)).xyz;
    o.position = float4(d0 + d1, 1.0);
    o.uv = uv;
    return o;
}
"""
    res = compile_and_inspect(src)
    ext_c, glsl_c, info_c = res["cs_fft_cascade_array"]
    assert ext_c == "comp"
    assert info_c["local_size"] == (16, 16, 1)
    assert info_c["bindings"] == {"spec_in": (0, 0), "disp_out": (1, 0)}
    assert "imageLoad(spec_in, ivec3(" in glsl_c
    assert "imageStore(disp_out, ivec3(" in glsl_c
    assert "_as_half2(" in glsl_c

    ext_v, glsl_v, info_v = res["vs_fft_array"]
    assert ext_v == "vert"
    assert info_v["bindings"] == {"disp": (0, 0)}
    assert "textureLod(disp, vec3(" in glsl_v
    assert "textureLodOffset(disp, vec3(" in glsl_v


def main():
    tests = [
        test_a_vertex_textures_and_ssbo,
        test_b_fragment_half_math_matrices_and_ro_ssbo,
        test_c_stockham_fft_compute,
        test_d_pingpong_wave_advection_compute,
        test_e_ssbo_particle_compute,
        test_f_existing_shaders_metal_regression,
        test_g_combined_multistage_file,
        test_h_validation_errors,
        test_i_fft_cascade_array_and_half2_pack,
    ]
    for fn in tests:
        fn()
        print(f"PASS {fn.__name__}: {fn.__doc__}")
    print(f"\nAll {len(tests)}/{len(tests)} SPIR-V translator tests passed.")


if __name__ == "__main__":
    main()
