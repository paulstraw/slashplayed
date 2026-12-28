#!/bin/bash
# IOKit for linking against on tvOS: the framework is on every Apple TV, at the path iOS has it, but the
# tvOS SDK leaves it out. The JIT helper, the IOKit shim, and the shims' export manifest need it, so this
# makes a framework to link against out of the iOS SDK's: its headers (copied) and its .tbd (a list of
# names, no code) with the platform changed. Prints the directory to pass as -F.
#   scripts/tvos-iokit.sh        (scripts/platform.sh's SP_FRAMEWORKS, for tvos)
# Output: work/tvos-sdk/IOKit.framework (gitignored; Apple's SDK files, never committed), made again when
# the Xcode's iOS SDK is another one. A symbol iOS has and tvOS doesn't would link and then fail at load:
# not checked on an Apple TV yet.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$PWD/work/tvos-sdk
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
VERSION=$(xcrun --sdk iphoneos --show-sdk-build-version)
SRC=$SDK/System/Library/Frameworks/IOKit.framework
[ -f "$SRC/IOKit.tbd" ] || { echo "tvos-iokit: no $SRC/IOKit.tbd (did the iOS SDK drop it?)" >&2; exit 1; }
if [ "$(cat "$OUT/version" 2>/dev/null)" != "$VERSION" ]; then
  # Made beside and moved in, so two builds at once never see half of one.
  mkdir -p "$PWD/work"
  TMP=$(mktemp -d "$PWD/work/tvos-sdk.XXXXXX")
  mkdir -p "$TMP/IOKit.framework"
  cp -RL "$SRC/Headers" "$TMP/IOKit.framework/Headers"
  # The iOS list names arm64e alone; the device app is arm64.
  sed -E -e 's/arm64e\.x1-ios/arm64-tvos/g' -e 's/arm64e-ios/arm64e-tvos/g' "$SRC/IOKit.tbd" > "$TMP/IOKit.framework/IOKit.tbd"
  grep -q 'arm64-tvos' "$TMP/IOKit.framework/IOKit.tbd" ||
    { rm -rf "$TMP"; echo "tvos-iokit: the iOS SDK's IOKit.tbd names no target this knows (its first lines have changed)" >&2; exit 1; }
  echo "$VERSION" > "$TMP/version"
  rm -rf "$OUT" && mv "$TMP" "$OUT" 2>/dev/null || rm -rf "$TMP"
fi
echo "$OUT"
