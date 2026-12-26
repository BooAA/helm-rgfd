#!/usr/bin/env python3
"""Measure responsiveness of a helm command on a large tree.

Example:
  measure.py --root /tmp/tree --load helm-rgfd.el --command helm-rgfd \\
             --pattern render --runs 5

For each run it starts a private session (see drive.py), launches the command,
types PATTERN with real X key events, waits, and reports:
  timer lag   lateness of a 10 ms repeating timer while typing and searching
  input lag   time from sending a key to Emacs running its command
  first       time from Emacs receiving the last key to the first candidate
              of each source being inserted for the final pattern
and the final buffer layout and leftover child processes.
"""

import argparse
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drive  # noqa: E402


def run_once(args, idx):
    evals = list(args.eval or [])
    with drive.Session(args.root, args.command, loads=args.load or [],
                       evals=evals) as s:
        s.launch()
        time.sleep(1.0)
        s.rpc("(probe-reset)")
        t0 = time.time()
        s.type(args.pattern, delay=args.delay)
        time.sleep(args.settle)
        t1 = time.time()
        snap = s.snapshot()
        d = s.dump()
        kids = s.children()
        pres = [c for c in d["commands"] if c[1] == "pre" and c[3] is not None]
        last_key_t = None
        if pres and pres[-1][3] == ord(args.pattern[-1]):
            last_key_t = pres[-1][0]
        lags = drive.timer_lags(d["ticks"], t0, t1)
        il = drive.input_lags(s.typed, d["commands"])
        first = {}
        fresh = {}
        for src, pat, t in d["first-inserts"]:
            if pat == args.pattern and src and last_key_t:
                ms = round(1000 * (t - last_key_t), 1)
                if src.startswith("fresh:"):
                    fresh[src[6:]] = ms
                else:
                    first[src] = ms
        # helm-rgfd shows stale results until fresh ones arrive; only
        # count the fresh ones for it.
        first.update(fresh)
        secs = drive.source_sections(snap["lines"])
        res = {
            "run": idx,
            "pattern": snap["pattern"],
            "timer_p50_ms": round(1000 * drive.percentile(lags, 50), 2),
            "timer_p95_ms": round(1000 * drive.percentile(lags, 95), 2),
            "timer_max_ms": round(1000 * max(lags), 1),
            "input_p95_ms": round(1000 * (drive.percentile(il, 95) or 0), 1),
            "input_max_ms": round(1000 * (max(il) if il else 0), 1),
            "keys_matched": len(il),
            "first_ms": first,
            "sections": [(h, len(c)) for h, c in secs],
            "children": kids,
            "gcs": d["gcs"],
        }
        return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--load", action="append")
    ap.add_argument("--eval", action="append")
    ap.add_argument("--command", required=True)
    ap.add_argument("--pattern", default="render")
    ap.add_argument("--delay", type=float, default=0.08)
    ap.add_argument("--settle", type=float, default=3.0)
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--json", help="write all results to this file")
    args = ap.parse_args()
    results = []
    for i in range(args.runs):
        r = run_once(args, i)
        print(json.dumps(r), flush=True)
        results.append(r)
    keys = ["timer_p95_ms", "timer_max_ms", "input_p95_ms", "input_max_ms"]
    summary = {k: drive.percentile([r[k] for r in results], 50) for k in keys}
    print("MEDIAN", json.dumps(summary))
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"args": vars(args), "runs": results, "median": summary}, f,
                      indent=1)


if __name__ == "__main__":
    main()
