/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "mozilla/widget/HostFrames.h"

#include <gdk/gdkkeysyms-compat.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <memory>
#include <unordered_map>

#include "frames.h"
#include "mozilla/MouseEvents.h"
#include "mozilla/Mutex.h"
#include "mozilla/TextEventDispatcher.h"
#include "mozilla/TextEventDispatcherListener.h"
#include "mozilla/TextEvents.h"
#include "mozilla/TextUtils.h"
#include "mozilla/TimeStamp.h"
#include "mozilla/Utf16.h"
#include "mozilla/ClearOnShutdown.h"
#include "mozilla/ScopeExit.h"
#include "mozilla/StaticPtr.h"
#include "mozilla/dom/BrowserParent.h"
#include "mozilla/dom/MouseEventBinding.h"
#include "mozilla/dom/WheelEventBinding.h"
#include "mozilla/gfx/FileHandleWrapper.h"
#include "mozilla/gfx/Logging.h"
#include "mozilla/gfx/gfxVars.h"
#include "mozilla/ipc/BigBuffer.h"
#include "mozilla/layers/LayersSurfaces.h"
#include "mozilla/layers/NativeLayerRemoteWayland.h"
#include "mozilla/layers/SurfacePoolWayland.h"
#include "mozilla/webrender/RenderThread.h"
#include "mozilla/widget/DMABufDevice.h"
#include "mozilla/widget/DMABufFormats.h"
#include "mozilla/widget/DMABufSurface.h"
#include "mozilla/widget/HeadlessWidget.h"
#include "mozilla/widget/WaylandBuffer.h"
#include "nsIRollupListener.h"
#include "nsITimer.h"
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

// A press or a turn of the wheel outside the open popups rolls them up, as
// on GTK, but not one in a menu of the same kind as the open one, which may
// be its submenu.  True if the event was the rollup's alone.
static bool RollupOutside(nsIWidget* aWidget, const LayoutDeviceIntPoint& aPoint,
                          bool aIsWheel) {
  nsIRollupListener* listener = nsIWidget::GetActiveRollupListener();
  nsCOMPtr<nsIWidget> popup = listener ? listener->GetRollupWidget() : nullptr;
  if (!popup || popup == aWidget) {
    return false;
  }
  bool consume = false;
  if (aIsWheel) {
    consume = listener->ShouldConsumeOnMouseWheelEvent();
    if (!listener->ShouldRollupOnMouseWheelEvent()) {
      return consume;
    }
  }
  nsIRollupListener::RollupOptions options;
  AutoTArray<nsIWidget*, 5> chain;
  const uint32_t sameKind = listener->GetSubmenuWidgetChain(&chain);
  if (const auto index = chain.IndexOf(aWidget); index != chain.NoIndex) {
    if (index < sameKind) {
      return consume;
    }
    options.mCount = sameKind;
  }
  const LayoutDeviceIntPoint point = aPoint + aWidget->WidgetToScreenOffset();
  if (!aIsWheel) {
    options.mPoint = &point;
  }
  return listener->Rollup(options) || consume;
}

// The host no longer shows a view, whose popups close.
static void Rollup(uint32_t aView) {
  nsIRollupListener* listener = nsIWidget::GetActiveRollupListener();
  nsCOMPtr<nsIWidget> popup = listener ? listener->GetRollupWidget() : nullptr;
  if (popup && popup->GetTopLevelWidget() == HeadlessWidget::FromHostView(aView)) {
    listener->Rollup({});
  }
}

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
      if (button.button >= std::size(kFlags) ||
          (button.pressed && RollupOutside(widget, point, false))) {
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
      if (RollupOutside(widget, point, true)) {
        break;
      }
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

// A finger on a view: the widget takes it as its native touch, through APZ,
// which pans and zooms the page and makes clicks of taps.
static void HostTouch(const emacs_touch& aTouch) {
  RefPtr<HeadlessWidget> widget = HeadlessWidget::FromHostView(aTouch.view);
  if (!widget) {
    return;
  }
  const LayoutDeviceIntPoint point(NSToIntRound(aTouch.x),
                                   NSToIntRound(aTouch.y));
  widget->SynthesizeNativeTouchPoint(
      uint32_t(aTouch.id),
      aTouch.phase == EMACS_TOUCH_UP       ? TOUCH_REMOVE
      : aTouch.phase == EMACS_TOUCH_CANCEL ? TOUCH_CANCEL
                                           : TOUCH_CONTACT,
      point + widget->WidgetToScreenOffset(), 1.0, 90, nullptr);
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

// The UTF-16 offset of the code point at CODE_POINTS in TEXT, or TEXT's
// length past its end.
static uint32_t ToUTF16(const nsAString& aText, uint32_t aCodePoints) {
  const uint32_t length = aText.Length();
  uint32_t offset = 0;
  for (; aCodePoints && offset < length; aCodePoints--) {
    offset += offset + 1 < length && IsSurrogatePair(aText[offset],
                                                          aText[offset + 1])
                  ? 2
                  : 1;
  }
  return offset;
}

// How many code points there are before the UTF-16 OFFSET in TEXT.
static uint32_t ToCodePoints(const nsAString& aText, uint32_t aOffset) {
  aOffset = std::min<uint32_t>(aOffset, aText.Length());
  uint32_t count = aOffset;
  for (uint32_t i = 1; i < aOffset; i++) {
    count -= IsSurrogatePair(aText[i - 1], aText[i]);
  }
  return count;
}

static RefPtr<TextEventDispatcher> BeginInput(HeadlessWidget* aWidget) {
  RefPtr<TextEventDispatcher> dispatcher = aWidget->GetTextEventDispatcher();
  return NS_SUCCEEDED(dispatcher->BeginNativeInputTransaction()) ? dispatcher
                                                                 : nullptr;
}

// The text and selection of the field focused in WIDGET, in UTF-16.  In a
// session window they come from the content cache of its remote browser.
static bool QueryField(HeadlessWidget* aWidget, nsString& aText,
                       uint32_t& aAnchor, uint32_t& aFocus) {
  WidgetQueryContentEvent text(true, eQueryTextContent, aWidget);
  text.InitForQueryTextContent(0, UINT32_MAX);
  aWidget->DispatchEvent(&text);
  if (text.Failed()) {
    return false;
  }
  aText = text.mReply->DataRef();
  WidgetQueryContentEvent selection(true, eQuerySelectedText, aWidget);
  aWidget->DispatchEvent(&selection);
  if (selection.DidNotFindSelection()) {
    aAnchor = aFocus = aText.Length();
  } else {
    aAnchor = selection.mReply->AnchorOffset();
    aFocus = selection.mReply->FocusOffset();
  }
  return true;
}

// The host is the keyboard of every view, and its input method too: this
// is the native input context that their key events and text come from.
// As an input method, it keeps a copy of the text field that has the focus
// (there is one at a time); see emacs_field in frames.h.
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

  void Edit(uint32_t aView, uint32_t aGeneration, uint32_t aSerial,
            uint32_t aStart, uint32_t aEnd, const nsACString& aText);
  void Select(const emacs_field_select& aSelect);
  void Resync(const emacs_field_resync& aResync);
  void Picture(const emacs_field_picture& aPicture, int aFd);
  // The colors of the field getting or having the focus, and whether its
  // text shows.
  void Look(uint32_t aColor, uint32_t aBackground, uint32_t aCaret,
            bool aShows) {
    mColor = aColor;
    mBackground = aBackground;
    mCaret = aCaret;
    mShows = aShows;
  }

  NS_IMETHOD NotifyIME(TextEventDispatcher* aDispatcher,
                       const IMENotification& aNotification) override;
  NS_IMETHOD_(IMENotificationRequests) GetIMENotificationRequests() override {
    return IMENotificationRequests{IMENotificationRequest::TextChange,
                                   IMENotificationRequest::PositionChange};
  }
  NS_IMETHOD_(void) OnRemovedFrom(TextEventDispatcher*) override {}
  NS_IMETHOD_(void)
  WillDispatchKeyboardEvent(TextEventDispatcher*, WidgetKeyboardEvent&,
                            uint32_t, void*) override {}

 private:
  ~HostKeyboard() = default;

  void Focus(HeadlessWidget* aWidget);
  void Blur();
  void Sync();
  void PostSync();
  void CheckLater();
  void Send(uint32_t aStart, uint32_t aEnd, const nsAString& aText,
            uint32_t aFlags);
  void SendBox(HeadlessWidget* aWidget);
  void ClearPicture();
  RefPtr<TextEventDispatcher> FieldInput(uint32_t aView, uint32_t aGeneration,
                                         uint32_t aSerial);

  // The field's view, 0 when no field is copied.
  uint32_t mView = 0;
  uint32_t mGeneration = 0;
  // The host's last edit or selection.
  uint32_t mSerial = 0;
  // The model of the host's copy and of its selection, in UTF-16.
  nsString mModel;
  uint32_t mAnchor = 0;
  uint32_t mFocus = 0;
  bool mSyncPosted = false;
  // Where the field is in its view and its colors, as the host was told.
  emacs_field_box mBox{};
  uint32_t mColor = 0, mBackground = 0, mCaret = 0;
  bool mShows = true;
  // The page the host's picture of the field went to.
  RefPtr<dom::BrowserParent> mPictureTarget;
  // Edits the page refused change nothing it would tell of; this looks
  // again once the host has been quiet for a while.
  nsCOMPtr<nsITimer> mCheck;
};

NS_IMPL_ISUPPORTS(HostKeyboard, TextEventDispatcherListener,
                  nsISupportsWeakReference)

void HostKeyboard::Key(const emacs_key& aKey) {
  RefPtr<HeadlessWidget> widget = HeadlessWidget::FromHostView(aKey.view);
  RefPtr<TextEventDispatcher> dispatcher = widget ? BeginInput(widget) : nullptr;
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
  RefPtr<TextEventDispatcher> dispatcher = widget ? BeginInput(widget) : nullptr;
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
  void SendPacket(const Packet& aPacket, size_t aSize = sizeof(Packet)) {
    send(mSocket, &aPacket, aSize, MSG_NOSIGNAL);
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
    emacs_touch touch;
    emacs_key key;
    emacs_text text;
    emacs_field_edit edit;
    emacs_field_select select;
    emacs_field_resync resync;
    emacs_field_picture picture;
    emacs_rollup rollup;
  } packet;
  // The parts of a long edit so far.
  nsCString edit;
  ssize_t size;
  for (;;) {
    iovec data{&packet, sizeof(packet)};
    char control[CMSG_SPACE(sizeof(int))];
    msghdr message{};
    message.msg_iov = &data;
    message.msg_iovlen = 1;
    message.msg_control = control;
    message.msg_controllen = sizeof(control);
    if ((size = recvmsg(mSocket, &message, MSG_CMSG_CLOEXEC)) <= 0) {
      break;
    }
    int fd = -1;
    if (cmsghdr* rights = CMSG_FIRSTHDR(&message);
        rights && rights->cmsg_level == SOL_SOCKET &&
        rights->cmsg_type == SCM_RIGHTS) {
      memcpy(&fd, CMSG_DATA(rights), sizeof(fd));
    }
    if (packet.type == EMACS_FIELD_PICTURE) {
      NS_DispatchToMainThread(NS_NewRunnableFunction(
          "HostKeyboard::Picture", [picture = packet.picture, fd] {
            HostKeyboard::Get()->Picture(picture, fd);
          }));
      continue;
    }
    if (fd >= 0) {
      close(fd);
    }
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
      case EMACS_TOUCH:
        NS_DispatchToMainThread(NS_NewRunnableFunction(
            "HostTouch", [touch = packet.touch] { HostTouch(touch); }));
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
      case EMACS_FIELD_EDIT: {
        edit.Append(packet.edit.text, size - offsetof(emacs_field_edit, text));
        if (packet.edit.more) {
          break;
        }
        NS_DispatchToMainThread(NS_NewRunnableFunction(
            "HostKeyboard::Edit",
            [view = packet.edit.view, generation = packet.edit.generation,
             serial = packet.edit.serial, start = packet.edit.start,
             end = packet.edit.end, text = std::move(edit)] {
              HostKeyboard::Get()->Edit(view, generation, serial, start, end,
                                        text);
            }));
        edit.Truncate();
        break;
      }
      case EMACS_FIELD_SELECT:
        NS_DispatchToMainThread(NS_NewRunnableFunction(
            "HostKeyboard::Select", [select = packet.select] {
              HostKeyboard::Get()->Select(select);
            }));
        break;
      case EMACS_ROLLUP:
        NS_DispatchToMainThread(NS_NewRunnableFunction(
            "Rollup", [view = packet.rollup.view] { Rollup(view); }));
        break;
      case EMACS_FIELD_RESYNC:
        NS_DispatchToMainThread(NS_NewRunnableFunction(
            "HostKeyboard::Resync", [resync = packet.resync] {
              HostKeyboard::Get()->Resync(resync);
            }));
        break;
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

NS_IMETHODIMP HostKeyboard::NotifyIME(TextEventDispatcher* aDispatcher,
                                      const IMENotification& aNotification) {
  // Querying the field has to wait until IME state is settled, and the
  // host hears of a field only after the view says what has the focus.
  RefPtr<HeadlessWidget> widget =
      static_cast<HeadlessWidget*>(aDispatcher->GetWidget());
  switch (aNotification.mMessage) {
    case NOTIFY_IME_OF_FOCUS:
      NS_DispatchToCurrentThread(NS_NewRunnableFunction(
          "HostKeyboard::Focus", [widget] { Get()->Focus(widget); }));
      break;
    case NOTIFY_IME_OF_BLUR:
      NS_DispatchToCurrentThread(NS_NewRunnableFunction(
          "HostKeyboard::Blur", [view = widget->HostView()] {
            if (Get()->mView == view) {
              Get()->Blur();
            }
          }));
      break;
    case NOTIFY_IME_OF_TEXT_CHANGE:
    case NOTIFY_IME_OF_SELECTION_CHANGE:
    case NOTIFY_IME_OF_POSITION_CHANGE:
      if (widget->HostView() == mView) {
        PostSync();
      }
      break;
    default:
      break;
  }
  return NS_OK;
}

void HostKeyboard::Focus(HeadlessWidget* aWidget) {
  if (aWidget->Destroyed()) {
    return;
  }
  const InputContext context = aWidget->GetInputContext();
  // Password fields stay in the page.
  if (context.mIMEState.mEnabled == IMEEnabled::Password ||
      context.mHTMLInputType.EqualsLiteral("password") ||
      !QueryField(aWidget, mModel, mAnchor, mFocus)) {
    if (mView) {
      Blur();
    }
    return;
  }
  mView = aWidget->HostView();
  mGeneration++;
  mSerial = 0;
  // Text areas and editable elements have lines, inputs do not.
  const bool multiline = context.mHTMLInputType.IsEmpty() ||
                         context.mHTMLInputType.EqualsLiteral("textarea");
  Send(0, 0, mModel,
       EMACS_FIELD_NEW | (multiline ? EMACS_FIELD_MULTILINE : 0));
  SendBox(aWidget);
}

void HostKeyboard::SendBox(HeadlessWidget* aWidget) {
  WidgetQueryContentEvent query(true, eQueryEditorRect, aWidget);
  aWidget->DispatchEvent(&query);
  if (query.Failed()) {
    return;
  }
  const LayoutDeviceIntRect& rect = query.mReply->mRect;
  emacs_field_box box{EMACS_FIELD_BOX, mView, mGeneration, rect.x, rect.y};
  if (mShows) {
    box.width = rect.width;
    box.height = rect.height;
  }
  box.color = mColor;
  box.background = mBackground;
  box.caret = mCaret;
  if (!memcmp(&box, &mBox, sizeof box)) {
    return;
  }
  mBox = box;
  FrameChannel::Get().SendPacket(box);
}

void HostKeyboard::ClearPicture() {
  if (mPictureTarget && !mPictureTarget->IsDestroyed()) {
    (void)mPictureTarget->SendHostFieldPicture(ipc::BigBuffer(), gfx::IntSize());
  }
  mPictureTarget = nullptr;
}

void HostKeyboard::Picture(const emacs_field_picture& aPicture, int aFd) {
  // Released as soon as it is copied, or found to be for a field gone.
  auto release = MakeScopeExit([&] {
    if (aFd >= 0) {
      close(aFd);
      FrameChannel::Get().SendPacket(emacs_frame_release{
          EMACS_FIELD_PICTURE_RELEASE, aPicture.view, aPicture.buffer});
    }
  });
  if (aPicture.view != mView || aPicture.generation != mGeneration) {
    return;
  }
  if (aFd < 0) {
    ClearPicture();
    return;
  }
  const size_t row = size_t(aPicture.width) * 4;
  const size_t size = size_t(aPicture.stride) * aPicture.height;
  void* memory = aPicture.stride < row ? MAP_FAILED
                 : mmap(nullptr, size, PROT_READ, MAP_SHARED, aFd, 0);
  if (memory == MAP_FAILED) {
    return;
  }
  ipc::BigBuffer pixels(row * aPicture.height);
  for (uint32_t y = 0; y < aPicture.height; y++) {
    memcpy(pixels.Data() + y * row,
           static_cast<uint8_t*>(memory) + y * aPicture.stride, row);
  }
  munmap(memory, size);
  // The page with the field has the IME focus.
  RefPtr<dom::BrowserParent> target = dom::BrowserParent::GetFocused();
  if (mPictureTarget != target) {
    ClearPicture();
  }
  if ((mPictureTarget = target)) {
    (void)target->SendHostFieldPicture(
        std::move(pixels), gfx::IntSize(aPicture.width, aPicture.height));
  }
}

void HostKeyboard::Blur() {
  ClearPicture();
  Send(0, 0, u""_ns, EMACS_FIELD_GONE);
  mView = 0;
  mModel.Truncate();
  if (mCheck) {
    mCheck->Cancel();
  }
}

void HostKeyboard::PostSync() {
  if (mSyncPosted) {
    return;
  }
  mSyncPosted = true;
  NS_DispatchToCurrentThread(
      NS_NewRunnableFunction("HostKeyboard::Sync", [] { Get()->Sync(); }));
}

void HostKeyboard::CheckLater() {
  if (mCheck) {
    mCheck->Cancel();
  }
  NS_NewTimerWithCallback(
      getter_AddRefs(mCheck), [](nsITimer*) { Get()->Sync(); }, 300,
      nsITimer::TYPE_ONE_SHOT, "HostKeyboard::CheckLater"_ns);
}

// Tells the host how the field differs from the model, if it does.  Every
// change the page tells of here includes those of all the host's edits it
// was given, as the content process reports what an edit did before it
// acknowledges it, and the content cache holds back reports until all is
// acknowledged.
void HostKeyboard::Sync() {
  mSyncPosted = false;
  RefPtr<HeadlessWidget> widget = HeadlessWidget::FromHostView(mView);
  if (widget) {
    SendBox(widget);
  }
  nsString text;
  uint32_t anchor, focus;
  if (!widget || !QueryField(widget, text, anchor, focus) ||
      (text == mModel && anchor == mAnchor && focus == mFocus)) {
    return;
  }
  // The changed middle, without cutting a surrogate pair in two.
  const uint32_t shorter = std::min(text.Length(), mModel.Length());
  uint32_t prefix = 0;
  while (prefix < shorter && text[prefix] == mModel[prefix]) {
    prefix++;
  }
  if (prefix && IsHighSurrogate(text[prefix - 1])) {
    prefix--;
  }
  uint32_t suffix = 0;
  while (suffix < shorter - prefix &&
         text[text.Length() - 1 - suffix] ==
             mModel[mModel.Length() - 1 - suffix]) {
    suffix++;
  }
  if (suffix && IsLowSurrogate(text[text.Length() - suffix])) {
    suffix--;
  }
  const uint32_t start = ToCodePoints(mModel, prefix);
  const uint32_t end = ToCodePoints(mModel, mModel.Length() - suffix);
  mModel = text;
  mAnchor = anchor;
  mFocus = focus;
  Send(start, end, Substring(text, prefix, text.Length() - suffix - prefix),
       0);
}

void HostKeyboard::Send(uint32_t aStart, uint32_t aEnd,
                        const nsAString& aText, uint32_t aFlags) {
  NS_ConvertUTF16toUTF8 text(aText);
  auto packet = std::make_unique<emacs_field>();
  packet->type = EMACS_FIELD;
  packet->view = mView;
  packet->generation = mGeneration;
  packet->serial = mSerial;
  packet->start = aStart;
  packet->end = aEnd;
  packet->anchor = ToCodePoints(mModel, mAnchor);
  packet->focus = ToCodePoints(mModel, mFocus);
  size_t offset = 0;
  do {
    size_t part = std::min<size_t>(text.Length() - offset, EMACS_FIELD_TEXT_MAX);
    // Not in the middle of a character.
    while (offset + part < text.Length() &&
           (text[offset + part] & 0xc0) == 0x80) {
      part--;
    }
    packet->flags =
        aFlags | (offset + part < text.Length() ? EMACS_FIELD_MORE : 0);
    memcpy(packet->text, text.get() + offset, part);
    FrameChannel::Get().SendPacket(*packet, offsetof(emacs_field, text) + part);
    offset += part;
  } while (offset < text.Length());
}

RefPtr<TextEventDispatcher> HostKeyboard::FieldInput(uint32_t aView,
                                                     uint32_t aGeneration,
                                                     uint32_t aSerial) {
  // What the host did to a field that has gone is moot.
  if (aView != mView || aGeneration != mGeneration) {
    return nullptr;
  }
  mSerial = aSerial;
  CheckLater();
  RefPtr<HeadlessWidget> widget = HeadlessWidget::FromHostView(mView);
  return widget ? BeginInput(widget) : nullptr;
}

void HostKeyboard::Edit(uint32_t aView, uint32_t aGeneration,
                        uint32_t aSerial, uint32_t aStart, uint32_t aEnd,
                        const nsACString& aText) {
  RefPtr<TextEventDispatcher> dispatcher =
      FieldInput(aView, aGeneration, aSerial);
  if (!dispatcher) {
    return;
  }
  // The host counted in its copy, which the model is.
  const uint32_t start = ToUTF16(mModel, aStart);
  const uint32_t end = std::max(start, ToUTF16(mModel, aEnd));
  NS_ConvertUTF8toUTF16 text(aText);
  mModel.Replace(start, end - start, text);
  mAnchor = mFocus = start + text.Length();
  // As the user would: select what goes, then type over it or delete it.
  dispatcher->DispatchSetSelectionEvent(start, end - start,
                                        ExpandToClusterBoundary::No);
  if (!text.IsEmpty()) {
    (void)dispatcher->DispatchInsertTextCommandEvent(text);
  } else if (end > start) {
    (void)dispatcher->DispatchContentCommandEvent(eContentCommandDelete);
  }
}

void HostKeyboard::Select(const emacs_field_select& aSelect) {
  RefPtr<TextEventDispatcher> dispatcher =
      FieldInput(aSelect.view, aSelect.generation, aSelect.serial);
  if (!dispatcher) {
    return;
  }
  mAnchor = ToUTF16(mModel, aSelect.anchor);
  mFocus = ToUTF16(mModel, aSelect.focus);
  dispatcher->DispatchSetSelectionEvent(
      std::min(mAnchor, mFocus), std::max(mAnchor, mFocus) - std::min(mAnchor, mFocus),
      ExpandToClusterBoundary::No,
      mFocus < mAnchor ? RangeDirection::Reversed : RangeDirection::Normal);
}

void HostKeyboard::Resync(const emacs_field_resync& aResync) {
  if (aResync.view != mView || aResync.generation != mGeneration) {
    return;
  }
  mSerial = aResync.serial;
  Send(0, ToCodePoints(mModel, mModel.Length()), mModel, EMACS_FIELD_WHOLE);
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

void HostSetFieldLook(uint32_t aColor, uint32_t aBackground, uint32_t aCaret,
                      bool aShows) {
  HostKeyboard::Get()->Look(aColor, aBackground, aCaret, aShows);
}

void HostSetScreen(uint32_t aView, bool aFullscreen, bool aPointerLocked) {
  FrameChannel::Get().SendPacket(
      emacs_view_screen{EMACS_VIEW_SCREEN, aView, aFullscreen, aPointerLocked});
}

void HostPlacePopup(uint32_t aView, uint32_t aRoot,
                    const LayoutDeviceIntRect& aRect) {
  FrameChannel::Get().SendPacket(
      emacs_popup{EMACS_POPUP, aView, aRoot, aRect.x, aRect.y,
                  uint32_t(aRect.width), uint32_t(aRect.height)});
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
