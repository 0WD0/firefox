/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

// Counts in the page's title, for commands-test.el to read, how often the
// command ran on the page.
browser.commands.onCommand.addListener((name, tab) =>
  browser.tabs.executeScript(tab.id, {
    code: `document.title = JSON.stringify({
      ${JSON.stringify(name)}: (JSON.parse(document.title)[${JSON.stringify(name)}] ?? 0) + 1,
    });`,
  })
);
