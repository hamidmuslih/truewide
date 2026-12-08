CC      = clang
CFLAGS  = -fobjc-arc -Wall -O2 -mmacosx-version-min=13.0
LDFLAGS = -framework Foundation -framework AppKit -framework CoreGraphics -framework IOKit

build/edidfix: src/edidfix.m
	@mkdir -p build
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

APP = build/UltrawideFix.app

app: $(APP)

$(APP): app/Sources/*.swift app/Sources/Private.h app/Info.plist
	@mkdir -p $(APP)/Contents/MacOS
	swiftc -O -target arm64-apple-macos13.0 -import-objc-header app/Sources/Private.h -o $(APP)/Contents/MacOS/UltrawideFix app/Sources/*.swift
	cp app/Info.plist $(APP)/Contents/Info.plist
	@# Ad-hoc signature with a fixed designated requirement, so macOS privacy permissions
	@# (Screen Recording) survive rebuilds instead of being tied to each build's hash.
	codesign --force --sign - -r='designated => identifier "io.github.ultrawide-edid-fix.app"' $(APP)
	@touch $(APP)

install-app: $(APP)
	-pkill -x UltrawideFix
	ditto $(APP) /Applications/UltrawideFix.app
	open /Applications/UltrawideFix.app

install: build/edidfix
	./scripts/install.sh $(EDID)

uninstall:
	./scripts/uninstall.sh

clean:
	rm -rf build

.PHONY: app install-app install uninstall clean
