# Metal Quake architecture

This guide follows the Apple Silicon build produced by [build.sh](build.sh). It describes the engine at [c9af3c5](https://github.com/mstits/Metal-Quake/commit/c9af3c5). See the [README](README.md) for setup and the [test guide](tests/README.md) for reproducible runs.

[Startup](#startup-and-configuration) · [Frame loop](#frame-loop) · [Rendering](#hybrid-rendering) · [Lighting](#lighting-and-restir) · [Audio](#audio) · [Input](#input-and-feedback) · [Networking](#networking-and-apple-services) · [Build](#build-and-distribution) · [Reference](#settings-and-console-reference)

## Startup and configuration

[sys_macos.m](src/macos/sys_macos.m) owns the AppKit process and the main loop. It allocates 256 MiB for the engine and passes launch arguments to [Host_Init](src/core/host.c). When Finder launches the development bundle without a local `id1/pak0.pak`, the entry point checks the project directory above `build/`. An explicit `-basedir` sets the game data search root.

```mermaid
flowchart TD
    Start["AppKit and engine defaults"] --> File["Read id1/metal_quake.cfg"]
    File --> Host["Host_Init and game filesystem"]
    Host --> Video["Allocate RT textures"]
    Video --> Game["Reload settings from game directory"]
    Game --> Mode{"Benchmark run?"}
    Mode -->|No| Prefs["Overlay saved launcher preferences"]
    Mode -->|Yes| Apply["MQ_ApplySettings"]
    Prefs --> Apply
    Apply --> Scripts["Execute queued startup commands"]
    Scripts --> Loop["Game loop"]
```

The early file read matters. The RT textures and MetalFX scalers already exist when the launcher preferences arrive. Applying a scale value changes the settings structure, but changing allocated dimensions requires saving and relaunching. Some settings paths use the working directory even with `-basedir`.

[Metal_Renderer_Main.cpp](src/macos/Metal_Renderer_Main.cpp) owns defaults, file parsing and the settings-to-console mapping. The loader skips comments and unknown keys. [MetalQuakeBridge.m](src/macos/MetalQuakeBridge.m) reads existing `mq_*` preferences. The engine queues `quake.rc`, so commands in `config.cfg` and `autoexec.cfg` can subsequently override console values. Apply and a normal window close write settings. The benchmark skips preference synchronization and exit-time configuration writes.

## Frame loop

AppKit drains pending events on the main thread. [Host_FilterTime](src/core/host.c) decides when to advance the game. A rejected tick returns to event processing. A local server, remote connection and demo playback take different paths through the same host loop.

```mermaid
flowchart TD
    Events["Drain AppKit events"] --> Tick{"Frame due?"}
    Tick -->|No| Events
    Tick -->|Yes| Commands["Poll controls and execute commands"]
    Commands --> Net["NET_Poll and client commands"]
    Net --> Local{"Local server active?"}
    Local -->|Yes| Server["Run server clients and physics when unpaused"]
    Local -->|No| Client["Client or demo update"]
    Server --> Client
    Client --> Screen["SCR_UpdateScreen"]
    Screen --> Sound["S_Update and audio submission"]
    Sound --> Events
```

The normal limit is 120 FPS for single-player and at most 72 FPS for multiplayer. Simulation and rendering share this loop. Raising the solo rate changes the simulation step. Test movement and collision on live maps alongside demo benchmarks.

### Frame pacing and measurements

- The window title polls `MQ_CompletedFrames` about twice a second. It counts successful render command buffers. The optional `showfps` overlay uses the separate counter in [screen.c](src/core/screen.c).
- `-mqbench` queues `playdemo demo1`. After sign-on it waits one second, then measures eight seconds. Within this mode, `host_maxfps 0` removes the rate limit and the one-millisecond minimum simulation step. Classic `timedemo` has its own timing path.
- `MQ_StartFrameStats` collects GPU end timestamps. `MQ_ReportGPU` sorts them, counts completions within the busiest rolling second and calculates median and p99 intervals. The average uses the change in completed frames divided by elapsed wall time. Total RT, render and audio counters include startup and warmup.
- `-mqbench -offscreen` uses a hidden window and private textures at the screen backing scale. It bypasses drawable acquisition and presentation. Audio continues. Only the windowed run includes presentation overhead.
- `-mqstats` logs the map, FPS and cumulative GPU counters during normal play. A successful command buffer does not establish that every pixel is correct.

## Hybrid rendering

[R_RenderView](src/core/r_main.c) maintains a 320×240 indexed color buffer and a software depth buffer. With `vid_rtx 1`, `R_EdgeDrawing` fills depth before the renderer clears the software color buffer to **254**. Particles, sprites and the HUD can then overwrite those pixels. Index **255** serves a different transparency convention in Quake artwork.

```mermaid
flowchart TD
    View["Client view"] --> Mode{"Ray tracing enabled?"}
    Mode -->|No| Software["Software world"]
    Mode -->|Yes| Depth["Software depth and index 254 clear"]
    Software --> Indexed["Indexed frame with sprites and HUD"]
    Depth --> Indexed
    Mode -->|Yes| World["BuildRTXWorld"]
    World --> Kernel["raytraceMain"]
    Kernel --> RT["RT color, depth and motion"]
    RT --> Filter["History, denoising and scaling as enabled"]
    Indexed --> Lookup{"Pixel index 254?"}
    Lookup -->|No| Palette["Palette lookup"]
    Lookup -->|Yes| Sample["Sample world color"]
    Filter --> Sample
    Palette --> Composite["Post-processing and output"]
    Sample --> Composite
```

The fragment shader tests the index directly. When debugging a blank world with a visible HUD, check the sentinel, the RT dispatch and the world texture bound to fragment slot 2. When RT is off, software rendering provides the world. The experimental mesh draw also requires RT off, a compiled mesh pipeline, meshlets and the mesh setting.

### Dimensions and texture formats

| Resource | Size | Format or use |
|---|---|---|
| Software color upload | 320×240 | R8Uint palette index |
| RT color | 320×240 multiplied by `metalfx_scale` | BGRA8Unorm |
| RT depth | RT dimensions | R32Float, distance divided by 100000 |
| Motion | RT dimensions | RG16Float, offsets in pixels |
| Temporal history and filter scratch | RT dimensions | Color history, moments and variance |
| Interpolation inputs and output | RT dimensions | Previous and current world images before HUD |
| MetalFX scaler output | Launch window dimensions | BGRA8Unorm |
| Drawable | Window backing dimensions | BGRA8Unorm on the tested build |

The default window is 1280×960 points. The last Ultra run used scale 4, a 1280×960 RT image and a 2560×1920 drawable. Window resizing changes presentation dimensions. It does not reallocate the launch-time RT textures.

## GPU scheduling

[VID_Update](src/macos/vid_metal.cpp) uses three in-flight slots. Each slot owns its indexed upload texture, argument buffer and instance offsets. The frame semaphore limits reuse. Geometry preparation happens before the parallel encoding block.

```mermaid
sequenceDiagram
    participant H as Host
    participant A as Geometry work
    participant C as Compute encoder
    participant R as Render encoder
    participant G as Metal queue
    H->>H: Acquire a frame slot and output target
    H->>A: Prepare geometry when required
    A->>G: Submit acceleration structure work
    par Encode compute
        H->>C: Bind scene and history
        C->>G: Submit RT, filters and event signal
    and Encode render
        H->>R: Upload indexed color
        R->>G: Submit event wait and composite
    end
    G-->>H: Render completion releases frame slot
```

`dispatch_apply` lets two CPU workers encode concurrently. The command queue reserves compute before render. The compute buffer waits on the BLAS event where applicable, then signals a shared event after its work. The render buffer waits before sampling the result. These dependencies constrain GPU execution even if the CPU encoders finish in a different order. The windowed path presents the drawable. The offscreen path ends with a private target.

### Acceleration structures and triangle metadata

A bottom-level acceleration structure (BLAS) contains triangle geometry. An instance acceleration structure (IAS) references one or more BLAS objects. The shader uses an instancing-aware intersector for both modes.

```mermaid
flowchart TD
    Map["Map change"] --> Cache["Cache BSP geometry, textures and emissive list"]
    Cache --> Frame["Append visible entities and view model"]
    Frame --> Unified["Build or refit unified BLAS"]
    Unified --> Split{"Split enabled with entity geometry?"}
    Split -->|No| One["One instance with base zero"]
    Split -->|Yes| World["Cached world BLAS"]
    Split -->|Yes| Entities["Rebuilt entity BLAS"]
    World --> Two["World and entity instances"]
    Entities --> Two
    One --> Hit["Intersect IAS"]
    Two --> Hit
    Hit --> Global["Add instance base to local primitive ID"]
    Global --> Info["Read global triangle metadata"]
```

The unified build runs before the split decision. Equal nonzero triangle counts and an existing BLAS allow a refit. This is a heuristic for topology stability. Split mode also builds a cached world BLAS and a per-frame entity BLAS when both sets are present. It does not eliminate the unified work in this revision.

For the split IAS, world triangles start at zero and entity triangles start at `_worldTriCount`. The primary hit, reflections, refractions and GI bounces need the same translation.

```metal
uint globalPrim = instanceOffsets[result.instance_id] + result.primitive_id;
TriTexInfo info = triTexInfos[globalPrim];
```

### RT argument buffer

The shader receives the argument buffer at **buffer index 5**. The IDs below are fields inside it. Reservoirs are separately bound at indices 6 and 7.

```mermaid
flowchart TD
    Geometry["Vertices and indices"] -->|0 and 1| Args["Argument buffer 5"]
    Metadata["Triangle data and lights"] -->|2 and 3| Args
    Tables["Offsets and emissive slots"] -->|4 and 5| Args
    Args --> Dispatch["raytraceMain"]
    Scene["IAS"] --> Dispatch
    History["Reservoirs"] --> Dispatch
    Uniforms["Uniforms"] --> Dispatch
```

`BuildPipeline` derives the argument encoder from the runtime Metal function. `VID_Update` declares indirectly accessed buffers and nested BLAS resources with `useResource`. Dummy entries fill unused light or emissive slots. Where supported, [MQ_Residency.m](src/macos/MQ_Residency.m) attaches a residency set for the atlas and available meshlet buffer.

## Lighting and ReSTIR

The client can track 64 dynamic lights. `BuildRTXWorld` uploads up to 16 active lights. The quality setting controls the primary shadow candidate count and the GI loop separately from `r_restir`.

| RT quality | Shadow candidates | GI passes |
|---|---:|---:|
| Low (1) | 0 | 0 |
| Medium (2) | 2 | 1 |
| High (3) | 4 | 1 |
| Ultra (4) | 8 | 2 |

Use `vid_rtx 0` to disable ray tracing. Higher candidate counts affect selection before the visibility test. They do not imply one shadow ray per candidate.

```mermaid
flowchart TD
    Atlas["Sample an 8 by 8 atlas grid per world triangle"] --> List["List bright or strongly tinted triangles"]
    List --> Enabled{"ReSTIR on and list populated?"}
    Enabled -->|No| Base["Continue with existing lighting"]
    Enabled -->|Yes| Fresh["Stream four fresh candidates"]
    Previous["Previous reservoir buffer"] --> Reuse["Reprojected pixel and two neighbors"]
    Fresh --> Merge["Merge candidates at the current hit"]
    Reuse --> Merge
    Merge --> Save["Store current reservoir"]
    Merge --> Visibility["Test visibility of the selected light"]
    Visibility --> Light["Accumulate weighted contribution"]
```

The atlas scan accepts peak luminance above 0.7 or a peak channel above 0.7 together with chroma above 0.4. Each 16-byte reservoir stores an emissive-list slot, weight sum, sample count and final weight. Temporal reuse caps the previous count at 20. Each spatial neighbor contributes at most 8. Ping-pong buffers prevent sampling a partially written neighbor.

A map change or camera-history reset suppresses reuse. An empty emissive list produces empty reservoirs when ReSTIR is enabled. The lighting contribution uses a 0.15 multiplier. Check bright surfaces against the existing BSP lighting when changing this factor.

## Temporal filtering and MetalFX

```mermaid
flowchart TD
    Color["RT color, depth and pixel motion"] --> History{"SVGF enabled with valid history?"}
    History -->|Yes| Reproject["Reproject and update moments"]
    Reproject -->|Mode 2| Var["Write variance texture"]
    Reproject --> Filter{"Denoising enabled?"}
    History -->|No| Filter
    Filter -->|No| Result["Filtered or original RT color"]
    Filter -->|Default| Bilateral["Bilateral passes at steps 1 and 2"]
    Filter -->|MPS opt-in| Gaussian["Gaussian blur if available"]
    Bilateral --> Result
    Gaussian --> Result
    Result -->|SVGF enabled| Next["Save color history"]
    Result -->|Optional| FI["Encode intermediate image for profiling"]
    Result --> Scale{"MetalFX mode available?"}
    Scale -->|Spatial or temporal| Scaled["Scaler output"]
    Scale -->|Off or unavailable| Composite["Fragment texture 2"]
    Scaled --> Composite
```

**Motion.** The ray tracer projects the hit through the previous camera basis. It stores the offset from the current pixel to the previous pixel, including the screen Y inversion. SVGF adds that vector to the current pixel coordinate. MetalFX receives pixel units.

**SVGF.** Mode 1 reprojects color history and updates RG16F moments. Mode 2 also writes R16F variance. The current bilateral dispatch binds color, output and depth. It does not bind the variance texture. Computing variance and using it to tune the filter are separate steps. History is skipped after a reset and refreshed from the final RT image.

**Denoising.** `neural_denoise 1` normally selects a two-pass edge-preserving bilateral filter. `MQ_MPS_DENOISE=1` opts into an MPS Gaussian blur when available. This optional path uses a separate queue and waits for completion. The Ultra measurement used the bilateral path. The setting name alone does not establish Core ML inference.

**Texture processing.** `coreml_textures` gates an optional atlas operation in `BuildRTXWorld`. [MQ_CoreML.m](src/macos/MQ_CoreML.m) tries a compiled upscaler for a 320×240 input and has an MPSGraph resize and sharpening fallback. The bundled models are placeholders. The texture path is separate from per-frame MetalFX processing.

**Scaling.** Temporal mode uses depth, motion, a Halton jitter sequence and a history reset signal. Spatial mode uses RT color. The compositor selects the scaler output only when the matching scaler and resources are available.

**Interpolation.** [MQ_FrameInterp.m](src/macos/MQ_FrameInterp.m) encodes an intermediate image with matching RT color, previous color, motion and depth dimensions. It uses elapsed frame time and resets history when needed. The result has a dedicated texture. The compositor does not present it or count it as another frame.

## Post-processing

The compositor specializes its fragment pipeline with five Boolean function constants. `GetPostFXPipeline` looks up the active mask and builds a missing variant on demand. The all-on mask is seeded at initialization. The renderer can fall back to its default pipeline.

```mermaid
flowchart TD
    Warp["Underwater UV warp"] --> Source{"Palette index 254?"}
    Source -->|Yes| Chroma["World color and chromatic offset"]
    Source -->|No| Palette["Palette color"]
    Chroma --> Bloom["Bloom and sharpening"]
    Palette --> Bloom
    Bloom --> Tone["ACES, grading and depth effects"]
    Tone --> Shade["Vignette and optional SSAO"]
    Shade --> Blend["Screen blends and CRT"]
    Blend --> HUD["Glass and high-contrast HUD"]
    HUD --> Highlight["Highlight expansion and output"]
```

| Mask bit | Setting | Scope |
|---|---|---|
| 0 | `ssao_enabled` | RT world pixels, with depth converted back to world units |
| 1 | `crt_mode` | Scanlines, phosphor tint and edge falloff |
| 2 | `liquid_glass_ui` | HUD band |
| 3 | `chromatic_aberration` | World color before grading |
| 4 | `high_contrast_hud` | HUD band contrast and saturation |

Underwater warp and highlight expansion use runtime settings. The BGRA8Unorm destination clamps output to its representable range. The EDR toggle alone cannot provide an extended-range swap chain.

## Engine memory

| Allocation or limit | Current value | Source |
|---|---:|---|
| Engine memory | 256 MiB | [sys_macos.m](src/macos/sys_macos.m) |
| Zone default | 512 KiB | [zone.c](src/core/zone.c) |
| Edges / surfaces / spans | 65,536 / 16,384 / 65,536 | [r_shared.h](src/core/r_shared.h) |
| Edicts / visible edicts | 2,048 / 2,048 | [quakedef.h](src/core/quakedef.h), [client.h](src/core/client.h) |
| Particles / entity fragments | 16,384 / 4,096 | [r_part.c](src/core/r_part.c), [client.h](src/core/client.h) |
| Path / message / datagram bytes | 1,024 / 32,000 / 4,096 | [quakedef.h](src/core/quakedef.h) |

`R_EdgeDrawing` uses static storage for its large edge and surface arrays. `R_SetupFrame` disables the legacy software water warp. The fragment shader handles underwater distortion.

## Audio

```mermaid
flowchart TD
    SFX["Sound effect"] --> Mix["S_PaintChannels"]
    Mix --> DMA["Interleaved stereo PCM in sn.buffer"]
    DMA --> Submit["SNDDMA_Submit and SubmitDMA"]
    Submit --> Ring["Single producer and consumer queue"]
    Ring --> Callback["Core Audio pull callback"]
    Callback --> Device["Default output device"]
    Callback --> Count["Consumed frame count"]
    Count --> Cursor["SNDDMA_GetDMAPos"]
    Cursor --> Mix
    SFX -->|PHASE selected| Spatial["Spatial sources and listener"]
    BSP["Map occlusion geometry"] --> Spatial
    Spatial --> Device
```

[The mixer](src/core/snd_dma.c) schedules audio in stereo frames, while the DMA position counts individual channel samples. [snd_coreaudio.cpp](src/macos/snd_coreaudio.cpp) projects the consumed count back into the DMA buffer as `(framesConsumed * 2) % sn.samples`. The proxy queue's read head belongs to a different allocation.

[CircleBuffer](src/macos/circlebuffer.hpp) computes how many frames were painted before taking a circular offset. Equal offsets can describe either a full buffer or no new data. The first mix fills the queue before the output unit starts. The callback converts signed stereo PCM to separate floating-point channels and zero-fills short reads.

The default output's nominal rate is capped at 48 kHz for mixing, with 44.1 kHz as the query fallback. A higher-rate device can use Core Audio conversion. Missing frames and zero-amplitude samples have different meanings. See [audio checks](tests/README.md#audio-checks).

[PHASE](src/macos/MQ_PHASE_Audio.m) receives source events when `audio_mode` selects PHASE and the engine exists. It maps Quake coordinates to `(x, z, -y) / 64` and builds occlusion geometry from BSP surfaces. A PHASE fault can disable spatial work for the session. Core Audio remains the normal effects path. [cd_null.c](src/core/cd_null.c) supplies empty CD playback functions.

## Input and feedback

```mermaid
flowchart TD
    Events["AppKit events"] --> Focus{"Launcher visible?"}
    Focus -->|Yes| Panel["AppKit controls"]
    Focus -->|No| Bind["Game input"]
    Bind -->|Keys and buttons| Key["Key_Event"]
    Bind -->|Mouse deltas| Move["IN_Move"]
    Pad["Gamepad"] -->|Buttons| Key
    Pad -->|Sticks and gyro| Move
    Key --> Game["Game state"]
    Move --> Game
    Game -->|Weapon change| Trigger["Adaptive trigger"]
    Game -->|Fire or damage| Feedback["Core Haptics"]
```

[sys_macos.m](src/macos/sys_macos.m) maps Carbon virtual keys and translates modifier changes from `NSEventTypeFlagsChanged`. `raw_mouse` chooses CGEvent deltas or NSEvent deltas. Focus and game input state gate capture. The mouse rate printed by `mq_info` is a hardware estimate.

[in_gamecontroller.mm](src/macos/in_gamecontroller.mm) translates buttons into key events and adds analog input to movement. Trigger programming is separate from the haptic calls in [cl_parse.c](src/core/cl_parse.c), [view.c](src/core/view.c) and [cl_tent.c](src/core/cl_tent.c). The controller code uses numeric weapon cases that differ from the base game's `IT_*` constants. Verify each weapon on a DualSense before treating the comments as a mapping.

## Launcher and persistence

```mermaid
flowchart TD
    Tab["Tab in the app event loop"] --> Bridge["MQBridge_SetLauncherVisible"]
    Bridge --> Panel["SwiftUI panel on supported builds"]
    Panel --> Actions["Maps, saves, demos and multiplayer"]
    Actions --> Commands["Cbuf_AddText"]
    Commands --> Host["Execute on a host frame"]
    Panel --> Settings["Settings and AppStorage"]
    Settings --> Sync["MQBridge_SyncSettings"]
    Sync --> Struct["MetalQuakeSettings"]
    Struct --> Cvars["Apply mapped console variables"]
    Struct -->|Apply| Disk["id1/metal_quake.cfg"]
```

[MetalQuakeLauncher.swift](src/macos/MetalQuakeLauncher.swift) provides an NSPanel with a hosting view on macOS 26. The Objective-C bridge resolves the controller dynamically. Selected controls invoke synchronization on change. Apply also writes the settings file. Escape dismisses the panel. A console command such as `map start` can exercise the engine independently of the panel.

## Networking and Apple services

```mermaid
flowchart TD
    Engine["Quake network API"] --> Driver{"Driver"}
    Driver --> Loop["Local loopback"]
    Driver --> Datagram["Datagram protocol"]
    Datagram --> Write["UDP_Write"]
    Write --> Connection["Network.framework connection"]
    Listener["UDP listener"] --> Pending["Pending socket queue"]
    Pending --> Check["UDP_CheckNewConnections"]
    Connection --> Receive["Receive callback and sender address"]
    Receive --> Queue["Per-socket packet queue"]
    Queue --> Read["UDP_Read"]
    Read --> Datagram
```

[net_macos.c](src/core/net_macos.c) registers loopback and datagram drivers. [net_apple.cpp](src/macos/net_apple.cpp) implements the UDP interface. Receive callbacks copy packet bytes and the sender address into a queue for synchronous reads. The address test covers comparison semantics. It does not establish discovery, bidirectional delivery or reconnect behavior.

[MQ_Ecosystem.m](src/macos/MQ_Ecosystem.m) contains the MetricKit subscriber, SharePlay bridge and Game Center hooks. Startup subscribes to diagnostics and requests observation of incoming sessions. Intermission invokes reporting logic, but score submission requires authentication. The current startup path has no direct call to `MQ_GameCenter_Init`. Test these integrations with configured services and appropriate entitlements.

## Build and distribution

```mermaid
flowchart TD
    Script["build.sh"] --> Native["Clang and Clang++"]
    Script --> Swift["Swift compiler and bridging header"]
    Script --> Metal["Compile standalone Metal files"]
    Native --> Link["Link quake_metal"]
    Swift -->|If compiled| Link
    Metal --> Lib["quake_rt.metallib"]
    Link --> App["Assemble build/Quake.app"]
    Lib -->|If present| App
    App --> Sign["Attempt code signing"]
    Sign --> Verify["Verify signature and run tests"]
```

Use `./build.sh` for the app. [CMakeLists.txt](CMakeLists.txt) defines a separate executable target with a different source list. It does not reproduce the Swift, shader and bundle steps shown above.

- The build script uses Clang dependency files in `build_obj/`. The Swift step checks the source and bridging header. Inspect the log for skipped shader, Swift or signing steps.
- The script compiles three standalone Metal sources. The active RT kernel and compositor also compile from strings inside [vid_metal.cpp](src/macos/vid_metal.cpp). Editing only `rt_shader.metal` does not change the inline `raytraceMain` kernel.
- The optional mesh path reads `src/macos/MQ_MeshShaders.metal` relative to the working directory. The development app expects external game data. Test any relocated bundle explicitly.
- The runtime attempts to load `id1/quake_shader_cache.bin` and creates an empty archive on failure. The archive can reduce subsequent pipeline work. It does not remove runtime compilation.
- Signing defaults to ad hoc. Set `MQ_SIGN_IDENTITY` to select a configured signing identity. Distribution and notarization require additional steps outside the script. Verify with `codesign --verify --deep --strict build/Quake.app`.

## Settings and console reference

Defaults below come from the engine before saved settings, launcher preferences or startup scripts. See [Ultra setup](tests/README.md#persistent-ultra-settings) for a complete example.

| Control | Default | Purpose |
|---|---|---|
| `host_maxfps` | 120 | Solo limit from 10 through 1000. Benchmark playback also accepts 0. |
| `vid_rtx` | 1 | Select RT world rendering |
| `vid_vsync` / `vid_fullscreen` | 0 / 0 | Display synchronization and native fullscreen |
| `r_svgf` | 0 | 1 reprojects history, 2 also writes variance |
| `r_restir` / `r_rt_split_blas` | 0 / 0 | Emissive reservoir sampling and split geometry |
| `r_frameinterp` | 0 | Optional interpolation encode |
| `showfps` | 0 | Draw the software FPS overlay |
| `joy_sensitivity` | 1 | Controller sensitivity |
| `joy_gyro_enabled` | 0 | Integrate gyro rates when available |
| `joy_gyro_yaw` / `joy_gyro_pitch` | 30 / 20 | Gyro scaling |

The following fields live in `metal_quake.cfg`. Their names can differ from console variables.

| Fields | Initial values | Notes |
|---|---|---|
| `internal_width` / `internal_height` | 320 / 240 | Software buffer dimensions are fixed at startup. |
| `display_width` / `display_height` | 1280 / 720 | Stored dimensions. The default window opens at 1280 × 960 points. |
| `spatial_audio` / `subtitles` | 0 / 0 | Select PHASE with `audio_mode`. Subtitles are checked when starting sounds. |
| `auto_aim` | 1 | Maps to `sv_aim` |
| `neural_bots` / `sound_spatializer` | 0 / 0 | Retained for file compatibility |
| `rt_enabled` / `rt_quality` | 1 / 2 | RT selection and quality |
| `metalfx_mode` / `metalfx_scale` | 1 / 2.0 | 0 off, 1 spatial, 2 temporal. Scale ranges from 1 through 4. |
| `neural_denoise` / `coreml_textures` / `mesh_shaders` | 0 / 0 / 0 | Separate filter, atlas and mesh paths |
| `audio_mode` / `master_volume` / `music_volume` | 0 / 0.7 / 0.5 | Core Audio default, effects and CD volume variables |
| `raw_mouse` / `mouse_sensitivity` / `invert_y` | 1 / 3 / 0 | Mouse source, sensitivity and pitch direction |
| `controller_deadzone` / `haptic_intensity` | 0.15 / 1 | Stick movement uses a fixed 0.1 threshold in `IN_Move`. Haptics use the saved intensity. |
| `fov` / `gamma` / `hud_scale` | 90 / 1 / 1 | View settings mapped to engine variables |
| `underwater_fx` | 1 | Water effects when submerged |
| `ssao_enabled`, `crt_mode`, `liquid_glass_ui`, `chromatic_aberration`, `high_contrast_hud`, `edr_enabled` | 0 each | Post-processing toggles |

[Metal_Settings.h](src/macos/Metal_Settings.h) defines the structure. [Metal_Renderer_Main.cpp](src/macos/Metal_Renderer_Main.cpp) defines the actual defaults and serialization.

For regression coverage and unverified behavior, see [tests](tests/README.md) and [project status](PROGRESS.md).
