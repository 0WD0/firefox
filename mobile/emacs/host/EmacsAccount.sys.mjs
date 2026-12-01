/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * The user's Mozilla account and what it syncs, for the host: what the
 * desktop's front-end does with services/fxaccounts and services/sync.
 * Signing in is a page of the account server, which the host opens like any
 * other; the page hands the outcome to FxAccountsWebChannel.
 *
 * Host to Gecko, on the runtime's dispatcher, each with a callback:
 *   Emacs:Account:State -> state
 *   Emacs:Account:SignIn -> {uri}
 *       The page to sign in at.
 *   Emacs:Account:Manage -> {uri}
 *       The account's settings at the server.
 *   Emacs:Account:Devices -> {devices: [{id, name, type}]}
 *       Other devices that can receive a tab.
 *   Emacs:Account:SendTab {deviceId, url, title, private}
 *       Sends the page to the selected device.
 *   Emacs:Account:Sync
 *       Syncs now.
 *   Emacs:Account:SignOut
 *       Disconnects the account; what was synced stays.
 * Gecko to host, on the runtime's dispatcher:
 *   Emacs:Account state
 *       Whenever it changes.  STATE is {status, email, device, syncing,
 *       lastSync, engines, problem}: DEVICE is the name the account's other
 *       devices see this one by, STATUS is "not_configured", "signed_in",
 *       "not_verified" or "login_failed", LASTSYNC is in milliseconds since
 *       the epoch or absent, ENGINES the names of what syncs, PROBLEM Sync's
 *       codes for what failed the last time, if anything did.
 *   Emacs:Account:Tabs {tabs: [{uri, title, private, sender}]}
 *       Pages sent to this device. SENDER is the device name, if known.
 */

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  BrowserUtils: "resource://gre/modules/BrowserUtils.sys.mjs",
  EnsureFxAccountsWebChannel:
    "resource://gre/modules/FxAccountsWebChannel.sys.mjs",
  EventDispatcher: "resource://gre/modules/Messaging.sys.mjs",
  FxAccounts: "resource://gre/modules/FxAccounts.sys.mjs",
  UIState: "resource://services-sync/UIState.sys.mjs",
  Utils: "resource://services-sync/util.sys.mjs",
  Weave: "resource://services-sync/main.sys.mjs",
  WeaveService: "moz-src:///services/sync/Weave.sys.mjs",
  getFxAccountsSingleton: "resource://gre/modules/FxAccounts.sys.mjs",
});

const EVENTS = [
  "Emacs:Account:State",
  "Emacs:Account:SignIn",
  "Emacs:Account:Manage",
  "Emacs:Account:Devices",
  "Emacs:Account:SendTab",
  "Emacs:Account:Sync",
  "Emacs:Account:SignOut",
];

function syncAccountId() {
  const { status, syncEnabled, uid } = lazy.UIState.get();
  return status == lazy.UIState.STATUS_SIGNED_IN && syncEnabled ? uid : null;
}

async function sendTabTargets(accounts) {
  if (!syncAccountId()) {
    throw new Error(
      "Sign in to a Mozilla account with Sync enabled to send a tab"
    );
  }
  await accounts.device.refreshDeviceList();
  return accounts.device.recentDeviceList
    .filter(
      device =>
        !device.isCurrentDevice &&
        accounts.commands.sendTab.isDeviceCompatible(device)
    )
    .sort((a, b) => b.lastAccessTime - a.lastAccessTime);
}

export class EmacsAccount {
  QueryInterface = ChromeUtils.generateQI([
    "nsIObserver",
    "nsIGeckoViewEventListener",
  ]);

  #startupAccount;
  #polls = new Map();

  observe(subject, topic) {
    switch (topic) {
      case "profile-after-change":
        lazy.EventDispatcher.instance.registerListener(this, EVENTS);
        Services.obs.addObserver(this, lazy.UIState.ON_UPDATE);
        Services.obs.addObserver(this, "fxaccounts:commands:open-uri");
        lazy.UIState.isReady();
        // The page that signs in needs its channel before it loads, and an
        // account that is configured syncs without being asked.
        lazy.EnsureFxAccountsWebChannel();
        lazy.WeaveService.init();
        // The account's device hears of its commands through the push
        // service, which the desktop's front-end starts.
        Cc["@mozilla.org/push/Service;1"]
          .getService(Ci.nsIPushService)
          .wrappedJSObject.ensureReady();
        return;
      case lazy.UIState.ON_UPDATE: {
        const uid = syncAccountId();
        if (!uid) {
          this.#startupAccount = null;
        } else if (uid != this.#startupAccount && !this.#polls.has(uid)) {
          this.#pollTabs(uid).catch(error =>
            console.warn("Could not check for tabs sent to this device", error)
          );
        }
        lazy.EventDispatcher.instance.sendRequest(
          "Emacs:Account",
          this.#state()
        );
        break;
      }
      case "fxaccounts:commands:open-uri": {
        const tabs = subject.wrappedJSObject.object
          .filter(({ uri }) => /^https?:\/\//i.test(uri))
          .map(({ uri, title, private: isPrivate, sender }) => ({
            uri,
            title: title || "",
            private: !!isPrivate,
            sender: sender?.name || "",
          }));
        if (tabs.length) {
          lazy.EventDispatcher.instance.sendRequest("Emacs:Account:Tabs", {
            tabs,
          });
        }
        break;
      }
    }
  }

  async #pollTabs(uid) {
    // Push also reads and then advances the device's command index. Join its
    // queue so a notification arriving during recovery cannot open a tab twice.
    if (!this.#polls.has(uid)) {
      const queue = Cc["@mozilla.org/fxaccounts/push;1"].getService(
        Ci.nsISupports
      ).wrappedJSObject.asyncObserver;
      const poll = Promise.withResolvers();
      this.#polls.set(uid, poll.promise);
      queue.enqueueCall(async () => {
        try {
          if (syncAccountId() == uid) {
            const accounts = lazy.getFxAccountsSingleton();
            if (!(await accounts.device.getLocalId())) {
              throw new Error(
                "This device is not registered with the Mozilla account"
              );
            }
            await accounts.commands.pollDeviceCommands();
            this.#startupAccount = uid;
            lazy.Weave.Service.scheduler.missedFxACommandsLastFetch =
              Math.round(Date.now() / 1000);
          }
          poll.resolve();
        } catch (error) {
          poll.reject(error);
        } finally {
          this.#polls.delete(uid);
        }
      });
    }
    return this.#polls.get(uid);
  }

  #state() {
    const { status, email, uid, syncing, lastSync } = lazy.UIState.get();
    const state = {
      status,
      syncing: !!syncing,
      engines: [],
      device: lazy.getFxAccountsSingleton().device.getLocalName(),
    };
    if (email) {
      state.email = email;
    }
    if (uid) {
      state.uid = uid;
    }
    if (lastSync) {
      state.lastSync = lastSync.getTime();
    }
    if (status == lazy.UIState.STATUS_SIGNED_IN) {
      state.engines = lazy.Weave.Service.engineManager
        .getEnabled()
        .map(engine => engine.name);
      // What went wrong the last time, in Sync's own words.
      const { service, sync, login, engines } = lazy.Weave.Status;
      const failed = Object.entries(engines)
        .filter(([, code]) => code != "success.engine")
        .map(([name, code]) => `${name}: ${code}`);
      if (service != "success.status_ok") {
        state.problem = [service, sync, login, ...failed]
          .filter(code => code && !code.startsWith("success."))
          .join(", ");
      }
    }
    return state;
  }

  async onEvent(event, data, callback) {
    try {
      callback.onSuccess(await this.#handle(event, data));
    } catch (error) {
      callback.onError(String(error));
    }
  }

  async #handle(event, data) {
    const accounts = lazy.getFxAccountsSingleton();
    switch (event) {
      case "Emacs:Account:State":
        return this.#state();
      case "Emacs:Account:SignIn":
        return {
          uri: await lazy.FxAccounts.config.promiseConnectAccountURI(
            "sync",
            "emacs"
          ),
        };
      case "Emacs:Account:Manage":
        return {
          uri: await lazy.FxAccounts.config.promiseManageURI("emacs"),
        };
      case "Emacs:Account:Devices": {
        const targets = await sendTabTargets(accounts);
        return {
          devices: targets.map(({ id, name, type }) => ({ id, name, type })),
        };
      }
      case "Emacs:Account:SendTab": {
        const uri = lazy.BrowserUtils.getShareableURL(
          Services.io.newURI(data.url)
        );
        if (!uri || !(uri.schemeIs("http") || uri.schemeIs("https"))) {
          throw new Error("This address cannot be sent to another device");
        }
        const targets = await sendTabTargets(accounts);
        const device = targets.find(target => target.id == data.deviceId);
        if (!device) {
          throw new Error(
            "The selected device is no longer available to receive tabs"
          );
        }
        if (lazy.Utils.mpLocked() && !lazy.Utils.ensureMPUnlocked()) {
          throw new Error("Unlock the primary password to send a tab");
        }
        const report = await accounts.commands.sendTab.send([device], {
          url: uri.spec,
          title: data.title || "",
          private: !!data.private,
        });
        if (report.failed.length) {
          throw report.failed[0].error;
        }
        return {};
      }
      case "Emacs:Account:Sync": {
        await lazy.WeaveService.whenLoaded();
        const uid = syncAccountId();
        await Promise.all([
          lazy.Weave.Service.sync({ why: "user" }),
          uid && this.#pollTabs(uid),
        ]);
        return this.#state();
      }
      case "Emacs:Account:SignOut":
        await accounts.signOut();
        return this.#state();
    }
    throw new Error(`Unknown event ${event}`);
  }
}
