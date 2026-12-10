APP      := build/Fanyi.app
DEST     := $(HOME)/Applications/Fanyi.app
SOURCES  := $(wildcard Sources/*.swift)

.PHONY: build install run clean sidecar

build: $(APP)/Contents/MacOS/Fanyi sidecar
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	rsync -a --delete defaults/ $(APP)/Contents/Resources/defaults/
	rsync -a --delete sidecar/ $(APP)/Contents/Resources/sidecar/
	# Designated requirement = bundle id (not the cdhash), so the Accessibility grant survives rebuilds.
	codesign --force --deep --sign - --identifier dev.markcui.fanyi \
		--requirements '=designated => identifier "dev.markcui.fanyi"' $(APP)

$(APP)/Contents/MacOS/Fanyi: $(SOURCES)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	swiftc -O -swift-version 5 -target arm64-apple-macos14 $(SOURCES) -o $@

# --omit=optional: skip the SDK's bundled 400MB claude binary; we use your installed `claude`.
sidecar/node_modules: sidecar/package.json
	cd sidecar && npm install --omit=optional --no-audit --no-fund
	touch $@

sidecar: sidecar/node_modules

install: build
	-pkill -x Fanyi
	mkdir -p $(HOME)/Applications
	rsync -a --delete $(APP)/ $(DEST)/
	open $(DEST)

run: build
	-pkill -x Fanyi
	open $(APP)

clean:
	rm -rf build
