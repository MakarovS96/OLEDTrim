"""Join probe and observer logs on the exact source display timestamp.

Run python3 Tools/trace-edits.py host.log observe.log > edits.csv.
All timestamps use the host uptime clock. A display timestamp can be ahead
of its callback. It does not measure the physical panel response.
"""
import csv
import sys
from collections import defaultdict
from pathlib import Path


def publications(host):
    passes = defaultdict(dict)
    frames = defaultdict(list)
    for line in host.splitlines():
        fields = line.split()
        if not fields:
            continue
        if fields[0] == "FRAME":
            _, number, display = fields
            if int(display):
                frames[int(display)].append(number)
        elif fields[0] == "PRESENT":
            _, number, queued, began, returned = fields
            passes[number].update(pass_id=number, queued=int(queued),
                                  main=int(began), commit_return=int(returned))
        elif fields[0] == "INTERVAL":
            _, command, start, end = fields
        elif fields[0] == "SUBMISSION":
            _, name, number, arrival, _, _, submitted, _, _ = fields
            if name != command:
                raise ValueError("Inconsistent GPU event order")
            phase = "scan" if name == "gpuScan" else "write"
            row = passes[number]
            row["arrival"] = int(arrival)
            row[phase + "_submit"] = int(submitted)
            row[phase + "_start"] = round(float(start) * 1e9)
            row[phase + "_end"] = round(float(end) * 1e9)

    result = {}
    for stamp, ids in frames.items():
        matched = [passes[key] for key in ids if "commit_return" in passes[key]]
        if len(matched) == 1:
            result[stamp] = matched[0]
    return result


def edits(host, observer):
    if not observer.strip().endswith("PASS"):
        raise ValueError("Incomplete observer run")
    frames = publications(host)
    columns = ("edit", "request", "raw_display", "raw_callback", "clear_display",
               "clear_callback", "ready_display", "ready_callback")
    for line in observer.splitlines():
        if not line.startswith("EDIT "):
            continue
        row = dict(zip(columns, map(int, line.split()[1:])))
        row.update(frames.get(row["raw_display"], {}))
        yield row


if __name__ == "__main__":
    host_log, observer_log = map(Path, sys.argv[1:])
    rows = list(edits(host_log.read_text(), observer_log.read_text()))
    if not rows:
        raise SystemExit("No edits found")
    writer = csv.DictWriter(sys.stdout, fieldnames=dict.fromkeys(k for row in rows for k in row))
    writer.writeheader()
    writer.writerows(rows)
