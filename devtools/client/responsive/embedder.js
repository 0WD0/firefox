/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

"use strict";

/**
 * Responsive design mode of an embedder whose tabs are not tabbrowser's,
 * such as a GeckoView one that shows its pages itself.  The DevTools ask
 * it for the mode, which it gives the tab's browser as ResponsiveUIManager
 * does, by the browsing context's inRDMPane and the overrides beside it,
 * and it tells them when that changes.
 *
 * The embedder sets devtools.responsive.embedder.enabled and observes
 * "devtools-responsive-request", whose subject is the browser and whose
 * data is null to toggle the mode, or the JSON of a {width, height}, either
 * or both of which may be left out, to have it on at that size.  It notifies
 * "devtools-responsive-change" with the browser once the mode changed.
 */

const PREF = "devtools.responsive.embedder.enabled";
const CHANGE = "devtools-responsive-change";

function browserOf(toolbox) {
  const { browserId } = toolbox.commands.descriptorFront;
  return BrowsingContext.getCurrentTopByBrowserId(browserId)?.embedderElement;
}

module.exports = {
  CHANGE,

  // Whether the embedder has the mode for the tab of TOOLBOX.
  isSupported(toolbox) {
    return (
      toolbox.commands.descriptorFront.isLocalTab &&
      Services.prefs.getBoolPref(PREF, false)
    );
  },

  isActive(toolbox) {
    return !!browserOf(toolbox)?.browsingContext.inRDMPane;
  },

  // Ask for the mode to toggle, or with SIZE to be on at that size.
  request(toolbox, size = null) {
    Services.obs.notifyObservers(
      browserOf(toolbox),
      "devtools-responsive-request",
      size && JSON.stringify(size)
    );
  },
};
