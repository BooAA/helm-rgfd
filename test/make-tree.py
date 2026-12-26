#!/usr/bin/env python3
"""Generate a large synthetic source tree for helm-rgfd performance tests.

Usage: make-tree.py DEST [NFILES]

The tree is a git work tree (only `.git' is created, nothing is committed)
with a `.gitignore' that ignores `out/', plus some hidden files, so that the
ignore/hidden behaviour of rg and fd can be checked on it.  Content is
deterministic (fixed random seed).
"""

import os
import random
import sys

WORDS = ("alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo "
         "lima mike november oscar papa quebec romeo sierra tango uniform "
         "victor whiskey xray yankee zulu render frame widget buffer window "
         "process thread socket parser token compile layout paint input "
         "event queue scheduler gpu raster tile surface").split()
EXTS = (".cc", ".h", ".py", ".js", ".el", ".txt", ".md", ".rs", ".go")


def main():
    dest = sys.argv[1]
    nfiles = int(sys.argv[2]) if len(sys.argv) > 2 else 220000
    rnd = random.Random(1234)
    os.makedirs(os.path.join(dest, ".git"), exist_ok=True)
    with open(os.path.join(dest, ".gitignore"), "w") as f:
        f.write("out/\n")
    per_dir = 100
    ndirs = max(1, nfiles // per_dir)
    count = 0
    for d in range(ndirs):
        top = "dir%03d" % (d // 100)
        sub = os.path.join(dest, top, "sub%04d" % d)
        os.makedirs(sub, exist_ok=True)
        for i in range(per_dir):
            name = "%s_%s_%d%s" % (rnd.choice(WORDS), rnd.choice(WORDS), i,
                                   rnd.choice(EXTS))
            lines = []
            for n in range(rnd.randint(5, 30)):
                lines.append(" ".join(rnd.choice(WORDS)
                                      for _ in range(rnd.randint(3, 10))))
            # A unique token per file so tests can look for exact hits.
            lines.append("uniqtok_%d_%d" % (d, i))
            with open(os.path.join(sub, name), "w") as f:
                f.write("\n".join(lines) + "\n")
            count += 1
    # Ignored and hidden content.
    os.makedirs(os.path.join(dest, "out", "gen"), exist_ok=True)
    os.makedirs(os.path.join(dest, ".hiddendir"), exist_ok=True)
    for i in range(50):
        with open(os.path.join(dest, "out", "gen", "ignored_%d.cc" % i), "w") as f:
            f.write("ignoredtok_%d\n" % i)
        with open(os.path.join(dest, ".hiddendir", "hidden_%d.txt" % i), "w") as f:
            f.write("hiddentok_%d\n" % i)
    print("generated %d files under %s" % (count + 100, dest))


if __name__ == "__main__":
    main()
