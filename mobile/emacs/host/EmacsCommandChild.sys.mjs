/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/**
 * Carries out the host's commands in a session's page.
 *
 *   command {command, count}    Gecko's COMMAND, as the focused element's
 *                               own keys would, COUNT times
 *   scroll {unit, forward, count}
 *       Scrolls what can scroll that way nearest the focus, even from a
 *       field: by "line", "character" (sideways), "page" or "whole" to an
 *       end; or by "half" a page.
 */
export class EmacsCommandChild extends JSWindowActorChild {
  receiveMessage({ name, data }) {
    switch (name) {
      case "command":
        for (let i = 0; i < data.count; i++) {
          this.docShell.doCommand(data.command);
        }
        break;
      case "scroll":
        this.#scroll(data);
        break;
    }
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
    const controller = this.docShell
      .QueryInterface(Ci.nsIInterfaceRequestor)
      .getInterface(Ci.nsISelectionDisplay)
      .QueryInterface(Ci.nsISelectionController);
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
}
