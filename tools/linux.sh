#!/bin/sh
# Run at the root of a Linux checkout. See README.md for dependencies.
set -eu
tools=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
mkdir -p build
# Worktrees can share a local toolchain without changing the system PATH.
cache="${XDG_CACHE_HOME:-$HOME/.cache}/odincraft/linux"
PATH="$PATH:$cache/odin:$cache/bin"
if [ "${1:-}" = shaders ]; then
    exec python3 "$tools/spirv.py"
fi
if [ -z "${SDL3_LIB_DIR:-}" ] && [ -f "$cache/sdl/libSDL3.so" ]; then
    SDL3_LIB_DIR="$cache/sdl"
fi
if ! command -v clang >/dev/null; then
    # Odin invokes clang as the system linker driver. GCC accepts the same flags.
    gcc=$(command -v gcc) || { echo "Install Clang or GCC to link Odin programs" >&2; exit 1; }
    mkdir -p build/bin
    ln -sf "$gcc" build/bin/clang
    PATH="$PWD/build/bin:$PATH"
fi
link=""
if [ -n "${SDL3_LIB_DIR:-}" ]; then
    link="-extra-linker-flags:-L$SDL3_LIB_DIR -Wl,-rpath,$SDL3_LIB_DIR"
fi
output=build
arch=""
case "${1:-}" in
    test) exec odin test src -out:build/tests -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false ${link:+"$link"} ;;
    run|"") ;;
    native)
        # CPU-specific maths can change the plate history. Never reuse the
        # default world's cache for this build, or vice versa.
        output=build/native
        arch="-microarch:native" ;;
    *) echo "usage: $0 [test|shaders|native|run ...]" >&2; exit 2 ;;
esac
python3 "$tools/spirv.py"
if [ "$output" != build ]; then
    mkdir -p "$output/spirv"
    cp build/spirv/*.spv "$output/spirv/"
fi
odin build src -out:"$output/odincraft" -o:speed -vet-unused ${arch:+"$arch"} ${link:+"$link"}
if [ "${1:-}" = run ]; then
    shift
    exec build/odincraft "$@"
fi
