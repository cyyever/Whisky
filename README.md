# Flagon

> **莫使金樽空对月**
> *"Don't leave your golden flagon staring at the moon with nothing inside."* — Li Bai (trans. Arthur Cooper)

A clean, native macOS app for running Windows games and Steam on Apple Silicon — without managing Wine bottles by hand.

## Highlights

- **Zero-config program grid** — Install Steam or add any Windows executable directly; each app gets its own isolated environment automatically.
- **Drag-and-drop companion runner** — Drop an installer, mod, or patch onto any app card (or right-click → *Run File with…*) to launch it inside that app's environment.
- **Smooth playback & high-refresh displays** — Hardware-accelerated video playback in Steam and games, plus per-app frame rate limits (*Auto / 60 / 30 fps*) for older titles on 120 Hz displays.

## Requirements

- Apple Silicon (M-series)
- macOS 27.0+
- Rosetta 2 (`softwareupdate --install-rosetta`)

## Install

Download the latest release from [Releases](https://github.com/cyyever/Flagon/releases) and move `Flagon.app` to `/Applications`.

Because community builds are ad-hoc signed, clear the quarantine attribute once after downloading:

```bash
xattr -dr com.apple.quarantine /Applications/Flagon.app
```

### Build from source

Requires Swift 6.4.2 / Xcode 27.2:

```bash
make llvm-mingw x86-deps ffmpeg gstreamer kosmickrisp llvm-x86  # one-time dependencies
make proton mullion dxvk app                                    # build & install /Applications/Flagon.app
make test                                                       # regression suite
```

See [`CLAUDE.md`](CLAUDE.md) and [`docs/`](docs) for architecture notes and troubleshooting.

## Credits

- [proton-wine](https://github.com/ValveSoftware/wine) / [WineHQ](https://www.winehq.org)
- [Mullion](https://github.com/cyyever/mullion), [DXVK](https://github.com/doitsujin/dxvk), [KosmicKrisp / Mesa](https://gitlab.freedesktop.org/mesa/mesa)
- Zhongshan Bronze Seal Script (`JFZSKSealScript_V3`, SIL OFL 1.1)
- Originally derived from the archived [Whisky](https://github.com/Whisky-App/Whisky) (GPLv3) by Isaac Marovitz and contributors

## License

GPLv3 — see [`LICENSE`](LICENSE).
