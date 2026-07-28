#!/bin/bash
# Build the VolMixer HAL plugin bundle.
#
# A .driver is an ordinary CFPlugIn bundle: a dylib-style binary plus an Info.plist that
# maps the AudioServerPlugIn type UUID to our factory function. No Xcode target needed —
# clang and mkdir are enough.

set -euo pipefail

BUNDLE="${1:-build/VolMixerDriver.driver}"
CODESIGN_ID="${2:--}"
SRC_DIR="Driver"
NAME="VolMixerDriver"

echo "Building $NAME.driver"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"

clang++ \
	-std=c++17 \
	-arch arm64 \
	-mmacosx-version-min=13.0 \
	-O2 \
	-fPIC \
	-Wall -Wextra -Wno-unused-parameter \
	-bundle \
	-framework CoreFoundation \
	-framework CoreAudio \
	-o "$BUNDLE/Contents/MacOS/$NAME" \
	"$SRC_DIR/VolMixerDriver.cpp"

cp "$SRC_DIR/Info.plist" "$BUNDLE/Contents/Info.plist"

# coreaudiod refuses to load an unsigned plugin on Apple silicon. Ad-hoc is accepted for
# locally built plugins; a stable identity is still better (see `make cert`).
codesign --force --sign "$CODESIGN_ID" --timestamp=none "$BUNDLE" 2>&1 \
	| grep -v "replacing existing signature" || true

echo "Built $BUNDLE"
