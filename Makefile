APP     = build/TrueWide.app
VERSION = 0.0.1-beta

app: $(APP)

$(APP): app/Sources/*.swift app/Sources/Private.h app/Info.plist
	@mkdir -p $(APP)/Contents/MacOS
	swiftc -O -target arm64-apple-macos13.0 -import-objc-header app/Sources/Private.h -o $(APP)/Contents/MacOS/TrueWide app/Sources/*.swift
	cp app/Info.plist $(APP)/Contents/Info.plist
	@# Ad-hoc signature with a fixed designated requirement, so macOS privacy permissions
	@# (Screen Recording) survive rebuilds instead of being tied to each build's hash.
	codesign --force --sign - -r='designated => identifier "io.github.truewide.TrueWide"' $(APP)
	@touch $(APP)

# Build, copy to /Applications and open.
install-app: $(APP)
	-pkill -x TrueWide
	ditto $(APP) /Applications/TrueWide.app
	open /Applications/TrueWide.app

# A zip of the app for a GitHub release. The app is ad-hoc signed, not notarized.
dist: $(APP)
	@mkdir -p dist
	@rm -f dist/TrueWide-$(VERSION).zip
	ditto -c -k --keepParent $(APP) dist/TrueWide-$(VERSION).zip
	@shasum -a 256 dist/TrueWide-$(VERSION).zip

clean:
	rm -rf build dist

.PHONY: app install-app dist clean
