"""Build the offscreen Vulkan shaders from Odincraft's shaders.metal.

Translates the Metal (MSL 2.3+) vertex, fragment, and compute shader subset
used by Odincraft into GLSL 450 and compiles each entry point to SPIR-V with
glslangValidator. Generated .vert/.frag/.comp files are left beside each .spv
module in build/spirv/ for compiler diagnostics.

Conventions for shaders.metal (keeps macOS Metal 100% pure & valid MSL):
------------------------------------------------------------------------
1. Compute kernel annotations (plain Metal comments directly above `kernel void`):
   - `// @local_size(X, Y, Z)` (required on every `kernel void`; 1 or 2 args
     default trailing dimensions to 1). Emits:
       `layout(local_size_x = X, local_size_y = Y, local_size_z = Z) in;`
   - `// @format(tex_name, fmt)` (required for every storage texture using
     `access::read`, `access::write`, or `access::read_write`; may also appear
     inline as `// @format(fmt)` on the parameter line). Supported formats:
       float: rgba32f, rgba16f, rg32f, rg16f, r32f, r16f, r11f_g11f_b10f,
              rgba16, rgba8, rg16, rg8, r16, r8, *_snorm
       uint:  rgba32ui, rgba16ui, rgba8ui, rg32ui, rg16ui, rg8ui, r32ui, r16ui, r8ui
       int:   rgba32i, rgba16i, rgba8i, rg32i, rg16i, rg8i, r32i, r16i, r8i

2. SDL3 GPU descriptor sets & MSL slot ordering (SDL_gpu.h:2606-2739):
   - Graphics MSL order:
       [[texture]]: sampled textures, then RO storage textures
       [[sampler]]: samplers matching sampled textures
       [[buffer]]:  uniform buffers (`constant T &`), then RO storage buffers (`device const T *`)
     SPIR-V sets emitted:
       Vertex:   set=0 (sampled -> RO storage tex -> RO SSBO), set=1 (UBOs)
       Fragment: set=2 (sampled -> RO storage tex -> RO SSBO), set=3 (UBOs)
   - Compute MSL order:
       [[texture]]: sampled textures -> RO storage textures (`access::read`) -> RW/WO storage textures (`access::write` / `access::read_write`)
       [[sampler]]: samplers matching sampled textures
       [[buffer]]:  uniform buffers (`constant T &`) -> RO storage buffers (`device const T *`) -> RW storage buffers (`device T *`)
     SPIR-V sets emitted:
       set=0: sampled textures -> RO storage textures -> RO storage buffers
       set=1: RW/WO storage textures -> RW storage buffers
       set=2: uniform buffers

3. Types, textures, shared memory, and portability notes:
   - `half`/`half2`/`half3`/`half4` and `1.0h` suffixes map to `float`/`vecN`
     in GLSL 450. Use `half` freely for local shading math, helpers, and VS->FS
     varyings; keep UBO/SSBO struct fields 32-bit (`float`/`float4`/`uint`/`int`)
     so CPU struct layouts match identically on macOS and Linux.
   - Sampled textures (`texture2d<float/uint/int>`, `texture2d_array<...>`,
     `depth2d_array<float>`, `texture3d<...>`, `texturecube<...>`) support
     `.sample(smp, uv[, layer][, level(lod) | gradient2d(dx, dy) | bias(b)])`,
     `.sample_compare(smp, uv[, layer], cmp)`, `.read(coord[, lod])` -> `texelFetch`,
     and `.get_width()`/`.get_height()`.
   - Storage textures (`access::read/write/read_write`) support `.read(coord)` ->
     `imageLoad`, `.write(val, coord)` -> `imageStore`, and `.get_width()`/`.get_height()`.
     Access storage textures and SSBOs directly inside the entry point (GLSL 450
     forbids passing unsized SSBOs or format-unqualified images to helpers).
   - Compute `threadgroup T arr[N];` declarations inside a kernel body are hoisted
     to file-scope `shared T arr[N];`. `threadgroup_barrier(mem_flags::...)`
     maps to the matching GLSL memory barrier(s) + `barrier()`.
   - Helper parameters `thread T &x` map to `inout T x`. Helper functions using
     fragment derivatives (`dfdx`/`dfdy`/`fwidth`) or `discard_fragment()` are
     automatically omitted from vertex and compute modules.
"""

from dataclasses import dataclass
import os
from pathlib import Path
import re
import shutil
import subprocess

# Metal -> GLSL identifier/type replacements (applied after method calls & literals).
TYPES = {
    "half": "float",
    "half2": "vec2", "half3": "vec3", "half4": "vec4",
    "float2": "vec2", "float3": "vec3", "float4": "vec4",
    "int2": "ivec2", "int3": "ivec3", "int4": "ivec4",
    "uint2": "uvec2", "uint3": "uvec3", "uint4": "uvec4",
    "bool2": "bvec2", "bool3": "bvec3", "bool4": "bvec4",
    "short": "int", "short2": "ivec2", "short3": "ivec3", "short4": "ivec4",
    "ushort": "uint", "ushort2": "uvec2", "ushort3": "uvec3", "ushort4": "uvec4",
    "float2x2": "mat2", "float3x3": "mat3", "float4x4": "mat4",
    "half2x2": "mat2", "half3x3": "mat3", "half4x4": "mat4",
    "float2x3": "mat2x3", "float3x2": "mat3x2",
    "float2x4": "mat2x4", "float4x2": "mat4x2",
    "float3x4": "mat3x4", "float4x3": "mat4x3",
    "half2x3": "mat2x3", "half3x2": "mat3x2",
    "half2x4": "mat2x4", "half4x2": "mat4x2",
    "half3x4": "mat3x4", "half4x3": "mat4x3",
    "atomic_uint": "uint", "atomic_int": "int",
    # Built-in math / bit functions
    "dfdx": "dFdx", "dfdy": "dFdy",
    "rsqrt": "inversesqrt", "atan2": "atan",
    "reverse_bits": "bitfieldReverse", "popcount": "bitCount",
    "select": "mix",
    # GLSL reserved keywords that are legal identifiers in Metal
    "in": "stageIn", "out": "stageOut",
    "input": "inArg", "output": "outArg",
    "patch": "mossPatch", "packed": "bits",
    "filter": "fltVal", "common": "cmnVal",
    "active": "isActive", "partition": "partVal",
    "fixed": "fxdVal", "sample": "smpVal",
}

INT_GLSL_TYPES = {"int", "uint", "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4"}

FLOAT_IMAGE_FORMATS = {
    "rgba32f", "rgba16f", "rg32f", "rg16f", "r32f", "r16f", "r11f_g11f_b10f",
    "rgba16", "rgba8", "rg16", "rg8", "r16", "r8",
    "rgba16_snorm", "rgba8_snorm", "rg16_snorm", "rg8_snorm", "r16_snorm", "r8_snorm",
}
UINT_IMAGE_FORMATS = {
    "rgba32ui", "rgba16ui", "rgba8ui", "rg32ui", "rg16ui", "rg8ui", "r32ui", "r16ui", "r8ui",
}
INT_IMAGE_FORMATS = {
    "rgba32i", "rgba16i", "rgba8i", "rg32i", "rg16i", "rg8i", "r32i", "r16i", "r8i",
}

PREAMBLE = """#define saturate(x) clamp((x), 0.0, 1.0)
#define M_PI_F 3.14159265359
#define M_PI_H 3.14159265359
#define M_PI_2_F 1.57079632679
#define M_PI_4_F 0.78539816339
#define M_1_PI_F 0.31830988618
#define M_2_PI_F 0.63661977237
#define M_SQRT2_F 1.41421356237
vec2 pow(vec2 a, float b) { return pow(a, vec2(b)); }
vec3 pow(vec3 a, float b) { return pow(a, vec3(b)); }
vec4 pow(vec4 a, float b) { return pow(a, vec4(b)); }
float fmod(float x, float y) { return x - y * trunc(x / y); }
vec2 fmod(vec2 x, vec2 y) { return x - y * trunc(x / y); }
vec2 fmod(vec2 x, float y) { return x - y * trunc(x / y); }
vec3 fmod(vec3 x, vec3 y) { return x - y * trunc(x / y); }
vec3 fmod(vec3 x, float y) { return x - y * trunc(x / y); }
vec4 fmod(vec4 x, vec4 y) { return x - y * trunc(x / y); }
vec4 fmod(vec4 x, float y) { return x - y * trunc(x / y); }
uint _as_uint(float x) { return floatBitsToUint(x); }
uint _as_uint(int x) { return uint(x); }
uint _as_uint(uint x) { return x; }
uint _as_uint(vec2 x) { return packHalf2x16(x); }
vec2 _as_half2(uint x) { return unpackHalf2x16(x); }
uvec2 _as_uvec2(vec2 x) { return floatBitsToUint(x); }
uvec3 _as_uvec3(vec3 x) { return floatBitsToUint(x); }
uvec4 _as_uvec4(vec4 x) { return floatBitsToUint(x); }
float _as_float(uint x) { return uintBitsToFloat(x); }
float _as_float(int x) { return intBitsToFloat(x); }
float _as_float(float x) { return x; }
vec2 _as_vec2(uvec2 x) { return uintBitsToFloat(x); }
vec3 _as_vec3(uvec3 x) { return uintBitsToFloat(x); }
vec4 _as_vec4(uvec4 x) { return uintBitsToFloat(x); }
vec2 _as_vec2(ivec2 x) { return intBitsToFloat(x); }
vec3 _as_vec3(ivec3 x) { return intBitsToFloat(x); }
vec4 _as_vec4(ivec4 x) { return intBitsToFloat(x); }
uvec2 _as_uvec2(ivec2 x) { return uvec2(x); }
uvec3 _as_uvec3(ivec3 x) { return uvec3(x); }
uvec4 _as_uvec4(ivec4 x) { return uvec4(x); }
int _as_int(float x) { return floatBitsToInt(x); }
int _as_int(uint x) { return int(x); }
int _as_int(int x) { return x; }
ivec2 _as_ivec2(vec2 x) { return floatBitsToInt(x); }
ivec3 _as_ivec3(vec3 x) { return floatBitsToInt(x); }
ivec4 _as_ivec4(vec4 x) { return floatBitsToInt(x); }
ivec2 _as_ivec2(uvec2 x) { return ivec2(x); }
ivec3 _as_ivec3(uvec3 x) { return ivec3(x); }
ivec4 _as_ivec4(uvec4 x) { return ivec4(x); }
float sincos(float x, out float c) { c = cos(x); return sin(x); }
vec2 sincos(vec2 x, out vec2 c) { c = cos(x); return sin(x); }
vec3 sincos(vec3 x, out vec3 c) { c = cos(x); return sin(x); }
vec4 sincos(vec4 x, out vec4 c) { c = cos(x); return sin(x); }"""

STAGE_EXT = {"vertex": "vert", "fragment": "frag", "kernel": "comp"}

TEX_TYPE_RE = re.compile(
    r"^(texture2d|texture2d_array|texture3d|texturecube|depth2d|depth2d_array)"
    r"\s*<\s*(\w+)(?:\s*,\s*access::(\w+))?\s*>$"
)

COMPUTE_BUILTINS = {
    "[[thread_position_in_grid]]": ("gl_GlobalInvocationID", True),
    "[[thread_position_in_threadgroup]]": ("gl_LocalInvocationID", True),
    "[[threadgroup_position_in_grid]]": ("gl_WorkGroupID", True),
    "[[thread_index_in_threadgroup]]": ("gl_LocalInvocationIndex", False),
    "[[threads_per_grid]]": ("(gl_NumWorkGroups * gl_WorkGroupSize)", True),
    "[[threads_per_threadgroup]]": ("gl_WorkGroupSize", True),
    "[[threadgroups_per_grid]]": ("gl_NumWorkGroups", True),
}

FRAG_ONLY_RE = re.compile(r"\b(?:dfdx|dfdy|dFdx|dFdy|fwidth|discard_fragment)\b")
COMP_ONLY_RE = re.compile(r"\b(?:threadgroup_barrier|atomic_(?:fetch_\w+|exchange|load|store)_explicit)\b")


@dataclass
class TexInfo:
    kind: str       # "sampled", "ro_tex", "wo_tex", "rw_tex"
    dim: str        # "2d", "2d_array", "3d", "cube"
    elem: str       # "float", "uint", "int"
    is_depth: bool = False

    @property
    def is_storage(self) -> bool:
        return self.kind != "sampled"

    def glsl_type(self) -> str:
        prefix = "" if self.elem == "float" else ("u" if self.elem == "uint" else "i")
        if self.is_depth:
            return "sampler2DArrayShadow" if self.dim == "2d_array" else "sampler2DShadow"
        dim_suffix = {"2d": "2D", "2d_array": "2DArray", "3d": "3D", "cube": "Cube"}[self.dim]
        base = "image" if self.is_storage else "sampler"
        return f"{prefix}{base}{dim_suffix}"


@dataclass
class Entry:
    stage: str      # "vertex", "fragment", "kernel"
    result: str
    name: str
    args: str
    body: str
    local_size: tuple[int, int, int] | None
    formats: dict[str, str]


@dataclass
class Helper:
    start: int
    end: int
    ret: str
    name: str
    params_raw: str
    body: str
    sampler_positions: list[int]
    tex_env: dict[str, TexInfo]
    frag_only: bool
    comp_only: bool


def find_glslang() -> str:
    found = shutil.which("glslangValidator")
    if found:
        return found
    cache = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "odincraft/linux/bin/glslangValidator"
    if cache.is_file():
        return str(cache)
    raise FileNotFoundError("glslangValidator not found on PATH or in ~/.cache/odincraft/linux/bin")


def find_matching(s: str, pos: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    i = pos
    n = len(s)
    while i < n:
        c = s[i]
        if c == "/" and i + 1 < n:
            if s[i + 1] == "/":
                nl = s.find("\n", i + 2)
                i = n if nl == -1 else nl + 1
                continue
            if s[i + 1] == "*":
                end = s.find("*/", i + 2)
                i = n if end == -1 else end + 2
                continue
        if c == open_ch:
            depth += 1
        elif c == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise ValueError(f"Unmatched {open_ch!r} at offset {pos}")


def split_delim(s: str, sep: str = ",", track_angles: bool = False) -> list[str]:
    parts: list[str] = []
    cur: list[str] = []
    paren = bracket = brace = angle = 0
    for c in s:
        if c == "(":
            paren += 1
        elif c == ")":
            paren -= 1
        elif c == "[":
            bracket += 1
        elif c == "]":
            bracket -= 1
        elif c == "{":
            brace += 1
        elif c == "}":
            brace -= 1
        elif track_angles and c == "<":
            angle += 1
        elif track_angles and c == ">" and angle > 0:
            angle -= 1
        elif c == sep and paren == 0 and bracket == 0 and brace == 0 and angle == 0:
            parts.append("".join(cur).strip())
            cur = []
            continue
        cur.append(c)
    tail = "".join(cur).strip()
    if tail:
        parts.append(tail)
    return parts


def strip_comments_and_headers(s: str) -> str:
    s = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
    s = re.sub(r"//.*", "", s)
    s = re.sub(r"^\s*#include\b.*|^\s*using\s+namespace\s+metal\s*;", "", s, flags=re.M)
    return s


def parse_tex_type(typ: str) -> TexInfo | None:
    m = TEX_TYPE_RE.match(typ.strip())
    if not m:
        return None
    raw_kind, raw_elem, raw_access = m.groups()
    is_depth = raw_kind.startswith("depth")
    dim = raw_kind.replace("texture", "").replace("depth", "")
    elem = "float" if raw_elem in ("float", "half") else raw_elem
    if elem not in ("float", "uint", "int"):
        raise ValueError(f"Unsupported texture element type: {typ}")
    access = raw_access or "sample"
    if access == "sample":
        kind = "sampled"
    elif access == "read":
        kind = "ro_tex"
    elif access == "write":
        kind = "wo_tex"
    elif access == "read_write":
        kind = "rw_tex"
    else:
        raise ValueError(f"Unsupported texture access qualifier: {typ}")
    return TexInfo(kind=kind, dim=dim, elem=elem, is_depth=is_depth)


def parse_directives_from_comment(comment: str, local_size, formats: dict[str, str]):
    m = re.search(r"@local_size\s*\(\s*(\d+)(?:\s*,\s*(\d+))?(?:\s*,\s*(\d+))?\s*\)", comment)
    if m:
        local_size = (int(m[1]), int(m[2] or 1), int(m[3] or 1))
    for fm in re.finditer(r"@format\s*\(\s*(\w+)\s*,\s*(\w+)\s*\)", comment):
        formats[fm[1]] = fm[2].lower()
    return local_size


def extract_inline_param_formats(raw_args: str, formats: dict[str, str]) -> None:
    for line in raw_args.splitlines():
        if "//" not in line:
            continue
        code_part, comment_part = line.split("//", 1)
        for fm in re.finditer(r"@format\s*\(\s*(\w+)\s*,\s*(\w+)\s*\)", comment_part):
            formats[fm[1]] = fm[2].lower()
        single = re.search(r"@format\s*\(\s*(\w+)\s*\)", comment_part)
        if single:
            # Attach format to the parameter name declared on this line before [[texture(...)]].
            pm = re.search(r"\b(\w+)\s*\[\[texture\(\d+\)\]\]", code_part)
            if pm:
                formats[pm[1]] = single[1].lower()


def parse_metal(raw_src: str) -> tuple[str, list[Entry]]:
    """Extract all vertex/fragment/kernel entry points and their directives."""
    # Remove block comments (keeping line boundaries) before scanning directives.
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m[0].count("\n"), raw_src, flags=re.S)
    entries: list[Entry] = []
    entry_spans: list[tuple[int, int]] = []

    entry_head = re.compile(r"^\s*(vertex|fragment|kernel)\s+(\w+)\s+(\w+)\s*\(")
    i = 0
    n = len(src)
    pending_local = None
    pending_formats: dict[str, str] = {}

    while i < n:
        nl = src.find("\n", i)
        line_end = n if nl == -1 else nl
        line = src[i:line_end]
        stripped = line.strip()

        if not stripped:
            i = line_end + 1
            continue
        if stripped.startswith("//"):
            pending_local = parse_directives_from_comment(stripped, pending_local, pending_formats)
            i = line_end + 1
            continue

        m = entry_head.match(line)
        if m:
            stage, result, name = m.groups()
            open_paren = i + m.end() - 1
            close_paren = find_matching(src, open_paren, "(", ")")
            raw_args = src[open_paren + 1:close_paren]
            formats = dict(pending_formats)
            extract_inline_param_formats(raw_args, formats)

            # Advance past whitespace/comments to opening brace of body.
            j = close_paren + 1
            while j < n:
                if src[j].isspace():
                    j += 1
                elif src[j:j + 2] == "//":
                    end_c = src.find("\n", j + 2)
                    j = n if end_c == -1 else end_c + 1
                else:
                    break
            if j >= n or src[j] != "{":
                raise ValueError(f"Expected '{{' starting body of {stage} {name}")
            close_brace = find_matching(src, j, "{", "}")
            raw_body = src[j + 1:close_brace]
            entries.append(Entry(
                stage=stage,
                result=result,
                name=name,
                args=strip_comments_and_headers(raw_args),
                body=strip_comments_and_headers(raw_body),
                local_size=pending_local,
                formats=formats,
            ))
            entry_spans.append((i, close_brace + 1))
            pending_local = None
            pending_formats = {}
            i = close_brace + 1
            continue

        # Any non-comment, non-entry code resets pending directives.
        pending_local = None
        pending_formats = {}
        # Skip past top-level braces cleanly so indented lines inside helpers/structs
        # don't interact with directive tracking.
        brace_idx = line.find("{")
        if brace_idx != -1 and "//" not in line[:brace_idx]:
            close_brace = find_matching(src, i + brace_idx, "{", "}")
            i = close_brace + 1
        else:
            i = line_end + 1

    # Remove entry spans from source to form shared code.
    pieces: list[str] = []
    cur = 0
    for start, end in entry_spans:
        pieces.append(src[cur:start])
        cur = end
    pieces.append(src[cur:])
    shared = strip_comments_and_headers("".join(pieces))

    clean_all = strip_comments_and_headers(raw_src)
    expected = len(re.findall(r"^\s*(?:vertex|fragment|kernel)\b", clean_all, re.M))
    if not entries or len(entries) != expected:
        raise ValueError(f"Unsupported entry point in Metal source (parsed {len(entries)}, found {expected})")
    return shared, entries


def parse_helpers(shared: str) -> list[Helper]:
    """Locate top-level helper functions in shared code for sampler & derivative analysis."""
    helpers: list[Helper] = []
    i = 0
    n = len(shared)
    depth = 0
    fn_re = re.compile(r"(?:(?:static|inline)\s+)*(\w+)\s+(\w+)\s*\(")

    while i < n:
        c = shared[i]
        if c == "{":
            depth += 1
            i += 1
            continue
        if c == "}":
            depth -= 1
            i += 1
            continue
        if depth != 0:
            i += 1
            continue

        # Skip whitespace
        if c.isspace():
            i += 1
            continue

        # Skip preprocessor directives line-by-line (respecting \ continuations).
        if c == "#":
            while i < n:
                nl = shared.find("\n", i)
                if nl == -1:
                    i = n
                    break
                line_end = nl
                i = nl + 1
                if not shared[:line_end].rstrip().endswith("\\"):
                    break
            continue

        # Skip struct / constant / const declarations (including `static constant ...`)
        if re.match(r"(?:static\s+)?(?:struct|constant|const)\b", shared[i:]):
            semi = shared.find(";", i)
            brace = shared.find("{", i)
            if brace != -1 and (semi == -1 or brace < semi):
                end_b = find_matching(shared, brace, "{", "}")
                semi2 = shared.find(";", end_b)
                i = (semi2 + 1) if semi2 != -1 else (end_b + 1)
            else:
                i = (semi + 1) if semi != -1 else n
            continue

        m = fn_re.match(shared, i)
        if m:
            ret, name = m.groups()
            open_p = m.end() - 1
            close_p = find_matching(shared, open_p, "(", ")")
            j = close_p + 1
            while j < n and shared[j].isspace():
                j += 1
            if j < n and shared[j] == "{":
                close_b = find_matching(shared, j, "{", "}")
                params_raw = shared[open_p + 1:close_p]
                body = shared[j + 1:close_b]
                sampler_pos: list[int] = []
                tex_env: dict[str, TexInfo] = {}
                has_rw_tex = False
                for idx, p in enumerate(split_delim(params_raw, ",", track_angles=True)):
                    # Check sampler parameter
                    if re.match(r"^(?:const\s+)?sampler\s+\w+$", p):
                        sampler_pos.append(idx)
                        continue
                    tm = re.match(r"^(?:(?:const|thread)\s+)?((?:texture|depth)\w+\s*<[^>]+>)\s+(\w+)$", p)
                    if tm:
                        info = parse_tex_type(tm[1])
                        if info:
                            tex_env[tm[2]] = info
                            if info.kind in ("wo_tex", "rw_tex"):
                                has_rw_tex = True
                helpers.append(Helper(
                    start=i, end=close_b + 1, ret=ret, name=name,
                    params_raw=params_raw, body=body,
                    sampler_positions=sampler_pos, tex_env=tex_env,
                    frag_only=bool(FRAG_ONLY_RE.search(body)),
                    comp_only=bool(COMP_ONLY_RE.search(body)) or has_rw_tex,
                ))
                i = close_b + 1
                continue

        # Advance to next semicolon or newline if unrecognized top-level token.
        nxt = shared.find(";", i)
        i = (nxt + 1) if nxt != -1 else n

    # Transitive closure: any helper calling a stage-restricted helper inherits its restriction.
    for attr in ("frag_only", "comp_only"):
        changed = True
        while changed:
            changed = False
            restricted = {h.name for h in helpers if getattr(h, attr)}
            if not restricted:
                break
            pat = re.compile(r"\b(?:" + "|".join(re.escape(nm) for nm in restricted) + r")\s*\(")
            for h in helpers:
                if not getattr(h, attr) and pat.search(h.body):
                    setattr(h, attr, True)
                    changed = True
    return helpers


def translate_ident(ident: str) -> str:
    return TYPES.get(ident, ident)


def translate_barriers(code: str) -> str:
    def repl(m: re.Match) -> str:
        flags = m[1]
        has_tg = "mem_threadgroup" in flags or "mem_device_and_threadgroup" in flags
        has_dev = "mem_device" in flags or "mem_device_and_threadgroup" in flags
        has_tex = "mem_texture" in flags
        stmts: list[str] = []
        if has_tg:
            stmts.append("memoryBarrierShared();")
        if has_dev:
            stmts.append("memoryBarrierBuffer(); memoryBarrierImage();")
        elif has_tex:
            stmts.append("memoryBarrierImage();")
        stmts.append("barrier();")
        if len(stmts) == 1:
            return stmts[0]
        return "{ " + " ".join(stmts) + " }"

    return re.sub(r"\bthreadgroup_barrier\s*\(([^)]*)\)\s*;", repl, code)


def replace_call(code: str, pattern: re.Pattern, transform) -> str:
    """Replace matched function/method calls using balanced-paren argument extraction.

    Recursively transforms inner arguments first so nested calls work cleanly.
    """
    out: list[str] = []
    pos = 0
    n = len(code)
    while pos < n:
        m = pattern.search(code, pos)
        if not m:
            out.append(code[pos:])
            break
        open_p = m.end() - 1
        close_p = find_matching(code, open_p, "(", ")")
        raw_inner = code[open_p + 1:close_p]
        raw_args = split_delim(raw_inner, ",", track_angles=False)
        rec_args = [replace_call(a, pattern, transform) for a in raw_args]
        replacement = transform(m, rec_args)
        if replacement is None:
            # Leave outer call untouched, keep recursively transformed inner args.
            out.append(code[pos:open_p + 1])
            out.append(", ".join(rec_args))
            out.append(")")
        else:
            out.append(code[pos:m.start()])
            out.append(replacement)
        pos = close_p + 1
    return "".join(out)


ATOMICS_RE = re.compile(
    r"(?<![.\w])(atomic_fetch_(?:add|sub|min|max|and|or|xor)_explicit|"
    r"atomic_exchange_explicit|atomic_load_explicit|atomic_store_explicit)\s*\("
)


def translate_atomics(code: str) -> str:
    def strip_addr(expr: str) -> str:
        e = expr.strip()
        return e[1:].strip() if e.startswith("&") else e

    def xform(m: re.Match, args: list[str]) -> str:
        fn = m[1]
        target = strip_addr(args[0])
        if fn == "atomic_fetch_add_explicit":
            return f"atomicAdd({target}, {args[1]})"
        if fn == "atomic_fetch_sub_explicit":
            return f"atomicAdd({target}, -({args[1]}))"
        if fn == "atomic_fetch_min_explicit":
            return f"atomicMin({target}, {args[1]})"
        if fn == "atomic_fetch_max_explicit":
            return f"atomicMax({target}, {args[1]})"
        if fn == "atomic_fetch_and_explicit":
            return f"atomicAnd({target}, {args[1]})"
        if fn == "atomic_fetch_or_explicit":
            return f"atomicOr({target}, {args[1]})"
        if fn == "atomic_fetch_xor_explicit":
            return f"atomicXor({target}, {args[1]})"
        if fn == "atomic_exchange_explicit":
            return f"atomicExchange({target}, {args[1]})"
        if fn == "atomic_load_explicit":
            return f"({target})"
        if fn == "atomic_store_explicit":
            return f"({target} = ({args[1]}))"
        raise ValueError(f"Unsupported atomic: {fn}")

    return replace_call(code, ATOMICS_RE, xform)


TEX_METHOD_RE = re.compile(
    r"\b(\w+)\.(sample_compare|sample|read|write|get_width|get_height|get_depth|get_array_size)\s*\("
)


def translate_texture_calls(code: str, tex_env: dict[str, TexInfo]) -> str:
    if not tex_env:
        return code

    def xform(m: re.Match, args: list[str]) -> str | None:
        obj, method = m[1], m[2]
        info = tex_env.get(obj)
        if info is None:
            return None

        if method == "sample_compare":
            # (smp, uv, [layer,] cmp)
            if info.dim == "2d_array" or len(args) == 4:
                return f"texture({obj}, vec4({args[1]}, {args[2]}, {args[3]}))"
            return f"texture({obj}, vec3({args[1]}, {args[2]}))"

        if method == "sample":
            # args[0] is sampler (combined in Vulkan/SDL3)
            rest = list(args[1:])
            if not rest:
                raise ValueError(f"Invalid .sample() call on {obj}")
            offset = None
            if re.match(r"^(?:int2|ivec2|int3|ivec3)\s*\(", rest[-1]):
                offset = rest.pop()
            is_arr = info.dim == "2d_array"
            coord = f"vec3({rest[0]}, float({rest[1]}))" if is_arr else rest[0]
            tail = rest[2:] if is_arr else rest[1:]
            if not tail:
                if offset:
                    return f"textureOffset({obj}, {coord}, {offset})"
                return f"texture({obj}, {coord})"
            mod = tail[0]
            grad_m = re.fullmatch(r"gradient2d\s*\((.*)\)", mod, re.S)
            lvl_m = re.fullmatch(r"level\s*\((.*)\)", mod, re.S)
            bias_m = re.fullmatch(r"bias\s*\((.*)\)", mod, re.S)
            if grad_m:
                dx_dy = split_delim(grad_m[1], ",", track_angles=False)
                if len(dx_dy) != 2:
                    raise ValueError(f"Expected 2 args in gradient2d({grad_m[1]})")
                dx, dy = dx_dy
                if offset:
                    return f"textureGradOffset({obj}, {coord}, {dx}, {dy}, {offset})"
                return f"textureGrad({obj}, {coord}, {dx}, {dy})"
            if lvl_m:
                lod = f"float({lvl_m[1].strip()})"
                if offset:
                    return f"textureLodOffset({obj}, {coord}, {lod}, {offset})"
                return f"textureLod({obj}, {coord}, {lod})"
            if bias_m:
                b = f"float({bias_m[1].strip()})"
                if offset:
                    return f"textureOffset({obj}, {coord}, {offset}, {b})"
                return f"texture({obj}, {coord}, {b})"
            raise ValueError(f"Unsupported .sample() modifier on {obj}: {mod!r}")

        if method == "read":
            if info.is_storage:
                if info.dim == "2d_array":
                    return f"imageLoad({obj}, ivec3(ivec2({args[0]}), int({args[1]})))"
                if info.dim == "3d":
                    return f"imageLoad({obj}, ivec3({args[0]}))"
                return f"imageLoad({obj}, ivec2({args[0]}))"
            # Sampled texture integer texel read -> texelFetch
            if info.dim == "2d_array":
                lod = f"int({args[2]})" if len(args) >= 3 else "0"
                return f"texelFetch({obj}, ivec3(ivec2({args[0]}), int({args[1]})), {lod})"
            if info.dim == "3d":
                lod = f"int({args[1]})" if len(args) >= 2 else "0"
                return f"texelFetch({obj}, ivec3({args[0]}), {lod})"
            lod = f"int({args[1]})" if len(args) >= 2 else "0"
            return f"texelFetch({obj}, ivec2({args[0]}), {lod})"

        if method == "write":
            if info.dim == "2d_array":
                return f"imageStore({obj}, ivec3(ivec2({args[1]}), int({args[2]})), {args[0]})"
            if info.dim == "3d":
                return f"imageStore({obj}, ivec3({args[1]}), {args[0]})"
            return f"imageStore({obj}, ivec2({args[1]}), {args[0]})"

        if method in ("get_width", "get_height", "get_depth", "get_array_size"):
            comp = {"get_width": "x", "get_height": "y", "get_depth": "z", "get_array_size": "z"}[method]
            if info.is_storage:
                return f"uint(imageSize({obj}).{comp})"
            lod = f"int({args[0]})" if args else "0"
            return f"uint(textureSize({obj}, {lod}).{comp})"

        return None

    return replace_call(code, TEX_METHOD_RE, xform)


def strip_sampler_call_args(code: str, sampler_positions: dict[str, list[int]]) -> str:
    funcs = {k: set(v) for k, v in sampler_positions.items() if v}
    if not funcs:
        return code
    pat = re.compile(r"(?<![.\w])(" + "|".join(re.escape(k) for k in funcs) + r")\s*\(")

    def xform(m: re.Match, args: list[str]) -> str:
        drop = funcs[m[1]]
        kept = [a for idx, a in enumerate(args) if idx not in drop]
        return f"{m[1]}({', '.join(kept)})"

    return replace_call(code, pat, xform)


USHORT_CALL_RE = re.compile(r"(?<![.\w])ushort\s*\(")
HALF_LIT_RE = re.compile(r"(?<![\w.])(\d+\.\d*|\.\d+|\d+)([eE][+-]?\d+)?[hH]\b")


def translate_half_literals(code: str) -> str:
    def repl(m: re.Match) -> str:
        mant, exp = m[1], m[2] or ""
        if "." in mant or exp:
            return mant + exp
        return mant + ".0"

    return HALF_LIT_RE.sub(repl, code)


def translate_as_type(code: str) -> str:
    def repl(m: re.Match) -> str:
        if m[1] == "half2":
            return "_as_half2"
        target = translate_ident(m[1])
        return f"_as_{target}"

    return re.sub(r"\bas_type\s*<\s*(\w+)\s*>", repl, code)


def translate_tex_type_tokens(code: str) -> str:
    def repl(m: re.Match) -> str:
        info = parse_tex_type(m[0])
        if not info:
            return m[0]
        if info.kind == "ro_tex":
            return f"readonly {info.glsl_type()}"
        if info.kind == "wo_tex":
            return f"writeonly {info.glsl_type()}"
        return info.glsl_type()

    return re.sub(
        r"\b(?:texture2d|texture2d_array|texture3d|texturecube|depth2d|depth2d_array)\s*<[^>]+>",
        repl, code,
    )


def translate_code(
    code: str,
    tex_env: dict[str, TexInfo] | None = None,
    sampler_positions: dict[str, list[int]] | None = None,
) -> str:
    s = code.replace("metal::", "")
    s = translate_barriers(s)
    s = translate_atomics(s)
    if tex_env:
        s = translate_texture_calls(s, tex_env)
    if sampler_positions:
        s = strip_sampler_call_args(s, sampler_positions)

    # Preserve exact 16-bit unsigned truncation semantics for Metal ushort(x).
    s = replace_call(s, USHORT_CALL_RE, lambda _m, a: f"(uint({a[0]}) & 65535u)")
    s = translate_as_type(s)
    s = translate_half_literals(s)

    # Address space & reference qualifiers
    s = re.sub(r"\b(?:const\s+constant|constant\s+const|constant)\s+(\w+)\s*&\s*", r"\1 ", s)
    s = re.sub(r"\b(?:const\s+thread|thread\s+const)\s+(\w+)\s*&\s*", r"\1 ", s)
    s = re.sub(r"\bthread\s+(\w+)\s*&\s*", r"inout \1 ", s)
    s = re.sub(r"\bthread\s+", "", s)
    s = re.sub(r"\bconstant\s+", "const ", s)
    s = re.sub(r"\bstatic\s+", "", s)
    s = re.sub(r"\binline\s+", "", s)
    s = re.sub(r"\s*\[\[[^\]]*\]\]", "", s)
    s = re.sub(r"\b(\w+)\s*->\s*(\w+)\b", r"\1[0].\2", s)

    # Existing vector relational checks from src/shaders.metal
    s = (s.replace("any(local < -0.001)", "any(lessThan(local, vec3(-0.001)))")
          .replace("any(local > size + 0.001)", "any(greaterThan(local, size + 0.001))")
          .replace("all(abs(away) < 16)", "all(lessThan(abs(away), ivec2(16)))")
          .replace("discard_fragment()", "discard"))

    # Texture template types (e.g. in helper signatures) before identifier replacement
    s = translate_tex_type_tokens(s)

    # Types, math aliases, and GLSL reserved keywords
    s = re.sub(r"\b\w+\b", lambda m: TYPES.get(m[0], m[0]), s)
    return s


def render_shared(shared: str, helpers: list[Helper], stage: str, sampler_positions: dict[str, list[int]]) -> str:
    pieces: list[str] = []
    cur = 0
    for h in helpers:
        pieces.append(translate_code(shared[cur:h.start], None, sampler_positions))
        cur = h.end
        if h.frag_only and stage != "fragment":
            continue
        if h.comp_only and stage != "kernel":
            continue
        raw_params = split_delim(h.params_raw, ",", track_angles=True)
        drop = set(sampler_positions[h.name])
        kept_params = [translate_code(p, None, None) for idx, p in enumerate(raw_params) if idx not in drop]
        ret_glsl = translate_ident(h.ret)
        body_glsl = translate_code(h.body, h.tex_env, sampler_positions)
        pieces.append(f"{ret_glsl} {h.name}({', '.join(kept_params)}) {{{body_glsl}}}")
    pieces.append(translate_code(shared[cur:], None, sampler_positions))
    return "".join(pieces)


def validate_image_format(tex_name: str, entry_name: str, info: TexInfo, fmt: str | None) -> str:
    if not fmt:
        raise ValueError(
            f"Storage texture '{tex_name}' in '{entry_name}' requires // @format({tex_name}, <fmt>)"
        )
    if info.elem == "float":
        if fmt not in FLOAT_IMAGE_FORMATS:
            raise ValueError(f"Image format '{fmt}' does not match float texture '{tex_name}' in '{entry_name}'")
    elif info.elem == "uint":
        if fmt not in UINT_IMAGE_FORMATS:
            raise ValueError(f"Image format '{fmt}' does not match uint texture '{tex_name}' in '{entry_name}'")
    elif info.elem == "int":
        if fmt not in INT_IMAGE_FORMATS:
            raise ValueError(f"Image format '{fmt}' does not match int texture '{tex_name}' in '{entry_name}'")
    return fmt


@dataclass
class ParsedParam:
    category: str   # builtin, stage_in, ubo, ro_buf, rw_buf, sampled, ro_tex, wo_tex, rw_tex, sampler
    typ: str
    var: str        # original Metal parameter name
    tag: str
    slot: int | None = None
    tex: TexInfo | None = None


def parse_entry_param(arg: str) -> ParsedParam:
    tm = re.search(r"(\[\[[^\]]+\]\])\s*$", arg)
    if not tm:
        raise ValueError(f"Missing Metal attribute tag on parameter: {arg!r}")
    tag = tm[1].strip()
    decl = arg[:tm.start()].strip()

    # Check texture parameter: texture2d<float, access::read> name
    tex_m = re.match(r"^((?:texture|depth)\w+\s*<[^>]+>)\s+(\w+)$", decl)
    if tex_m:
        info = parse_tex_type(tex_m[1])
        if not info:
            raise ValueError(f"Unsupported texture parameter: {arg!r}")
        sm = re.fullmatch(r"\[\[texture\((\d+)\)\]\]", tag)
        if not sm:
            raise ValueError(f"Expected [[texture(N)]] on {arg!r}")
        return ParsedParam(category=info.kind, typ=tex_m[1], var=tex_m[2], tag=tag, slot=int(sm[1]), tex=info)

    # Sampler parameter
    smp_m = re.match(r"^(?:const\s+)?sampler\s+(\w+)$", decl)
    if smp_m:
        sm = re.fullmatch(r"\[\[sampler\((\d+)\)\]\]", tag)
        if not sm:
            raise ValueError(f"Expected [[sampler(N)]] on {arg!r}")
        return ParsedParam(category="sampler", typ="sampler", var=smp_m[1], tag=tag, slot=int(sm[1]))

    # Buffer parameter: constant T &name | device [const] T *name | const device T *name
    buf_m = re.fullmatch(r"\[\[buffer\((\d+)\)\]\]", tag)
    if buf_m:
        slot = int(buf_m[1])
        # Extract trailing variable name
        vm = re.search(r"(\w+)\s*$", decl)
        if not vm:
            raise ValueError(f"Cannot parse buffer parameter: {arg!r}")
        var = vm[1]
        prefix = decl[:vm.start()].strip()
        is_ptr = "*" in prefix
        is_ref = "&" in prefix
        tokens = re.sub(r"[*&]", " ", prefix).split()
        is_const = "const" in tokens
        addr = "constant" if "constant" in tokens else ("device" if "device" in tokens else "")
        typ_tokens = [t for t in tokens if t not in ("constant", "device", "const")]
        if len(typ_tokens) != 1:
            raise ValueError(f"Cannot parse buffer element type in: {arg!r}")
        typ = typ_tokens[0]
        if addr == "constant" or (is_ref and addr != "device"):
            return ParsedParam(category="ubo", typ=typ, var=var, tag=tag, slot=slot)
        if addr == "device" and is_ptr:
            cat = "ro_buf" if is_const else "rw_buf"
            return ParsedParam(category=cat, typ=typ, var=var, tag=tag, slot=slot)
        raise ValueError(f"Unsupported buffer parameter qualifier: {arg!r}")

    # Stage_in / builtin scalar or vector parameter
    parts = decl.split()
    if len(parts) < 2:
        raise ValueError(f"Cannot parse parameter: {arg!r}")
    var = parts[-1]
    typ = parts[-2]
    if tag == "[[stage_in]]":
        return ParsedParam(category="stage_in", typ=typ, var=var, tag=tag)
    return ParsedParam(category="builtin", typ=typ, var=var, tag=tag)


def hoist_threadgroup_decls(body: str) -> tuple[list[str], str]:
    decls: list[str] = []

    def repl(m: re.Match) -> str:
        decls.append(m[1].strip())
        return ""

    new_body = re.sub(r"\bthreadgroup\s+([^;]+);", repl, body)
    return decls, new_body


def translate_entry(
    shared: str,
    helpers: list[Helper],
    structs: dict[str, str],
    entry: Entry,
) -> str:
    stage = entry.stage
    is_vertex = stage == "vertex"
    is_frag = stage == "fragment"
    is_comp = stage == "kernel"

    if is_comp and entry.local_size is None:
        raise ValueError(f"Compute kernel '{entry.name}' requires // @local_size(x, y, z)")

    code = ["#version 450"]
    if is_comp:
        lx, ly, lz = entry.local_size
        code.append(f"layout(local_size_x = {lx}, local_size_y = {ly}, local_size_z = {lz}) in;")
    code.append(PREAMBLE)
    # A Frame passed by value through helpers spills to thread-local memory on Vulkan.
    # Keep the uniform in its block and omit this parameter at both declarations and calls.
    sampler_positions = {h.name: list(h.sampler_positions) for h in helpers}
    frame = re.search(r"constant\s+Frame\s*&\s*f\s*\[\[buffer\(0\)\]\]", entry.args)
    if frame:
        for h in helpers:
            for idx, param in enumerate(split_delim(h.params_raw, ",", track_angles=True)):
                if re.fullmatch(r"constant\s+Frame\s*&\s*f", param.strip()):
                    sampler_positions[h.name].append(idx)
    common = render_shared(shared, helpers, stage, sampler_positions)
    if frame:
        ubo = f"layout(std140, set={1 if is_vertex else 3}, binding=0) uniform U0 {{ Frame f; }};"
        common = re.sub(r"(struct Frame\s*\{[^}]+\};)", r"\1\n" + ubo, common, count=1)
    code.append(common)

    inputs: list[str] = []
    outputs: list[str] = []

    def emit_struct_io(typename: str, incoming: bool) -> str:
        values: list[str] = []
        location = 0
        is_varying = (is_vertex and not incoming) or (is_frag and incoming)
        for member in structs[typename].split(";"):
            member = member.strip()
            if not member:
                continue
            # Support single or comma-separated fields of one type (e.g. `float2 a, b;`)
            m_type = re.match(r"^(\w+)\s+(.*)$", member, re.S)
            if not m_type:
                raise ValueError(f"Cannot parse struct member: {member!r}")
            raw_t, rest = m_type[1], m_type[2]
            glsl_t = translate_ident(raw_t)
            for item in split_delim(rest, ",", track_angles=False):
                tags = re.findall(r"\[\[[^\]]+\]\]", item)
                field = re.sub(r"\[\[[^\]]+\]\]", "", item).strip()
                glsl_field = translate_ident(field)
                if "[[position]]" in tags:
                    values.append("gl_FragCoord")
                    if not incoming:
                        outputs.append(f"gl_Position = v.{glsl_field};")
                elif "[[clip_distance]]" in tags:
                    values.append("0.0")
                    if not incoming:
                        outputs.append(f"gl_ClipDistance[0] = v.{glsl_field};")
                elif any(t.startswith("[[depth(") for t in tags):
                    values.append("0.0")
                    if not incoming:
                        outputs.append(f"gl_FragDepth = v.{glsl_field};")
                else:
                    attr = next((re.search(r"attribute\((\d+)\)", t) for t in tags if "attribute(" in t), None)
                    col_m = next((re.search(r"color\((\d+)\)", t) for t in tags if "color(" in t), None)
                    if attr:
                        slot = int(attr[1])
                    elif col_m:
                        slot = int(col_m[1])
                    else:
                        slot = location
                    needs_flat = is_varying and ("[[flat]]" in tags or glsl_t in INT_GLSL_TYPES)
                    qualifier = "flat " if needs_flat else ""
                    if is_varying and "[[centroid_perspective]]" in tags:
                        qualifier = "centroid "
                    direction = "in" if incoming else "out"
                    var = f"{direction}_{glsl_field}"
                    code.append(f"layout(location={slot}) {qualifier}{direction} {glsl_t} {var};")
                    values.append(var)
                    if not incoming:
                        outputs.append(f"{var} = v.{glsl_field};")
                    location += 1
        return f"{typename}({', '.join(values)})"

    # Parse all entry parameters
    raw_params = split_delim(entry.args, ",", track_angles=True) if entry.args.strip() else []
    params = [parse_entry_param(a) for a in raw_params]

    # Group resource parameters by class and validate SDL3 MSL slot ordering
    sampled = [p for p in params if p.category == "sampled"]
    ro_tex = [p for p in params if p.category == "ro_tex"]
    rw_tex = [p for p in params if p.category in ("wo_tex", "rw_tex")]
    ubos = [p for p in params if p.category == "ubo"]
    ro_buf = [p for p in params if p.category == "ro_buf"]
    rw_buf = [p for p in params if p.category == "rw_buf"]

    if not is_comp and (rw_tex or rw_buf):
        raise ValueError(f"Graphics shader '{entry.name}' cannot bind read-write storage resources")

    def check_unique(items: list[ParsedParam], kind_label: str) -> None:
        seen_slots: set[int] = set()
        for it in items:
            if it.slot in seen_slots:
                raise ValueError(f"Duplicate MSL {kind_label}({it.slot}) in '{entry.name}'")
            seen_slots.add(it.slot)

    check_unique(sampled + ro_tex + rw_tex, "texture")
    check_unique(ubos + ro_buf + rw_buf, "buffer")

    def check_order(earlier: list[ParsedParam], later: list[ParsedParam], desc: str) -> None:
        if earlier and later and max(p.slot for p in earlier) >= min(p.slot for p in later):
            raise ValueError(f"SDL3 MSL slot ordering violated in '{entry.name}': {desc}")

    check_order(sampled, ro_tex, "sampled textures must precede RO storage textures")
    check_order(sampled + ro_tex, rw_tex, "sampled/RO textures must precede RW storage textures")
    check_order(ubos, ro_buf, "uniform buffers must precede RO storage buffers")
    check_order(ubos + ro_buf, rw_buf, "uniform/RO buffers must precede RW storage buffers")

    # Compute SDL3 SPIR-V binding offsets (SDL_gpu.h:2606-2627, 2704-2739)
    n_ro_tex_end = max((p.slot for p in sampled + ro_tex), default=-1) + 1
    n_rw_tex = (max(p.slot for p in rw_tex) + 1 - n_ro_tex_end) if rw_tex else 0
    n_ubo_end = max((p.slot for p in ubos), default=-1) + 1
    n_ro_buf_end = (max(p.slot for p in ro_buf) + 1) if ro_buf else n_ubo_end

    ro_set = 0 if (is_vertex or is_comp) else 2
    ubo_set = 1 if is_vertex else (3 if is_frag else 2)

    tex_env: dict[str, TexInfo] = {}

    for p in params:
        glsl_var = translate_ident(p.var)
        if p.category == "stage_in":
            inputs.append(f"{p.typ} {glsl_var} = {emit_struct_io(p.typ, True)};")
        elif p.category == "sampler":
            continue
        elif p.category == "builtin":
            if p.tag in ("[[vertex_id]]", "[[instance_id]]"):
                idx = "gl_VertexIndex" if p.tag == "[[vertex_id]]" else "gl_InstanceIndex"
                inputs.append(f"uint {glsl_var} = uint({idx});")
            elif p.tag == "[[front_facing]]":
                inputs.append(f"bool {glsl_var} = gl_FrontFacing;")
            elif p.tag in COMPUTE_BUILTINS:
                builtin_expr, is_vec3 = COMPUTE_BUILTINS[p.tag]
                glsl_t = translate_ident(p.typ)
                if not is_vec3:
                    inputs.append(f"{glsl_t} {glsl_var} = {builtin_expr};")
                elif glsl_t == "uvec3":
                    inputs.append(f"uvec3 {glsl_var} = {builtin_expr};")
                elif glsl_t == "uvec2":
                    inputs.append(f"uvec2 {glsl_var} = {builtin_expr}.xy;")
                elif glsl_t == "uint":
                    inputs.append(f"uint {glsl_var} = {builtin_expr}.x;")
                else:
                    raise ValueError(f"Unsupported type '{p.typ}' for {p.tag} in '{entry.name}'")
            else:
                raise ValueError(f"Unsupported attribute {p.tag} in '{entry.name}'")
        elif p.category == "ubo":
            if frame and p.typ == "Frame" and p.var == "f" and p.slot == 0:
                continue
            glsl_t = translate_ident(p.typ)
            code.append(f"layout(std140, set={ubo_set}, binding={p.slot}) uniform U{p.slot} {{ {glsl_t} {glsl_var}; }};")
        elif p.category == "sampled":
            tex_env[p.var] = p.tex
            code.append(f"layout(set={ro_set}, binding={p.slot}) uniform {p.tex.glsl_type()} {glsl_var};")
        elif p.category == "ro_tex":
            tex_env[p.var] = p.tex
            fmt = validate_image_format(p.var, entry.name, p.tex, entry.formats.get(p.var))
            code.append(f"layout(set={ro_set}, binding={p.slot}, {fmt}) readonly uniform {p.tex.glsl_type()} {glsl_var};")
        elif p.category in ("wo_tex", "rw_tex"):
            tex_env[p.var] = p.tex
            fmt = validate_image_format(p.var, entry.name, p.tex, entry.formats.get(p.var))
            binding = p.slot - n_ro_tex_end
            qual = "writeonly " if p.category == "wo_tex" else ""
            code.append(f"layout(set=1, binding={binding}, {fmt}) {qual}uniform {p.tex.glsl_type()} {glsl_var};")
        elif p.category == "ro_buf":
            binding = n_ro_tex_end + (p.slot - n_ubo_end)
            glsl_t = translate_ident(p.typ)
            code.append(f"layout(std430, set={ro_set}, binding={binding}) readonly buffer _ssbo_{glsl_var} {{ {glsl_t} {glsl_var}[]; }};")
        elif p.category == "rw_buf":
            binding = n_rw_tex + (p.slot - n_ro_buf_end)
            glsl_t = translate_ident(p.typ)
            code.append(f"layout(std430, set=1, binding={binding}) buffer _ssbo_{glsl_var} {{ {glsl_t} {glsl_var}[]; }};")
        else:
            raise ValueError(f"Unhandled parameter category {p.category} in '{entry.name}'")

    # Hoist threadgroup shared declarations to file scope for compute kernels.
    body = entry.body
    if is_comp:
        tg_decls, body = hoist_threadgroup_decls(body)
        for decl in tg_decls:
            code.append(f"shared {translate_code(decl)};")

    translated_body = translate_code(body, tex_env, sampler_positions)
    result_glsl = translate_ident(entry.result)

    if is_vertex:
        emit_struct_io(entry.result, False)
        call = f"{result_glsl} v = {entry.name}();"
    elif is_frag and entry.result != "void":
        if entry.result in structs:
            emit_struct_io(entry.result, False)
            call = f"{result_glsl} v = {entry.name}();"
        else:
            code.append(f"layout(location=0) out {result_glsl} colour;")
            call = f"colour = {entry.name}();"
    else:
        call = f"{entry.name}();"

    code.extend([
        f"{result_glsl} {entry.name}() {{",
        *inputs,
        translated_body,
        "}",
        "void main() {",
        call,
        *outputs,
        "}",
    ])
    return "\n".join(code) + "\n"


def translate_source(metal_src: str) -> dict[str, tuple[str, str]]:
    """Translate a Metal source string into {entry_name: (stage_ext, glsl_code)}."""
    shared, entries = parse_metal(metal_src)
    structs = dict(re.findall(r"struct\s+(\w+)\s*\{([^}]+)\}\s*;", shared))
    helpers = parse_helpers(shared)
    out: dict[str, tuple[str, str]] = {}
    for e in entries:
        out[e.name] = (STAGE_EXT[e.stage], translate_entry(shared, helpers, structs, e))
    return out


def compile_glsl(
    glsl_code: str,
    stage_ext: str,
    spv_path: Path,
    glsl_path: Path,
    disassemble: bool = False,
) -> str:
    glslang = find_glslang()
    spv_path.unlink(missing_ok=True)
    glsl_path.write_text(glsl_code)
    cmd = [glslang, "-V", "-S", stage_ext, "-o", str(spv_path), str(glsl_path)]
    if disassemble:
        cmd.insert(1, "-H")
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(
            f"glslangValidator failed for {glsl_path} (-S {stage_ext}):\n{res.stdout}{res.stderr}"
        )
    return res.stdout


def build_spirv(src_path: Path = Path("src/shaders.metal"), dest: Path = Path("build/spirv")) -> list[Path]:
    dest.mkdir(parents=True, exist_ok=True)
    translated = translate_source(src_path.read_text())
    glslang = find_glslang()
    built: list[Path] = []
    keep_stems = set(translated.keys())
    for name, (ext, code) in translated.items():
        path = dest / f"{name}.{ext}"
        spv = dest / f"{name}.spv"
        built.append(spv)
        if path.exists() and path.read_text() == code and spv.exists() and spv.stat().st_size:
            continue
        spv.unlink(missing_ok=True)
        path.write_text(code)
        subprocess.run([glslang, "-V", "-S", ext, "-o", str(spv), str(path)], check=True)
    for spv in dest.glob("*.spv"):
        if spv.stem not in keep_stems:
            spv.unlink()
    for ext in ("vert", "frag", "comp"):
        for src_file in dest.glob(f"*.{ext}"):
            if src_file.stem not in keep_stems or translated[src_file.stem][0] != ext:
                src_file.unlink()
    return built


def main():
    build_spirv()


if __name__ == "__main__":
    main()
