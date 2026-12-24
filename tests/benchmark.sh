#!/bin/bash
# Run the same eight seconds of demo1 with isolated configs and local game data.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
test -f id1/pak0.pak || { echo 'Missing id1/pak0.pak'; exit 1; }
mkdir -p build
work=$(mktemp -d "$root/build/benchmark.XXXXXX")
echo "Logs in $work"
cd "$work"
mkdir id1
ln -s "$root/id1/pak0.pak" id1/
run_profile() {
    printf 'rt_enabled 1\nrt_quality %s\nmetalfx_mode %s\nmetalfx_scale 2\nneural_denoise 1\nssao_enabled 1\nedr_enabled 1\n' "$2" "$3" > id1/metal_quake.cfg
    printf 'vid_rtx 1\nr_svgf %s\nhost_maxfps %s\n' "$4" "$5" > id1/autoexec.cfg
    if [[ "$1" == stress240 ]]; then
        printf 'r_restir 1\nr_rt_split_blas 1\n' >> id1/autoexec.cfg
    fi
    echo "$1"
    "$root/build/Quake.app/Contents/MacOS/Quake" -mqbench > "$1.log" 2>&1
    grep -aE 'CoreAudio:|Metal:|Benchmark demo1:' "$1.log"
    grep -aEq 'Metal: [1-9][0-9]* frames completed, [1-9][0-9]* RT passes, 0 GPU errors' "$1.log"
    grep -aEq 'frames consumed, [1-9][0-9]* nonzero, 0 missing' "$1.log"
    grep -aq 'Benchmark demo1:' "$1.log"
}
if [[ "${1:-}" == --stress ]]; then
    run_profile stress240 4 2 2 240
    exit 0
fi
run_profile medium72 2 1 0 72
run_profile medium120 2 1 0 120
run_profile ultra120 4 2 2 120
