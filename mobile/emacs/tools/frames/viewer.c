/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/* A stand-in host for the frame channel (../../host/frames.h): listens on
   the socket, and shows the frames of the first view it hears of in a
   Wayland toplevel.

       viewer [--frames N] SOCKET  */

#define _GNU_SOURCE
#include <err.h>
#include <errno.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <wayland-client.h>

#include "frames.h"
#include "linux-dmabuf-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"

static struct wl_compositor *compositor;
static struct xdg_wm_base *wm_base;
static struct zwp_linux_dmabuf_v1 *dmabuf;
static struct wl_surface *surface;
static struct xdg_surface *xdg_surface;
static struct wl_callback *frame_callback;
static bool configured;

static int peer = -1;
static bool have_view;
static uint32_t shown_view;
static long presented, limit;
static bool running = true;

/* One frame in the host's hands, from its packet to its release.  */
struct frame {
  uint32_t view, buffer;
};

static void send_packet(const void *packet, size_t size) {
  /* A peer that has gone away is noticed as end of file by the main loop.  */
  if (send(peer, packet, size, MSG_NOSIGNAL) < 0 && errno != EPIPE &&
      errno != ECONNRESET)
    err(1, "send");
}

static void release(struct frame *frame) {
  struct emacs_frame_release packet = {EMACS_FRAME_RELEASE, frame->view,
                                       frame->buffer};
  send_packet(&packet, sizeof packet);
  fprintf(stderr, "release sent view=%u buffer=%u\n", frame->view,
          frame->buffer);
  free(frame);
}

static void buffer_release(void *data, struct wl_buffer *buffer) {
  wl_buffer_destroy(buffer);
  release(data);
}

static const struct wl_buffer_listener buffer_listener = {buffer_release};

static void frame_done(void *data, struct wl_callback *callback,
                       uint32_t time) {
  (void)data, (void)time;
  wl_callback_destroy(callback);
  frame_callback = NULL;
  struct emacs_frame_done packet = {EMACS_FRAME_DONE, shown_view};
  send_packet(&packet, sizeof packet);
  fprintf(stderr, "done sent view=%u\n", shown_view);
  if (++presented == limit) running = false;
}

static const struct wl_callback_listener frame_listener = {frame_done};

static void params_created(void *data,
                           struct zwp_linux_buffer_params_v1 *params,
                           struct wl_buffer *buffer) {
  struct frame *frame = data;
  zwp_linux_buffer_params_v1_destroy(params);
  fprintf(stderr, "import ok view=%u buffer=%u\n", frame->view, frame->buffer);
  if (frame->view != shown_view) {
    wl_buffer_destroy(buffer);
    release(frame);
    return;
  }
  wl_buffer_add_listener(buffer, &buffer_listener, frame);
  wl_surface_attach(surface, buffer, 0, 0);
  wl_surface_damage_buffer(surface, 0, 0, INT32_MAX, INT32_MAX);
  /* One callback at a time, so that frames arriving faster than the
     compositor repaints still make one EMACS_FRAME_DONE per repaint.  */
  if (!frame_callback) {
    frame_callback = wl_surface_frame(surface);
    wl_callback_add_listener(frame_callback, &frame_listener, NULL);
  }
  wl_surface_commit(surface);
}

static void params_failed(void *data,
                          struct zwp_linux_buffer_params_v1 *params) {
  struct frame *frame = data;
  zwp_linux_buffer_params_v1_destroy(params);
  fprintf(stderr, "import failed view=%u buffer=%u\n", frame->view,
          frame->buffer);
  release(frame);
}

static const struct zwp_linux_buffer_params_v1_listener params_listener = {
    params_created, params_failed};

static void receive(void) {
  struct emacs_frame packet = {0};
  struct iovec iov = {&packet, sizeof packet};
  union {
    char bytes[CMSG_SPACE(sizeof(int) * (EMACS_FRAME_MAX_PLANES + 1))];
    struct cmsghdr align;
  } control;
  struct msghdr msg = {.msg_iov = &iov,
                       .msg_iovlen = 1,
                       .msg_control = control.bytes,
                       .msg_controllen = sizeof control.bytes};
  ssize_t size = recvmsg(peer, &msg, MSG_CMSG_CLOEXEC);
  if (size < 0 && errno != ECONNRESET) err(1, "recvmsg");
  if (size <= 0) {
    fprintf(stderr, "peer closed\n");
    running = false;
    return;
  }
  if (size != sizeof packet || packet.type != EMACS_FRAME)
    errx(1, "unexpected packet: type %u, %zd bytes", packet.type, size);

  int fds[EMACS_FRAME_MAX_PLANES + 1];
  size_t count = 0;
  struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
  if (cmsg && cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS) {
    count = (cmsg->cmsg_len - CMSG_LEN(0)) / sizeof(int);
    memcpy(fds, CMSG_DATA(cmsg), count * sizeof(int));
  }
  if (packet.planes > EMACS_FRAME_MAX_PLANES ||
      count != packet.planes + !!packet.fence)
    errx(1, "frame with %u planes%s came with %zu descriptors", packet.planes,
         packet.fence ? " and a fence" : "", count);

  fprintf(stderr,
          "frame view=%u buffer=%u %ux%u %.4s modifier=0x%08x%08x planes=%u "
          "fence=%s\n",
          packet.view, packet.buffer, packet.width, packet.height,
          (const char *)&packet.format, packet.modifier_hi, packet.modifier_lo,
          packet.planes, packet.fence ? "yes" : "no");

  if (packet.fence) {
    struct pollfd fence = {fds[packet.planes], POLLIN, 0};
    if (poll(&fence, 1, -1) < 0) err(1, "poll fence");
    close(fence.fd);
  }

  if (!have_view) {
    have_view = true;
    shown_view = packet.view;
    xdg_surface_set_window_geometry(xdg_surface, 0, 0, packet.width,
                                    packet.height);
  }

  struct frame *frame = malloc(sizeof *frame);
  *frame = (struct frame){packet.view, packet.buffer};
  struct zwp_linux_buffer_params_v1 *params =
      zwp_linux_dmabuf_v1_create_params(dmabuf);
  zwp_linux_buffer_params_v1_add_listener(params, &params_listener, frame);
  for (uint32_t i = 0; i < packet.planes; i++) {
    zwp_linux_buffer_params_v1_add(params, fds[i], i, packet.offset[i],
                                   packet.stride[i], packet.modifier_hi,
                                   packet.modifier_lo);
    /* libwayland queued a duplicate.  */
    close(fds[i]);
  }
  zwp_linux_buffer_params_v1_create(params, packet.width, packet.height,
                                    packet.format, 0);
}

static void wm_base_ping(void *data, struct xdg_wm_base *base,
                         uint32_t serial) {
  (void)data;
  xdg_wm_base_pong(base, serial);
}

static const struct xdg_wm_base_listener wm_base_listener = {wm_base_ping};

static void xdg_surface_configure(void *data, struct xdg_surface *xdg,
                                  uint32_t serial) {
  (void)data;
  xdg_surface_ack_configure(xdg, serial);
  configured = true;
}

static const struct xdg_surface_listener xdg_surface_listener = {
    xdg_surface_configure};

/* The window shows frames at their own size whatever the compositor
   suggests.  */
static void toplevel_configure(void *data, struct xdg_toplevel *toplevel,
                               int32_t width, int32_t height,
                               struct wl_array *states) {
  (void)data, (void)toplevel, (void)width, (void)height, (void)states;
}

static void toplevel_close(void *data, struct xdg_toplevel *toplevel) {
  (void)data, (void)toplevel;
  fprintf(stderr, "toplevel closed\n");
  running = false;
}

static const struct xdg_toplevel_listener toplevel_listener = {
    .configure = toplevel_configure, .close = toplevel_close};

static void registry_global(void *data, struct wl_registry *registry,
                            uint32_t name, const char *interface,
                            uint32_t version) {
  (void)data;
  if (!strcmp(interface, wl_compositor_interface.name) && version >= 4)
    /* Version 4 for wl_surface.damage_buffer.  */
    compositor = wl_registry_bind(registry, name, &wl_compositor_interface, 4);
  else if (!strcmp(interface, xdg_wm_base_interface.name))
    wm_base = wl_registry_bind(registry, name, &xdg_wm_base_interface, 1);
  else if (!strcmp(interface, zwp_linux_dmabuf_v1_interface.name) &&
           version >= 3)
    /* Version 3 for buffers with explicit modifiers.  */
    dmabuf = wl_registry_bind(registry, name, &zwp_linux_dmabuf_v1_interface, 3);
}

static void registry_global_remove(void *data, struct wl_registry *registry,
                                   uint32_t name) {
  (void)data, (void)registry, (void)name;
}

static const struct wl_registry_listener registry_listener = {
    registry_global, registry_global_remove};

int main(int argc, char **argv) {
  const char *path = NULL;
  for (int i = 1; i < argc; i++)
    if (!strcmp(argv[i], "--frames") && i + 1 < argc)
      limit = atol(argv[++i]);
    else
      path = argv[i];
  if (!path) errx(2, "usage: viewer [--frames N] SOCKET");

  int listener = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
  struct sockaddr_un address = {.sun_family = AF_UNIX};
  if (strlen(path) >= sizeof address.sun_path)
    errx(1, "socket path too long: %s", path);
  strcpy(address.sun_path, path);
  unlink(path);
  if (bind(listener, (struct sockaddr *)&address, sizeof address) < 0 ||
      listen(listener, 1) < 0)
    err(1, "listen on %s", path);

  struct wl_display *display = wl_display_connect(NULL);
  if (!display) err(1, "wl_display_connect");
  struct wl_registry *registry = wl_display_get_registry(display);
  wl_registry_add_listener(registry, &registry_listener, NULL);
  wl_display_roundtrip(display);
  if (!compositor || !wm_base || !dmabuf)
    errx(1, "the compositor lacks wl_compositor 4, xdg_wm_base or "
            "zwp_linux_dmabuf_v1 3");
  xdg_wm_base_add_listener(wm_base, &wm_base_listener, NULL);

  surface = wl_compositor_create_surface(compositor);
  xdg_surface = xdg_wm_base_get_xdg_surface(wm_base, surface);
  xdg_surface_add_listener(xdg_surface, &xdg_surface_listener, NULL);
  struct xdg_toplevel *toplevel = xdg_surface_get_toplevel(xdg_surface);
  xdg_toplevel_add_listener(toplevel, &toplevel_listener, NULL);
  xdg_toplevel_set_title(toplevel, "frames");
  xdg_toplevel_set_app_id(toplevel, "gecko-frames");
  wl_surface_commit(surface);
  /* No buffer may be attached before the first configure is acknowledged.  */
  while (!configured)
    if (wl_display_dispatch(display) < 0) err(1, "wl_display_dispatch");

  /* The second entry is the listening socket until Gecko connects, then the
     connection.  */
  struct pollfd fds[2] = {{wl_display_get_fd(display), POLLIN, 0},
                          {listener, POLLIN, 0}};
  while (running) {
    while (wl_display_prepare_read(display) != 0)
      wl_display_dispatch_pending(display);
    fds[0].events = POLLIN;
    if (wl_display_flush(display) < 0) {
      if (errno != EAGAIN) err(1, "wl_display_flush");
      fds[0].events |= POLLOUT;
    }
    if (poll(fds, 2, -1) < 0) err(1, "poll");
    if (fds[0].revents & POLLIN) {
      if (wl_display_read_events(display) < 0) err(1, "wl_display_read_events");
    } else {
      wl_display_cancel_read(display);
    }
    if (wl_display_dispatch_pending(display) < 0)
      err(1, "wl_display_dispatch_pending");

    if (!fds[1].revents) continue;
    if (peer < 0) {
      peer = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
      if (peer < 0) err(1, "accept");
      fds[1].fd = peer;
      fprintf(stderr, "peer connected\n");
    } else {
      receive();
    }
  }

  unlink(path);
  wl_display_disconnect(display);
  return 0;
}
