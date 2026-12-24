# Metal Quake — Technical Architecture

Deep dive into the engine architecture. This document covers what the code
does, why it's shaped that way, and the trade-offs behind each design
choice. For a feature-level summary of what's shipped, see `CHANGELOG.md`
and `PROGRESS.md`; for build / run steps see `README.md`.

## Top-level pipeline

The engine runs two renderers side-by-side and composites them through a
Metal fragment shader. The 1996 software rasterizer draws the HUD,
particles, and (when RT is off) the whole world; a Metal compute kernel
path-traces the world into a separate texture; the fragment shader picks
per-pixel which source to read based on a palette-index sentinel.

```mermaid
flowchart TB
    subgraph Engine[Engine core — C11, 1996]
        Host[Host_Frame] --> Physics[SV_Physics]
        Physics --> Prediction[CL_SendMove + prediction]
        Prediction --> BSP[R_MarkLeaves - BSP traversal]
        BSP --> Surf[R_DrawSurfaces - software raster 320x240]
        Host --> SoundMix[S_Update + SND_Paint]
    end

    subgraph RT[Metal RT path]
        BuildWorld[BuildRTXWorld] --> Atlas[Texture atlas + meshlets]
        BuildWorld --> IAS[Instance AS over unified/split BLAS]
        BuildWorld --> EmissiveList[Emissive triangle list for ReSTIR]
        IAS --> RTKernel[raytraceMain compute kernel]
        EmissiveList --> RTKernel
        Atlas --> RTKernel
        RTKernel --> RTOutput[RT color at configured scale]
        RTOutput --> SVGF[SVGF reproject + variance]
        SVGF --> Denoise[Bilateral atrous OR MPS Gaussian]
        Denoise --> MetalFX[MetalFX Temporal or Spatial]
    end

    Surf --> Composite[Compositor fragment shader]
    MetalFX --> Composite
    Denoise --> FrameInterp[Optional interpolation encode at RT resolution]
    Composite --> Drawable[CAMetalDrawable present]

    subgraph Audio
        SoundMix --> CoreAudio[Core Audio ring buffer]
        SoundMix --> PHASE[PHASE spatial with BSP occluder]
    end

    subgraph Input
        Mouse[CGEvent deltas] --> Host
        Keyboard[Carbon keymap + FlagsChanged] --> Host
        Controller[GCController + gyro] --> Host
    end

    subgraph UI[SwiftUI launcher]
        Launcher[MetalQuakeLauncher] -->|MQBridge C ABI| Host
        Launcher -->|MQSharePlayManager| GroupActivities[SharePlay]
    end
```

Every box that writes a Metal command buffer is on its own `MTLCommandBuffer`
with an `MTLSharedEvent` sync. The RT + denoise + temporal buffer (`pCmdCompute`)
runs in parallel with the composite + HUD buffer (`pCmdRender`); the render
side waits on a shared event before presenting the drawable so composite
tearing against a half-finished RT dispatch can't happen.

---

## 1. Hybrid rendering: software + RT + composite

The software renderer's output format (`indexTex`) is an 8-bit palette
index. The RT compositor reserves **254** for the world image. The engine
uses **255** separately for transparent artwork. The following steps run with `vid_rtx 1` enabled.

- `R_RenderView` calls `R_EdgeDrawing` to populate the software depth buffer,
  then clears the color buffer to palette index 254.
- The 1996 raster still runs for particles, sprites, and HUD, using the
  software Z-buffer so occlusion against world geometry is correct.
- The compositor fragment shader reads `indexTex`, and if the index is 254
  it samples `rtTex` (the path-traced output) instead of the palette LUT.
  Pixels with any other index go through the normal palette conversion
  for the HUD / particles / sprites.

This keeps all the engine state (animations, particles, lightmaps,
monster AI) running exactly as 1996 Quake while upgrading only the world
surface to path-tracing.

---

## 2. Ray tracing acceleration structures

The RT shader takes an `instance_acceleration_structure` and a small
per-instance metadata offset buffer. There are two CPU-side paths that
target the same shader:

```mermaid
flowchart LR
    subgraph Default[Unified BLAS path — default]
        UGeom[World + entity tris] --> UBLAS[Unified BLAS]
        UBLAS --> UIAS[1-instance IAS]
        UOff["offsets = 0"] --> UIAS
    end

    subgraph Split["Split BLAS path — r_rt_split_blas 1"]
        WGeom[World-only tris] --> WBLAS[World BLAS - cached per map]
        EGeom[Entity-only tris] --> EBLAS[Entity BLAS - rebuilt per frame]
        WBLAS --> SIAS[2-instance IAS]
        EBLAS --> SIAS
        SOff["offsets = 0 and worldTriCount"] --> SIAS
    end

    UIAS --> Shader[raytraceMain]
    SIAS --> Shader

    UOff -.-> Shader
    SOff -.-> Shader

    Shader -->|"triTexInfos[offset + primId]"| Metadata[TriTexInfo lookup]
```

### Why the indirection

GEMINI.md §5 warns that naively splitting world and entity into
separate BLASes breaks the 1:1 mapping between `result.primitive_id` and
the global `triTexInfos[]` buffer — each BLAS reports primitive IDs local
to itself, so without a per-instance base offset you read the wrong
metadata for any instance after the first.

The fix: a 2-entry `uint` buffer (or 1-entry for the unified case) bound
at argument-buffer slot 4. For every `triTexInfos[]` access (main hit,
reflection hit, refraction hit, GI bounce hit) the shader does:

```metal
uint globalPrim = instanceOffsets[result.instance_id] + result.primitive_id;
TriTexInfo tti = triTexInfos[globalPrim];
```

The unified-BLAS path wraps the single BLAS in a 1-instance IAS with
`offset = [0]`, so `instance_id` is always 0 and the expression reduces
to `primId` — bit-identical behavior to the pre-IAS direct-BLAS case,
at the cost of one extra BVH traversal level the hardware handles natively.

### BLAS refit

On stable-topology frames (same triangle count as the prior frame) the
build path calls `refitAccelerationStructure` instead of a full rebuild,
which is 3-5× faster on Apple Silicon. Topology-change frames (map load,
entity count change) fall back to full rebuild.

### Intersector tag

The shader declares
```metal
intersector<triangle_data, instancing> isect;
```
The `instancing` tag is required — without it `result.instance_id` is
undefined for IAS hits, which is how the world first rendered black during
the IAS rollout. Caught via that exact symptom.

---

## 3. Argument buffers for the RT dispatch

The six RT device pointers (vertices, indices, triTexInfos, dynLights,
instanceOffsets, emissiveTris) share one argument buffer at `[[buffer(5)]]`
per in-flight frame. The three slots each own their argument buffer and
instance offsets so the CPU can prepare the next frame while Metal reads
the previous one. Scalar uniforms (camera basis, time,
rtQuality, underwaterFlag, emissiveCount, useReSTIR) stay as direct
`setBytes` at their per-slot positions.

```mermaid
flowchart LR
    subgraph CPU[CPU — BuildRTXWorld + dispatch]
        VB[RTVertexBuffer] --> ENC[ArgumentEncoder]
        IB[RTIndexBuffer] --> ENC
        TB[TriTexInfoBuffer] --> ENC
        DB[DynLightBuffer] --> ENC
        OB[InstanceOffsetsBuffer] --> ENC
        EB[EmissiveTriBuffer] --> ENC
        ENC --> ArgBuf["Arg buffer at slot 5"]
    end

    subgraph GPU[GPU — raytraceMain]
        ArgBuf --> RTArgs["constant const RTArgs rtArgs"]
        RTArgs --> rv["rtArgs.vertices"]
        RTArgs --> ri["rtArgs.indices"]
        RTArgs --> rt["rtArgs.triTexInfos"]
        RTArgs --> rd["rtArgs.dynLights"]
        RTArgs --> ro["rtArgs.instanceOffsets"]
        RTArgs --> re["rtArgs.emissiveTris"]
    end

    CPU -.->|"useResource on each buffer"| GPU
```

The argument encoder is derived once at `BuildPipeline` time from the
retained `MTL::Function*` for `raytraceMain`; the arg buffer is shared-
storage and repopulated each frame. `useResource:MTL::ResourceUsageRead`
on the compute encoder tells the driver to page each underlying buffer
in for the dispatch — without those calls the indirect pointer loads
would read zero.

---

## 4. Post-processing pipeline

The fragment shader runs 12 stages in a single pass per composite
drawable. Optional stages are guarded by 5 function constants so the
compiler dead-code-eliminates them when the matching setting is off:

```mermaid
flowchart TB
    uv[Screen UV] --> W0[Underwater warp]
    W0 --> W1[Base color lookup]
    W1 --> W2[Bloom + adaptive sharpen]
    W2 --> W3[ACES tonemap]
    W3 --> W4[Color grading]
    W4 --> W5[Cinematic DoF — crosshair autofocus]
    W5 --> W6[Vignette]

    W6 --> W7{"fc_ssao and settings.ssao_enabled"}
    W7 -->|yes| SSAO[SSAO hemisphere]
    W7 -->|no| W8[Screen blends]
    SSAO --> W8
    W8 --> W9{"fc_crt and settings.crt_mode"}
    W9 -->|yes| CRT[CRT scanlines + phosphor]
    W9 -->|no| W10
    CRT --> W10{"fc_liquidglass and settings.liquid_glass_ui"}
    W10 -->|yes| LG[Liquid Glass HUD band]
    W10 -->|no| W11
    LG --> W11{"fc_chroma and settings.chromatic_aberration"}
    W11 -->|yes| CA[Chromatic aberration]
    W11 -->|no| W12
    CA --> W12{"fc_hc_hud and settings.high_contrast_hud"}
    W12 -->|yes| HC[HUD saturation boost]
    W12 -->|no| EDR
    HC --> EDR[EDR highlight expand]
    EDR --> Out["drawable.texture"]
```

The default pipeline built at `VID_Init` binds all five function constants
to `true` via `MTLFunctionConstantValues`, giving identical behavior to
the pre-specialization code. The infrastructure is ready for a
settings-hash-keyed pipeline cache that builds specialized variants on
demand — the variants just aren't wired to the cache yet.

---

## 5. Denoising pipeline

RT output hits up to three denoise passes depending on cvars.

```mermaid
flowchart LR
    RTOut[RT output texture] --> RestirBranch{r_svgf?}

    RestirBranch -->|0: off| NeuralBranch
    RestirBranch -->|1: reprojection| SVGFReproj[svgfReproject kernel]
    RestirBranch -->|2: variance| SVGFReproj

    SVGFReproj --> History[(SVGF history texture)]
    SVGFReproj --> Moments[(moments buffer RG16F)]
    SVGFReproj --> NeuralBranch

    Moments -->|"r_svgf equals 2"| SVGFVar[svgfVariance kernel]
    SVGFVar --> Variance[(variance texture R16F)]

    NeuralBranch{neural_denoise?}
    NeuralBranch -->|off| Final[To MetalFX temporal]
    NeuralBranch -->|on: env MQ_MPS_DENOISE=1| GPUGauss[MPSImageGaussianBlur]
    NeuralBranch -->|on: default| Bilateral[Bilateral atrous 2 passes]

    GPUGauss --> Final
    Bilateral --> Final
```

### SVGF

Two compute kernels in a single shader library:

- **`svgfReproject`** reads current color + prior history + motion vectors.
  Warps the history through the motion vectors into current-frame screen
  space, blends current × history with an alpha reduced when the motion
  speed is large (disocclusion guard). Updates the moments buffer with
  running luma mean + mean-squared.
- **`svgfVariance`** reads the moments buffer, does a 3×3 box smooth, and
  writes `E[X²] − E[X]²` per pixel to a scalar R16F variance texture.
  Feeds the bilateral's color-stop modulation in modes that consume it.

The history + moments + variance textures are RT-resolution (640×480 by
default) private-storage Metal textures allocated at `VID_Init`.

### Temporal inputs and interpolation

The ray tracer converts the previous camera projection to a pixel offset
from the current pixel. Both MetalFX passes consume that offset directly.
SVGF adds it to the current pixel coordinate before sampling history.
Depth stores distance divided by 100000. SSAO converts it back to world
units before applying its bias and range checks.

With `r_frameinterp 1`, the compute command buffer encodes an additional
image using the previous and current denoised RT colors, matching depth
and motion textures and the elapsed frame time. A map change or re-enabling
the pass resets history. The compositor presents the rendered image with
the HUD. The intermediate texture is available for profiling only.

### Bilateral à-trous

Two-pass edge-preserving filter with tightly-tuned sigmas (`sigmaColor =
0.035`, `sigmaDepth = 0.02`) and step widths 1, 2. The original 3-pass
step-width-4 was removed because it bled across pixel-art texel
boundaries, producing a visible "wrapped in plastic" look.

### CoreML / MPSGraph path

`MQ_CoreML_Init` tries to load `id1/MQ_Denoiser.mlmodelc` and
`id1/MQ_RealESRGAN.mlmodelc` via `MLModel.modelWithContentsOfURL:` with
`MLComputeUnitsAll` (ANE preferred). When present the upscaler path
calls `predictionFromFeatures:` against a baked 240×320 input shape,
routing pixels through `MLMultiArray` ↔ planar CHW float buffers.

Mismatched input sizes fall through to the MPSGraph path: bilinear 4× →
depthwise 3×3 unsharp conv → clamp, whose weights are identical to the
ones `scripts/create_coreml_models.py` bakes into the shipped
`.mlmodelc`. So swapping in a trained Real-ESRGAN model means replacing
the `.mlmodelc` bundle and nothing else.

---

## 6. ReSTIR DI over emissive surfaces

Reservoir-based many-light direct illumination. Quake's dynamic-light
array (`cl_dlights[]`) caps at 16 and is fully summed per-pixel — cheap.
The sampled-light targets are world surface triangles whose atlas centers
pass an emissive heuristic:

```mermaid
flowchart TB
    subgraph MapLoad["Per map - in BuildRTXWorld"]
        Atlas[Atlas pixels + TriTexInfo list]
        Atlas --> Scan["8x8 grid sample per triangle"]
        Scan --> Heur{"peak_luma > 0.7 OR  maxCh > 0.7 AND chroma > 0.4"}
        Heur -->|yes| List[_emissiveTriIndices]
        Heur -->|no| Skip[skip]
        List --> Upload[_pEmissiveTriBuffer]
    end

    subgraph PerPixel["Per pixel in raytraceMain"]
        Upload --> Pick["Stream kRestir=4 fresh candidates (RIS)"]
        Pick --> Temporal["Merge reprojected reservoir (prev frame, M clamped to 20)"]
        Temporal --> Spatial["Merge 2 neighbor reservoirs (prev-frame buffer, M clamped to 8)"]
        Spatial --> Finalize["W = wSum / (M · pHat(chosen))"]
        Finalize --> Shadow[Cast one shadow ray to chosen centroid]
        Shadow --> Contrib["add chosen.color × atten × W × 0.15"]
        Contrib --> Store["write merged reservoir → curReservoirs[pixel]"]
    end
```

### Reservoir reuse

The per-pixel reservoir is stored across frames in two ping-pong device
buffers (`_pReservoirBuffers[2]`, private storage, 16 bytes/pixel:
`{uint slot, float wSum, float M, float W}`). Each frame:

1. **Initial sampling** — `kRestir = 4` fresh candidate emissive triangles
   are streamed in via weighted reservoir sampling (the original RIS step).
2. **Temporal reuse** — the hit point is reprojected through the previous
   camera basis (the same inverse-uv math the motion-vector pass uses); the
   reservoir at that pixel is merged in, with its `M` clamped to 20 so old
   history can't dominate and lighting stays responsive.
3. **Spatial reuse** — two neighbor reservoirs from the *previous-frame*
   buffer (reading last frame's data avoids a same-pass write race) are
   merged, `M` clamped to 8.

Each merge re-evaluates the neighbor's chosen light's target function
`pHat` at the current shading point, per the standard reservoir-combine
estimator. The reservoir stores the emissive-list **slot**, not a global
triangle index, so a stale reservoir surviving a map change is clamped into
the new list and can never index geometry out of bounds. History is reset
for one frame (`restirReset`) on map load (the emissive list — and thus the
valid slot range — has changed) and on the startup/camera-cut signal.

The `0.15` contribution scale is conservative so ReSTIR can't overpower the
existing BSP lightmap. Temporal accumulation is what lets the single shadow
ray per pixel converge — the prior build did the RIS step without reuse, so
it was effectively per-frame RIS rather than true ReSTIR.

---

## 7. ARM64 memory modernization

Engine limits scaled up for Apple Silicon's unified memory. The constants
live at their original file locations; what changed are the numeric
values.

| Constant       | Original | arm64  | File            | Rationale                        |
| -------------- | -------- | ------ | --------------- | -------------------------------- |
| Hunk memory    | 32 MB    | 256 MB | `sys_macos.m`   | Unified memory pool              |
| Zone memory    | 48 KB    | 512 KB | `zone.c`        | Dynamic allocation headroom      |
| Edge buffer    | 2,400    | 65,536 | `r_shared.h`    | Complex BSP geometry             |
| Surface buffer | 800      | 16,384 | `r_shared.h`    | Surface tracking                 |
| Span buffer    | 3,000    | 65,536 | `r_shared.h`    | Scanline rasterizer spans        |
| MAX_EDICTS     | 600      | 2,048  | `quakedef.h`    | L2-cache-friendly edict array    |
| MAX_PARTICLES  | 2,048    | 16,384 | `r_part.c`      | Rich effects                     |
| MAX_VISEDICTS  | 256      | 2,048  | `client.h`      | Visible entity count             |
| MAX_EFRAGS     | 640      | 4,096  | `client.h`      | Entity fragments                 |
| MAX_DLIGHTS    | 32       | 64     | `client.h`      | Dynamic lights                   |
| MAX_OSPATH     | 128      | 1,024  | `quakedef.h`    | macOS paths                      |
| MAX_MSGLEN     | 8,000    | 32,000 | `quakedef.h`    | Network messages                 |
| MAX_DATAGRAM   | 1,024    | 4,096  | `quakedef.h`    | Unreliable packets               |

### Stability hardening

- Static buffers: `ledges[]` / `lsurfs[]` moved from stack to BSS in
  `R_EdgeDrawing` — prevents 6 MB stack overflow on complex maps.
- `R_EmitEdge` includes a bounds check that returns early instead of
  corrupting the edge linked list.
- `r_dowarp` is forced `false` in `R_SetupFrame` — the legacy software
  `D_WarpScreen` path generated corrupt edge data causing infinite loops
  in `R_InsertNewEdges`. Underwater distortion is now handled by the
  Metal fragment shader's warp stage.

---

## 8. Audio

Core Audio carries the classic mixer output through a lock-free ring
buffer. The optional PHASE path receives spatial sound events when the
engine is available and the user selects PHASE audio mode.

```mermaid
flowchart TB
    subgraph Mixer[Quake mixer - snd_dma.c]
        SFX[Sound effects] --> Paint[S_PaintChannels]
        Paint --> SnBuf[sn.buffer interleaved PCM]
    end

    SnBuf --> Submit[SNDDMA_Submit]
    Submit --> Ring[CircleBuffer acquire/release atomics]
    Ring --> CoreAudio[AudioUnit pull callback]
    CoreAudio --> Speaker[Output device]

    subgraph PHASE[PHASE spatial]
        Listener[MQ_PHASE_UpdateListener -vpn,vright,vup]
        EnvUpdate[MQ_PHASE_UpdateListenerEnvironment -leaf contents]
        BSP[MQ_PHASE_BuildOcclusionFromBSP] --> Occluder[PHASEOccluder + BSP triangle mesh]
        Source[MQ_PHASE_PlaySound asset registry] --> Event[PHASESoundEvent per asset]
        Listener --> Engine[PHASEEngine]
        EnvUpdate --> Engine
        Occluder --> Engine
        Event --> Engine
        Engine --> Spatializer[HRTF mixer]
        Spatializer --> Speaker
    end
```

### Core Audio ring buffer

`CircleBuffer` uses `std::atomic<uint32_t>` head/tail with
`memory_order_acquire`/`release` fences. A separate monotonic
`framesConsumed` counter lets `SNDDMA_GetDMAPos` report the right DMA
index to Quake's mixer — `head` alone is a position inside the proxy
ring, which is a different size than `sn.buffer`.

At startup, `SNDDMA_Init` queries the default device and falls back to
44.1 kHz if the query fails. The mixer caps its rate at 48 kHz and leaves
conversion for higher-rate devices to Core Audio. The output unit starts
after the first mix.

`SubmitDMA` uses the difference between absolute painted frame counts.
Equal circular positions can describe either zero frames or a full period.
Counting frames before wrapping prevents the first full buffer from being
discarded. The callback zero-fills any short read and counts missing frames
separately from valid samples with zero amplitude.

### PHASE BSP occluder

`MQ_PHASE_BuildOcclusionFromBSP` walks `cl.worldmodel->surfaces`, filters
out sky/liquid faces, fan-triangulates each polygon, and builds an
`MDLMesh` wrapped in a `PHASEShape` + `PHASEOccluder`. The listener's
current leaf contents drives a `PHASEGeometricSpreadingDistanceModelParameters`
swap so underwater / lava / air all have distinct cull distances.

---

## 9. Input

Each input source feeds Quake's `Key_Event` + `IN_Move` callbacks.

```mermaid
flowchart LR
    subgraph macOS[macOS event loop - sys_macos.m]
        NSE[NSEventMaskAny]
        NSE --> KD[KeyDown/KeyUp]
        NSE --> MM[MouseMoved]
        NSE --> FC[FlagsChanged — modifiers]
        NSE --> MB[Mouse buttons]
    end

    KD --> MapKey[Carbon keycode → K_ constant]
    FC --> ShiftMap["Shift/Ctrl/Option → K_SHIFT, K_CTRL, K_ALT"]
    MapKey --> KeyEvent[Key_Event]
    ShiftMap --> KeyEvent

    MM --> Mouse{raw_mouse cvar}
    Mouse -->|1 default| CGE[CGEvent delta X/Y]
    Mouse -->|0| NSD[NSEvent deltaX/deltaY]
    CGE --> MouseXY[mouse_x/mouse_y accumulator]
    NSD --> MouseXY

    subgraph Controller[in_gamecontroller.mm]
        GCE[GCExtendedGamepad polling]
        GCM[GCMotion gyro if available]
        GCB[GCDeviceBattery]
        GCE --> IC[IN_Commands — buttons]
        GCM --> GyroAim[joy_gyro_enabled]
        GCB --> BatteryWarn[Low-battery Con_Printf]
    end

    MouseXY --> INMove[IN_Move yaw/pitch]
    IC --> KeyEvent
    GyroAim --> INMove

    INMove --> Host[Host_Frame]
    KeyEvent --> Host

    subgraph Haptics[Core Haptics]
        IC --> IFP[Per-weapon adaptive trigger]
        IFP --> DS[DualSense setMode Weapon/Vibration]
        IC --> HapticEvent[IN_PlayWeaponHaptic]
    end
```

Modifier keys arrive as `NSEventTypeFlagsChanged` events, not
KeyDown/KeyUp. The dispatch table translates bitmask transitions to
Quake's `Key_Event(K_SHIFT, down)` etc., which then populates
`shift_down` in `keys.c` so the console's `keyshift[]` table converts
`-` → `_`, `1` → `!`, etc. This is the code path the initial "underscore
doesn't work in console" bug landed on.

---

## 10. SwiftUI launcher ↔ engine bridge

```mermaid
flowchart TB
    subgraph SwiftUI[SwiftUI launcher - MetalQuakeLauncher.swift]
        Store[MQSettingsStore AppStorage]
        Store --> Maps[Maps tab]
        Store --> Saves[Saves tab]
        Store --> Demos[Demos tab]
        Store --> MP[Multiplayer tab]
        Store --> Settings[Settings tab]
        Store --> About[About tab]
    end

    subgraph Bridge[MetalQuakeBridge.m C ABI]
        BridgeFuncs["MQBridge_*()"]
        BridgeFuncs --> Cvars[Cvar_SetValue]
        BridgeFuncs --> Cbuf[Cbuf_AddText - console queue]
        BridgeFuncs --> SaveCfg[MQ_SaveSettings]
    end

    subgraph Engine[Engine]
        CvarStore[cvar_vars linked list]
        SettingsStruct[MetalQuakeSettings struct]
        Cbuffer[Console command buffer]
    end

    Maps --> BridgeFuncs
    Saves --> BridgeFuncs
    Demos --> BridgeFuncs
    MP --> BridgeFuncs

    Settings --> |onChange hot reload| BridgeFuncs
    Settings --> |Apply button| BridgeFuncs

    BridgeFuncs --> SyncSettings[MQBridge_SyncSettings - UserDefaults to struct to cvars]
    Cvars --> CvarStore
    Cbuf --> Cbuffer
    SaveCfg --> Disk[id1/metal_quake.cfg]

    SyncSettings --> SettingsStruct
```

### Settings persistence

1. `sys_macos.m` initializes defaults and loads `id1/metal_quake.cfg`
   before `Host_Init`. The renderer allocates RT textures using
   `metalfx_scale` times the 320×240 software size. Scale 4 gives 1280×960.
2. `Host_Init` reloads settings from the active game directory.
   On normal launches, `MQBridge_SyncSettings` overlays existing SwiftUI
   `mq_*` preferences. The renderer needs a restart to resize RT textures.
3. `MQ_ApplySettings` updates live console variables. Startup scripts can
   override values through `config.cfg` and `autoexec.cfg`.
4. Apply and the normal window-close path save the settings file. The
   benchmark skips launcher preference synchronization and configuration
   writes on shutdown. Its test script creates separate temporary files.

### Console command interplay

The Maps / Saves / Demos / Multiplayer tabs all funnel through
`Cbuf_AddText` rather than calling engine primitives directly — they
queue console commands like `map e1m1`, `load quick`, `playdemo demo1`,
`connect 192.168.1.5:27500`. This ensures every UI action is also
reachable from the console and goes through Quake's normal command
parsing.

### SharePlay

`QuakeGroupActivity: GroupActivity` is declared in the Swift launcher
with `@objc(MQSharePlayManager)` pinning so `NSClassFromString` can find
the ObjC-exported class. The C bridge in `MQ_Ecosystem.m` looks up the
class by name and calls `observeIncoming` / `startSession(serverAddress:mapName:)`
via `performSelector:` / `NSInvocation` so the engine never has to link
Swift concurrency directly.

---

## 11. Build & distribution

```mermaid
flowchart LR
    Src[src/core + src/macos] --> Clang[clang / clang++]
    Swift[MetalQuakeLauncher.swift] --> Swiftc[swiftc]
    Metal[*.metal files] --> MetalToolchain["xcrun metal + metallib"]

    Clang --> Obj[build_obj/*.o]
    Swiftc --> Obj
    MetalToolchain --> Metallib[quake_rt.metallib]

    Obj --> Link[clang++ link]
    Link --> Bin[quake_metal binary]
    Bin --> Bundle[build/Quake.app bundle]
    Metallib --> Bundle
    InfoPlist[Info.plist heredoc] --> Bundle

    Bundle --> Sign{"MQ_SIGN_IDENTITY set?"}
    Sign -->|No| AdHoc[codesign --sign -]
    Sign -->|Yes| DevID[codesign --sign DevID Application + options runtime]
    DevID --> Notary["ditto + notarytool submit + stapler staple"]
```

The build script (`./build.sh`) does incremental compile keyed on
clang `-MMD` depfiles (`build_obj/*.d`) — an object rebuilds when its
source **or any header prerequisite** changes, not just the translation
unit's own mtime. It weak-links MetalFX + PHASE so older macOS versions boot but
degrade, and generates the bundle's `Info.plist` via a heredoc. Metal
shaders compile through `xcrun metal`; the Metal Toolchain is a separate
Xcode download (`xcodebuild -downloadComponent MetalToolchain`) on
macOS 15+.

---

## 12. Test harness

`tests/run.sh` compiles + runs each `test_*.cpp` as a standalone
executable. Tests that reference `MQ_GetSettings` / `MQ_SaveSettings`
auto-link `Metal_Renderer_Main.cpp`; others (like the address-compare
semantics test) are self-contained.

| Test | Coverage |
|---|---|
| `test_settings.cpp` | 34 settings fields saved and reloaded |
| `test_addr.cpp` | IPv4 address comparison semantics |
| `test_ringbuffer.cpp` | Full DMA submission, time reset, wraparound, underrun and concurrent stereo transfer |

The ring-buffer test exercises the lock-free audio hand-off described in
§8. `CircleBuffer` was extracted into `src/macos/circlebuffer.hpp` so the
test can include it without linking Core Audio.

The settings test caught a real regression: the fscanf loop in
`MQ_LoadSettings` was aborting at the top-of-file `//` comment line,
silently dropping every saved setting on load. The line-oriented `fgets`
+ comment-skip rewrite is what replaced it.

---

## 13. Frame pacing and console variables

`Host_FilterTime` defaults to 120 FPS for solo play and limits multiplayer
to 72 FPS. For `-mqbench` demo playback, `host_maxfps 0` bypasses the cap
and the one-millisecond simulation floor. The classic `timedemo` command
has its own timing path.

`MQ_CompletedFrames` counts successful Metal render command buffers.
The window title samples the counter roughly every half second. For
benchmarks, `MQ_StartFrameStats` begins collecting GPU end timestamps
after warmup. The average uses completed frames divided by elapsed time.
`MQ_ReportGPU` sorts the timestamps, counts the busiest rolling second
and calculates median and p99 intervals between successive completions.
The reported total GPU and audio counters include startup and warmup.

The hidden `-mqbench -offscreen` path replaces the window drawable with
private render targets sized for the backing scale. It skips presentation.
The [benchmark guide](tests/README.md) lists the supported profiles.


New cvars introduced by the Apple Silicon port (beyond Quake's 1996 set):

| Cvar                   | Default | Where                          | Effect                                                        |
| ---------------------- | ------- | ------------------------------ | ------------------------------------------------------------- |
| `host_maxfps`          | 120     | `host.c`                       | Solo frame limit, valid values 10–1000                        |
| `vid_rtx`              | 1       | `vid_metal.cpp`                | Toggle path-tracing world                                     |
| `r_svgf`               | 0       | `vid_metal.cpp`                | 0 off, 1 reprojection, 2 full variance-guided                 |
| `r_frameinterp`        | 0       | `vid_metal.cpp`                | MetalFX Frame Interpolation                                   |
| `r_rt_split_blas`      | 0       | `vid_metal.cpp`                | Split world + entity BLAS with instance offsets               |
| `r_restir`             | 0       | `vid_metal.cpp`                | ReSTIR DI over emissive world triangles                       |
| `vid_vsync`            | 0       | `vid_metal.cpp`                | `CAMetalLayer.displaySyncEnabled`                             |
| `vid_fullscreen`       | 0       | `vid_metal.cpp`                | `-[NSWindow toggleFullScreen:]`                               |
| `joy_gyro_enabled`     | 0       | `in_gamecontroller.mm`         | Add controller gyro deltas to view                            |
| `joy_gyro_yaw`         | 30      | `in_gamecontroller.mm`         | Gyro yaw sensitivity                                          |
| `joy_gyro_pitch`       | 20      | `in_gamecontroller.mm`         | Gyro pitch sensitivity                                        |
| `joy_sensitivity`      | 1.0     | `in_gamecontroller.mm`         | Stick/controller global scale                                 |
| `showfps`              | 0       | `screen.c`                     | Top-right FPS overlay (0.25s smoothed)                        |

Settings-struct-driven (set via launcher or in-game menu rather than
raw cvar): `fov`, `gamma`, `hud_scale`, `crt_mode`, `ssao_enabled`,
`edr_enabled`, `underwater_fx`, `liquid_glass_ui`, `chromatic_aberration`,
`high_contrast_hud`, `neural_denoise`, `mesh_shaders`, `spatial_audio`,
`audio_mode`, `master_volume`, `music_volume`, `haptic_intensity`,
`controller_deadzone`, `raw_mouse`, `invert_y`, `auto_aim`,
`mouse_sensitivity`, `rt_quality`, `metalfx_mode`, `metalfx_scale`,
`coreml_textures`, `subtitles`.

Console commands: `mq_info` dumps current state, `dumpcvars` lists every
registered cvar.

---

## 14. Deferred / honest scope-outs

| Item                                      | Status                              | Why                                                                                     |
| ----------------------------------------- | ----------------------------------- | --------------------------------------------------------------------------------------- |
| PostFX pipeline cache over 5 FCV variants | Wired                               | `GetPostFXPipeline(mask)` builds + caches a specialized variant per 5-bit settings mask; selected per-frame in the composite pass. Disabled stages are dead-code-eliminated instead of runtime-branched. |
| Trained Real-ESRGAN weights               | Load path ready                     | `.mlmodelc` is deterministic conv; trained weights need a training pipeline we don't run|
| macOS Game Mode assertions                | Info.plist category set             | Gates require runtime assertion + Game Center sign-in                                   |
| App Sandbox entitlements                  | Not configured                      | Distribution via Mac App Store would need a sandbox plist + access prompts              |
