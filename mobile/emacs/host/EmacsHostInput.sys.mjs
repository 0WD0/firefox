/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * Turns the host's keyboard messages for one session window into Gecko
 * input events.  The window has no native input source; the host is the
 * keyboard, and the pointer too, but that comes over the frame channel.
 * MODS is a sum of 1 Shift, 2 Control, 4 Alt and 8 Meta.
 *
 *   {t:"key", key, mods, cb?}
 *       One press and release of the key whose DOM key value is KEY.  With
 *       CB, the answer {handled} tells whether the page or its default
 *       actions consumed the key; if not, it is the host's to act on.
 *   {t:"text", text}
 *       Text committed by an input method.
 */

const MODIFIERS = [
  // Host bit, key value, code.
  [1, "Shift", "ShiftLeft"],
  [2, "Control", "ControlLeft"],
  [4, "Alt", "AltLeft"],
  [8, "Meta", "MetaLeft"],
];

// The host knows what a key means, not where it is on the keyboard, but
// Gecko tracks keys by their code.  Assume the US layout.
const SYMBOL_CODES = {
  Space: " ",
  Backquote: "`~",
  Minus: "-_",
  Equal: "=+",
  BracketLeft: "[{",
  BracketRight: "]}",
  Backslash: "\\|",
  Semicolon: ";:",
  Quote: "'\"",
  Comma: ",<",
  Period: ".>",
  Slash: "/?",
};
const SYMBOL_KEY_CODES = {
  Space: 32,
  Semicolon: 59,
  Equal: 61,
  Minus: 173,
  Comma: 188,
  Period: 190,
  Slash: 191,
  Backquote: 192,
  BracketLeft: 219,
  Backslash: 220,
  BracketRight: 221,
  Quote: 222,
};
const SHIFTED_DIGITS = ")!@#$%^&*(";

// Returns [code, keyCode, shifted] for a key value.  A keyCode of 0 leaves
// it to Gecko, which knows the ones of keys that print nothing.
function locate(key) {
  if (key.length != 1) {
    return [key, 0, false];
  }
  if (/[a-zA-Z]/.test(key)) {
    const upper = key.toUpperCase();
    return [`Key${upper}`, upper.charCodeAt(0), key == upper];
  }
  if (/[0-9]/.test(key)) {
    return [`Digit${key}`, key.charCodeAt(0), false];
  }
  const digit = SHIFTED_DIGITS.indexOf(key);
  if (digit >= 0) {
    return [`Digit${digit}`, 48 + digit, true];
  }
  for (const [code, keys] of Object.entries(SYMBOL_CODES)) {
    const index = keys.indexOf(key);
    if (index >= 0) {
      return [code, SYMBOL_KEY_CODES[code], index == 1];
    }
  }
  return ["", 0, false];
}

export class SessionInput {
  #window;
  #answer;
  #tip = Cc["@mozilla.org/text-input-processor;1"].createInstance(
    Ci.nsITextInputProcessor
  );
  // Keys sent to the content process whose verdict has not come back,
  // oldest first, as {cb, key}.
  #waiting = [];
  // Whether the key event being dispatched went to the content process.
  #posted = false;

  // ANSWER(cb, handled) is called once for every key that came with a cb.
  constructor(window, answer) {
    this.#window = window;
    this.#answer = answer;
    for (const type of ["keydown", "keypress"]) {
      window.addEventListener(type, this, { mozSystemGroup: true });
    }
  }

  handle(message) {
    switch (message.t) {
      case "key":
        this.#key(message);
        break;
      case "text":
        this.#begin();
        this.#tip.commitCompositionWith(message.text);
        break;
    }
  }

  #begin() {
    // The callback answers requests an input method would get; the host
    // does not compose text through Gecko.
    this.#tip.beginInputTransaction(this.#window, () => true);
  }

  #key({ key, mods = 0, cb }) {
    const [code, keyCode, shifted] = locate(key);
    if (shifted) {
      mods |= 1;
    }
    const event = init => new this.#window.KeyboardEvent("", init);
    // The processor takes modifier state from the modifier keys it has seen
    // go down, not from the event.
    const held = MODIFIERS.filter(([bit]) => mods & bit).map(
      ([, name, modifierCode]) => event({ key: name, code: modifierCode })
    );
    this.#begin();
    held.forEach(modifier => this.#tip.keydown(modifier));
    const press = event({ key, code, keyCode });
    this.#posted = false;
    const consumed = this.#tip.keydown(press);
    if (cb !== undefined) {
      if (this.#posted) {
        this.#waiting.push({ cb, key });
      } else {
        this.#answer(cb, consumed != 0);
      }
    }
    this.#tip.keyup(press);
    held.reverse().forEach(modifier => this.#tip.keyup(modifier));
  }

  // Key events pass here on their way to the content process, and again as
  // its reply.  A consumed keydown settles a key; otherwise its keypress
  // does, consumed or not.
  handleEvent(event) {
    if (event.isWaitingReplyFromRemoteContent) {
      this.#posted = true;
      return;
    }
    if (
      !event.isReplyEventFromRemoteContent ||
      !(event.defaultPrevented || event.type == "keypress")
    ) {
      return;
    }
    const index = this.#waiting.findIndex(({ key }) => key == event.key);
    // Replies come in order, so a key before this one that got none was
    // dropped on the way; nothing is left for the host to do with it.
    this.#waiting
      .splice(0, index + 1)
      .forEach(({ cb }, i) =>
        this.#answer(cb, i < index || event.defaultPrevented)
      );
  }
}
