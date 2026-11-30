#!/usr/bin/env python3
"""Show frames in the viewer inside a nested niri and screenshot its window.

    check.py OUTDIR producer [SECONDS]
    check.py OUTDIR gecko URL [SECONDS]
    check.py OUTDIR emacs EMACS URL [SECONDS [ELISP]]

The frames come from the stand-in producer, or from Gecko driven by
../host.py, for SECONDS, and the window is pictured in shot-N.png near the
end.

With "emacs", EMACS is the host instead of the viewer: wdoom's launcher,
or another that has gecko.el, Evil and the rest as wdoom has them, with
the directories of HOST_LOAD_PATH (colon-separated) in front.  It
evaluates ELISP and then opens URL, in an Emacs that has OUTDIR in the
environment variable GECKO_TEST_OUT: a test, which leaves Emacs when it
is done, as those of ../gecko-test.el do.  This ends when Emacs does,
with its exit status; an Emacs that still runs after SECONDS is pictured
and ended, with status 2.
gecko.log in OUTDIR has what Gecko wrote, and with it what the consoles of
the pages said.

GECKO_* environment variables reach Gecko with the prefix stripped.  Leaves
niri.log, viewer.log and producer.log, or emacs.log, in OUTDIR.  The nested
niri shows in a headless weston, where nothing the user does at the desktop
reaches it.  With CHECK_SHOW set it opens a window on the desktop instead,
to be watched; the keyboard focus goes back to the window that had it, and
the pointer over the window is the test's too.

With CHECK_COMPOSITOR=weston, a nested weston in kiosk mode takes niri's
place, with a touchscreen that build/touch.so drives from the FIFO in the
TOUCH_FIFO environment variable of what runs inside; it takes no
screenshots.
"""
import glob, json, os, shutil, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
VIEWER = f"{HERE}/build/viewer"
PRODUCER = f"{HERE}/build/producer"
TOUCH = f"{HERE}/build/touch.so"
HOST = f"{HERE}/../host.py"
GECKO = shutil.which("gecko-emacs")

CONFIG = """
hotkey-overlay { skip-at-startup; }
gestures { hot-corners { off; }; }
prefer-no-csd
// The tests click at pixels of the page.
output "winit" { scale 1; }
layout { gaps 0; focus-ring { off; }; border { off; }; }
"""

def host_niri(*arguments):
    """Ask the niri this runs under, whichever of its sockets still answers."""
    for path in glob.glob(os.path.join(os.environ["XDG_RUNTIME_DIR"], "niri.*.sock")):
        r = subprocess.run(["niri", "msg", "-j", *arguments], capture_output=True, text=True,
                           env=dict(os.environ, NIRI_SOCKET=path))
        if r.returncode == 0:
            return json.loads(r.stdout) if r.stdout.strip() else None
    return None

def wait_for(test, what, seconds=15):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        found = test()
        if found:
            return found
        time.sleep(0.05)
    raise RuntimeError(f"no {what}")

out = os.path.abspath(sys.argv[1])
kind = sys.argv[2]
rest = sys.argv[3:]
emacs = rest.pop(0) if kind == "emacs" else None
url = rest.pop(0) if kind != "producer" else None
seconds = float(rest.pop(0)) if rest else 20
elisp = rest.pop(0) if rest else "nil"
os.makedirs(out, exist_ok=True)
real_runtime = os.environ["XDG_RUNTIME_DIR"]
# Short, because a Unix socket path is limited to 107 bytes.
runtime = os.path.join(real_runtime, f"gl{os.getpid()}")
os.makedirs(runtime, mode=0o700)
frames = os.path.join(runtime, "frames.sock")
config = f"{out}/niri.kdl"
open(config, "w").write(CONFIG)
env = {k: v for k, v in os.environ.items() if k not in ("DISPLAY", "NIRI_SOCKET")}
procs = []
weston = os.environ.get("CHECK_COMPOSITOR") == "weston"
shown = os.environ.get("CHECK_SHOW")
focused = (host_niri("focused-window") or {}).get("id") if shown else None
host_display = os.path.join(real_runtime, os.environ.get("WAYLAND_DISPLAY", ""))
try:
    if not shown:
        host_display = os.path.join(runtime, "host")
        with open(f"{out}/host.log", "w") as log:
            procs.append(subprocess.Popen(
                ["weston", "--no-config", "--backend=headless", "--renderer=gl",
                 "--shell=kiosk", "--socket=host", "--width=1600", "--height=1240",
                 "--idle-time=0"],
                env=dict(env, XDG_RUNTIME_DIR=runtime), stdout=log, stderr=log))
        wait_for(lambda: os.path.exists(host_display), "host socket")
    if weston:
        touch = os.path.join(runtime, "touch")
        os.mkfifo(touch)
        with open(f"{out}/weston.log", "w") as log:
            procs.append(subprocess.Popen(
                ["weston", "--backend=wayland", "--shell=kiosk", "--socket=wayland-1",
                 "--width=800", "--height=1200", "--idle-time=0", f"--modules={TOUCH}"],
                env=dict(env, XDG_RUNTIME_DIR=runtime, WAYLAND_DISPLAY=host_display,
                         WESTON_TOUCH_FIFO=touch),
                stdout=log, stderr=log))
        wait_for(lambda: os.path.exists(f"{runtime}/wayland-1"), "weston socket")
        inner = dict(env, XDG_RUNTIME_DIR=runtime, WAYLAND_DISPLAY="wayland-1", TOUCH_FIFO=touch)
    else:
        with open(f"{out}/niri.log", "w") as log:
            procs.append(subprocess.Popen(
                ["niri", "-c", config], env=dict(env, XDG_RUNTIME_DIR=runtime,
                                                 WAYLAND_DISPLAY=host_display),
                stdout=log, stderr=log))
        niri_socket = wait_for(lambda: glob.glob(f"{runtime}/niri.*.sock"), "niri socket")[0]
        display = os.path.basename(niri_socket).split(".")[1]
        inner = dict(env, XDG_RUNTIME_DIR=runtime, WAYLAND_DISPLAY=display,
                     NIRI_SOCKET=niri_socket)
    if focused is not None:
        # The new window takes the focus, and with it what the user types.
        wait_for(lambda: (host_niri("focused-window") or {}).get("id") != focused,
                 "nested compositor window", 3)
        host_niri("action", "focus-window", "--id", str(focused))
    gecko_vars = {k[6:]: v for k, v in os.environ.items() if k.startswith("GECKO_")}
    if kind != "emacs":
        with open(f"{out}/viewer.log", "w") as log:
            procs.append(subprocess.Popen([VIEWER, frames], env=inner, stdout=log, stderr=subprocess.STDOUT))
        wait_for(lambda: os.path.exists(frames), "frames socket")
    with open(f"{out}/{'emacs' if kind == 'emacs' else 'producer'}.log", "w") as log:
        if kind == "emacs":
            # ELISP comes first, lest Gecko have said things before it
            # listens: loading may wait on other processes, as Emacs's
            # version control does.  Gecko's output is kept as it comes: a
            # test that is ended has no time to write it.
            start = (f'(progn (require (quote gecko)) (evil-mode 1) {elisp}'
                     f' (gecko-demo "{GECKO}" "{url}")'
                     ' (set-process-filter (car gecko--processes)'
                     '  (lambda (process output)'
                     f'   (write-region output nil "{out}/gecko.log" t (quote quiet))'
                     '   (internal-default-process-filter process output))))')
            load_path = [argument for directory in os.environ.get("HOST_LOAD_PATH", "").split(":")
                         if directory for argument in ("-L", directory)]
            producer = subprocess.Popen([emacs, *load_path, "--eval", start],
                                        env=dict(inner, GECKO_TEST_OUT=out, EMACS_GECKO_CONSOLE="1",
                                                 **gecko_vars),
                                        stdout=log, stderr=subprocess.STDOUT)
        elif kind == "gecko":
            # Gecko gets no Wayland display at all.
            gecko_env = {k: v for k, v in env.items() if k != "WAYLAND_DISPLAY"}
            gecko_env.update(MOZ_HEADLESS="1", EMACS_GECKO_FRAMES=frames)
            gecko_env.update(gecko_vars)
            producer = subprocess.Popen(
                [sys.executable, "-I", HOST, GECKO, url, "--seconds", str(seconds)],
                env=gecko_env, stdout=log, stderr=subprocess.STDOUT)
        else:
            producer = subprocess.Popen([PRODUCER, frames, "1024", "768"],
                                        env={k: v for k, v in env.items() if k != "WAYLAND_DISPLAY"},
                                        stdout=log, stderr=subprocess.STDOUT)
        procs.append(producer)
    status = 0
    if kind == "emacs":
        try:
            status = producer.wait(seconds)
        except subprocess.TimeoutExpired:
            print(f"Emacs still runs after {seconds:g} seconds")
            status = 2
    else:
        time.sleep(seconds * 0.7)
    if kind != "emacs" or status == 2:
        windows = [] if weston else json.loads(
            subprocess.run(["niri", "msg", "-j", "windows"], env=inner,
                           capture_output=True, text=True).stdout or "[]")
        print("windows:", [(w["id"], w.get("title"), w.get("app_id")) for w in windows])
        for w in windows:
            shot = f"{out}/shot-{w['id']}.png"
            r = subprocess.run(["niri", "msg", "action", "screenshot-window", "--id", str(w["id"]),
                                "--path", shot], env=inner, capture_output=True, text=True)
            print("screenshot:", shot, r.returncode, r.stderr.strip())
    if kind != "emacs":
        time.sleep(seconds * 0.3)
    if kind == "gecko":
        producer.wait()
finally:
    for p in reversed(procs):
        p.terminate()
    for p in procs:
        try:
            p.wait(10)
        except subprocess.TimeoutExpired:
            p.kill()
    shutil.rmtree(runtime, ignore_errors=True)
sys.exit(status)
