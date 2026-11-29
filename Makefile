APP        := CamFX
CONFIG     ?= Release
DERIVED    := build
PRODUCT    := $(DERIVED)/Build/Products/$(CONFIG)/$(APP).app
# A fresh build number every build so macOS replaces the installed camera extension.
BUILD_NUM  := $(shell date +%s)

.PHONY: project build install run uninstall logs clean

project:
	xcodegen generate --quiet

build: project
	xcodebuild -project $(APP).xcodeproj -scheme $(APP) -configuration $(CONFIG) \
		-derivedDataPath $(DERIVED) -allowProvisioningUpdates \
		CURRENT_PROJECT_VERSION=$(BUILD_NUM) build | xcbeautify 2>/dev/null || \
	xcodebuild -project $(APP).xcodeproj -scheme $(APP) -configuration $(CONFIG) \
		-derivedDataPath $(DERIVED) -allowProvisioningUpdates \
		CURRENT_PROJECT_VERSION=$(BUILD_NUM) build -quiet

# System extensions can only be activated from an app in /Applications.
install: build
	-pkill -x $(APP)
	rm -rf /Applications/$(APP).app
	ditto "$(PRODUCT)" /Applications/$(APP).app
	open /Applications/$(APP).app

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
