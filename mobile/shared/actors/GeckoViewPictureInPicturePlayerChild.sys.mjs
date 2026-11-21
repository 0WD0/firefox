/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

import { PictureInPictureChild } from "moz-src:///toolkit/actors/PictureInPictureChild.sys.mjs";

// The player side of picture-in-picture is identical to desktop's: clone the source video into
// this document, mirror its styling, and stop cloning when the document goes away. Only the
// parent differs, because GeckoView has no XUL player window to drive. The subclass exists
// because JSWindowActor resolves the class name from the actor name, and to tell the embedder,
// which draws the controls and has not seen the video, how the video is to begin with.
export class GeckoViewPictureInPicturePlayerChild extends PictureInPictureChild {
  async setupPlayer(...args) {
    await super.setupPlayer(...args);
    const video = this.getWeakVideo();
    if (!video) {
      return;
    }
    this.sendAsyncMessage(
      video.paused ? "PictureInPicture:Paused" : "PictureInPicture:Playing"
    );
    this.sendAsyncMessage(
      this.videoWrapper.isMuted(video)
        ? "PictureInPicture:Muting"
        : "PictureInPicture:Unmuting"
    );
    this.sendAsyncMessage("PictureInPicture:VolumeChange", {
      volume: this.videoWrapper.getVolume(video),
    });
  }
}
