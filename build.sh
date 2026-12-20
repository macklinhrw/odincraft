#!/bin/sh
# ./build.sh            build build/odincraft
# ./build.sh run [...]  build, then run with the given options (see src/options.odin)
# ./build.sh test       run the tests in src/*_test.odin
set -e
cd "$(dirname "$0")"
mkdir -p build
if [ "$(uname -s)" = Linux ]; then
	exec tools/linux.sh "$@"
fi
link="-L$(brew --prefix)/lib"
if [ "$1" = "test" ]; then
	# One test at a time: forming writes the package's island records. Forming's results live as
	# long as the program, so the leak tracker would report every one of them.
	exec odin test src -out:build/tests -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false -extra-linker-flags:"$link"
fi
# Precompile Metal shaders once into build/shaders.metallib when Xcode's metal toolchain is present
# (avoids ~26 full-file runtime MSL parses at macOS startup; falls back to embedded MSL otherwise).
if xcrun -sdk macosx -f metal >/dev/null 2>&1 && xcrun -sdk macosx -f metallib >/dev/null 2>&1; then
	if [ ! -f build/shaders.metallib ] || [ src/shaders.metal -nt build/shaders.metallib ]; then
		xcrun -sdk macosx metal -O2 -fpreserve-invariance -c src/shaders.metal -o build/shaders.air 2>/dev/null \
			|| xcrun -sdk macosx metal -O2 -c src/shaders.metal -o build/shaders.air
		xcrun -sdk macosx metallib build/shaders.air -o build/shaders.metallib
		rm -f build/shaders.air
	fi
else
	rm -f build/shaders.metallib
fi
odin build src -out:build/odincraft -o:speed -vet-unused -extra-linker-flags:"$link"
if [ "$1" = "run" ]; then
	shift
	exec build/odincraft "$@"
fi
