# Whisky 🥃

A SwiftUI macOS app for running Windows games via Steam on Apple Silicon. This
is a hard fork of the archived
[Whisky-App/Whisky](https://github.com/Whisky-App/Whisky), retargeted at Steam
gaming:

- **Valve proton-wine 11.0** (`x86_64` under Rosetta 2) with a native **arm64 `wineserver`**, **msync** in-process synchronization, macOS QPC fast-path, and unified Cocoa/Win32 focus handling
- **Automatic C++26 x87-to-SSE2 JIT** ([`runtime/x87-jit/`](runtime/x87-jit)) auto-loaded via `whisky_x87jit.dll` for 32-bit Windows executables to eliminate Rosetta 2 x87 DSP/math stalls (set `WHISKY_X87_JIT=0` to disable)
- **Mullion** translating D3D10/11/12 and DXGI directly to Metal
- **DXVK** for D3D8/9
- **KosmicKrisp** (Mesa Vulkan-on-Metal) for Vulkan applications

Architecture and engineering detail live in [`CLAUDE.md`](CLAUDE.md) and [`docs/`](docs).

## System requirements

- Apple Silicon (M-series)
- macOS 27.0 or later

New bottles use Windows 11 mode. Older bottles are migrated to Windows 11 before
their next program launch; the GUI does not offer a Windows version selector.

## Install

Download the latest build from this fork's
[Releases](https://github.com/cyyever/Whisky/releases), or build from source.

## Build

Use a Swift 6.4 toolchain (validated with Swift 6.4.2 / Xcode 27.2).

```bash
make llvm-mingw      # one-time: build LLVM 23 Windows PE cross-toolchain
make x86-deps        # one-time: cross-build Wine's x86_64 libraries
make ffmpeg          # one-time: build x86_64 FFmpeg (for GStreamer + Proton)
make gstreamer       # one-time: build x86_64 GStreamer (for Proton)
make kosmickrisp     # one-time: build Mesa KosmicKrisp Vulkan-on-Metal driver
make llvm-x86        # one-time: build LLVM 23 static libraries for Mullion
make proton          # build proton-wine, whisky_x87jit.dll, and Mullion (D3D10/11/12 + DXGI)
make dxvk            # build DXVK (D3D8 + D3D9), install as Wine builtins
make app             # build and install /Applications/Whisky.app (or: make run)
make test            # run automated regression & sanitizer suite (ASan/UBSan/LSan/TSan)
```

Set `WHISKY_MULLION_LLVM` to use an existing LLVM 23 prefix instead of running
`make llvm-x86`. See [`CLAUDE.md`](CLAUDE.md) for the full fresh-machine
bootstrap and debugging options.

## My game isn't working

Some games need extra steps. See [`docs/`](docs) and [`CLAUDE.md`](CLAUDE.md) for
Steam proxy configuration, launch diagnostics, and controller setup.

## Credits

- [proton-wine](https://github.com/ValveSoftware/wine) by Valve, and [WineHQ](https://www.winehq.org)
- [DXVK](https://github.com/doitsujin/dxvk) by doitsujin
- [Mullion](https://github.com/cyyever/mullion) for D3D10/11/12 and DXGI on Metal
- [KosmicKrisp / Mesa](https://gitlab.freedesktop.org/mesa/mesa) by LunarG and the Mesa project
- Built on the original Whisky by Isaac Marovitz and contributors.

## License

GPLv3 — see [`LICENSE`](LICENSE).
