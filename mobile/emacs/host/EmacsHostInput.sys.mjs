/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * Turns the host's input messages for one session window into Gecko input
 * events.  The window has no native input source; the host is the pointer
 * and the keyboard.  Positions are CSS pixels from the top left corner of
 * the window.  MODS is a sum of 1 Shift, 2 Control, 4 Alt and 8 Meta.
 *
 *   {t:"mouse", type, x, y, button, buttons, count, mods}
 *       TYPE is "move", "down", "up" or "leave".  BUTTON is 0 left, 1 middle
 *       or 2 right; BUTTONS is the DOM mask of the buttons held after the
 *       event; COUNT is the click count of a "down" or "up".
 *   {t:"wheel", x, y, dx, dy, unit, mods}
 *       UNIT is "pixel" or "line".
 *   {t:"key", key, mods, cb?}
 *       One press and release of the key whose DOM key value is KEY.  With
 *       CB, the answer {handled} tells whether the page or its default
 *       actions consumed the key; if not, it is the host's to act on.
 *   {t:"text", text}
 *       Text committed by an input method.
 */

const MODIFIERS = [
  // Host bit, nsIDOMWindowUtils.MODIFIER_*, key value, code.
  [1, 0x4, "Shift", "ShiftLeft"],
  [2, 0x2, "Control", "ControlLeft"],
  [4, 0x1, "Alt", "AltLeft"],
  [8, 0x8, "Meta", "MetaLeft"],
];

const MOUSE_TYPES = {
  move: "mousemove",
  down: "mousedown",
  up: "mouseup",
  leave: "mouseout",
};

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

  // MODS as nsIDOMWindowUtils.MODIFIER_* flags.
  #modifiers(mods) {
    return MODIFIERS.reduce(
      (flags, [bit, flag]) => (mods & bit ? flags | flag : flags),
      0
    );
  }

  handle(message) {
    switch (message.t) {
      case "mouse": {
        const pressed = message.type == "down" || message.type == "up";
        // Dispatched through the widget like native input, so that it takes
        // the same path through async scrolling and hit testing.
        this.#window.synthesizeMouseEvent(
          MOUSE_TYPES[message.type],
          message.x,
          message.y,
          {
            button: message.button ?? 0,
            buttons: message.buttons ?? 0,
            clickCount: pressed ? (message.count ?? 1) : 0,
            modifiers: this.#modifiers(message.mods),
          },
          { isAsyncEnabled: true, isDOMEventSynthesized: false }
        );
        break;
      }
      case "wheel": {
        const utils = this.#window.windowUtils;
        const lines = message.unit == "line";
        utils.sendWheelEvent(
          message.x,
          message.y,
          message.dx,
          message.dy,
          0,
          lines
            ? this.#window.WheelEvent.DOM_DELTA_LINE
            : this.#window.WheelEvent.DOM_DELTA_PIXEL,
          this.#modifiers(message.mods),
          lines ? Math.trunc(message.dx) : 0,
          lines ? Math.trunc(message.dy) : 0,
          utils.WHEEL_EVENT_ASYNC_ENABLED |
            (lines ? 0 : utils.WHEEL_EVENT_CAUSED_BY_NO_LINE_OR_PAGE_DELTA_DEVICE)
        );
        break;
      }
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
      ([, , name, modifierCode]) => event({ key: name, code: modifierCode })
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
