# Luma Agent & Git Workflow Rules

## Branching Policy
- **Default development branch:** Always commit and push ongoing changes to **`alpha`** (`git push origin alpha`) until the user explicitly instructs otherwise.
- Never commit or push day-to-day changes directly to `main`.

## Tag & Release Workflow
When the user asks to push a new release tag (for example `v1.0.8`):
1. Ensure all intended changes are committed on `alpha`, tests pass (`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test -project Luma.xcodeproj -scheme Luma -destination "platform=macOS"`), and `Info.plist` (`CFBundleShortVersionString` / `CFBundleVersion`) matches the release version.
2. Merge `alpha` into `main` (`git checkout main && git merge alpha`).
3. Package and verify both standalone distribution artifacts:
   ```zsh
   ./Scripts/package_cask.sh <VERSION>
   ```
   This produces and verifies:
   - `dist/Luma-<VERSION>.dmg` (compressed disk image for the GitHub Release page)
   - `dist/Luma-<VERSION>.zip` (archive for Homebrew Cask `itsmeyuvraj/homebrew-tap`)
4. Tag `v<VERSION>` on `main` and push `main` plus the `v<VERSION>` tag to `origin`.
5. Create the GitHub Release for `v<VERSION>` and upload **`dist/Luma-<VERSION>.dmg`** (and optionally `dist/Luma-<VERSION>.zip`) in the Releases section.
6. Update `itsmeyuvraj/homebrew-tap` (`Casks/luma.rb` + `Luma-<VERSION>.zip`) if shipping via Homebrew, then switch back to `alpha` and keep `alpha` synced with `main` (`git checkout alpha && git merge main && git push origin alpha`).
