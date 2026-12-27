#!/usr/bin/env python3
"""Interactive tests of helm-rgfd: a real helm session driven by X key events.

Needs Xvfb and xdotool.  Environment as for drive.py (RGFD_EMACS,
RGFD_LOADPATH must include helm and this repository).

Run: python3 test/harness/interactive_test.py [-v] [TestCase.test_name]
"""

import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import drive  # noqa: E402

REQUIRE = "(require 'helm-rgfd)"


def write(root, rel, content):
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(content)


def make_fixture(root, git=True):
    if git:
        os.makedirs(os.path.join(root, ".git"))
        write(root, ".gitignore", "out/\n")
    write(root, "src/widget.cc", "// header\nint x = 1;\nvoid paint_widget() {}\n")
    write(root, "src/paint_utils.h", "nothing to see\n")
    write(root, "docs/notes.txt", "first line\nwe paint here\n")
    write(root, "out/paint_ignored.txt", "paint ignored\n")
    write(root, ".hidden/paint_hidden.txt", "paint hidden\n")
    write(root, "sub/deeper/leaf.txt", "leaf paint\n")


def wait_for(fn, timeout=10.0, interval=0.05):
    deadline = time.time() + timeout
    while time.time() < deadline:
        v = fn()
        if v:
            return v
        time.sleep(interval)
    return fn()


def settled(s, pattern, timeout=10):
    """Wait until helm shows PATTERN, no search runs and no child is left."""
    def done():
        snap = s.snapshot()
        if snap["pattern"] != pattern:
            return None
        if any("..." in h for h in headers(snap)) or s.children():
            return None
        return snap
    if wait_for(done, timeout=timeout) is None:
        return None
    # Let the last refresh happen.
    time.sleep(0.3)
    return s.snapshot()


def sections(snap):
    return drive.source_sections(snap["lines"])


def headers(snap):
    return [h for h, _ in sections(snap)]


def section(snap, prefix):
    for h, c in sections(snap):
        if h.startswith(prefix):
            return c
    return None


class Base(unittest.TestCase):
    root_subdir = ""
    git = True

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="rgfd-it-")
        self.root = os.path.join(self.tmp, "proj")
        os.makedirs(self.root)
        make_fixture(self.root, git=self.git)
        start = os.path.join(self.root, self.root_subdir)
        self.s = drive.Session(start, "helm-rgfd", evals=[REQUIRE]).__enter__()

    def tearDown(self):
        self.s.stop()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def search(self, pattern, prefix=False):
        if prefix:
            self.s.key("ctrl+u")
        self.s.launch()
        self.assertTrue(wait_for(lambda: self.s.snapshot()["alive"]))
        self.s.type(pattern, delay=0.03)
        return self.settle()

    def settle(self):
        """Wait until both searches are finished and displayed."""
        def done():
            snap = self.s.snapshot()
            busy = any("..." in h for h in headers(snap))
            kids = self.s.children()
            return None if (busy or kids) else snap
        snap = wait_for(done, timeout=10)
        self.assertIsNotNone(snap, "searches did not finish")
        time.sleep(0.3)
        return self.s.snapshot()

    def rpc(self, form):
        return self.s.rpc(form)


class TestSession(Base):
    def test_two_sections_in_order(self):
        snap = self.search("paint")
        hs = headers(snap)
        self.assertEqual(len(hs), 2, hs)
        self.assertTrue(hs[0].startswith("Content (rg) in "), hs)
        self.assertTrue(hs[1].startswith("Files (fd)"), hs)
        content = section(snap, "Content")
        self.assertEqual(sorted(content), sorted([
            "docs/notes.txt:2:we paint here",
            "src/widget.cc:3:void paint_widget() {}",
            "sub/deeper/leaf.txt:1:leaf paint"]))
        self.assertEqual(section(snap, "Files"), ["src/paint_utils.h"])
        self.assertEqual(self.s.children(), [])

    def test_ret_on_content_jumps_to_line_and_column(self):
        self.search("paint_widget")
        self.s.key("Return")
        res = wait_for(lambda: (lambda r: r if r[0] else None)(self.rpc(
            "(list buffer-file-name (line-number-at-pos) (current-column)"
            " (looking-at \"paint_widget\") (and (boundp 'helm-alive-p) helm-alive-p))")))
        self.assertEqual(res[0], os.path.join(self.root, "src/widget.cc"))
        self.assertEqual(res[1], 3)
        self.assertEqual(res[2], 5)
        self.assertTrue(res[3])
        self.assertFalse(res[4])

    def test_ret_on_file_opens_it(self):
        self.search("paint_utils")
        snap = self.s.snapshot()
        self.assertIsNone(section(snap, "Content"))
        self.s.key("Return")
        res = wait_for(lambda: self.rpc("buffer-file-name"))
        self.assertEqual(res, os.path.join(self.root, "src/paint_utils.h"))

    def test_persistent_action_previews_both_sources(self):
        self.search("paint")
        # Content: C-j shows the file at the line, helm stays open.
        sel = self.rpc("(format \"%S\" (helm-get-selection))")
        self.s.key("ctrl+j")
        time.sleep(0.5)
        res = self.rpc(
            "(list helm-alive-p (with-selected-window"
            " (helm-persistent-action-display-window)"
            " (list buffer-file-name (line-number-at-pos))))")
        self.assertTrue(res[0])
        expected_file = sel.split('"')[1]
        self.assertEqual(res[1][0], expected_file)
        self.assertEqual(res[1][1], int(sel.split()[1]))
        # Files: move to the next source and preview.
        self.s.key("ctrl+o")
        time.sleep(0.2)
        self.s.key("ctrl+j")
        time.sleep(0.5)
        res = self.rpc(
            "(list helm-alive-p (with-selected-window"
            " (helm-persistent-action-display-window) buffer-file-name))")
        self.assertTrue(res[0])
        self.assertEqual(res[1], os.path.join(self.root, "src/paint_utils.h"))
        # Quitting kills the preview buffers we created.
        self.s.key("ctrl+g")
        time.sleep(0.5)
        live = self.rpc(
            "(delq nil (mapcar (lambda (b) (buffer-file-name b)) (buffer-list)))")
        self.assertEqual(live or [], [])
        self.assertEqual(self.s.children(), [])

    def test_other_window_key(self):
        self.search("paint_utils")
        self.s.key("ctrl+c")
        self.s.key("o")
        res = wait_for(lambda: (lambda r: r if r[0] else None)(self.rpc(
            "(list buffer-file-name (length (window-list)))")))
        self.assertEqual(res[0], os.path.join(self.root, "src/paint_utils.h"))
        self.assertEqual(res[1], 2)

    def test_prefix_arg_includes_hidden_and_ignored(self):
        snap = self.search("paint", prefix=True)
        self.assertIn("with hidden and ignored files", headers(snap)[0])
        content = section(snap, "Content")
        self.assertIn("out/paint_ignored.txt:1:paint ignored", content)
        self.assertIn(".hidden/paint_hidden.txt:1:paint hidden", content)
        files = section(snap, "Files")
        self.assertIn("out/paint_ignored.txt", files)
        self.assertIn(".hidden/paint_hidden.txt", files)
        # Without the prefix they are not there.
        self.s.key("ctrl+g")
        time.sleep(0.3)
        snap = self.search("paint")
        self.assertNotIn("out/paint_ignored.txt:1:paint ignored",
                         section(snap, "Content"))

    def test_resume(self):
        self.search("paint")
        self.s.key("ctrl+g")
        time.sleep(0.3)
        self.s.key("alt+x")
        time.sleep(0.2)
        self.s.type("helm-resume", delay=0.01)
        self.s.key("Return")
        self.assertTrue(wait_for(lambda: self.s.snapshot()["alive"]))
        self.s.type("_w", delay=0.03)
        snap = self.settle()
        self.assertEqual(snap["pattern"], "paint_w")
        self.assertEqual(section(snap, "Content"),
                         ["src/widget.cc:3:void paint_widget() {}"])
        self.s.key("ctrl+g")
        time.sleep(0.3)
        self.assertEqual(self.s.children(), [])

    def test_display_limit_and_show_more(self):
        self.s.rpc("(setq helm-rgfd-display-limit 2)")
        snap = self.search("paint")
        self.assertEqual(len(section(snap, "Content")), 2)
        self.assertIn("3, 2 shown", headers(snap)[0])
        self.s.key("ctrl+c")
        self.s.key("plus")
        time.sleep(0.5)
        snap = self.s.snapshot()
        self.assertEqual(len(section(snap, "Content")), 3)
        self.assertNotIn("shown", headers(snap)[0])

    def test_quit_leaves_no_process(self):
        self.s.launch()
        time.sleep(0.5)
        self.s.type("pa", delay=0.03)
        self.s.key("ctrl+g")
        time.sleep(0.5)
        self.assertEqual(self.s.children(), [])
        self.assertFalse(self.rpc("helm-alive-p"))


class TestProjectRoot(Base):
    root_subdir = "sub/deeper"

    def test_searches_from_project_root(self):
        snap = self.search("paint")
        self.assertIn(self.root.replace(os.path.expanduser("~"), "~"),
                      headers(snap)[0])
        self.assertEqual(len(section(snap, "Content")), 3)


class TestNoProject(Base):
    root_subdir = "sub"
    git = False

    def test_falls_back_to_default_directory(self):
        snap = self.search("paint")
        h = headers(snap)[0]
        self.assertTrue(h.rstrip().split(" in ")[1].split("  [")[0]
                        .endswith("proj/sub/"), h)
        self.assertEqual(section(snap, "Content"),
                         ["deeper/leaf.txt:1:leaf paint"])


class TestBigTree(unittest.TestCase):
    """Stale process cleanup and selection keeping on a bigger tree."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="rgfd-it-big-")
        cls.root = os.path.join(cls.tmp, "tree")
        subprocess.run([sys.executable, os.path.join(REPO, "test", "make-tree.py"),
                        cls.root, "30000"], check=True, stdout=subprocess.DEVNULL)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_rapid_typing_leaves_no_orphans(self):
        with drive.Session(self.root, "helm-rgfd", evals=[REQUIRE]) as s:
            s.launch()
            time.sleep(0.5)
            max_kids = 0
            # Type, delete and retype quickly; sample child processes.
            for chunk in ["re", "nd", "er", "BackSpace", "BackSpace", "er",
                          " f", "ra", "me", "BackSpace", "e", " w", "id"]:
                if chunk == "BackSpace":
                    s.key("BackSpace")
                else:
                    s.type(chunk, delay=0.02)
                kids = s.children()
                max_kids = max(max_kids, len(kids))
                self.assertLessEqual(len(kids), 2, kids)
                for _, comm in kids:
                    self.assertIn(comm, ("rg", "fd", "fdfind"))
            self.assertIsNotNone(settled(s, "render frame wid"))
            procs = [p for p in s.snapshot()["processes"]
                     if p[0].startswith("helm-rgfd")]
            self.assertEqual(procs, [])
            s.key("ctrl+g")
            time.sleep(0.3)
            self.assertEqual(s.children(), [])

    def test_display_equals_direct_search(self):
        """What is displayed after many throttled refreshes is exactly what
        rg and fd print: nothing lost, nothing duplicated."""
        evals = [REQUIRE, "(setq helm-rgfd-refresh-interval 0.02)"]
        with drive.Session(self.root, "helm-rgfd", evals=evals) as s:
            s.launch()
            time.sleep(0.5)
            s.type("_12_", delay=0.02)
            snap = settled(s, "_12_")
            self.assertIsNotNone(snap)
        out = subprocess.run(
            ["rg", "--no-heading", "--line-number", "--null", "--color=never",
             "--smart-case", "-e", "_12_", "--", "."],
            cwd=self.root, capture_output=True, text=True).stdout
        direct = []
        for line in out.splitlines():
            path, rest = line.split("\0", 1)
            direct.append(path[2:] if path.startswith("./") else path)
            direct[-1] += ":" + rest
        fd_name = "fdfind" if shutil.which("fdfind") else "fd"
        names = subprocess.run(
            [fd_name, "--color=never", "--print0", "--type", "f", "--type", "l",
             "--", "_12_"], cwd=self.root, capture_output=True,
            text=True).stdout.split("\0")
        names = [n[2:] if n.startswith("./") else n for n in names if n]
        content = section(snap, "Content") or []
        files = section(snap, "Files") or []
        self.assertGreater(len(content), 10)
        self.assertLess(len(content), 300)
        self.assertEqual(len(content), len(set(content)))
        self.assertEqual(sorted(content), sorted(direct))
        self.assertEqual(sorted(files), sorted(names))

    def direct_rg(self, root, pattern):
        out = subprocess.run(
            ["rg", "--no-heading", "--line-number", "--null", "--color=never",
             "--smart-case", "--max-columns=300", "--max-columns-preview",
             "-e", pattern, "--", "."],
            cwd=root, capture_output=True, text=True).stdout
        res = []
        for line in out.splitlines():
            path, rest = line.split("\0", 1)
            res.append((path[2:] if path.startswith("./") else path) + ":" + rest)
        return res

    def test_streaming_monotonic_and_complete(self):
        """The displayed count only grows while results stream in and
        ends equal to rg's own output; the header shows the same count."""
        direct = self.direct_rg(self.root, "uniqtok_[0-5]_")
        self.assertEqual(len(direct), 600)
        evals = [REQUIRE, "(setq helm-rgfd-refresh-interval 0.05)"]
        with drive.Session(self.root, "helm-rgfd", evals=evals) as s:
            s.launch()
            time.sleep(0.5)
            s.type("uniqtok_[0-5]_", delay=0.02)
            counts = []
            deadline = time.time() + 10
            while time.time() < deadline:
                snap = s.snapshot()
                if (snap["pattern"] == "uniqtok_[0-5]_"
                        and not any("updating" in h for h in headers(snap))):
                    counts.append(len(section(snap, "Content") or []))
                    if (not any("..." in h for h in headers(snap))
                            and not s.children() and counts[-1] > 0):
                        break
                time.sleep(0.03)
            snap = settled(s, "uniqtok_[0-5]_")
        self.assertEqual(counts, sorted(counts), counts)
        content = section(snap, "Content")
        self.assertEqual(content, sorted(direct, key=lambda x: (
            x.split(":")[0], int(x.split(":")[1]))))
        self.assertIn("[%d]" % len(direct), headers(snap)[0])
        print("streamed counts:", counts, file=sys.stderr)

    def test_retype_shows_identical_set(self):
        """Type, delete everything, retype: the same complete list each time."""
        direct = self.direct_rg(self.root, "uniqtok_[0-5]_")
        lists = []
        with drive.Session(self.root, "helm-rgfd", evals=[REQUIRE]) as s:
            s.launch()
            time.sleep(0.5)
            for _ in range(3):
                s.type("uniqtok_[0-5]_", delay=0.12)
                snap = settled(s, "uniqtok_[0-5]_")
                lists.append(section(snap, "Content"))
                s.press("BackSpace", "\x7f", len("uniqtok_[0-5]_"), 0.03)
                self.assertIsNotNone(settled(s, ""))
        for l in lists:
            self.assertEqual(sorted(l), sorted(direct))
        self.assertEqual(lists[0], lists[1])
        self.assertEqual(lists[1], lists[2])

    def test_selection_kept_across_refresh(self):
        """A refresh that re-renders the sources keeps the selected
        candidate (here the re-render of C-c + showing more results)."""
        evals = [REQUIRE, "(setq helm-rgfd-display-limit 5)"]
        with drive.Session(self.root, "helm-rgfd", evals=evals) as s:
            s.launch()
            time.sleep(0.5)
            s.type("alpha", delay=0.02)
            self.assertIsNotNone(settled(s, "alpha"))
            self.assertEqual(len(section(s.snapshot(), "Content")), 5)
            s.key("ctrl+n")
            s.key("ctrl+n")
            s.key("ctrl+n")
            time.sleep(0.2)
            before = s.rpc("(format \"%S\" (helm-get-selection))")
            s.key("ctrl+c")
            s.key("plus")
            time.sleep(0.5)
            after = s.rpc("(format \"%S\" (helm-get-selection))")
            self.assertGreater(len(section(s.snapshot(), "Content")), 5)
            self.assertEqual(before, after)


if __name__ == "__main__":
    unittest.main()
