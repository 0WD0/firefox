/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * Gives the host what a security key needs from the user during a page's
 * WebAuthn request, as Firefox's front-end does on the desktop: the
 * "webauthn-prompt" notifications of authenticator-rs (and of
 * WebAuthnService for attestation) become events of the session the
 * request comes from.
 *
 * Gecko to host:
 *   Emacs:WebAuthn {tid, origin, prompt}
 *       PROMPT is the notification's, such as {type: "presence"},
 *       {type: "pin-invalid", retries} or {type: "select-sign-result",
 *       entities: [{name, displayName}]}; see BrowserPromptType in
 *       authrs_bridge.  "cancel" ends the request TID.  Those that need an
 *       answer come with a callback: "pin-required" and "pin-invalid" take
 *       the PIN, "select-sign-result" the index of the account,
 *       "attestation-consent" whether the page may know which key it is.
 *       An error reply cancels the request.
 * Host to Gecko, on the runtime's dispatcher:
 *   Emacs:WebAuthn:Cancel {tid}
 */

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  EventDispatcher: "resource://gre/modules/Messaging.sys.mjs",
});

const service = () =>
  Cc["@mozilla.org/webauthn/service;1"].getService(Ci.nsIWebAuthnService);

const ANSWERS = {
  "pin-required": (tid, pin) => service().pinCallback(tid, pin),
  "pin-invalid": (tid, pin) => service().pinCallback(tid, pin),
  "select-sign-result": (tid, index) => service().selectionCallback(tid, index),
  "attestation-consent": (tid, consent) =>
    service().setHasAttestationConsent(tid, consent),
};

export class EmacsWebAuthn {
  QueryInterface = ChromeUtils.generateQI([
    "nsIObserver",
    "nsIGeckoViewEventListener",
  ]);

  // The session of each request under way, as the prompt that ends a
  // request does not say which page it comes from.
  #dispatchers = new Map();

  observe(subject, topic, data) {
    if (topic == "profile-after-change") {
      Services.obs.addObserver(this, "webauthn-prompt");
      lazy.EventDispatcher.instance.registerListener(this, [
        "Emacs:WebAuthn:Cancel",
      ]);
      return;
    }
    const { tid, origin, browsingContextId, prompt } = JSON.parse(data);
    let dispatcher = this.#dispatchers.get(tid);
    if (!dispatcher) {
      const window =
        browsingContextId &&
        BrowsingContext.get(browsingContextId)?.topChromeWindow;
      if (!window) {
        return;
      }
      dispatcher = lazy.EventDispatcher.for(window);
      this.#dispatchers.set(tid, dispatcher);
    }
    if (prompt.type == "cancel") {
      this.#dispatchers.delete(tid);
    }
    const message = { tid, origin, prompt };
    const answer = ANSWERS[prompt.type];
    if (!answer) {
      dispatcher.sendRequest("Emacs:WebAuthn", message);
      return;
    }
    dispatcher.sendRequestForResult("Emacs:WebAuthn", message).then(
      result => answer(tid, result),
      () => service().cancel(tid)
    );
  }

  onEvent(event, data) {
    service().cancel(data.tid);
  }
}
