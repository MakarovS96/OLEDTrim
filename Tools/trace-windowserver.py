"""Match steady Metal intervals to sampled WindowServer submissions, in host time."""

import csv
import re
import runpy
import sys
from bisect import bisect_left, bisect_right
from pathlib import Path

tools = Path(__file__).resolve().parent
motion_window = runpy.run_path(str(tools / "check-motion.py"))["motion_window"]
stage_rows = runpy.run_path(str(tools / "trace-stages.py"))["commands"]


def submissions(path, begin, end):
    times = set()
    first = last = None
    with path.open() as stream:
        for sample in csv.DictReader(stream):
            poll = int(sample["poll_ns"])
            if first is None:
                first = poll
            if last is not None and poll < last:
                raise ValueError("Non-monotonic driver samples")
            last = poll
            times.add(int(sample["last_submit_ns"]))
    if first is None or first > begin or last < end or not any(begin <= t < end for t in times):
        raise ValueError(f"Missing WindowServer coverage in {path}")
    return sorted(times)


def intervals(host):
    lines = iter(host.splitlines())
    for line in lines:
        if not line.startswith("INTERVAL "):
            continue
        _, command, start, finish = line.split()
        _, kind, when, number, trigger, mode = next(lines).split()
        tag, phase, index, arrival, due, wake, submit, blocks, ink = next(lines).split()
        if (kind, when, tag, phase, index) != (command, start, "SUBMISSION", command, number):
            raise ValueError("Unpaired command")
        gpu_start, gpu_end = (round(float(t) * 1e9) for t in (start, finish))
        if not 0 < int(submit) <= gpu_start < gpu_end:
            raise ValueError("Invalid command time")
        yield dict(command=command, pass_id=number, trigger=trigger, mode=mode,
                   blocks=blocks, ink=ink, arrival_ns=int(arrival), release_ns=int(due),
                   wake_ns=int(wake), submit_ns=int(submit), start_ns=gpu_start, end_ns=gpu_end)


def compare(path):
    host = (path / "host.log").read_text()
    if not host.splitlines()[-1].startswith("DONE pid="):
        raise ValueError(f"Incomplete host log in {path}")
    panel = (path / "panel.log").read_text()
    begin, end = motion_window(panel, (path / "metrics").read_text())
    observed = "motionObserver=off" not in panel
    phase = float(re.search(r"requestedPhase=([0-9.]+)", panel)[1])
    times = submissions(path / "wstrace.csv", begin, end)
    stages = {}
    if "GPU_CLOCK " in host:
        stages = {(r["phase"], r["pass_id"]): r for r in stage_rows(host)}
    for row in intervals(host):
        start, finish = row["start_ns"], row["end_ns"]
        if not begin <= start < end:
            continue
        # The window preceding start has fixed length, independent of command
        # duration. An in-command match is biased toward longer intervals.
        i = bisect_right(times, start)
        j = bisect_left(times, finish)
        result = dict(run=path.parent.name, build=path.name, observer=int(observed),
                      phase=phase, **row, gpu_us=(finish - start) / 1000,
                      queue_us=(start - row["submit_ns"]) / 1000,
                      prior_ws_us=(start - times[i - 1]) / 1000 if i else "",
                      next_ws_us=(times[i] - start) / 1000 if i < len(times) else "",
                      ws_submits_inside=j - i)
        if stages:
            stage = stages[row["command"], row["pass_id"]]
            result.update({k: v for k, v in stage.items() if k.endswith("_us") and k != "command_us"})
        yield result


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("Usage: python3 Tools/trace-windowserver.py RUN_DIR [...]")
    rows = [row for path in sys.argv[1:] for row in compare(Path(path))]
    if not rows:
        sys.exit("No commands in the sampled motion interval")
    writer = csv.DictWriter(sys.stdout, fieldnames=list(dict.fromkeys(k for row in rows for k in row)))
    writer.writeheader()
    writer.writerows(rows)
