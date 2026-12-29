"""Check arrival-to-scan latency and long Metal commands during window motion."""

import sys
from pathlib import Path


def motion_window(panel, metrics):
    if not panel.rstrip().endswith(" PASS"):
        raise ValueError("The window observer did not pass")
    start, stop = [float(line.split("uptime=")[1].split()[0])
                   for line in panel.splitlines() if "uptime=" in line]
    start += 0.25
    stop -= 0.10
    # Match the CPU and memory sample window when the sampler ran too.
    if metrics is not None:
        times = [float(line.split()[0]) for line in metrics.splitlines()]
        samples = [t for t in times if start <= t <= stop]
        if len(samples) < 2:
            raise ValueError("Missing motion samples")
        start, stop = samples[0], samples[-1]
    return round(start * 1e9), round(stop * 1e9)


def commands(host):
    records = host.splitlines()
    if not records or not records[-1].startswith("DONE pid=") or "GPU_CLOCK " in host:
        raise ValueError("Use a complete run without stage counters")
    ready = [line for line in records if line.startswith("READY ")]
    if len(ready) != 1 or not ready[0].endswith("Hz"):
        raise ValueError("Missing display refresh rate")
    refresh = int(ready[0].split()[-1][:-2])
    budget_ns = min(1_000, 125_000 // max(24, refresh)) * 1_000
    lines = iter(records)
    for line in lines:
        if not line.startswith("INTERVAL "):
            continue
        _, phase, start, end = line.split()
        reason = next(lines, "").split()
        submission = next(lines, "").split()
        if (len(reason) != 6 or reason[:3] != ["REASON", phase, start] or
                len(submission) != 9 or submission[:3] != ["SUBMISSION", phase, reason[3]]):
            raise ValueError("Unmatched command timestamps")
        arrival, deadline, wake, submitted = map(int, submission[3:7])
        if phase == "gpuScan" and reason[4] == "joined":
            if not (0 < arrival < deadline == wake <= submitted and deadline - arrival <= budget_ns):
                raise ValueError("Capture joined an invalid release timer")
        yield phase, round(float(start) * 1e9), round(float(end) * 1e9), arrival


def measure(host, panel, metrics=None):
    start, stop = motion_window(panel, metrics)
    latencies = []
    long_commands = 0
    for phase, begin, end, arrival in commands(host):
        if not start <= begin < stop:
            continue
        if end <= begin or arrival > begin:
            raise ValueError("Invalid GPU interval")
        if end - begin > 200_000:
            long_commands += 1
        # Writes repeat the scan's arrival. Timers have no incoming frame.
        if phase == "gpuScan" and arrival:
            latencies.append(end - arrival)
    if len(latencies) < 20:
        raise ValueError("Too few captured frames to measure p95")
    latencies.sort()
    p95 = latencies[(95 * len(latencies) - 1) // 100]
    return p95 / 1_000, long_commands


def check(folder, max_us, max_long):
    metrics = folder / "metrics"
    latency, count = measure((folder / "host.log").read_text(), (folder / "panel.log").read_text(),
                             metrics.read_text() if metrics.exists() else None)
    passed = latency <= max_us and count <= max_long
    status = "PASS" if passed else "FAIL"
    print(f"{status} {folder}  arrival to GPU end p95 {latency:.3f} µs  commands >200 µs {count}")
    return passed


if __name__ == "__main__":
    if len(sys.argv) < 4:
        sys.exit("Usage: python3 Tools/check-motion.py MAX_P95_US MAX_LONG RUN_DIR [RUN_DIR ...]")
    try:
        results = [check(Path(path), float(sys.argv[1]), int(sys.argv[2])) for path in sys.argv[3:]]
    except (OSError, ValueError) as error:
        sys.exit(str(error))
    sys.exit(0 if all(results) else 1)
