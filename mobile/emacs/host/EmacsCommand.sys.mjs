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
 *   select {mode, lines}
 *       With the MODE "caret" the page has a caret, shown as the selection
 *       of the character it is on, as in Vimium; with "visual" it has a
 *       selection that the moves extend, with Gecko's caret at the end that
 *       moves; with none, neither.  With LINES the selection is of whole
 *       lines, whatever moves it.
 *   move {unit, forward, extend, count}
 *       Moves the caret, from the first text in view if it is not in view
 *       itself, by "character", "word" (to an end of one),
 *       "wordStart", "line", "lineEdge" (to an end of the line),
 *       "paragraph" (to the start of a block of text), "page" or "whole",
 *       extending the selection with EXTEND.
 *   object {unit, around}
 *       Selects the "word", "line" or "paragraph" at the caret; a word with
 *       the space after it if AROUND.
 *   exchange
 *       Swaps the ends of the selection.
 *   collapse {start}
 *       Leaves the caret at the start of the selection, or else where it is.
 *   selection -> text
 *       The selected text.
 *   selected -> bool
 *       Whether text is selected in the view.
 *   caret -> bool
 *       Whether the caret shows.
 *   find {text, backward, again}
 *       Selects the next match of TEXT and scrolls to it.  Unless AGAIN,
 *       from where the search began, so that it can follow typing.
 *   findBegin, findEnd {cancel}
 *       Begin or end a search; a cancelled one goes back where it began.
 *   focusField -> bool
 *       Focuses the text field used last, or else the first one in view.
 *   blur
 *       Takes the focus off what has it.
 *   logins -> [{guid, username, origin}], fillLogin {guid}
 *       The saved logins that go with the field used last, and filling one
 *       into its form.
 *   hints {chars} -> count
 *       Labels what can be clicked in view with strings of CHARS.
 *   hintsFilter {typed}, hintsPick {label, where?} -> field?, hintsClear
 *       Hide the labels that do not start with TYPED; click the element of
 *       LABEL (focus it, if it is a field) and remove the labels.  With
 *       WHERE, "foreground" or "background", a link opens in a new page
 *       instead, as EmacsLink.sys.mjs says.
 *   eval {script} -> {json, url}
 *       Evaluates SCRIPT in the page's window global bypassing CSP, awaits
 *       the result if it is a Promise, and returns its JSON serialization
 *       along with the page's current URL.
 *
 * And it tells the host what the mouse did to the page's selection, as the
 * event Emacs:Selection {on} of the session: after the left button goes up
 * outside a field, whether text is selected.
 */

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  addDebuggerToGlobal: "moz-src:///devtools/platform/jsdebugger.sys.mjs",
  ContentDOMReference: "resource://gre/modules/ContentDOMReference.sys.mjs",
  LoginHelper: "resource://gre/modules/LoginHelper.sys.mjs",
  LoginManagerParent: "resource://gre/modules/LoginManagerParent.sys.mjs",
});

ChromeUtils.defineLazyGetter(lazy, "dbg", () => {
  lazy.addDebuggerToGlobal(globalThis);
  return new Debugger();
});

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
  // The ends a selection of whole lines was moved to, {anchor, focus}.
  #lines = null;
  // "caret" while the selection is the character the caret is on, "visual"
  // while Emacs extends it, or null.
  #mode = null;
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
          const on = !window.getSelection().isCollapsed;
          if (!on) {
            this.#caret();
          }
          this.sendAsyncMessage("selected", { on });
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
        this.#select(data.mode, data.lines);
        return null;
      case "move":
        if (!data.extend) {
          this.#keep();
        }
        this.#uncaret();
        this.#lined(() => {
          for (let i = 0; i < data.count; i++) {
            this.#move(data.unit, data.forward, data.extend);
          }
        });
        if (!data.extend) {
          this.#caret(data.unit == "character" && data.forward);
        }
        this.#show();
        if (data.unit == "whole") {
          // The end of the text need not be that of the page.
          this.#controller.completeScroll(data.forward);
        }
        return null;
      case "object":
        this.#uncaret();
        this.#object(data.unit, data.around);
        this.#show();
        return null;
      case "selected": {
        const selection = window.getSelection();
        return (
          !selection.isCollapsed &&
          this.#shows(selection.getRangeAt(0).getBoundingClientRect())
        );
      }
      case "exchange": {
        const { anchorNode, anchorOffset, focusNode, focusOffset } =
          window.getSelection();
        if (this.#lines) {
          const { anchor, focus } = this.#lines;
          this.#lines = { anchor: focus, focus: anchor };
        }
        window
          .getSelection()
          .setBaseAndExtent(focusNode, focusOffset, anchorNode, anchorOffset);
        this.#show();
        return null;
      }
      case "collapse": {
        const selection = window.getSelection();
        this.#lines = null;
        if (selection.rangeCount) {
          if (data.start) {
            selection.collapseToStart();
          } else {
            selection.collapse(selection.focusNode, selection.focusOffset);
          }
        }
        this.#caret();
        return null;
      }
      case "selection":
        return window.getSelection().toString();
      case "caret":
        return this.#controller.caretVisible;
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
      case "loginField": {
        const field = window.document.activeElement?.matches(FIELDS)
          ? window.document.activeElement
          : this.#lastField?.get();
        return (
          field && {
            field: lazy.ContentDOMReference.get(field),
            origin: lazy.LoginHelper.getLoginOrigin(
              field.ownerDocument.documentURI
            ),
          }
        );
      }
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
      case "eval":
        return this.#eval(data.script);
    }
    return null;
  }

  async #eval(script) {
    if (typeof script != "string") {
      throw new Error("Missing page script");
    }
    const window = this.contentWindow;
    if (!window) {
      throw new Error("Page window global unavailable");
    }
    // Wrap in an async IIFE matching browser-session's page evaluation contract
    // so expressions ending in comments or returning Promises resolve cleanly.
    const wrapped = `(async () => {\nconst __emacs_result__ = ${script}\n;return JSON.stringify(await __emacs_result__);\n})()`;
    const globalRef = lazy.dbg.makeGlobalObjectReference(window);
    const rv = globalRef.executeInGlobal(wrapped, {
      bypassCSP: true,
      url: window.document?.baseURI,
    });
    if (!rv) {
      throw new Error("Page window global unavailable");
    }
    if ("throw" in rv) {
      throw new Error("Page script raised an exception");
    }
    let result;
    try {
      result =
        typeof rv.return == "object" && rv.return?.isPromise
          ? await rv.return.unsafeDereference()
          : rv.return;
    } catch {
      throw new Error("Page script raised an exception");
    }
    return {
      json: typeof result == "string" ? result : null,
      url: window.location?.href ?? "",
      userAgent: window.navigator?.userAgent ?? "",
    };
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

  #select(mode, lines) {
    const window = this.contentWindow;
    const selection = window.getSelection();
    if (this.#lines && !lines) {
      // The selection is again what was moved.
      const { anchor, focus } = this.#lines;
      selection.setBaseAndExtent(...anchor, ...focus);
      this.#lines = null;
    }
    if (mode != "visual") {
      this.#uncaret();
    }
    this.#mode = mode;
    // Emacs's selection has the caret of the page at the end that moves;
    // the character that is the caret needs none.
    window.windowUtils.setDocumentCaretVisible(mode == "visual");
    if (!mode) {
      return;
    }
    // The selection belongs to the page, not to a field.
    if (window.document.activeElement?.matches(FIELDS)) {
      window.document.activeElement.blur();
    }
    this.#keep();
    this.#caret();
    if (lines && !this.#lines) {
      this.#lined(() => {}, true);
    }
  }

  // In the view, of a box.
  #shows(rect) {
    const { innerWidth, innerHeight } = this.contentWindow;
    return (
      rect.height > 0 &&
      rect.bottom > 0 &&
      rect.right >= 0 &&
      rect.top < innerHeight &&
      rect.left <= innerWidth
    );
  }

  /**
   * As the caret, selects the character after it: a selection shows in any
   * page, and Emacs's selection begins with it, as Vim's does.  Where no
   * character shows there, at the end of a block or at the space a line
   * wraps at, the caret goes to the one before, as at the end of a line
   * in Vim, unless the line is empty; FORWARD has it go on to the next instead, for a move by
   * characters to get past there, and only turn back where the text ends.
   */
  #caret(forward = false) {
    const selection = this.contentWindow.getSelection();
    if (this.#mode != "caret" || !selection.rangeCount) {
      return;
    }
    const { windowUtils } = this.contentWindow;
    windowUtils.setDocumentCaretVisible(false);
    selection.collapseToStart();
    this.#place();
    for (const direction of [forward, !forward]) {
      for (let steps = 0; steps < 16; steps++) {
        selection.modify("extend", "forward", "character");
        if (direction && selection.isCollapsed) {
          // From the end of a line that wraps to the start of the next.
          selection.modify("extend", "forward", "character");
        }
        // What shows there and is no text, as an image, counts as one.
        const text = selection.toString();
        if (
          /^[^\n]*$/.test(text) &&
          selection.getRangeAt(0).getBoundingClientRect().width > 0
        ) {
          return;
        }
        selection.collapseToStart();
        if (/^\n+$/.test(text)) {
          // A line with nothing in it has the caret as well, on its end,
          // and that shows as the page's own caret, there where the
          // selection begins.
          selection.modify("extend", "backward", "character");
          const empty = !/[^\n]/.test(selection.toString());
          selection.collapseToEnd();
          if (empty) {
            selection.modify("move", "forward", "character");
            selection.modify("extend", "backward", "character");
            windowUtils.setDocumentCaretVisible(true);
            return;
          }
        }
        if (!this.#step(direction)) {
          break;
        }
      }
    }
  }

  /**
   * Moves the collapsed selection by a character and returns whether that
   * got it anywhere.  Where a line wraps, Gecko's caret has two places for
   * one offset in the text, the end of the line and the start of the next,
   * and its first move there only goes from one to the other.
   */
  #step(forward) {
    const selection = this.contentWindow.getSelection();
    const { focusNode, focusOffset } = selection;
    for (let moves = 0; moves < 3; moves++) {
      selection.modify("move", forward ? "forward" : "backward", "character");
      if (
        selection.focusNode != focusNode ||
        selection.focusOffset != focusOffset
      ) {
        return true;
      }
    }
    return false;
  }

  /**
   * Takes a caret at the edge of an element, where moves by more than
   * characters leave it, to the text that follows there.
   */
  #place() {
    const window = this.contentWindow;
    const selection = window.getSelection();
    const { focusNode: node, focusOffset: offset } = selection;
    if (!selection.isCollapsed || node.nodeType != node.ELEMENT_NODE) {
      return;
    }
    const walker = window.document.createTreeWalker(
      node,
      window.NodeFilter.SHOW_TEXT
    );
    let text;
    if (offset < node.childNodes.length) {
      walker.currentNode = node.childNodes[offset];
      text =
        walker.currentNode.nodeType == node.TEXT_NODE
          ? walker.currentNode
          : walker.nextNode();
    }
    for (; text; text = walker.nextNode()) {
      if (text.data.trim()) {
        selection.collapse(text, text.data.length - text.data.trimStart().length);
        return;
      }
    }
  }

  // The selection that is the caret becomes the place the caret is at.
  #uncaret() {
    const selection = this.contentWindow.getSelection();
    if (this.#mode == "caret" && selection.rangeCount) {
      selection.collapseToStart();
    }
  }

  /**
   * Keeps the caret in the view, as Emacs keeps point in its window: a
   * caret that scrolled out of it, or whose text the page took away, goes
   * to the text that shows first, text long enough to be more than a
   * banner if there is any.  A selection stays as it is.
   */
  #keep() {
    const window = this.contentWindow;
    const { innerHeight, document } = window;
    const selection = window.getSelection();
    const range = document.createRange();
    if (selection.rangeCount) {
      if (!selection.isCollapsed) {
        // The caret need not be in text: it is in the view where it shows.
        if (
          this.#mode != "caret" ||
          this.#shows(selection.getRangeAt(0).getBoundingClientRect())
        ) {
          return;
        }
        selection.collapseToStart();
      }
      // Only in text is there a character for the caret, and of the two
      // beside it one may have no box, as space at the end of a line.
      this.#place();
      const { focusNode: node, focusOffset: offset } = selection;
      if (node.nodeType == node.TEXT_NODE) {
        range.selectNodeContents(node);
        let box = range.getBoundingClientRect();
        for (const from of [offset, offset - 1]) {
          if (from >= 0 && from < node.data.length) {
            range.setStart(node, from);
            range.setEnd(node, from + 1);
            const one = range.getBoundingClientRect();
            if (one.height > 0) {
              box = one;
              break;
            }
          }
        }
        if (this.#shows(box)) {
          return;
        }
      }
    }
    for (const least of [50, 1]) {
      const walker = document.createTreeWalker(
        document.body ?? document.documentElement,
        window.NodeFilter.SHOW_TEXT
      );
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        if (node.data.trim().length < least) {
          continue;
        }
        range.selectNodeContents(node);
        for (const rect of range.getClientRects()) {
          if (!this.#shows(rect) || rect.width == 0) {
            continue;
          }
          // In the part of the line that shows, and not under something
          // else.
          const x = Math.max(rect.left, 0) + 1;
          const y =
            (Math.max(rect.top, 0) + Math.min(rect.bottom, innerHeight)) / 2;
          const at = document.caretPositionFromPoint(x, y);
          if (at?.offsetNode == node) {
            selection.collapse(node, at.offset);
            return;
          }
        }
      }
    }
  }

  #show() {
    this.#controller.scrollSelectionIntoView(
      Ci.nsISelectionController.SELECTION_NORMAL,
      Ci.nsISelectionController.SELECTION_FOCUS_REGION,
      Ci.nsISelectionController.SCROLL_SYNCHRONOUS
    );
  }

  /**
   * Does MOVE to the selection; if it is one of whole lines, or BEGINs to
   * be, to the ends it was moved to, and then takes it to the edges of
   * their lines.
   */
  #lined(move, begin = false) {
    const selection = this.contentWindow.getSelection();
    const lines = this.#lines !== null || begin;
    if (this.#lines) {
      selection.setBaseAndExtent(...this.#lines.anchor, ...this.#lines.focus);
    }
    move();
    if (!lines || !selection.rangeCount) {
      return;
    }
    const anchor = [selection.anchorNode, selection.anchorOffset];
    const focus = [selection.focusNode, selection.focusOffset];
    this.#lines = { anchor, focus };
    const range = this.contentWindow.document.createRange();
    range.setStart(...anchor);
    const forward = range.comparePoint(...focus) >= 0;
    const edge = (point, toEnd) => {
      selection.collapse(...point);
      this.#controller.intraLineMove(toEnd, false);
      return [selection.focusNode, selection.focusOffset];
    };
    const from = edge(anchor, !forward);
    selection.setBaseAndExtent(...from, ...edge(focus, forward));
  }

  #move(unit, forward, extend) {
    const controller = this.#controller;
    const selection = this.contentWindow.getSelection();
    switch (unit) {
      case "wordStart": {
        // Past the end of this word and of the next, then back to its
        // start; unless there is no next.
        controller.wordMove(forward, extend);
        const { focusNode, focusOffset } = selection;
        controller.wordMove(forward, extend);
        if (
          selection.focusNode != focusNode ||
          selection.focusOffset != focusOffset
        ) {
          controller.wordMove(!forward, extend);
        }
        return;
      }
      case "paragraph": {
        const point = this.#paragraph(forward);
        if (point) {
          selection[extend ? "extend" : "collapse"](...point);
        }
        return;
      }
      case "lineEdge":
        controller.intraLineMove(forward, extend);
        return;
      case "whole":
        // Gecko's end of the document can be an element without text.
        if (extend) {
          controller.completeMove(forward, true);
        } else {
          const texts = this.contentWindow.document.createTreeWalker(
            this.contentWindow.document.body,
            NodeFilter.SHOW_TEXT,
            node =>
              node.data.trim() && node.parentElement.checkVisibility()
                ? NodeFilter.FILTER_ACCEPT
                : NodeFilter.FILTER_SKIP
          );
          const text = forward ? texts.lastChild() : texts.firstChild();
          if (text) {
            selection.collapse(
              text,
              forward
                ? text.data.trimEnd().length - 1
                : text.data.length - text.data.trimStart().length
            );
          }
        }
        return;
      case "word":
        // The caret is on the last character of a word, not after it.
        if (forward && this.#mode == "caret") {
          controller.characterMove(true, extend);
        }
        controller.wordMove(forward, extend);
        if (forward && this.#mode == "caret" && !extend) {
          controller.characterMove(false, false);
        }
        return;
      default:
        controller[`${unit}Move`](forward, extend);
    }
  }

  // The element that lays out the text of NODE as a block.
  #block(node) {
    const window = this.contentWindow;
    let element = node.nodeType == node.ELEMENT_NODE ? node : node.parentElement;
    while (
      element?.parentElement &&
      /^(inline|contents|ruby)/.test(window.getComputedStyle(element).display)
    ) {
      element = element.parentElement;
    }
    return element;
  }

  /**
   * Where paragraphs start in the text NODE after its first: after empty
   * lines, in text that keeps its lines, which is one block.
   */
  #paragraphs(node) {
    if (
      node.nodeType != node.TEXT_NODE ||
      !/^(preserve|preserve-breaks|break-spaces)$/.test(
        this.contentWindow.getComputedStyle(node.parentElement)
          .whiteSpaceCollapse
      )
    ) {
      return [];
    }
    return Array.from(
      node.data.matchAll(/\n[^\S\n]*\n\s*(?=\S)/g),
      match => match.index + match[0].length
    );
  }

  /**
   * The start of the text of the paragraph after the caret's, or, backward,
   * of the caret's own, or of the one before if the caret is there.  A
   * paragraph is a block, or what empty lines set apart in one that keeps
   * its lines.
   */
  #paragraph(forward) {
    const window = this.contentWindow;
    const selection = window.getSelection();
    if (!selection.rangeCount) {
      return null;
    }
    const { focusNode, focusOffset } = selection;
    const starts = this.#paragraphs(focusNode);
    const inside = forward
      ? starts.find(start => start > focusOffset)
      : starts.findLast(start => start < focusOffset);
    if (inside !== undefined) {
      return [focusNode, inside];
    }
    const here = this.#block(selection.focusNode);
    const texts = window.document.createTreeWalker(
      window.document.body,
      NodeFilter.SHOW_TEXT,
      node =>
        node.data.trim() && node.parentElement.checkVisibility()
          ? NodeFilter.FILTER_ACCEPT
          : NodeFilter.FILTER_SKIP
    );
    texts.currentNode = selection.focusNode;
    const start = node => [node, node.data.length - node.data.trimStart().length];
    if (forward) {
      for (let node = texts.nextNode(); node; node = texts.nextNode()) {
        if (this.#block(node) != here) {
          return start(node);
        }
      }
      return null;
    }
    // Back to the first text of a block: this one's, unless the caret is
    // at it already.
    const first = from => {
      const block = this.#block(from);
      let node = from;
      texts.currentNode = from;
      for (
        let previous = texts.previousNode();
        previous && this.#block(previous) == block;
        previous = texts.previousNode()
      ) {
        node = previous;
      }
      return node;
    };
    let node = selection.focusNode;
    if (node.nodeType != node.TEXT_NODE) {
      texts.currentNode = node;
      node = texts.previousNode();
      return node && start(first(node));
    }
    let point = start(first(node));
    if (point[0] == selection.focusNode && point[1] >= selection.focusOffset) {
      texts.currentNode = point[0];
      const before = texts.previousNode();
      point = before && start(first(before));
    }
    return point;
  }

  #object(unit, around) {
    const controller = this.#controller;
    const selection = this.contentWindow.getSelection();
    if (!selection.rangeCount) {
      return;
    }
    this.#lines = null;
    selection.collapse(selection.focusNode, selection.focusOffset);
    switch (unit) {
      case "word": {
        controller.wordMove(true, false);
        controller.wordMove(false, false);
        controller.wordMove(true, true);
        // The space after it, a character at a time while it is space.
        for (let text = selection.toString(); around; ) {
          controller.characterMove(true, true);
          const longer = selection.toString();
          if (longer.length == text.length) {
            break;
          }
          if (/\S/.test(longer.slice(text.length))) {
            controller.characterMove(false, true);
            break;
          }
          text = longer;
        }
        return;
      }
      case "line":
        controller.intraLineMove(false, false);
        controller.intraLineMove(true, true);
        return;
      case "paragraph": {
        const { focusNode: node, focusOffset: offset } = selection;
        const block = this.#block(node);
        if (!block) {
          return;
        }
        selection.selectAllChildren(block);
        const starts = this.#paragraphs(node);
        const range = selection.getRangeAt(0);
        const start = starts.findLast(at => at <= offset);
        const next = starts.find(at => at > offset);
        if (start !== undefined) {
          range.setStart(node, start);
        }
        if (next !== undefined) {
          range.setEnd(node, node.data.slice(0, next).trimEnd().length);
        }
      }
    }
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
    // nsIFind takes its points in document order whichever way it goes, and
    // backward starts from the later one.  Around the end and on from the
    // other one.
    const before = [start, from];
    const after = [from, end];
    const [near, far] = backward ? [before, after] : [after, before];
    const found =
      finder.Find(text, whole, ...near) ?? finder.Find(text, whole, ...far);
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
  // The operations of the host that are done here, not in the page.
  ops = {
    // The browser's ID, by which about:devtools-toolbox finds the page.
    browserId: async () => this.browsingContext.top.browserId,
    // Shows the element TARGET, a ContentDOMReference, in the inspector of
    // the page's toolbox once that is open, as gDevTools.inspectNode does.
    inspect: async ({ target }) => {
      const { require } = ChromeUtils.importESModule(
        "resource://devtools/shared/loader/Loader.sys.mjs"
      );
      const { gDevTools } = require("devtools/client/framework/devtools");
      const { browserId } = this.browsingContext.top;
      const ours = toolbox =>
        toolbox.commands.descriptorFront.browserId == browserId;
      const toolbox =
        gDevTools.getToolboxes().find(ours) ??
        (await new Promise(resolve => {
          const ready = opened => {
            if (ours(opened)) {
              gDevTools.off("toolbox-ready", ready);
              resolve(opened);
            }
          };
          gDevTools.on("toolbox-ready", ready);
        }));
      const inspector = await toolbox.selectTool("inspector");
      const node =
        await inspector.inspectorFront.getNodeActorFromContentDomReference(
          target
        );
      if (node) {
        await inspector.selection.setNodeFront(node, {
          reason: "browser-context-menu",
        });
      }
    },
    // Emulates a device as the desktop's responsive design mode does, which
    // sets the same in the DevTools' target configuration: with ON, the
    // page's browser is in its pane, of DPPX device pixels to the CSS pixel
    // (0 for the screen's), with TOUCH a touchscreen, turned to ORIENTATION
    // by ANGLE.  The host sizes the page and its user agent.
    responsive: async ({ on, dppx, touch, orientation, angle }) => {
      const browser = this.browsingContext.top.embedderElement;
      const context = browser.browsingContext;
      if (on) {
        browser.enterResponsiveMode();
      }
      context.overrideDPPX = on ? dppx : 0;
      context.touchEventsOverride = on && touch ? "enabled" : "none";
      context.setRDMPaneMaxTouchPoints(on && touch ? 1 : 0);
      if (on) {
        context.setOrientationOverride(orientation, angle);
      } else {
        context.resetOrientationOverride();
        browser.leaveResponsiveMode();
      }
      Services.obs.notifyObservers(browser, "devtools-responsive-change");
    },
    // The devices of the DevTools' catalog, by type.
    devices: async () => {
      const { require } = ChromeUtils.importESModule(
        "resource://devtools/shared/loader/Loader.sys.mjs"
      );
      const devices = await require("devtools/client/shared/devices").getDevices();
      return Object.fromEntries(devices);
    },
    // The saved logins that go with the field used last, without their
    // passwords.
    logins: async () => {
      const place = await this.sendQuery("loginField");
      if (!place) {
        return [];
      }
      const logins = await lazy.LoginManagerParent.searchAndDedupeLogins(
        place.origin,
        {
          acceptDifferentSubdomains:
            lazy.LoginHelper.includeOtherSubdomainsInLookup,
          ignoreActionAndRealm: true,
        }
      );
      return logins.map(({ guid, username, origin }) => ({
        guid,
        username,
        origin,
      }));
    },
    // Fills the login GUID into the form of the field used last, as the
    // choice of it among Gecko's suggestions does.
    fillLogin: async ({ guid }) => {
      const place = await this.sendQuery("loginField");
      const [login] = await Services.logins.searchLoginsAsync({ guid });
      await this.browsingContext.currentWindowGlobal
        .getActor("LoginManager")
        .fillForm({
          browser: this.browsingContext.top.embedderElement,
          loginFormOrigin: place.origin,
          login,
          inputElementIdentifier: place.field,
          style: "login",
        });
    },
  };

  receiveMessage({ data }) {
    // The dispatcher of the session's window speaks for it.
    this.browsingContext.top.embedderElement?.ownerDocument.defaultView.WindowEventDispatcher.sendRequest(
      "Emacs:Selection",
      data
    );
  }
}
