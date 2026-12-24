# NppDOOM for Nextpad++ (macOS)

macOS port of the Windows Notepad++ plugin **NppDOOM** (GPL-3; DOOM lineage).
Plays DOOM in a document tab, drawn as text into a real buffer. Start it from
Plugins ▸ NppDOOM ▸ Run DOOM; switching to another tab pauses it.

- **Keys**: WASD / arrows move, F fires, E or Space uses, Shift runs, Tab
  automap, Esc menu. Letters/digits pass through for cheats and savegame names.
- **Render modes** (cycle with `.` / `,`): mono glyphs · highlight (entities
  coloured by kind) · true colour · backdrop (colour boxes under the glyphs) ·
  g-buffer (pure colour blocks).
- Ships with **Freedoom** (freedoom.github.io); your own IWADs go into
  `plugins/Config/NppDOOM/iwad/` and are picked in Settings.
- Sound is not ported yet (silent v1, as planned).

## Architecture

The headless **MJDOOM** engine (chocolate-doom lineage, portable C17) builds as
`MJDOOM.dylib` with three small macOS shims (malloc-zone private heap,
monotonic-clock ticks + usleep, a plain UTF-8 validator). The plugin dlopens a
fresh copy per session — Doom keeps its state in globals, and a fresh module
per run restores restartability exactly as the Windows build gets it from
reloading `MJDOOM.dll`. Frames arrive through the engine's `present` callback
and are written with `SCI_REPLACETARGETMINIMAL` diffs + per-mode style tables
+ an allocated value-coloured full-box indicator. Input is a local NSEvent
monitor (in-process, no TCC) active only while the canvas tab is frontmost.

Works on host 1.1.3+ (`NPPN_FILECLOSED` stops the session when the canvas
closes; `NPPM_SETUNTITLEDNAME` naming is a harmless no-op before 1.1.5).

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
make -C build -j8
make -C build install   # NppDOOM.dylib + MJDOOM.dylib + freedoom/ → …/plugins/NppDOOM/
```
