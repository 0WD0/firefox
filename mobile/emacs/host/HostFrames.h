/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#ifndef mozilla_widget_HostFrames_h
#define mozilla_widget_HostFrames_h

#include "Units.h"
#include "mozilla/layers/NativeLayer.h"
#include "mozilla/widget/IMEData.h"
#include "nsTArray.h"

namespace mozilla {

namespace layers {
class NativeLayerRemoteWayland;
}  // namespace layers

namespace widget {

class DRMFormat;
class TextEventDispatcherListener;

// The layer root of a view the host presents (gfxPlatform::HostPresentsFrames).
// Its layers are drawn into dmabufs, and every finished frame goes to the host
// on the frame channel, frames.h.
class HostNativeLayerRoot final : public layers::NativeLayerRoot {
 public:
  explicit HostNativeLayerRoot(uint32_t aView);

  already_AddRefed<layers::NativeLayer> CreateLayer(
      const gfx::IntSize& aSize, bool aIsOpaque,
      layers::SurfacePoolHandle* aSurfacePoolHandle) override;
  already_AddRefed<layers::NativeLayer> CreateLayerForExternalTexture(
      bool aIsOpaque) override;

  void AppendLayer(layers::NativeLayer* aLayer) override;
  void RemoveLayer(layers::NativeLayer* aLayer) override;
  void SetLayers(const nsTArray<RefPtr<layers::NativeLayer>>& aLayers) override;

  bool CommitToScreen() override;

 private:
  ~HostNativeLayerRoot() override;

  const uint32_t mView;
  RefPtr<DRMFormat> mFormat;
  nsTArray<RefPtr<layers::NativeLayerRemoteWayland>> mLayers;
  // The buffer of the frame sent last, so that a commit without a new frame
  // sends nothing.
  uint32_t mSent = 0;
};

// Tells the host the pointer shape, a CSS cursor name, for a view.
void HostSetCursor(uint32_t aView, const char* aName);

// The native input context of every view: the host's keyboard and its input
// method send key events and text through it.
TextEventDispatcherListener* HostKeyboardListener();

// Tells the host what has a view's keyboard focus now.
void HostSetInputContext(uint32_t aView, const InputContext& aContext,
                         const InputContextAction& aAction);

// The colors of the field getting or having the IME focus, as 0xRRGGBB: of
// its text, of what shows behind it, and of its caret, and whether its text
// shows at all.
void HostSetFieldLook(uint32_t aColor, uint32_t aBackground, uint32_t aCaret,
                      bool aShows);

// Tells the host whether a view's page is fullscreen and holds the pointer.
void HostSetScreen(uint32_t aView, bool aFullscreen, bool aPointerLocked);

// Tells the host that the view of a popup shows at aRect of the view of its
// window, aRoot, or with an empty aRect that it no longer shows.
void HostPlacePopup(uint32_t aView, uint32_t aRoot,
                    const LayoutDeviceIntRect& aRect);

}  // namespace widget
}  // namespace mozilla

#endif  // mozilla_widget_HostFrames_h
