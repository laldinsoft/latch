.PHONY: all build debug test install release icon clean

all: build

## Build dist/Latch.app (universal, release). ARCH=host for a quicker single-arch build.
## SIGN=developer-id signs with the keychain's Developer ID, so Accessibility access survives rebuilds.
build:
	LATCH_ARCHS=$(or $(ARCH),universal) LATCH_CONFIG=release LATCH_SIGNING_IDENTITY=$(or $(SIGN),-) bash scripts/build.sh

## Build a debug dist/debug/Latch.app, which has --lock-for. Same ARCH and SIGN options.
debug:
	LATCH_ARCHS=$(or $(ARCH),host) LATCH_CONFIG=debug LATCH_DIST=dist/debug LATCH_SIGNING_IDENTITY=$(or $(SIGN),-) bash scripts/build.sh

## Unit tests: the lock's phases, the input rules, the prompt's outcomes, the controller with
## stand-ins, the updater. None of them installs an event tap or shows a prompt.
test:
	swift test

## Copy the built app into /Applications.
install: build
	rm -rf /Applications/Latch.app
	cp -R dist/Latch.app /Applications/
	@echo "Installed. Open it from Applications, allow Accessibility access, then enable Launch at Login from its menu."

## Build, sign with Developer ID, notarize, and wrap in dist/Latch.dmg.
release:
	bash scripts/release.sh

## Redraw the app icon into Resources/AppIcon.icns and docs/icon.png.
icon:
	./icon/build-icns.sh

clean:
	rm -rf .build dist icon/out
