# Testing Metal Quake

Run commands from the repository root. Start with the checks that match the change. See the [architecture guide](../TECHNICAL.md) for the code behind each measurement.

```mermaid
flowchart TD
    Change["What changed?"] -->|Settings, queue or IP| Unit["Run unit tests"]
    Change -->|Graphics| Build["Build and verify signing"]
    Build --> Live["Inspect windowed demo"]
    Build --> Validate["Metal validation"]
    Change -->|Devices or LAN| Manual["Test on hardware"]
    Unit --> Review["Record results and limits"]
    Live --> Review
    Validate --> Review
    Manual --> Review
```

## Unit tests

```sh
./tests/run.sh
```

[run.sh](run.sh) uses Clang to compile each test into a standalone executable. It exits unsuccessfully on compilation or test failures. A healthy run ends with `Summary: 3 passed, 0 failed`.

| Test | What it exercises | Outside its scope |
|---|---|---|
| [Settings](test_settings.cpp) | Saves and reloads 34 settings through the engine implementation | SwiftUI preferences, console overrides and texture allocation |
| [Addresses](test_addr.cpp) | A local copy of the address comparison rules for matching hosts and ports | Actual Network.framework sockets and packet routing |
| [Ring buffer](test_ringbuffer.cpp) | Full DMA periods, wraparound, time reset, short reads and concurrent stereo FIFO order | The hardware callback, PHASE and speaker audibility |

## Game benchmarks

You need a Metal-capable Mac, the app bundle and a local `id1/pak0.pak` containing `demo1`. Use the [build instructions](../README.md#build) if this is a fresh checkout. Quit other game instances before collecting comparable results.

```sh
./build.sh
codesign --verify --deep --strict build/Quake.app
./tests/benchmark.sh --ultra
```

[benchmark.sh](benchmark.sh) creates a directory under `build/benchmark.*`, links your local pack, writes temporary settings and starts a new process for each profile. It prints the directory before launching. Regular runs show a window. Offscreen runs hide the window. **Both play audio through the default device.**

The normal suite runs `medium72`, `medium120` and `ultra120`. Select one suite per invocation. Put `--offscreen` before the suite option.

| Command after `./tests/benchmark.sh` | Profiles | Purpose |
|---|---|---|
| No arguments | `medium72`, `medium120`, `ultra120` | Compare frame limits and quality at 640×480 |
| `--stress` | `stress240` | 640×480 Ultra with ReSTIR and split BLAS, 240 FPS target |
| `--ultra` | `ultra_all` | 1280×960 Ultra with all compatible benchmark effects and interpolation encoding |
| `--tune` | `medium800`, `medium960`, `sync960`, `sync1280` | 120 FPS target with VSync off for the first two and on for the last two |
| `--fast` | `low320`, `classic` | Uncapped 320×240 low RT and software rendering with Metal composition |
| `--max` | `medium640`, `medium960`, `medium1280`, `ultra960`, `ultra1280`, `low320`, `classic` | Uncapped resolution and quality sweep |

`ultra1280` in `--max` disables scaling. `ultra_all` enables temporal processing, split acceleration structures, ReSTIR, interpolation encoding and additional post-processing. The two profiles have different workloads. A profile name alone can also omit the cap. Report the suite and the `Target` line.

### Ultra profile

```sh
./tests/benchmark.sh --ultra
./tests/benchmark.sh --offscreen --ultra
MTL_DEBUG_LAYER=1 ./tests/benchmark.sh --offscreen --ultra
```

The first command measures windowed rendering. The second measures throughput without presentation. The third requests API validation. Confirm `Metal API Validation Enabled` in that run's log. Keep validation timings separate from performance comparisons.

### Persistent Ultra settings

The benchmark leaves normal gameplay preferences untouched. To apply Ultra to your own game, close the app and back up the two configuration files. Update matching keys in `id1/metal_quake.cfg`, keeping unrelated settings. The software HUD remains 320×240. Scale 4 allocates 1280×960 RT textures.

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

Set these commands in `id1/autoexec.cfg`. If a key already exists, change its value so later lines cannot undo the setting.

```text
vid_rtx 1
r_svgf 2
r_restir 1
r_rt_split_blas 1
r_frameinterp 1
vid_vsync 0
host_maxfps 120
```

Restart the app. Use `mq_info` and the startup log to verify settings. Launcher preferences can override saved values. The normal 120 FPS solo limit stays in effect. Only benchmark demo playback accepts `host_maxfps 0` as uncapped. The experimental interpolation pass encodes an extra texture without presenting it. Set `r_frameinterp 0` to skip this work during play.

## Reading a run

Open `ultra_all.log` inside the printed directory for the Ultra suite. After sign-on the engine warms up for one second and measures eight seconds. Reference results are in [PROGRESS.md](../PROGRESS.md#benchmark-record).

| Log line | Interpretation |
|---|---|
| `MetalFX: internal RT resolution` | Confirm 1280×960 at scale 4 for Ultra. |
| `Target` | Window or offscreen, backing dimensions, FPS cap and VSync. A Retina target can be larger than the internal image. |
| `Active` | Feature flags at the first traced scene. The Ultra suite checks the expected flags. A water effect still requires a submerged camera. |
| `Pacing` | Peak completions in a rolling second and median and p99 intervals between GPU completions. Lower intervals are better. |
| `Metal` | Cumulative completed frames, RT passes and GPU errors. Startup is included. Classic expects zero RT passes. |
| `CoreAudio` | Cumulative mixer rate, consumed frames, frames containing nonzero audio and missing frames. Inspect the last line. |
| `Benchmark demo1` | Average completed frames per second during the measured interval, RT mode, quality, MetalFX mode, SVGF and effects volume. |

The script requires render completions, the expected presence or absence of RT passes, zero reported GPU errors, nonzero audio, zero missing frames and both timing summaries. It has no minimum FPS threshold. An absent summary can indicate a launch failure, timeout or early exit. Inspect the last lines of the profile log and check the build log for warnings.

When comparing changes, record the revision, GPU, OS, suite, target dimensions, capture state and validation state. Repeat under similar load. Avoid mixing screenshot capture or offscreen throughput with the standard windowed sample.

## Audio checks

1. Check `soundinfo` in the game console. Launching with `-nosound` skips sound initialization. The usual settings are `nosound 0` and `volume 0.7`.
2. Check the final `CoreAudio` counters. Missing frames mean the callback requested more data than the queue contained. Silent samples can also be valid game audio.
3. If counters look healthy but effects are inaudible, check the physical playback route, system mute state and level. Test the desired speakers or USB interface. Compare menu, weapon and ambient sounds.
4. For PHASE, test left and right placement and a water transition independently. The Core Audio counters do not prove spatial playback. The current CD audio driver is a stub.

## Manual regression checks

| Scenario | Check |
|---|---|
| Fresh launch | Start from Finder and from the repository root. Verify the palette loads, a map appears and the cursor is released in menus. |
| Map and save cycle | Enter `map start`, save to an unused slot, change maps, then load the slot. Check the camera, lighting history, effects and controls. |
| Frame pacing | Compare the same movement, jumps and collisions with `host_maxfps 72` and `host_maxfps 120`. |
| Graphics | Compare software and RT modes, window resizing, fullscreen, HUD edges, underwater distortion and moving entities. Test mesh rendering separately. |
| Input | Verify modifier release, launcher focus and mouse recapture after switching apps. Compare controller events with bound keys. |
| Multiplayer | Use two compatible clients on a local network. Check discovery, direct connection, bidirectional movement and reconnection. |

See [remaining checks](../PROGRESS.md#remaining-checks) for coverage still needed on real devices.
