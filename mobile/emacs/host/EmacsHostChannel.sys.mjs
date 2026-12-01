/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * Carries GeckoView's embedder protocol to the host over a Unix socket, as
 * one JSON object per line.  The socket path comes from EMACS_GECKO_SOCKET;
 * the host listens and Gecko connects.
 *
 * Gecko to host:
 *   {t:"event", d:DISPATCHER, e:EVENT, data, cb?}   cb asks for a reply
 *   {t:"reply", cb, ok, data}                       answers a host event
 *   {t:"opened", id, view}                          the session's window exists
 *   {t:"clipboard", text?, png?}                    a page copied TEXT, or
 *                                                   an image, PNG in base 64
 *   {t:"slept", id}                                 the session's window
 *                                                   is gone, as "sleep" asked
 * Host to Gecko:
 *   {t:"event", d:DISPATCHER, e:EVENT, data, cb?}
 *   {t:"reply", cb, ok, data}
 *   {t:"open", id, width, height, initData, private?}
 *   {t:"resize", id, width, height}
 *   {t:"close", id}
 *   {t:"sleep", id, quiet?}                         "close", after the
 *                                                   session said how it is
 *                                                   with GeckoView:StateUpdated;
 *                                                   not if QUIET and the page
 *                                                   is heard
 *   {t:"clipboard", text?, image?, type?, files?}   what pages read as copied:
 *                                                   TEXT, an IMAGE of the MIME
 *                                                   TYPE in base 64, or FILES
 *   {t:"page", id, op, cb?, ...}                    an operation in the page,
 *                                                   see EmacsCommand.sys.mjs
 *   {t:"zoom", id, zoom, text?}                     makes everything in the
 *                                                   page ZOOM times as large,
 *                                                   with TEXT only its text
 *
 * The keyboard, the pointer and the input method do not come this way but
 * over the frame channel.
 *
 * "open" makes a session window of the given size in CSS pixels, and "resize"
 * changes it; the frames that follow have the new size.  The view in
 * "opened" names the session's frames on the frame channel (frames.h); it is
 * 0 when Gecko shows the window itself.
 *
 * DISPATCHER is "" for the runtime, "view:ID" for a session, or a name
 * GeckoView asked for with EventDispatcher.byName.
 */

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  EventDispatcher: "resource://gre/modules/Messaging.sys.mjs",
  ExtensionParent: "resource://gre/modules/ExtensionParent.sys.mjs",
  NetUtil: "resource://gre/modules/NetUtil.sys.mjs",
  openLinksIn: "resource://gre/modules/EmacsLink.sys.mjs",
});

const VIEW_URL = "chrome://geckoview/content/geckoview.xhtml";

export class EmacsHostChannel {
  QueryInterface = ChromeUtils.generateQI([
    "nsIObserver",
    "nsIStreamListener",
    "nsIRequestObserver",
  ]);

  #output;
  #decoder = new TextDecoder();
  #pending = "";
  #callbacks = new Map();
  #lastCallback = 0;
  #views = new Map();
  #windows = new Map();
  // Host messages for a session whose window has not loaded yet, by view
  // name.  GeckoView's modules only start listening once the window has
  // loaded.
  #held = new Map();
  // True while a host event is being handed to Gecko, so that one nobody
  // listens for is reported back instead of echoed to the host.
  #injecting = false;
  // True while the host's clipboard is put into Gecko's.
  #copying = false;

  observe() {
    const path = Services.env.get("EMACS_GECKO_SOCKET");
    if (!path) {
      let nextId = 0;
      Services.startup.enterLastWindowClosingSurvivalArea();
      Services.geckoviewBridge.sink = (_dispatcher, event, _data, callback) => {
        if (event == "GeckoView:Test:NewTab") {
          const id = `standalone:${++nextId}`;
          const view = Services.geckoviewBridge.createView(
            `view:${id}`,
            JSON.stringify({
              settings: {
                sessionContextId: null,
                unsafeSessionContextId: null,
                userAgentOverride: null,
                userAgentMode: 0,
                allowJavascript: true,
                displayMode: 0,
                viewportMode: 0,
                useTrackingProtection: false,
                suspendMediaWhenInactive: false,
              },
              modules: {
                GeckoViewContent: true,
                GeckoViewNavigation: true,
                GeckoViewProgress: true,
                GeckoViewScroll: true,
                GeckoViewSettings: true,
                GeckoViewTab: true,
                GeckoViewPictureInPicture: true,
              },
            })
          );
          Services.ww.openWindow(
            null,
            VIEW_URL,
            id,
            "chrome,dialog=0,remote,resizable,width=1280,height=720",
            view
          );
          callback?.onSuccess(id);
        } else if (event == "GeckoView:OnLoadRequest") {
          callback?.onSuccess(false);
        } else {
          callback?.onError(`No listener for ${event}`);
        }
      };
      return;
    }
    // Session windows come and go; the host decides when Gecko exits.
    Services.startup.enterLastWindowClosingSurvivalArea();

    const file = Cc["@mozilla.org/file/local;1"].createInstance(Ci.nsIFile);
    file.initWithPath(path);
    const transport = Cc["@mozilla.org/network/socket-transport-service;1"]
      .getService(Ci.nsISocketTransportService)
      .createUnixDomainTransport(file);
    this.#output = Cc[
      "@mozilla.org/intl/converter-output-stream;1"
    ].createInstance(Ci.nsIConverterOutputStream);
    this.#output.init(
      transport.openOutputStream(Ci.nsITransport.OPEN_BLOCKING, 0, 0),
      "UTF-8"
    );
    const pump = Cc["@mozilla.org/network/input-stream-pump;1"].createInstance(
      Ci.nsIInputStreamPump
    );
    pump.init(transport.openInputStream(0, 0, 0), 0, 0, false);
    pump.asyncRead(this);

    Services.geckoviewBridge.sink = (dispatcher, event, data, callback) =>
      this.#toHost(dispatcher, event, data, callback);
    // What pages copy is the host's to keep; Gecko's clipboard is its own
    // memory.
    Services.obs.addObserver(() => {
      if (!this.#copying) {
        // Once the clipboard has all of it.
        Services.tm.dispatchToMainThread(() => this.#copied());
      }
    }, "headless-clipboard-set");
    // The DevTools' responsive design mode is the host's, for a page's
    // browser: see devtools/client/responsive/embedder.js.
    Services.obs.addObserver(
      (browser, _topic, size) =>
        browser.ownerDocument.defaultView.WindowEventDispatcher.sendRequest(
          "Emacs:Responsive",
          size ? JSON.parse(size) : { toggle: true }
        ),
      "devtools-responsive-request"
    );
    // GeckoView's part in extensions loads with the embedder's first
    // request about them, but a page of addons.mozilla.org installs one
    // without any, and then waits for the browser to have told the user.
    ChromeUtils.importESModule(
      "resource://gre/modules/GeckoViewWebExtension.sys.mjs"
    );
    Services.obs.addObserver(
      // Only the notice of a page's install waits to be answered.
      subject => subject.wrappedJSObject.callback?.(),
      "webextension-install-notify"
    );
    // The commands extensions declare are the host's to run too, on keys of
    // its own choosing, and their buttons are its to list.
    lazy.EventDispatcher.instance.registerListener(
      {
        onEvent: (event, data, callback) =>
          this.#extensionCommands(event, data).then(
            answer => callback.onSuccess(answer),
            error => callback.onError(String(error))
          ),
      },
      [
        "Emacs:Extensions:Commands",
        "Emacs:Extensions:RunCommand",
        "Emacs:Extensions:Actions",
      ]
    );
    // For the tests, which keep what Gecko writes: what the consoles of the
    // pages say, such as why Gecko would not let a page do something.
    if (Services.env.exists("EMACS_GECKO_CONSOLE")) {
      Services.console.registerListener({
        observe: message => dump(`console: ${message.message}\n`),
      });
    }
    // The child takes orders from here and says only whether the mouse
    // selected text, so web pages may have it.
    ChromeUtils.registerWindowActor("EmacsCommand", {
      parent: { esModuleURI: "resource://gre/modules/EmacsCommand.sys.mjs" },
      child: {
        esModuleURI: "resource://gre/modules/EmacsCommand.sys.mjs",
        events: {
          focusin: {},
          mouseup: { capture: true, mozSystemGroup: true },
        },
      },
      safeForUntrustedWebProcess: true,
    });
    ChromeUtils.registerWindowActor("EmacsLink", {
      parent: { esModuleURI: "resource://gre/modules/EmacsLink.sys.mjs" },
      child: {
        esModuleURI: "resource://gre/modules/EmacsLink.sys.mjs",
        events: { chromelinkclick: { capture: true, mozSystemGroup: true } },
      },
      allFrames: true,
      safeForUntrustedWebProcess: true,
    });
  }

  onStartRequest() {}

  onStopRequest() {
    Services.startup.quit(Ci.nsIAppStartup.eForceQuit);
  }

  onDataAvailable(request, stream, offset, count) {
    this.#pending += this.#decoder.decode(
      lazy.NetUtil.readInputStream(stream, count),
      { stream: true }
    );
    const lines = this.#pending.split("\n");
    this.#pending = lines.pop();
    for (const line of lines) {
      try {
        this.#fromHost(JSON.parse(line));
      } catch (e) {
        console.error("EmacsHostChannel:", line, e);
      }
    }
  }

  #send(message) {
    this.#output.writeString(JSON.stringify(message) + "\n");
    this.#output.flush();
  }

  // Tells the host what a page copied.
  #copied() {
    const message = { t: "clipboard" };
    for (const [name, flavor] of [["text", "text/plain"], ["png", "image/png"]]) {
      const transferable = Cc[
        "@mozilla.org/widget/transferable;1"
      ].createInstance(Ci.nsITransferable);
      transferable.init(null);
      transferable.addDataFlavor(flavor);
      const data = {};
      try {
        Services.clipboard.getData(
          transferable,
          Ci.nsIClipboard.kGlobalClipboard
        );
        transferable.getTransferData(flavor, data);
      } catch {
        continue;
      }
      if (data.value instanceof Ci.nsISupportsString) {
        message[name] = data.value.data;
      } else if (data.value instanceof Ci.nsIInputStream) {
        message[name] = btoa(
          lazy.NetUtil.readInputStreamToString(
            data.value,
            data.value.available()
          )
        );
      }
    }
    if ("text" in message || "png" in message) {
      this.#send(message);
    }
  }

  // Makes Gecko's clipboard what the host has, for pages to read.
  #copy({ text, image, type, files }) {
    const transferable = Cc["@mozilla.org/widget/transferable;1"].createInstance(
      Ci.nsITransferable
    );
    transferable.init(null);
    const add = (flavor, data) => {
      transferable.addDataFlavor(flavor);
      transferable.setTransferData(flavor, data);
    };
    if (text !== undefined) {
      const string = Cc["@mozilla.org/supports-string;1"].createInstance(
        Ci.nsISupportsString
      );
      string.data = text;
      add("text/plain", string);
    }
    if (image !== undefined) {
      const bytes = Uint8Array.from(atob(image), character =>
        character.charCodeAt(0)
      );
      add(
        "application/x-moz-nativeimage",
        Cc["@mozilla.org/image/tools;1"]
          .getService(Ci.imgITools)
          .decodeImageFromArrayBuffer(bytes.buffer, type)
      );
    }
    // A clipboard of Gecko's has one file.
    if (files?.length) {
      const file = Cc["@mozilla.org/file/local;1"].createInstance(Ci.nsIFile);
      file.initWithPath(files[0]);
      add("application/x-moz-file", file);
    }
    this.#copying = true;
    try {
      Services.clipboard.setData(
        transferable,
        null,
        Ci.nsIClipboard.kGlobalClipboard
      );
    } finally {
      this.#copying = false;
    }
  }

  #toHost(dispatcher, event, data, callback) {
    if (this.#injecting) {
      callback?.onError(`No listener for ${event}`);
      return;
    }
    const message = { t: "event", d: dispatcher, e: event, data };
    if (callback) {
      message.cb = ++this.#lastCallback;
      this.#callbacks.set(message.cb, callback);
    }
    this.#send(message);
  }

  async #extensionCommands(event, data) {
    if (event == "Emacs:Extensions:Commands") {
      const commands = [];
      for (const policy of WebExtensionPolicy.getActiveExtensions()) {
        for (const command of (await policy.extension?.shortcuts?.allCommands()) ??
          []) {
          commands.push({ ...command, extension: policy.id, title: policy.name });
        }
      }
      return { commands };
    }
    const { browserActionFor, pageActionFor, tabTracker } =
      lazy.ExtensionParent.apiManager.global;
    if (event == "Emacs:Extensions:Actions") {
      // The buttons of extensions as they are for the page with the keyboard.
      const tab = tabTracker.activeTab;
      const actions = [];
      for (const { id, name, extension } of WebExtensionPolicy.getActiveExtensions()) {
        for (const [kind, action] of [
          ["BrowserAction", browserActionFor?.(extension)],
          ["PageAction", pageActionFor?.(extension)],
        ]) {
          if (action?.isShownForTab(tab)) {
            const { title, badgeText } = action.getContextData(tab);
            actions.push({
              extension: id,
              kind,
              title: title || name,
              badge: badgeText || "",
            });
          }
        }
      }
      return { actions };
    }
    const { extension } = WebExtensionPolicy.getByID(data.extension);
    // The names a manifest gives the keys of its buttons.
    const action = {
      _execute_action: browserActionFor,
      _execute_browser_action: browserActionFor,
      _execute_page_action: pageActionFor,
    }[data.name]?.(extension);
    if (action) {
      action.openPopup(tabTracker.activeTab);
    } else {
      extension.shortcuts.onCommand(data.name);
    }
    return null;
  }

  #dispatcher(name) {
    if (!name) {
      return Services.geckoviewBridge;
    }
    return (
      this.#views.get(name) ?? Services.geckoviewBridge.getDispatcherByName(name)
    );
  }

  #toGecko(message) {
    const reply = ok => data =>
      this.#send({ t: "reply", cb: message.cb, ok, data });
    const callback =
      message.cb === undefined
        ? null
        : { onSuccess: reply(true), onError: reply(false) };
    this.#injecting = true;
    try {
      this.#dispatcher(message.d).dispatch(message.e, message.data, callback);
    } finally {
      this.#injecting = false;
    }
  }

  #fromHost(message) {
    const held = this.#held.get(
      message.t == "event" ? message.d : `view:${message.id}`
    );
    if (held && message.t != "open") {
      held.push(message);
      return;
    }
    switch (message.t) {
      case "reply": {
        const callback = this.#callbacks.get(message.cb);
        this.#callbacks.delete(message.cb);
        if (message.ok) {
          callback.onSuccess(message.data);
        } else {
          callback.onError(message.data);
        }
        break;
      }
      case "event":
        this.#toGecko(message);
        break;
      case "open": {
        const name = `view:${message.id}`;
        const view = Services.geckoviewBridge.createView(
          name,
          JSON.stringify(message.initData)
        );
        this.#views.set(name, view);
        this.#held.set(name, []);
        const window = Services.ww.openWindow(
          null,
          VIEW_URL,
          message.id,
          `chrome,dialog=0,remote,resizable,width=${message.width},height=${message.height}` +
            (message.private ? ",private" : ""),
          view
        );
        this.#windows.set(name, window);
        this.#send({
          t: "opened",
          id: message.id,
          view: Services.geckoviewBridge.viewOf(window),
        });
        // The wheel with Control, which Gecko leaves to the browser to zoom.
        for (const [type, larger] of [
          ["DoZoomEnlarge", true],
          ["DoZoomReduce", false],
        ]) {
          window.addEventListener(type, () =>
            this.#send({ t: "event", d: name, e: "Emacs:Zoom", data: { larger } })
          );
        }
        // The link the pointer is over, or that has the keyboard focus, and
        // the tooltip of what the pointer is over, which Firefox's window
        // shows.
        window.docShell.treeOwner
          .QueryInterface(Ci.nsIInterfaceRequestor)
          .getInterface(Ci.nsIAppWindow).XULBrowserWindow = {
          QueryInterface: ChromeUtils.generateQI(["nsIXULBrowserWindow"]),
          setOverLink: url =>
            this.#send({
              t: "event",
              d: name,
              e: "Emacs:OverLink",
              // As Firefox shows it, its bidirectional formatting escaped.
              data: {
                url: Services.textToSubURI
                  .unEscapeURIForUI(url)
                  .replace(
                    /[؜‎‏‪-‮⁦-⁩]/g,
                    encodeURIComponent
                  ),
              },
            }),
          showTooltip: (x, y, text) =>
            this.#send({ t: "event", d: name, e: "Emacs:Tooltip", data: { text } }),
          hideTooltip: () =>
            this.#send({ t: "event", d: name, e: "Emacs:Tooltip", data: {} }),
        };
        window.addEventListener(
          "load",
          () => {
            // For the links of the DevTools.
            lazy.openLinksIn(window);
            const held = this.#held.get(name);
            this.#held.delete(name);
            held.forEach(early => this.#fromHost(early));
          },
          { once: true }
        );
        break;
      }
      case "clipboard":
        this.#copy(message);
        break;
      case "resize":
        this.#windows
          .get(`view:${message.id}`)
          .resizeTo(message.width, message.height);
        break;
      case "focus":
        // The window of the page that has the keyboard is Gecko's active
        // one: a page elsewhere may not, for one, go fullscreen.
        this.#windows.get(`view:${message.id}`).focus();
        break;
      case "zoom": {
        // As the desktop's ZoomManager has it, the other kind is undone.
        const { browsingContext } = this.#windows.get(
          `view:${message.id}`
        ).browser;
        browsingContext.fullZoom = message.text ? 1 : message.zoom;
        browsingContext.textZoom = message.text ? message.zoom : 1;
        break;
      }
      case "page": {
        const window = this.#windows.get(`view:${message.id}`);
        if (message.op == "cookies") {
          if (message.cb === undefined) {
            break;
          }
          if (!window?.browser) {
            this.#send({
              t: "reply",
              cb: message.cb,
              ok: false,
              data: "Page session unavailable",
            });
            break;
          }
          const { privateBrowsingId = 0, userContextId = 0 } =
            window.browser.browsingContext?.originAttributes ?? {};
          const attrs = JSON.stringify({ privateBrowsingId, userContextId });
          const targetHost =
            typeof message.host == "string" ? message.host.toLowerCase() : null;
          const cookies = Services.cookies
            .getCookiesWithOriginAttributes(attrs)
            .filter(cookie => {
              if (!targetHost) {
                return true;
              }
              const domain = cookie.host.replace(/^\.+/, "").toLowerCase();
              return (
                Boolean(domain) &&
                (targetHost == domain || targetHost.endsWith(`.${domain}`))
              );
            })
            .map(cookie => ({
              name: cookie.name,
              value: cookie.value,
              domain: cookie.host,
              path: cookie.path,
              expires: cookie.isSession ? 0 : Math.round(cookie.expiry / 1000),
              secure: cookie.isSecure,
              httpOnly: cookie.isHttpOnly,
            }));
          const userAgent =
            window.browser.browsingContext?.customUserAgent ||
            Cc["@mozilla.org/network/protocol;1?name=http"].getService(
              Ci.nsIHttpProtocolHandler
            ).userAgent;
          this.#send({
            t: "reply",
            cb: message.cb,
            ok: true,
            data: { cookies, userAgent },
          });
          break;
        }
        const global = window?.browser?.browsingContext?.currentWindowGlobal;
        if (!global) {
          if (message.cb !== undefined) {
            this.#send({
              t: "reply",
              cb: message.cb,
              ok: false,
              data: "Page window global unavailable",
            });
          }
          break;
        }
        const actor = global.getActor("EmacsCommand");
        const op = actor.ops[message.op];
        if (message.cb === undefined) {
          op ? op(message) : actor.sendAsyncMessage(message.op, message);
        } else {
          (op ? op(message) : actor.sendQuery(message.op, message)).then(
            data => this.#send({ t: "reply", cb: message.cb, ok: true, data }),
            error =>
              this.#send({ t: "reply", cb: message.cb, ok: false, data: `${error}` })
          );
        }
        break;
      }
      case "sleep": {
        const name = `view:${message.id}`;
        const window = this.#windows.get(name);
        const { browser } = window;
        if (message.quiet && browser.browsingContext.mediaController.isAudible) {
          break;
        }
        browser.frameLoader.requestTabStateFlush().finally(() => {
          // The host knows that the window closes.
          this.#injecting = true;
          try {
            Services.geckoviewBridge.forceClose(window);
          } finally {
            this.#injecting = false;
          }
          this.#windows.delete(name);
          this.#views.delete(name);
          this.#held.delete(name);
          this.#send({ t: "slept", id: message.id });
        });
        break;
      }
      case "close": {
        const name = `view:${message.id}`;
        Services.geckoviewBridge.forceClose(this.#windows.get(name));
        this.#windows.delete(name);
        this.#views.delete(name);
        this.#held.delete(name);
        break;
      }
    }
  }
}
