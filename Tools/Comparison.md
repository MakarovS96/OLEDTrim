# Comparing a candidate with build 31

Use a fresh directory for each run. Run the two temporary probes one at a time. Quit the installed app before starting a probe and reopen it after the experiment. Both probes need screen recording access. The observer expects one eligible external display at 2× scale. Keep the display awake and avoid other activity during each pair.

## Build the probes

Run these commands in the candidate checkout. The first command prints the command to build the baseline. Keep the output paths of both apps.

```sh
bash Tools/prepare-baseline.sh "${TMPDIR%/}/OLEDTrim-31-$$"
bash Tools/build-comparison.sh
```

The baseline uses the source tree at `cb17f6e` with timing hooks and the same recorder as the candidate. Its dispatch limit and scheduling stay unchanged. Build the observer once to avoid compilation during sampling.

```sh
work=$(mktemp -d /private/tmp/OLEDTrimObserve.XXXXXXXX)
swiftc -target arm64-apple-macos14.4 -swift-version 5 -D LIVE_COMPARISON -O \
    Tools/CheckMissionControl.swift -o "$work/Observe"
codesign --force -s - "$work/Observe"
```

## Measure edits

Set `TEST_APP` to the absolute path of the probe bundle. The host runs for 85 seconds. Wait for READY before observing. Capture separate logs for each build and run order.

```sh
exe="$TEST_APP/Contents/MacOS/OLEDTrim"
run=$(mktemp -d /private/tmp/OLEDTrimRun.XXXXXXXX)
"$exe" --check-access && "$exe" --live-probe-adaptive > "$run/host.log" &
pid=$!
while kill -0 "$pid" 2>/dev/null && ! grep -q '^READY ' "$run/host.log" 2>/dev/null; do sleep 0.1; done
grep '^READY ' "$run/host.log" && OLEDTRIM_EDITS=100 "$work/Observe" --comparison --observe > "$run/observe.log"
wait "$pid"
python3 Tools/trace-edits.py "$run/host.log" "$run/observe.log" > "$run/edits.csv"
```

The default observer uses 32 edits at 535 ms spacing. The extended test uses 100 edits at 210 ms spacing. Compare identical workloads in both orders. For a timing control, set `OLEDTRIM_TRACE=0` on both hosts. This suppresses detailed GPU and publication events. Observer summaries still work.

## Interpret the results

Each CSV row describes one edit. All times are host uptime in nanoseconds. The observer records the first visible text change, old contour removal and restored correction. The probe records receipt, scan, write, main queue and transaction times. The tool joins a publication only when the two streams report an identical source display timestamp and the match is unique. Keep unmatched edits in the observer results. A display timestamp may be later than the callback. Transaction return does not measure physical presentation.

For resource comparisons, measure the same scene boundaries after both hosts reach READY. Keep startup and exit in a separate whole-process result. Report process CPU as a percentage of one core, physical footprint in MiB, elapsed GPU command time in ms/s and system GPU utilization separately. The observer also uses the GPU.

Use `--comparison --moving-window 30` or `--comparison --moving-window 60` in place of `--comparison --observe` for window movement and closure. The screen refresh rate stays fixed. Run `--comparison --control --static-strip` for closure with an unchanged background. Testing a Mission Control transition requires a separate interactive run.

## Checking motion and verification cost

Record the display mode, requested movement rate and observed position count separately. Capture requests are capped at 120 fps. The synthetic tests exercise the verification deadline at simulated rates from 24 to 360 Hz.

Build 42 keeps the fixed tile pool from 31 and the following verification changes from 40.

1. Cache corrected regions until the coverage mask changes. Reuse row offsets only for matching input strides.
2. Reuse the verification block map for identical rectangles. Periodic full scans take priority.
3. After a layer update, compare visible pixels during the next eligible sparse GPU scan. Accept the result only while both inputs remain current and no redraw is pending.
4. During sustained motion, include a pending verification in a capture when the next one would miss the deadline. Only regular intervals allow delaying a release timer. The interval tolerance is half a display period rounded down, bounded to 1–4 ms. The wake-up can move by up to 4 ms, with the verification deadline taking priority.

Intermediate releases can defer verification by up to 80 ms. The final release checks remaining corrections. A quiet update without pending motion uses a CPU check after 80 ms if needed. Without a reference frame, the fallback scan is scheduled after 750 ms of inactivity.

- `checks.attached` counts extra comparisons inside existing scan commands. `checks.gpuMatch` counts accepted results. Neither count represents additional command submissions.
- Modes prefixed with `verify.` check existing corrections during a scan. A full scan can leave every tile unchanged. Report scans separately from tile writes.
- `checks.identical` counts successful quiet comparisons. `checks.fallback` counts full scans requested after a mismatch or a missing reference.
- `cpu.geometryNS`, `cpu.lockNS`, `cpu.readNS` and `cpu.unlockNS` total capture-thread CPU nanoseconds for the quiet CPU path. Corresponding `MS` samples report median and p95 milliseconds. Reading includes address lookup, loop overhead and byte comparisons. `checks.wallMS` covers both locks, reads and unlocks including waits and instrumentation. These measurements exclude the small duplicate fast path. Detailed timings are disabled with `OLEDTRIM_TRACE=0`.
- Recheck the last frame when the reported dirty region omits a change. The synthetic renderer tests exercise a one-channel change on the border, differing input strides, repeated reports, a dropped region and removal of the last visible correction.

## Comparing video playback

Use the same 4K120 clip, player and display mode for both run orders. Exclude the first 450 ms and last 150 ms of each playback interval. Separate scans from writes and check for late writes after pausing. A player frame count and a filter scan count measure different things.

Build 41 uses one slot per SIMD group to combine motion statistics. Pixel weighting uses the thread index within the threadgroup. The final sum uses the thread index within SIMD group zero. Compare both block history values, motion timers and visible masks when testing a different GPU.

For eligible video updates, the normal scan window opens one capture period before 48 ms, with a minimum wait of 32 ms. The period follows the display up to the capture limit of 120 fps. At 120 Hz the window opens at about 39.67 ms.

Build 47 can accept a frame up to half a period earlier, capped at 4 ms, when the next capture is uncertain or likely to miss the deadline. At 120 Hz this means about 35.67 ms at the earliest. Mixed content keeps its 32 ms limit. Each new capture replaces the prediction. An earlier motion or verification deadline still wins, and a timer handles a pause without another capture.

After a busy scan, the renderer checks all pending damage against the completed coverage map. Changed text, its one-pixel margin, invalid bounds and a due full scan prevent batching. An empty video frame must remove any old tiles before later empty frames can skip tile packing.

In builds 38, 40, 41 and 42, `video` labels a deferred scan. Frames that reach the scan window during capture can appear as `capture` or `coalesced`. Include all three when computing total video cost. Build 31 lacks the distinct video label. Use the same host and shader for a separate timing-only experiment before attributing a change to scheduling.

## Comparing window motion

Keep both diagnostic variables unset for the main comparison. Rotate the host order across runs. Count actual positions and check for residual pixels after the motion stops and after the window closes.

Build 42 allowed a capture to wait up to 2,000 µs for a release. Build 43 sets fixed delays in milliseconds. Swift and Metal share microsecond precision for frame intervals and remaining holds, so a 50 ms hold has 24,877 µs left after 25,123 µs. A capture can join only an existing wake at the exact intermediate release deadline. The limit is one eighth of a display period rounded down, capped at 1,000 µs. This allows 1,000 µs at 120 Hz and 520 µs at 240 Hz. Queueing and GPU work can take additional time.

Damage to corrected text or its one-pixel margin, the final release, a periodic full scan and an earlier verification deadline take priority. Count the `joined` trigger alongside fresh captures. Raw trace timestamps retain their original units to compare older hosts.

### Build 44

Use the same build 44 observer for every host. Run `"$work/Observe" --check-timing` before the live test to exercise refresh rates from 30 to 360 Hz and a missed callback. The moving-window test follows the display containing the test panel. Use a requested rate no higher than the display refresh rate. At 60 moves/s the driver uses one refresh at 60 Hz, two at 120 Hz and four at 240 Hz. On a 144 Hz display it alternates between two and three refreshes according to the presentation timestamp.

The observer does not add a capture throttle to the moving-window test. Each `MOVE` records the requested step and uptime in seconds. Each `MARKER` records the display and callback timestamps in nanoseconds and the right edge in pixels. Report missed driver slots separately from observed moves. Retain failed timing trials. Do not pool timings from the previous sleep-based driver with these trials.

For the filter, the active display mode supplies the nominal refresh rate, with a per-screen fallback for variable refresh. The scheduler uses measured gaps. When two successive gaps differ too much for a direct prediction, it compares the sums of two consecutive pairs. An agreeing four-gap mean can qualify an intermediate release. The late wake is limited by half a display period (bounded to 1–4 ms), the last block release and any earlier verification. A new capture can trigger work immediately.

### Build 45

Keep the uninstrumented motion series, Metal stage measurements and capture traces in separate directories. Use the same observer for each candidate. For phase zero the observer moves the window in the display callback as in build 44. Repeat with a requested half-period delay and reverse the order of the builds.

```sh
"$work/Observe" --comparison --moving-window 30 --phase 0
"$work/Observe" --comparison --moving-window 30 --phase 0.5
```

Start a fresh host for each command and repeat at 60 moves/s when supported. The fraction applies to the actual display-link interval. Use the recorded `OFFSET_US` rows to check the delay between callback and move. A late callback can shift the phase. Keep every attempt and distinguish observer failures from command budget failures. For stage diagnostics set only `OLEDTRIM_STAGE_TRACE=1` on the comparison host. Export with `Tools/trace-stages.py` and compare timer and sparse commands separately in the steady motion window.

With wake promotion enabled in the comparison host, a safe incoming frame may bring a later fallback forward to the intermediate release deadline. The early wait limit still applies. Check `settle.advanced` for the number of wake changes. An advanced wake might be superseded by a new frame. It does not count avoided commands.

### Compare settle timers

Build 46 uses one reschedulable timer per feed. The comparison host also contains the build 45 scheduling policy. Run each combination of `OLEDTRIM_SETTLE_TIMER=source` or `async` and `OLEDTRIM_ADVANCE_WAKE=1` or `0`. The defaults are `source` and `0`. Zero prevents bringing a later wake forward. Exact-deadline joins, video cadence and verification remain enabled. Reverse the order for the second motion phase. Leave timer and encoder tracing off for performance comparisons.

For a separate diagnostic run set `OLEDTRIM_TIMER_TRACE=1` on the host. Keep ordinary command tracing enabled. Export the completed log with

```sh
python3 Tools/trace-timers.py "$run/host.log" > "$run/timers.csv"
```

An ID identifies one physical arm. A logical cancellation can leave a callback queued in the async control. `reuse` keeps its ID and updates the target. A source event checks the current deadline because the system can coalesce notifications. Count rows with `callback_ns` to measure handler invocations. A stale callback lost its slot, an empty one found no pending work and an early one rearmed the deadline. A busy feed requests a redraw after the current frame drains. Only a new immediate scan gets a pass ID and a GPU interval. A joined capture may start such a scan. Use the trigger to distinguish it from a timer-only scan. The exporter rejects incomplete logs and any overflow of the 32,768-event buffer.

### Replay the same sparse scans

Run `bash Tools/replay-scans.sh` without a concurrent live benchmark. The script prints a temporary directory with four logs and `replay.csv`. It exercises the real tile renderer on a uniform 4096 × 2560 texture with a moving 640 × 320 damage rectangle. The clock advances at 60 steps/s. The requested delay after arrival alternates in groups of 0, 1,200, 1,200 and 0 µs. Stage sampling is off, on, on and off across the four runs.

The exporter checks the frame sequence, synthetic clock, damage position, offset and block count before pairing runs. Exclude frames 0–23 and periodic full scans by selecting `frame >= 24` and `blocks == 200`. Compare each offset separately. The arrival timestamp is taken after waiting for the frame clock and before delaying submission. Use arrival-to-end time alongside submission delay, queue time and the GPU interval. Encoder gaps and `prepareScan` remain blank without sampling. The replay isolates timing effects and excludes capture, screen presentation and window cleanup.

### Trace video decisions

Run the playback workload against the comparison host with `OLEDTRIM_VIDEO_TRACE=1` and ordinary tracing enabled. Pause and resume the video, then let the host finish. No images are recorded. The exporter requires a complete trace with no dropped events.

```sh
python3 Tools/trace-video.py "$run/host.log" > "$run/captures.csv"
```

Each row represents a capture. The decision shows unchanged input, a deferred video scan, a joined timer, busy rendering or an immediate scan. Follow `replaces_ns` and `replaced_by_ns` to reconstruct a chain. `target_ns` is the planned wake at the capture decision. `wake_target_ns` is the plan when painting begins. A fresh scan can start before the planned wake. `wake_ns` records a timer callback that actually initiated work. Absolute timestamps use uptime nanoseconds. The estimated callback interval and elapsed times use microseconds. `retained_us` starts at the selected capture, `pending_us` at the first input in its chain. Both end at GPU scan completion. Neither measures panel latency.

The probe stops saving events after 32,768 records and reports the overflow as `VIDEO_LOST`. The shipping application contains no trace buffer.

### Replay video arrivals

Use the same arrival timestamps for both policies. Export a video trace as above and select the playback rows, keeping the header and original order. Pass the display refresh rate in Hz. For example, for two captures from a 120 Hz display run

```sh
bash Tools/replay-video.sh 120 first.csv second.csv > replay.csv
```

The replay needs only the `arrival_ns` column. It compares the frozen build 46 policy, the build 50 window and the build 51 uncertainty rule. All three receive the same timestamps and assumed timer delivery delays of 0, 650 and 1,500 µs. A gap over 100 ms starts a new segment. Each segment drains its last pending frame even if playback stops without another callback.

The replay assumes every input is safe to batch and excludes GPU execution, CPU processing and display presentation. A zero retained wait means that an incoming capture started a scan immediately. The pending wait includes any earlier frames it replaced. Compare timer scans, waits over 4 ms and total scan counts alongside both p95 values and retained p99. Validate actual latency, memory, subtitles, rapid edits and pause behavior separately on a live display.

In build 47 the original 32 or 48 ms limit stays fixed. Each callback can replace the prediction within that limit. An earlier motion release or verification always takes priority. When the next frame may be late, a safe frame can start a scan up to half a capture period early, capped at 4 ms and never before 32 ms for video batching. An unsafe edit always goes straight to the renderer. The probe counts queued video bursts that still qualify after a scan in `captures.rebatched`.

### Check motion regressions

Save the host and observer output as `host.log` and `panel.log` in the same directory. If available, include `metrics` with monotonic sample times in seconds in the first column. Use the same movement rate and number of positions across runs. For example, to check 300 positions at 60 moves per second with a 4,000 µs latency budget and at most 40 long commands, run

```sh
python3 Tools/check-motion.py 4000 40 "$run"
```

Set both limits from repeated baseline runs on the target display. The check measures p95 from capture arrival to GPU scan completion, counts all GPU commands longer than 200 µs including timer scans and writes, and validates joined deadlines. It excludes the first 250 ms and final 100 ms of movement. With metrics present it also clips to the first and last samples inside that window. A failed observer, incomplete trace or exceeded limit returns a nonzero exit code.

### Isolate the shader

Use the candidate comparison app. The alternate kernel must match its timer layout. For build 43, widen the two timer fields and their casts in the build 31 source before loading its atomic scan kernel. Only `scanBlocks` runs from this file. The installed app ignores the probe variables.

```sh
git show cb17f6e:Sources/Trim.metal |
    perl -pe 's/\bushort\b/uint/g; s/(hidden|recent|elapsed|hold)MS/$1US/g' > "$run/atomic.metal"
OLEDTRIM_ALTERNATE_SHADER="$run/atomic.metal" OLEDTRIM_STAGE_TRACE=1 \
    "$exe" --live-probe-adaptive --short > "$run/stages.log" &
pid=$!
while kill -0 "$pid" 2>/dev/null && ! grep -q '^READY ' "$run/stages.log"; do sleep 0.1; done
grep '^READY ' "$run/stages.log" && "$work/Observe" --comparison --moving-window 30 > "$run/panel.log"
wait "$pid"
python3 Tools/trace-stages.py "$run/stages.log" > "$run/stages.csv"
```

For the control, omit `OLEDTRIM_STAGE_TRACE` and use new output paths. Keep `OLEDTRIM_TRACE` on. Only ordinary sparse scans alternate between the current and alternate kernels, in ABBA order. Compare rows with `phase=gpuScan`, `mode=sparse` and `trigger=capture` within the motion interval. Successive commands see different frames. Check block counts for both variants before interpreting the results.

Stage sampling needs a device with timestamp counters at compute pass boundaries. The probe stores a start and end timestamp per encoder in the original command buffer. The export uses the host and GPU clocks sampled before and after the test to convert elapsed GPU ticks to microseconds. Missing stages are blank. Whole command time also includes gaps between stages. Compare the control to assess sampling overhead. Neither test measures physical display latency.

## Build 48 motion experiments

Use the same comparison host and adaptive text profile throughout. The scheduling experiment is independent of the Adaptive correction profile. The installed app does not read the test flags.

1. Move the test window 60 times per second at requested phases 0, 0.25, 0.5 and 0.75. Use the actual `OFFSET_US` measurements to check the callback delay.
2. Reverse the phase order with `OLEDTRIM_NO_OBSERVER=1` on the moving window process. This removes its continuous capture stream. The filter keeps capturing. The initial, settled and post-close screenshots still run. A pass in this mode establishes stationary and cleanup checks only. Report unobserved positions as missing.
3. Repeat selected phases with `OLEDTRIM_STAGE_TRACE=1` on the comparison host. Keep results separate because the counters change the command encoding. Compare the GPU intervals with the WindowServer samples described below.
4. Set `OLEDTRIM_ADAPTIVE_SUBMIT=1` on the comparison host for a separate series with the observer on and stage tracing off. After at least two sparse scans over 200 µs among the last eight, the probe can defer a safe moving capture by 125 µs per long scan. The limit is the smaller of 500 µs and one sixteenth of a refresh. A gap over 100 ms resets the history. Existing releases and verification have priority. Check the `adaptive` trigger and the `adaptive.deferred` count before drawing conclusions. Include arrival-to-end latency and deadline-to-end time for settle scans.

### Sample WindowServer submissions

On macOS systems that expose Metal AppUsage through IORegistry, compile the diagnostic outside the app bundle. Start it just before the observer. This example assumes a ready comparison host with ordinary tracing enabled. Save its log as host.log and the resource sampler output as metrics in the same directory.

```sh
clang -O2 -framework CoreFoundation -framework IOKit Tools/WindowServerTrace.c -o "$work/wstrace"
"$work/wstrace" > "$run/wstrace.csv" &
ws=$!
trap 'kill -TERM "$ws" 2>/dev/null || true' EXIT
"$work/Observe" --comparison --moving-window 60 --phase 0.25 > "$run/panel.log"
kill -TERM "$ws"
wait "$ws"
trap - EXIT
# Once the comparison host has finished
python3 Tools/trace-windowserver.py "$run" > "$run/windowserver.csv"
```

Only WindowServer clients are sampled. The poll time uses the host uptime clock. The driver reports the latest submission and cumulative GPU time per client. Missing telemetry causes the sampler to exit with a nonzero code. Polling can miss earlier submissions, so keep the raw sample intervals. A submission is not an execution interval. Use a fixed lookback before each command for timing comparisons. A longer command has more opportunity to contain a submission. Neither comparison establishes preemption or identifies a competing GPU process.

## Build 49 timer experiments

Use a single comparison executable. Select exactly one mode with
`OLEDTRIM_TIMER_EXPERIMENT`. An unset value runs the control. Keep the text
profile, movement rate, observer, display and command tracing identical
within each pair. Leave stage sampling, alternate shaders, adaptive
submission, async timers and advance wake disabled. The shipping application
ignores all these switches.

| Value | Behavior | Evidence in the host log |
| --- | --- | --- |
| `control` | Build 48 scheduling and renderer | No `timer49.*` counters |
| `fused` | Age both counters and the previous neighborhood maximum in one pass on eligible repeated frames | `timer49.fused` |
| `workers` | Count expiring blocks in the completed shared mask. Use 16 groups for 1–16 blocks, 32 for 17–32 and the usual pool otherwise | `timer49.workers16`, `timer49.workers32`, `timer49.workers256` |
| `early` | Shorten only the existing extra wait to at most one quarter of the display period and 2,000 µs | `timer49.early` |
| `shadow` | For up to 16 expiring blocks, test uniform BGRA pixels including the sampling border. Always execute the GPU scan and compare every positive prediction with its coverage | `timer49.shadowChecked`, `shadowEmpty`, `shadowMatch`, `shadowMismatch`, `shadowRead`, `shadowCost` |

The live host prints `TIMER_VARIANT` before capture. Counters are totals for
the entire run. An absent counter means zero. For the shadow check, require
every positive prediction to have a matching GPU result. Zero predictions
give no evidence that skipping a submission is safe. The cost includes CPU
access to the current frame. Never infer removable work from a missing write
alone.

```sh
bash Tools/check-renderer.sh --timer-experiments
for mode in fused workers; do
    OLEDTRIM_TIMER_EXPERIMENT="$mode" bash Tools/check-pixels.sh "$baseline"
done
app=$(bash Tools/build-comparison.sh)
OLEDTRIM_TIMER_EXPERIMENT=fused OLEDTRIM_TRACE=1 \
    "$app/Contents/MacOS/OLEDTrim" --live-probe-adaptive --short
```

Use a source snapshot of build 48 for `baseline`. Run the motion driver and
resource sampler as above. Keep the two standard observer-on phases separate
from the four observer-off phases. Compare GPU duration, arrival to scan end,
and original release deadline to scan end. A `settle` event may also run a
verification. Use `mode=timers` to isolate repeated frames. Include CPU time,
long commands per second, cleanup after closing and visible text latency.

## Build 50 CPU releases

Use the same comparison binary for all three runs. Set
`OLEDTRIM_TIMER_EXPERIMENT` to `control`, `skip` or `skipEarly` before launch.
The control keeps the original GPU timer pass. Both skip modes can finish an
empty release on the frame queue. Only `skipEarly` shortens the optional
wait for the next capture. The cap is 2,000 µs or a quarter of the display
period, whichever is shorter. The motion hold itself stays unchanged.

A timer may release up to 16 hidden blocks on the CPU. All pixels in each
block and its one-pixel border must match. An inconclusive check sends the
entire batch to Metal. Fresh frames, verification, settings changes, video
and the last release use the normal renderer. A CPU release keeps the last
GPU scan as the time origin so consecutive skips cannot extend a hold.

- `timer50.checked` counts batches that reached the pixel check.
- `timer50.skipped` counts batches completed without creating a command buffer.
- `timer50.early` counts shortened wake targets.
- `SKIP due wake start end next blocks` records uptime timestamps in nanoseconds
  and the number of released blocks. The next field is the next motion
  deadline. Verification can wake the renderer sooner.

For timer latency, pool `end - due` for CPU releases with the original
deadline to GPU end for `mode=timers`. Keep fresh capture latency separate.
Check the SKIP count against the counter before interpreting a trace.
Do not add CPU releases to submitted scans or GPU duration.

## Build 51 paired scheduling trials

By default the comparison host requires one eligible external display.
For multi-display diagnostics, `OLEDTRIM_TEST_DISPLAY` must exactly match
one eligible display name. Confirm the intended size and refresh in READY.
The host rejects ambiguous names and stops on a configuration change.
Check the observer and player independently before using another display.
Keep display topology fixed throughout a comparison.

Run `python3 Tools/plan-comparison.py` to generate the 26 ordinary trials.
Each row contains the run name, scene, timer variant, fractional refresh
offset and observer state. Use one comparison binary and a new process for
each row. Pass the variant through `OLEDTRIM_TIMER_EXPERIMENT`. Keep the
other scheduling and diagnostic flags unset. The two modes share the
standard timer and the CPU check for empty releases.

- `skip` uses build 50 scheduling in this host.
- `adaptive` also delays eligible sparse work after two slow scans out of
  eight. Each slow scan adds 125 µs up to 500 µs or one sixteenth of a
  refresh. A new capture cannot extend this delay. The video scheduler
  can accept an uncertain frame one capture period before its usual
  opening, subject to the 32 ms floor and earlier mandatory deadlines.

The mixed scene A includes text, two full-screen playback segments and
100 edits. For motion, A, Q, B and T request offsets of 0, ¼, ½ and ¾ of
a refresh. Each speed runs both A and B with the position observer and
all four offsets without it. Preserve stationary and closure checks in both
cases. Never infer visible movement from an observer-off run. Within each
speed and observer state, the plan balances which mode runs first.

Use `adaptive.deferred` for scheduled delays. Count completed scans with
the adaptive trigger separately because a new capture can supersede the
timer. `video51.accepted` counts decisions to process an uncertain frame
immediately. Check the actual scan count, elapsed Metal time, first-input
and retained latency, release latency and the share over 4 ms.

### Diagnostic runs

Keep these outside the resource comparison. Set only one detailed trace
flag at a time in the child environment after clearing previous overrides.

1. Repeat 30A with `adaptive` and `OLEDTRIM_STAGE_TRACE=1`. Export with
   `Tools/trace-stages.py`. Each `gap_before_*` is a signed interval from
   the prior encoder's end to this encoder's start, in microseconds.
   Counter sampling can change the command timings.
2. Repeat full-screen playback with `adaptive` and `OLEDTRIM_VIDEO_TRACE=1`.
   Export with `Tools/trace-video.py`. The optional `accepted_ns` marks an
   early decision and `previous_target_ns` records the abandoned wake.
   The exporter separates arrival to submission, GPU queue, execution
   and wake lateness. Select the playback intervals before replaying
   the callbacks through `Tools/replay-video.sh`.
