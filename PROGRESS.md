# Metal Quake project status

The current baseline is the [Ultra implementation at c9af3c5](https://github.com/mstits/Metal-Quake/commit/c9af3c5) on `main`. The documentation commits that follow it describe that build. The changes since v1.4.0 are tracked as [unreleased](CHANGELOG.md#unreleased).

[Run the game](README.md#build) · [Architecture](TECHNICAL.md) · [Repeat the benchmarks](tests/README.md) · [Open checks](#remaining-checks)

## What works in the tested build

| Area | Evidence | Limit |
|---|---|---|
| App | Apple Silicon bundle built and passed strict signature verification | Distribution signing and notarization need separate verification |
| Gameplay | A local player entered `start.bsp` and the demo ran on `e1m3.bsp` | Short runs do not cover a full campaign |
| Rendering | The windowed Ultra run completed 1,027 RT passes and 1,042 render frames including startup | RT passes and presented images are different counters |
| GPU validation | A separate offscreen Ultra run completed with Metal API validation enabled and zero reported GPU errors | Validation overhead affects timing |
| Sound effects | Core Audio consumed nonzero samples at 44.1 kHz with zero missing frames | The counters end at the callback |
| Unit tests | Settings serialization, address comparison and the audio queue passed | These tests use no live GPU, server or playback device |

## Benchmark record

M4 Max, `demo1`, 1280×960 Ultra, 2560×1920 backing target, no engine cap, VSync off. Each run used a one-second warmup followed by eight measured seconds. The following timings exclude Metal API validation.

| Run | Average FPS | Best second | Median interval | p99 interval |
|---|---:|---:|---:|---:|
| Windowed | 115.0 | 121 | 8.34 ms | 15.89 ms |
| Windowed with captures | 108.1 | 121 | 8.34 ms | 18.50 ms |
| Offscreen | 202.6 | 231 | 4.72 ms | 6.97 ms |

```mermaid
flowchart TD
    Demo["Same demo and Ultra configuration"] --> Mode{"Measurement path"}
    Mode -->|Window| Drawable["Acquire drawable and present"]
    Mode -->|Offscreen| Texture["Render into a private texture"]
    Drawable --> Timing["Count completed Metal frames"]
    Texture --> Timing
    Timing --> Report["Average FPS, busiest second and frame intervals"]
```

The highest offscreen rate describes work completed without window presentation. The windowed result best represents the tested gameplay setup. The GPU encoded an interpolation texture, but that texture did not add a presented frame. See [how timing works](TECHNICAL.md#frame-pacing-and-measurements).

## Remaining checks

- **Gameplay and physics.** Compare movement, jumping and collisions at 72 and 120 FPS on the same map. Complete a level transition, save, reload and check the next map for stale history.
- **Visual quality.** Compare the RT and software paths. Check stationary and moving objects, HUD edges, underwater transitions and bright emissive areas. Exercise mesh shading separately with RT disabled.
- **Audio.** Confirm audible effects on built-in speakers and a high-rate USB interface. Check PHASE positioning and output changes independently of callback counts. CD music playback remains unimplemented.
- **Controllers and services.** Verify trigger profiles against actual weapon IDs, launcher visibility on supported systems, LAN discovery, a two-machine game, SharePlay and Game Center authentication.
- **Rendering work still open.** The variance texture is generated but unused by the bilateral filter. Interpolated images are encoded without presentation. The BGRA8 output limits highlight range. The bundled models are placeholders.

## Branch integration

At cleanup, GitHub listed only `main`. The feature branch `v1.4.0-docs-and-rt` ended at [a3f9f52](https://github.com/mstits/Metal-Quake/commit/a3f9f52). Merge [5359e85](https://github.com/mstits/Metal-Quake/commit/5359e85) preserved its complete history. The remote branch was removed after checking it contained no unique commits.

| Revision | Work |
|---|---|
| [e25baf2](https://github.com/mstits/Metal-Quake/commit/e25baf2) | Full-period audio submission, MetalFX output, in-flight buffers and solo frame limit |
| [d712669](https://github.com/mstits/Metal-Quake/commit/d712669) | Uncapped demo timing, completion timestamps and hidden benchmarks |
| [c9af3c5](https://github.com/mstits/Metal-Quake/commit/c9af3c5) | Ultra profile, motion vectors, interpolation, depth conversion and HUD color |
| [652c902](https://github.com/mstits/Metal-Quake/commit/652c902) | Published branch cleanup record |

To verify the remote branch list and the merged tip from a local checkout, run the following commands.

```sh
git fetch origin --prune '+refs/heads/*:refs/remotes/origin/*'
git ls-remote --heads origin
git branch -r --no-merged origin/main
git merge-base --is-ancestor a3f9f522603a6f4137ef5f602f2afec665b7dbce origin/main
```

An empty third result means every fetched remote branch tip is reachable from `origin/main`. The last command returns status 0 if the former tip remains in the published history.

## Historical reports

The [earlier development notes](https://github.com/mstits/Metal-Quake/blob/652c902/PROGRESS.md#historical-reports) preserve the original observations through v1.4.0. Use the [changelog](CHANGELOG.md) for the release timeline.
