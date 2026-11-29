SHELL := /bin/bash

# No built-in rules. Every target here is built by a script; the built-ins only
# add ways to go wrong, and one of them really did: GNU make ships a Pascal
# suffix rule (`%: %.p`) whose compiler variable $(PC) is undefined, meson names
# its private directories `d3d9.dll.p`, and the Wine stamp below takes
# `.../src/d3d9/d3d9.dll` as a prerequisite. Whenever that directory ended up
# newer than the DLL beside it, make "rebuilt" the DLL with an empty $(PC) and
# the whole build died on `make: pc: No such file or directory`.
MAKEFLAGS += --no-builtin-rules --no-builtin-variables
.SUFFIXES:

SCRIPTS_DIR := $(CURDIR)/scripts
WINE_SRC := $(CURDIR)/vendor/proton-wine
X86_DEPS_STAMP := $(CURDIR)/vendor/x86-deps/.built
WINE_STAMP := $(CURDIR)/vendor/.proton-installed
APP_PRODUCTS := $(HOME)/Library/Developer/Xcode/DerivedData/Whisky-*/Build/Products

# xcodebuild needs a full Xcode; `xcode-select -p` can point at a Command Line
# Tools install, where it refuses to run at all. Prefer the active dir when it
# works, fall back to Xcode.app -- via the environment, never `xcode-select -s`,
# which needs sudo and would change the machine globally. (lib/common.sh does
# the same for the Wine build, which needs it for a different reason: an x86_64
# xcrun cannot load a CLT libxcrun.)
DEVELOPER_DIR ?= $(shell xcodebuild -version >/dev/null 2>&1 && xcode-select -p || echo /Applications/Xcode.app/Contents/Developer)
export DEVELOPER_DIR

BUILD_JOBS ?= $(shell sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo 4)
XCODEBUILD := xcodebuild -project Whisky.xcodeproj -scheme Whisky -jobs $(BUILD_JOBS)
CODESIGN_OFF := CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO
SWIFTLINT ?= swiftlint

# proton, dxvk and mullion all install into the same Libraries/Wine tree, and
# install-app replaces a live /Applications/Whisky.app. None of that is safe to
# interleave, and none of it is the slow part -- the scripts parallelise inside.
.NOTPARALLEL:

.PHONY: all help llvm-mingw x86-deps llvm-x86 ffmpeg gstreamer kosmickrisp vulkan-validation proton proton-debug proton-asan clean-proton \
        dxvk mullion proxychains app app-asan app-tsan app-release install-app lint format lint-swiftlint test fuzz run submodule clean check-proton-src

all: app proton  ## Build everything (app + Proton)

help:  ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'

# === Pure LLVM 23 Windows PE toolchain ===

LLVM_MINGW_STAMP := $(CURDIR)/vendor/llvm-mingw23/.built

llvm-mingw: $(LLVM_MINGW_STAMP)  ## Build pure LLVM 23 Windows PE cross-toolchain (Clang 23 + LLD + compiler-rt + libc++) into vendor/llvm-mingw23

$(LLVM_MINGW_STAMP): $(SCRIPTS_DIR)/build-llvm-mingw.sh $(SCRIPTS_DIR)/lib/common.sh
	$(SCRIPTS_DIR)/build-llvm-mingw.sh

# === x86_64 libraries ===

x86-deps: $(X86_DEPS_STAMP)  ## Cross-build Wine's x86_64 libraries into vendor/x86-deps

llvm-x86:  ## Build LLVM 23 static libraries for Mullion's x86_64 Wine bridge
	$(SCRIPTS_DIR)/build-llvm-x86.sh

# The script pins every version, so a bump edits it -- hence the dependency.
# The stamp is the script's last act, so a run that died halfway is not taken
# for a finished one.
$(X86_DEPS_STAMP): $(SCRIPTS_DIR)/build-x86-deps.sh
	$(SCRIPTS_DIR)/build-x86-deps.sh

# === FFmpeg & GStreamer (winedmo + winegstreamer backends) ===

FFMPEG_STAMP := $(CURDIR)/vendor/ffmpeg-x86/lib/libavcodec.dylib

ffmpeg: $(FFMPEG_STAMP)  ## Build minimal x86_64 FFmpeg into vendor/ffmpeg-x86 (needed by gstreamer + proton)

$(FFMPEG_STAMP): $(SCRIPTS_DIR)/build-ffmpeg-x86.sh $(SCRIPTS_DIR)/lib/common.sh
	$(SCRIPTS_DIR)/build-ffmpeg-x86.sh

# Wine is configured --with-gstreamer and configure hard-errors without it, so
# this is a prerequisite of the Wine build rather than an optional extra.
GST_STAMP := $(CURDIR)/vendor/gstreamer-x86/lib/libgstreamer-1.0.dylib

gstreamer: $(GST_STAMP)  ## Build x86_64 GStreamer into vendor/gstreamer-x86 (needed by proton)

# The submodule's HEAD too, not just the scripts: after a `git submodule update
# --remote vendor/gstreamer` the stamp is still newer than both scripts, `make
# gstreamer` reports nothing to do, and `make proton` links the stale tree --
# the same "silently built the wrong thing" shape WINE_INPUTS exists to avoid.
# Both submodule layouts: `git submodule update --init` leaves vendor/gstreamer/.git
# as a gitlink FILE with HEAD under .git/modules, while a directly-cloned tree has
# a real .git directory. Checking only one silently expands to nothing on the other
# and the staleness this dependency prevents comes back, quietly. firstword so a
# checkout with neither (a vendored tarball) still builds.
GST_SRC_HEAD := $(firstword $(wildcard $(CURDIR)/vendor/gstreamer/.git/HEAD \
                                       $(CURDIR)/.git/modules/vendor/gstreamer/HEAD))

$(GST_STAMP): $(FFMPEG_STAMP) $(SCRIPTS_DIR)/build-gstreamer-x86.sh $(SCRIPTS_DIR)/lib/common.sh \
              $(wildcard $(CURDIR)/patches/gstreamer/*.patch) $(GST_SRC_HEAD)
	$(SCRIPTS_DIR)/build-gstreamer-x86.sh

# === KosmicKrisp (Vulkan-on-Metal driver for DXVK & Vulkan apps) ===

KK_STAMP := $(CURDIR)/vendor/kosmickrisp/libvulkan_kosmickrisp.dylib
MESA_SRC_HEAD := $(firstword $(wildcard $(CURDIR)/vendor/mesa/.git/HEAD \
                                        $(CURDIR)/.git/modules/vendor/mesa/HEAD))

kosmickrisp: $(KK_STAMP)  ## Build Mesa's x86_64 KosmicKrisp Vulkan-on-Metal driver into vendor/kosmickrisp

$(KK_STAMP): $(X86_DEPS_STAMP) $(SCRIPTS_DIR)/build-kosmickrisp-x86.sh $(SCRIPTS_DIR)/lib/common.sh \
             $(wildcard $(CURDIR)/patches/mesa/*.patch) $(MESA_SRC_HEAD)
	$(SCRIPTS_DIR)/build-kosmickrisp-x86.sh

VVL_STAMP := $(CURDIR)/vendor/vulkan-validation/.built

vulkan-validation: $(VVL_STAMP)  ## Build x86_64 Khronos Vulkan Validation Layers into vendor/vulkan-validation

$(VVL_STAMP): $(X86_DEPS_STAMP) $(SCRIPTS_DIR)/build-vulkan-validation-x86.sh $(SCRIPTS_DIR)/lib/common.sh
	$(SCRIPTS_DIR)/build-vulkan-validation-x86.sh

# === Proton (the shipped Wine backend) ===

proton: $(WINE_STAMP) mullion  ## Build Proton x86_64 with Mullion as the Direct3D backend

# build-proton-x86.sh does two jobs: it builds Wine, and it assembles what ships
# beside it -- DXVK and Mullion copied over Wine's builtins, and KosmicKrisp's
# ICD manifest copied to ~/.local/share/vulkan/icd.d. Each is an input, and a
# missing one leaves the stamp newer than everything make knows about, so
# `make proton` prints nothing and exits 0 having installed none of the change.
# That already happened once, after an edit to the script itself.
#
# $(wildcard) rather than plain paths: the script skips each component when its
# artifacts are absent, so their absence must not break the rule either.
WINE_INPUTS := $(SCRIPTS_DIR)/build-proton-x86.sh $(SCRIPTS_DIR)/lib/common.sh \
               $(wildcard $(CURDIR)/patches/proton-wine/*.patch) \
               $(wildcard $(CURDIR)/vendor/gstreamer-x86/lib/gstreamer-1.0/*.dylib) \
               $(wildcard $(CURDIR)/vendor/kosmickrisp/libvulkan_kosmickrisp.dylib) \
               $(wildcard $(CURDIR)/vendor/dxvk/build.w64/src/d3d9/d3d9.dll) \
               $(wildcard $(CURDIR)/vendor/dxvk/build.w64/src/d3d8/d3d8.dll) \
               $(SCRIPTS_DIR)/lib/mullion.sh

$(WINE_STAMP): $(LLVM_MINGW_STAMP) $(X86_DEPS_STAMP) $(FFMPEG_STAMP) $(GST_STAMP) $(WINE_INPUTS) | check-proton-src
	$(SCRIPTS_DIR)/build-proton-x86.sh
	@touch $@

# vendor/proton-wine is gitignored (laid down from a tarball, not a submodule), so
# guard the build with a clear message instead of make's cryptic "No rule to make
# target '.../configure'" when the source tree is absent on a fresh clone.
# configure.ac, not configure: Valve's tree does not ship a generated configure,
# and build-proton-x86.sh deletes and regenerates it on every run anyway.
check-proton-src:
	@test -f "$(WINE_SRC)/configure.ac" || { \
		echo "ERROR: Proton source missing at $(WINE_SRC)"; \
		echo "       It is gitignored (not a submodule). Lay down the proton-wine"; \
		echo "       source there first — see the base hash in scripts/build-proton-x86.sh."; \
		exit 1; }

proton-debug:  ## Reinstall Proton keeping PE debug info (for winedbg sessions)
	WHISKY_WINE_BUILD=debug $(SCRIPTS_DIR)/build-proton-x86.sh
	WHISKY_WINE_BUILD=debug $(SCRIPTS_DIR)/build-mullion.sh
	@touch $(WINE_STAMP)

proton-asan:  ## Reinstall Proton debug with arm64 wineserver ASan+UBSan and Wine UBSan trap mode
	WHISKY_WINE_BUILD=debug WHISKY_WINE_ASAN=1 WHISKY_WINE_UBSAN_TRAP=1 $(SCRIPTS_DIR)/build-proton-x86.sh
	WHISKY_WINE_BUILD=debug $(SCRIPTS_DIR)/build-mullion.sh
	@touch $(WINE_STAMP)

clean-proton:  ## Remove Proton build artifacts (keeps installed Wine)
	rm -rf $(WINE_SRC)/build
	rm -f $(WINE_STAMP)

# === DXVK (D3D9/D3D8 on KosmicKrisp) ===

dxvk: $(LLVM_MINGW_STAMP) proton  ## Build DXVK d3d9/d3d8 (win32 + win64) as Wine builtins
	$(SCRIPTS_DIR)/build-dxvk.sh

# === Mullion (D3D10/D3D11/D3D12/DXGI to Metal) ===

mullion: $(LLVM_MINGW_STAMP) $(WINE_STAMP)  ## Build and install Mullion as Wine's Direct3D backend
	$(SCRIPTS_DIR)/build-mullion.sh

proxychains:  ## Build x86_64 proxychains-ng into Libraries/ProxyChains (routes Steam through the system SOCKS proxy)
	$(SCRIPTS_DIR)/build-proxychains.sh

# === Whisky App ===

app: ## Build the Whisky macOS app (Debug) and install it over /Applications/Whisky.app
	$(XCODEBUILD) -configuration Debug build $(CODESIGN_OFF)
	@$(MAKE) --no-print-directory install-app CONFIG=Debug

app-asan: ## Build Whisky macOS app (Debug) with Xcode Address + Undefined Behavior Sanitizers
	$(XCODEBUILD) -configuration Debug -enableAddressSanitizer YES -enableUndefinedBehaviorSanitizer YES build $(CODESIGN_OFF)
	@$(MAKE) --no-print-directory install-app CONFIG=Debug

app-tsan: ## Build Whisky macOS app (Debug) with Xcode Thread Sanitizer
	$(XCODEBUILD) -configuration Debug -enableThreadSanitizer YES build $(CODESIGN_OFF)
	@$(MAKE) --no-print-directory install-app CONFIG=Debug

app-release: ## Build the Whisky app (Release) and install it over /Applications/Whisky.app
	$(XCODEBUILD) -configuration Release build $(CODESIGN_OFF)
	@$(MAKE) --no-print-directory install-app CONFIG=Release

# Replace the installed app with what we just built. Without this the build
# lands only in DerivedData while Dock/Spotlight keep launching whatever is in
# /Applications -- and a stale one is invisible: it runs, it opens bottles, it
# just carries different code. That cost a debugging session where two builds
# were compared against each other without either being identified, and the
# giveaway was a wineserver environment containing WINEMSYNC_NO_ANON_AUTOEVENT,
# a variable deleted from the tree weeks earlier.
install-app:
	@set -e; \
	built=$$(ls -dt $(APP_PRODUCTS)/$(CONFIG)/Whisky.app 2>/dev/null | head -1); \
	[ -n "$$built" ] || { echo "ERROR: no $(CONFIG) Whisky.app under $(APP_PRODUCTS)" >&2; exit 1; }; \
	if pgrep -f '/Applications/Whisky.app/Contents/MacOS/Whisky' >/dev/null; then \
		echo "=== Quitting the running Whisky before replacing it ==="; \
		osascript -e 'tell application "Whisky" to quit' >/dev/null 2>&1 || true; \
		for i in 1 2 3 4 5; do \
			pgrep -f '/Applications/Whisky.app/Contents/MacOS/Whisky' >/dev/null || break; \
			sleep 1; \
		done; \
	fi; \
	rm -rf /Applications/Whisky.app; \
	cp -R "$$built" /Applications/Whisky.app; \
	sha=$$(git rev-parse --short HEAD 2>/dev/null || echo unknown); \
	git diff --quiet HEAD --ignore-submodules=dirty 2>/dev/null || sha="$$sha-dirty"; \
	plist=/Applications/Whisky.app/Contents/Info.plist; \
	/usr/libexec/PlistBuddy -c "Add :WhiskyBuildSHA string $$sha" "$$plist" >/dev/null 2>&1 || \
		/usr/libexec/PlistBuddy -c "Set :WhiskyBuildSHA $$sha" "$$plist"; \
	stamp=$$(date -u +%Y-%m-%dT%H:%M:%SZ); \
	/usr/libexec/PlistBuddy -c "Add :WhiskyBuildDate string $$stamp" "$$plist" >/dev/null 2>&1 || \
		/usr/libexec/PlistBuddy -c "Set :WhiskyBuildDate $$stamp" "$$plist"; \
	digest=$$(cat $(CURDIR)/patches/proton-wine/*.patch 2>/dev/null | shasum -a 256 | cut -c1-16); \
	/usr/libexec/PlistBuddy -c "Add :WhiskyWinePatchDigest string $$digest" "$$plist" >/dev/null 2>&1 || \
		/usr/libexec/PlistBuddy -c "Set :WhiskyWinePatchDigest $$digest" "$$plist"; \
	echo "=== Installed $(CONFIG) build ($$sha, $$stamp) to /Applications/Whisky.app ==="

# Lint is deliberately NOT a build phase. It used to be one, and when SwiftLint
# crashed (sourcekitd fails to load under a Command Line Tools developer dir) it
# failed a build whose compile had succeeded -- taking install-app down with it.
# A static check should not be able to veto a working build.
# `lint` checks formatting; `lint-swiftlint` runs the strict checks used by CI.
lint:  ## Lint the Swift sources with swift-format (never runs during a build)
	@swift format lint --strict -r Whisky && echo "swift-format: clean"

format:  ## Reformat the Swift sources in place (swift-format)
	@swift format --in-place -r Whisky && echo "swift-format: reformatted"

lint-swiftlint:  ## Run the strict SwiftLint checks used by CI (SwiftLint 0.65.1)
	@$(SWIFTLINT) lint --strict

test:  ## Run Whisky automated regression suite (ASan + UBSan + LSan + TSan + RTSan + TySan + libFuzzer + Vulkan/Metal Validation)
	@$(CURDIR)/tests/run-all.sh

fuzz:  ## Run deeper libFuzzer pass (30s per target under ASan + UBSan + LSan)
	@$(CURDIR)/tests/fuzz/run-fuzz.sh 30 0


run: app  ## Build, install and run Whisky
	@open /Applications/Whisky.app

# === Submodule / clean ===

submodule:  ## Init/update git submodules
	git submodule update --init --recursive

clean: clean-proton  ## Remove Proton and Xcode build artifacts (not Direct3D providers/x86-deps)
	$(XCODEBUILD) clean 2>/dev/null || true
