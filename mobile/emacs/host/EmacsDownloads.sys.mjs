/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * Downloads, for the host: Gecko's own, as the desktop has them, of which
 * the host is the view, and which it asks where to save.  A download is
 *
 *   {id, url, path, state, current, total, speed, start, error}
 *
 * with STATE one of "running", "paused", "cancelled", "failed", "blocked",
 * "done" and "deleted", the last being one whose file is gone; CURRENT and
 * TOTAL in bytes, TOTAL null while unknown; SPEED in bytes a second; START
 * in seconds since the epoch.  The ones of earlier runs come from the
 * history.  The host sends the runtime
 *
 *   Emacs:Downloads:List -> [download]
 *       All of them.  Only after it are the events below sent.
 *   Emacs:Downloads:Start {url, path, unique?}
 *       Downloads URL to the file PATH, or with UNIQUE one named after it
 *       so as to be no file there is.
 *   Emacs:Downloads:Do {id, action}
 *       ACTION is "cancel", which keeps nothing; "pause"; "resume", which
 *       also tries anew one that failed or was cancelled; "unblock", for
 *       one Gecko kept from the user; "delete", which removes its file;
 *       "remove", which takes it off the list and out of the history.
 *
 * and is sent
 *
 *   Emacs:Downloads:Where {url, name} -> {path, unique?} | null
 *       Asks for the file to save URL to, which suggests NAME; null cancels
 *       it.  With UNIQUE the name changes so as to be of no file there is.
 *   Emacs:Downloads:Changed download
 *       It is new, or not as it was.
 *   Emacs:Downloads:Removed {id}
 */

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  DownloadHistory: "resource://gre/modules/DownloadHistory.sys.mjs",
  DownloadPaths: "resource://gre/modules/DownloadPaths.sys.mjs",
  Downloads: "resource://gre/modules/Downloads.sys.mjs",
  EventDispatcher: "resource://gre/modules/Messaging.sys.mjs",
  FileUtils: "resource://gre/modules/FileUtils.sys.mjs",
  PlacesUtils: "resource://gre/modules/PlacesUtils.sys.mjs",
});

// What asks the user about a download on the desktop: Gecko has the host
// say where it goes, and nothing else.
class Dialog {
  QueryInterface = ChromeUtils.generateQI(["nsIHelperAppLauncherDialog"]);

  show(launcher) {
    launcher.promptForSaveDestination();
  }

  async promptForSaveToFileAsync(launcher, _context, name) {
    let file = null;
    try {
      const where = await lazy.EventDispatcher.instance.sendRequestForResult(
        "Emacs:Downloads:Where",
        { url: launcher.source.spec, name }
      );
      if (where) {
        file = new lazy.FileUtils.File(where.path);
        if (where.unique) {
          file = lazy.DownloadPaths.createNiceUniqueFile(file);
        }
      }
    } catch (error) {
      console.error(error);
    }
    launcher.saveDestinationAvailable(file);
  }
}

export class EmacsDownloads {
  QueryInterface = ChromeUtils.generateQI(["nsIObserver"]);

  #ids = new Map();
  #last = 0;
  #list = null;

  observe() {
    Components.manager
      .QueryInterface(Ci.nsIComponentRegistrar)
      .registerFactory(
        Components.ID("{6f2a1d0e-93b4-4c8a-a1f5-2e7c40b9d318}"),
        "",
        "@mozilla.org/helperapplauncherdialog;1",
        { createInstance: iid => new Dialog().QueryInterface(iid) }
      );
    lazy.EventDispatcher.instance.registerListener(
      {
        onEvent: (event, data, callback) =>
          this.#answer(event, data).then(
            answer => callback.onSuccess(answer),
            error => callback.onError(String(error))
          ),
      },
      ["Emacs:Downloads:List", "Emacs:Downloads:Start", "Emacs:Downloads:Do"]
    );
  }

  #describe(download) {
    if (!this.#ids.has(download)) {
      this.#ids.set(download, ++this.#last);
    }
    const { error } = download;
    return {
      id: this.#ids.get(download),
      url: download.source.url,
      path: download.target.path,
      state:
        download.deleted ||
        (download.succeeded && download.target.exists === false)
        ? "deleted"
        : download.succeeded
          ? "done"
          : download.hasBlockedData || error?.becauseBlocked
            ? "blocked"
            : error
              ? "failed"
              : !download.stopped
                ? "running"
                : download.hasPartialData
                  ? "paused"
                  : "cancelled",
      current: download.succeeded ? download.target.size : download.currentBytes,
      total: download.succeeded
        ? download.target.size
        : download.hasProgress
          ? download.totalBytes
          : null,
      speed: download.speed,
      start: download.startTime ? download.startTime / 1000 : 0,
      error: error?.message ?? null,
    };
  }

  #changed(download) {
    lazy.EventDispatcher.instance.sendRequest(
      "Emacs:Downloads:Changed",
      this.#describe(download)
    );
  }

  async #answer(event, data) {
    if (!this.#list) {
      this.#list = await lazy.DownloadHistory.getList({
        type: lazy.Downloads.ALL,
      });
      // The view is told at once of those there are, which the answer has.
      let listed = false;
      await this.#list.addView({
        onDownloadAdded: download => {
          // Whether its file is still there, and so that it can pause.
          download.refresh().catch(console.error);
          download.tryToKeepPartialData = true;
          if (listed) {
            this.#changed(download);
          }
        },
        onDownloadChanged: download => this.#changed(download),
        onDownloadRemoved: download => {
          lazy.EventDispatcher.instance.sendRequest("Emacs:Downloads:Removed", {
            id: this.#ids.get(download),
          });
          this.#ids.delete(download);
        },
      });
      listed = true;
    }
    if (event == "Emacs:Downloads:List") {
      return (await this.#list.getAll()).map(download =>
        this.#describe(download)
      );
    }
    if (event == "Emacs:Downloads:Start") {
      const { path } = data.unique
        ? lazy.DownloadPaths.createNiceUniqueFile(
            new lazy.FileUtils.File(data.path)
          )
        : data;
      // What there is of it is kept in a file of its own, to go on from.
      const download = await lazy.Downloads.createDownload({
        source: data.url,
        target: { path, partFilePath: path + ".part" },
      });
      download.tryToKeepPartialData = true;
      (await lazy.Downloads.getList(lazy.Downloads.ALL)).add(download);
      download.start().catch(() => {});
      return null;
    }
    const [download] = [...this.#ids].find(([, id]) => id == data.id);
    switch (data.action) {
      case "cancel":
        await download.cancel();
        await download.removePartialData();
        break;
      case "pause":
        await download.cancel();
        break;
      case "resume":
        download.start().catch(() => {});
        break;
      case "unblock":
        await download.unblock();
        break;
      case "delete":
        await download.manuallyRemoveData();
        break;
      case "remove":
        // As the desktop does: the history first, lest the list bring the
        // download back from it.
        await lazy.PlacesUtils.history.remove(download.source.url);
        await (await lazy.Downloads.getList(lazy.Downloads.ALL)).remove(
          download
        );
        await download.finalize(true);
        break;
    }
    return null;
  }
}
