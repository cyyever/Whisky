# Flagon

> *"Don't leave your golden flagon staring at the moon with nothing inside."* — Li Bai (trans. Arthur Cooper)

A SwiftUI macOS app for running Windows games via Steam on Apple Silicon, built on:

- **proton-wine 11.0** (Rosetta 2 `x86_64`, native `arm64` `wineserver`, `msync`, automatic 32-bit x87-to-SSE2 JIT)
- **Mullion** (D3D10/11/12 & DXGI → Metal)
- **DXVK** (D3D8/9) & **KosmicKrisp** (Mesa Vulkan → Metal)

See [`CLAUDE.md`](CLAUDE.md) and [`docs/`](docs) for architecture and troubleshooting.

## Requirements

- Apple Silicon (M-series), macOS 27.0+
- Windows 11 bottle mode (older bottles migrate automatically)

## Install

Download from [Releases](https://github.com/cyyever/Flagon/releases) or build from source (Swift 6.4.2 / Xcode 27.2):

```bash
make llvm-mingw x86-deps ffmpeg gstreamer kosmickrisp llvm-x86  # one-time deps
make proton dxvk app                                            # build & install /Applications/Flagon.app
make test                                                       # regression & sanitizer suite
```

## Credits

- [proton-wine](https://github.com/ValveSoftware/wine) / [WineHQ](https://www.winehq.org)
- [Mullion](https://github.com/cyyever/mullion), [DXVK](https://github.com/doitsujin/dxvk), [KosmicKrisp / Mesa](https://gitlab.freedesktop.org/mesa/mesa)
- Originally derived from the archived [Whisky](https://github.com/Whisky-App/Whisky) (GPLv3) by Isaac Marovitz and contributors

## License

GPLv3 — see [`LICENSE`](LICENSE).
