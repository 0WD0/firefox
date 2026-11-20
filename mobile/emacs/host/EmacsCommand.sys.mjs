/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * Carries out the host's operations in a session's page.  Each message is
 * one operation, named by the message; those with an answer are queries.
 *
 *   command {command, count}
 *       Gecko's COMMAND, as the focused element's own keys would, COUNT
 *       times.
 *   scroll {unit, forward, count}
 *       Scrolls what can scroll that way nearest the focus, even from a
 *       field: by "line", "character" (sideways), "page" or "whole" to an
 *       end, or by "half" a page.
 *   select {on}
 *       Shows the page's caret to move a selection with, starting from the
 *       selection there is, or from the top of the view; or hides it.
 *   move {unit, forward, extend, count}
 *       Moves the caret by "character", "word", "line", "lineEdge" (to an
 *       end of the line), "page" or "whole", extending the selection.
 *   selection -> text
 *       The selected text.
 *   find {text, backward, again}
 *       Selects the next match of TEXT and scrolls to it.  Unless AGAIN,
 *       from where the search began, so that it can follow typing.
 *   findBegin, findEnd {cancel}
 *       Begin or end a search; a cancelled one goes back where it began.
 *   focusField -> bool
 *       Focuses the text field used last, or else the first one in view.
 *   blur
 *       Takes the focus off what has it.
 *   hints {chars} -> count
 *       Labels what can be clicked in view with strings of CHARS.
 *   hintsFilter {typed}, hintsPick {label, where?} -> field?, hintsClear
 *       Hide the labels that do not start with TYPED; click the element of
 *       LABEL (focus it, if it is a field) and remove the labels.  With
 *       WHERE, "foreground" or "background", a link opens in a new page
 *       instead, as EmacsLink.sys.mjs says.
 *
 * And it tells the host what the mouse did to the page's selection, as the
 * event Emacs:Selection {on} of the session: after the left button goes up
 * outside a field, whether text is selected.
 */

const FIELDS =
  "input:not([type]), input[type=text], input[type=search], " +
  "input[type=email], input[type=url], input[type=tel], " +
  "input[type=password], input[type=number], textarea, [contenteditable]";
const CLICKABLE =
  "a[href], button, input:not([type=hidden]), select, textarea, summary, " +
  "label, [contenteditable], [onclick], [role=button], [role=link], " +
  "[role=checkbox], [role=tab], [role=menuitem], [tabindex]";

export class EmacsCommandChild extends JSWindowActorChild {
  #lastField = null;
  #findOrigin = null;
  #hints = null;

  handleEvent(event) {
    if (event.type == "focusin") {
      if (event.target.matches?.(FIELDS)) {
        this.#lastField = Cu.getWeakReference(event.target);
      }
    } else if (event.isTrusted && event.button == 0) {
      // A click in a selection only takes it away after this event.
      Services.tm.dispatchToMainThread(() => {
        const window = this.contentWindow;
        if (window && !window.document.activeElement?.matches(FIELDS)) {
          this.sendAsyncMessage("selected", {
            on: !window.getSelection().isCollapsed,
          });
        }
      });
    }
  }

  receiveMessage({ name, data }) {
    const window = this.contentWindow;
    switch (name) {
      case "command":
        for (let i = 0; i < data.count; i++) {
          this.docShell.doCommand(data.command);
        }
        return null;
      case "scroll":
        this.#scroll(data);
        return null;
      case "select":
        this.#select(data.on);
        return null;
      case "move": {
        const move = `${data.unit == "lineEdge" ? "intraLine" : data.unit == "whole" ? "complete" : data.unit}Move`;
        for (let i = 0; i < data.count; i++) {
          this.#controller[move](data.forward, data.extend);
        }
        this.#controller.scrollSelectionIntoView(
          Ci.nsISelectionController.SELECTION_NORMAL,
          Ci.nsISelectionController.SELECTION_FOCUS_REGION,
          Ci.nsISelectionController.SCROLL_SYNCHRONOUS
        );
        return null;
      }
      case "selection":
        return window.getSelection().toString();
      case "findBegin": {
        // The search is the page's, not a field's.
        if (window.document.activeElement?.matches(FIELDS)) {
          window.document.activeElement.blur();
        }
        const selection = window.getSelection();
        this.#findOrigin = selection.rangeCount
          ? selection.getRangeAt(0).cloneRange()
          : null;
        return null;
      }
      case "find":
        if (!data.again) {
          this.#restoreOrigin();
        }
        return data.text ? this.#find(data.text, data.backward) : false;
      case "findEnd":
        if (data.cancel) {
          this.#restoreOrigin();
        }
        this.#findOrigin = null;
        return null;
      case "focusField":
        return this.#focusField();
      case "blur":
        window.document.activeElement?.blur();
        return null;
      case "hints":
        return this.#showHints(data.chars);
      case "hintsFilter":
        for (const { label, mark } of this.#hints ?? []) {
          mark.hidden = !label.startsWith(data.typed);
        }
        return null;
      case "hintsPick":
        return this.#pick(data.label, data.where);
      case "hintsClear":
        this.#clearHints();
        return null;
    }
    return null;
  }

  get #controller() {
    return this.docShell
      .QueryInterface(Ci.nsIInterfaceRequestor)
      .getInterface(Ci.nsISelectionDisplay)
      .QueryInterface(Ci.nsISelectionController);
  }

  #scroll({ unit, forward, count }) {
    if (unit == "half") {
      const height = this.contentWindow.innerHeight;
      this.contentWindow.scrollBy({
        top: ((forward ? height : -height) * count) / 2,
        behavior: "smooth",
      });
      return;
    }
    // The page's own controller, not that of a focused field.
    const controller = this.#controller;
    const scroll = {
      line: () => controller.scrollLine(forward),
      character: () => controller.scrollCharacter(forward),
      page: () => controller.scrollPage(forward),
      whole: () => controller.completeScroll(forward),
    }[unit];
    for (let i = 0; i < count; i++) {
      scroll();
    }
  }

  #inView(element) {
    const rect = element.getBoundingClientRect();
    const { innerWidth, innerHeight } = this.contentWindow;
    return (
      rect.width > 0 &&
      rect.height > 0 &&
      rect.bottom > 0 &&
      rect.right > 0 &&
      rect.top < innerHeight &&
      rect.left < innerWidth &&
      element.checkVisibility({ visibilityProperty: true })
    );
  }

  #select(on) {
    const window = this.contentWindow;
    const controller = this.#controller;
    if (!on) {
      controller.setCaretEnabled(false);
      return;
    }
    // The selection belongs to the page, not to a field.
    if (window.document.activeElement?.matches(FIELDS)) {
      window.document.activeElement.blur();
    }
    const selection = window.getSelection();
    const anchor = selection.rangeCount && selection.anchorNode;
    const anchorElement =
      anchor && (anchor.nodeType == anchor.ELEMENT_NODE ? anchor : anchor.parentElement);
    if (!anchorElement || !this.#inView(anchorElement)) {
      const start = window.document.caretPositionFromPoint(8, 8);
      if (start) {
        selection.collapse(start.offsetNode, start.offset);
      }
    }
    controller.setCaretEnabled(true);
    controller.setCaretVisibilityDuringSelection(true);
  }

  // Unlike window.find, this leaves the focus alone.
  #find(text, backward) {
    const window = this.contentWindow;
    const document = window.document;
    const finder = Cc["@mozilla.org/embedcomp/rangefind;1"].createInstance(
      Ci.nsIFind
    );
    finder.findBackwards = backward;
    const whole = document.createRange();
    whole.selectNodeContents(document.documentElement);
    const point = (container, offset) => {
      const range = document.createRange();
      range.setStart(container, offset);
      return range;
    };
    const start = point(whole.startContainer, whole.startOffset);
    const end = point(whole.endContainer, whole.endOffset);
    const selection = window.getSelection();
    let from = backward ? end : start;
    if (selection.rangeCount) {
      const current = selection.getRangeAt(0);
      from = backward
        ? point(current.startContainer, current.startOffset)
        : point(current.endContainer, current.endOffset);
    }
    // Around the end and on from the other one.
    const found =
      finder.Find(text, whole, from, backward ? start : end) ??
      finder.Find(text, whole, backward ? end : start, from);
    if (!found) {
      return false;
    }
    selection.removeAllRanges();
    selection.addRange(found);
    this.#controller.scrollSelectionIntoView(
      Ci.nsISelectionController.SELECTION_NORMAL,
      Ci.nsISelectionController.SELECTION_FOCUS_REGION,
      Ci.nsISelectionController.SCROLL_SYNCHRONOUS |
        Ci.nsISelectionController.SCROLL_CENTER_VERTICALLY
    );
    return true;
  }

  #restoreOrigin() {
    const selection = this.contentWindow.getSelection();
    selection.removeAllRanges();
    if (this.#findOrigin) {
      selection.addRange(this.#findOrigin.cloneRange());
    }
  }

  #focusField() {
    const last = this.#lastField?.get();
    const field =
      last?.isConnected && this.#inView(last)
        ? last
        : [...this.contentWindow.document.querySelectorAll(FIELDS)].find(
            element => this.#inView(element) && !element.disabled
          );
    field?.focus();
    return !!field;
  }

  #showHints(chars) {
    this.#clearHints();
    const document = this.contentWindow.document;
    const elements = [...document.querySelectorAll(CLICKABLE)].filter(element =>
      this.#inView(element)
    );
    // Labels all as long, so that none is the start of another.
    let length = 1;
    while (chars.length ** length < elements.length) {
      length++;
    }
    const label = index => {
      let text = "";
      for (let i = 0; i < length; i++) {
        text = chars[index % chars.length] + text;
        index = Math.floor(index / chars.length);
      }
      return text;
    };
    // The labels live in a closed shadow tree of their own, where the
    // page's styles and scripts do not reach them.
    const host = document.createElement("div");
    const root = host.attachShadow({ mode: "closed" });
    const style = document.createElement("style");
    style.textContent = `
      span { position: fixed; z-index: 2147483647; padding: 0 2px;
             font: bold 12px monospace; color: black; background: gold;
             border: 1px solid black; text-transform: uppercase; }`;
    root.append(style);
    this.#hints = elements.map((element, index) => {
      const rect = element.getBoundingClientRect();
      const mark = document.createElement("span");
      mark.textContent = label(index);
      mark.style.left = `${Math.max(rect.left, 0)}px`;
      mark.style.top = `${Math.max(rect.top, 0)}px`;
      root.append(mark);
      return { element, label: label(index), mark };
    });
    this.#hints.host = host;
    document.documentElement.append(host);
    return elements.length;
  }

  #clearHints() {
    this.#hints?.host.remove();
    this.#hints = null;
  }

  #pick(label, where) {
    const hint = this.#hints?.find(candidate => candidate.label == label);
    this.#clearHints();
    if (!hint) {
      return false;
    }
    const { element } = hint;
    if (element.matches(FIELDS)) {
      element.focus();
      return true;
    }
    if (where && element.matches("a[href], area[href]")) {
      this.manager
        .getActor("EmacsLink")
        .open(element.href, element.nodePrincipal, where);
      return false;
    }
    element.focus();
    element.click();
    return false;
  }
}

export class EmacsCommandParent extends JSWindowActorParent {
  receiveMessage({ data }) {
    // The dispatcher of the session's window speaks for it.
    this.browsingContext.top.embedderElement?.ownerDocument.defaultView.WindowEventDispatcher.sendRequest(
      "Emacs:Selection",
      data
    );
  }
}
