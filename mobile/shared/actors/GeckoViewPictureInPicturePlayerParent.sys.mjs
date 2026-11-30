/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

import { GeckoViewActorParent } from "resource://gre/modules/GeckoViewActorParent.sys.mjs";
import { GeckoViewUtils } from "resource://gre/modules/GeckoViewUtils.sys.mjs";

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  GeckoViewPictureInPictureController:
    "resource://gre/modules/GeckoViewPictureInPicture.sys.mjs",
});

const { debug } = GeckoViewUtils.initLogging(
  "GeckoViewPictureInPicturePlayer[P]"
);

// Stands in for toolkit's PictureInPictureParent. That one forwards every message to the XUL
// player window so it can update its controls; GeckoView has no such window, because the
// embedder owns the picture-in-picture surface, so the embedder gets them, on the player's
// session, as "GeckoView:PictureInPicture:State" with the message's name less its prefix.
export class GeckoViewPictureInPicturePlayerParent extends GeckoViewActorParent {
  receiveMessage(msg) {
    switch (msg.name) {
      case "PictureInPicture:Close": {
        return lazy.GeckoViewPictureInPictureController.askEmbedderToClose(
          this.browser
        );
      }
      default: {
        debug`player message ${msg.name}`;
        this.eventDispatcher?.sendRequest("GeckoView:PictureInPicture:State", {
          name: msg.name.replace("PictureInPicture:", ""),
          // Without what no message to the embedder can hold, such as a position in a video
          // that has no end.
          data: JSON.parse(JSON.stringify(msg.data ?? {})),
        });
        return null;
      }
    }
  }

  setupPlayer(videoRef) {
    return this.sendQuery("PictureInPicture:SetupPlayer", {
      videoRef,
      isPipApiRequest: false,
    });
  }
}
