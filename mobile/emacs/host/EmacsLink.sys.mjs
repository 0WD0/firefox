/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * Opens links in new pages of the host's: those clicked with a modifier or
 * the middle button, which Gecko leaves to the front end, as Firefox's
 * ClickHandler does, and those the host's link hints pick to.  The host
 * hears of them as the event Emacs:OpenLink {uri, where} of the session,
 * WHERE being "foreground", "background" or "window".
 */

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  BrowserUtils: "resource://gre/modules/BrowserUtils.sys.mjs",
});

export class EmacsLinkChild extends JSWindowActorChild {
  // A chromelinkclick event, which carries the click.
  handleEvent({ sourceEvent: event }) {
    if (event.defaultPrevented || event.button >= 2) {
      return;
    }
    // Middle clicks in fields paste.
    const target = event.composedTarget;
    if (
      target.isContentEditable ||
      target.ownerDocument?.designMode == "on" ||
      HTMLInputElement.isInstance(target) ||
      HTMLTextAreaElement.isInstance(target)
    ) {
      return;
    }
    const document = event.originalTarget.ownerDocument;
    if (
      !document ||
      (!event.isTrusted && !document.hasValidTransientUserGestureActivation)
    ) {
      return;
    }
    const [href, , principal] =
      lazy.BrowserUtils.hrefAndLinkNodeForClickEvent(event);
    const where = lazy.BrowserUtils.whereToOpenLink(event);
    if (!href || !["tab", "tabshifted", "window"].includes(where)) {
      return;
    }
    if (!event.isTrusted) {
      // One gesture opens one link.
      document.consumeTransientUserGestureActivation();
    }
    // Nested links open once.
    event.preventMultipleActions();
    this.open(
      href,
      principal,
      where == "window"
        ? "window"
        : (where == "tab") ==
            Services.prefs.getBoolPref("browser.tabs.loadInBackground")
          ? "background"
          : "foreground"
    );
  }

  /**
   * Opens HREF, a link in a document of PRINCIPAL, in a new page WHERE.
   */
  open(href, principal, where) {
    if (Services.io.extractScheme(href) == "javascript") {
      return;
    }
    try {
      Services.scriptSecurityManager.checkLoadURIStrWithPrincipal(
        principal,
        href
      );
    } catch (e) {
      return;
    }
    this.sendAsyncMessage("open", { uri: href, where });
  }
}

/**
 * Has WINDOW, a session's, open links in new pages as the desktop's windows
 * do for the code of the front end, the DevTools' among it:
 * openWebLinkIn(url, where, params) a link of the web, which loads only
 * what its params.triggeringPrincipal, or else a page of no site, may,
 * and openTrustedLinkIn the front end's own.  WHERE "window" is a window
 * of its own, and else params.inBackground says whether it is in front.
 */
export function openLinksIn(window) {
  const open = (url, where, params = {}) =>
    window.WindowEventDispatcher.sendRequest("Emacs:OpenLink", {
      uri: url,
      where:
        where == "window"
          ? "window"
          : params.inBackground
            ? "background"
            : "foreground",
    });
  window.openWebLinkIn = (url, where, params = {}) => {
    try {
      Services.scriptSecurityManager.checkLoadURIStrWithPrincipal(
        params.triggeringPrincipal ??
          Services.scriptSecurityManager.createNullPrincipal({}),
        url,
        Ci.nsIScriptSecurityManager.DISALLOW_INHERIT_PRINCIPAL
      );
    } catch (e) {
      return;
    }
    open(url, where, params);
  };
  window.openTrustedLinkIn = open;
}

export class EmacsLinkParent extends JSWindowActorParent {
  receiveMessage({ data }) {
    // The dispatcher of the session's window speaks for it.
    this.browsingContext.top.embedderElement?.ownerDocument.defaultView.WindowEventDispatcher.sendRequest(
      "Emacs:OpenLink",
      data
    );
  }
}
