"""Compares `zig build bench-cpu` results of a base and a changed build.

    python3 tools/bench_compare.py --base base-*.json --head head-*.json [--summary out.md]

Each JSON file is one `bench_cpu --json=` run; the values of every file of a side are
pooled. Prints a Markdown table (also appended to --summary, such as
$GITHUB_STEP_SUMMARY) and, for each measurement that got clearly worse, a GitHub
warning annotation. Clearly worse: the median is over THRESHOLD slower and the two
sides' ranges don't overlap, since CI runners are noisy. Never fails: always exits 0
unless the files can't be read.
"""

import argparse
import json
import statistics
import sys

THRESHOLD = 0.15


def load(paths):
    """Name -> (unit, values), in the order the first file lists them."""
    pooled = {}
    for path in paths:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        for metric in data["metrics"]:
            unit, values = pooled.setdefault(metric["name"], (metric["unit"], []))
            values.extend(metric["values"])
    return pooled


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", nargs="+", required=True)
    parser.add_argument("--head", nargs="+", required=True)
    parser.add_argument("--summary")
    args = parser.parse_args()

    base = load(args.base)
    head = load(args.head)
    lines = [
        "### CPU benchmark (`zig build bench-cpu`)",
        "",
        "Lower is better. Median of each side's runs, with their range. "
        f"Flagged when over {THRESHOLD:.0%} slower and the ranges don't overlap; "
        "the measurements with workers are the noisiest.",
        "",
        "| Measurement | Base | This change | Change | |",
        "| --- | --- | --- | --- | --- |",
    ]
    warnings = []
    for name, (unit, head_values) in head.items():
        if name not in base:
            lines.append(f"| {name} | (new) | {statistics.median(head_values):.2f} {unit} | | |")
            continue
        base_values = base[name][1]
        b = statistics.median(base_values)
        h = statistics.median(head_values)
        change = (h - b) / b if b > 0 else 0.0
        worse = change > THRESHOLD and min(head_values) > max(base_values)
        better = change < -THRESHOLD and max(head_values) < min(base_values)
        mark = "slower" if worse else "faster" if better else ""
        lines.append(
            f"| {name} | {b:.2f} {unit} ({min(base_values):.2f}–{max(base_values):.2f}) "
            f"| {h:.2f} {unit} ({min(head_values):.2f}–{max(head_values):.2f}) "
            f"| {change:+.1%} | {mark} |"
        )
        if worse:
            warnings.append(f"{name}: {b:.2f} -> {h:.2f} {unit} ({change:+.1%})")
    for name in base:
        if name not in head:
            lines.append(f"| {name} | {statistics.median(base[name][1]):.2f} | (gone) | | |")

    text = "\n".join(lines) + "\n"
    print(text)
    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as f:
            f.write(text)
    for warning in warnings:
        print(f"::warning title=CPU benchmark slower::{warning}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
