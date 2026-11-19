#filter dumbComments emptyLines substitution

// -*- Mode: javascript; tab-width: 2; indent-tabs-mode: nil; js-indent-level: 2 -*-
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.

// Session windows are opened by the host channel, never by the default
// command-line handler, so toolkit.defaultChromeURI stays unset.

// Keep a content process around between sessions.
pref("dom.ipc.keepProcessesAlive.web", 1);
pref("dom.ipc.keepProcessesAlive.extension", 1);

pref("extensions.autoDisableScopes", 15);
pref("extensions.enabledScopes", 5);
pref("extensions.installDistroAddons", false);
pref("extensions.strictCompatibility", false);

// The pool's buffers are whole views, not the native compositor's tiles, and
// a view drawing at full speed reuses three of them.
pref("gfx.webrender.compositor.surface-pool-size", 8);

pref("media.geckoview.autoplay.request", true);
// GeckoViewProgress reads this without a default.
pref("page_load.progressbar_completion", 2);
pref("toolkit.telemetry.unified", false);

pref("browser.dom.window.dump.enabled", true);
pref("devtools.console.stdout.chrome", true);
