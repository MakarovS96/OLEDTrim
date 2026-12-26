# OLEDTrim

OLEDTrim is an experimental menu bar app for Apple silicon Macs. It reduces colored edges around text on external displays. Use the calibration wizard to compare samples on each panel, then try live correction on the right half of the screen.

**This project was entirely vibe-coded with Codex.** The original Windows project is [oguz463/OLEDTextFix](https://github.com/oguz463/OLEDTextFix).

**OLEDTrim 0.7.1 · build 23** reduces memory use when the calibration wizard opens and avoids redundant tile updates during adjustment. Classic, Adaptive and independent RGB offsets work per display. Existing profiles keep their settings. New displays start **off** with **zero correction**.

## Download and install

[**Download OLEDTrim 0.7.1 for Apple silicon**](https://github.com/MakarovS96/OLEDTrim/releases/download/v0.7.1/OLEDTrim-0.7.1.zip) · [Release notes](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.7.1) · [All releases](https://github.com/MakarovS96/OLEDTrim/releases)

The ZIP contains **OLEDTrim.app** (version 0.7.1, build 23). You can also [build from source](#build-and-test).

ZIP SHA-256 `86e052ef19b5551490ed57b0570b832990b895fc34a6d2abf3950651beede3d7`

- Requires Apple silicon and macOS 14.4 or later.
- Use external displays in extended desktop mode with rotation off. OLEDTrim excludes the built-in screen.
- Quit the old copy, unzip the download and move `OLEDTrim.app` to Applications. Open that copy to keep login and permission settings consistent.
- The app is signed locally (ad hoc) and has no Apple notarization. macOS may block the first launch. See [Apple’s guide to opening apps safely](https://support.apple.com/en-us/102445).
- Grant [Screen Recording access](#permissions-and-privacy) when prompted. After an update, macOS may ask again.

## Choose a display

Click the OLEDTrim menu bar icon or open **OLEDTrim Settings…**. The list shows compatible external displays. OLEDTrim cannot tell whether a panel is OLED. Choose which displays need correction.

- **Use a display’s switch** to start or stop its filter. Several filters can run together. The heading shows how many displays have correction on.
- **Click a display name** to edit its settings. The blue icon marks the display you are editing. Selecting another display leaves all filters running. In the menu bar panel, click the selected name again to collapse its controls.
- **Adjust each display separately.** The top slider controls vertical shift and the second controls horizontal shift. The mode, preset, both shifts, RGB offsets and **Right half only** belong to the selected display.

You can change resolution or HiDPI scale without editing a configuration file. OLEDTrim checks that the screen geometry and backing buffer agree before drawing.

A new profile starts with correction **off**, **Classic** and **Custom** selected, both shifts and all channel offsets at **0.00 pt** and **Right half only** off. With every offset at zero, enabling capture leaves the image unchanged. Pick a preset or [calibrate](#calibrate) to see the effect. Existing profiles keep their saved settings, including any previous TYPEC calibration.

### Display identity and reconnecting

- OLEDTrim matches vendor, model and serial number across ports. It uses the current display ID and position for capture. With no serial number, the app falls back to vendor and model. Identical serial-less units connected one at a time can share a profile.
- Numbers distinguish displays with the same name, including any that are waiting to resume. If two displays have different serial numbers, exchanging ports keeps their settings and labels together.
- If a screen has no usable identity or several online screens report the same identity, each gets a temporary profile. You can adjust them independently while connected. They start off at zero and require manual setup after disconnecting or quitting.
- When upgrading from 0.3.x, the previous APT0322 settings are reserved for the original vendor and model (1556 and 802). Connecting a different model will not import that calibration.
- Unplugging a monitor closes its overlay and stops its capture. Other monitors keep their own settings and on/off states. When a recognized display returns, OLEDTrim restores its last confirmed state even through another port, after sleep or after an app restart. The display you are editing can be different. To keep a missing monitor off, click **Cancel** next to its **Waiting to resume** row.
- Starting with build 21, a screen or Mac going to sleep preserves each confirmed switch even if the capture stream stops just before the sleep notification. If an earlier build saved **Off** during sleep, turn that display on once to restore the preference.
- Rotation, mirroring and unsupported display modes pause capture. Returning to a compatible mode allows automatic recovery. A manual stop in OLEDTrim or macOS keeps correction off until you enable it again.
- When a previously enabled display returns before its capture stream is ready, OLEDTrim retries known temporary startup errors after 1, 2 and 4 seconds. After three unsuccessful retries it shows **Paused**. Choose **Retry** or turn off that display to cancel auto-resume. New activations, permission denials and unexplained stops require manual action. Other displays keep running.

## Compare correction modes

**Classic** uses the same symmetric channel shifts as 0.6.0. **Adaptive** shifts green less on moderate edges to preserve more of the original text brightness. It approaches Classic on strong edges. The best result depends on the panel.

Choose a mode in the menu bar panel or Settings to save it directly. For a timed comparison, enable correction with a nonzero main shift and click **Try Adaptive for 15s** or **Try Classic for 15s** in Settings. **Keep** saves the temporary mode and any edits made to that display during the trial. **Revert** discards them. The trial also ends without saving on timeout, closing Settings, starting calibration, changing displays, losing capture or going to sleep.

## Calibrate

The preview and wizard use locally generated text. You can calibrate with live correction off, without granting Screen Recording access. Sit at your usual reading distance. Judge the physical screen directly because a screenshot can show the compensating colors in isolation.

1. Select a display and choose **Calibration…** in the menu bar panel or **Calibrate…** in the main window. Compare the horizontal strokes of E and H, the digits 808 and the edges of thin vertical lines.
2. Switch between **A**, **B** and **C** at the same location. The wizard hides the numbers and shuffles the samples. Pick the clearest edges and choose **Continue**. Compare fine adjustments 0.01 pt apart and repeat your choice with the letters shuffled. **No Difference** retains the starting value for this axis. Repeat for the other axis.
3. Use **Show original** to compare against unfiltered text on both backgrounds. Review reveals both shifts and allows manual adjustment. **Apply** saves the two shifts and preserves the mode, RGB offsets and on/off state. **Cancel** or switching displays discards your choices.
4. Enable right-half comparison, turn on correction, and move a text window across the center of the display. Check slow scrolling and video playback. Turn off comparison to extend correction across the screen.

### Presets and manual adjustment

| Preset | Starting point | When to try it |
| --- | --- | --- |
| QD-OLED | Vertical +0.14 | Pink and green fringes above and below horizontal strokes. Try the opposite sign if the order is reversed. |
| WOLED | Horizontal +0.10 | Experimental starting point for side fringes. The shader has no independent control of a white subpixel. |
| RGB OLED | Both axes at zero | Start with the original image. Some panels look best without correction. |
| Custom | Keep the current values | Adjust both axes independently or apply the wizard result. |

These presets are suggestions. OLEDTrim does not identify the physical subpixel layout from the model name. Positive shifts move red and blue right or down, and green in the opposite direction. Changing the sign reverses that axis. The app limits each shift to ±0.35 screen points. A shift of 0.14 uses 0.14 backing pixels at 1× and 0.28 at 2×. The final physical displacement can vary with display scaling.

### Advanced channel offsets

Open **Advanced** in Settings to adjust horizontal and vertical sampling independently for red, green and blue. Positive values sample farther right or down, moving the visible channel left or up. These offsets add to the main correction, even when both main sliders are zero. Each channel can sample up to one backing pixel away along either axis.

**Starting points** offers experimental horizontal offsets for a QD-OLED triangle and two WOLED layouts (RWBG and RGWB). They are visual trials. OLEDTrim has no separate white channel and does not detect the subpixel layout. Use **Clear Offsets** to remove only these adjustments. Choosing a named panel preset also clears channel offsets.

**Reset** restores Classic, zero shifts and channel offsets, **Custom** and full-display correction for the selected display. It preserves the on/off state. To stop screen capture, turn off that display’s switch.

## Menu bar and startup

- **Click** the menu bar icon for the control panel. **Right-click** for a separate start or stop action for each display, controls for waiting displays, the main window and Quit. Both windows follow the system appearance. In the panel, **Show Preview** compares the original sample (A) with the adjusted sample (B).
- Switching to another app hides the settings window. Choose **Show OLEDTrim** in the menu bar to continue where you left off, including during calibration. Correction keeps running while the window is hidden.
- Starting with build 12, the correction layer uses the [transient window behavior](https://developer.apple.com/documentation/appkit/nswindow/collectionbehavior-swift.struct/transient) so macOS can hide it in Mission Control while it rearranges windows. If text ever appears doubled, right-click the menu bar icon and choose **Stop Correction**.
- Close the main window with ⌘W to hide the Dock icon and keep the menu bar service running. Use ⌘Q to close all overlays and quit. The next launch restores the editor selection and each display’s saved state.
- Turn on **Open at Login** in the main window or menu bar panel to start in the menu bar without opening the window. This option is off by default and independent of correction. The app allows an initial five seconds for displays to appear and continues monitoring after that.
- If macOS requires approval, choose **Open Login Items**. Choose **Remove Login Item** to cancel a pending registration. Turning off login startup leaves the current session running. OLEDTrim refreshes [SMAppService.mainApp](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp) when you return to the app or open the panel.

## Permissions and privacy

Manage access in **System Settings → Privacy & Security → Screen & System Audio Recording**. Quit and reopen OLEDTrim if prompted, then turn correction on. OLEDTrim confirms each display separately once the first capture has settled and the initial overlay update has been submitted to Core Animation.

OLEDTrim opens one stream per enabled display, excludes its own windows and requests no audio. Choosing a display for calibration does not start a stream. Frames stay in memory on your Mac and are never saved or transmitted. Display settings and identifiers stay in local preferences.

Rebuilding the app changes its local signature. If macOS keeps requesting access after an update, quit OLEDTrim. In Screen & System Audio Recording, remove only the old OLEDTrim entry with the minus button, add the current app with the plus button and reopen it.

## Video, scrolling and limitations

- Motion detection clears the correction over moving regions and neighboring 32 × 32 blocks. After motion stops, text on a plain neutral background can regain correction after 100 ms. Detailed or colorful scenes and the first captured frame use 250 ms. A grayscale video can resemble text, and text over a photo can take longer. A sudden scene change can briefly show an old contour.
- If a video turns black or stutters, stop correction from the menu bar to end capture. [Some apps restrict screen recording on macOS](https://support.apple.com/en-us/102618).
- The filter targets SDR text. It also affects neutral edges in photos and interface elements. Turn it off for HDR or color-critical work. The utility leaves BetterDisplay, DDC settings and macOS font smoothing unchanged.
- The transparent overlay sits above normal windows and below floating windows. Protected content, system menus, some games and full-screen windows may be unaffected. Screen sharing and screenshots can include the overlay.
- On displays that report a maximum refresh rate of 120 Hz, OLEDTrim asks ScreenCaptureKit for its fastest available capture rate. On other displays the request stays capped at the lower of the reported refresh rate and 120 fps. The actual rate depends on screen activity, resolution and system load.

## How it works

### Live correction per display

Each enabled display has its own capture stream, motion history, tiles and overlay. The streams share a Metal renderer. Enabling more displays increases GPU work and memory use. The measurements below cover one display.

1. [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/sccontentfilter) excludes OLEDTrim and leaves the pointer to macOS. It delivers full-resolution Display P3 BGRA frames with a queue depth of three. Core Video maps each image to Metal. Each display processes one job at a time. If a new frame arrives while the GPU is busy, only the latest pending image survives. Each job holds its input until the GPU finishes.
2. ScreenCaptureKit supplies [changed rectangles](https://developer.apple.com/documentation/screencapturekit/scstreamframeinfo/dirtyrects) in pixels. OLEDTrim marks the 32 × 32 blocks they touch. Metal computes two position-sensitive 32-bit RGB checksums per marked block and compares them with the previous values. On a 4096 × 2560 display, the checksum history uses 80 KiB and the change map uses 10 KiB. The latest full-resolution BGRA image remains available for slider changes and delayed redraws.
3. The first scan covers the entire image. OLEDTrim repeats the full check if the list is missing, empty, invalid or longer than 256 rectangles, or if a newer frame replaced an unprocessed input. It also checks the next fresh frame once a second has elapsed since the last full scan. Unchanged blocks still advance their timers. After capture goes idle, two scheduled redraws allow both delays to expire without another input frame.
4. A changed block gets the shorter delay if at least half its 2 × 2 cells are flat and nearly neutral. A longer delay already in progress takes precedence. Moving blocks and their immediate neighbors remain transparent. The CPU reads one byte per block to find where correction is needed. A settings change forces a new coverage check.
5. Each output tile covers up to 256 × 256 pixels. OLEDTrim skips empty tiles, trims transparent margins to 32-pixel boundaries and reuses unchanged tiles. Each replacement gets a fresh BGRA surface. Batches of 16 or more use up to four workers. A single Metal encoder writes the surfaces in screen coordinates, sampling across tile boundaries at native resolution. Core Animation applies replacements and removals together.

The shader in `Sources/Trim.metal` checks saturation before interpolating in linear light. With both axes active it uses the relevant horizontal, vertical and diagonal neighbors for bilinear interpolation. The left half stays transparent in split view. The preview uses the same correction function on generated glyphs at the selected backing scale. For examples of panel differences, see [RTINGS on text clarity](https://www.rtings.com/monitor/tests/picture-quality/text-clarity).

When macOS hides the overlay, OLEDTrim detaches the layer tree and discards pending frames. After Mission Control it stops the previous stream and starts a fresh one. The initial overlay stays transparent during the settling interval. Late GPU completions from the retired stream cannot repopulate it.

Memory use depends on how much of the screen needs correction. A dense page can occupy almost every tile, and Core Animation can briefly retain replaced surfaces. Checksums can collide. Slight channel changes can also keep an area transparent longer than the threshold used in 0.4.2. If the system omits a changed region from an otherwise valid report, stale content may remain until the next full scan. The periodic check requires a fresh input frame.

### Changes in 0.7.1

The wizard displays the generated sample with a SwiftUI image at its native size and with interpolation disabled. This removes a separate AppKit drawing surface. In four isolated wizard openings per variant on an M3 Max, median peak memory fell from about 375 to 176 MiB. The test window used the real controls without screen capture. These figures apply to opening the wizard.

The first live edit after a pause applies immediately. During a drag the display keeps only the latest pending setting and applies it after the remainder of a 33 ms interval. Capture and motion detection continue at their usual cadence. The last edit also applies on a stationary desktop.

Switching right-half comparison alone preserves unchanged tiles on the right. A tile that straddles the middle can still change. Editing a shift or mode at the same time invalidates both halves. The local preview does not change when switching comparison on or off.

### Testing in 0.7.0

Build 22 passed 65 simulated lifecycle checks. The Classic path matched 0.6.0 across 93,292,280 BGRA bytes with no channel offsets. The Metal tests also cover Adaptive, independent RGB offsets, saturated edges and tile invalidation when settings change on a stationary screen.

On a TYPEC display at 4096 × 2560 and 120 Hz, a temporary comparison app ran each mode for 18 seconds with Y +0.14 pt, X zero, full-screen correction and no channel offsets. A separate app displayed a stationary text column beside another moving at 30 Hz. The seven physical footprint samples per mode cover the probe process only.

| Mode | Median footprint | Peak footprint | Median scan | 95th percentile scan |
| --- | ---: | ---: | ---: | ---: |
| Classic | 155.3 MiB | 156.5 MiB | 2.877 ms | 4.843 ms |
| Adaptive | 155.1 MiB | 156.4 MiB | 3.205 ms | 4.970 ms |

Scan time covers processing passes without a tile update. It excludes capture latency, the motion hold and display scanout. These two short runs do not establish a speed or memory advantage. On a separate synthetic full-screen text chart, restoring all 160 tiles after motion took a median of 7.98 ms in Classic and 8.16 ms in Adaptive. Some restorations exceeded the 8.33 ms interval at 120 Hz.

#### Installed build 22

On the same display, the installed app restored correction after display sleep. After leaving Mission Control, text remained aligned to the pixel. Closing the test windows left no residual pixels in the areas sampled about 0.8 and 3.2 seconds later. The trial reverted on timeout and cancelling calibration preserved the saved profile.

| Workload | Classic median | Adaptive median |
| --- | ---: | ---: |
| Moving text | 172.9 MiB | 176.6 MiB |
| Full-screen 4K video at 120 fps | 171.8 MiB | 175.5 MiB |
| Paused video | 211.6 MiB | 215.3 MiB |

These figures cover the app's physical footprint in short sequential runs. The same process peaked at 384.1 MiB during an interval that included settings and calibration. The test did not isolate the cause. In each mode the player missed one timestamp on the first 6.1-second pass and none on replay. The test did not measure physical frame drops or the filter's capture rate.

### Testing in 0.6.0

Build 20 passed all 51 simulated lifecycle cases, including simultaneous correction, swapped display IDs, reconnecting through another port and restoring separate profiles. The live tests used one physical display. Simultaneous capture on multiple physical displays remains unverified.

On a 4096 × 2560 TYPEC display at 120 Hz, the installed app restored the enabled profile, shift and right-half mode after quitting and reopening. After Mission Control, text alignment matched the original to the pixel. Closing the test windows left no residual pixels in the sampled areas.

On an Apple M3 Max, OLEDTrim used a median of **182.17 MiB** during two short full-screen 4K 120 fps playback runs and **221.92 MiB** on pause. The process peaked at **222.64 MiB** between runs. These measurements exclude the player and WindowServer. Memory use varies with content and the number of enabled displays.

### Image comparison with 0.4.2

On the same GPU, build 18 matched build 17 and 0.4.2 on 416 generated frames and six previews, across 93,292,280 BGRA bytes per comparison. The samples cover movement and fully settled output. They skip the 100–249 ms interval where the new text timing intentionally differs. The self-test checks both sides of each timer boundary.

The pixel test also compares targeted and full scans on the same 20 sparse frames. It covers a one-pixel move, a four-tile seam, an incomplete corner tile, split view, settings changes and text removal. Both paths produced identical output, including transparent margins.

### Memory and timing in 0.5.0

In the earlier comparison of 0.4.2 and 0.5.0 build 17, the median physical footprint during a moving-text test fell from **225.1 MiB to 154.7 MiB** (31.3%) on an Apple M3 Max with a TYPEC display at 4096 × 2560, 2×, 120 Hz. The test kept one text column stationary and moved the other at 30 Hz. Both modes ran for 18 seconds each with full-display correction, Y +0.14 pt and X 0. These are five `vmmap -summary` readings per mode in the same temporary comparison app. They exclude the separate WindowServer process and settings UI. Results depend on screen contents and system load.

The following offscreen measurements on that Mac include scanning, allocation and GPU writes. They exclude capture, compositing and the motion hold. Each entry gives the median and 95th percentile in milliseconds.

| Workload | Build 17 | Build 18 |
| --- | ---: | ---: |
| Recreate 160 tiles after motion, 21 trials | 12.389 / 15.575 | 5.715 / 6.268 |
| Moving 512 px strip, 100 frames | 0.596 / 0.993 | 0.278 / 0.388 |
| Full-screen motion, 100 frames | 0.415 / 0.518 | 0.431 / 0.566 |
| Unchanged image submitted without change hints, 100 frames | 0.793 / 1.549 | 0.748 / 1.169 |

The strip test gave build 18 the strip bounds. With the same bounds omitted, build 18 took 0.504 / 0.793 ms. The biggest gains came from localized updates and recreating many tiles. Full-screen motion showed a small increase in processing time. Actual playback also involves the player, screen capture and the compositor.

### 4K60 playback on TYPEC

The tester used a synthetic 3840 × 2160, 60 fps H.264 SDR clip on the same 120 Hz display. A temporary instrumented copy measured normal playback, resume and replay after seeking. The player decoded at native 4K and fit the picture into a window or a borderless panel covering the display. The two final runs produced 2,663 video samples with no gaps in the presentation timestamps within each playback segment. The local player did not report physical display drops.

| Area | Build 17 median / p95 | Build 18 median / p95 | Median blocks checked in build 18 |
| --- | ---: | ---: | ---: |
| 1920 × 1080 window | 1.675 / 3.563 ms | 1.262 / 2.356 ms | 2,102 of 10,240 |
| 4096 × 2304 video on the full display | 1.538 / 3.858 ms | 1.507 / 3.146 ms | 9,247 of 10,240 |

Timing covers each fresh capture callback through tile layout and any layer submission. It excludes capture delivery and the physical display. In both final runs, all 3,059 checks with an input timestamp at least 200 ms into each segment found the moving video area clear of correction, with the separate caption still corrected. An earlier development run showed five nonempty samples around a capture restart. No such restart occurred during the two final runs.

The first full-display update after pausing took 16.0–25.5 ms of processing across four pauses, down from 38.4–41.8 ms across two pauses with build 17. This one-time update can exceed a frame interval even when steady playback is fast. Measured from the pause command, the corrected layer was submitted after 272–285 ms. That interval includes the motion hold. In a separate test of six label changes on a black background, the median from text change to layer submission was 132 ms. Removal took 16 ms at the median.

### 4K video at 120 fps in build 19

The tester played a 3840 × 2160 SDR clip on a 120 Hz TYPEC display at 4096 × 2560 with an Apple M3 Max. In two short runs per setting, the filter received 106.8 fresh screen frames per second with a minimum interval of 1/120 s and 119.4 with [minimumFrameInterval](https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration/minimumframeinterval) set to zero. The capture queue held up to three frames in both cases. OLEDTrim processed every complete frame it received.

Those rates measure incoming screen images in an instrumented build. The video player runs independently. Neither measurement shows how many different frames reached the physical panel.

In a separate check of the installed release, the player delivered 1,452 consecutive video samples across two full-screen passes of 6.1 seconds each with no gaps within either pass. OLEDTrim's median physical footprint was **170.55 MiB** during steady playback and **210.31 MiB** during pauses. The process peaked at **211.27 MiB**. These figures exclude the player and WindowServer. Memory use varies with the display, the amount of static content and the scene.

### Memory and image quality in 0.4.1

On the same Apple M3 Max, the 0.4.0 and 0.4.1 renderers produced identical BGRA output for 396 generated frames and six calibration previews. The test compared all 71,158,920 bytes, including alpha. The inputs covered normal and HiDPI text, both axes, split mode, motion and pauses.

In five alternating runs per version, the median peak physical footprint of the synthetic GPU benchmark dropped from 463.2 to 256.1 MiB. Each run used 60 warm-up frames and 201 measured frames for each motion level. The source and output textures were 4096 × 2560 with a vertical shift of +0.14 pt at 2×.

| Moving area | 0.4.0 GPU time | 0.4.1 GPU time |
| --- | ---: | ---: |
| 0% | 0.807 ms | 0.734 ms |
| 50% | 0.640 ms | 0.655 ms |
| 100% | 0.596 ms | 0.607 ms |

In a separate live test with the same TYPEC display at 120 Hz, the macOS physical footprint for the OLEDTrim process while playing a local video in Safari fell from 485.4 MiB in 0.4.0 to 241.0 MiB in 0.4.1. The settings window stayed open during both measurements. The measurements were taken in separate sessions with the same video and calibration. They exclude the browser and WindowServer. Memory use can differ on other Macs, displays and workloads.

To repeat the live test with one instance running, compare the physical footprint reported by `vmmap -summary "$(pgrep -x OLEDTrim)"` with correction off and on, then repeat while playing video at the same resolution.

### Earlier renderer measurements (0.3.3 and 0.4.0)

On one Apple M3 Max, the GPU took 10–35% less time to process a synthetic 4096 × 2560 frame than in the local 0.3.3 build. Both versions used the same generated pattern at 2× with a vertical shift of +0.14 pt and no horizontal shift.

| Moving area | 0.3.3 GPU time | 0.4.0 GPU time |
| --- | ---: | ---: |
| 0% | 1.004 ms | 0.655 ms |
| 50% | 0.792 ms | 0.606 ms |
| 100% | 0.624 ms | 0.560 ms |

The figures are medians of five alternating runs per version. Each run used 60 warm-up frames and 201 timed frames per case, including motion detection and the overlay draw. The benchmark uses two input textures and one output texture in both versions. Median peak resident memory was essentially unchanged at 99.7 MiB. This test excludes the capture queue, window compositing and UI, so it cannot measure total app memory or on-screen latency.

In a separate queue stress test, the renderer completed one frame, then received six different BGRA frames while Metal submission was held back. The 0.3.3 feed kept four input buffers alive and 0.4.0 kept three. At 4096 × 2560 this reduced the retained input data from 160 to 120 MiB during the stall. Both versions released all six new inputs and the initial frame after shutdown. Live memory use also depends on ScreenCaptureKit and the display compositor.

### One instance per user

Launching OLEDTrim again brings the existing window forward. Even a forced second launch exits before creating a UI or starting capture. A second process ID can appear briefly. A system lock on `~/Library/Application Support/local.oledtrim.mac/instance.lock` releases when the process exits, including after a crash. The empty file can stay in place. Quit any copy of 0.2.0 before upgrading because that old version predates the lock.

## Build and test

The arm64 build uses Apple Command Line Tools and system frameworks. The deployment target is macOS 14.4. The menu bar panel uses a native popover so its material and controls follow the installed version of macOS. There are no network dependencies.

```sh
bash build.sh
open .build/OLEDTrim.app
```

The script compiles in a temporary directory, signs the bundle locally and runs the self-test. It stages a clean copy on the destination volume, verifies the signature and replaces the previous bundle atomically. To choose another destination, pass an absolute path ending in `/OLEDTrim.app` as the first argument. Quit any running instance before replacing it. In an iCloud-synced folder, [Finder metadata](https://developer.apple.com/library/archive/qa/qa1940/_index.html) may reappear after signing and affect strict signature verification.

```sh
.build/OLEDTrim.app/Contents/MacOS/OLEDTrim --self-test
.build/OLEDTrim.app/Contents/MacOS/OLEDTrim --panel-test
bash Tools/check-lifecycle.sh
bash Tools/check-login.sh
bash Tools/check-package.sh
bash Tools/benchmark.sh
bash Tools/benchmark-tiles.sh
# Optional comparison against a separate copy of the 0.4.2 sources
bash Tools/check-pixels.sh /path/to/OLEDTrim-0.4.2
```

- **Self-test** uses generated pixels to check direction, strength, both axes, motion, split view, protection of saturated colors, display exclusion, cropped tiles, damage fallback, the 100 and 250 ms thresholds and buffer lifetimes.
- **Panel test** temporarily shows a transparent, click-through Metal layer. Connect exactly one eligible external display. The test checks geometry, presentation and teardown without opening a screen stream.
- **Lifecycle tests** use isolated preferences and fake capture jobs to check concurrent filters, separate settings, zero defaults, port changes, swapped display IDs, ambiguous identities, migration, sleep, app restarts, permission errors, stop events, startup timeout and preview updates.
- **Login tests** simulate the service and settings action. They leave real login items untouched.
- **Package tests** build two temporary copies and check signature validity, clean updates, recovery from a failed replacement and refusal to overwrite unrelated paths.
- **Pixel comparison** renders the same inputs in the reference and current source trees. It compares all four BGRA channels byte for byte, including transparent pixels, at 1× and 2×. It checks both shift directions, both axes together, split mode and the return to static text after motion.
- **Tile benchmark** runs the live scanner and tile writer with synthetic frames. It reports elapsed time, GPU time and the allocation size of current surfaces. Capture, compositing and the settings UI are outside this test.
- **Full-frame benchmark** (`Tools/benchmark.sh`) renders generated 4096 × 2560 frames with a +0.14 vertical shift at 2×. It reports GPU time with 0%, 50% and 100% of the image moving. Pass another source tree as an argument to compare renderer versions. Process peak RSS in this test excludes screen capture, WindowServer and the app UI.

For a hardware check, enable two monitors with different shifts. Turn on **Right half only** for just one monitor and verify that switching the editor leaves both filters unchanged. Unplug one monitor, keep editing the other and reconnect the first through a different port. Verify that its own settings and filter return. Repeat after turning that filter off and verify it stays off. Compare text and video on each physical panel.

For the sleep check, wait until correction is active, let the display sleep without unplugging it and wake it. Check that the same shift returns and only one overlay appears. Repeat after stopping capture in Control Center. The switch should stay off.

### Live comparison without replacing the installed app

From a Git checkout containing commit `cea79bb` (0.4.2), build a temporary comparison app. Stop correction in the installed app and connect exactly one eligible external display. The probe has its own Screen Recording permission. Use `--request-access` if needed. The probes use a vertical shift of +0.14 pt, no horizontal shift and full-display correction. They leave the installed profile alone.

```sh
app="$(bash Tools/build-comparison.sh)"
probe="$app/Contents/MacOS/OLEDTrim"
"$probe" --check-access
"$probe" --live-probe --short
"$probe" --live-probe-adaptive --short
```

Each short run lasts 18 seconds. The probe prints timings for scans without updates and for passes that apply tiles on the main thread. Use the PID printed at startup to sample `vmmap -summary` after `READY`. For a fixed background, start `bash Tools/check-mission-control.sh --samples` in another terminal before running the pair. Use `--moving-samples` for a stationary left column and a moving right column at 30 Hz. Both pages close after 45 seconds. The older full-frame reference remains available with `--live-probe-reference --short`.

For Mission Control, omit `--short` for a 65-second session and add `--comparison` to the check below. Use a fresh session for each check. The production app has no live probe entry point.

### Mission Control regression check

The live test expects the installed app in `/Applications`, one active overlay on an external display at 2×, and existing screen capture access for the test process. Use +0.14 pt vertically, 0.00 pt horizontally and full-display correction. Hide the settings window. Run the control first, then the Mission Control case. At `READY`, enter Mission Control and return to the same desktop.

```sh
bash Tools/check-mission-control.sh --control
bash Tools/check-mission-control.sh
bash Tools/check-mission-control.sh --static-strip
```

The test opens and closes two text windows in different locations over a plain background. It compares the test windows with and without the correction layer. A moving label outside the cleared areas verifies that the filter is still updating. With `--static-strip`, the label stays still when each window closes. This checks whether closing a window alone clears its edges.

The test logs measurements and window IDs without saving images. It reports small color differences of 1–3 levels per channel separately from larger residuals.

To repeat the check by hand, follow these steps.

1. Enable full-display correction with a nonzero shift. Place a text window over a plain background and confirm the filter changes the edges of the text.
2. Enter Mission Control for at least one second and return to the same desktop. Wait for correction to resume.
3. Close the text window. Check the entire area it occupied after the image settles and again three seconds later. It must match the plain background.
4. Open different text elsewhere. Confirm that the new letters receive correction and the previous area stays clear. Close the second window and check the background again.

Repeat with a quick exit. A stationary image can look correct even when the layer has stopped updating. A missing layer can also leave a clean background, so both the clear area and the new text matter. Check that switching apps hides settings and that **Show OLEDTrim** brings them back.

## Design references

[FreeRetina](https://github.com/redbasecap/FreeRetina) inspired the blind comparison and bounded recovery workflow. The [historical public version of PureType](https://github.com/Master-Antonio/Puretype/tree/83062d982ca657d099a7af0a3782619bde9f6ff2) informed the investigation of luminance and panel layouts. OLEDTrim implements these ideas independently in Swift and Metal. The filter uses the green contribution from the [linear Display P3 luminance matrix](https://www.w3.org/TR/css-color-4/#color-conversion-code).

## Contributing

Use English for the interface, accessibility labels, error messages, documentation and release notes. Update the usage instructions when you rename a control.
