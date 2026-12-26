# Metal Quake

A native Apple Silicon port of Quake by **mstits**. The game keeps the original C simulation, maps and console. A Metal renderer can ray trace the world while the software renderer draws the HUD, sprites and particles.

[Build](#build) · [Graphics settings](#graphics-settings) · [Performance](#performance) · [Architecture](TECHNICAL.md) · [Tests](tests/README.md) · [Project status](PROGRESS.md) · [Changelog](CHANGELOG.md)

https://github.com/user-attachments/assets/02becaa7-26ac-405a-abb8-07c354343af2

## Build

Use an Apple Silicon Mac with macOS 14 or later, Xcode, and the Metal toolchain. The SwiftUI launcher targets macOS 26. The results below come from an M4 Max. Other GPUs and OS versions may expose different features.

1. Place your own `pak0.pak` in `id1/` at the repository root. Add `pak1.pak` for the full game. The repository and app bundle exclude game data.
2. If Xcode lacks the Metal compiler, run `xcodebuild -downloadComponent MetalToolchain`.
3. Run these commands from the repository root.

```sh
./build.sh
./tests/run.sh
codesign --verify --deep --strict build/Quake.app
open build/Quake.app
```

Check the build log for shader, Swift or signing warnings. The script can produce a bundle even if an optional step fails. The [build notes](TECHNICAL.md#build-and-distribution) explain what to verify.

To enter the start map directly and log completed frames and GPU errors, close the app and launch the executable from the repository root.

```sh
./build/Quake.app/Contents/MacOS/Quake -mqstats +map start
```

## How a frame reaches the screen

```mermaid
flowchart TD
    Input["Keyboard, mouse or controller"] --> Host["Host_Frame"]
    Host --> Scene["Client view and visible entities"]
    Scene --> Mode{"vid_rtx"}
    Mode -->|Off| Classic["Software world and HUD"]
    Mode -->|On| Overlay["Software depth, HUD and particles"]
    Mode -->|On| Trace["Metal ray tracing"]
    Trace --> Filters["Optional denoising and MetalFX"]
    Filters --> Compose["Metal compositor and post-processing"]
    Classic --> Compose
    Overlay --> Compose
    Compose --> Window["Game window"]
    Host --> Mixer["Sound mixer"]
    Mixer --> Output["Core Audio"]
```

The compositor reads palette index **254** as a request for ray-traced color. Other indices select palette colors. This lets the game keep the original HUD and particle rendering while the 3D image uses a higher resolution. The [technical guide](TECHNICAL.md) traces the GPU work, audio queue, input and networking in detail.

## Graphics settings

The engine defaults to medium ray tracing, spatial MetalFX and a 120 FPS single-player limit. The **Ultra benchmark is opt-in**. It uses a temporary configuration, leaving your normal settings alone. For the same graphics during play, follow the [persistent Ultra setup](tests/README.md#persistent-ultra-settings).

| Layer | Default | Ultra benchmark | Where to change it |
|---|---|---|---|
| Software HUD and depth | 320×240 | 320×240 | Fixed in `VID_Init` |
| Ray-traced world | 640×480 | 1280×960 | `metalfx_scale` of 2 or 4, then restart |
| Ray-tracing quality | Medium | Ultra | `rt_quality` of 2 or 4 |
| MetalFX | Spatial | Temporal | `metalfx_mode` of 1 or 2 |
| Launch window | 1280×960 points | 1280×960 points | `-width` and `-height` at launch |
| Final drawable | Depends on backing scale | 2560×1920 on the test Mac | Window size and backing scale |

The **Window** row in Video Options changes the window dimensions. The RT texture size is allocated at launch. At scale 4 with the default window, Temporal MetalFX processes a 1280×960 image at the same dimensions, then Metal composites it onto the Retina drawable.

### Console controls

Open the console with the grave accent key. Enter a variable name to read its value or append a value to change it. For example, `showfps 1` enables the in-game counter. Put persistent commands on separate lines in `id1/autoexec.cfg`.

| Command | Effect |
|---|---|
| `mq_info` | Print engine settings and hardware information |
| `dumpcvars` | List registered console variables |
| `host_maxfps 120` | Set the solo frame limit. Multiplayer stays at or below 72 FPS. |
| `vid_rtx 0` | Use the software world renderer. Set to 1 to return to RT. |
| `vid_vsync 1` | Request display synchronization |
| `vid_fullscreen 1` | Request native fullscreen |
| `r_svgf 2` | Reproject history and calculate variance |
| `r_restir 1` | Sample emissive surfaces and reuse lighting candidates |
| `r_rt_split_blas 1` | Use separate world and entity acceleration structures when possible |
| `r_frameinterp 1` | Encode an experimental intermediate image for profiling |

The [settings reference](TECHNICAL.md#settings-and-console-reference) covers defaults and precedence. The launcher stores preferences separately from `id1/metal_quake.cfg`.

## Performance

**M4 Max, 1280×960 Ultra, demo1 on e1m3.** The test warms up for one second and measures eight seconds with the engine cap and VSync disabled. Each row represents one run. Peak is the busiest rolling second. The p99 column gives the interval at or below which 99% of GPU frame completions occurred.

| Run | Average FPS | Peak FPS | Median interval | p99 interval |
|---|---:|---:|---:|---:|
| Windowed | 115.0 | 121 | 8.34 ms | 15.89 ms |
| Windowed during screenshot capture | 108.1 | 121 | 8.34 ms | 18.50 ms |
| Offscreen | 202.6 | 231 | 4.72 ms | 6.97 ms |

The windowed run averaged close to 120 FPS with occasional longer intervals. Offscreen mode skips drawable acquisition and presentation. Its figure measures rendering throughput and cannot predict physical display refresh. All three runs reported zero GPU command errors and zero missing Core Audio frames.

```sh
./tests/benchmark.sh --ultra
./tests/benchmark.sh --offscreen --ultra
```

Both commands play game sounds. The [test guide](tests/README.md) lists all profiles and log checks.

## Feature boundaries

| Area | Current behavior |
|---|---|
| Lighting | Ultra selects eight shadow candidates and two GI passes. ReSTIR separately samples emissive triangles. |
| Denoising | The benchmark uses temporal history, variance estimation and the two-pass bilateral filter. The optional Gaussian filter uses MPS. |
| Frame interpolation | MetalFX encodes an intermediate texture. Only original renders reach the window and count toward FPS. |
| Mesh shading | Experimental alternate world path when RT is off. It is outside the Ultra measurements. |
| Highlight expansion | The EDR setting expands bright values in the shader. The current BGRA8 drawable limits output range. |
| Texture upscaling | Optional Core ML or MPSGraph atlas processing. The bundled models are placeholders. No trained-model or Neural Engine speedup is claimed. |
| Audio | Core Audio plays sound effects. PHASE is optional. The CD audio driver is a stub, so the music slider cannot start a soundtrack. |
| Apple services | Game Center, SharePlay and MetricKit have integration code. See [verification limits](PROGRESS.md#remaining-checks) before relying on service availability. |

## Input and launcher

Escape opens the game menu or dismisses the launcher. Tab requests the SwiftUI panel on supported builds. The panel includes maps, saves, demos, multiplayer, settings and an About view. The console also accepts `map start`, `save quick`, `load quick` and `playdemo demo1`.

The controller bridge sends key events. Rebinding those keys changes the corresponding actions.

| Gamepad input | Engine input |
|---|---|
| Left and right sticks | Movement and view |
| Right trigger | Control |
| Left trigger or A | Space |
| Y or right shoulder | Slash |
| Left shoulder | Period |
| B and X | C and Enter respectively |
| Menu and D-pad | Escape and arrow keys |

Supported controllers can provide gyro input, battery status and haptics. The DualSense path updates trigger resistance when the active weapon changes. See the [input notes](TECHNICAL.md#input-and-feedback) for hardware checks.

## Troubleshooting

- **Missing palette or game data.** Check `id1/pak0.pak` relative to the repository root. Moving the bundle alone leaves the game data behind.
- **No effects.** Check the default macOS output, then run `soundinfo`, `volume` and `nosound`. See [audio checks](tests/README.md#audio-checks).
- **Unexpected FPS.** Check the limit, VSync and RT scale. The window title counts completed Metal frames. The in-game counter uses a separate sampling path.
- **Settings revert.** Close the app before editing the settings file. Check launcher preferences, `config.cfg` and `autoexec.cfg` for overrides.

## Source map

| Location | Responsibility |
|---|---|
| [src/core](src/core) | Host loop, simulation, software renderer, mixer and protocol |
| [src/macos](src/macos) | Metal, AppKit, SwiftUI, audio, controllers and Network.framework |
| [metal-cpp](metal-cpp) | Vendored Metal headers |
| [build.sh](build.sh) | Apple Silicon executable and app bundle |
| [tests](tests) | Unit tests, benchmarks and verification instructions |
| [Engineering notes](GEMINI.md) | Implementation constraints and review checks |

## License

[GPLv2](LICENSE). This project builds on the Quake source released by id Software. Quake is a registered trademark of id Software, ZeniMax Media and Microsoft. Supply your own game data.
