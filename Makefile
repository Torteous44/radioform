# Radioform Development Makefile
# Shortcuts for building, testing, and running Radioform

.PHONY: help clean build run dev reset bundle install-deps test sign verify release test-release quick rebuild dmg full-release changelog update-version check-host-headers

# Default target - show help
help:
	@echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
	@echo "  Radioform Development Commands"
	@echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
	@echo ""
	@echo "  Development:"
	@echo "    make dev          - Start from scratch (reset + build + run with onboarding)"
	@echo "    make run          - Run app without onboarding (keeps existing state)"
	@echo "    make reset        - Reset onboarding + uninstall driver"
	@echo ""
	@echo "  Building:"
	@echo "    make build        - Build all components (DSP, driver, host, app) + bundle"
	@echo "    make bundle       - Create .app bundle in dist/"
	@echo "    make clean        - Clean all build artifacts"
	@echo "    make rebuild      - Full clean + rebuild"
	@echo "    make update-version - Update all component versions from latest merged tag"
	@echo ""
	@echo "  Testing:"
	@echo "    make test         - Run all test suites (DSP, driver, host, app)"
	@echo ""
	@echo "  Release (Code Signing):"
	@echo "    make release      - Build, sign, and verify for distribution"
	@echo "    make sign         - Code sign the .app bundle"
	@echo "    make verify       - Verify all code signatures"
	@echo "    make test-release - Test the signed release build"
	@echo ""
	@echo "  Distribution:"
	@echo "    make dmg          - Create DMG with drag-to-Applications layout"
	@echo "    make full-release - Local pipeline: build, sign, verify, notarize (if creds), DMG"
	@echo "                        Official releases are built by .github/workflows/release.yml on v* tags"
	@echo ""
	@echo "  Other:"
	@echo "    make install-deps - Install build dependencies"
	@echo "    make changelog    - Update CHANGELOG.md (optional: VERSION=vX.Y.Z)"
	@echo ""
	@echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# Start from scratch - full developer workflow with onboarding
dev: reset build bundle
	@echo ""
	@echo "Starting Radioform with onboarding..."
	@echo ""
	@open dist/Radioform.app

# Run app normally without resetting onboarding
run:
	@echo "Starting Radioform..."
	@if [ -d "dist/Radioform.app" ]; then \
		open dist/Radioform.app; \
	else \
		echo "❌ App bundle not found. Run 'make bundle' first."; \
		exit 1; \
	fi

# Update version from git tags
update-version:
	@echo "Updating version from git tags..."
	@./tools/update_versions.sh
	@echo "✓ Version updated"

# SwiftPM incremental builds do not notice changes to C headers reached through
# symlinks (packages/host/Sources/CRadioform*/include -> packages/{driver,dsp}/include).
# Clear the host build cache when headers changed since the last build/test.
check-host-headers:
	@if [ -d packages/host/.build ] && [ ! -f packages/host/.build/.header-stamp ]; then \
		echo "Host SwiftPM build cache has no header stamp; clearing..."; \
		rm -rf packages/host/.build; \
	elif [ -d packages/host/.build ] && [ -n "$$(find packages/driver/include packages/dsp/include -type f -newer packages/host/.build/.header-stamp 2>/dev/null | head -n 1)" ]; then \
		echo "C headers changed (symlinked into host); clearing host SwiftPM build cache..."; \
		rm -rf packages/host/.build; \
	fi

# Build all components (also creates the .app bundle via build_release.sh)
build: check-host-headers
	@echo "Building all components..."
	@./tools/build_release.sh
	@touch packages/host/.build/.header-stamp

# Create .app bundle
bundle:
	@echo "Creating .app bundle..."
	@./tools/create_app_bundle.sh

# Clean all build artifacts
clean:
	@echo "Cleaning build artifacts..."
	@rm -rf packages/dsp/build packages/dsp/build-*
	@rm -rf packages/driver/build
	@rm -rf packages/driver/tests/build packages/driver/tests/build-*
	@rm -rf packages/host/.build
	@rm -rf apps/mac/RadioformApp/.build
	@rm -rf dist
	@echo "✓ Clean complete"

# Reset onboarding and uninstall driver (for testing onboarding flow)
reset:
	@echo "Resetting Radioform for fresh start..."
	@pkill -f "RadioformApp|RadioformHost" 2>/dev/null || true
	@./tools/uninstall_driver.sh || echo "No driver to uninstall (this is fine)"
	@defaults delete com.radioform.menubar hasCompletedOnboarding 2>/dev/null || true
	@defaults delete com.radioform.menubar onboardingVersion 2>/dev/null || true
	@defaults delete com.radioform.menubar driverInstallDate 2>/dev/null || true
	@sleep 2
	@echo "✓ Reset complete - next launch will show onboarding"

# Install build dependencies
install-deps:
	@echo "Checking build dependencies..."
	@which cmake > /dev/null || (echo "❌ CMake not found. Install with: brew install cmake" && exit 1)
	@which swift > /dev/null || (echo "❌ Swift not found. Install Xcode." && exit 1)
	@echo "✓ All dependencies installed"

# Run all test suites (fail fast)
test: check-host-headers
	@echo "==> DSP tests"
	@cmake -S packages/dsp -B packages/dsp/build -DCMAKE_BUILD_TYPE=Release
	@cmake --build packages/dsp/build -j
	@ctest --test-dir packages/dsp/build --output-on-failure
	@echo "==> Driver/ring/resampler tests"
	@if [ ! -f packages/driver/tests/CMakeLists.txt ]; then \
		echo "ERROR: packages/driver/tests/CMakeLists.txt not found" >&2; \
		exit 1; \
	fi
	@cmake -S packages/driver/tests -B packages/driver/tests/build -DCMAKE_BUILD_TYPE=Release
	@cmake --build packages/driver/tests/build -j
	@ctest --test-dir packages/driver/tests/build --output-on-failure
	@echo "==> Host tests"
	@cd packages/host && swift test
	@touch packages/host/.build/.header-stamp
	@echo "==> App tests"
	@cd apps/mac/RadioformApp && swift test
	@echo "✓ All test suites passed"

# Quick rebuild (for when you only changed Swift code)
quick: check-host-headers
	@echo "Quick rebuild (Swift only, universal)..."
	@cd apps/mac/RadioformApp && swift build -c release --triple arm64-apple-macosx && swift build -c release --triple x86_64-apple-macosx && mkdir -p .build/universal/release && lipo -create -output .build/universal/release/RadioformApp .build/arm64-apple-macosx/release/RadioformApp .build/x86_64-apple-macosx/release/RadioformApp
	@cd packages/host && swift build -c release --triple arm64-apple-macosx && swift build -c release --triple x86_64-apple-macosx && mkdir -p .build/universal/release && lipo -create -output .build/universal/release/RadioformHost .build/arm64-apple-macosx/release/RadioformHost .build/x86_64-apple-macosx/release/RadioformHost && touch .build/.header-stamp
	@./tools/create_app_bundle.sh
	@echo "✓ Quick rebuild complete (universal)"

# Full clean + rebuild
rebuild: clean build bundle
	@echo "✓ Full rebuild complete"

# Code signing targets
sign:
	@echo "Code signing Radioform.app..."
	@./tools/codesign.sh

verify:
	@echo "Verifying signatures..."
	@./tools/verify_signatures.sh

# Build and sign (for release). build_release.sh creates the bundle once.
release: build sign verify
	@echo ""
	@echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
	@echo "     Release Build Complete!"
	@echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
	@echo ""
	@echo "Signed app: dist/Radioform.app"
	@echo ""
	@echo "Next steps:"
	@echo "  • Test: make test-release"
	@echo "  • Notarize: ./tools/notarize.sh dist/Radioform.app"
	@echo "  • Package DMG: ./tools/create_dmg.sh"
	@echo "  • Official release: push a v* tag (.github/workflows/release.yml)"
	@echo ""

# Test the signed release build
test-release:
	@echo " Testing signed release build..."
	@open dist/Radioform.app

# Create DMG for distribution
dmg:
	@echo "Creating DMG..."
	@./tools/create_dmg.sh

# Full local release pipeline (build + bundle once + sign + verify + notarize if creds + DMG)
full-release: build sign verify
	@echo ""
	@echo "Notarizing app (if credentials are configured)..."
	@if [ -n "$${APPLE_ID:-}" ] && [ -n "$${APPLE_ID_PASSWORD:-}" ] && [ -n "$${APPLE_TEAM_ID:-}" ]; then \
		./tools/notarize.sh dist/Radioform.app; \
	else \
		echo "SKIP: notarization credentials not set (APPLE_ID, APPLE_ID_PASSWORD, APPLE_TEAM_ID)"; \
	fi
	@./tools/create_dmg.sh
	@if [ -n "$${APPLE_ID:-}" ] && [ -n "$${APPLE_ID_PASSWORD:-}" ] && [ -n "$${APPLE_TEAM_ID:-}" ]; then \
		IDENTITY="$${APPLE_DEVELOPER_ID:-$$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $$2; exit}')}"; \
		if [ -z "$$IDENTITY" ]; then echo "ERROR: No Developer ID Application identity found for DMG signing" >&2; exit 1; fi; \
		codesign --force --timestamp --sign "$$IDENTITY" dist/Radioform.dmg; \
		./tools/notarize.sh dist/Radioform.dmg; \
	else \
		echo "SKIP: DMG signing/notarization (credentials not set)"; \
	fi
	@echo ""
	@echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
	@echo "  Full Release Build Complete!"
	@echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
	@echo ""
	@ls -lh dist/*.dmg
	@echo ""
	@echo "Official signed/notarized releases are published by .github/workflows/release.yml on v* tags."

# Update changelog
changelog:
	@echo "Updating CHANGELOG.md..."
	@./tools/generate_changelog.sh $(if $(VERSION),--tag '$(VERSION)',)
	@echo "✓ CHANGELOG.md updated"
