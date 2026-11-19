/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/* The frame channel: how Gecko hands rendered frames to the host.

   Gecko owns no window.  Each view (one per session window) is rendered on
   the GPU into dmabufs, and each finished frame is sent to the host, which
   shows it on a surface of its own.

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

#endif /* mozilla_emacs_frames_h */
