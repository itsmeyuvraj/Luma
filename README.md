# Luma – High‑Performance Media Player

## Overview
Luma is a modern macOS media player designed for smooth, low‑latency playback of video and audio. It leverages GPU‑accelerated rendering and a high‑performance audio pipeline to deliver a responsive experience even with high‑resolution content.

## Features
- **GPU‑accelerated Metal pipeline & HDR/Dolby Vision** – Hardware VideoToolbox decoding, 10‑bit PQ/HLG Extended Dynamic Range (EDR) tone‑mapping, Dolby Vision Profile 5 & 8.1 dynamic mapping, and real‑time GPU Color Scopes (`⌥I`).
- **MetalFX Spatial Upscaling, Cinema Shaders & Auto‑Crop** – Apple MetalFX spatial upscaling with Debanding, Contrast‑Adaptive Sharpening (CAS), Anime Line Restoration, and hysteresis‑stabilized Auto Black‑Bar Crop.
- **Cinema Audio Engine** – 10‑band parametric EQ presets, Night Mode DRC, multichannel 5.1/7.1 downmix & spatial pass‑through, automatic silence skip (2.0x), and scrubber audio waveform visualization.
- **Bilingual Subtitles, AI Transcription & Word Lookup** – SRT, VTT, ASS/SSA (`\an1..9` alignment, `\pos`, styling), PGS bitmaps, dual bilingual subtitle tracks, on‑device Speech transcription/translation, and `⌥+Click` macOS Dictionary lookup with configurable auto‑pause.
- **Instant Subtitle & Chapter Search (`⌘F`)** – Live full‑text cue & chapter search with query highlighting, keyboard navigation, and hover/scroll thumbnail previews.
- **Lossless A‑B Clip & GIF Exporter (`⇧⌘E`)** – Keyframe‑aligned MP4/MKV copy plus H.264, HEVC, ProRes 422, and Animated GIF export with estimated frame count and optional subtitle burn‑in.
- **Smart Intro/Credits Skip (`K`) & LAN Watch‑Together (`⌘⇧W`)** – Automatic chapter/silence intro detection, zero‑config Bonjour P2P Watch‑Together rooms, Picture‑in‑Picture, playlists, and `⌘/` shortcut overlay.
- **Automated Test Suite** – Unit and integration tests covering HDR10/EDR & Dolby Vision Metal rendering, MetalFX/shaders, CoreAudio routing, subtitle styling, clip export, and LAN sync.

## Installation
### Homebrew (Recommended)
Install Luma directly into `/Applications/Luma.app` via the Homebrew tap (macOS 14+ / Apple Silicon):

```bash
brew tap itsmeyuvraj/tap
brew install luma
```

Or install in one command without running `brew tap` separately:

```bash
brew install itsmeyuvraj/tap/luma
```

Upgrade or uninstall:

```bash
brew upgrade --cask luma
brew uninstall --cask luma
```

### Pre‑built Release
Download the latest **`Luma-<version>.dmg`** from the [GitHub Releases](https://github.com/itsmeyuvraj/Luma/releases) page (built via GitHub Actions on each release tag) and drag **Luma.app** into `/Applications`, or if built locally in `dist/`:
```bash
open dist/Luma.app
```
Drag the app to your `/Applications` folder.

## Building from Source
#### Prerequisites
- macOS 14+ (Apple Silicon / `arm64`)
- Xcode 16+ (Swift 6.0)
- `xcodegen` (for project generation)
- Homebrew `ffmpeg` (`brew install ffmpeg`)

#### Steps
```bash
# Clone the repository
git clone git@github.com:itsmeyuvraj/Luma.git
cd Luma

# Generate the Xcode project (if needed)
xcodegen generate

# Build Release and package the standalone app
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project Luma.xcodeproj -scheme Luma -configuration Release \
  -derivedDataPath .build/DerivedData build
./Scripts/bundle_standalone.sh
```
The resulting `.app` bundle will be placed in `dist/Luma.app`. You can also generate verified release packages (`dist/Luma-<version>.dmg` for GitHub Releases and `dist/Luma-<version>.zip` for Homebrew Cask) with `./Scripts/package_cask.sh 1.0.0`. Standalone bundles include GPLv3-licensed FFmpeg and codec libraries (`x264`, `x265`) and convey `LICENSE` and `THIRD_PARTY_LICENSES.md` inside `Contents/Resources/`.

## Usage
- Launch **Luma** from the Applications folder or via the command line:
  ```bash
  open -a Luma
  ```
- Use the menu bar, floating HUD, or keyboard shortcuts (press `⌘/` in app for the full list):
  - `Space` – Play / Pause
  - `← / →` – Seek ±5s (`⇧← / ⇧→` fine ±1s, `,` / `.` frame step)
  - `⌥← / ⌥→` – Previous / Next chapter
  - `K` – Skip Intro / Outro (when active)
  - `L` – Mark / clear A‑B Loop (`⇧⌘E` to export clip / GIF)
  - `↑ / ↓` / `M` – Volume up/down / Mute
  - `F` (`2× Click`) – Toggle fullscreen (`⌥⌘P` Picture in Picture, `R` cycle aspect ratio)
  - `I` / `⌥I` – Toggle pipeline stats / real‑time GPU Color Scopes
  - `A` / `S` – Cycle Audio / Subtitle track (`B`/`N` audio delay ±50ms, `G`/`H` subtitle timing ±0.1s)
  - `⌘F` – Search subtitles & chapters (`⌥+Click` on a subtitle word for dictionary lookup)
  - `P` – Toggle playlist drawer | `⌘S` – Save HDR/SDR screenshot | `⌘⇧W` – LAN Watch‑Together (local Wi‑Fi / Tailscale; uses macOS Local Network permission)

## Contributing
Contributions are welcome! Please fork the repository, create a feature branch, and submit a pull request. Follow the existing code style and ensure all tests pass:
```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test -project Luma.xcodeproj -scheme Luma -destination "platform=macOS"
```

## License
Luma is licensed under the **GNU General Public License v3.0 or later (`GPL-3.0-or-later`)**.

- Full license text: [`LICENSE`](./LICENSE)
- Bundled third-party library licenses, FFmpeg build configuration, and Corresponding Source notices: [`THIRD_PARTY_LICENSES.md`](./THIRD_PARTY_LICENSES.md)

Standalone `.app` distributions bundle GPLv3-licensed FFmpeg shared libraries (including `x264` and `x265`) and ship copies of both `LICENSE` and `THIRD_PARTY_LICENSES.md` in `Luma.app/Contents/Resources/`.