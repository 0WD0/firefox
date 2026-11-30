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
// Extensions update from addons.mozilla.org, which answers only for the
// application IDs it knows: the versions it has for Firefox are ours.
pref("extensions.update.url", "https://versioncheck.addons.mozilla.org/update/VersionCheck.php?reqVersion=%REQ_VERSION%&id=%ITEM_ID%&version=%ITEM_VERSION%&maxAppVersion=%ITEM_MAXAPPVERSION%&status=%ITEM_STATUS%&appID={ec8030f7-c20a-464f-9b0e-13a3a9e97384}&appVersion=%APP_VERSION%&appOS=%APP_OS%&appABI=%APP_ABI%&locale=%APP_LOCALE%&currentAppVersion=%CURRENT_APP_VERSION%&updateType=%UPDATE_TYPE%&compatMode=%COMPATIBILITY_MODE%");
pref("extensions.update.background.url", "https://versioncheck-bg.addons.mozilla.org/update/VersionCheck.php?reqVersion=%REQ_VERSION%&id=%ITEM_ID%&version=%ITEM_VERSION%&maxAppVersion=%ITEM_MAXAPPVERSION%&status=%ITEM_STATUS%&appID={ec8030f7-c20a-464f-9b0e-13a3a9e97384}&appVersion=%APP_VERSION%&appOS=%APP_OS%&appABI=%APP_ABI%&locale=%APP_LOCALE%&currentAppVersion=%CURRENT_APP_VERSION%&updateType=%UPDATE_TYPE%&compatMode=%COMPATIBILITY_MODE%");
pref("extensions.getAddons.cache.enabled", true);
pref("extensions.getAddons.get.url", "https://services.addons.mozilla.org/api/v4/addons/search/?guid=%IDS%&lang=%LOCALE%");

// The pool's buffers are whole views, not the native compositor's tiles, and
// a view drawing at full speed reuses three of them.
pref("gfx.webrender.compositor.surface-pool-size", 8);

pref("media.geckoview.autoplay.request", true);
// GeckoViewProgress reads this without a default.
pref("page_load.progressbar_completion", 2);
pref("toolkit.telemetry.unified", false);

pref("browser.dom.window.dump.enabled", true);
pref("devtools.console.stdout.chrome", true);

// Remote debugging is a setting of the runtime that Emacs turns on, as
// GeckoView's are, and each connection is asked about; builds that are
// not official have it on, and allow connections unasked.
pref("devtools.debugger.remote-enabled", false);
pref("devtools.debugger.prompt-connection", true);
// The DevTools ask the host for responsive design mode.
pref("devtools.responsive.embedder.enabled", true);

// The account, as on the desktop: signing in is a page of the account
// server, which hands the outcome over through a WebChannel.
pref("identity.fxaccounts.enabled", true);
pref("identity.fxaccounts.remote.root", "https://accounts.firefox.com/");
pref("identity.fxaccounts.contextParam", "oauth_webchannel_v1");
pref("identity.fxaccounts.remote.profile.uri", "https://profile.accounts.firefox.com/v1");
pref("identity.fxaccounts.remote.oauth.uri", "https://oauth.accounts.firefox.com/v1");
pref("identity.fxaccounts.pairing.enabled", false);
pref("identity.fxaccounts.autoconfig.uri", "");
pref("identity.sync.tokenserver.uri", "https://token.services.mozilla.com/1.0/sync/1.5");
pref("identity.fxaccounts.commands.missed.fetch_interval", 86400);

// GeckoView's debug log has the logins it offers to fill in, passwords and all.
pref("geckoview.logging", "Warn");

// As the desktop's and GeckoView's applications set it: a page opens no
// window the user did not ask for.
pref("dom.disable_open_during_load", true);
// The host picks colors, not a panel of Gecko's.
pref("dom.forms.html_color_picker.enabled", false);

// What GeckoView's applications set in geckoview-prefs.js and holds off
// Android too; the toolkit's own defaults are those of a build for tests.
pref("dom.disable_window_move_resize", true);
// Only signed extensions, and none with privileged experiment APIs.
pref("xpinstall.signatures.required", true);
pref("extensions.langpacks.signatures.required", true);
pref("extensions.experiments.enabled", false);
pref("xpinstall.whitelist.add", "https://addons.mozilla.org");
// Unset, an extension gets the optional permissions it asks for unasked.
pref("extensions.webextOptionalPermissionPrompts", true);
pref("extensions.dataCollectionPermissions.enabled", true);
pref("extensions.webextensions.early_background_wakeup_on_request", true);
pref("extensions.update.enabled", true);
pref("extensions.update.interval", 86400);

// The clipboard is Gecko's own memory here, which keeps text and pictures
// only; what was put there last has the rest, such as a file to paste.
pref("widget.clipboard.use-cached-data.enabled", true);
