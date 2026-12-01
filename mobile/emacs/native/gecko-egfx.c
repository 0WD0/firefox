/* Gecko's frame channel and an egfx OpenGL provider.
   SPDX-License-Identifier: GPL-3.0-or-later */

#define _GNU_SOURCE
#define GL_GLEXT_PROTOTYPES
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GL/gl.h>
#include <GL/glext.h>
#include <drm_fourcc.h>
#include <emacs-module.h>
#include <egfx_abi.h>
#include <xkbcommon/xkbcommon.h>

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include "../host/frames.h"

int plugin_is_GPL_compatible;

struct pending {
  struct emacs_frame frame;
  int fds[EMACS_FRAME_MAX_PLANES + 1];
};

struct view {
  uint32_t id;
  bool retired;
  egfx_surface_t *surface;
  struct pending *pending;
  struct view *next;
};

struct event {
  uint32_t type, view, a, b, c;
};

struct renderer {
  struct view *view;
  EGLDisplay display;
  EGLImage image;
  GLuint texture, fbo;
  uint32_t buffer, width, height;
  void (APIENTRYP image_target)(GLenum, void *);
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_t reader;
static int listener = -1, peer = -1, cancel = -1, wakeup = -1;
static struct view *views;
static const egfx_host_api_t *host;
static struct event events[256];
static size_t event_head, event_count;

/* The lock makes closing the peer atomic with respect to senders. */
static bool send_packet(const void *packet, size_t size) {
  pthread_mutex_lock(&lock);
  bool sent = false;
  if (peer >= 0) {
    ssize_t written;
    do written = send(peer, packet, size, MSG_NOSIGNAL);
    while (written < 0 && errno == EINTR);
    sent = written == (ssize_t)size;
    /* A dropped release would leave Gecko holding the buffer indefinitely. */
    if (!sent) shutdown(peer, SHUT_RDWR);
  }
  pthread_mutex_unlock(&lock);
  return sent;
}

static void release_buffer(uint32_t view, uint32_t buffer) {
  struct emacs_frame_release release = {EMACS_FRAME_RELEASE, view, buffer};
  send_packet(&release, sizeof release);
}

static void drop_pending(struct pending *pending, bool release) {
  if (!pending) return;
  for (uint32_t i = 0; i < pending->frame.planes; ++i)
    close(pending->fds[i]);
  if (release) release_buffer(pending->frame.view, pending->frame.buffer);
  free(pending);
}

/* Must be called with lock held. */
static struct view *find_view(uint32_t id, bool create) {
  for (struct view *view = views; view; view = view->next)
    if (view->id == id) return view;
  if (!create) return NULL;
  struct view *view = calloc(1, sizeof *view);
  if (view) {
    view->id = id;
    view->next = views;
    views = view;
  }
  return view;
}

static void queue_event(struct event event) {
  pthread_mutex_lock(&lock);
  if (event_count < sizeof events / sizeof *events) {
    bool notify = event_count == 0;
    events[(event_head + event_count++) % (sizeof events / sizeof *events)] = event;
    if (notify) {
      ssize_t unused = write(wakeup, "x", 1);
      (void)unused;
    }
  }
  pthread_mutex_unlock(&lock);
}

static bool readable(int fd, int timeout) {
  struct pollfd fds[] = {{fd, POLLIN, 0}, {cancel, POLLIN, 0}};
  int result;
  do result = poll(fds, 2, timeout); while (result < 0 && errno == EINTR);
  return result > 0 && !fds[1].revents && (fds[0].revents & POLLIN);
}

static void queue_frame(const struct emacs_frame *frame, int *fds, size_t count) {
  if (frame->planes == 0 || frame->planes > EMACS_FRAME_MAX_PLANES ||
      count != frame->planes + !!frame->fence || !frame->width || !frame->height ||
      frame->width > INT32_MAX || frame->height > INT32_MAX) {
    release_buffer(frame->view, frame->buffer);
    return;
  }

  if (frame->fence && !readable(fds[frame->planes], 1000)) {
    release_buffer(frame->view, frame->buffer);
    return;
  }
  struct pending *pending = malloc(sizeof *pending);
  if (!pending) {
    release_buffer(frame->view, frame->buffer);
    return;
  }
  pending->frame = *frame;
  for (uint32_t i = 0; i < frame->planes; ++i) {
    pending->fds[i] = fds[i];
    fds[i] = -1;
  }

  pthread_mutex_lock(&lock);
  struct view *view = find_view(frame->view, true);
  if (view && !view->retired) {
    struct pending *old = view->pending;
    view->pending = pending;
    pending = old;
    if (view->surface) host->request_redraw(view->surface);
  }
  pthread_mutex_unlock(&lock);
  drop_pending(pending, true);
}

static bool receive_packet(int fd) {
  union {
    uint32_t type;
    struct emacs_frame frame;
    struct emacs_view_focus focus;
    struct emacs_view_screen screen;
  } packet = {0};
  union {
    char bytes[CMSG_SPACE(sizeof(int) * (EMACS_FRAME_MAX_PLANES + 1))];
    struct cmsghdr alignment;
  } control;
  struct iovec iov = {&packet, sizeof packet};
  struct msghdr message = {
    .msg_iov = &iov, .msg_iovlen = 1,
    .msg_control = control.bytes, .msg_controllen = sizeof control.bytes,
  };
  ssize_t size = recvmsg(fd, &message, MSG_CMSG_CLOEXEC);
  if (size <= 0) return size < 0 && errno == EINTR;

  int fds[EMACS_FRAME_MAX_PLANES + 1];
  size_t count = 0;
  for (struct cmsghdr *cmsg = CMSG_FIRSTHDR(&message); cmsg;
       cmsg = CMSG_NXTHDR(&message, cmsg)) {
    if (cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS)
      continue;
    size_t n = (cmsg->cmsg_len - CMSG_LEN(0)) / sizeof(int);
    size_t available = sizeof fds / sizeof *fds - count;
    if (n > available) n = available;
    memcpy(fds + count, CMSG_DATA(cmsg), n * sizeof(int));
    count += n;
  }

  if (!(message.msg_flags & (MSG_TRUNC | MSG_CTRUNC))) {
    if (packet.type == EMACS_FRAME && size == sizeof packet.frame)
      queue_frame(&packet.frame, fds, count);
    else if (packet.type == EMACS_VIEW_FOCUS && size == sizeof packet.focus)
      queue_event((struct event){packet.type, packet.focus.view,
                  packet.focus.editable, packet.focus.change, packet.focus.user});
    else if (packet.type == EMACS_VIEW_SCREEN && size == sizeof packet.screen)
      queue_event((struct event){packet.type, packet.screen.view,
                  packet.screen.fullscreen, packet.screen.pointer_locked, 0});
  }
  for (size_t i = 0; i < count; ++i)
    if (fds[i] >= 0) close(fds[i]);
  return true;
}

static void *read_frames(void *unused) {
  (void)unused;
  if (!readable(listener, -1)) return NULL;
  int fd = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
  if (fd < 0) return NULL;
  struct timeval timeout = {.tv_usec = 250000};
  if (setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout) < 0) {
    close(fd);
    return NULL;
  }
  pthread_mutex_lock(&lock);
  peer = fd;
  pthread_mutex_unlock(&lock);
  while (readable(fd, -1) && receive_packet(fd)) {}
  pthread_mutex_lock(&lock);
  peer = -1;
  close(fd);
  pthread_mutex_unlock(&lock);
  return NULL;
}

static void *create(egfx_surface_t *surface, const egfx_host_api_t *api,
                    const egfx_gpu_desc_t *gpu, const char *args) {
  if (api != host || gpu->api != EGFX_GPU_OPENGL || !args) return NULL;
  char *end;
  unsigned long id = strtoul(args, &end, 10);
  if (end == args || *end || !id || id > UINT32_MAX) return NULL;
  struct renderer *renderer = calloc(1, sizeof *renderer);
  if (!renderer) return NULL;
  renderer->display = eglGetCurrentDisplay();
  const char *extensions = eglQueryString(renderer->display, EGL_EXTENSIONS);
  renderer->image_target = (void *)gpu->gl_get_proc_address(
      gpu->gl_proc_ctx, "glEGLImageTargetTexture2DOES");
  if (renderer->display == EGL_NO_DISPLAY || !renderer->image_target ||
      !extensions || !strstr(extensions, "EGL_EXT_image_dma_buf_import")) {
    free(renderer);
    return NULL;
  }

  pthread_mutex_lock(&lock);
  struct view *view = find_view((uint32_t)id, true);
  if (view && !view->retired && !view->surface) {
    renderer->view = view;
    view->surface = surface;
  }
  pthread_mutex_unlock(&lock);
  if (!renderer->view) {
    free(renderer);
    return NULL;
  }
  return renderer;
}

static EGLImage import_image(struct renderer *renderer, struct pending *pending) {
  static const EGLAttrib plane[EMACS_FRAME_MAX_PLANES][5] = {
    {EGL_DMA_BUF_PLANE0_FD_EXT, EGL_DMA_BUF_PLANE0_OFFSET_EXT,
     EGL_DMA_BUF_PLANE0_PITCH_EXT, EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT,
     EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT},
    {EGL_DMA_BUF_PLANE1_FD_EXT, EGL_DMA_BUF_PLANE1_OFFSET_EXT,
     EGL_DMA_BUF_PLANE1_PITCH_EXT, EGL_DMA_BUF_PLANE1_MODIFIER_LO_EXT,
     EGL_DMA_BUF_PLANE1_MODIFIER_HI_EXT},
    {EGL_DMA_BUF_PLANE2_FD_EXT, EGL_DMA_BUF_PLANE2_OFFSET_EXT,
     EGL_DMA_BUF_PLANE2_PITCH_EXT, EGL_DMA_BUF_PLANE2_MODIFIER_LO_EXT,
     EGL_DMA_BUF_PLANE2_MODIFIER_HI_EXT},
    {EGL_DMA_BUF_PLANE3_FD_EXT, EGL_DMA_BUF_PLANE3_OFFSET_EXT,
     EGL_DMA_BUF_PLANE3_PITCH_EXT, EGL_DMA_BUF_PLANE3_MODIFIER_LO_EXT,
     EGL_DMA_BUF_PLANE3_MODIFIER_HI_EXT},
  };
  struct emacs_frame *frame = &pending->frame;
  EGLAttrib attrs[7 + EMACS_FRAME_MAX_PLANES * 10] = {
    EGL_WIDTH, frame->width, EGL_HEIGHT, frame->height,
    EGL_LINUX_DRM_FOURCC_EXT, frame->format,
  };
  EGLAttrib *next = attrs + 6;
  uint64_t modifier = ((uint64_t)frame->modifier_hi << 32) | frame->modifier_lo;
  bool explicit_modifier = modifier != DRM_FORMAT_MOD_INVALID;
  for (uint32_t i = 0; i < frame->planes; ++i) {
    *next++ = plane[i][0]; *next++ = pending->fds[i];
    *next++ = plane[i][1]; *next++ = frame->offset[i];
    *next++ = plane[i][2]; *next++ = frame->stride[i];
    if (explicit_modifier) {
      *next++ = plane[i][3]; *next++ = frame->modifier_lo;
      *next++ = plane[i][4]; *next++ = frame->modifier_hi;
    }
  }
  *next = EGL_NONE;
  return eglCreateImage(renderer->display, EGL_NO_CONTEXT,
                        EGL_LINUX_DMA_BUF_EXT, NULL, attrs);
}

static void retire_image(struct renderer *renderer) {
  if (renderer->image == EGL_NO_IMAGE) return;
  /* Completion of the GPU's source read is independent of eglSwapBuffers. */
  glFinish();
  glDeleteFramebuffers(1, &renderer->fbo);
  glDeleteTextures(1, &renderer->texture);
  eglDestroyImage(renderer->display, renderer->image);
  renderer->image = EGL_NO_IMAGE;
  release_buffer(renderer->view->id, renderer->buffer);
}

static bool render(void *user, int target, int width, int height, bool visible) {
  if (!visible) return false;
  struct renderer *renderer = user;
  pthread_mutex_lock(&lock);
  struct pending *pending = renderer->view->pending;
  renderer->view->pending = NULL;
  pthread_mutex_unlock(&lock);

  if (pending) {
    EGLImage image = import_image(renderer, pending);
    bool imported = false;
    if (image != EGL_NO_IMAGE) {
      GLuint texture, fbo;
      glGenTextures(1, &texture);
      glBindTexture(GL_TEXTURE_2D, texture);
      renderer->image_target(GL_TEXTURE_2D, image);
      glGenFramebuffers(1, &fbo);
      glBindFramebuffer(GL_READ_FRAMEBUFFER, fbo);
      glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
                             GL_TEXTURE_2D, texture, 0);
      imported = glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) ==
                 GL_FRAMEBUFFER_COMPLETE;
      if (imported) {
        retire_image(renderer);
        renderer->image = image;
        renderer->texture = texture;
        renderer->fbo = fbo;
        renderer->width = pending->frame.width;
        renderer->height = pending->frame.height;
        renderer->buffer = pending->frame.buffer;
      } else {
        glDeleteFramebuffers(1, &fbo);
        glDeleteTextures(1, &texture);
        eglDestroyImage(renderer->display, image);
      }
    }
    if (!imported)
      queue_event((struct event){0, renderer->view->id, 0, 0, 0});
    drop_pending(pending, !imported);
  }

  if (renderer->image == EGL_NO_IMAGE) return false;
  glDisable(GL_SCISSOR_TEST);
  glBindFramebuffer(GL_READ_FRAMEBUFFER, renderer->fbo);
  glBindFramebuffer(GL_DRAW_FRAMEBUFFER, target);
  /* The first row of the shared allocation is the top of Gecko's view. */
  glBlitFramebuffer(0, 0, renderer->width, renderer->height,
                    0, height, width, 0, GL_COLOR_BUFFER_BIT, GL_LINEAR);
  glBindFramebuffer(GL_FRAMEBUFFER, target);
  return true;
}

static void destroy(void *user) {
  struct renderer *renderer = user;
  pthread_mutex_lock(&lock);
  renderer->view->surface = NULL;
  pthread_mutex_unlock(&lock);
  retire_image(renderer);
  free(renderer);
}

static const egfx_provider_vtable_t provider = {
  .abi_version = EGFX_ABI_VERSION, .name = "gecko",
  .create = create, .render = render, .destroy = destroy,
};

static emacs_value boolean(emacs_env *env, bool value) {
  return env->intern(env, value ? "t" : "nil");
}

static emacs_value register_provider(emacs_env *env, ptrdiff_t argc,
                                     emacs_value *args, void *data) {
  (void)argc; (void)data;
  const egfx_host_api_t *api = env->get_user_ptr(env, args[0]);
  if (!api || api->abi_version != EGFX_ABI_VERSION ||
      api->struct_size < sizeof *api || !api->register_provider(&provider))
    return boolean(env, false);
  host = api;
  return boolean(env, true);
}

static emacs_value start(emacs_env *env, ptrdiff_t argc, emacs_value *args,
                         void *data) {
  (void)argc; (void)data;
  if (listener >= 0) return boolean(env, false);
  struct sockaddr_un addr = {.sun_family = AF_UNIX};
  ptrdiff_t size = sizeof addr.sun_path;
  if (!env->copy_string_contents(env, args[0], addr.sun_path, &size))
    return boolean(env, false);
  int socket_fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
  int stop_fd = eventfd(0, EFD_CLOEXEC);
  int output = env->open_channel(env, args[1]);
  bool bound = socket_fd >= 0 && bind(socket_fd, (struct sockaddr *)&addr,
                                     sizeof addr) == 0;
  if (bound && stop_fd >= 0 && output >= 0 && listen(socket_fd, 1) == 0) {
    int flags = fcntl(output, F_GETFL);
    if (flags >= 0 && fcntl(output, F_SETFL, flags | O_NONBLOCK) == 0) {
      listener = socket_fd;
      cancel = stop_fd;
      wakeup = output;
      if (!pthread_create(&reader, NULL, read_frames, NULL))
        return boolean(env, true);
      listener = cancel = wakeup = -1;
    }
  }
  if (bound) unlink(addr.sun_path);
  if (socket_fd >= 0) close(socket_fd);
  if (stop_fd >= 0) close(stop_fd);
  if (output >= 0) close(output);
  return boolean(env, false);
}

static emacs_value stop(emacs_env *env, ptrdiff_t argc, emacs_value *args,
                        void *data) {
  (void)argc; (void)args; (void)data;
  if (listener >= 0) {
    uint64_t one = 1;
    ssize_t unused = write(cancel, &one, sizeof one);
    (void)unused;
    pthread_join(reader, NULL);
    close(listener);
    close(cancel);
    close(wakeup);
    listener = cancel = wakeup = -1;
  }
  while (views) {
    struct view *view = views;
    views = view->next;
    drop_pending(view->pending, false);
    free(view);
  }
  event_head = event_count = 0;
  return boolean(env, true);
}

static emacs_value forget(emacs_env *env, ptrdiff_t argc, emacs_value *args,
                          void *data) {
  (void)argc; (void)data;
  uint32_t id = (uint32_t)env->extract_integer(env, args[0]);
  pthread_mutex_lock(&lock);
  struct view *view = find_view(id, true);
  struct pending *pending = view ? view->pending : NULL;
  if (view) {
    view->pending = NULL;
    view->retired = true;
  }
  pthread_mutex_unlock(&lock);
  drop_pending(pending, true);
  return boolean(env, true);
}

static emacs_value next_event(emacs_env *env, ptrdiff_t argc, emacs_value *args,
                              void *data) {
  (void)argc; (void)args; (void)data;
  pthread_mutex_lock(&lock);
  if (!event_count) {
    pthread_mutex_unlock(&lock);
    return boolean(env, false);
  }
  struct event event = events[event_head];
  event_head = (event_head + 1) % (sizeof events / sizeof *events);
  --event_count;
  pthread_mutex_unlock(&lock);
  emacs_value values[] = {
    env->make_integer(env, event.type), env->make_integer(env, event.view),
    env->make_integer(env, event.a), env->make_integer(env, event.b),
    env->make_integer(env, event.c),
  };
  return env->funcall(env, env->intern(env, "list"), 5, values);
}

static emacs_value key(emacs_env *env, ptrdiff_t argc, emacs_value *args,
                       void *data) {
  (void)argc; (void)data;
  struct emacs_key packet = {.type = EMACS_KEY};
  packet.view = env->extract_integer(env, args[0]);
  packet.text = env->extract_integer(env, args[1]);
  packet.modifiers = env->extract_integer(env, args[3]);
  if (packet.text)
    packet.keysym = xkb_utf32_to_keysym(packet.text);
  else {
    char name[64];
    ptrdiff_t len = sizeof name;
    if (env->copy_string_contents(env, args[2], name, &len))
      packet.keysym = xkb_keysym_from_name(name, XKB_KEYSYM_CASE_INSENSITIVE);
  }
  if (!packet.keysym) return boolean(env, false);
  packet.pressed = true;
  bool sent = send_packet(&packet, sizeof packet);
  packet.pressed = false;
  return boolean(env, sent && send_packet(&packet, sizeof packet));
}

static emacs_value text(emacs_env *env, ptrdiff_t argc, emacs_value *args,
                        void *data) {
  (void)argc; (void)data;
  struct emacs_text packet = {.type = EMACS_TEXT};
  packet.view = env->extract_integer(env, args[0]);
  char bytes[EMACS_TEXT_MAX + 1];
  ptrdiff_t len = sizeof bytes;
  if (!env->copy_string_contents(env, args[1], bytes, &len))
    return boolean(env, false);
  memcpy(packet.text, bytes, len - 1);
  return boolean(env, send_packet(&packet, offsetof(struct emacs_text, text) +
                                  len - 1));
}

static emacs_value pointer(emacs_env *env, ptrdiff_t argc, emacs_value *args,
                           void *data) {
  (void)argc; (void)data;
  uint32_t type = env->extract_integer(env, args[0]);
  uint32_t view = env->extract_integer(env, args[1]);
  if (type == EMACS_POINTER_LEAVE) {
    struct emacs_pointer_leave packet = {type, view};
    return boolean(env, send_packet(&packet, sizeof packet));
  }
  float x = env->extract_float(env, args[2]), y = env->extract_float(env, args[3]);
  uint32_t mods = env->extract_integer(env, args[4]);
  if (type == EMACS_POINTER_MOTION) {
    struct emacs_pointer_motion packet = {type, view, x, y, mods};
    return boolean(env, send_packet(&packet, sizeof packet));
  }
  int32_t a = env->extract_integer(env, args[5]);
  int32_t b = env->extract_integer(env, args[6]);
  if (type == EMACS_POINTER_BUTTON) {
    struct emacs_pointer_button packet = {type, view, x, y, mods, a, b};
    return boolean(env, send_packet(&packet, sizeof packet));
  }
  struct emacs_pointer_axis packet = {type, view, x, y, mods, 0, 0, a, b};
  return boolean(env, send_packet(&packet, sizeof packet));
}

int emacs_module_init(struct emacs_runtime *runtime) {
  emacs_env *env = runtime->get_environment(runtime);
  if (env->size < (ptrdiff_t) (offsetof(emacs_env, open_channel) +
                             sizeof env->open_channel))
    return 1;
  struct binding {
    const char *name;
    ptrdiff_t nargs;
    emacs_value (*function)(emacs_env *, ptrdiff_t, emacs_value *, void *);
  } bindings[] = {
    {"register", 1, register_provider}, {"start", 2, start}, {"stop", 0, stop},
    {"forget", 1, forget}, {"next-event", 0, next_event}, {"key", 4, key},
    {"text", 2, text}, {"pointer", 7, pointer},
  };
  for (size_t i = 0; i < sizeof bindings / sizeof *bindings; ++i) {
    char name[64];
    strcpy(name, "gecko-egfx-native-");
    strcat(name, bindings[i].name);
    emacs_value def[] = {
      env->intern(env, name),
      env->make_function(env, bindings[i].nargs, bindings[i].nargs,
                         bindings[i].function, NULL, NULL),
    };
    env->funcall(env, env->intern(env, "fset"), 2, def);
  }
  emacs_value feature = env->intern(env, "gecko-egfx-native");
  env->funcall(env, env->intern(env, "provide"), 1, &feature);
  return 0;
}
