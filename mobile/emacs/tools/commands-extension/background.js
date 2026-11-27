/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

// Counts in the page's title, for commands-test.el to read, how often the
// command ran on the page and how often the button's popup showed for it.
function mark(name, tab) {
  return browser.tabs.executeScript(tab.id, {
    code: `document.title = JSON.stringify({
      ...JSON.parse(document.title),
      ${JSON.stringify(name)}: (JSON.parse(document.title)[${JSON.stringify(name)}] ?? 0) + 1,
    });`,
  });
}

// The tab the command opened, until it closes it.
let opened;
browser.commands.onCommand.addListener(async (name, tab) => {
  if (name == "options") {
    await browser.runtime.openOptionsPage();
  } else if (name != "tab") {
    await mark(name, tab);
  } else if (opened) {
    await browser.tabs.remove(opened.id);
    opened = null;
  } else {
    opened = await browser.tabs.create({ url: "popup.html" });
  }
});
// The popup of the button says when it shows.
browser.runtime.onMessage.addListener(async name => {
  const [tab] = await browser.tabs.query({ active: true });
  await mark(name, tab);
});
