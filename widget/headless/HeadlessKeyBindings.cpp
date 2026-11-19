/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "HeadlessKeyBindings.h"

#include <memory>

#include "mozilla/ClearOnShutdown.h"
#include "mozilla/Maybe.h"
#include "mozilla/NativeKeyBindingsType.h"
#include "mozilla/WritingModes.h"

namespace mozilla {
namespace widget {

HeadlessKeyBindings& HeadlessKeyBindings::GetInstance() {
  static UniquePtr<HeadlessKeyBindings> sInstance;
  if (!sInstance) {
    sInstance = std::make_unique<HeadlessKeyBindings>();
    ClearOnShutdown(&sInstance);
  }
  return *sInstance;
}

nsresult HeadlessKeyBindings::AttachNativeKeyEvent(
    WidgetKeyboardEvent& aEvent) {
  // Stub for non-mac platforms.
  return NS_OK;
}

void HeadlessKeyBindings::GetEditCommands(
    NativeKeyBindingsType aType, const WidgetKeyboardEvent& aEvent,
    const Maybe<WritingMode>& aWritingMode, nsTArray<CommandInt>& aCommands) {
  // The default key bindings of GTK's text widgets, GtkEntry and
  // GtkTextView, which the editing keys of Gecko on Linux come from.
  if (aEvent.IsAlt() || aEvent.IsMeta()) {
    return;
  }
  const bool shift = aEvent.IsShift();
  const bool control = aEvent.IsControl();
  const bool multiLine = aType != NativeKeyBindingsType::SingleLineEditor;
  auto add = [&](Command aCommand) {
    aCommands.AppendElement(static_cast<CommandInt>(aCommand));
  };
  // Shift extends the selection.
  auto move = [&](Command aMove, Command aSelect) {
    add(shift ? aSelect : aMove);
  };
  switch (aEvent.mKeyNameIndex) {
    case KEY_NAME_INDEX_ArrowLeft:
      control ? move(Command::WordPrevious, Command::SelectLeft2)
              : move(Command::CharPrevious, Command::SelectCharPrevious);
      break;
    case KEY_NAME_INDEX_ArrowRight:
      control ? move(Command::WordNext, Command::SelectRight2)
              : move(Command::CharNext, Command::SelectCharNext);
      break;
    case KEY_NAME_INDEX_ArrowUp:
      if (multiLine) {
        move(Command::LinePrevious, Command::SelectLinePrevious);
      }
      break;
    case KEY_NAME_INDEX_ArrowDown:
      if (multiLine) {
        move(Command::LineNext, Command::SelectLineNext);
      }
      break;
    case KEY_NAME_INDEX_Home:
      control ? move(Command::MoveTop, Command::SelectTop)
              : move(Command::BeginLine, Command::SelectBeginLine);
      break;
    case KEY_NAME_INDEX_End:
      control ? move(Command::MoveBottom, Command::SelectBottom)
              : move(Command::EndLine, Command::SelectEndLine);
      break;
    case KEY_NAME_INDEX_PageUp:
      if (multiLine && !control) {
        move(Command::MovePageUp, Command::SelectPageUp);
      }
      break;
    case KEY_NAME_INDEX_PageDown:
      if (multiLine && !control) {
        move(Command::MovePageDown, Command::SelectPageDown);
      }
      break;
    case KEY_NAME_INDEX_Backspace:
      add(!control ? Command::DeleteCharBackward
          : shift  ? Command::DeleteToBeginningOfLine
                   : Command::DeleteWordBackward);
      break;
    case KEY_NAME_INDEX_Delete:
      add(!control ? (shift ? Command::Cut : Command::DeleteCharForward)
          : shift  ? Command::DeleteToEndOfLine
                   : Command::DeleteWordForward);
      break;
    case KEY_NAME_INDEX_Insert:
      if (control != shift) {
        add(control ? Command::Copy : Command::Paste);
      }
      break;
    case KEY_NAME_INDEX_USE_STRING:
      if (control && !shift && aEvent.mKeyValue.Length() == 1) {
        switch (aEvent.mKeyValue[0]) {
          case 'a':
          case '/':
            add(Command::SelectAll);
            break;
          case 'x':
            add(Command::Cut);
            break;
          case 'c':
            add(Command::Copy);
            break;
          case 'v':
            add(Command::Paste);
            break;
        }
      }
      break;
    default:
      break;
  }
}

}  // namespace widget
}  // namespace mozilla
