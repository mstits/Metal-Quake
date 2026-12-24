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
args=(-mqbench -ApplePersistenceIgnoreState YES)
if [[ "${1:-}" == --offscreen ]]; then
    args+=(-offscreen)
    shift
fi
run_profile() {
    local rt=1
    if [[ "$2" == 0 ]]; then rt=0; fi
    printf 'rt_enabled %s\nrt_quality %s\nmetalfx_mode %s\nmetalfx_scale %s\nneural_denoise 1\nssao_enabled 1\nedr_enabled 1\n' "$rt" "$2" "$3" "${6:-2}" > id1/metal_quake.cfg
    printf 'vid_rtx %s\nr_svgf %s\nhost_maxfps %s\nvid_vsync %s\n' "$rt" "$4" "$5" "${7:-0}" > id1/autoexec.cfg
    if [[ "$1" == ultra_all ]]; then
        printf 'crt_mode 1\nliquid_glass_ui 1\nchromatic_aberration 1\nhigh_contrast_hud 1\nunderwater_fx 1\n' >> id1/metal_quake.cfg
        printf 'r_frameinterp 1\n' >> id1/autoexec.cfg
    fi
    if [[ "$1" == stress240 || "$1" == ultra_all ]]; then
        printf 'r_restir 1\nr_rt_split_blas 1\n' >> id1/autoexec.cfg
    fi
    echo "$1"
    "$root/build/Quake.app/Contents/MacOS/Quake" "${args[@]}" > "$1.log" 2>&1
    grep -aE 'Active:|CoreAudio:|Target:|Pacing:|MetalFX: internal|Metal:|Benchmark demo1:' "$1.log"
    local passes='[1-9][0-9]*'
    if [[ "$rt" == 0 ]]; then passes=0; fi
    grep -aEq "Metal: [1-9][0-9]* frames completed, $passes RT passes, 0 GPU errors" "$1.log"
    grep -a 'CoreAudio:' "$1.log" | tail -1 | grep -Eq 'frames consumed, [1-9][0-9]* nonzero, 0 missing'
    grep -aq 'Pacing: peak' "$1.log"
    grep -aq 'Benchmark demo1:' "$1.log"
}
if [[ "${1:-}" == --ultra ]]; then
    run_profile ultra_all 4 2 2 0 4
    grep -aq 'Active: temporal 1, interpolation 1, ReSTIR 1, split 1, denoise 1, SSAO 1, EDR 1, CRT 1, glass 1, chroma 1, contrast 1, water 1' ultra_all.log
    exit 0
fi
if [[ "${1:-}" == --tune ]]; then
    run_profile medium800 2 1 0 120 2.5
    run_profile medium960 2 1 0 120 3
    run_profile sync960 2 1 0 120 3 1
    run_profile sync1280 2 0 0 120 4 1
    exit 0
fi
if [[ "${1:-}" == --fast ]]; then
    run_profile low320 1 0 0 0 1
    run_profile classic 0 0 0 0 1
    exit 0
fi
if [[ "${1:-}" == --max ]]; then
    run_profile medium640 2 1 0 0 2
    run_profile medium960 2 1 0 0 3
    run_profile medium1280 2 0 0 0 4
    run_profile ultra960 4 2 2 0 3
    run_profile ultra1280 4 0 2 0 4
    run_profile low320 1 0 0 0 1
    run_profile classic 0 0 0 0 1
    exit 0
fi
if [[ "${1:-}" == --stress ]]; then
    run_profile stress240 4 2 2 240
    exit 0
fi
run_profile medium72 2 1 0 72
run_profile medium120 2 1 0 120
run_profile ultra120 4 2 2 120
