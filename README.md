# Metal Quake

A native Apple Silicon port by **mstits**.

[Build and run](#build) · [Ultra settings and tests](tests/README.md) · [Branch integration](PROGRESS.md#branch-integration) · [Architecture](TECHNICAL.md) · [Changelog](CHANGELOG.md)

> *A technical proof of concept exploring the rebuilding of a classic rendering and input engine entirely on Apple-native frameworks.*

https://github.com/user-attachments/assets/02becaa7-26ac-405a-abb8-07c354343af2

---

## What This Is

**Metal Quake** maps id Software's original 1996 Quake engine onto native Apple technologies. No SDL. No OpenGL. No third-party dependencies.

This is an **active work-in-progress** that acts as a testbed for Apple platform APIs inside of an existing C codebase.

### Current State & Observations

- **Rendering**: Implements a hybrid architecture. When `vid_rtx 1` is active, BSP geometry and dynamic lights are path-traced in Metal. The original software renderer is maintained in parallel to establish precise Z-buffer depth, allowing software-rendered particles and sprites to correctly occlude against the ray-traced world before being composited onto the Metal view. A hardware Mesh Shader (`MTL::MeshRenderPipelineDescriptor`) fallback exists for ultra-fast traditional rasterization.
- **Parallel Encoding**: The main render loop utilizes `dispatch_apply` to split the encoding of heavy GPU compute tasks (Raytracing, Denoising) and Render tasks (Compositing, UI) across multiple Apple Silicon P-cores concurrently. Thread-safe GPU synchronization is handled via `MTLSharedEvent`.
- **Input Robustness**: Mouse look exclusively relies on raw `CGEvent` deltas and programmatic cursor warping, forcefully establishing window focus to survive system-level event hijacking (such as `Cmd+Tab` or macOS screenshot overlays).
- **Post-Processing**: 12-stage GPU fragment shader pipeline with CRT scanlines, Liquid Glass HUD, SSAO, EDR highlight expansion, ACES tonemapping, depth of field, bloom, and underwater warp — all hot-toggleable from the in-game Video Options menu.
- **GPU Denoising**: `MPSImageGaussianBlur` (with bilateral à-trous fallback) runs entirely on the GPU against the RT output texture — no CPU round-trip. A trained Real-ESRGAN model is not yet loaded; the `MPSGraph` upscaler path currently performs bilinear 4× as a stand-in, ready to swap in trained weights without touching call sites.

---

## Feature Status

**Shipped** features are available in the build. Some depend on hardware, settings or external services. **Experimental** features have integration or verification limits described below.

| Layer | Apple Framework | Status | What It Does |
| --- | --- | --- | --- |
| **Rendering** | Metal | Shipped | Metal device, texture pipeline, unified compositor with software elements |
| **Ray Tracing** | Metal RT | Shipped | BLAS from BSP geometry, RT intersection, dynamic GI + emissive surfaces |
| **Post-Processing** | Metal Fragment | Shipped | CRT scanlines, Liquid Glass HUD, SSAO, EDR highlight expansion, ACES tonemapping, DoF, bloom |
| **Upscaling** | MetalFX | Shipped | Spatial or temporal scaling from the configured RT size to the window size |
| **Legacy Audio** | Core Audio | Shipped | Lock-free ring buffer, async pull model |
| **Spatial Audio** | PHASE | Shipped | Physically-modeled sound with BSP triangle-mesh occluder, per-environment distance model (water/slime/lava/air), raw PCM float32 conversion |
| **Mouse Input** | CGEvent | Shipped | Raw delta input, continuous cursor warping, robust focus survival |
| **Keyboard** | Carbon / NSEvent | Shipped | Full key mapping |
| **Controllers** | GameController | Shipped | DualSense + Xbox — sticks, triggers, D-pad, weapon-aware adaptive triggers (reprogrammed on weapon switch), optional gyro aim, low-battery warnings |
| **Threading** | GCD | Shipped | `dispatch_apply` parallel command buffer encoding and BSP leaf marking |
| **Networking** | Network.framework | Shipped | UDP driver with NWConnection/NWListener, Multipath UDP, per-packet sender endpoint extraction, pending-connection queue for `UDP_CheckNewConnections` |
| **UI** | SwiftUI | Shipped | NSPanel launcher overlay, full settings bridge to engine cvars |
| **Settings Sync** | UserDefaults | Shipped | Cross-syncs `@AppStorage` values to engine variables; 34 settings round-trip to `id1/metal_quake.cfg` on engine start/stop |
| **SVGF Denoise** | Compute | Shipped | `r_svgf` cvar: mode 1 temporal reprojection, mode 2 full variance-guided (RG16F moments + R16F variance + dedicated `svgfVariance` kernel) |
| **Frame Interpolation** | MetalFX | Experimental | `r_frameinterp 1` encodes an intermediate image for profiling. Only rendered frames are presented. |
| **BLAS Split** | Metal RT | Shipped | `r_rt_split_blas` cvar: world BLAS cached per map + entity BLAS per frame + 2-instance IAS with per-instance metadata offsets for correct TriTexInfo lookup |
| **ReSTIR DI** | Compute | Shipped | `r_restir` cvar: CPU builds emissive-triangle list from 8×8 atlas-grid sampling; shader does 4-candidate RIS **plus temporal (motion-reprojected) and spatial (neighbor) reservoir reuse** persisted in ping-pong device buffers — true ReSTIR, converging with one shadow ray per pixel |
| **Argument Buffers** | Metal | Shipped | 6 RT device pointers (vertices, indices, triTexInfos, dynLights, instanceOffsets, emissiveTris) wrapped in a single `MTLArgumentEncoder` buffer at slot 5 with per-resource `useResource:` annotation |
| **PostFX Function Constants** | Metal | Shipped | 5 `[[function_constant]]` toggles (SSAO, CRT, Liquid Glass, chromatic aberration, high-contrast HUD); a settings-mask-keyed pipeline cache builds + selects the specialized variant each frame so disabled stages are dead-code-eliminated, not runtime-branched |
| **GPU Denoising** | MPS / MPSGraph | Shipped | Bilateral à-trous (primary) + MPSImageGaussianBlur (opt-in via `MQ_MPS_DENOISE=1` env) |
| **CoreML Upscaler** | Core ML / MPSGraph | Experimental | Model loading and a graph fallback for texture processing. The included model is a placeholder. The Ultra test does not verify Neural Engine execution. |
| **MetalFX Temporal** | MetalFX | Shipped | Configurable RT resolution with Halton jitter, depth and pixel-space motion vectors |
| **MTLResidencySet** | Metal | Shipped | macOS 15+ pins atlas + meshlet buffers as resident via `MQ_Residency.m` shim |
| **Mesh Shaders** | Metal 3.1 | Experimental | Alternative BSP rasterization path with ray tracing disabled |
| **BLAS Refit** | Metal RT | Shipped | `refitAccelerationStructure` on frames with unchanged triangle counts |
| **Shader Caching** | MTLBinaryArchive | Shipped | Loads the shader archive when available and saves it on `VID_Shutdown` |
| **Crash Reporting** | MetricKit | Shipped | `MXMetricManager` subscriber writes JSON payloads to `~/Library/Application Support/MetalQuake/` |
| **SharePlay** | GroupActivities | Shipped | `QuakeGroupActivity: GroupActivity` with `MQSharePlayManager` observer; auto-`connect` on incoming session joins |
| **Game Center** | GameKit | Shipped | Authentication sheet presented on the game window; achievement + leaderboard submission on intermission |
| **OS Integration** | Game Mode | Shipped | Bundled `.app` with `LSApplicationCategoryType` + `NSGameMode` metadata. Runtime activation depends on macOS. |

---

## Performance

### 1280×960 Ultra on M4 Max

Run `./tests/benchmark.sh --ultra` after building. The test plays `demo1`
on `e1m3` using temporary settings. It warms up for one second and measures
eight seconds of GPU frame completions with VSync and the engine cap off.

| Windowed run | Average FPS | Best second | Median interval | 99th percentile |
|---|---:|---:|---:|---:|
| Gameplay | 115.0 | 121 | 8.34 ms | 15.89 ms |
| During screenshot capture | 108.1 | 121 | 8.34 ms | 18.50 ms |

The ray tracer rendered at 1280×960. MetalFX Temporal used the same size,
and the compositor wrote to a 2560×1920 Retina drawable. The software HUD
and particle buffer remained 320×240. Both runs completed with zero GPU
command errors and zero missing Core Audio frames. Other maps and machines
may have different frame times.

Ultra uses RT quality 4, SVGF 2, bilateral denoising, ReSTIR, split BLAS
and the MetalFX interpolation encode pass. It enables SSAO, CRT, glass and
high-contrast HUD effects, chromatic aberration, underwater effects and
EDR highlight expansion. The BGRA8 output limits highlight range. Mesh
rasterization is an alternative to RT. Generated images do not contribute
to the displayed FPS.

For render throughput without window presentation, run
`./tests/benchmark.sh --offscreen --ultra`. See the [benchmark guide](tests/README.md)
for the other profiles and instructions for normal gameplay. With the same
settings, the offscreen run averaged 202.6 FPS and peaked at 231 FPS over
one second. These figures measure throughput without window presentation.

---

## Architecture

Two renderers run side-by-side — the original 1996 software rasterizer
for HUD / particles / sprites, and a Metal compute kernel that
path-traces the world. A fragment shader composites them by chroma-key
and runs the 12-stage PostFX pipeline.

```mermaid
flowchart TB
    subgraph Launcher[SwiftUI Launcher]
        MQ[MQSettingsStore AppStorage]
    end

    subgraph Engine[Engine — C11, 1996]
        Host[Host_Frame]
        Physics[SV_Physics]
        BSPWalk[R_MarkLeaves + BSP]
        Soft[Software raster 320x240]
    end

    subgraph RT[Metal RT path]
        Build[BuildRTXWorld]
        IAS[Instance AS unified / split]
        Kernel[raytraceMain compute]
        SVGF[SVGF reproject + variance]
        Bilateral[Bilateral atrous]
        MFX[MetalFX Spatial or Temporal]
    end

    subgraph Composite[Composite + PostFX fragment]
        Chroma[Chromakey index 254]
        PostFX[12 stage PostFX]
    end

    subgraph Audio
        CA[Core Audio ring]
        PHASE[PHASE BSP occluder]
        Haptics[CHHaptic + DualSense]
    end

    subgraph Input
        NSE[NSEvent + FlagsChanged]
        CG[CGEvent mouse deltas]
        Ctrl[GCController + gyro]
    end

    MQ -->|bridge sync| Host
    Host --> Physics --> BSPWalk --> Soft
    Host --> Build --> IAS --> Kernel --> SVGF --> Bilateral --> MFX
    Bilateral --> FI[Optional interpolation encode]

    Soft --> Chroma
    MFX --> Chroma
    Chroma --> PostFX --> Drawable[present drawable]

    Host --> CA
    Host --> PHASE
    Host --> Haptics

    NSE --> Host
    CG --> Host
    Ctrl --> Host
```

Deep dives: `TECHNICAL.md` covers acceleration-structure topology,
SVGF data flow, argument buffers, ReSTIR DI, PHASE BSP occluder, the
bridge/launcher design, and the complete cvar reference — each section
has its own mermaid diagram.

---

## Build

Use an Apple Silicon Mac with macOS 14 or later, Xcode and the Metal toolchain. If Xcode lacks the Metal compiler, install it with `xcodebuild -downloadComponent MetalToolchain`. Hardware and OS support vary by feature.

From the repository root, place your own game data at `id1/pak0.pak`. Add `id1/pak1.pak` for the full game. The build leaves these files outside the app bundle.

```sh
./build.sh
./tests/run.sh
codesign --verify --deep --strict build/Quake.app
open build/Quake.app
```

For a direct launch into the start map with FPS and GPU counters in the terminal, run the following command after closing the app.

```sh
./build/Quake.app/Contents/MacOS/Quake -mqstats +map start
```

### Configuration and troubleshooting

- **Ultra graphics.** Follow the [Ultra profile](tests/README.md#ultra-profile) for persistent settings. The benchmark runs with its own configuration. Changing the window size alone leaves the RT resolution unchanged.
- **Missing game data.** If the engine cannot load `gfx/palette.lmp`, check the location of `id1/pak0.pak` and launch from the repository root.
- **Missing sound.** Check the default macOS output, then use `soundinfo`, `volume` and `nosound` in the game console. The [audio checks](tests/README.md#audio-checks) distinguish mixer activity from physical playback.
- **Unexpected frame rate.** Check `host_maxfps` and `vid_vsync`. The window title reports completed Metal frames. The [benchmark guide](tests/README.md) explains how to measure rendering without presentation.

## New Cvars

Beyond Quake's classic console variables, the Apple Silicon port adds:

| Cvar | Default | Description |
|---|---|---|
| `host_maxfps` | 120 | Single-player FPS limit. Multiplayer retains the 72 FPS ceiling. |
| `vid_rtx` | 1 | Toggle path-traced world |
| `r_svgf` | 0 | 0 off · 1 temporal reprojection · 2 full variance-guided SVGF |
| `r_frameinterp` | 0 | MetalFX Frame Interpolation encode pass (macOS 15+) |
| `r_rt_split_blas` | 0 | Split world + entity BLAS with 2-instance IAS + metadata offset indirection |
| `r_restir` | 0 | ReSTIR DI reservoir sampling over emissive world triangles |
| `vid_vsync` | 0 | `CAMetalLayer.displaySyncEnabled` |
| `vid_fullscreen` | 0 | Toggle native fullscreen via `-[NSWindow toggleFullScreen:]` |
| `joy_gyro_enabled` | 0 | Add controller gyro deltas to view angles |
| `joy_gyro_yaw` | 30.0 | Gyro yaw sensitivity |
| `joy_gyro_pitch` | 20.0 | Gyro pitch sensitivity |
| `joy_sensitivity` | 1.0 | Global stick / gyro sensitivity scale |
| `showfps` | 0 | Top-right FPS overlay (0.25 s smoothing window) |

Console commands: **`mq_info`** dumps hardware + feature state,
**`dumpcvars`** lists every registered cvar.

Environment: **`MQ_MPS_DENOISE=1`** opts into the GPU Gaussian denoise
path over the default bilateral à-trous. **`MQ_SIGN_IDENTITY="Developer
ID Application: …"`** selects a real code-signing identity instead of
the ad-hoc `-` that `build.sh` uses by default.

The in-game Video Options menu exposes the main toggles live; the
SwiftUI launcher mirrors the full set via `@AppStorage` and writes
`id1/metal_quake.cfg` on Apply.

> [!CAUTION]
> This repository contains **no proprietary game assets**. You must provide your own `id1/pak0.pak`.

---

## Project Structure

```text
Metal-Quake/
├── src/core/                     # Engine, simulation, software renderer and mixer
├── src/macos/
│   ├── sys_macos.m               # App lifecycle, window, input and benchmark loop
│   ├── vid_metal.cpp             # RT kernel, compositing, MetalFX and video menu
│   ├── MQ_FrameInterp.m          # MetalFX interpolation bridge
│   ├── Metal_Renderer_Main.cpp   # Defaults, settings files and console variables
│   ├── MetalQuakeLauncher.swift  # SwiftUI launcher
│   ├── MetalQuakeBridge.m        # Launcher and engine synchronization
│   ├── snd_coreaudio.cpp         # Stereo output and callback statistics
│   ├── circlebuffer.hpp          # Mixer-to-callback audio queue
│   └── MQ_PHASE_Audio.m          # Optional spatial audio
├── metal-cpp/                    # Vendored Metal headers
├── tests/                        # Unit tests and demo benchmark scripts
├── build.sh                      # Builds build/Quake.app
└── id1/                          # Local game data and settings
```

## Controller Mapping

Full gamepad support for DualSense, Xbox, and MFi controllers:

| Button | Action |
| --- | --- |
| Right Trigger | Fire (Adaptive Resistance on DualSense) |
| Left Trigger / A | Jump |
| Y / Right Bumper | Next weapon |
| Left Bumper | Previous weapon |
| B | Swim down |
| X | Use / Interact |
| Menu | Pause (Escape) |
| Left Stick | Move |
| Right Stick | Look |
| D-pad | Move (alternate) |

---

## Core Haptics & DualSense Adaptive Triggers

Every weapon has a distinct haptic profile and adaptive trigger resistance tuned for its feel:

| Weapon | Trigger Pull (DualSense) | Haptic Rumble Feel |
| --- | --- | --- |
| Axe | None | Sharp thud |
| Shotgun | Heavy pull, sudden break | Medium punch |
| Super Shotgun | Heavy pull, sudden break | Heavy double-tap |
| Nailgun | Continuous machine-gun vibration | Light rapid |
| Super Nailgun | Continuous machine-gun vibration | Medium rapid |
| Grenade Launcher | Max resistance | Deep thump |
| Rocket Launcher | Max resistance | Heavy kick |
| Lightning Gun | Smooth, constant resistance | Sustained buzz |

Damage feedback scales proportionally. Nearby explosions produce distance-attenuated low-frequency feedback.

---

## License

**GPLv2** — Fork of the Quake source code originally released by id Software.

*Quake is a registered trademark of id Software / ZeniMax Media / Microsoft.*
