#!/bin/sh
# From a 2ee5769 scratch tree with the trials, using its original game entry point.
set -eu
game=${1:-build/odincraft}
if [ -f "$HOME/.cache/odincraft/linux/sdl/libSDL3.so.0" ]; then
    export LD_LIBRARY_PATH="$HOME/.cache/odincraft/linux/sdl${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
mkdir -p out/shots
capture() {
    seed=$1 island=$2 pos=$3 look=$4
    for mode in base blocks fork surge; do
        name="out/shots/$seed-$island-$mode"
        RANGES=$mode "$game" --seed="$seed" --island="$island" --fly --pos="$pos" --look="$look" \
            --day=80 --weather=0 --hour=9 --pace=0 --near=0 --size=1600x800 \
            --shot="$name.png" >"$name.log" 2>&1
        test -s "$name.png"
        echo "$name"
    done
}
if [ "${2:-}" = arm ]; then
    capture 7 0 -500,240,2550 4,-2
else
    capture 3 0 1590,355,-90 270,-3
    capture 7 1 25500,390,3050 208,-5
    capture 4 6 -54766,275,368 23,1
fi
