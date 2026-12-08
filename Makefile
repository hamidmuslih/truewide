CC      = clang
CFLAGS  = -fobjc-arc -Wall -O2 -mmacosx-version-min=13.0
LDFLAGS = -framework Foundation -framework AppKit -framework CoreGraphics -framework IOKit

build/edidfix: src/edidfix.m
	@mkdir -p build
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

install: build/edidfix
	./scripts/install.sh $(EDID)

uninstall:
	./scripts/uninstall.sh

clean:
	rm -rf build

.PHONY: install uninstall clean
