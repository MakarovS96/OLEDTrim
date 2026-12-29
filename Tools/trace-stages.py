"""Export timestamps from a comparison host. See Tools/Comparison.md."""
import csv
import sys
from pathlib import Path


def commands(log):
    clocks = []
    passes = {}
    for line in log.splitlines():
        fields = line.split()
        if not fields:
            continue
        tag = fields[0]
        if tag == "GPU_CLOCK":
            clocks.append(tuple(map(int, fields[1:])))
        elif tag == "PIPELINE":
            _, number, phase, variant = fields
            passes[number, phase] = dict(variant=variant, stages={})
        elif tag == "STAGE":
            _, number, phase, stage, start, end = fields
            passes[number, phase]["stages"][stage] = (int(start), int(end))
        elif tag == "INTERVAL":
            _, phase, start, end = fields
        elif tag == "REASON":
            _, kind, when, number, trigger, mode = fields
            if (kind, when) != (phase, start):
                raise ValueError("Mismatched Metal interval")
            if (number, phase) in passes:
                passes[number, phase].update(start_s=start, end_s=end, mode=mode, trigger=trigger)
        elif tag == "SUBMISSION":
            _, phase, number, *_, blocks, ink = fields
            if (number, phase) in passes:
                passes[number, phase].update(blocks=blocks, ink=ink)

    if not passes:
        raise ValueError("No pipeline records. Enable an optional Metal probe.")
    if clocks:
        cpu, gpu = clocks[0]
        last_cpu, last_gpu = clocks[-1]
        if last_cpu <= cpu or last_gpu <= gpu:
            raise ValueError("Missing or invalid GPU clock calibration")
        ns_per_tick = (last_cpu - cpu) / (last_gpu - gpu)

    for (number, phase), row in passes.items():
        if "end_s" not in row:
            raise ValueError("Missing command intervals. Enable OLEDTRIM_TRACE.")
        stages = row.pop("stages")
        row.update(pass_id=number, phase=phase)
        row["command_us"] = round((float(row["end_s"]) - float(row["start_s"])) * 1e6, 3)
        previous = None
        for name, (start, end) in stages.items():
            if not clocks or not 0 < start <= end:
                raise ValueError(f"Missing GPU timestamps for pass {number}, stage {name}")
            if previous is not None:
                # Signed because encoder intervals can overlap.
                row["gap_before_" + name + "_us"] = round((start - previous) * ns_per_tick / 1000, 3)
            row[name + "_us"] = round((end - start) * ns_per_tick / 1000, 3)
            previous = end
        yield row


if __name__ == "__main__":
    rows = list(commands(Path(sys.argv[1]).read_text()))
    fields = ["pass_id", "phase", "mode", "trigger", "variant", "blocks", "ink",
              "start_s", "end_s", "command_us"]
    stages = sorted({key for row in rows for key in row} - set(fields))
    writer = csv.DictWriter(sys.stdout, fieldnames=fields + stages)
    writer.writeheader()
    writer.writerows(rows)
