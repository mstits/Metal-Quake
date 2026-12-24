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

These runs open a game window and play sound effects through the default
output. They require a Metal device and a local `id1/pak0.pak` containing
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

Each profile measures eight seconds of completed Metal frames after demo
sign-on. The script checks for completed RT passes, GPU command errors,
nonzero Core Audio samples and missing audio frames. It cannot verify
speaker audibility, physical display refresh or visual correctness.
Validation adds overhead, so compare performance with validation disabled.

The default single-player limit is 120. Enter `host_maxfps 72` in the
console to restore the original limit. Multiplayer remains capped at 72.
