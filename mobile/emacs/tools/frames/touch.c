/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/* A weston module that gives its seat a touchscreen driven from a FIFO, so
   that tests can touch in a compositor of their own without a device, which
   gets a seat for it if it has none:

       WESTON_TOUCH_FIFO=FIFO weston --modules=build/touch.so ...

   Each line written to FIFO is one of these, in global coordinates:

       down ID X Y
       motion ID X Y
       up ID
       frame
       cancel  */

#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <wayland-server.h>
#include <libweston/libweston.h>
#include <weston/weston.h>

/* libweston's own, declared only in its sources (libweston-internal.h,
   backend.h).  */
void weston_seat_init(struct weston_seat *seat, struct weston_compositor *ec,
                      const char *seat_name);
int weston_seat_init_touch(struct weston_seat *seat);
struct weston_touch_device *weston_touch_create_touch_device(
    struct weston_touch *touch, const char *syspath, void *backend_data,
    const struct weston_touch_device_ops *ops);
void notify_touch_normalized(struct weston_touch_device *device,
                             const struct timespec *time, int touch_id,
                             const struct weston_coord_global *pos,
                             const struct weston_point2d_device_normalized *norm,
                             int touch_type);
void notify_touch_frame(struct weston_touch_device *device);
void notify_touch_cancel(struct weston_touch_device *device);

static struct weston_touch_device *device;
static char line[256];
static size_t length;

static void command(const char *text) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  char verb[16];
  int id = 0;
  struct weston_coord_global pos = {{0, 0}};
  int count = sscanf(text, "%15s %d %lf %lf", verb, &id, &pos.c.x, &pos.c.y);
  if (count == 4 && !strcmp(verb, "down"))
    notify_touch_normalized(device, &now, id, &pos, NULL, WL_TOUCH_DOWN);
  else if (count == 4 && !strcmp(verb, "motion"))
    notify_touch_normalized(device, &now, id, &pos, NULL, WL_TOUCH_MOTION);
  else if (count == 2 && !strcmp(verb, "up"))
    notify_touch_normalized(device, &now, id, NULL, NULL, WL_TOUCH_UP);
  else if (count == 1 && !strcmp(verb, "frame"))
    notify_touch_frame(device);
  else if (count == 1 && !strcmp(verb, "cancel"))
    notify_touch_cancel(device);
  else
    weston_log("touch: no such command: %s\n", text);
}

static int readable(int fd, uint32_t mask, void *data) {
  (void)mask, (void)data;
  ssize_t got;
  while ((got = read(fd, line + length, sizeof line - 1 - length)) > 0) {
    length += got;
    char *end;
    while ((end = memchr(line, '\n', length))) {
      *end = 0;
      command(line);
      length -= end + 1 - line;
      memmove(line, end + 1, length);
    }
    if (length == sizeof line - 1)
      length = 0;
  }
  return 0;
}

WL_EXPORT int wet_module_init(struct weston_compositor *compositor,
                              int *argc, char *argv[]) {
  (void)argc, (void)argv;
  const char *path = getenv("WESTON_TOUCH_FIFO");
  struct weston_seat *seat;
  if (!path) {
    weston_log("touch: needs WESTON_TOUCH_FIFO\n");
    return -1;
  }
  if (wl_list_empty(&compositor->seat_list)) {
    /* Where the compositor shows has no devices.  */
    if (!(seat = calloc(1, sizeof *seat)))
      return -1;
    weston_seat_init(seat, compositor, "touch");
  } else {
    seat = wl_container_of(compositor->seat_list.next, seat, link);
  }
  /* Read and written, the FIFO never reads as closed.  */
  int fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0 || weston_seat_init_touch(seat) < 0 ||
      !(device = weston_touch_create_touch_device(seat->touch_state, "fifo",
                                                  NULL, NULL))) {
    weston_log("touch: cannot make a touchscreen from %s\n", path);
    return -1;
  }
  wl_event_loop_add_fd(wl_display_get_event_loop(compositor->wl_display), fd,
                       WL_EVENT_READABLE, readable, NULL);
  return 0;
}
