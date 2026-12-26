# Changelog

## Unreleased

- Moved renderer and panel checks out of the app. Run `bash Tools/check-renderer.sh` for synthetic frames or add `--panel-test` for an external display. The build still runs the synthetic checks automatically.

## [0.7.1](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.7.1)

- Reduced peak memory use when opening the calibration wizard.
- Skipped redundant redraws while dragging a slider. The final adjustment still applies on a stationary desktop.
- Reused unchanged tiles when switching between full-screen and right-half correction.

## [0.7.0](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.7.0)

- Added Adaptive correction, a 15-second mode comparison and independent RGB offsets.
- Added blind calibration with three shuffled samples and a confirmation round.
- Improved recovery when a display takes time to return after sleep.

[FreeRetina](https://github.com/redbasecap/FreeRetina) inspired the calibration and recovery workflows. An [earlier version of PureType](https://github.com/Master-Antonio/Puretype/tree/83062d982ca657d099a7af0a3782619bde9f6ff2) informed the investigation of panel layouts and luminance. OLEDTrim implements these ideas independently in Swift and Metal.

## [0.6.0](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.6.0)

- Added independent switches and settings for multiple displays. Recognized displays restore their saved state when reconnected. New displays start off with zero correction.

## [0.5.0](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.5.0)

- Replaced full-screen overlays with smaller tiles and limited scanning to changed regions when possible.
- Restored correction sooner after scrolling and updated capture timing on 120 Hz displays.

## [0.4.2](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.4.2)

- Fixed text fragments that could remain on screen after leaving Mission Control and closing a window.

## [0.4.1](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.4.1)

- Added display profiles, presets and a calibration wizard.
- Reduced memory use and fixed doubled text after leaving Mission Control.

## [0.3.2](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.3.2)

- Skipped correction over moving video and scrolling content.

## [0.3.1](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.3.1)

- Improved capture cancellation, color correction and installation over an existing copy.
