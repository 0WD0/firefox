/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

/* A stand-in for Gecko on the frame channel (../../host/frames.h): renders
   an animated test picture into dmabufs on the GPU and sends each frame to
   the host listening on the socket.

       producer [--frames N] SOCKET [WIDTH HEIGHT]

   The picture: a background whose colour drifts, a white rectangle bouncing
   around, and squares in three corners (red top left, green top right, blue
   bottom left) that show the orientation and channel order.  */

#define _GNU_SOURCE
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <drm_fourcc.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <gbm.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/timerfd.h>
#include <sys/un.h>
#include <unistd.h>

#include "frames.h"

#define RENDER_NODE "/dev/dri/renderD128"
#define POOL 3

/* A render target: a dmabuf, the framebuffer that draws into it, and the
   packet that announces it, complete but for the fence.  */
struct target {
  struct emacs_frame packet;
  int fds[EMACS_FRAME_MAX_PLANES];
  GLuint framebuffer;
  bool busy; /* sent and not yet released */
};

static EGLDisplay egl;
static uint32_t width = 800, height = 600;

static bool has_extension(const char *extensions, const char *name) {
  size_t length = strlen(name);
  for (const char *at = extensions; (at = strstr(at, name)); at += length)
    if (at[length] == ' ' || !at[length]) return true;
  return false;
}

static void open_display(struct gbm_device *gbm) {
  egl = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, gbm, NULL);
  if (egl != EGL_NO_DISPLAY && eglInitialize(egl, NULL, NULL)) {
    fprintf(stderr, "EGL platform: GBM\n");
    return;
  }
  fprintf(stderr, "EGL platform GBM failed (0x%x), trying the device platform\n",
          eglGetError());

  PFNEGLQUERYDEVICESEXTPROC query_devices =
      (void *)eglGetProcAddress("eglQueryDevicesEXT");
  PFNEGLQUERYDEVICESTRINGEXTPROC query_device_string =
      (void *)eglGetProcAddress("eglQueryDeviceStringEXT");
  EGLDeviceEXT devices[16];
  EGLint count;
  if (!query_devices(16, devices, &count))
    errx(1, "eglQueryDevicesEXT: 0x%x", eglGetError());
  for (EGLint i = 0; i < count; i++) {
    const char *node =
        query_device_string(devices[i], EGL_DRM_RENDER_NODE_FILE_EXT);
    if (!node || strcmp(node, RENDER_NODE)) continue;
    egl = eglGetPlatformDisplay(EGL_PLATFORM_DEVICE_EXT, devices[i], NULL);
    if (egl == EGL_NO_DISPLAY || !eglInitialize(egl, NULL, NULL))
      errx(1, "EGL platform device: 0x%x", eglGetError());
    fprintf(stderr, "EGL platform: device\n");
    return;
  }
  errx(1, "no EGL device for " RENDER_NODE);
}

static void make_target(struct gbm_device *gbm, uint32_t id,
                        struct target *target) {
  struct gbm_bo *bo =
      gbm_bo_create(gbm, width, height, GBM_FORMAT_ARGB8888, GBM_BO_USE_RENDERING);
  if (!bo) err(1, "gbm_bo_create ARGB8888 RENDERING");

  uint64_t modifier = gbm_bo_get_modifier(bo);
  struct emacs_frame *packet = &target->packet;
  *packet = (struct emacs_frame){
      .type = EMACS_FRAME,
      .view = 1,
      .buffer = id,
      .width = width,
      .height = height,
      .format = gbm_bo_get_format(bo),
      .modifier_lo = modifier,
      .modifier_hi = modifier >> 32,
      .planes = gbm_bo_get_plane_count(bo),
  };

  static const EGLAttrib plane_attributes[EMACS_FRAME_MAX_PLANES][5] = {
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
  EGLAttrib attributes[7 + EMACS_FRAME_MAX_PLANES * 10] = {
      EGL_WIDTH, width, EGL_HEIGHT, height,
      EGL_LINUX_DRM_FOURCC_EXT, packet->format,
  };
  EGLAttrib *next = attributes + 6;
  for (uint32_t i = 0; i < packet->planes; i++) {
    target->fds[i] = gbm_bo_get_fd_for_plane(bo, i);
    if (target->fds[i] < 0) err(1, "gbm_bo_get_fd_for_plane %u", i);
    packet->offset[i] = gbm_bo_get_offset(bo, i);
    packet->stride[i] = gbm_bo_get_stride_for_plane(bo, i);
    const EGLAttrib *name = plane_attributes[i];
    *next++ = name[0], *next++ = target->fds[i];
    *next++ = name[1], *next++ = packet->offset[i];
    *next++ = name[2], *next++ = packet->stride[i];
    if (modifier != DRM_FORMAT_MOD_INVALID) {
      *next++ = name[3], *next++ = packet->modifier_lo;
      *next++ = name[4], *next++ = packet->modifier_hi;
    }
  }
  *next = EGL_NONE;

  EGLImage image = eglCreateImage(egl, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT,
                                  NULL, attributes);
  if (image == EGL_NO_IMAGE)
    errx(1, "eglCreateImage from dmabuf: 0x%x", eglGetError());

  static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC image_target_texture;
  if (!image_target_texture)
    image_target_texture =
        (void *)eglGetProcAddress("glEGLImageTargetTexture2DOES");
  GLuint texture;
  glGenTextures(1, &texture);
  glBindTexture(GL_TEXTURE_2D, texture);
  image_target_texture(GL_TEXTURE_2D, image);
  glGenFramebuffers(1, &target->framebuffer);
  glBindFramebuffer(GL_FRAMEBUFFER, target->framebuffer);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
                         texture, 0);
  GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
  if (status != GL_FRAMEBUFFER_COMPLETE)
    errx(1, "framebuffer on dmabuf incomplete: 0x%x (GL error 0x%x)", status,
         glGetError());

  fprintf(stderr, "buffer %u: %.4s modifier=0x%016llx planes=%u stride=%u\n", id,
          (const char *)&packet->format, (unsigned long long)modifier,
          packet->planes, packet->stride[0]);
}

/* A triangle wave over PERIOD frames, from 0 to 1 and back.  */
static float wave(unsigned frame, unsigned period) {
  float phase = (float)(frame % period) / period;
  return phase < 0.5f ? 2 * phase : 2 - 2 * phase;
}

static void box(int x, int y, int w, int h, float r, float g, float b) {
  glScissor(x, y, w, h);
  glClearColor(r, g, b, 1);
  glClear(GL_COLOR_BUFFER_BIT);
}

/* GL's row 0 is the first row of the dmabuf, which hosts show at the top,
   so Y runs downwards here.  */
static void draw(unsigned frame) {
  int corner = height / 10, w = width / 4, h = height / 4;
  glDisable(GL_SCISSOR_TEST);
  glClearColor(0.15f + 0.35f * wave(frame, 240),
               0.15f + 0.35f * wave(frame + 80, 240),
               0.15f + 0.35f * wave(frame + 160, 240), 1);
  glClear(GL_COLOR_BUFFER_BIT);
  glEnable(GL_SCISSOR_TEST);
  box(0, 0, corner, corner, 1, 0, 0);
  box(width - corner, 0, corner, corner, 0, 1, 0);
  box(0, height - corner, corner, corner, 0, 0, 1);
  box(wave(frame, 300) * (width - w), wave(frame, 220) * (height - h), w, h, 1,
      1, 1);
}

/* Return a sync_file for the drawing issued so far, or -1 after waiting for
   it here when the driver has no fences to give.  */
static int fence_or_finish(bool native_fences) {
  static PFNEGLDUPNATIVEFENCEFDANDROIDPROC dup_fence;
  if (!native_fences) {
    glFinish();
    return -1;
  }
  if (!dup_fence)
    dup_fence = (void *)eglGetProcAddress("eglDupNativeFenceFDANDROID");
  EGLSync sync = eglCreateSync(egl, EGL_SYNC_NATIVE_FENCE_ANDROID, NULL);
  if (sync == EGL_NO_SYNC) errx(1, "eglCreateSync: 0x%x", eglGetError());
  /* The fence exists only once the commands are flushed.  */
  glFlush();
  int fence = dup_fence(egl, sync);
  if (fence < 0) errx(1, "eglDupNativeFenceFDANDROID: 0x%x", eglGetError());
  eglDestroySync(egl, sync);
  return fence;
}

static void send_frame(int host, struct target *target, int fence) {
  struct emacs_frame *packet = &target->packet;
  packet->fence = fence >= 0;
  int count = packet->planes + packet->fence;
  int fds[EMACS_FRAME_MAX_PLANES + 1];
  memcpy(fds, target->fds, sizeof target->fds);
  fds[packet->planes] = fence;

  union {
    char bytes[CMSG_SPACE(sizeof fds)];
    struct cmsghdr align;
  } control;
  struct iovec iov = {packet, sizeof *packet};
  struct msghdr msg = {.msg_iov = &iov,
                       .msg_iovlen = 1,
                       .msg_control = control.bytes,
                       .msg_controllen = CMSG_SPACE(count * sizeof(int))};
  struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
  cmsg->cmsg_level = SOL_SOCKET;
  cmsg->cmsg_type = SCM_RIGHTS;
  cmsg->cmsg_len = CMSG_LEN(count * sizeof(int));
  memcpy(CMSG_DATA(cmsg), fds, count * sizeof(int));
  /* A host that has gone away is noticed as end of file by the main loop.  */
  if (sendmsg(host, &msg, MSG_NOSIGNAL) < 0 && errno != EPIPE &&
      errno != ECONNRESET)
    err(1, "sendmsg");
  if (fence >= 0) close(fence);
}

int main(int argc, char **argv) {
  const char *path = NULL;
  unsigned limit = 0;
  for (int i = 1; i < argc; i++)
    if (!strcmp(argv[i], "--frames") && i + 1 < argc) {
      limit = atoi(argv[++i]);
    } else if (!path) {
      path = argv[i];
    } else if (i + 1 < argc) {
      width = atoi(argv[i]);
      height = atoi(argv[++i]);
    }
  if (!path || !width || !height)
    errx(2, "usage: producer [--frames N] SOCKET [WIDTH HEIGHT]");

  int host = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
  struct sockaddr_un address = {.sun_family = AF_UNIX};
  if (strlen(path) >= sizeof address.sun_path)
    errx(1, "socket path too long: %s", path);
  strcpy(address.sun_path, path);
  if (connect(host, (struct sockaddr *)&address, sizeof address) < 0)
    err(1, "connect to %s", path);

  int drm = open(RENDER_NODE, O_RDWR | O_CLOEXEC);
  if (drm < 0) err(1, RENDER_NODE);
  struct gbm_device *gbm = gbm_create_device(drm);
  if (!gbm) errx(1, "gbm_create_device failed");
  fprintf(stderr, "GBM backend: %s\n", gbm_device_get_backend_name(gbm));

  open_display(gbm);
  const char *extensions = eglQueryString(egl, EGL_EXTENSIONS);
  bool native_fences =
      has_extension(extensions, "EGL_ANDROID_native_fence_sync");
  fprintf(stderr, "fences: %s\n",
          native_fences ? "EGL_ANDROID_native_fence_sync" : "none, glFinish");

  eglBindAPI(EGL_OPENGL_ES_API);
  EGLContext context =
      eglCreateContext(egl, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT,
                       (EGLint[]){EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE});
  if (context == EGL_NO_CONTEXT ||
      !eglMakeCurrent(egl, EGL_NO_SURFACE, EGL_NO_SURFACE, context))
    errx(1, "surfaceless GLES context: 0x%x", eglGetError());
  fprintf(stderr, "GL: %s, %s\n", glGetString(GL_RENDERER),
          glGetString(GL_VERSION));

  struct target pool[POOL] = {0};
  for (uint32_t i = 0; i < POOL; i++) make_target(gbm, i, &pool[i]);

  /* The clock of last resort: 60 Hz until the host starts sending
     EMACS_FRAME_DONE, which then paces the frames alone.  */
  int timer = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC);
  struct itimerspec tick = {{0, 1000000000 / 60}, {0, 1}};
  timerfd_settime(timer, 0, &tick, NULL);

  struct pollfd fds[2] = {{host, POLLIN, 0}, {timer, POLLIN, 0}};
  bool due = false;
  unsigned sent = 0;
  while (!limit || sent < limit) {
    if (poll(fds, 2, -1) < 0) err(1, "poll");

    if (fds[1].revents) {
      uint64_t expirations;
      if (read(timer, &expirations, sizeof expirations) < 0) err(1, "timerfd");
      due = true;
    }

    if (fds[0].revents) {
      union {
        uint32_t type;
        struct emacs_frame_release release;
        struct emacs_frame_done done;
      } packet;
      ssize_t size = recv(host, &packet, sizeof packet, 0);
      if (size < 0 && errno != ECONNRESET) err(1, "recv");
      if (size <= 0) {
        fprintf(stderr, "host closed\n");
        break;
      }
      if (packet.type == EMACS_FRAME_RELEASE && packet.release.buffer < POOL) {
        pool[packet.release.buffer].busy = false;
        fprintf(stderr, "released buffer=%u\n", packet.release.buffer);
      } else if (packet.type == EMACS_FRAME_DONE) {
        fprintf(stderr, "done view=%u\n", packet.done.view);
        due = true;
        fds[1].fd = -1;
      } else {
        errx(1, "unexpected packet: type %u, %zd bytes", packet.type, size);
      }
    }

    if (!due) continue;
    struct target *target = pool;
    while (target < pool + POOL && target->busy) target++;
    if (target == pool + POOL) {
      /* Stays due: the next release draws it.  */
      fprintf(stderr, "no free buffer\n");
      continue;
    }
    glBindFramebuffer(GL_FRAMEBUFFER, target->framebuffer);
    draw(sent);
    int fence = fence_or_finish(native_fences);
    send_frame(host, target, fence);
    target->busy = true;
    due = false;
    fprintf(stderr, "frame %u sent buffer=%u fence=%s\n", sent,
            target->packet.buffer, fence >= 0 ? "yes" : "no");
    sent++;
  }
  return 0;
}
