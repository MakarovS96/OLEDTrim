import AppKit
import Darwin
import ScreenCaptureKit

// Only compiled into the separate comparison bundle. A changed frame ends
// when the main thread applies the patches, before WindowServer scanout.
final class ProbeTiming {
    static let shared = ProbeTiming()
    private let lock = NSLock()
    private var unchanged = [Double]()
    private var updated = [Double]()

    func record(_ start: UInt64, changed: Bool) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        lock.withLock {
            if changed { updated.append(ms) } else { unchanged.append(ms) }
        }
    }

    func report() {
        let results = lock.withLock { [("scan", unchanged), ("apply", updated)] }
        for (label, samples) in results where !samples.isEmpty {
            let sorted = samples.sorted()
            print(String(format: "%@ n=%d median=%.3f ms p95=%.3f ms", label,
                         sorted.count, sorted[sorted.count / 2], sorted[(sorted.count * 95 - 1) / 100]))
        }
    }
}

// Both implementations run in the same signed test bundle, one at a time.
// No Session or preferences. The external harness samples the reported PID.
@main @MainActor final class LiveProbe: NSObject, NSApplicationDelegate {
    private var job: (any CaptureJob)?
    private var started = false
    private var controls: NSPanel?

    static func main() {
        let flags = CommandLine.arguments.dropFirst()
        guard !flags.isEmpty else { return }
        let mode = flags.first ?? ""
        let seconds = flags.contains("--short") ? 18 : 65
        let appURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let stage = appURL.deletingLastPathComponent()
        guard flags.count == (seconds == 18 ? 2 : 1),
              ["--live-probe", "--live-probe-reference", "--live-probe-adaptive", "--request-access", "--check-access"].contains(mode),
              Bundle.main.bundleIdentifier == "local.oledtrim.tilesprobe",
              appURL.lastPathComponent == "OLEDTrim Tile Test.app",
              stage.lastPathComponent.hasPrefix("OLEDTrimTiles."),
              ["/tmp", "/private/tmp"].contains(stage.deletingLastPathComponent().path) else {
            print("Use --live-probe, --live-probe-adaptive or --live-probe-reference [--short], --check-access or --request-access.")
            exit(2)
        }
        if mode == "--request-access" || mode == "--check-access" {
            _ = NSApplication.shared
            let granted = CGPreflightScreenCaptureAccess() || (mode == "--request-access" && CGRequestScreenCaptureAccess())
            print(granted ? "Screen Recording allowed" : "Screen Recording permission needed")
            exit(granted ? 0 : 1)
        }
        do {
            guard let owner = try SingleInstance.acquire() else {
                throw Failure("Another live comparison is running.")
            }
            let app = NSApplication.shared
            let probe = LiveProbe()
            app.setActivationPolicy(.accessory)
            app.delegate = probe
            // Bound the process even if permission handling or the main loop stalls.
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds + 3)) {
                fputs("FAIL live probe stalled\n", stderr)
                _exit(124)
            }
            Task { @MainActor in
                do { try await probe.start(mode: mode, seconds: seconds) }
                catch { probe.finish(error) }
            }
            withExtendedLifetime((owner, probe)) { app.run() }
        } catch {
            print("FAIL", error.localizedDescription)
            exit(1)
        }
    }

    // Include transient panels hidden by Mission Control. An installed copy
    // with correction off can stay open throughout the comparison.
    private func checkOverlay() throws {
        let installed = NSRunningApplication.runningApplications(withBundleIdentifier: "local.oledtrim.mac")
        guard let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        else { throw Failure("Cannot verify whether an OLEDTrim overlay is active.") }
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  window[kCGWindowLayer as String] as? Int == NSWindow.Level.floating.rawValue - 1 else { continue }
            if installed.contains(where: { $0.processIdentifier == pid }) ||
                window[kCGWindowOwnerName as String] as? String == "OLEDTrim" {
                throw Failure("Stop correction in the other OLEDTrim app before running a live probe.")
            }
        }
    }

    // ScreenCaptureKit can omit a windowless accessory from the app list.
    // Give both probes a stop button and verify self-exclusion before capture.
    private func prepareControls(on target: Target) async throws {
        let frame = NSRect(x: target.frame.minX + 16, y: target.frame.maxY - 84, width: 180, height: 36)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.title = "OLEDTrim Tile Test"
        panel.contentView = NSButton(title: "Stop OLEDTrim Test", target: self, action: #selector(cancel))
        controls = panel
        panel.orderFrontRegardless()

        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 100_000_000)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard content.displays.contains(where: { $0.displayID == target.id }) else {
                throw Failure("ScreenCaptureKit cannot see the selected display.")
            }
            if content.applications.contains(where: { $0.processID == getpid() }) { return }
        }
        throw Failure("ScreenCaptureKit cannot identify the comparison app for exclusion.")
    }

    @objc private func cancel() { finish(Failure("Live comparison stopped by the user.")) }

    private func start(mode: String, seconds: Int) async throws {
        let targets = Target.available()
        guard targets.count == 1, let target = targets.first else {
            throw Failure("A live probe requires exactly one eligible external display.")
        }
        try checkOverlay()
        guard CGPreflightScreenCaptureAccess() else {
            throw Failure("Screen Recording access is required for this test.")
        }
        try await prepareControls(on: target)
        try checkOverlay()
        let gpu = try Renderer()
        let options = Options(offset: 0.14, pixels: Float(target.scale), overlay: 1,
                              adaptive: mode == "--live-probe-adaptive" ? 1 : 0)
        let capture: any CaptureJob
        if mode == "--live-probe-reference" { capture = ReferenceLive(target, gpu, options) }
        else { capture = Live(target, gpu, options) }
        job = capture
        print("START", mode, "pid=\(getpid()) display=\(target.id) seconds=\(seconds)")
        fflush(stdout)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(8)) { [weak self] in
            guard let self, !self.started else { return }
            self.finish(Failure("No visible presentation within eight seconds."))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
            self?.finish(nil)
        }
        try await capture.start { [weak self] error in
            guard let self else { return }
            if let error { self.finish(error) }
            guard !self.started else { return }
            self.started = true
            print("READY pid=\(getpid()) \(target.name) \(target.width)x\(target.height) \(target.refresh)Hz")
            fflush(stdout)
        }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard let job, Target.available() != [job.target] else { return }
        finish(Failure("The external display configuration changed."))
    }

    func applicationWillTerminate(_ notification: Notification) {
        _ = job?.stop()
    }

    private func finish(_ error: Error?) -> Never {
        controls?.orderOut(nil)
        let reason = job?.stop()
        job = nil
        if let error {
            print("FAIL", error.localizedDescription)
            exit(1)
        }
        guard started, reason == .allowResume else {
            print("FAIL capture stopped before the comparison completed")
            exit(1)
        }
        ProbeTiming.shared.report()
        print("DONE pid=\(getpid())")
        exit(0)
    }
}
