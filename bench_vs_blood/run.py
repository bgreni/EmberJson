#!/usr/bin/env python3
"""Times ember.mojo against blood/main.blood and prints a table.

    run.py [--rounds N] [--json OUT] [--only WORKLOAD,..] NAME=BINARY ...

The first binary is the baseline that ratios divide by. Every round runs each
binary once per workload, in rotating order, pinned to one core. A process's
score is the median of its trials after warm-up; the table gives the median
over rounds, and ratios carry a 95% bootstrap interval over paired rounds.
A workload whose digests differ between binaries is an error.

An "@VAR=VALUE" suffix on a binary sets an environment variable for it:
    blood_sysalloc=./blood_v3@BLOOD_RT_NOCACHE=1
"""

import argparse
import json
import os
import random
import statistics as stats
import subprocess
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(HERE, "..", "bench_data")
CPU = max(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else 0


def make_lines(docs, path):
    with open(path, "w") as f:
        for d in docs:
            f.write(json.dumps(d, ensure_ascii=False, separators=(",", ":")))
            f.write("\n")


def workloads(tmp):
    tw, users = f"{DATA}/data/twitter.json", f"{DATA}/users_1k.json"
    make_lines(json.load(open(tw))["statuses"], f"{tmp}/status.jsonl")
    make_lines(json.load(open(users)), f"{tmp}/user.jsonl")
    d = f"{DATA}/data"
    # label: (harness workload, file, mode)
    return {
        "twitter": ("twitter", tw, "doc"),
        "twitter_partial": ("twitter_partial", tw, "doc"),
        "citm": ("citm", f"{d}/citm_catalog.json", "doc"),
        "citm_minify": ("citm", f"{d}/citm_catalog_minify.json", "doc"),
        "canada": ("canada", f"{d}/canada.json", "doc"),
        "canada_tuple": ("canada_tuple", f"{d}/canada.json", "doc"),
        "users_1k": ("users", users, "doc"),
        "status_batch": ("status", f"{tmp}/status.jsonl", "lines"),
        "user_batch": ("user", f"{tmp}/user.jsonl", "lines"),
    }


def run(binary, wl, trials):
    path, *env = binary.split("@")
    cmd = [path, wl[0], wl[1], wl[2], str(trials)]
    if hasattr(os, "sched_setaffinity"):
        cmd = ["taskset", "-c", str(CPU)] + cmd
    env = dict(os.environ, **dict(e.split("=", 1) for e in env))
    out = subprocess.run(
        cmd, env=env, check=True, capture_output=True, text=True
    ).stdout.split("\n")
    rows = [tuple(map(int, l.split())) for l in out[1:] if l]
    assert len(rows) == trials, (cmd, len(rows))
    return out[0], rows


def ci(xs, ys):
    """Median of paired ratios x/y, with a 95% bootstrap interval."""
    r = [x / y for x, y in zip(xs, ys)]
    rng = random.Random(0)
    b = sorted(
        stats.median(rng.choices(r, k=len(r))) for _ in range(2000)
    )
    return stats.median(r), b[50], b[-51]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rounds", type=int, default=10)
    ap.add_argument("--ms", type=float, default=120, help="per process")
    ap.add_argument("--json")
    ap.add_argument("--only")
    ap.add_argument("bins", nargs="+")
    a = ap.parse_args()
    bins = dict(b.split("=", 1) for b in a.bins)
    names = list(bins)
    res = {}
    with tempfile.TemporaryDirectory() as tmp:
        wls = workloads(tmp)
        if a.only:
            wls = {k: wls[k] for k in a.only.split(",")}
        trials = {}
        for w, wl in wls.items():
            digests = set()
            for n in names:
                d, rows = run(bins[n], wl, 5)
                digests.add(d)
                per = stats.median(r[1] for r in rows)
                trials[w, n] = max(12, int(a.ms * 1e6 / per))
            assert len(digests) == 1, f"{w}: decoded data differs {digests}"
        for i in range(a.rounds):
            order = names[i % len(names) :] + names[: i % len(names)]
            for w, wl in wls.items():
                for n in order:
                    t = trials[w, n]
                    rows = run(bins[n], wl, t + t // 5)[1][t // 5 :]
                    r = res.setdefault(w, {}).setdefault(
                        n, {"parse": [], "total": [], "min": []}
                    )
                    r["parse"].append(stats.median(x[0] for x in rows))
                    r["total"].append(stats.median(x[1] for x in rows))
                    r["min"].append(min(x[1] for x in rows))
        sizes = {w: os.path.getsize(wl[1]) for w, wl in wls.items()}

    base = names[0]
    for key, what in (
        ("total", "parse + free the result"),
        ("parse", "parse only"),
    ):
        print(f"\n{what}: us (MB/s); speed of {base} relative to each")
        print("| workload | " + " | ".join(names), end=" |")
        print("".join(f" vs {n} |" for n in names[1:]))
        print("|---" * (2 * len(names)) + "|")
        geo = {n: [] for n in names[1:]}
        for w, r in res.items():
            if key == "parse" and w.endswith("_batch"):
                continue
            cells = [w]
            for n in names:
                t = stats.median(r[n][key])
                cells.append(f"{t / 1e3:.0f} ({sizes[w] / t * 1e3:.0f})")
            for n in names[1:]:
                m, lo, hi = ci(r[n][key], r[base][key])
                geo[n].append(m)
                cells.append(f"{m:.2f}x [{lo:.2f}, {hi:.2f}]")
            print("| " + " | ".join(cells) + " |")
        g = [f"{stats.geometric_mean(geo[n]):.2f}x" for n in names[1:]]
        print("| geomean |" + " |" * len(names) + " " + " | ".join(g) + " |")
    if a.json:
        json.dump({"sizes": sizes, "results": res}, open(a.json, "w"))


if __name__ == "__main__":
    main()
