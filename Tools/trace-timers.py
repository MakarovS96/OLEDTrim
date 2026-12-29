"""Join settle callbacks and invalidations to the scans they actually started."""

import csv
import sys
from pathlib import Path


def records(log):
    lines = log.splitlines()
    if "TIMER_LOST 0" not in lines or not lines[-1].startswith("DONE pid="):
        raise ValueError("A complete OLEDTRIM_TIMER_TRACE=1 run without dropped events is required")
    scans = {}
    for index, line in enumerate(lines):
        if not line.startswith("INTERVAL gpuScan "):
            continue
        _, _, start, end = line.split()
        _, phase, when, number, trigger, mode = lines[index + 1].split()
        submission = lines[index + 2].split()
        if (phase, when) != ("gpuScan", start) or submission[:3] != ["SUBMISSION", phase, number]:
            raise ValueError("Unmatched GPU interval")
        scans[number] = (trigger, mode, round((float(end) - float(start)) * 1e6, 3))

    arms = {}
    callbacks = {}
    linked = set()
    for line in lines:
        if not line.startswith("TIMER "):
            continue
        _, token, action, time, deadline, number = line.split()
        if action == "arm":
            if token in arms:
                raise ValueError("Duplicate timer ID")
            arms[token] = (time, deadline)
        armed, original = arms[token]
        if action == "callback":
            callbacks[token] = time
            continue
        invoked = ""
        if action == "stale":
            invoked = time
        elif action in ("early", "empty", "busy", "paint"):
            invoked = callbacks.pop(token)
        trigger = mode = duration = ""
        if number != "0":
            if action != "paint" or number in linked:
                raise ValueError("Unexpected or duplicate timer pass")
            linked.add(number)
            trigger, mode, duration = scans[number]
        late = round((int(invoked) - int(original)) / 1000, 3) if invoked else ""
        yield (token, action, armed, original, time, deadline, invoked, late,
               number if number != "0" else "", trigger, mode, duration)
    if callbacks or not arms:
        raise ValueError("Timer events incomplete")


if __name__ == "__main__":
    writer = csv.writer(sys.stdout)
    writer.writerow(("id", "action", "armed_ns", "original_ns", "event_ns", "target_ns",
                     "callback_ns", "lateness_us", "pass_id", "trigger", "mode", "gpu_scan_us"))
    writer.writerows(records(Path(sys.argv[1]).read_text()))
