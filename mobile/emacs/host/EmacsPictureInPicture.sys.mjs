/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

import { getActorFor } from "moz-src:///toolkit/actors/PictureInPictureChild.sys.mjs";

/**
 * What requestPictureInPicture() and exitPictureInPicture() of pages come
 * to, as dom/media/nsIMediaPictureInPictureProvider.idl has it: the page
 * of its own the host shows a video in.  Without it pages are told there is
 * no picture-in-picture, and disable their buttons for it.
 */
class Provider {
  QueryInterface = ChromeUtils.generateQI(["nsIMediaPictureInPictureProvider"]);

  async openMediaPictureInPictureWindow(video) {
    if (video.isCloningElementVisually) {
      return;
    }
    await video.documentGlobal.docShell.domWindow.windowGlobalChild
      .getActor("GeckoViewPictureInPictureSource")
      .request(video);
  }

  async closeMediaPictureInPictureWindow(video) {
    await getActorFor(video)?.closePictureInPicture({ reason: "Api" });
  }
}

export function EmacsPictureInPicture() {
  return new Provider();
}
