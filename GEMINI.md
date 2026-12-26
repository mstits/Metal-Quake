# Metal Quake engineering notes

This file records implementation constraints and review checks for contributors. The [technical guide](TECHNICAL.md) describes the data flow. Use the [test guide](tests/README.md) to reproduce a run.

## 1. Build the same target you plan to test

Use `./build.sh` from the project root for the signed development bundle. Check the build log as well as the exit code. The script can skip a failed Swift or standalone shader compilation and can continue after a signing warning.

- Keep engine simulation and protocol code in `src/core`. Platform frameworks and the AppKit loop live in `src/macos`.
- Check `build.sh` when adding a translation unit. The CMake source list differs from the app build.
- Inspect the inline Metal sources in `vid_metal.cpp` when changing the active RT kernel or compositor. The standalone `.metal` files also pass through the build script.
- Keep local game data, raw models, test logs, captures, Finder metadata and app bundles out of source commits.

## 2. Preserve indexed composition

The RT sentinel is **254**. Preserve the software depth pass before clearing color, then draw sprites, particles and HUD elements. If the HUD appears over a blank world, check the index upload, fragment texture 2, the RT pipeline and the current IAS. Test both `vid_rtx 0` and `vid_rtx 1`.

## 3. Keep dimensions and units explicit

The software buffer is 320×240. RT scale multiplies those dimensions at startup. Window points, backing pixels and RT pixels can all differ. Rebuild dependent textures and scalers together when changing allocation logic. The hidden benchmark uses the screen backing scale because an unpresented drawable can be zero-sized.

Motion is a pixel offset from the current hit to its previous projection. Depth is distance divided by 100000. Apply conversions once at each consumer. Test a stationary camera, a pan, a map transition and a water boundary after changes.

## 4. Protect in-flight data

`VID_Update` rotates through three slots. Keep mutable argument buffers, instance offsets and indexed uploads separate across slots. Preserve the semaphore release on early exits and completion. Compute and render encoding can overlap on the CPU. The render command buffer still waits for the compute signal before sampling world color.

An empty shader archive needs a valid descriptor. Scratch size queries can return zero, so the renderer requests at least 256 bytes. Use Metal API validation on a fresh benchmark directory to exercise both cases.

## 5. Translate local primitive IDs

A hit's `primitive_id` is local to its bottom-level acceleration structure. Combine it with `instanceOffsets[instance_id]` before accessing global indices or `TriTexInfo`. Check primary, reflected, refracted and GI hits.

- Unified mode uses a zero base.
- Split mode uses zero for the world and the world triangle count for entities.
- The current implementation still builds or refits unified geometry before choosing the IAS path. Profile both modes before claiming a speedup.
- If a CPU struct changes, compare stride, alignment and every field with the inline shader declaration. Rebuild and test maps containing animated models.

## 6. Separate optional processing paths

`r_svgf 2` computes variance. The current bilateral dispatch reads color and depth. Adding variance-guided weights requires an explicit shader input and binding. `neural_denoise` normally selects the bilateral path. `MQ_MPS_DENOISE=1` selects the optional Gaussian implementation when available.

`coreml_textures` affects atlas processing. The bundled placeholder models and a successful model load do not establish trained inference or Neural Engine execution. Frame interpolation also has a limited scope. It encodes a texture without presenting additional frames.

## 7. Check input and audio on devices

The controller bridge translates buttons into key events. Confirm current key bindings and compare numeric weapon cases with `IT_*` constants in `quakedef.h` before changing adaptive-trigger or haptic mappings. Exercise launcher focus, mouse capture and modifier release after switching applications.

The mixer tracks stereo frames while the DMA cursor counts individual samples. Test full-period writes, wraparound and mixer resets. Core Audio callback counters cannot confirm physical output, PHASE positioning or device switching.

## 8. Review a change

```sh
./build.sh
./tests/run.sh
codesign --verify --deep --strict build/Quake.app
git diff --check
```

For rendering changes, use `./tests/benchmark.sh --ultra` and repeat with `MTL_DEBUG_LAYER=1 ./tests/benchmark.sh --offscreen --ultra`. Both play sound. Record the commit, hardware, profile, target, cap, VSync, validation state, average FPS, peak second and p99 interval. Compare equivalent runs.

Update the relevant diagram in [TECHNICAL.md](TECHNICAL.md), public behavior in [README.md](README.md), reproduction steps in [tests/README.md](tests/README.md) and release notes in [CHANGELOG.md](CHANGELOG.md). Keep historical results tied to the revision that produced them.
