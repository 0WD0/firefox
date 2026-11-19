PROTOCOLS := $(shell pkg-config --variable=pkgdatadir wayland-protocols)
CFLAGS := -O2 -g -Wall -Wextra -I../../host -Ibuild

all: build/viewer build/producer build/touch.so

build:
	mkdir -p $@

vpath %.xml $(PROTOCOLS)/stable/xdg-shell $(PROTOCOLS)/stable/linux-dmabuf

build/%-client-protocol.h: %.xml | build
	wayland-scanner client-header $< $@
build/%-protocol.c: %.xml | build
	wayland-scanner private-code $< $@

GENERATED := $(foreach p,xdg-shell linux-dmabuf-v1,build/$(p)-protocol.c build/$(p)-client-protocol.h)

build/viewer: viewer.c ../../host/frames.h $(GENERATED)
	$(CC) $(CFLAGS) -o $@ viewer.c $(filter %.c,$(GENERATED)) \
	  $(shell pkg-config --cflags --libs wayland-client)

build/producer: producer.c ../../host/frames.h | build
	$(CC) $(CFLAGS) -o $@ producer.c \
	  $(shell pkg-config --cflags --libs gbm egl glesv2 libdrm)

build/touch.so: touch.c | build
	$(CC) $(CFLAGS) -shared -fPIC -o $@ touch.c \
	  $(shell pkg-config --cflags --libs libweston-15 weston)

clean:
	rm -rf build

.PHONY: all clean
.SECONDARY:
