APP        := CamFX
CONFIG     ?= Release
DERIVED    := build
PRODUCT    := $(DERIVED)/Build/Products/$(CONFIG)/$(APP).app
# Build number derived from the camera extension's sources: it only changes when
# the extension changes, so macOS only replaces the (running) extension when needed.
# Replacing a running camera extension is flaky on recent macOS — if the camera
# disappears after an update, run `make force-install` (or reboot).
BUILD_NUM  ?= $(shell cat Extension/Sources/*.swift Shared/*.swift project.yml Config/CamFX.xcconfig $(wildcard Config/Local.xcconfig) | shasum | cut -c1-7 | xargs -I{} printf '%d' 0x{})

.PHONY: project build install force-install run uninstall logs clean

project:
	xcodegen generate --quiet

build: project
	xcodebuild -project $(APP).xcodeproj -scheme $(APP) -configuration $(CONFIG) \
		-derivedDataPath $(DERIVED) -destination "platform=macOS,arch=arm64" \
		-allowProvisioningUpdates -allowProvisioningDeviceRegistration \
		CURRENT_PROJECT_VERSION=$(BUILD_NUM) build -quiet

# System extensions can only be activated from an app in /Applications.
install: build
	-pkill -x $(APP)
	@sleep 1
	rm -rf /Applications/$(APP).app
	ditto "$(PRODUCT)" /Applications/$(APP).app
	open /Applications/$(APP).app

# Forces a new extension version, e.g. to recover when an update left the camera missing.
force-install:
	$(MAKE) install BUILD_NUM=$(shell date +%s)

run:
	open /Applications/$(APP).app

uninstall:
	-pkill -x $(APP)
	@echo "Use the menu 'Virtual Camera → Uninstall' first to remove the extension, then:"
	rm -rf /Applications/$(APP).app

logs:
	log stream --level info --predicate 'subsystem BEGINSWITH "camfx"'

clean:
	rm -rf $(DERIVED) $(APP).xcodeproj
