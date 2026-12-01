# Luma – High‑Performance Media Player

## Overview
Luma is a modern macOS media player designed for smooth, low‑latency playback of video and audio. It leverages GPU‑accelerated rendering and a high‑performance audio pipeline to deliver a responsive experience even with high‑resolution content.

## Features
- **GPU‑accelerated video decoding** using Metal for buttery‑smooth playback.
- **Low‑latency audio pipeline** with optimized buffering and thread‑safe state handling.
- **Seamless seeking** with coalesced seek requests and pre‑rolling of B‑frames for instant jump‑to‑position.
- **Thumbnail previews** on the timeline for quick navigation.
- **Subtitle support** for SRT, VTT, ASS/SSA, embedded tracks, PGS bitmaps, and on-device speech transcription/translation.
- **Responsive UI** that adapts to dark/light system themes.
- **Keyboard shortcuts** for common actions (play/pause, seek, volume, fullscreen, etc.).
- **Robust testing** – automated unit and stress test suite covering HDR10/EDR Metal rendering, VideoToolbox decode, CoreAudio device routing, seeking, and A/V sync.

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
The resulting `.app` bundle will be placed in `dist/Luma.app`. You can also generate verified release packages (`dist/Luma-<version>.dmg` for GitHub Releases and `dist/Luma-<version>.zip` for Homebrew Cask) with `./Scripts/package_cask.sh 1.0.7`. Standalone bundles include GPLv3-licensed FFmpeg and codec libraries (`x264`, `x265`) and convey `LICENSE` and `THIRD_PARTY_LICENSES.md` inside `Contents/Resources/`.

## Usage
- Launch **Luma** from the Applications folder or via the command line:
  ```bash
  open -a Luma
  ```
- Use the menu bar or keyboard shortcuts to control playback:
  - `Space` – Play/Pause
  - `← / →` – Seek backward/forward 5 seconds
  - `⌘← / ⌘→` – Seek to start/end
  - `⌥← / ⌥→` – Seek 30 seconds
  - `⌘↑ / ⌘↓` – Volume up/down
  - `F` – Toggle fullscreen
  - `S` – Open subtitles selector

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