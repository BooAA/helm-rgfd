#!/usr/bin/env python3
"""Responsiveness benchmark matrix: variants x scenarios, interleaved.

  bench.py --root TREE [--variants a,b] [--scenarios x,y] [--runs 5]
           [--json out.json] [--md out.md]

Variants are helm-rgfd configurations, alternative backends (investigation
prototypes) and other commands (see RGFD_EXTRA_VARIANTS).
In every scenario the variants run interleaved (A B C A B C ...) so drift
affects all of them equally.  Reported per variant: medians over runs of
timer lateness p50/p95/max, input lag p95/max, time to first results per
source, GC count / total / longest pause, Emacs CPU seconds.  Run it on an
otherwise idle machine.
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

INV = os.path.join(REPO, "test", "investigation")
RGFD = ["(require 'helm-rgfd)"]
GC_ADVICE = ("(dolist (f '(helm-rgfd--refresh helm-rgfd--filter))"
             " (advice-add f :around (lambda (fn &rest args)"
             " (let ((gc-cons-threshold (max gc-cons-threshold (* 64 1024 1024)))"
             " (gc-cons-percentage (max gc-cons-percentage 0.2)))"
             " (apply fn args)))))")


def v(command, load=(), ev=()):
    return dict(command=command, load=list(load), eval=list(ev))


VARIANTS = {
    # helm-rgfd as shipped.
    "rgfd": v("helm-rgfd", ev=RGFD),
    # Tuning experiments on top of it (D).
    "rgfd+linebuf": v("helm-rgfd", ev=RGFD + [
        "(setq helm-rgfd-rg-extra-args '(\"--line-buffered\"))"]),
    "rgfd+fdbuf0": v("helm-rgfd", ev=RGFD + [
        "(setq helm-rgfd-fd-extra-args '(\"--max-buffer-time=0\"))"]),
    "rgfd+noadapt": v("helm-rgfd", ev=RGFD + [
        "(setq process-adaptive-read-buffering nil)"]),
    "rgfd+readmax": v("helm-rgfd", ev=RGFD + [
        "(setq read-process-output-max (* 1024 1024))"]),
    "rgfd+gc": v("helm-rgfd", ev=RGFD + [GC_ADVICE]),
    "rgfd+nomouse": v("helm-rgfd", ev=RGFD + ["(setq helm-allow-mouse nil)"]),
    "rgfd+first30": v("helm-rgfd", ev=RGFD + [
        "(setq helm-rgfd-first-refresh-delay 0.03)"]),
    "rgfd+mouse": v("helm-rgfd", ev=RGFD + ["(setq helm-rgfd-allow-mouse t)"]),
    "rgfd+nocap": v("helm-rgfd", ev=RGFD + ["(setq helm-rgfd-display-limit nil)"]),
    "rgfd+nonarrow": v("helm-rgfd", ev=RGFD + ["(setq helm-rgfd-narrow nil)"]),
    # Alternative backends (investigation prototypes, B and C).
    "module": v("helm-rgfd", load=[os.path.join(
        INV, "backend-module", "rgfd-module-backend")], ev=RGFD),
    "helper": v("helm-rgfd", load=[os.path.join(
        INV, "backend-helper", "rgfd-helper-backend")], ev=RGFD),
    # The rejected design: two helm async sources.
    "two-async-proto": v("proto-two-async", load=[os.path.join(
        INV, "proto-two-async")]),
}

# More variants (e.g. other packages) can be defined in a Python file named
# by RGFD_EXTRA_VARIANTS that sets EXTRA = {name: dict(command=, load=, eval=)}.
if os.environ.get("RGFD_EXTRA_VARIANTS"):
    _extra = {}
    with open(os.environ["RGFD_EXTRA_VARIANTS"]) as _f:
        exec(_f.read(), {"v": v}, _extra)
    VARIANTS.update(_extra.get("EXTRA", {}))

MIN1 = "(setq helm-rgfd-min-input-length 1)"
MIN2 = "(setq helm-rgfd-min-input-length 2)"

SCENARIOS = {
    # One letter: a result flood; C-n presses measure input lag during it.
    "flood1": dict(pattern="e", delay=0.08, nav=30, extra=[MIN1]),
    # Two letters, all tools search.
    "flood2": dict(pattern="re", delay=0.08, nav=30, extra=[MIN2]),
    "typical": dict(pattern="render", delay=0.08),
    # A search per keystroke.
    "slowtype": dict(pattern="render", delay=0.20),
    # 10 characters per second for 5 seconds.
    "rapid": dict(pattern="render frame widget buffer window process thread",
                  delay=0.10, settle=3.0),
    # Few content matches: rg walks the whole tree.
    "sparse": dict(pattern="uniqtok_1999", delay=0.08),
    # File names only.
    "names": dict(pattern="kilo_token", delay=0.08),
    # Matches only inside 1 MB one-line files.
    "minified": dict(pattern="widget;surface", delay=0.08),
    # Paths 40 directories deep.
    "deep": dict(pattern="render_deep", delay=0.08),
    # Extend a finished sparse search: narrowing instead of a new search.
    "extend": dict(pattern="uniqtok_1999_5", delay=0.08, pause_at=12, pause=3.0),
    # Same as typical with the page cache of the tree dropped first.
    "cold": dict(pattern="render", delay=0.08, cold=True),
}


def cpu_busy(seconds):
    def read():
        with open("/proc/stat") as f:
            vals = [int(x) for x in f.readline().split()[1:]]
        return sum(vals), vals[3] + vals[4]
    t0, i0 = read()
    time.sleep(seconds)
    t1, i1 = read()
    return 100.0 * (1 - (i1 - i0) / max(1, t1 - t0))


class Args:
    pass


def summarize(rs):
    med = lambda k: drive.percentile([r[k] for r in rs], 50)
    srcs = sorted({s for r in rs for s in r["first_ms"]})
    return {
        "timer_p50_ms": med("timer_p50_ms"),
        "timer_p95_ms": med("timer_p95_ms"),
        "timer_max_ms": med("timer_max_ms"),
        "timer_max_ms_worst": max(r["timer_max_ms"] for r in rs),
        "input_p95_ms": med("input_p95_ms"),
        "input_max_ms": med("input_max_ms"),
        "input_max_ms_worst": max(r["input_max_ms"] for r in rs),
        "first_ms": {s: drive.percentile([r["first_ms"][s] for r in rs
                                          if s in r["first_ms"]], 50)
                     for s in srcs},
        "first_missing": {s: sum(1 for r in rs if s not in r["first_ms"])
                          for s in srcs},
        "gc_count": med("gc_count"),
        "gc_total_ms": med("gc_total_ms"),
        "gc_max_ms": med("gc_max_ms"),
        "gc_max_ms_worst": max(r["gc_max_ms"] for r in rs),
        "cpu_s": med("cpu_s"),
        "keys_lost": sum(r["keys_sent"] - r["keys_matched"] for r in rs),
        "leftover_children": sum(len(r["children"]) for r in rs),
        "sections": rs[-1]["sections"],
    }


def md_table(results):
    lines = []
    for case in results["cases"]:
        lines.append("\n### %s (`%s`, %.0f ms/key%s)\n" % (
            case["scenario"], case["pattern"], 1000 * case["delay"],
            ", cold cache" if case.get("cold") else ""))
        lines.append("| variant | timer p50/p95/max ms | input p95/max ms | "
                     "first results ms | GC n / total / max ms | CPU s |")
        lines.append("|---|---|---|---|---|---|")
        for name, s in case["variants"].items():
            first = ", ".join("%s %s" % (k.split(" ")[0], val)
                              for k, val in s["first_ms"].items()) or "-"
            lines.append("| %s | %s / %s / %s | %s / %s | %s | %s / %s / %s | %s |" % (
                name, s["timer_p50_ms"], s["timer_p95_ms"], s["timer_max_ms"],
                s["input_p95_ms"], s["input_max_ms"], first,
                s["gc_count"], s["gc_total_ms"], s["gc_max_ms"], s["cpu_s"]))
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--cold-root", help="on-disk tree for the cold scenario")
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--settle", type=float, default=3.0)
    ap.add_argument("--variants", default="rgfd,two-async-proto")
    ap.add_argument("--scenarios", default="typical")
    ap.add_argument("--json")
    ap.add_argument("--md")
    ap.add_argument("--max-busy", type=float, default=15.0)
    opts = ap.parse_args()
    variants = opts.variants.split(",")
    scenarios = opts.scenarios.split(",")

    busy = cpu_busy(10)
    print("cpu busy before: %.1f%%" % busy, flush=True)
    if busy > opts.max_busy:
        sys.exit("machine is not idle (%.1f%% busy); not measuring" % busy)

    results = {"cpu_busy_before": busy, "cases": []}
    for sc in scenarios:
        spec = SCENARIOS[sc]
        per = {name: [] for name in variants}
        idle = []
        for run in range(opts.runs):
            for name in variants:
                idle.append(cpu_busy(0.5))
                a = Args()
                a.root = (opts.cold_root if spec.get("cold") and opts.cold_root
                          else opts.root)
                var = VARIANTS[name]
                a.command = var["command"]
                a.load = var["load"]
                a.eval = var["eval"] + spec.get("extra", [])
                a.pattern = spec["pattern"]
                a.delay = spec["delay"]
                a.nav = spec.get("nav", 0)
                a.nav_interval = 0.03
                a.settle = spec.get("settle", opts.settle)
                a.cold = spec.get("cold", False)
                a.pause_at = spec.get("pause_at")
                a.pause = spec.get("pause", 3.0)
                r = measure.run_once(a, run)
                per[name].append(r)
                print(sc, name, json.dumps(r), flush=True)
        case = {"scenario": sc, "pattern": spec["pattern"],
                "delay": spec["delay"], "cold": spec.get("cold", False),
                "idle_busy_max": max(idle),
                "variants": {n: summarize(per[n]) for n in variants},
                "runs": per}
        results["cases"].append(case)
        print("CASE", sc, json.dumps(case["variants"]), flush=True)
        if opts.json:
            with open(opts.json, "w") as f:
                json.dump(results, f, indent=1)
        if opts.md:
            with open(opts.md, "w") as f:
                f.write(md_table(results))


if __name__ == "__main__":
    main()
