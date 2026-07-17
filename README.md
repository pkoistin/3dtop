# 3dtop

A native macOS 3D process viewer. Your running applications are rendered as
planets in space, arranged by a physics simulation around two suns that
represent the CPU's Performance and Efficiency core clusters.

- **Sphere size** — memory (RSS): the bigger the ball, the more memory it uses
- **Color** — memory heat: green (low) → red (high)
- **Rings** — processes using more than 1 GB get a Saturn-style ring
- **Two suns** — Apple Silicon P-core cluster (warm) and E-core cluster (blue);
  each process is pulled toward the cluster its scheduling priority steers it
  to (a real scheduler tendency — macOS exposes no hard per-process core
  affinity)
- **Distance from the sun** — resource hunger (RAM + CPU): hungry processes
  sink toward their sun, idle ones float out
- **Lines** — parent-child process relations, which also act as springs in the
  layout, so process families stay together
- Processes repel each other like magnets (bigger bodies push harder) and a
  collision pass guarantees spheres never touch or overlap
- Shows only processes you started: Dock-visible apps and their helpers,
  refreshed every 4 seconds

## Requirements

- macOS 12 or later (Apple Silicon recommended; the two suns map to the P/E
  core clusters reported by `sysctl hw.perflevel*`)
- Swift 5.9+ toolchain — either Xcode or the Xcode Command Line Tools:

  ```sh
  xcode-select --install
  ```

## Build

```sh
git clone https://github.com/pkoistin/3dtop.git
cd 3dtop
swift build -c release
```

## Run

```sh
./.build/release/3dtop
```

## Controls

| Action | Input |
| --- | --- |
| Orbit the camera | click + drag |
| Zoom in/out | scroll or pinch |
| Pan | Option + drag |
| Reset view | double-click background |
| Quit | Cmd+Q |

## License

[Apache 2.0](LICENSE)
