#!/usr/bin/env python3
"""Split E2E test files across test Macs by measured run time.

  e2e-shard.py pick <i>/<n> <durations.tsv> <file>...
      Print the files shard i of n runs, one per line, in the given order.
  e2e-shard.py update <durations.tsv> <log>...
      Fold the runner's `TIME <seconds> <file>` lines into durations.tsv.

Every Mac computes the same split on its own, so `pick` must be
deterministic: it depends only on the durations file and the file list,
both of which come from the commit under test. Files are assigned longest
first to the shard with the least time so far (ties go to the lower
shard). A file with no measurement counts as the median of the measured
ones.
"""

import statistics
import sys
from pathlib import Path


def read_durations(path: Path) -> dict:
    durations = {}
    if not path.exists():
        return durations
    for line in path.read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        seconds, name = line.split("\t", 1)
        durations[name.strip()] = float(seconds)
    return durations


def pick(spec: str, durations_path: Path, files: list) -> None:
    i, n = (int(x) for x in spec.split("/", 1))
    durations = read_durations(durations_path)
    known = [durations[f] for f in files if f in durations]
    default = statistics.median(known) if known else 1.0
    loads = [0.0] * n
    owner = {}
    for f in sorted(files, key=lambda f: (-durations.get(f, default), f)):
        shard = min(range(n), key=lambda s: (loads[s], s))
        loads[shard] += durations.get(f, default)
        owner[f] = shard
    for f in files:
        if owner[f] == i - 1:
            print(f)
    print(f"estimated {loads[i - 1]:.0f}s of {sum(loads):.0f}s", file=sys.stderr)


def update(durations_path: Path, logs: list) -> None:
    durations = read_durations(durations_path)
    seen = 0
    for log in logs:
        for line in Path(log).read_text(errors="replace").splitlines():
            parts = line.split()
            # The remote run log prefixes nothing; a log saved through a
            # timestamping filter puts the stamp first.
            if "TIME" not in parts:
                continue
            k = parts.index("TIME")
            if len(parts) < k + 3:
                continue
            durations[parts[k + 2]] = float(parts[k + 1])
            seen += 1
    lines = ["# seconds\tfile — measured by scripts/run-tests-v2.sh; refresh with e2e-shard.py update"]
    lines += [f"{durations[f]:.0f}\t{f}" for f in sorted(durations)]
    # Write beside it and rename, so an update cut short leaves the old file
    # whole instead of a partial one that every Mac would split by.
    tmp = durations_path.with_name(durations_path.name + ".tmp")
    tmp.write_text("\n".join(lines) + "\n")
    tmp.replace(durations_path)
    print(f"updated {seen} measurements; {len(durations)} files in {durations_path}")


def main(argv: list) -> int:
    if len(argv) >= 3 and argv[0] == "pick":
        pick(argv[1], Path(argv[2]), argv[3:])
        return 0
    if len(argv) >= 3 and argv[0] == "update":
        update(Path(argv[1]), argv[2:])
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
