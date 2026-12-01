CC ?= cc
PKG_CONFIG ?= pkg-config
EMACS_INCLUDE ?= /usr/include
EGFX_INCLUDE ?= ../../../../emacs-taf/core/packages/egfx/native/include

.PHONY: all clean
all: gecko-egfx.so

gecko-egfx.so: gecko-egfx.c ../host/frames.h $(EGFX_INCLUDE)/egfx_abi.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 -O2 -Wall -Wextra -fPIC -shared \
		-I"$(EMACS_INCLUDE)" -I"$(EGFX_INCLUDE)" $(shell $(PKG_CONFIG) --cflags egl gl libdrm xkbcommon) \
		$< -o $@ $(LDFLAGS) $(shell $(PKG_CONFIG) --libs egl gl xkbcommon) -pthread

clean:
	rm -f gecko-egfx.so
