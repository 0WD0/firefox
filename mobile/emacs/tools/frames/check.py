#!/usr/bin/env python3
"""Show frames in the viewer inside a nested niri and screenshot its window.

    check.py OUTDIR producer [SECONDS]
    check.py OUTDIR gecko URL [SECONDS]

The frames come from the stand-in producer, or from Gecko driven by
../host.py.  GECKO_* environment variables reach Gecko with the prefix
stripped.  Leaves niri.log, viewer.log, producer.log and shot-N.png in
OUTDIR.  The nested niri opens a window on the desktop while this runs.
"""
import glob, json, os, shutil, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
VIEWER = f"{HERE}/build/viewer"
PRODUCER = f"{HERE}/build/producer"
HOST = f"{HERE}/../host.py"
GECKO = f"{HERE}/../../../../obj-emacs/dist/bin/gecko-emacs"

CONFIG = """
hotkey-overlay { skip-at-startup; }
prefer-no-csd
layout { gaps 0; focus-ring { off; }; border { off; }; }
"""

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
url = rest.pop(0) if kind == "gecko" else None
seconds = float(rest[0]) if rest else 20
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
try:
    with open(f"{out}/niri.log", "w") as log:
        procs.append(subprocess.Popen(
            ["niri", "-c", config],
            env=dict(env, XDG_RUNTIME_DIR=runtime,
                     WAYLAND_DISPLAY=os.path.join(real_runtime, os.environ["WAYLAND_DISPLAY"])),
            stdout=log, stderr=log))
    niri_socket = wait_for(lambda: glob.glob(f"{runtime}/niri.*.sock"), "niri socket")[0]
    display = os.path.basename(niri_socket).split(".")[1]
    inner = dict(env, XDG_RUNTIME_DIR=runtime, WAYLAND_DISPLAY=display, NIRI_SOCKET=niri_socket)
    with open(f"{out}/viewer.log", "w") as log:
        procs.append(subprocess.Popen([VIEWER, frames], env=inner, stdout=log, stderr=subprocess.STDOUT))
    wait_for(lambda: os.path.exists(frames), "frames socket")
    with open(f"{out}/producer.log", "w") as log:
        if kind == "gecko":
            # Gecko gets no Wayland display at all.
            gecko_env = {k: v for k, v in env.items() if k != "WAYLAND_DISPLAY"}
            gecko_env.update(MOZ_HEADLESS="1", EMACS_GECKO_FRAMES=frames)
            gecko_env.update({k[6:]: v for k, v in os.environ.items() if k.startswith("GECKO_")})
            producer = subprocess.Popen(
                [sys.executable, "-I", HOST, GECKO, url, "--seconds", str(seconds)],
                env=gecko_env, stdout=log, stderr=subprocess.STDOUT)
        else:
            producer = subprocess.Popen([PRODUCER, frames, "1024", "768"],
                                        env={k: v for k, v in env.items() if k != "WAYLAND_DISPLAY"},
                                        stdout=log, stderr=subprocess.STDOUT)
        procs.append(producer)
    time.sleep(seconds * 0.7)
    windows = json.loads(subprocess.run(["niri", "msg", "-j", "windows"], env=inner,
                                        capture_output=True, text=True).stdout or "[]")
    print("windows:", [(w["id"], w.get("title"), w.get("app_id")) for w in windows])
    for w in windows:
        shot = f"{out}/shot-{w['id']}.png"
        r = subprocess.run(["niri", "msg", "action", "screenshot-window", "--id", str(w["id"]),
                            "--path", shot], env=inner, capture_output=True, text=True)
        print("screenshot:", shot, r.returncode, r.stderr.strip())
    time.sleep(1)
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
