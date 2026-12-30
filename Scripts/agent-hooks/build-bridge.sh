#!/bin/bash
set -euo pipefail

scratch="$DERIVED_FILE_DIR/agent-bridge"
output="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/AgentBridge"
mkdir -p "$scratch" "$(dirname "$output")"
binaries=()
for arch in $ARCHS; do
  binary="$scratch/AgentBridge-$arch"
  xcrun swiftc -O -swift-version 5 \
    -target "$arch-apple-macosx${MACOSX_DEPLOYMENT_TARGET}" \
    -sdk "$SDKROOT" -module-cache-path "$scratch/module-cache-$arch" \
    "$SRCROOT/boringNotch/AgentActivityState.swift" \
    "$SRCROOT/boringNotch/AgentHookSupport.swift" \
    "$SRCROOT/Scripts/agent-hooks/AgentBridge.swift" -o "$binary"
  binaries+=("$binary")
done
if [ "${#binaries[@]}" -eq 1 ]; then
  cp "${binaries[0]}" "$output"
else
  xcrun lipo -create "${binaries[@]}" -output "$output"
fi
chmod 755 "$output"
# Nested executable must be signed before Xcode seals the enclosing app.
if [ "${CODE_SIGNING_ALLOWED:-YES}" != NO ]; then
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$output"
fi
