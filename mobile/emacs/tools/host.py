#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.

"""Stand-in host: start Gecko, open one session, load a URL, log the protocol.

    host.py OBJDIR/dist/bin/BINARY https://example.org

Each line of output is one protocol message: `<` from Gecko, `>` to Gecko.
"""

import argparse
import json
import os
import select
import socket
import subprocess
import sys
import tempfile
import time

MODULES = [
    "GeckoViewContent",
    "GeckoViewNavigation",
    "GeckoViewProgress",
    "GeckoViewScroll",
    "GeckoViewSettings",
    "GeckoViewTab",
]

# GeckoViewSettings and GeckoViewNavigation read these without defaults: a
# missing userAgentOverride becomes the user agent "undefined", a missing
# allowJavascript turns scripts off, and sessionContextId must be null, not
# absent.
SETTINGS = {
    "sessionContextId": None,
    "unsafeSessionContextId": None,
    "userAgentOverride": None,
    "userAgentMode": 0,
    "allowJavascript": True,
    "displayMode": 0,
    "viewportMode": 0,
    "useTrackingProtection": False,
    "suspendMediaWhenInactive": False,
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("url")
    parser.add_argument("--seconds", type=float, default=30)
    parser.add_argument("--profile")
    args = parser.parse_args()

    work = tempfile.mkdtemp(prefix="gecko-host-")
    path = os.path.join(work, "host.sock")
    server = socket.socket(socket.AF_UNIX)
    server.bind(path)
    server.listen(1)

    profile = args.profile or os.path.join(work, "profile")
    os.makedirs(profile, exist_ok=True)
    gecko = subprocess.Popen(
        [args.binary, "--profile", profile, "--no-remote"],
        env={**os.environ, "EMACS_GECKO_SOCKET": path},
    )
    server.settimeout(args.seconds)
    conn, _ = server.accept()

    def send(message):
        print(">", json.dumps(message, ensure_ascii=False), flush=True)
        conn.sendall((json.dumps(message) + "\n").encode())

    send(
        {
            "t": "open",
            "id": "s1",
            "width": 1024,
            "height": 768,
            "initData": {
                "settings": SETTINGS,
                "modules": {name: True for name in MODULES},
            },
        }
    )
    send(
        {
            "t": "event",
            "d": "view:s1",
            "e": "GeckoView:LoadUri",
            "data": {"uri": args.url, "flags": 0},
            "cb": 1,
        }
    )

    deadline = time.monotonic() + args.seconds
    conn.settimeout(None)
    pending = b""
    while (left := deadline - time.monotonic()) > 0:
        if not select.select([conn], [], [], left)[0]:
            break
        chunk = conn.recv(65536)
        if not chunk:
            break
        *lines, pending = (pending + chunk).split(b"\n")
        for line in lines:
            print("<", line.decode()[:400], flush=True)

    gecko.terminate()
    gecko.wait()


if __name__ == "__main__":
    sys.exit(main())
