/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/* The frame channel: what passes between Gecko and the host for each view
   at the pace of the screen and the pointer.

   Gecko owns no window.  Each view (one per session window) is rendered on
   the GPU into dmabufs, and each finished frame is sent to the host, which
   shows it on a surface of its own.  The host in turn sends what its
   pointer does over that surface, and Gecko says which pointer shape the
   page wants there.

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

/* The modifier keys held during a pointer event.  */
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

/* The pointer over VIEW should have the shape with this CSS cursor name.  */
struct emacs_view_cursor {
  uint32_t type;
  uint32_t view;
  char name[24];
};

#endif /* mozilla_emacs_frames_h */
