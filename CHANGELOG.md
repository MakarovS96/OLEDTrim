# Changelog

## [0.7.3](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.7.3)

- Check visible text and its one-pixel border when motion settles. If a capture misses an edit, remove stale contours even when no more frames arrive.
- Count overlapping damage reports once per 32 × 32 block. Keep the fixed tile pool from 0.7.2.
- Sum motion statistics within SIMD groups and combine the partial sums using a group-local thread index.
- Set fixed delays in milliseconds. Preserve microsecond precision for frame intervals and remaining block holds in Swift and Metal.
- Follow the selected display mode and use the screen's maximum refresh rate when the mode reports no fixed rate. Keep the 120 fps capture limit on faster displays.
- Recognize a steady average cadence across alternating short and long frames. Allow an intermediate release to share a scan with the next frame without postponing final release or verification.
- Let a safe early capture share an existing wake at the exact intermediate release deadline. Exclude corrected pixels and their one-pixel margins. Limit the wait to one eighth of a refresh period or 1,000 µs, whichever is shorter.
- Adjust the timing of small scans after repeated long GPU commands. Keep the delay within one sixteenth of a refresh period or 500 µs, whichever is shorter.
- Release eligible motion blocks on the CPU when no pixels need to change, avoiding an extra Metal command.
- Use one reschedulable timer per capture stream. Disarm it when a fresh scan takes over and recheck the deadline before drawing.
- Recalculate the expected video wake on each capture. Accept a safe frame earlier if the next one may be late. Keep the original pause and text deadlines.
- Check accumulated video damage against the latest coverage after a busy GPU pass. Clear changed text edges immediately.
- Skip tile packing on consecutive video frames with no correction. Merge repeated reports of the same video rectangle.
- Cache visible text regions, row offsets and the verification block map. Rebuild them when coverage or row padding changes.
- Compare visible pixels in an existing Metal command after a layer update. Keep the CPU check as a fallback.
- Combine checks with incoming frames during sustained motion. Keep a timer for the final frame if capture stops.
- Keep correction off after macOS denies screen recording, including during sleep and display reconnection.
- Load display profiles independently. Back up damaged settings before recovery and keep unknown displays off until configured.
- Preserve calibration and split view when only one matching display remains. Ask before restarting correction after a profile conflict.
- Show the current calibration trial's split setting in the menu and status icon. Restore both on cancellation or timeout.
- Drive window tests from the target display's refresh callbacks. Record requested and observed positions separately, verify closure, and check capture latency and Metal commands over 200 µs.

## [0.7.2](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.7.2)

- Skip Metal work when small reported changes match the previous capture byte for byte. Keep the periodic full scan.
- Batch large updates during video when the changed area is clear of corrected text. Allow up to 48 ms between video checks, or 32 ms with a short text hold. Check the latest frame after a pause and respect earlier text deadlines.
- Skip the Metal pass that looks for new text when no motion hold can expire and the settings are unchanged.
- Skip texture mapping and correction when all shifts are zero. Retain the latest frame for slider changes on an idle desktop.
- Apply the same text threshold to partial blocks at display edges. Keep the longer motion hold for very small fragments.
- Combine damage reports from queued frames so local changes can stay local when a newer frame arrives.
- Limit Metal work to changed blocks and blocks that need fresh coverage. Clear empty parts of reused tiles without sampling the image.
- Restore correction after 50 ms for an isolated text change. Repeated changes in the same block still wait 100 ms. Video and the initial capture keep their 250 ms hold.
- Prepare large tile batches with up to ten tasks, based on processor availability. Pack eight coverage flags at a time using 64-bit arithmetic.
- Reuse matching tile surfaces after Core Animation releases them. The idle pool holds at most 32 surfaces or 4 MiB per display, whichever comes first.
- Prepare the next input texture and calculate layer positions while Metal is busy. Skip redundant frame changes on existing layers.

## [0.7.1](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.7.1)

- Moved renderer and panel checks out of the app. Run `bash Tools/check-renderer.sh` for synthetic frames or add `--panel-test` for an external display. The build still runs the synthetic checks automatically.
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
