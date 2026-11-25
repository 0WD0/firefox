/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * The extensions that come with the application: each directory of
 * builtin-addons/ in it is an unpacked extension, installed as a built-in
 * one, as the desktop's own, so it needs no signature and the update
 * service leaves it alone.  It is installed again when its version changes,
 * and a profile's copy from addons.mozilla.org with the same ID takes its
 * place while that copy is installed.
 */

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  AddonManager: "resource://gre/modules/AddonManager.sys.mjs",
});

export class EmacsBuiltinAddons {
  QueryInterface = ChromeUtils.generateQI(["nsIObserver"]);

  observe(_subject, topic) {
    if (topic == "profile-after-change") {
      this.#install().catch(console.error);
    }
  }

  async #install() {
    // The application is unpacked, so resource://gre/ is its directory.
    const directory = PathUtils.join(
      Services.dirsvc.get("GreD", Ci.nsIFile).path,
      "builtin-addons"
    );
    if (!(await IOUtils.exists(directory))) {
      return;
    }
    for (const path of await IOUtils.getChildren(directory)) {
      const manifest = await IOUtils.readJSON(
        PathUtils.join(path, "manifest.json")
      );
      await lazy.AddonManager.maybeInstallBuiltinAddon(
        manifest.browser_specific_settings.gecko.id,
        manifest.version,
        `resource://gre/builtin-addons/${PathUtils.filename(path)}/`
      );
    }
  }
}
