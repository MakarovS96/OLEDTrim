"""Export capture decisions and the scan that consumed each retained frame."""

import csv
import sys
from pathlib import Path


def captures(log):
    lines = log.splitlines()
    if not lines or not lines[-1].startswith("DONE pid="):
        raise ValueError("The comparison host did not finish")
    if [s for s in lines if s.startswith("VIDEO_LOST ")] != ["VIDEO_LOST 0"]:
        raise ValueError("Missing or truncated video trace. Set OLEDTRIM_VIDEO_TRACE=1.")
    rows = {}
    scans = {}
    accepted = {}
    for line in lines:
        if line.startswith("VIDEO "):
            _, reason, *values = line.split()
            event, arrival, replaced, display, target, period = map(int, values)
            # An early acceptance annotates a capture. It may come
            # before its scan decision or after the previous pass drains.
            if reason == "accept":
                if not arrival or arrival in accepted:
                    raise ValueError("Missing or duplicated early video decision")
                accepted[arrival] = (event, target, period)
                continue
            if reason in ("paint", "wake"):
                if arrival:
                    rows[arrival][reason + "_ns"] = event
                continue
            if not arrival or event < arrival or arrival in rows:
                raise ValueError("Invalid capture timestamp")
            first = arrival
            if replaced:
                previous = rows[replaced]
                previous["replaced_by_ns"] = arrival
                first = previous["first_ns"]
            rows[arrival] = dict(decision=reason, arrival_ns=arrival, first_ns=first,
                                 decision_ns=event, display_ns=display, target_ns=target,
                                 period_us=period, replaces_ns=replaced)
        elif line.startswith("INTERVAL gpuScan "):
            _, _, start, end = line.split()
            begin_ns, end_ns = round(float(start) * 1e9), round(float(end) * 1e9)
        elif line.startswith("REASON gpuScan "):
            _, _, _, number, trigger, mode = line.split()
            scans[number] = dict(pass_id=number, trigger=trigger, mode=mode,
                                 gpu_start_ns=begin_ns, gpu_end_ns=end_ns)
        elif line.startswith("SUBMISSION gpuScan "):
            _, _, number, arrival, release, wake, submitted, _, _ = line.split()
            if int(arrival):
                row = rows[int(arrival)]
                if "paint_ns" not in row or "replaced_by_ns" in row:
                    raise ValueError("Scan used a missing or superseded capture")
                row.update(scans[number], release_ns=release, wake_target_ns=wake,
                           submitted_ns=submitted)
                row["retained_us"] = (end_ns - int(arrival)) / 1000
                row["pending_us"] = (end_ns - row["first_ns"]) / 1000
    for arrival, (event, target, period) in accepted.items():
        rows[arrival].update(accepted_ns=event, previous_target_ns=target, prediction_us=period)
    for row in rows.values():
        if "submitted_ns" not in row:
            continue
        submitted = int(row["submitted_ns"])
        row["arrival_to_submit_us"] = (submitted - row["arrival_ns"]) / 1000
        row["queue_us"] = (row["gpu_start_ns"] - submitted) / 1000
        row["scan_us"] = (row["gpu_end_ns"] - row["gpu_start_ns"]) / 1000
        if "wake_ns" in row and int(row["wake_target_ns"]):
            row["wake_late_us"] = (row["wake_ns"] - int(row["wake_target_ns"])) / 1000
    if not rows:
        raise ValueError("Trace contains no capture decisions")
    return rows.values()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 Tools/trace-video.py HOST_LOG")
    rows = captures(Path(sys.argv[1]).read_text())
    fields = ("decision arrival_ns first_ns decision_ns display_ns target_ns period_us "
              "replaces_ns replaced_by_ns wake_ns paint_ns pass_id trigger mode release_ns "
              "wake_target_ns submitted_ns gpu_start_ns gpu_end_ns retained_us pending_us "
              "accepted_ns previous_target_ns prediction_us arrival_to_submit_us "
              "queue_us scan_us wake_late_us")
    writer = csv.DictWriter(sys.stdout, fieldnames=fields.split())
    writer.writeheader()
    writer.writerows(rows)
