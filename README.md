# OLEDTrim

OLEDTrim is a macOS menu bar app that reduces color fringing around text on external OLED monitors.

[Download for Apple silicon](https://github.com/MakarovS96/OLEDTrim/releases/latest) · [Changelog](CHANGELOG.md)

This project was entirely vibe-coded with Codex. The original Windows project is [oguz463/OLEDTextFix](https://github.com/oguz463/OLEDTextFix).

## How it works

On some OLED panels, the subpixel layout gives white letters a pink edge on one side and a green edge on the other. OLEDTrim compensates by adjusting the position of each color channel along the edges of letters. **Classic** shifts green in the opposite direction to red and blue. **Adaptive** shifts green less on softer edges to preserve brightness.

Click the OLEDTrim icon, select a display and choose **Calibration…**. Compare the three samples at your usual reading distance. To check the result in your own apps, enable correction and select **Right half only**. Move a text window across the center of the screen, then turn off **Right half only** to use the whole display.

Each display has its own switch and calibration. New displays start with correction off and all shifts at zero. OLEDTrim restores recognized displays after sleep or reconnection, even on a different port. Identical monitors without serial numbers may share a profile when connected one at a time.

OLEDTrim uses ScreenCaptureKit and Metal to process frames in memory on your Mac. It captures no audio and never saves or uploads frames. The filter skips moving areas while you scroll or watch video. If protected video turns black, right-click the menu bar icon and choose **Stop Correction**.

## Installation

Requires an Apple silicon Mac running macOS 14.4 or later and an external display in extended mode with rotation off. OLEDTrim lists compatible displays but cannot detect which ones are OLED.

1. Under **Assets** in the [latest release](https://github.com/MakarovS96/OLEDTrim/releases/latest), download the ZIP whose name starts with `OLEDTrim-`. GitHub shows its SHA-256 digest next to the file.
2. Quit any running copy, unzip the archive and move `OLEDTrim.app` to Applications.
3. Open OLEDTrim and choose a preset or run calibration. You can preview samples without screen access.
4. Turn on correction for your display. Grant access in **System Settings → Privacy & Security → Screen & System Audio Recording** and reopen OLEDTrim if prompted.

The app is signed locally and has no Apple notarization. If macOS blocks the first launch, see [Apple’s guide to opening apps safely](https://support.apple.com/en-us/102445). After an update, macOS may ask for screen access again.

## Development

Install the Xcode Command Line Tools and run these commands from the repository root. Quit the installed copy first if you want to run the local build.

```sh
bash build.sh
open .build/OLEDTrim.app
```

The build signs the app locally and runs the renderer checks separately. No third-party dependencies are required. To test display sessions, login items and updates, run the following scripts.

```sh
bash Tools/check-lifecycle.sh
bash Tools/check-login.sh
bash Tools/check-package.sh
```

Run `bash Tools/check-renderer.sh --panel-test` with one external display connected to check overlay presentation and cleanup. Use `bash Tools/check-pixels.sh /path/to/previous/checkout` to compare rendered pixels across versions.

Run `bash Tools/benchmark-tiles.sh` for offscreen GPU timings and tile reuse. To measure visible correction latency, enable full-screen correction on one external 2× display with Y +0.14 and X 0, then run `bash Tools/check-mission-control.sh --observe`. This check requires screen recording access and takes about 24 seconds. Leave the test window visible.

For a paired test with 0.7.2 (31), run `bash Tools/prepare-baseline.sh "$TMPDIR/OLEDTrim-31-$$"` and use the printed build command. Run `bash Tools/build-comparison.sh` here for the candidate. Both probes use the same recorder. Follow the [comparison procedure](Tools/Comparison.md) to match edits across captures.

Keep the interface, documentation and release notes in English.
