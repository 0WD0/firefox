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
 *   {t:"cursor", id, cursor}                        CSS name of the pointer shape
 * Host to Gecko:
 *   {t:"event", d:DISPATCHER, e:EVENT, data, cb?}
 *   {t:"reply", cb, ok, data}
 *   {t:"open", id, width, height, initData, private?}
 *   {t:"resize", id, width, height}
 *   {t:"close", id}
 *   {t:"mouse"|"wheel"|"key"|"text", id, ...}       see EmacsHostInput.sys.mjs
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
  NetUtil: "resource://gre/modules/NetUtil.sys.mjs",
  SessionInput: "resource://gre/modules/EmacsHostInput.sys.mjs",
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
  #inputs = new Map();
  // Session ids by the view numbers of their windows.
  #sessions = new Map();
  // Host events for a session whose window has not loaded yet, by view name.
  // GeckoView's modules only start listening once the window has loaded.
  #held = new Map();
  // True while a host event is being handed to Gecko, so that one nobody
  // listens for is reported back instead of echoed to the host.
  #injecting = false;

  observe(subject, topic, data) {
    if (topic == "host-view-cursor") {
      const [view, cursor] = data.split(" ");
      this.#send({ t: "cursor", id: this.#sessions.get(Number(view)), cursor });
      return;
    }
    Services.obs.addObserver(this, "host-view-cursor");
    const path = Services.env.get("EMACS_GECKO_SOCKET");
    if (!path) {
      dump("EmacsHostChannel: EMACS_GECKO_SOCKET is not set\n");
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
      case "event": {
        const held = this.#held.get(message.d);
        if (held) {
          held.push(message);
        } else {
          this.#toGecko(message);
        }
        break;
      }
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
        const number = Services.geckoviewBridge.viewOf(window);
        this.#sessions.set(number, message.id);
        this.#send({ t: "opened", id: message.id, view: number });
        window.addEventListener(
          "load",
          () => {
            this.#inputs.set(
              name,
              new lazy.SessionInput(window, (cb, handled) =>
                this.#send({ t: "reply", cb, ok: true, data: { handled } })
              )
            );
            const held = this.#held.get(name);
            this.#held.delete(name);
            held.forEach(event => this.#toGecko(event));
          },
          { once: true }
        );
        break;
      }
      case "resize":
        this.#windows
          .get(`view:${message.id}`)
          .resizeTo(message.width, message.height);
        break;
      case "mouse":
      case "wheel":
      case "key":
      case "text":
        this.#inputs.get(`view:${message.id}`).handle(message);
        break;
      case "close": {
        const name = `view:${message.id}`;
        this.#windows.get(name).close();
        this.#windows.delete(name);
        this.#inputs.delete(name);
        this.#views.delete(name);
        this.#held.delete(name);
        break;
      }
    }
  }
}
