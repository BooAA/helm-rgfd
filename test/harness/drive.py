#!/usr/bin/env python3
"""Drive a private Emacs on a private X display with real key events.

This is the interactive test harness of helm-rgfd.  It starts Xvfb on a free
display, starts `emacs -Q' with an isolated HOME, loads rgfd-probe.el plus the
code under test, sends X key events with xdotool and talks to the probe through
a file based RPC.  It never touches the user's own display or Emacs setup.

Environment:
  RGFD_EMACS     Emacs binary to test with (required)
  RGFD_LOADPATH  colon separated directories to add to `load-path'
  RGFD_DISPLAYS  candidate display numbers, default "190-199"
"""

import json
import os
import shutil
import signal
import subprocess
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))


def _display_range():
    spec = os.environ.get("RGFD_DISPLAYS", "190-199")
    lo, _, hi = spec.partition("-")
    return range(int(lo), int(hi or lo) + 1)


def _clean_stale_display(n):
    """Remove the lock and socket of display N if they are ours and the
    X server that created them is gone (e.g. after the harness was killed)."""
    lock = "/tmp/.X%d-lock" % n
    try:
        if os.stat(lock).st_uid != os.getuid():
            return
        with open(lock) as f:
            pid = int(f.read().strip())
    except (OSError, ValueError):
        return
    try:
        os.kill(pid, 0)
        return                      # still running
    except ProcessLookupError:
        pass
    except PermissionError:
        return
    for path in (lock, "/tmp/.X11-unix/X%d" % n):
        try:
            os.unlink(path)
        except OSError:
            pass


class Session:
    """One Xvfb + Emacs session."""

    def __init__(self, root, command, loads=(), evals=(), keep=False):
        self.root = root
        self.command = command
        self.loads = list(loads)
        self.evals = list(evals)
        self.keep = keep
        self.tmp = tempfile.mkdtemp(prefix="rgfd-session-")
        self.dir = os.path.join(self.tmp, "probe")
        os.makedirs(self.dir)
        self.home = os.path.join(self.tmp, "home")
        os.makedirs(self.home)
        self.xvfb = None
        self.emacs = None
        self.display = None
        self.rpc_n = 0
        self.typed = []          # (time, char) for each key sent

    # -- lifecycle ---------------------------------------------------------
    def _start_xvfb(self):
        for n in _display_range():
            _clean_stale_display(n)
            if os.path.exists("/tmp/.X11-unix/X%d" % n) or \
               os.path.exists("/tmp/.X%d-lock" % n):
                continue
            proc = subprocess.Popen(
                ["Xvfb", ":%d" % n, "-screen", "0", "1600x1000x24",
                 "-nolisten", "tcp", "-noreset"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for _ in range(100):
                if os.path.exists("/tmp/.X11-unix/X%d" % n):
                    break
                if proc.poll() is not None:
                    break
                time.sleep(0.05)
            if proc.poll() is None and os.path.exists("/tmp/.X11-unix/X%d" % n):
                self.xvfb = proc
                self.display = ":%d" % n
                return
            proc.kill()
            proc.wait()
        raise RuntimeError("no free private display")

    def start(self):
        self._start_xvfb()
        env = dict(os.environ)
        for var in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME",
                    "XDG_STATE_HOME", "WAYLAND_DISPLAY", "EMACSLOADPATH",
                    "EMACSNATIVELOADPATH"):
            env.pop(var, None)
        env.update(HOME=self.home, DISPLAY=self.display, TMPDIR=self.tmp,
                   XDG_CONFIG_HOME=os.path.join(self.home, ".config"),
                   XDG_CACHE_HOME=os.path.join(self.home, ".cache"),
                   XDG_DATA_HOME=os.path.join(self.home, ".local/share"),
                   PROBE_DIR=self.dir, PROBE_ROOT=self.root,
                   PROBE_COMMAND=self.command)
        args = [os.environ["RGFD_EMACS"], "-Q", "--geometry", "180x55+0+0",
                "--eval", "(setq native-comp-jit-compilation nil)"]
        for d in filter(None, os.environ.get("RGFD_LOADPATH", "").split(":")):
            args += ["-L", d]
        args += ["-L", HERE, "-l", os.path.join(HERE, "rgfd-probe.el")]
        for f in self.loads:
            args += ["-l", f]
        for e in self.evals:
            args += ["--eval", e]
        args += ["--eval", "(probe-start)"]
        with open(os.path.join(self.tmp, "emacs.log"), "w") as log:
            self.emacs = subprocess.Popen(args, env=env, cwd=self.root,
                                          stdout=log, stderr=subprocess.STDOUT)
        ready = os.path.join(self.dir, "ready")
        for _ in range(400):
            if os.path.exists(ready):
                break
            if self.emacs.poll() is not None:
                raise RuntimeError("emacs exited: see %s/emacs.log" % self.tmp)
            time.sleep(0.05)
        else:
            raise RuntimeError("emacs did not become ready")
        time.sleep(0.5)
        self._xdo("mousemove", "300", "300")
        return self

    def stop(self):
        if self.emacs and self.emacs.poll() is None:
            self.emacs.terminate()
            try:
                self.emacs.wait(5)
            except subprocess.TimeoutExpired:
                self.emacs.kill()
                self.emacs.wait()
        if self.xvfb:
            self.xvfb.terminate()
            try:
                self.xvfb.wait(5)
            except subprocess.TimeoutExpired:
                self.xvfb.kill()
                self.xvfb.wait()
        if not self.keep:
            shutil.rmtree(self.tmp, ignore_errors=True)

    def __enter__(self):
        try:
            return self.start()
        except BaseException:
            self.keep = True
            self.stop()
            raise

    def __exit__(self, *exc):
        self.stop()

    # -- input -------------------------------------------------------------
    def launch(self):
        """Run the command under test (bound to C-c r by the probe)."""
        self.key("ctrl+c")
        self.key("r")

    def _xdo(self, *args):
        subprocess.run(["xdotool"] + list(args), check=True,
                       env=dict(os.environ, DISPLAY=self.display))

    def key(self, *keys):
        self._xdo("key", *keys)

    def type(self, text, delay=0.08):
        """Type TEXT one char at a time, DELAY seconds apart."""
        for ch in text:
            t = time.time()
            self.typed.append((t, ch))
            keysym = {" ": "space", "-": "minus", "_": "underscore",
                      ".": "period", "/": "slash", ";": "semicolon",
                      ":": "colon", "+": "plus", "(": "parenleft",
                      ")": "parenright", "[": "bracketleft",
                      "]": "bracketright"}.get(ch, ch)
            self._xdo("key", keysym)
            rest = delay - (time.time() - t)
            if rest > 0:
                time.sleep(rest)

    def press(self, keysym, char, count, interval):
        """Press KEYSYM COUNT times, INTERVAL seconds apart.
        CHAR is the character Emacs sees (e.g. "\x0e" for ctrl+n); the
        presses are recorded like typed characters for input lag."""
        for _ in range(count):
            t = time.time()
            self.typed.append((t, char))
            self._xdo("key", keysym)
            rest = interval - (time.time() - t)
            if rest > 0:
                time.sleep(rest)

    # -- rpc ---------------------------------------------------------------
    def rpc(self, form, timeout=10):
        path = os.path.join(self.dir, "rpc-%d" % self.rpc_n)
        with open(path + ".tmp", "w") as f:
            f.write(form)
        os.rename(path + ".tmp", path + ".el")
        out = path + ".out"
        deadline = time.time() + timeout
        while not os.path.exists(out):
            if time.time() > deadline:
                raise RuntimeError("rpc timeout: %s" % form)
            time.sleep(0.01)
        time.sleep(0.01)
        with open(out) as f:
            data = f.read()
        self.rpc_n += 1
        return json.loads(data) if data else None

    def snapshot(self):
        return self.rpc("(probe-snapshot)")

    def dump(self):
        path = os.path.join(self.dir, "dump.json")
        res = self.rpc('(probe-dump "%s")' % path)
        if res != path:
            raise RuntimeError("probe-dump failed: %r" % (res,))
        with open(path) as f:
            return json.load(f)

    def cpu_seconds(self):
        """User+system CPU seconds used by Emacs so far."""
        with open("/proc/%d/stat" % self.emacs.pid) as f:
            fields = f.read().rsplit(")", 1)[1].split()
        return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")

    def children(self):
        """Live child processes of Emacs as (pid, comm)."""
        out = subprocess.run(["ps", "--ppid", str(self.emacs.pid), "-o",
                              "pid=,stat=,comm="],
                             capture_output=True, text=True).stdout
        res = []
        for line in out.splitlines():
            pid, stat, comm = line.split(None, 2)
            if not stat.startswith("Z"):
                res.append((int(pid), comm.strip()))
        return res


# -- analysis helpers ---------------------------------------------------------

def percentile(values, p):
    if not values:
        return None
    v = sorted(values)
    k = min(len(v) - 1, max(0, int(round(p / 100.0 * (len(v) - 1)))))
    return v[k]


def timer_lags(ticks, t0=None, t1=None, period=0.01):
    """Lateness (s) of a PERIOD repeating timer between T0 and T1."""
    ticks = [t for t in ticks if (t0 is None or t >= t0) and (t1 is None or t <= t1)]
    return [max(0.0, b - a - period) for a, b in zip(ticks, ticks[1:])]


def input_lags(typed, commands):
    """Match typed chars with self-insert commands; return list of lags (s)."""
    pres = [c for c in commands if c[1] == "pre" and c[3] is not None]
    lags = []
    j = 0
    for t, ch in typed:
        while j < len(pres) and (pres[j][0] < t - 0.001 or pres[j][3] != ord(ch)):
            j += 1
        if j >= len(pres):
            break
        lags.append(pres[j][0] - t)
        j += 1
    return lags


def source_sections(lines):
    """Return list of (source-header, [candidate texts]) from snapshot lines."""
    secs = []
    for kind, _src, text in lines or []:
        if kind == "header":
            secs.append((text, []))
        elif kind == "cand" and secs:
            secs[-1][1].append(text)
    return secs
