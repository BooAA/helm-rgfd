#!/usr/bin/env python3
"""Responsiveness benchmark: helm-rgfd vs helm-do-grep-ag (and the rejected
two-async-source prototype) on the same large tree.

  bench.py --root TREE [--runs 5] [--json out.json] [--variants a,b,c]

Variants run interleaved (A B C A B C ...) so that drift affects all equally.
For each pattern and typing speed it reports the median over runs of: p95 and
max timer lateness, p95 and max input lag, and time to first results per
source.  Run it on an otherwise idle machine.
"""

import argparse
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import drive  # noqa: E402
import measure  # noqa: E402

VARIANTS = {
    "helm-rgfd": dict(command="helm-rgfd", load=[],
                      eval=["(require 'helm-rgfd)"]),
    "helm-do-grep-ag": dict(command="helm-do-grep-ag", load=[],
                            eval=["(progn (require 'helm-files) (require 'helm-grep))"]),
    "two-async-proto": dict(command="proto-two-async",
                            load=[os.path.join(REPO, "test", "investigation",
                                               "proto-two-async.el")],
                            eval=[]),
}

CASES = [
    # (pattern, seconds between keys)
    ("render", 0.08),      # many content and file matches; caps are hit
    ("render", 0.20),      # slow typing: a search per keystroke
    ("uniqtok_1999", 0.08),  # rare content match: rg walks the whole tree
    ("kilo_token", 0.08),  # many file name matches, no content match
]


def cpu_busy(seconds):
    def read():
        with open("/proc/stat") as f:
            v = [int(x) for x in f.readline().split()[1:]]
        idle = v[3] + v[4]
        return sum(v), idle
    t0, i0 = read()
    time.sleep(seconds)
    t1, i1 = read()
    return 100.0 * (1 - (i1 - i0) / max(1, t1 - t0))


class Args:
    pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--settle", type=float, default=3.0)
    ap.add_argument("--variants", default="helm-rgfd,helm-do-grep-ag,two-async-proto")
    ap.add_argument("--json")
    ap.add_argument("--max-busy", type=float, default=15.0)
    opts = ap.parse_args()
    variants = opts.variants.split(",")

    busy = cpu_busy(10)
    print("cpu busy before: %.1f%%" % busy, flush=True)
    if busy > opts.max_busy:
        sys.exit("machine is not idle (%.1f%% busy); not measuring" % busy)

    results = {"cpu_busy_before": busy, "cases": []}
    for pattern, delay in CASES:
        per = {v: [] for v in variants}
        idle_checks = []
        for run in range(opts.runs):
            for v in variants:
                idle_checks.append(cpu_busy(1.0))
                a = Args()
                a.root = opts.root
                a.command = VARIANTS[v]["command"]
                a.load = VARIANTS[v]["load"]
                a.eval = VARIANTS[v]["eval"]
                a.pattern = pattern
                a.delay = delay
                a.settle = opts.settle
                r = measure.run_once(a, run)
                per[v].append(r)
                print(v, pattern, delay, json.dumps(r), flush=True)
        case = {"pattern": pattern, "delay": delay,
                "idle_busy_max": max(idle_checks), "variants": {}}
        for v in variants:
            rs = per[v]
            med = lambda k: drive.percentile([r[k] for r in rs], 50)
            srcs = sorted({s for r in rs for s in r["first_ms"]})
            first = {s: drive.percentile([r["first_ms"][s] for r in rs
                                          if s in r["first_ms"]], 50)
                     for s in srcs}
            case["variants"][v] = {
                "timer_p95_ms": med("timer_p95_ms"),
                "timer_max_ms": med("timer_max_ms"),
                "timer_max_ms_worst": max(r["timer_max_ms"] for r in rs),
                "input_p95_ms": med("input_p95_ms"),
                "input_max_ms": med("input_max_ms"),
                "first_ms": first,
                "sections": rs[-1]["sections"],
                "leftover_children": sum(len(r["children"]) for r in rs),
                "runs": rs,
            }
        results["cases"].append(case)
        print("CASE", json.dumps({k: v for k, v in case.items() if k != "variants"}),
              json.dumps({v: {k: x for k, x in d.items() if k != "runs"}
                          for v, d in case["variants"].items()}), flush=True)
    if opts.json:
        with open(opts.json, "w") as f:
            json.dump(results, f, indent=1)


if __name__ == "__main__":
    main()
