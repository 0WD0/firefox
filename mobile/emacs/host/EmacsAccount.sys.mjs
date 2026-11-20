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
 */

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  EnsureFxAccountsWebChannel:
    "resource://gre/modules/FxAccountsWebChannel.sys.mjs",
  EventDispatcher: "resource://gre/modules/Messaging.sys.mjs",
  FxAccounts: "resource://gre/modules/FxAccounts.sys.mjs",
  UIState: "resource://services-sync/UIState.sys.mjs",
  Weave: "resource://services-sync/main.sys.mjs",
  WeaveService: "moz-src:///services/sync/Weave.sys.mjs",
  getFxAccountsSingleton: "resource://gre/modules/FxAccounts.sys.mjs",
});

const EVENTS = [
  "Emacs:Account:State",
  "Emacs:Account:SignIn",
  "Emacs:Account:Manage",
  "Emacs:Account:Sync",
  "Emacs:Account:SignOut",
];

export class EmacsAccount {
  QueryInterface = ChromeUtils.generateQI([
    "nsIObserver",
    "nsIGeckoViewEventListener",
  ]);

  observe(subject, topic) {
    switch (topic) {
      case "profile-after-change":
        lazy.EventDispatcher.instance.registerListener(this, EVENTS);
        Services.obs.addObserver(this, lazy.UIState.ON_UPDATE);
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
      case lazy.UIState.ON_UPDATE:
        lazy.EventDispatcher.instance.sendRequest(
          "Emacs:Account",
          this.#state()
        );
    }
  }

  #state() {
    const { status, email, syncing, lastSync } = lazy.UIState.get();
    const state = {
      status,
      syncing: !!syncing,
      engines: [],
      device: lazy.getFxAccountsSingleton().device.getLocalName(),
    };
    if (email) {
      state.email = email;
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
      callback.onSuccess(await this.#handle(event));
    } catch (error) {
      callback.onError(String(error));
    }
  }

  async #handle(event) {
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
      case "Emacs:Account:Sync":
        await lazy.WeaveService.whenLoaded();
        await lazy.Weave.Service.sync({ why: "user" });
        return this.#state();
      case "Emacs:Account:SignOut":
        await accounts.signOut();
        return this.#state();
    }
    throw new Error(`Unknown event ${event}`);
  }
}
