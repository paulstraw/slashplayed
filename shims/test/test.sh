#!/bin/bash
# Host checks for the iOS file heap and Metal hooks. No game files or device required.
set -euo pipefail
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

for test in fileheap archive-reserve large-queue-reserve tact-reserve; do
  # The quota fixtures include the allocator with a simulated free-space reading.
  sources=("$test.c")
  if [[ $test == fileheap ]]; then sources+=(../system/spfileheap.c); fi
  xcrun clang -O1 -Wall -Wextra -Werror -fsanitize=undefined -fno-sanitize-recover=all \
    "${sources[@]}" -o "$out/$test"
done
"$out/fileheap"
for mode in base expanded low-space; do "$out/archive-reserve" "$mode"; done
for mode in shared isolate legacy; do "$out/large-queue-reserve" "$mode"; done
# Both sides of each free-space boundary, in MiB.
for cap in 2784 2624 2112 2048; do
  "$out/tact-reserve" "$((2048 + cap))" "$cap"
done
"$out/tact-reserve" 4831 2624
"$out/tact-reserve" 4671 2112
"$out/tact-reserve" 4159 2048
"$out/tact-reserve" 4095 0

for test in ownership mip-copy; do
  xcrun clang -fobjc-arc -O1 -framework Foundation -framework Metal "$test.m" -o "$out/$test"
done
"$out/ownership"
# Hosted macOS runners may have no Metal device.
export MTL_DEBUG_LAYER=1
"$out/mip-copy" || { status=$?; [[ $status == 77 ]] && exit 0; exit "$status"; }
SP_TEST_UNRETAINED_BLITS=1 "$out/mip-copy"
