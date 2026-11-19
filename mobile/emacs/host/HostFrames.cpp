/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "mozilla/widget/HostFrames.h"

#include <sys/socket.h>
#include <sys/un.h>
#include <unordered_map>

#include "frames.h"
#include "mozilla/Mutex.h"
#include "mozilla/gfx/FileHandleWrapper.h"
#include "mozilla/gfx/Logging.h"
#include "mozilla/gfx/gfxVars.h"
#include "mozilla/layers/LayersSurfaces.h"
#include "mozilla/layers/NativeLayerRemoteWayland.h"
#include "mozilla/layers/SurfacePoolWayland.h"
#include "mozilla/webrender/RenderThread.h"
#include "mozilla/widget/DMABufDevice.h"
#include "mozilla/widget/DMABufFormats.h"
#include "mozilla/widget/DMABufSurface.h"
#include "mozilla/widget/WaylandBuffer.h"
#include "nsThreadUtils.h"
#include "prenv.h"

namespace mozilla::widget {

namespace {

// Gecko's end of the frame channel.  Frames are sent from the render thread;
// the host's packets are read on a thread of their own.
class FrameChannel final {
 public:
  static FrameChannel& Get() {
    static FrameChannel sChannel;
    return sChannel;
  }

  void Send(uint32_t aView, DMABufSurface* aSurface);

 private:
  FrameChannel();

  void Read();
  void Release(uint32_t aBuffer);

  int mSocket;
  nsCOMPtr<nsIThread> mReader;
  Mutex mMutex{"FrameChannel"};
  // Buffers the host has not released.  Each holds a global reference on its
  // surface, which keeps the surface pool from handing it out again.
  std::unordered_map<uint32_t, RefPtr<DMABufSurface>> mHeld
      MOZ_GUARDED_BY(mMutex);
};

FrameChannel::FrameChannel()
    : mSocket(socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0)) {
  sockaddr_un address{};
  address.sun_family = AF_UNIX;
  strncpy(address.sun_path, PR_GetEnv("EMACS_GECKO_FRAMES"),
          sizeof(address.sun_path) - 1);
  if (connect(mSocket, reinterpret_cast<sockaddr*>(&address),
              sizeof(address)) < 0) {
    gfxCriticalNote << "Cannot connect to the host's frame channel at "
                    << address.sun_path;
    return;
  }
  NS_NewNamedThread(
      "HostFrames", getter_AddRefs(mReader),
      NS_NewRunnableFunction("FrameChannel::Read", [this] { Read(); }));
}

void FrameChannel::Send(uint32_t aView, DMABufSurface* aSurface) {
  layers::SurfaceDescriptor descriptor;
  if (!aSurface->Serialize(descriptor)) {
    gfxCriticalNoteOnce << "Cannot describe a frame for the host";
    return;
  }
  const auto& buffer = descriptor.get_SurfaceDescriptorDMABuf();

  emacs_frame frame{};
  frame.type = EMACS_FRAME;
  frame.view = aView;
  frame.buffer = buffer.uid();
  frame.width = buffer.width()[0];
  frame.height = buffer.height()[0];
  frame.format = buffer.fourccFormat();
  frame.modifier_lo = uint32_t(buffer.modifier()[0]);
  frame.modifier_hi = uint32_t(buffer.modifier()[0] >> 32);
  frame.planes = buffer.fds().Length();

  int fds[EMACS_FRAME_MAX_PLANES + 1];
  size_t count = 0;
  for (; count < frame.planes; count++) {
    fds[count] = buffer.fds()[count]->GetHandle();
    frame.offset[count] = buffer.offsets()[count];
    frame.stride[count] = buffer.strides()[count];
  }
  if (!buffer.fence().IsEmpty()) {
    frame.fence = 1;
    fds[count++] = buffer.fence()[0]->GetHandle();
  }

  {
    MutexAutoLock lock(mMutex);
    mHeld.emplace(frame.buffer, aSurface);
  }
  aSurface->GlobalRefAdd();

  char control[CMSG_SPACE(sizeof(fds))] = {};
  iovec data{&frame, sizeof(frame)};
  msghdr message{};
  message.msg_iov = &data;
  message.msg_iovlen = 1;
  message.msg_control = control;
  message.msg_controllen = CMSG_SPACE(count * sizeof(int));
  cmsghdr* rights = CMSG_FIRSTHDR(&message);
  rights->cmsg_level = SOL_SOCKET;
  rights->cmsg_type = SCM_RIGHTS;
  rights->cmsg_len = CMSG_LEN(count * sizeof(int));
  memcpy(CMSG_DATA(rights), fds, count * sizeof(int));
  if (sendmsg(mSocket, &message, MSG_NOSIGNAL) < 0) {
    Release(frame.buffer);
  }
}

void FrameChannel::Read() {
  union {
    uint32_t type;
    emacs_frame_release release;
    emacs_frame_done done;
  } packet;
  while (recv(mSocket, &packet, sizeof(packet), 0) > 0) {
    if (packet.type == EMACS_FRAME_RELEASE) {
      Release(packet.release.buffer);
    }
  }
}

void FrameChannel::Release(uint32_t aBuffer) {
  RefPtr<DMABufSurface> surface;
  {
    MutexAutoLock lock(mMutex);
    auto held = mHeld.find(aBuffer);
    if (held == mHeld.end()) {
      return;
    }
    surface = std::move(held->second);
    mHeld.erase(held);
  }
  surface->GlobalRefRelease();
  // The pool may have dropped the surface while the host showed it; its GL
  // objects must go on the render thread.
  nsCOMPtr<nsIThread> thread = wr::RenderThread::GetRenderThread();
  thread->Dispatch(NS_NewRunnableFunction(
      "FrameChannel::Release", [surface = std::move(surface)] {}));
}

}  // namespace

HostNativeLayerRoot::HostNativeLayerRoot(uint32_t aView) : mView(aView) {
  if (!gfx::gfxVars::UseDMABufSurfaceExport()) {
    if (auto* formats = GetGlobalDMABufFormats()) {
      mFormat = formats->GetDRMFormat(GBM_FORMAT_ARGB8888);
    }
    if (!mFormat) {
      mFormat = new DRMFormat(GBM_FORMAT_ARGB8888);
    }
  }
}

HostNativeLayerRoot::~HostNativeLayerRoot() = default;

already_AddRefed<layers::NativeLayer> HostNativeLayerRoot::CreateLayer(
    const gfx::IntSize& aSize, bool aIsOpaque,
    layers::SurfacePoolHandle* aSurfacePoolHandle) {
  return MakeAndAddRef<layers::NativeLayerRemoteWayland>(
      aSize, aIsOpaque, aSurfacePoolHandle->AsSurfacePoolHandleWayland(),
      mFormat);
}

already_AddRefed<layers::NativeLayer>
HostNativeLayerRoot::CreateLayerForExternalTexture(bool aIsOpaque) {
  return MakeAndAddRef<layers::NativeLayerRemoteWayland>(aIsOpaque);
}

void HostNativeLayerRoot::AppendLayer(layers::NativeLayer* aLayer) {
  mLayers.AppendElement(aLayer->AsNativeLayerRemoteWayland());
}

void HostNativeLayerRoot::RemoveLayer(layers::NativeLayer* aLayer) {
  mLayers.RemoveElement(aLayer);
}

void HostNativeLayerRoot::SetLayers(
    const nsTArray<RefPtr<layers::NativeLayer>>& aLayers) {
  mLayers.Clear();
  for (const auto& layer : aLayers) {
    mLayers.AppendElement(layer->AsNativeLayerRemoteWayland());
  }
}

bool HostNativeLayerRoot::CommitToScreen() {
  // WebRender composites the whole view into one layer for now, so the first
  // layer is the frame.
  if (mLayers.IsEmpty()) {
    return true;
  }
  RefPtr<WaylandBuffer> buffer = mLayers[0]->FrontBuffer();
  DMABufSurface* surface = buffer ? buffer->GetDMABufSurface() : nullptr;
  if (surface && surface->GetUID() != mSent) {
    mSent = surface->GetUID();
    FrameChannel::Get().Send(mView, surface);
  }
  return true;
}

}  // namespace mozilla::widget
