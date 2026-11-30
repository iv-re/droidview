# Usage: make help
APP_NAME  := DroidView
BUILD_DIR := build
APP       := $(BUILD_DIR)/$(APP_NAME).app
INSTALLED := /Applications/$(APP_NAME).app

.PHONY: help build install uninstall dmg clean

help:
	@echo "make build      build a universal Release app into $(BUILD_DIR)/"
	@echo "make install    build, then replace $(INSTALLED) and launch it"
	@echo "make uninstall  quit the app and remove it from /Applications"
	@echo "make dmg        build and package $(APP_NAME)-<version>.dmg"
	@echo "make clean      remove build output"

# Universal (Apple Silicon + Intel) binary wrapped into an ad-hoc signed bundle.
build:
	swift build -c release --arch arm64 --arch x86_64
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp .build/apple/Products/Release/$(APP_NAME) "$(APP)/Contents/MacOS/"
	cp Resources/Info.plist "$(APP)/Contents/"
	cp Resources/AppIcon.icns "$(APP)/Contents/Resources/"
	codesign --force --sign - "$(APP)"

install: build
	-pkill -x $(APP_NAME)
	@sleep 1
	rm -rf "$(INSTALLED)"
	cp -R "$(APP)" "$(INSTALLED)"
	open "$(INSTALLED)"

uninstall:
	-pkill -x $(APP_NAME)
	rm -rf "$(INSTALLED)"

dmg: build
	@version=$$(plutil -extract CFBundleShortVersionString raw "$(APP)/Contents/Info.plist"); \
	stage=$$(mktemp -d); \
	cp -R "$(APP)" "$$stage/"; \
	ln -s /Applications "$$stage/Applications"; \
	rm -f "$(BUILD_DIR)/$(APP_NAME)-$$version.dmg"; \
	hdiutil create -volname "$(APP_NAME)" -srcfolder "$$stage" -ov -format UDZO "$(BUILD_DIR)/$(APP_NAME)-$$version.dmg"; \
	rm -rf "$$stage"; \
	echo "Created $(BUILD_DIR)/$(APP_NAME)-$$version.dmg"

clean:
	rm -rf $(BUILD_DIR) .build
