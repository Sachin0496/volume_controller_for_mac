# VolMixer build system.
#
# No Xcode on this machine, so SPM builds the binaries and make assembles the bundles.
# `make help` lists everything.

SHELL := /bin/bash
CONFIG ?= debug
BUILD_DIR := .build/$(CONFIG)
APP_NAME := VolMixer
APP_BUNDLE := build/$(APP_NAME).app
DRIVER_NAME := VolMixerDriver
DRIVER_BUNDLE := build/$(DRIVER_NAME).driver
HAL_DIR := /Library/Audio/Plug-Ins/HAL

# A stable signing identity matters more than it looks: the audio-capture permission is
# bound to the code signature, and an ad-hoc signature changes on every build, which
# would make macOS re-prompt after each rebuild. `make cert` creates a self-signed
# identity once; if it is missing we fall back to ad-hoc and say so.
CERT_NAME := VolMixer Local Signing
SIGN_ID := $(shell security find-identity -v -p codesigning 2>/dev/null | grep -F "$(CERT_NAME)" | head -1 | awk '{print $$2}')
CODESIGN_ID := $(if $(SIGN_ID),$(SIGN_ID),-)

SWIFT_FLAGS := $(if $(filter release,$(CONFIG)),-c release,)

.PHONY: help
help:
	@echo "VolMixer"
	@echo
	@echo "  make app               Build $(APP_NAME).app into build/"
	@echo "  make run               Build and launch the app"
	@echo "  make test              Run the unit test suite"
	@echo "  make check-ui          Render the panel to build/panel.png and check it"
	@echo "  make probe             Build volmix-probe (engine diagnostics)"
	@echo "  make cert              Create the stable self-signed signing identity"
	@echo "  make driver            Build the HAL audio driver"
	@echo "  make install-driver    Install the driver (asks for your admin password)"
	@echo "  make uninstall-driver  Remove the driver"
	@echo "  make clean             Remove build products"
	@echo
	@echo "  CONFIG=release make app   Optimized build"

# MARK: - App

.PHONY: app
app: $(APP_BUNDLE)
	@echo "Built $(APP_BUNDLE)"

.PHONY: $(APP_BUNDLE)
$(APP_BUNDLE): binaries
	@rm -rf "$(APP_BUNDLE)"
	@mkdir -p "$(APP_BUNDLE)/Contents/MacOS" "$(APP_BUNDLE)/Contents/Resources"
	@cp "$(BUILD_DIR)/$(APP_NAME)" "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)"
	@cp Resources/Info.plist "$(APP_BUNDLE)/Contents/Info.plist"
	@printf 'APPL????' > "$(APP_BUNDLE)/Contents/PkgInfo"
	@if [ "$(CODESIGN_ID)" = "-" ]; then \
		echo "warning: signing ad-hoc. Run 'make cert' so the audio permission survives rebuilds."; \
	fi
	@codesign --force --sign "$(CODESIGN_ID)" \
		--entitlements Resources/VolMixer.entitlements \
		--options runtime \
		--timestamp=none \
		"$(APP_BUNDLE)" 2>&1 | grep -v "replacing existing signature" || true

.PHONY: binaries
binaries:
	@swift build $(SWIFT_FLAGS) --product $(APP_NAME)

.PHONY: run
run: app
	@pkill -x $(APP_NAME) 2>/dev/null || true
	@open "$(APP_BUNDLE)"

# MARK: - Tests and diagnostics

.PHONY: test
test:
	@swift build $(SWIFT_FLAGS) --product VolMixTests
	@"$(BUILD_DIR)/VolMixTests"

# Renders the panel to a PNG and fails if the strip list has collapsed. Catches a class of
# bug unit tests cannot see: a view that draws nothing while the model reports data.
.PHONY: check-ui
check-ui: app
	@"$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)" --render-panel build/panel.png

.PHONY: probe
probe:
	@swift build $(SWIFT_FLAGS) --product volmix-probe
	@echo "Built $(BUILD_DIR)/volmix-probe"

# MARK: - Signing identity

.PHONY: cert
cert:
	@if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$(CERT_NAME)"; then \
		echo "Signing identity '$(CERT_NAME)' already exists."; \
	else \
		bash Scripts/make-signing-cert.sh "$(CERT_NAME)"; \
	fi

# MARK: - Driver

.PHONY: driver
driver:
	@bash Scripts/build-driver.sh "$(DRIVER_BUNDLE)" "$(CODESIGN_ID)"

.PHONY: install-driver
install-driver: driver
	@echo "Installing $(DRIVER_NAME).driver into $(HAL_DIR) (requires admin rights)"
	@sudo rm -rf "$(HAL_DIR)/$(DRIVER_NAME).driver"
	@sudo cp -R "$(DRIVER_BUNDLE)" "$(HAL_DIR)/"
	@sudo chown -R root:wheel "$(HAL_DIR)/$(DRIVER_NAME).driver"
	@echo "Restarting coreaudiod — audio will cut out for a second."
	@sudo killall coreaudiod
	@echo "Installed. Check with: $(BUILD_DIR)/volmix-probe driver-status"

.PHONY: uninstall-driver
uninstall-driver:
	@sudo rm -rf "$(HAL_DIR)/$(DRIVER_NAME).driver"
	@echo "Restarting coreaudiod — audio will cut out for a second."
	@sudo killall coreaudiod
	@echo "Removed."

# MARK: - Housekeeping

.PHONY: clean
clean:
	@rm -rf build .build
	@echo "Cleaned."
