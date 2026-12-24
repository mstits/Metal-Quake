# Metal Quake tests

Run these commands from the repository root.

## Unit tests

```sh
./tests/run.sh
```

- `test_settings.cpp` checks settings persistence.
- `test_addr.cpp` checks network address comparisons.
- `test_ringbuffer.cpp` checks full DMA submissions, wraparound, mixer resets,
  underruns and concurrent stereo reads and writes.

## Game benchmarks

Windowed runs show the game. Both windowed and offscreen runs play sound
effects through the default output. They require a Metal device and a local `id1/pak0.pak` containing
`demo1`. Each invocation creates a directory under `build/benchmark.*`
for temporary settings, a link to the game data and one log per profile.

```sh
./build.sh
./tests/benchmark.sh
./tests/benchmark.sh --stress
MTL_DEBUG_LAYER=1 ./tests/benchmark.sh --stress
```

| Profile | FPS limit | RT quality | MetalFX | SVGF |
|---|---:|---|---|---:|
| medium72 | 72 | Medium | Spatial | 0 |
| medium120 | 120 | Medium | Spatial | 0 |
| ultra120 | 120 | Ultra | Temporal | 2 |
| stress240 | 240 | Ultra with ReSTIR and split BLAS | Temporal | 2 |

The four profiles above use 640×480 internal RT resolution. The default
suite runs the first three. `--stress` selects the fourth. For the full
1280×960 configuration, use `--ultra`.

### Ultra profile

Run `./tests/benchmark.sh --ultra` to measure 1280×960 Ultra in a window.
The script verifies the active feature flags and checks the GPU and audio
counters. Use `MTL_DEBUG_LAYER=1 ./tests/benchmark.sh --offscreen --ultra`
for an additional Metal API validation run. Frame interpolation runs as an
encode-only experiment. The benchmark counts completed renders.

To use this profile in the game, set the following keys in
`id1/metal_quake.cfg` with the app closed. Preserve unrelated settings.

```text
rt_enabled 1
rt_quality 4
metalfx_scale 4.000
metalfx_mode 2
neural_denoise 1
ssao_enabled 1
edr_enabled 1
underwater_fx 1
liquid_glass_ui 1
high_contrast_hud 1
crt_mode 1
chromatic_aberration 1
```

Set `vid_rtx 1`, `r_svgf 2`, `r_restir 1`, `r_rt_split_blas 1`,
`r_frameinterp 1` and `vid_vsync 0` on separate lines in `id1/autoexec.cfg`.
Restart to reallocate the RT textures. Keep the regular single-player
frame cap during play.

### Other profiles

| Option | Runs |
|---|---|
| `--max` | Uncapped medium at 640×480, 960×720 and 1280×960, Ultra at 960×720 and 1280×960, then the two fast profiles |
| `--fast` | Uncapped low RT at 320×240 and classic software rendering with Metal composition |
| `--tune` | Medium at 120 FPS with VSync off at 800×600 and 960×720, then on at 960×720 and 1280×960 |

The `ultra1280` case in `--max` disables scaling and uses SVGF 2. The
`ultra_all` case in `--ultra` also exercises Temporal MetalFX, ReSTIR,
split BLAS, interpolation and the additional post-processing effects.

Place `--offscreen` before a suite name to skip window presentation, for
example `./tests/benchmark.sh --offscreen --fast`. This still plays sound.
Offscreen throughput measures rendering capacity independently of display
refresh. Only benchmark demo playback accepts `host_maxfps 0` as uncapped.

Each profile warms up for one second after sign-on and measures eight
seconds of completed Metal frames. Peak FPS counts completions in the
busiest rolling second. Median and p99 are intervals between GPU completion
timestamps. The internal RT size and final backing texture size are logged
separately. Run with `-mqstats` for periodic in-game FPS and GPU counters.
The script checks for completed RT passes, GPU command errors,
nonzero Core Audio samples and missing audio frames. It cannot verify
speaker audibility, physical display refresh or visual correctness.
Validation adds overhead, so compare performance with validation disabled.

The default single-player limit is 120. Enter `host_maxfps 72` in the
console to restore the original limit. Multiplayer remains capped at 72.


### Audio checks

1. Run `./tests/benchmark.sh --ultra` and open `ultra_all.log` under the
   printed log directory. Check the final `CoreAudio` line. A healthy
   run reports frames consumed, a positive nonzero count and zero missing
   frames. Missing frames indicate a short read from the mixer queue.
2. If the counters look healthy but effects are inaudible, check the
   macOS output device, mute state and volume. In the game console, use
   `soundinfo` to check the mixer. The defaults are `nosound 0` and
   `volume 0.7`. Launching with `-nosound` skips sound initialization.
3. Music is separate. The current build links `src/core/cd_null.c`, so the
   CD music controls do not play a soundtrack. The tests exercise effects.

### Interpreting the logs

`Target` reports window or offscreen mode, backing dimensions, FPS limit
and VSync. `MetalFX: internal RT resolution` reports the ray tracer size.
`Active` records the selected feature flags. Water effects require a
submerged view. `Pacing` and `Benchmark demo1` cover the measured interval.
The cumulative `Metal` and `CoreAudio` lines also include startup.
