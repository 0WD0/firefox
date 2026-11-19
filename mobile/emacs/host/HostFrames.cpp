/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "mozilla/widget/HostFrames.h"

#include <gdk/gdkkeysyms-compat.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unordered_map>

#include "frames.h"
#include "mozilla/MouseEvents.h"
#include "mozilla/Mutex.h"
#include "mozilla/TextEventDispatcher.h"
#include "mozilla/TextEventDispatcherListener.h"
#include "mozilla/TextEvents.h"
#include "mozilla/TextUtils.h"
#include "mozilla/TimeStamp.h"
#include "mozilla/ClearOnShutdown.h"
#include "mozilla/StaticPtr.h"
#include "mozilla/dom/MouseEventBinding.h"
#include "mozilla/dom/WheelEventBinding.h"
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
#include "mozilla/widget/HeadlessWidget.h"
#include "mozilla/widget/WaylandBuffer.h"
#include "nsThreadUtils.h"
#include "prenv.h"

namespace mozilla::widget {

namespace {

// What the host's pointer does over a view, as it comes off the channel.
union PointerPacket {
  uint32_t type;
  emacs_pointer_motion motion;
  emacs_pointer_button button;
  emacs_pointer_axis axis;
  emacs_pointer_leave leave;
};

// A session window has no native pointer; the host's is the real one over
// its view.  This makes the widget events a native widget would make.
class HostPointer final {
 public:
  static void Handle(const PointerPacket& aPacket);

 private:
  // The DOM mask of the buttons held down.
  uint32_t mButtons = 0;
  // The last press, to tell a double click from two clicks.
  TimeStamp mPressed;
  LayoutDeviceIntPoint mPressedAt;
  uint32_t mPressedButton = 0;
  int32_t mClicks = 0;
};

void HostPointer::Handle(const PointerPacket& aPacket) {
  // Main thread only, like the widgets.
  static std::unordered_map<uint32_t, HostPointer> sPointers;

  RefPtr<HeadlessWidget> widget =
      HeadlessWidget::FromHostView(aPacket.motion.view);
  if (!widget) {
    sPointers.erase(aPacket.motion.view);
    return;
  }
  HostPointer& pointer = sPointers[aPacket.motion.view];

  // Every packet but the leave starts like a motion.
  const auto& at = aPacket.motion;
  const bool leave = aPacket.type == EMACS_POINTER_LEAVE;
  const LayoutDeviceIntPoint point =
      leave ? pointer.mPressedAt
            : LayoutDeviceIntPoint(NSToIntRound(at.x), NSToIntRound(at.y));
  Modifiers modifiers = MODIFIER_NONE;
  if (!leave) {
    modifiers |= at.modifiers & EMACS_SHIFT ? MODIFIER_SHIFT : 0;
    modifiers |= at.modifiers & EMACS_CONTROL ? MODIFIER_CONTROL : 0;
    modifiers |= at.modifiers & EMACS_ALT ? MODIFIER_ALT : 0;
    modifiers |= at.modifiers & EMACS_META ? MODIFIER_META : 0;
  }
  auto init = [&](WidgetMouseEventBase& aEvent) {
    aEvent.mRefPoint = point;
    aEvent.mModifiers = modifiers;
    aEvent.mButtons = pointer.mButtons;
    aEvent.mInputSource = dom::MouseEvent_Binding::MOZ_SOURCE_MOUSE;
    aEvent.AssignEventTime(WidgetEventTime());
  };

  switch (aPacket.type) {
    case EMACS_POINTER_MOTION: {
      WidgetMouseEvent event(true, eMouseMove, widget,
                             WidgetMouseEvent::eReal);
      init(event);
      widget->DispatchInputEvent(&event);
      break;
    }
    case EMACS_POINTER_LEAVE: {
      WidgetMouseEvent event(true, eMouseExitFromWidget, widget,
                             WidgetMouseEvent::eReal);
      init(event);
      event.mExitFrom = Some(WidgetMouseEvent::ePlatformTopLevel);
      widget->DispatchInputEvent(&event);
      break;
    }
    case EMACS_POINTER_BUTTON: {
      const auto& button = aPacket.button;
      // The DOM counts the right button before the middle one in its mask.
      static const uint32_t kFlags[] = {
          MouseButtonsFlag::ePrimaryFlag, MouseButtonsFlag::eMiddleFlag,
          MouseButtonsFlag::eSecondaryFlag, MouseButtonsFlag::e4thFlag,
          MouseButtonsFlag::e5thFlag};
      if (button.button >= std::size(kFlags)) {
        break;
      }
      if (button.pressed) {
        pointer.mButtons |= kFlags[button.button];
        const TimeStamp now = TimeStamp::Now();
        const LayoutDeviceIntPoint moved = point - pointer.mPressedAt;
        const bool again =
            pointer.mClicks && pointer.mClicks < 3 &&
            button.button == pointer.mPressedButton &&
            (now - pointer.mPressed).ToMilliseconds() < 400 &&
            std::abs(moved.x.value) <= 4 && std::abs(moved.y.value) <= 4;
        pointer.mClicks = again ? pointer.mClicks + 1 : 1;
        pointer.mPressed = now;
        pointer.mPressedAt = point;
        pointer.mPressedButton = button.button;
      } else {
        pointer.mButtons &= ~kFlags[button.button];
      }
      WidgetMouseEvent event(true, button.pressed ? eMouseDown : eMouseUp,
                             widget, WidgetMouseEvent::eReal);
      init(event);
      event.mButton = button.button;
      event.mClickCount = pointer.mClicks;
      widget->DispatchInputEvent(&event);
      // As on other Linux widgets, the context menu opens on the press.
      if (button.pressed && button.button == MouseButton::eSecondary &&
          !widget->Destroyed()) {
        WidgetPointerEvent menu(true, eContextMenu, widget);
        init(menu);
        menu.mButton = MouseButton::eSecondary;
        menu.mClickCount = 1;
        widget->DispatchInputEvent(&menu);
      }
      break;
    }
    case EMACS_POINTER_AXIS: {
      const auto& axis = aPacket.axis;
      WidgetWheelEvent event(true, eWheel, widget);
      init(event);
      event.mIsNoLineOrPageDelta = true;
      if (axis.notches_x || axis.notches_y) {
        // Three lines to the notch, like the other Linux widgets.
        event.mDeltaMode = dom::WheelEvent_Binding::DOM_DELTA_LINE;
        event.mWheelTicksX = axis.notches_x / 120.0;
        event.mWheelTicksY = axis.notches_y / 120.0;
        event.mDeltaX = event.mWheelTicksX * 3;
        event.mDeltaY = event.mWheelTicksY * 3;
      } else {
        event.mDeltaMode = dom::WheelEvent_Binding::DOM_DELTA_PIXEL;
        event.mDeltaX = axis.dx;
        event.mDeltaY = axis.dy;
      }
      widget->DispatchInputEvent(&event);
      break;
    }
  }
}

static Modifiers ToModifiers(uint32_t aHost) {
  return (aHost & EMACS_SHIFT ? MODIFIER_SHIFT : 0) |
         (aHost & EMACS_CONTROL ? MODIFIER_CONTROL : 0) |
         (aHost & EMACS_ALT ? MODIFIER_ALT : 0) |
         (aHost & EMACS_META ? MODIFIER_META : 0);
}

static KeyNameIndex KeyNameOf(uint32_t aKeysym) {
  // GDK's key values are XKB's keysyms.
  switch (aKeysym) {
#define NS_NATIVE_KEY_TO_DOM_KEY_NAME_INDEX(aNativeKey, aKeyNameIndex) \
  case aNativeKey:                                                     \
    return aKeyNameIndex;
#include "NativeKeyToDOMKeyName.inc"
#undef NS_NATIVE_KEY_TO_DOM_KEY_NAME_INDEX
    default:
      return KEY_NAME_INDEX_Unidentified;
  }
}

static CodeNameIndex CodeNameOf(uint32_t aKeycode) {
  // GTK's hardware keycodes are XKB's keycodes.
  switch (aKeycode) {
#define NS_NATIVE_KEY_TO_DOM_CODE_NAME_INDEX(aNativeKey, aCodeNameIndex) \
  case aNativeKey:                                                       \
    return aCodeNameIndex;
#include "NativeKeyToDOMCodeName.inc"
#undef NS_NATIVE_KEY_TO_DOM_CODE_NAME_INDEX
    default:
      return CODE_NAME_INDEX_UNKNOWN;
  }
}

// The keyCode of a key that types a character: what it is on a US
// keyboard, as GTK's widgets do for keys that type no ASCII.
static uint32_t PrintableKeyCodeOf(CodeNameIndex aCode, char32_t aText) {
  if (aText == ' ') {
    return NS_VK_SPACE;
  }
  nsAutoString code;
  WidgetKeyboardEvent::GetDOMCodeName(aCode, code);
  if (code.Length() == 4 && StringBeginsWith(code, u"Key"_ns)) {
    return code[3];
  }
  if (code.Length() == 6 && StringBeginsWith(code, u"Digit"_ns)) {
    return code[5];
  }
  if (const uint32_t keyCode =
          WidgetKeyboardEvent::GetFallbackKeyCodeOfPunctuationKey(aCode)) {
    return keyCode;
  }
  if (aText < 0x80 && IsAsciiAlphanumeric(char(aText))) {
    return IsAsciiLowercaseAlpha(char(aText)) ? aText - 0x20 : aText;
  }
  return 0;
}

// The host is the keyboard of every view, and its input method too: this
// is the native input context that their key events and text come from.
class HostKeyboard final : public TextEventDispatcherListener {
 public:
  NS_DECL_ISUPPORTS

  static HostKeyboard* Get() {
    static StaticRefPtr<HostKeyboard> sKeyboard;
    if (!sKeyboard) {
      sKeyboard = new HostKeyboard();
      ClearOnShutdown(&sKeyboard);
    }
    return sKeyboard;
  }

  static void Key(const emacs_key& aKey);
  static void Text(uint32_t aView, const nsACString& aText);

  NS_IMETHOD NotifyIME(TextEventDispatcher*,
                       const IMENotification&) override {
    return NS_OK;
  }
  NS_IMETHOD_(IMENotificationRequests) GetIMENotificationRequests() override {
    return IMENotificationRequests();
  }
  NS_IMETHOD_(void) OnRemovedFrom(TextEventDispatcher*) override {}
  NS_IMETHOD_(void)
  WillDispatchKeyboardEvent(TextEventDispatcher*, WidgetKeyboardEvent&,
                            uint32_t, void*) override {}

 private:
  ~HostKeyboard() = default;

  static RefPtr<TextEventDispatcher> Begin(HeadlessWidget* aWidget) {
    RefPtr<TextEventDispatcher> dispatcher = aWidget->GetTextEventDispatcher();
    return NS_SUCCEEDED(dispatcher->BeginNativeInputTransaction()) ? dispatcher
                                                                   : nullptr;
  }
};

NS_IMPL_ISUPPORTS(HostKeyboard, TextEventDispatcherListener,
                  nsISupportsWeakReference)

void HostKeyboard::Key(const emacs_key& aKey) {
  RefPtr<HeadlessWidget> widget = HeadlessWidget::FromHostView(aKey.view);
  RefPtr<TextEventDispatcher> dispatcher = widget ? Begin(widget) : nullptr;
  if (!dispatcher) {
    return;
  }
  const EventMessage message = aKey.pressed ? eKeyDown : eKeyUp;
  auto init = [&](WidgetKeyboardEvent& aEvent) {
    aEvent.mModifiers = ToModifiers(aKey.modifiers);
    aEvent.mIsRepeat = aKey.repeat && aEvent.mMessage != eKeyUp;
    aEvent.mCodeNameIndex = CodeNameOf(aKey.keycode);
    aEvent.mLocation =
        WidgetKeyboardEvent::ComputeLocationFromCodeValue(aEvent.mCodeNameIndex);
    aEvent.mKeyNameIndex = KeyNameOf(aKey.keysym);
    if (aEvent.mKeyNameIndex == KEY_NAME_INDEX_Unidentified && aKey.text) {
      aEvent.mKeyNameIndex = KEY_NAME_INDEX_USE_STRING;
      AppendUCS4ToUTF16(aKey.text, aEvent.mKeyValue);
      aEvent.mKeyCode = PrintableKeyCodeOf(aEvent.mCodeNameIndex, aKey.text);
    } else {
      aEvent.mKeyCode = WidgetKeyboardEvent::ComputeKeyCodeFromKeyNameIndex(
          aEvent.mKeyNameIndex);
    }
    aEvent.AssignEventTime(WidgetEventTime());
  };
  nsEventStatus status = nsEventStatus_eIgnore;
  WidgetKeyboardEvent event(true, message, widget);
  init(event);
  dispatcher->DispatchKeyboardEvent(message, event, status);
  if (message == eKeyDown && !widget->Destroyed()) {
    WidgetKeyboardEvent press(true, eKeyPress, widget);
    init(press);
    dispatcher->MaybeDispatchKeypressEvents(press, status);
  }
}

void HostKeyboard::Text(uint32_t aView, const nsACString& aText) {
  RefPtr<HeadlessWidget> widget = HeadlessWidget::FromHostView(aView);
  RefPtr<TextEventDispatcher> dispatcher = widget ? Begin(widget) : nullptr;
  if (!dispatcher) {
    return;
  }
  NS_ConvertUTF8toUTF16 text(aText);
  nsEventStatus status = nsEventStatus_eIgnore;
  dispatcher->CommitComposition(status, &text);
}

// Gecko's end of the frame channel.  Frames are sent from the render thread
// and the rest from the main thread; the host's packets are read on a
// thread of their own.
class FrameChannel final {
 public:
  static FrameChannel& Get() {
    static FrameChannel sChannel;
    return sChannel;
  }

  void Send(uint32_t aView, DMABufSurface* aSurface);
  void SendCursor(uint32_t aView, const char* aName);
  template <typename Packet>
  void SendPacket(const Packet& aPacket) {
    send(mSocket, &aPacket, sizeof(aPacket), MSG_NOSIGNAL);
  }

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

void FrameChannel::SendCursor(uint32_t aView, const char* aName) {
  emacs_view_cursor cursor{EMACS_VIEW_CURSOR, aView, {}};
  strncpy(cursor.name, aName, sizeof(cursor.name) - 1);
  SendPacket(cursor);
}

void FrameChannel::Read() {
  union {
    uint32_t type;
    emacs_frame_release release;
    emacs_frame_done done;
    PointerPacket pointer;
    emacs_key key;
    emacs_text text;
  } packet;
  ssize_t size;
  while ((size = recv(mSocket, &packet, sizeof(packet), 0)) > 0) {
    switch (packet.type) {
      case EMACS_FRAME_RELEASE:
        Release(packet.release.buffer);
        break;
      case EMACS_POINTER_MOTION:
      case EMACS_POINTER_BUTTON:
      case EMACS_POINTER_AXIS:
      case EMACS_POINTER_LEAVE:
        NS_DispatchToMainThread(NS_NewRunnableFunction(
            "HostPointer::Handle",
            [pointer = packet.pointer] { HostPointer::Handle(pointer); }));
        break;
      case EMACS_KEY:
        NS_DispatchToMainThread(NS_NewRunnableFunction(
            "HostKeyboard::Key",
            [key = packet.key] { HostKeyboard::Key(key); }));
        break;
      case EMACS_TEXT: {
        const size_t length = size - offsetof(emacs_text, text);
        NS_DispatchToMainThread(NS_NewRunnableFunction(
            "HostKeyboard::Text",
            [view = packet.text.view,
             text = nsCString(packet.text.text, length)] {
              HostKeyboard::Text(view, text);
            }));
        break;
      }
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

void HostSetCursor(uint32_t aView, const char* aName) {
  FrameChannel::Get().SendCursor(aView, aName);
}

TextEventDispatcherListener* HostKeyboardListener() {
  return HostKeyboard::Get();
}

void HostSetInputContext(uint32_t aView, const InputContext& aContext,
                         const InputContextAction& aAction) {
  emacs_view_focus focus{EMACS_VIEW_FOCUS, aView};
  focus.editable = aContext.mIMEState.mEnabled == IMEEnabled::Password ? 2
                   : aContext.mIMEState.IsEditable()                  ? 1
                                                                      : 0;
  focus.change = aAction.mFocusChange == InputContextAction::GOT_FOCUS
                     ? EMACS_FOCUS_GOT
                 : aAction.mFocusChange == InputContextAction::LOST_FOCUS
                     ? EMACS_FOCUS_LOST
                     : EMACS_FOCUS_SAME;
  // A click in the focused field changes nothing but comes from the user too.
  focus.user = aAction.mCause != InputContextAction::CAUSE_UNKNOWN &&
               aAction.mCause != InputContextAction::CAUSE_UNKNOWN_CHROME;
  FrameChannel::Get().SendPacket(focus);
}

void HostSetScreen(uint32_t aView, bool aFullscreen, bool aPointerLocked) {
  FrameChannel::Get().SendPacket(
      emacs_view_screen{EMACS_VIEW_SCREEN, aView, aFullscreen, aPointerLocked});
}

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
