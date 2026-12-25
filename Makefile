# Signing identity used for the release binary. The default is an ad-hoc
# signature, which works but changes on every rebuild — macOS then treats each
# build as a new app and re-asks for permission. Set this to a Developer ID to
# be asked only once:
#
#   make install SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
SIGN_IDENTITY ?= -
PREFIX ?= /usr/local
BINARY := .build/release/bootlegger

# The Command Line Tools keep Swift Testing's macros where `swift test` does not
# look by default. Full Xcode needs no help, and has no such directory here.
TESTING_PLUGINS := $(wildcard $(shell xcode-select -p)/usr/lib/swift/host/plugins/testing)
TEST_FLAGS := $(if $(TESTING_PLUGINS),-Xswiftc -plugin-path -Xswiftc $(TESTING_PLUGINS))

.PHONY: build test release install uninstall clean run

build:
	swift build

test:
	swift test $(TEST_FLAGS)
	python3 -B Tests/yoto_upload_test.py

release:
	swift build -c release
	codesign --force --sign $(SIGN_IDENTITY) --options runtime $(BINARY)

install: release
	install -d $(PREFIX)/bin
	install -m 0755 $(BINARY) $(PREFIX)/bin/bootlegger
	@echo "installed to $(PREFIX)/bin/bootlegger"

uninstall:
	rm -f $(PREFIX)/bin/bootlegger

run: build
	codesign --force --sign - .build/debug/bootlegger
	.build/debug/bootlegger --verbose

clean:
	swift package clean
	rm -rf .build
