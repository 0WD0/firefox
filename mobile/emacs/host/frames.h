/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/* The frame channel: what passes between Gecko and the host for each view
   at the pace of the screen, the pointer and the keyboard.

   Gecko owns no window.  Each view (one per session window) is rendered on
   the GPU into dmabufs, and each finished frame is sent to the host, which
   shows it on a surface of its own.  The host in turn sends what its
   pointer does over that surface and the keys it gives the view, and Gecko
   says which pointer shape the page wants there and what has the view's
   keyboard focus.  Both sides edit the focused text field, of which the
   host keeps a copy.

   Transport: a SOCK_SEQPACKET Unix socket.  The host listens on the path in
   the environment variable EMACS_GECKO_FRAMES and Gecko connects.  Every
   packet is one of the structs below, in host byte order, starting with its
   type.  File descriptors travel as SCM_RIGHTS on the packet they belong to.

   This header is plain C so that Gecko, the host and test tools share it.  */

#ifndef mozilla_emacs_frames_h
#define mozilla_emacs_frames_h

#include <stdint.h>

enum {
  /* Gecko to host.  */
  EMACS_FRAME = 1,
  /* Host to Gecko.  */
  EMACS_FRAME_RELEASE = 2,
  EMACS_FRAME_DONE = 3,
  EMACS_POINTER_MOTION = 4,
  EMACS_POINTER_BUTTON = 5,
  EMACS_POINTER_AXIS = 6,
  EMACS_POINTER_LEAVE = 7,
  /* Gecko to host.  */
  EMACS_VIEW_CURSOR = 8,
  /* Host to Gecko.  */
  EMACS_KEY = 9,
  EMACS_TEXT = 10,
  /* Gecko to host.  */
  EMACS_VIEW_FOCUS = 11,
  EMACS_VIEW_SCREEN = 12,
  EMACS_FIELD = 13,
  /* Host to Gecko.  */
  EMACS_FIELD_EDIT = 14,
  EMACS_FIELD_SELECT = 15,
  EMACS_FIELD_RESYNC = 16,
  EMACS_FIELD_PICTURE = 17,
  /* Gecko to host.  */
  EMACS_FIELD_PICTURE_RELEASE = 18,
  EMACS_FIELD_BOX = 19,
  /* Host to Gecko.  */
  EMACS_TOUCH = 20,
  /* Gecko to host.  */
  EMACS_POPUP = 21,
  /* Host to Gecko.  */
  EMACS_ROLLUP = 22,
};

#define EMACS_FRAME_MAX_PLANES 4

/* A finished frame for VIEW.  The packet carries PLANES dmabuf descriptors,
   followed by one sync_file descriptor when FENCE is nonzero; the host must
   wait for that fence before it reads the buffer.

   The host may use the buffer until it sends EMACS_FRAME_RELEASE naming
   BUFFER; until then Gecko does not draw into it again.  BUFFER identifies
   one allocation and is never used for another, in any view.

   The first row of the buffer is the top of the picture.  */
struct emacs_frame {
  uint32_t type;
  uint32_t view;
  uint32_t buffer;
  uint32_t width, height; /* in buffer pixels */
  uint32_t format;        /* DRM fourcc */
  uint32_t modifier_lo, modifier_hi;
  uint32_t planes;
  uint32_t offset[EMACS_FRAME_MAX_PLANES];
  uint32_t stride[EMACS_FRAME_MAX_PLANES];
  uint32_t fence;
};

/* The host no longer shows BUFFER of VIEW.  */
struct emacs_frame_release {
  uint32_t type;
  uint32_t view;
  uint32_t buffer;
};

/* The host's compositor has presented VIEW's latest frame and is ready for
   another: one tick of the view's vsync.  */
struct emacs_frame_done {
  uint32_t type;
  uint32_t view;
};

/* The modifier keys held during a pointer or key event.  */
enum {
  EMACS_SHIFT = 1,
  EMACS_CONTROL = 2,
  EMACS_ALT = 4,
  EMACS_META = 8,
};

/* The pointer is at X, Y in VIEW, in pixels of the view's latest frame.
   Sent when it enters the view and when it moves there.  */
struct emacs_pointer_motion {
  uint32_t type;
  uint32_t view;
  float x, y;
  uint32_t modifiers;
};

/* BUTTON went down or up: 0 left, 1 middle, 2 right, 3 back, 4 forward.  */
struct emacs_pointer_button {
  uint32_t type;
  uint32_t view;
  float x, y;
  uint32_t modifiers;
  uint32_t button;
  uint32_t pressed;
};

/* Scrolling by DX, DY frame pixels; positive is right and down.  A wheel
   that turns in notches says how far in NOTCHES, in 120ths of one, and
   then that counts instead of the distance.  */
struct emacs_pointer_axis {
  uint32_t type;
  uint32_t view;
  float x, y;
  uint32_t modifiers;
  float dx, dy;
  int32_t notches_x, notches_y;
};

/* The pointer left VIEW.  */
struct emacs_pointer_leave {
  uint32_t type;
  uint32_t view;
};

/* A finger touched VIEW at X, Y, in pixels of the view's latest frame, moved
   there, or left it, or the compositor took its touch back.  ID tells apart
   the fingers on the view at the same time.  */
enum {
  EMACS_TOUCH_DOWN = 0,
  EMACS_TOUCH_MOTION = 1,
  EMACS_TOUCH_UP = 2,
  EMACS_TOUCH_CANCEL = 3,
};
struct emacs_touch {
  uint32_t type;
  uint32_t view;
  int32_t id;
  uint32_t phase;
  float x, y;
};

/* The pointer over VIEW should have the shape with this CSS cursor name.  */
struct emacs_view_cursor {
  uint32_t type;
  uint32_t view;
  char name[24];
};

/* A key went down or up for VIEW.  KEYCODE is the key's XKB keycode, the
   evdev code plus 8, or 0 for a key the keyboard does not have; KEYSYM is
   the XKB keysym it produces with MODIFIERS under the keyboard's layout,
   and TEXT the character it types, or 0.  REPEAT marks a press repeated
   while the key is held.  Every press of a key that exists is followed by
   its release.  */
struct emacs_key {
  uint32_t type;
  uint32_t view;
  uint32_t keycode;
  uint32_t keysym;
  uint32_t text;
  uint32_t modifiers;
  uint32_t pressed;
  uint32_t repeat;
};

/* Text for VIEW to insert where its caret is, as an input method commits
   it: UTF-8 filling the rest of the packet, without a terminating NUL.  */
#define EMACS_TEXT_MAX 4088
struct emacs_text {
  uint32_t type;
  uint32_t view;
  char text[EMACS_TEXT_MAX];
};

/* The keyboard focus within VIEW moved or changed.  EDITABLE says what
   has it now: 0 something that takes no text, 1 a text field, 2 a
   password field.  CHANGE is 1 when focus moved to that, 2 when it left a
   field, 0 when the focused element was clicked or itself changed.  USER is
   1 when the user did it, by a click or a key, rather than a script.  */
enum { EMACS_FOCUS_SAME = 0, EMACS_FOCUS_GOT = 1, EMACS_FOCUS_LOST = 2 };
struct emacs_view_focus {
  uint32_t type;
  uint32_t view;
  uint32_t editable;
  uint32_t change;
  uint32_t user;
};

/* VIEW's page went into or out of fullscreen, or took or let go of the
   pointer (the Pointer Lock API).  */
struct emacs_view_screen {
  uint32_t type;
  uint32_t view;
  uint32_t fullscreen;
  uint32_t pointer_locked;
};

/* The text field that has a view's keyboard focus, other than a password
   field, has a copy in the host, which both sides edit.  Positions count
   characters (Unicode code points) from 0; text is UTF-8 filling the rest
   of its packet, without a terminating NUL.

   GENERATION names one field's stay in focus.  SERIAL numbers the host's
   edits and selections in it from 1.  Gecko keeps a model of the host's
   copy: what it last told the host, changed by each of the host's edits
   since.  Whenever the field comes to differ from that model, by the
   page's doing or because an edit did not take, Gecko sends the
   difference.  It applies to the host's copy as it was after edit SERIAL;
   a host that has edited since asks for the whole of the model again.

   In EMACS_FIELD, the characters from START to END of the model are now
   TEXT, and the field's selection runs from ANCHOR to FOCUS of the new
   text.  Text too long for one packet comes in several that repeat the
   rest, all but the last marked MORE.  */
enum {
  /* A field got the focus: TEXT is all of it, and SERIAL starts at 0.  */
  EMACS_FIELD_NEW = 1,
  /* With NEW: the field has lines, as a text area does.  */
  EMACS_FIELD_MULTILINE = 2,
  /* TEXT is all of the model, as the host asked for it.  */
  EMACS_FIELD_WHOLE = 4,
  EMACS_FIELD_MORE = 8,
  /* The field lost the focus.  */
  EMACS_FIELD_GONE = 16,
};
#define EMACS_FIELD_TEXT_MAX 32768
struct emacs_field {
  uint32_t type;
  uint32_t view;
  uint32_t generation;
  uint32_t serial;
  uint32_t start, end;
  uint32_t anchor, focus;
  uint32_t flags;
  char text[EMACS_FIELD_TEXT_MAX];
};

/* The host's copy of field GENERATION of VIEW changed: the characters from
   START to END are now TEXT, and the caret is after it.  Long text comes
   in several packets, all but the last marked MORE.  */
struct emacs_field_edit {
  uint32_t type;
  uint32_t view;
  uint32_t generation;
  uint32_t serial;
  uint32_t start, end;
  uint32_t more;
  char text[EMACS_FIELD_TEXT_MAX];
};

/* The host's selection in its copy runs from ANCHOR to FOCUS.  */
struct emacs_field_select {
  uint32_t type;
  uint32_t view;
  uint32_t generation;
  uint32_t serial;
  uint32_t anchor, focus;
};

/* The host edited its copy after an EMACS_FIELD that did not count those
   edits, up to SERIAL: Gecko answers with the whole model.  */
struct emacs_field_resync {
  uint32_t type;
  uint32_t view;
  uint32_t generation;
  uint32_t serial;
};

/* The host can draw the field itself, which the page then shows in the
   field's place, inside the page and with it, rather than the field's
   text: the content box of a text control.

   EMACS_FIELD_BOX says where field GENERATION is in VIEW, in pixels of the
   view's frames, and what colors it has, as 0xRRGGBB: of its text, of what
   shows behind it, and of its caret.  Gecko sends it when the field gets
   the focus and whenever it moves, changes size or changes colors.  WIDTH
   and HEIGHT are 0 for a field whose text the page does not show, where
   the host has nothing to draw.  */
struct emacs_field_box {
  uint32_t type;
  uint32_t view;
  uint32_t generation;
  int32_t x, y;
  uint32_t width, height;
  uint32_t color, background, caret;
};

/* The host drew field GENERATION of VIEW.  The packet carries the
   descriptor of the shared memory with the picture, the host's BUFFER, in
   Cairo's ARGB32: premultiplied, in native byte order, rows of STRIDE
   bytes.  Gecko copies it and then releases BUFFER with an
   emacs_frame_release of type EMACS_FIELD_PICTURE_RELEASE.  A packet
   without a descriptor and with no size gives the field its own drawing
   back.  */
struct emacs_field_picture {
  uint32_t type;
  uint32_t view;
  uint32_t generation;
  uint32_t buffer;
  uint32_t width, height;
  uint32_t stride;
};

/* VIEW is a popup of the view ROOT, such as a menu, a panel or a tooltip,
   and shows over ROOT's frames, beyond them if it is larger: its top left
   corner is at X, Y of them, in pixels of ROOT's frames, and it is WIDTH
   by HEIGHT pixels of its own.  Its frames come as any view's, and the
   pointer over it is its own.  Gecko sends this when the popup shows,
   whenever it moves or changes size, and with no size once it is gone.  */
struct emacs_popup {
  uint32_t type;
  uint32_t view;
  uint32_t root;
  int32_t x, y;
  uint32_t width, height;
};

/* The host no longer shows VIEW, or the user went elsewhere: its popups
   close, as when a window loses the focus.  */
struct emacs_rollup {
  uint32_t type;
  uint32_t view;
};

#endif /* mozilla_emacs_frames_h */
