# Luma Agent & Git Workflow Rules

## Branching Policy
- **Default development branch:** Always commit and push ongoing changes to **`alpha`** (`git push origin alpha`) until the user explicitly instructs otherwise.
- Never commit or push day-to-day changes directly to `main`.

## Tag & Release Workflow (GitHub Actions)
Releases are automated by `.github/workflows/release.yml` (triggered on pushing a `v*.*.*` tag or manual `workflow_dispatch`):
1. Before cutting a release, ensure all intended changes are committed on `alpha`, tests pass (`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test -project Luma.xcodeproj -scheme Luma -destination "platform=macOS"`), and `Sources/LumaApp/Info.plist` (`CFBundleShortVersionString` / `CFBundleVersion`) matches the release version.
2. Push `alpha` and push the `v<VERSION>` tag (`git push origin alpha && git tag v<VERSION> && git push origin v<VERSION>`), or run `.github/workflows/release.yml` via `workflow_dispatch`.
3. GitHub Actions automatically:
   - Merges `alpha` into `main` and pushes `main` (plus syncs `alpha` if fast-forwardable).
   - Installs `xcodegen` + `ffmpeg`, builds Release `Luma.app`, runs `./Scripts/package_cask.sh <VERSION>` to produce and verify `dist/Luma-<VERSION>.dmg` and `dist/Luma-<VERSION>.zip` + `SHA-256` checksums.
   - Creates or updates the GitHub Release for `v<VERSION>` with **`Luma-<VERSION>.dmg`**, **`Luma-<VERSION>.zip`**, and **`Luma-<VERSION>-checksums.txt`** attached.
4. Keep local working branch on `alpha` (`git checkout alpha && git pull --ff-only origin alpha`), and update `itsmeyuvraj/homebrew-tap` (`Casks/luma.rb` + downloaded/built `Luma-<VERSION>.zip` + SHA-256) if distributing the release via Homebrew.
