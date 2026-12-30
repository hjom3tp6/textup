APP      := build/TextUp.app
DEST     := $(HOME)/Applications/TextUp.app
BINDIR   := $(HOME)/.local/bin
SHARED   := $(wildcard Sources/Shared/*.swift)
APP_SRC  := $(wildcard Sources/App/*.swift) $(SHARED)
CLI_SRC  := $(wildcard Sources/CLI/*.swift) $(SHARED)
SWIFTC   := swiftc -O -swift-version 5 -target arm64-apple-macos14

.PHONY: build install run clean sidecar

build: $(APP)/Contents/MacOS/TextUp $(APP)/Contents/Helpers/textup sidecar
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	rsync -a --delete defaults/ $(APP)/Contents/Resources/defaults/
	rsync -a --delete sidecar/ $(APP)/Contents/Resources/sidecar/
	codesign --force --sign - --identifier dev.markcui.textup.cli $(APP)/Contents/Helpers/textup
	# Designated requirement = bundle id (not the cdhash), so the Accessibility grant survives rebuilds.
	codesign --force --sign - --identifier dev.markcui.textup \
		--requirements '=designated => identifier "dev.markcui.textup"' $(APP)

$(APP)/Contents/MacOS/TextUp: $(APP_SRC)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	$(SWIFTC) $(APP_SRC) -o $@

# The CLI lives in the bundle (like rex); `make install` links it into $(BINDIR).
$(APP)/Contents/Helpers/textup: $(CLI_SRC)
	mkdir -p $(APP)/Contents/Helpers
	$(SWIFTC) $(CLI_SRC) -o $@

# --omit=optional: skip the SDK's bundled 400MB claude binary; we use your installed `claude`.
sidecar/node_modules: sidecar/package.json
	cd sidecar && npm install --omit=optional --no-audit --no-fund
	touch $@

sidecar: sidecar/node_modules

install: build
	-pkill -x TextUp
	mkdir -p $(HOME)/Applications $(BINDIR)
	rsync -a --delete $(APP)/ $(DEST)/
	ln -sf $(DEST)/Contents/Helpers/textup $(BINDIR)/textup
	open $(DEST)

run: build
	-pkill -x TextUp
	open $(APP)

clean:
	rm -rf build
