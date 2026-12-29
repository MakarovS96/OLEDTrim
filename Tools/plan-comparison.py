"""Paired motion trials. Keep stage and video instrumentation in separate runs."""
from pathlib import Path

variants = ["skip", "adaptive"]
offsets = {"A": "0", "Q": "0.25", "B": "0.5", "T": "0.75"}
# For each speed and observer state, balance which variant runs first.
# Reverse phase order on the second speed to spread out time-of-run effects.
scenes = ["30A", "60NoT", "30NoA", "60B", "30NoQ", "60NoB",
          "A", "60NoQ", "30NoB", "60A", "30NoT", "60NoA", "30B"]
plan = {}
first = {}
for trial in scenes:
    group = trial[:-1]
    index = first.get(group, int(group.startswith("60")))
    first[group] = 1 - index
    for mode in (variants[index], variants[1-index]):
        phase = offsets[trial[-1]]
        observer = "off" if "No" in trial else "on"
        plan[trial + mode] = (trial, mode, phase, observer)


def validate():
    expected = {"A"}
    for speed in ("30", "60"):
        expected.update(speed + p for p in "AB")
        expected.update(speed + "No" + p for p in offsets)
    assert set(scenes) == expected and len(plan) == 2 * len(expected)
    for group in ("30", "60", "30No", "60No"):
        starts = [mode for trial, mode, _, _ in list(plan.values())[::2] if trial[:-1] == group]
        assert starts.count(variants[0]) == starts.count(variants[1])


if __name__ == "__main__":
    validate()
    for name, config in plan.items():
        print(name, *config)
