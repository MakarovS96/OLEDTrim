"""Verify paired scan inputs before exporting CPU, GPU and encoder timing."""
import csv
import sys
from pathlib import Path


def read_run(path, counters):
    clocks, frames, stages = [], [], {}
    for line in path.read_text().splitlines():
        fields = line.split()
        if line.startswith("GPU_CLOCK "):
            clocks.append(tuple(map(int, fields[1:])))
        elif line.startswith("STAGE "):
            _, number, phase, stage, start, end = fields
            if phase != "gpuScan" or not 0 < int(start) <= int(end):
                raise ValueError(f"Invalid stage in {path}")
            stages.setdefault(int(number), []).append((stage, int(start), int(end)))
        elif line.startswith("RESULT "):
            frames.append(fields[1:])
    if len(frames) != 324 or len(clocks) != 2 * counters or len(stages) != 324 * counters:
        raise ValueError(f"Incomplete run or incorrect counter mode in {path}")
    if counters:
        (cpu0, gpu0), (cpu1, gpu1) = clocks
        if cpu1 <= cpu0 or gpu1 <= gpu0:
            raise ValueError("Invalid GPU clock")
        us_per_tick = (cpu1 - cpu0) / (gpu1 - gpu0) / 1000

    for index, fields in enumerate(frames):
        number, offset, x, tick, blocks, due, arrival, submit = map(int, fields[:8])
        start, end = (round(float(value) * 1e9) for value in fields[8:])
        if number != index or not arrival <= submit <= start < end:
            raise ValueError(f"Invalid frame or command times in {path} at {index}")
        prepare = gap = ""
        if counters:
            encoders = stages[index]
            gap = sum(b[1] - a[2] for a, b in zip(encoders, encoders[1:])) * us_per_tick
            for stage, a, b in encoders:
                if stage == "prepareScan":
                    prepare = (b - a) * us_per_tick
            if blocks == 200 and prepare == "":
                raise ValueError("Missing prepareScan timestamp")
        key = number, offset, x, tick, blocks
        values = ((arrival - due) / 1000, (submit - arrival) / 1000, (start - submit) / 1000,
                  (end - start) / 1000, (end - arrival) / 1000, prepare, gap)
        yield key, [round(v, 3) if v != "" else "" for v in values]


def paired(folder):
    reference = None
    for run, mode in enumerate((0, 1, 1, 0), 1):
        path = folder / f"replay-{run}-{mode}.log"
        frames = list(read_run(path, mode))
        inputs = [key for key, _ in frames]
        if reference is not None and inputs != reference:
            raise ValueError(f"Frame sequence or block coverage changed in {path}")
        reference = inputs
        for key, values in frames:
            yield (run, mode, *key, *values)


if __name__ == "__main__":
    rows = list(paired(Path(sys.argv[1])))
    writer = csv.writer(sys.stdout)
    writer.writerow(("run", "counters", "frame", "offset_us", "x", "tick_us", "blocks",
                     "arrival_jitter_us", "arrival_to_submit_us", "submit_to_gpu_us", "gpu_us",
                     "arrival_to_end_us", "prepareScan_us", "encoder_gaps_us"))
    writer.writerows(rows)
