# OLEDTrim

OLEDTrim is an experimental menu bar app for Apple silicon Macs. It adjusts the colored edges around text on an external display. Use the calibration wizard to compare samples on your own panel, then try live correction on the right half of the screen.

**This project was entirely vibe-coded with Codex.** The original Windows project is [oguz463/OLEDTextFix](https://github.com/oguz463/OLEDTextFix).

## Download and install

[**Download OLEDTrim 0.4.2 for Apple silicon**](https://github.com/MakarovS96/OLEDTrim/releases/download/v0.4.2/OLEDTrim-0.4.2.zip) · [Release notes](https://github.com/MakarovS96/OLEDTrim/releases/tag/v0.4.2) · [All releases](https://github.com/MakarovS96/OLEDTrim/releases)

The ZIP contains **OLEDTrim.app** (version 0.4.2, build 15). This update fixes a problem that could leave text outlines on screen after returning from Mission Control and closing a window. If you are upgrading from 0.3.x, select your external display and check the correction settings in the calibration wizard. You can also [build from source](#build-and-test).

- Requires Apple silicon and macOS 14.4 or later.
- Use an external display in extended desktop mode with rotation off. You can connect multiple displays and correct one at a time. The built-in screen is excluded.
- Quit the old copy, unzip the download and move `OLEDTrim.app` to Applications. Open that copy to keep login and permission settings consistent.
- The app is signed locally (ad hoc) and has no Apple notarization. macOS may block the first launch. See [Apple’s guide to opening apps safely](https://support.apple.com/en-us/102445).
- Grant [Screen Recording access](#permissions-and-privacy) when prompted. After an update, macOS may ask again.

## Choose a display

Click the OLEDTrim icon in the menu bar to see eligible displays. Select a screen to move the calibration window there. The blue display icon marks the selection. Click that row again to collapse or expand its settings. The top slider always adjusts the vertical shift. The second slider adjusts the horizontal shift.

You can change resolution or HiDPI scale without editing a configuration file. OLEDTrim checks that the screen geometry and backing buffer agree before drawing.

Each new display starts with live correction **off**. OLEDTrim remembers the selected display and keeps its shift, preset, right-half comparison and last confirmed on/off state separate from other displays. Switching displays stops the old stream before opening a new one. Only the selected profile can start capture.

### Display identity and reconnecting

- OLEDTrim matches vendor, model and serial number across ports. It uses the current display ID and position for capture. With no serial number, the app falls back to vendor and model. Identical serial-less units connected one at a time can share a profile.
- When the identity is missing or multiple online screens have the same identity, choose a display manually. The selection is temporary and starts with correction off. The app does not automatically transfer capture from one indistinguishable display to another.
- When upgrading from 0.3.x, the previous APT0322 settings are reserved for the original vendor and model (1556 and 802). Connecting a different model will not import that calibration.
- When you unplug the selected monitor, capture stops and the overlay closes. The enable control is disabled. If correction was on, the app waits for that monitor and resumes even after changing ports, sleeping or relaunching. You can cancel auto-resume while waiting.
- Rotation, mirroring and unsupported display modes pause capture. Returning to a compatible mode allows automatic recovery. A manual stop in OLEDTrim or macOS keeps correction off until you enable it again.
- If startup fails, resolve the error and enable correction manually. If a running stream fails, the overlay closes. An unexplained stop on a connected screen requires manual confirmation because it may have been a user request.

## Calibrate

The preview and wizard use locally generated text. You can calibrate with live correction off, without granting Screen Recording access. Sit at your usual reading distance. Judge the physical screen directly because a screenshot can show the compensating colors in isolation.

1. Select a display and choose **Calibration…** in the menu bar panel or **Calibrate…** in the main window. Compare the horizontal strokes of E and H, the digits 808 and the edges of thin vertical lines.
2. Choose the sample with the least color fringing while keeping the text sharp. Refine the vertical shift, then compare and refine the horizontal shift. The fine steps let you adjust by 0.01 pt. Choose **Use Zero** for either axis if correction adds color or softens the text.
3. Review the result against the original on both backgrounds. Apply to save the two shifts for that display. Cancel or switch displays to discard the trial values. Applying a calibration leaves the on/off setting unchanged.
4. Enable right-half comparison, turn on correction, and move a text window across the center of the display. Check slow scrolling and video playback. Turn off comparison to extend correction across the screen.

### Presets and manual adjustment

| Preset | Starting point | When to try it |
| --- | --- | --- |
| QD-OLED | Vertical +0.14 | Pink and green fringes above and below horizontal strokes. Try the opposite sign if the order is reversed. |
| WOLED | Horizontal +0.10 | Experimental starting point for side fringes. The shader has no independent control of a white subpixel. |
| RGB OLED | Both axes at zero | Start with the original image. Some panels look best without correction. |
| Custom | Keep the current values | Adjust both axes independently or apply the wizard result. |

These presets are suggestions. OLEDTrim does not identify the physical subpixel layout from the model name. Positive shifts move red and blue right or down, and green in the opposite direction. Changing the sign reverses that axis. The app limits each shift to ±0.35 screen points. A shift of 0.14 uses 0.14 backing pixels at 1× and 0.28 at 2×. The final physical displacement can vary with display scaling.

Reset restores the display defaults and turns off split view. The original APT0322 defaults to +0.14 vertical, other models to zero. Reset preserves the capture state. To stop screen capture, use the correction switch. Zero shift and right-half mode leave capture running.

## Menu bar and startup

- **Click** the menu bar icon for the control panel. **Right-click** for quick actions, including showing the main window and quitting. Both windows follow the system appearance. In the panel, **Show Preview** compares the original sample (A) with the adjusted sample (B).
- Switching to another app hides the settings window. Choose **Show OLEDTrim** in the menu bar to continue where you left off, including during calibration. Correction keeps running while the window is hidden.
- Starting with build 12, the correction layer uses the [transient window behavior](https://developer.apple.com/documentation/appkit/nswindow/collectionbehavior-swift.struct/transient) so macOS can hide it in Mission Control while it rearranges windows. If text ever appears doubled, right-click the menu bar icon and choose **Stop Correction**.
- Close the main window with ⌘W to hide the Dock icon and keep the menu bar service running. Use ⌘Q to close the overlay and quit. The next launch restores the selected profile.
- Turn on **Open at Login** in the main window or menu bar panel to start in the menu bar without opening the window. This option is off by default and independent of correction. The app allows an initial five seconds for displays to appear and continues monitoring after that.
- If macOS requires approval, choose **Open Login Items**. Choose **Remove Login Item** to cancel a pending registration. Turning off login startup leaves the current session running. OLEDTrim refreshes [SMAppService.mainApp](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp) when you return to the app or open the panel.

## Permissions and privacy

Manage access in **System Settings → Privacy & Security → Screen & System Audio Recording**. Quit and reopen OLEDTrim if prompted, then turn correction on. The app reports success after the first frame is presented.

The macOS permission is broader than the selected display. OLEDTrim opens a single screen stream, excludes its own windows and requests no audio. Frames stay in memory on your Mac and are never saved or transmitted. Display settings and identifiers stay in local preferences.

Rebuilding the app changes its local signature. If macOS keeps requesting access after an update, quit OLEDTrim. In Screen & System Audio Recording, remove only the old OLEDTrim entry with the minus button, add the current app with the plus button and reopen it.

## Video, scrolling and limitations

- Motion detection makes moving regions and neighboring tiles transparent, including during full-screen playback. Correction returns about 250 ms after motion stops. The first frame after a pause or sudden scene change can briefly show an old contour.
- If a video turns black or stutters, stop correction from the menu bar to end capture. [Some apps restrict screen recording on macOS](https://support.apple.com/en-us/102618).
- The filter targets SDR text. It also affects neutral edges in photos and interface elements. Turn it off for HDR or color-critical work. The utility leaves BetterDisplay, DDC settings and macOS font smoothing unchanged.
- The transparent overlay sits above normal windows and below floating windows. Protected content, system menus, some games and full-screen windows may be unaffected. Screen sharing and screenshots can include the overlay.
- The display refresh rate may exceed the capture rate. Capture requests up to 120 frames per second. Results depend on resolution, activity and GPU load. No preset guarantees a benefit on every panel.

## How it works

[ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/sccontentfilter) excludes OLEDTrim and leaves pointer rendering to macOS. Each stream owns a Core Video texture cache that maps full-resolution Display P3 BGRA buffers to GPU textures. The app reuses the wrapped texture for a redraw of an unchanged frame. When a stream ends, its last GPU command keeps its input buffers alive until completion, then releases them independently of any new stream.

The motion kernel compares every pixel in 32 × 32 tiles. A second kernel expands the motion mask by one surrounding tile. The correction kernel can then skip a moving pixel with one mask lookup. A delayed redraw restores correction even if the desktop stops sending frames. The app allows one overlay submission at a time and keeps only the newest pending frame.

When macOS hides the overlay, OLEDTrim detaches the old Metal layer and discards the previous image. On return from Mission Control, OLEDTrim stops the old capture stream and waits for a fresh frame from a new stream before restoring correction. The first pass is transparent while the filter rebuilds the motion mask. Stationary text becomes eligible for correction after 250 ms.

In **0.4.1**, a Metal compute kernel writes directly to the overlay and preview textures. This avoids starting a graphics render pass for every frame or calibration sample. Both paths use the same correction function and sample the center of each pixel. The previous rendering path remains available for render-only destinations. The app uses two output buffers and a capture queue of four frames, leaving a spare slot while the current, previous and newest pending inputs are in use.

The shader in `Sources/Trim.metal` checks saturation before interpolating in linear light. With both axes active it uses the relevant horizontal, vertical and diagonal neighbors for bilinear interpolation. The left half of the overlay stays transparent in split view. For real examples of panel differences, see [RTINGS on text clarity](https://www.rtings.com/monitor/tests/picture-quality/text-clarity).

The preview uses the selected backing scale and the same shader on generated glyphs. Slider changes are coalesced, and stale results are discarded. A skipped presentation can be retried twice. New frames or settings supersede older retries.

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
# Optional comparison against a separate copy of the 0.4.0 sources
bash Tools/check-pixels.sh /path/to/OLEDTrim-0.4.0
```

- **Self-test** uses generated pixels to check direction, strength, both axes, motion, split view, protection of saturated colors, display exclusion and presentation retries.
- **Panel test** temporarily shows a transparent, click-through Metal layer. Connect exactly one eligible external display. The test checks geometry, presentation and teardown without opening a screen stream.
- **Lifecycle tests** use isolated preferences and fake capture jobs to check selection, reconnection, settings migration, sleep, app restarts, permission errors, stop events, startup timeout and preview updates.
- **Login tests** simulate the service and settings action. They leave real login items untouched.
- **Package tests** build two temporary copies and check signature validity, clean updates, recovery from a failed replacement and refusal to overwrite unrelated paths.
- **Pixel comparison** renders the same inputs in the reference and current source trees. It compares all four BGRA channels byte for byte, including transparent pixels, at 1× and 2×. It checks both shift directions, both axes together, split mode and the return to static text after motion.
- **Benchmark** renders generated 4096 × 2560 frames with a +0.14 vertical shift at 2×. It reports GPU time with 0%, 50% and 100% of the image moving. Pass another source tree as an argument to compare renderer versions. Process peak RSS in this test excludes screen capture, WindowServer and the app UI.

For a hardware check, unplug an active monitor while leaving a second one connected. Verify that the overlay disappears and the second screen remains untouched. Reconnect through another port and check that the chosen settings return. Repeat after manually stopping the filter and verify it stays off. Compare text and video on the physical panel.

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

## Contributing

Use English for the interface, accessibility labels, error messages, documentation and release notes. Update the usage instructions when you rename a control.
