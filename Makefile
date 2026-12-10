APP      := build/Fanyi.app
DEST     := $(HOME)/Applications/Fanyi.app
BINDIR   := $(HOME)/.local/bin
SHARED   := $(wildcard Sources/Shared/*.swift)
APP_SRC  := $(wildcard Sources/App/*.swift) $(SHARED)
CLI_SRC  := $(wildcard Sources/CLI/*.swift) $(SHARED)
SWIFTC   := swiftc -O -swift-version 5 -target arm64-apple-macos14

.PHONY: build install run clean sidecar

build: $(APP)/Contents/MacOS/Fanyi $(APP)/Contents/Helpers/fanyi sidecar
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	rsync -a --delete defaults/ $(APP)/Contents/Resources/defaults/
	rsync -a --delete sidecar/ $(APP)/Contents/Resources/sidecar/
	codesign --force --sign - --identifier dev.markcui.fanyi.cli $(APP)/Contents/Helpers/fanyi
	# Designated requirement = bundle id (not the cdhash), so the Accessibility grant survives rebuilds.
	codesign --force --sign - --identifier dev.markcui.fanyi \
		--requirements '=designated => identifier "dev.markcui.fanyi"' $(APP)

$(APP)/Contents/MacOS/Fanyi: $(APP_SRC)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	$(SWIFTC) $(APP_SRC) -o $@

# The CLI lives in the bundle (like rex); `make install` links it into $(BINDIR).
$(APP)/Contents/Helpers/fanyi: $(CLI_SRC)
	mkdir -p $(APP)/Contents/Helpers
	$(SWIFTC) $(CLI_SRC) -o $@

# --omit=optional: skip the SDK's bundled 400MB claude binary; we use your installed `claude`.
sidecar/node_modules: sidecar/package.json
	cd sidecar && npm install --omit=optional --no-audit --no-fund
	touch $@

sidecar: sidecar/node_modules

install: build
	-pkill -x Fanyi
	mkdir -p $(HOME)/Applications $(BINDIR)
	rsync -a --delete $(APP)/ $(DEST)/
	ln -sf $(DEST)/Contents/Helpers/fanyi $(BINDIR)/fanyi
	open $(DEST)

run: build
	-pkill -x Fanyi
	open $(APP)

clean:
	rm -rf build
