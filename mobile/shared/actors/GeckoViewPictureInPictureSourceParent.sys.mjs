/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

import { GeckoViewActorParent } from "resource://gre/modules/GeckoViewActorParent.sys.mjs";

const lazy = {};
ChromeUtils.defineESModuleGetters(lazy, {
  GeckoViewPictureInPictureController:
    "resource://gre/modules/GeckoViewPictureInPicture.sys.mjs",
});

// Takes the requests a page makes itself, with requestPictureInPicture(), to
// where the embedder's go.
export class GeckoViewPictureInPictureSourceParent extends GeckoViewActorParent {
  receiveMessage(msg) {
    switch (msg.name) {
      case "GeckoView:PictureInPicture:RequestVideo":
        return lazy.GeckoViewPictureInPictureController.request(
          this.manager,
          msg.data.videoRef,
          this.eventDispatcher
        );
    }
    return null;
  }
}
