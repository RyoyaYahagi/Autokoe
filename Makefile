# Define a directory for dependencies in the user's home folder
DEPS_DIR := $(HOME)/Autokoe-Dependencies
LOCAL_DERIVED_DATA := $(CURDIR)/.local-build
LOCAL_CODESIGN_IDENTITY ?= Apple Development
APP_OUTPUT_DIR ?= $(HOME)/Downloads
RUN_APP_NAME ?= Autokoe

.PHONY: all clean setup build local check healthcheck help dev run personal-dmg package-dmg test test-offline test-python

# Default target
all: check build

# Development workflow
dev: RUN_APP_NAME = Autokoe Dev
dev: build run

# Prerequisites
check:
	@echo "Checking prerequisites..."
	@command -v git >/dev/null 2>&1 || { echo "git is not installed"; exit 1; }
	@command -v xcodebuild >/dev/null 2>&1 || { echo "xcodebuild is not installed (need Xcode)"; exit 1; }
	@command -v swift >/dev/null 2>&1 || { echo "swift is not installed"; exit 1; }
	@command -v python3 >/dev/null 2>&1 || { echo "python3 is not installed"; exit 1; }
	@echo "Prerequisites OK"

healthcheck: check

# Build process
.PHONY: local-haas-runtime
local-haas-runtime:
	python3 scripts/prepare-local-haas-runtime.py

setup: local-haas-runtime

build: setup
	xcodebuild -project VoiceInk.xcodeproj -scheme Autokoe -configuration Debug CODE_SIGN_IDENTITY="" \
		-skipPackagePluginValidation \
		-skipMacroValidation \
		build

# Build locally with automatic Apple Development signing.
local: check setup
	@echo "Building Autokoe for local use with automatic Apple Development signing..."
	@rm -rf "$(LOCAL_DERIVED_DATA)"
	@SIGNING_IDENTITY="$(LOCAL_CODESIGN_IDENTITY)"; \
	if [ -z "$$SIGNING_IDENTITY" ]; then SIGNING_IDENTITY="Apple Development"; fi; \
	xcodebuild -project VoiceInk.xcodeproj -scheme Autokoe -configuration Release \
		-derivedDataPath "$(LOCAL_DERIVED_DATA)" \
		-xcconfig LocalBuild.xcconfig \
		CODE_SIGN_IDENTITY="$$SIGNING_IDENTITY" \
		CODE_SIGNING_REQUIRED=YES \
		CODE_SIGNING_ALLOWED=YES \
		-allowProvisioningUpdates \
		SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) LOCAL_BUILD' \
		-skipPackagePluginValidation \
		-skipMacroValidation \
		build
	@APP_PATH="$(LOCAL_DERIVED_DATA)/Build/Products/Release/Autokoe.app" && \
	if [ -d "$$APP_PATH" ]; then \
		DESTINATION="$(APP_OUTPUT_DIR)/Autokoe.app"; \
		echo "Copying Autokoe.app to $$DESTINATION..."; \
		mkdir -p "$(APP_OUTPUT_DIR)"; \
		rm -rf "$$DESTINATION"; \
		ditto "$$APP_PATH" "$$DESTINATION"; \
		xattr -cr "$$DESTINATION"; \
		echo ""; \
		echo "Build complete! App saved to: $$DESTINATION"; \
		echo ""; \
		echo "Limitations of local builds:"; \
		echo "  - No automatic updates (pull new code and rebuild to update)"; \
	else \
		echo "Error: Could not find built Autokoe.app at $$APP_PATH"; \
		exit 1; \
	fi

# Package an existing app into a DMG (no build, no signing).
package-dmg:
	@./scripts/package-dmg.sh "$(APP_OUTPUT_DIR)/Autokoe.app"

# Build, Developer ID sign, notarize, and package a DMG for personal use.
personal-dmg:
	@./scripts/build-personal-dmg.sh

# Run application
run:
	@if [ -d "$$HOME/Downloads/$(RUN_APP_NAME).app" ]; then \
		echo "Opening ~/Downloads/$(RUN_APP_NAME).app..."; \
		open "$$HOME/Downloads/$(RUN_APP_NAME).app"; \
	else \
		echo "Looking for $(RUN_APP_NAME).app in DerivedData..."; \
		APP_PATH=$$(find "$$HOME/Library/Developer/Xcode/DerivedData" -name "$(RUN_APP_NAME).app" -type d | head -1) && \
		if [ -n "$$APP_PATH" ]; then \
			echo "Found app at: $$APP_PATH"; \
			open "$$APP_PATH"; \
		else \
			echo "$(RUN_APP_NAME).app not found. Build it with 'make local' or use 'make dev' for the development app."; \
			exit 1; \
		fi; \
	fi

# Offline test suites (UI/Accessibility and real-model smoke tests remain opt-in scripts)
OFFLINE_SWIFT_TESTS := \
	Tests/run-auto-learn-app-health-tests.sh \
	Tests/run-auto-learn-correction-diff-tests.sh \
	Tests/run-auto-learn-paste-optimization-tests.sh \
	Tests/run-auto-learn-retained-draft-tests.sh \
	Tests/run-auto-learn-storage-tests.sh \
	Tests/run-auto-learn-toast-selection-tests.sh \
	Tests/run-auto-learn-web-focus-tests.sh \
	Tests/run-local-haas-defaults-tests.sh \
	Tests/run-local-haas-runtime-tests.sh \
	Tests/run-output-filter-tests.sh \
	Tests/run-recording-speech-gate-tests.sh \
	Tests/run-reliability-tests.sh \
	Tests/run-screen-context-tests.sh

test-python:
	python3 -m unittest discover -s Tests -p 'test_*.py' -v

test-offline: test-python
	@set -eu; \
	for script in $(OFFLINE_SWIFT_TESTS); do \
		echo "==> $$script"; \
		bash "$$script"; \
	done

test: test-offline

# Cleanup
clean:
	@echo "Cleaning build artifacts..."
	@rm -rf $(DEPS_DIR)
	@echo "Clean complete"

# Help
help:
	@echo "Available targets:"
	@echo "  check/healthcheck  Check if required CLI tools are installed"
	@echo "  setup              Prepare local HaaS runtime dependencies"
	@echo "  build              Build the Autokoe Xcode project"
	@echo "  local              Build locally with automatic Apple Development signing"
	@echo "    LOCAL_CODESIGN_IDENTITY=<SHA or name> selects a signing identity"
	@echo "    APP_OUTPUT_DIR=<directory> selects where the built app is copied"
	@echo "  run                Launch the built Autokoe app"
	@echo "  dev                Build and run the app (for development)"
	@echo "  package-dmg        Package an existing Autokoe.app into a DMG"
	@echo "  personal-dmg       Build, Developer ID sign, notarize, and package a DMG"
	@echo "  all                Run full build process (default)"
	@echo "  test               Run offline Python and Swift test suites (alias for test-offline)"
	@echo "  test-offline       Run offline Python and Swift unit tests"
	@echo "  test-python        Run offline Python unit tests (Linux/macOS)"
	@echo "  clean              Remove build artifacts"
	@echo "  help               Show this help message"
