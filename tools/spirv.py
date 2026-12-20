"""Build the offscreen Vulkan shaders from Odincraft's shaders.metal.

Only translates the subset used here. Keep the functions themselves in Metal.
Derive vertex attributes, interpolants and SDL GPU descriptor sets from the
signatures. Leave generated GLSL beside each module for compiler diagnostics.
"""
from pathlib import Path
import re
import subprocess

TYPES = {
    "float4x4": "mat4", "short4": "ivec4", "ushort4": "uvec4", "ushort2": "uvec2",
    "texture2d<float>": "sampler2D", "depth2d_array<float>": "sampler2DArrayShadow",
    "texture2d_array<float>": "sampler2DArray", "dfdx": "dFdx", "dfdy": "dFdy",
    "rsqrt": "inversesqrt",
    "in": "stageIn", "patch": "mossPatch", "packed": "bits",
}
for metal, glsl in [("float", "vec"), ("int", "ivec"), ("uint", "uvec")]:
    for n in "234":
        TYPES[metal + n] = glsl + n


def translate(s):
    s = re.sub(r"\b\w+(?:<float>)?", lambda m: TYPES.get(m[0], m[0]), s)
    s = re.sub(r"constant (\w+) &", r"\1 ", s)
    s = s.replace("constant ", "const ").replace("static ", "")
    s = re.sub(r" \[\[.*?\]\]", "", s)
    # SDL binds a combined sampler per texture. Both cloud inputs use g.linear.
    s = re.sub(r"(\w+)\.sample\(\w+, ([^,]+), ([^,]+), gradient2d\(([^)]+)\)\)", r"textureGrad(\1, vec3(\2, \3), \4)", s)
    s = re.sub(r"(\w+)\.sample\(\w+, ([^,]+), ([^,]+), level\(([^)]+)\)\)", r"textureLod(\1, vec3(\2, \3), \4)", s)
    s = re.sub(r"(\w+)\.sample\(\w+, ", r"texture(\1, ", s)
    s = re.sub(r"(\w+)\.sample_compare\(\w+, (.*)\);", r"texture(\1, vec4(\2));", s)
    s = re.sub(r", (?:sampler )?(?:\w+_)?smp\b", "", s)
    return (s.replace("uint(ushort(q.a.w))", "(uint(q.a.w) & 65535u)")
             .replace("any(local < -0.001)", "any(lessThan(local, vec3(-0.001)))")
             .replace("any(local > size + 0.001)", "any(greaterThan(local, size + 0.001))")
             .replace("all(abs(away) < 16)", "all(lessThan(abs(away), ivec2(16)))")
             .replace("simulated.read(uvec2(chunk & 31))", "texelFetch(simulated, chunk & 31, 0)")
             .replace("discard_fragment()", "discard"))


def shader(shared, structs, stage, result, name, args, body, early_z=False):
    vertex = stage == "vertex"
    # GLSL disallows derivatives in a vertex module, even in unused functions.
    if vertex:
        shared = re.sub(r"^static \w+ (?:outlined|water_shade)\(.*?^}", "", shared, flags=re.M | re.S)
    uses_frame = "constant Frame &f" in args
    if uses_frame:
        # Read Frame directly from the uniform block instead of copying the 624-byte struct
        # by value into every helper function (which causes dynamic-index register spills).
        shared = re.sub(r",\s*constant Frame &f\b", "", shared)
        shared = re.sub(r",\s*f(?=[,\)])", "", shared)
        body = re.sub(r",\s*f(?=[,\)])", "", body)
        ubo = f"layout(std140,set={1 if vertex else 3},binding=0) uniform U0 {{ Frame f; }};"
        shared = re.sub(r"(struct Frame \{[^}]+\};)", r"\1\n" + ubo, shared, count=1)
    else:
        shared = re.sub(r"^static \w+ \w+\([^)]*constant Frame &f.*?^}", "", shared, flags=re.M | re.S)
    code = ["#version 450", "#define saturate(x) clamp((x), 0.0, 1.0)"]
    if early_z:
        code.append("layout(early_fragment_tests) in;")
    code.append(translate(shared))
    inputs = []
    outputs = []

    def fields(typename, incoming):
        values = []
        location = 0
        for member in structs[typename].split(";"):
            if not member.strip():
                continue
            t, field, *tags = member.split()
            if "[[position]]" in tags:
                values.append("gl_FragCoord")
                if not incoming:
                    outputs.append(f"gl_Position = v.{field};")
            elif "[[clip_distance]]" in tags:
                values.append("0.0")
                if not incoming:
                    outputs.append(f"gl_ClipDistance[0] = v.{field};")
            else:
                attr = re.search(r"attribute\((\d+)\)", member)
                slot = int(attr[1]) if attr else location
                flat = "flat " if "[[flat]]" in tags else ""
                direction = "in" if incoming else "out"
                var = f"{direction}_{field}"
                code.append(f"layout(location={slot}) {flat}{direction} {translate(t)} {var};")
                values.append(var)
                if not incoming:
                    outputs.append(f"{var} = v.{field};")
                location += 1
        return f"{typename}({', '.join(values)})"

    # Vertex storage buffers use set 0, vertex uniforms set 1, fragment textures/storage set 2, fragment uniforms set 3.
    storage_slot = 0
    for arg in args.split(",") if args else []:
        s_arg = arg.strip()
        if "device " in s_arg:
            m = re.fullmatch(r"(?:const\s+)?device\s+(\w+)\s*\*\s*(\w+)\s*\[\[buffer\((\d+)\)\]\]", s_arg)
            if not m:
                raise ValueError(arg)
            typ, var, _ = m.groups()
            var = translate(var)
            code.append(f"layout(std430,set={0 if vertex else 2},binding={storage_slot}) readonly buffer S{storage_slot} {{ {translate(typ)} {var}[]; }};")
            storage_slot += 1
            continue
        typ, var, tag = arg.replace("constant ", "").replace("&", "").split()
        var = translate(var)
        if tag == "[[stage_in]]":
            inputs.append(f"{typ} {var} = {fields(typ, True)};")
        elif tag in ("[[vertex_id]]", "[[instance_id]]"):
            index = "gl_VertexIndex" if tag == "[[vertex_id]]" else "gl_InstanceIndex"
            inputs.append(f"uint {var} = uint({index});")
        elif tag == "[[front_facing]]":
            inputs.append(f"bool {var} = gl_FrontFacing;")
        else:
            kind, slot = re.fullmatch(r"\[\[(\w+)\((\d+)\)\]\]", tag).groups()
            if kind == "buffer":
                if uses_frame and typ == "Frame" and var == "f" and slot == "0":
                    continue
                code.append(f"layout(std140,set={1 if vertex else 3},binding={slot}) uniform U{slot} {{ {typ} {var}; }};")
            elif kind == "texture":
                code.append(f"layout(set=2,binding={slot}) uniform {translate(typ)} {var};")
            elif kind != "sampler":
                raise ValueError(arg)

    if vertex:
        fields(result, False)
        call = f"{result} v = {name}();"
    elif result != "void":
        code.append("layout(location=0) out vec4 colour;")
        call = f"colour = {name}();"
    else:
        call = f"{name}();"
    code.extend([f"{translate(result)} {name}() {{", *inputs, translate(body), "}",
                 "void main() {", call, *outputs, "}"])
    return "\n".join(code) + "\n"


def main():
    dest = Path("build/spirv")
    dest.mkdir(parents=True, exist_ok=True)
    src = re.sub(r"//.*|^#include.*|^using namespace metal;", "", Path("src/shaders.metal").read_text(), flags=re.M)
    structs = dict(re.findall(r"struct (\w+) \{([^}]+)\};", src))
    # Entries end at a closing brace in column one or have an empty body.
    entry = re.compile(r"^(\[\[early_fragment_tests\]\]\s+)?(vertex|fragment) (\w+) (\w+)\(([^{}]*)\) \{(.*?)(?:^}|(?<=\{)})", re.M | re.S)
    stages = entry.findall(src)
    if not stages or len(stages) != len(re.findall(r"^\s*(?:vertex|fragment)\b", src, re.M)):
        raise ValueError("Unsupported entry in src/shaders.metal")
    shared = entry.sub("", src)
    for early, stage, result, name, args, body in stages:
        path = dest / (name + (".vert" if stage == "vertex" else ".frag"))
        spv = dest / (name + ".spv")
        code = shader(shared, structs, stage, result, name, args, body, bool(early))
        if path.exists() and path.read_text() == code and spv.exists() and spv.stat().st_size:
            continue
        spv.unlink(missing_ok=True)
        path.write_text(code)
        subprocess.run(["glslangValidator", "-V", "-o", spv, path], check=True)
    valid = {stage[3] for stage in stages}
    for old in (*dest.glob("*.spv"), *dest.glob("*.vert"), *dest.glob("*.frag")):
        if old.stem not in valid:
            old.unlink()


if __name__ == "__main__":
    main()
