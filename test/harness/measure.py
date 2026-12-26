#!/usr/bin/env python3
"""Measure responsiveness of a helm (or other completion) command on a tree.

Example:
  measure.py --root /tmp/tree --eval "(require 'helm-rgfd)" \\
             --command helm-rgfd --pattern render --runs 5

For each run it starts a private session (see drive.py), launches the command,
types PATTERN with real X key events, waits, and reports:
  timer lag   lateness of a 10 ms repeating timer while typing and searching
  input lag   time from sending a key to Emacs running its command
  first       time from Emacs receiving the last key to the first candidate
              of each source being shown for the final pattern
  gc          number of GCs, total and longest pause during the window
  cpu         CPU seconds used by the Emacs process during the window
and the final buffer layout and leftover child processes.
"""

import argparse
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drive  # noqa: E402


def evict_page_cache(root):
    """Drop the page cache of the files under ROOT (no root needed).
    Directory entries and inodes stay cached."""
    subprocess.run([sys.executable, "-c", """
import os, sys
for d, _, fs in os.walk(sys.argv[1]):
    for f in fs:
        try:
            fd = os.open(os.path.join(d, f), os.O_RDONLY)
        except OSError:
            continue
        try:
            os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        finally:
            os.close(fd)
""", root], check=True)


PROFILE_REPORT = (
    "(progn (profiler-stop)"
    " (profiler-report-profile-other-window (profiler-%s-profile))"
    " (with-current-buffer (car (match-buffers \"Profiler-Report\"))"
    " (goto-char (point-min)) (ignore-errors (profiler-report-expand-entry t))"
    " (while (not (eobp)) (forward-line 1)"
    " (ignore-errors (profiler-report-expand-entry t)))"
    " (buffer-substring-no-properties 1 (point-max))))")


def run_once(args, idx):
    evals = list(args.eval or [])
    profile = getattr(args, "profile", None)
    with drive.Session(args.root, args.command, loads=args.load or [],
                       evals=evals) as s:
        s.launch()
        time.sleep(1.0)
        if getattr(args, "cold", False):
            evict_page_cache(args.root)
        s.rpc("(probe-reset)")
        if profile:
            s.rpc("(progn (require 'profiler) (profiler-start '%s) t)"
                  % args.profile_mode)
        cpu0 = s.cpu_seconds()
        t0 = time.time()
        pause_at = getattr(args, "pause_at", None)
        if pause_at:
            # Type a prefix, let its search finish, then extend it.
            s.type(args.pattern[:pause_at], delay=args.delay)
            time.sleep(getattr(args, "pause", 3.0))
            s.type(args.pattern[pause_at:], delay=args.delay)
        else:
            s.type(args.pattern, delay=args.delay)
        nav = getattr(args, "nav", 0)
        if nav:
            # Move the selection while the search runs: input lag of
            # keys pressed during the result flood.  Wait until the
            # input debounce has started the search first (keys arriving
            # every few ms would postpone it).
            time.sleep(getattr(args, "nav_delay", 0.15))
            s.press("ctrl+n", "\x0e", nav, getattr(args, "nav_interval", 0.03))
        time.sleep(args.settle)
        t1 = time.time()
        cpu1 = s.cpu_seconds()
        if profile:
            with open(profile, "w") as f:
                mode = "memory" if args.profile_mode == "mem" else "cpu"
                f.write(s.rpc(PROFILE_REPORT % mode, timeout=30) or "")
        snap = s.snapshot()
        d = s.dump()
        kids = s.children()
        pres = [c for c in d["commands"] if c[1] == "pre" and c[3] is not None]
        last_key_t = None
        typed_pres = [c for c in pres if c[3] != 14]
        if typed_pres and typed_pres[-1][3] == ord(args.pattern[-1]):
            last_key_t = typed_pres[-1][0]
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
        pauses = [p for t, p in d["gc-pauses"] if t0 <= t <= t1]
        secs = drive.source_sections(snap["lines"])
        return {
            "run": idx,
            "pattern": snap["pattern"],
            "timer_p50_ms": round(1000 * drive.percentile(lags, 50), 2),
            "timer_p95_ms": round(1000 * drive.percentile(lags, 95), 2),
            "timer_max_ms": round(1000 * max(lags), 1),
            "input_p95_ms": round(1000 * (drive.percentile(il, 95) or 0), 1),
            "input_max_ms": round(1000 * (max(il) if il else 0), 1),
            "keys_matched": len(il),
            "keys_sent": len(s.typed),
            "first_ms": first,
            "gc_count": len(pauses),
            "gc_total_ms": round(1000 * sum(pauses), 1),
            "gc_max_ms": round(1000 * max(pauses), 1) if pauses else 0.0,
            "cpu_s": round(cpu1 - cpu0, 3),
            "sections": [(h, len(c)) for h, c in secs],
            "children": kids,
        }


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
    ap.add_argument("--nav", type=int, default=0,
                    help="press C-n this many times right after typing")
    ap.add_argument("--nav-interval", type=float, default=0.03)
    ap.add_argument("--nav-delay", type=float, default=0.15)
    ap.add_argument("--cold", action="store_true",
                    help="drop the page cache of the tree before typing")
    ap.add_argument("--profile", help="write a profile report to this file")
    ap.add_argument("--profile-mode", default="cpu", choices=["cpu", "mem"])
    ap.add_argument("--json", help="write all results to this file")
    args = ap.parse_args()
    results = []
    for i in range(args.runs):
        r = run_once(args, i)
        print(json.dumps(r), flush=True)
        results.append(r)
    keys = ["timer_p95_ms", "timer_max_ms", "input_p95_ms", "input_max_ms",
            "gc_max_ms", "cpu_s"]
    summary = {k: drive.percentile([r[k] for r in results], 50) for k in keys}
    print("MEDIAN", json.dumps(summary))
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"args": vars(args), "runs": results, "median": summary}, f,
                      indent=1)


if __name__ == "__main__":
    main()
