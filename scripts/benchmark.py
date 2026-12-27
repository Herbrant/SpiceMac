#!/usr/bin/env python3
"""Compares the speed and the memory of two versions of the client on the same recordings.

usage: scripts/benchmark.py [--runs 10] [--rounds 3] [--all] base new recording...

`base` and `new` are commits, or `.` for the working copy. Each version runs in a new process, in turn
with the other, so that heat and other programs weigh on both. For each measure it prints the medians
and the change, with an interval of confidence of 95%. `micro` in place of a recording measures the
parts of the client that a recording does not show.

A change is an improvement (+) or a regression (-) when the interval does not contain zero and the
median moves enough. Times that pass and times of the GPU also depend on what else the Mac is doing:
trust them only if nobody is using it. Instructions, CPU time and memory hardly do.
"""
import argparse, json, os, random, statistics, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACKAGE = "Packages/SpiceMacKit"
CACHE = ROOT / PACKAGE / ".build/compare"
# What a change must reach to count, and what the others cannot lose.
IMPROVEMENT, REGRESSION = 0.10, 0.03
MEGABYTES = 8
# It is part of the memory of the images and of the footprint, which have their own lines.
DETAILS = ("images_idle_MB",)
# The memory of an idle session takes some seconds, and hardly changes from a run to another.
IDLE_RUNS = 4
SENSITIVE = ("wall", "gpu_ms", "batch", "after_idle")


def run(*command, **options):
    return subprocess.run(command, check=True, text=True, stdout=subprocess.PIPE, **options).stdout


def build(version):
    """The Benchmark tool of a version."""
    if version == ".":
        directory = ROOT
    else:
        commit = run("git", "rev-parse", "--verify", version + "^{commit}", cwd=ROOT).strip()
        # Commits with the same sources share the tool.
        directory = CACHE / run("git", "rev-parse", f"{commit}:{PACKAGE}/Sources", cwd=ROOT).strip()
        if not directory.exists():
            run("git", "worktree", "add", "--detach", str(directory), commit, cwd=ROOT)
    package = directory / PACKAGE
    subprocess.run(
        ["nice", "swift", "build", "-c", "release", "--product", "Benchmark", "-j", "4"], check=True, cwd=package,
        stdout=subprocess.DEVNULL)
    return package / ".build/out/Products/Release/Benchmark"


def interval(base, new):
    """The change of the median, by drawing the samples again many times."""
    source = random.Random(1)
    changes = sorted(
        statistics.median(source.choices(new, k=len(new))) - statistics.median(source.choices(base, k=len(base)))
        for _ in range(2000))
    return changes[50], changes[1949]


def compare(name, base, new, show_all):
    a, b = statistics.median(base), statistics.median(new)
    low, high = interval(base, new)
    scale = a if a else 1
    change = (b - a) / scale
    certain = low > 0 or high < 0
    large = abs(change) >= IMPROVEMENT or name.endswith("_MB") and abs(b - a) >= MEGABYTES
    mark = " "
    if certain and change < 0 and large:
        mark = "+"
    elif certain and change > REGRESSION and name not in DETAILS:
        mark = "-"
    if mark == " " and not show_all:
        return
    note = " (needs a quiet Mac)" if name.startswith(SENSITIVE) else ""
    print(f"| {mark} | {name}{note} | {a:.3f} | {b:.3f} | {change:+.1%} | {low / scale:+.1%} … {high / scale:+.1%} |")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--runs", type=int, default=10)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--all", action="store_true", help="also show what did not change")
    parser.add_argument("base")
    parser.add_argument("new")
    parser.add_argument("recordings", nargs="+")
    options = parser.parse_args()
    tools = [build(options.base), build(options.new)]
    failed = False
    for recording in options.recordings:
        print(f"\n### {Path(recording).name}, load {os.getloadavg()[0]:.1f}\n", flush=True)
        if recording == "micro":
            command = ["micro", "json"]
        else:
            command = ["replay", recording, str(options.rounds), "json"]
            hashes = [run(str(tool), "hash", recording).strip() for tool in tools]
            if hashes[0] != hashes[1]:
                print(f"**The pictures differ: {hashes[0]}, {hashes[1]}**\n")
                failed = True
        samples = [[], []]
        for index in range(options.runs):
            for side in (0, 1) if index % 2 == 0 else (1, 0):
                extra = ["quick"] if recording != "micro" and index >= IDLE_RUNS else []
                samples[side].append(json.loads(run(str(tools[side]), *command, *extra)))
        print("| | Measure | Base | New | Change | 95% |\n|---|---|---|---|---|---|")
        for name in sorted(samples[0][0].keys() & samples[1][0].keys()):
            compare(name, *([sample[name] for sample in side if name in sample] for side in samples), options.all)
    sys.exit(failed)


if __name__ == "__main__":
    main()
