#!/bin/bash
# Checks the native libraries in an AAR for 16 KB page-size support.
#
# 1. The check: every PT_LOAD segment of each .so must be aligned to at least 16 KB
#    (0x4000), as Google Play requires for 64-bit ABIs (llvm-readelf -l).
# 2. A demonstration, not a check: the libraries are put, uncompressed, into a test
#    APK-style zip under lib/<abi>/, aligned with `zipalign -P 16 4`, and that same zip is
#    verified with `zipalign -c -P 16 -v 4`. zipalign aligns the zip entries itself, so this
#    passes for any .so; it only shows the libraries can be stored 16 KB-aligned. An AAR is
#    not installed as-is: run `zipalign -c -P 16 -v 4` on the app's own APK.
#
# Usage: check-16k.sh <aar> <webrtc-src-dir> <report>
# Exit status: non-zero if a 64-bit library is not 16 KB aligned (or zipalign errors).
set -euo pipefail

AAR="$1"
SRC="$2"
REPORT="$3"

find_tool() { # $1 = name, rest = search roots
  local name="$1"; shift
  local r
  for r in "$@"; do
    [ -d "$r" ] || continue
    find "$r" -name "$name" \( -type f -o -type l \) 2>/dev/null | sort -V | tail -1
  done | head -1
}

READELF="$(find_tool llvm-readelf "$SRC/third_party/llvm-build/Release+Asserts/bin" "$SRC/third_party/android_toolchain/ndk/toolchains/llvm/prebuilt")"
ZIPALIGN="$(find_tool zipalign "$SRC/third_party/android_sdk/public/build-tools")"
[ -n "$READELF" ] || { echo "llvm-readelf not found"; exit 1; }
[ -n "$ZIPALIGN" ] || { echo "zipalign not found"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unzip -q "$AAR" 'jni/*' -d "$WORK/aar"

FAIL=0
{
  echo "16 KB page-size check for $(basename "$AAR")"
  echo "llvm-readelf: ${READELF#"$SRC"/}"
  echo "zipalign:     ${ZIPALIGN#"$SRC"/}"
  echo
  echo "Check: ELF PT_LOAD alignment (llvm-readelf -lW):"
  for so in "$WORK"/aar/jni/*/*.so; do
    abi="$(basename "$(dirname "$so")")"
    aligns="$("$READELF" -lW "$so" | awk '$1=="LOAD"{print $NF}' | sort -u | tr '\n' ' ')"
    min=""
    for a in $aligns; do
      v=$((a))
      if [ -z "$min" ] || [ "$v" -lt "$min" ]; then min=$v; fi
    done
    case "$abi" in
      arm64-v8a|x86_64) need=1 ;;
      *) need=0 ;;
    esac
    if [ -n "$min" ] && [ "$min" -ge 16384 ]; then
      verdict="OK (>= 16 KB)"
    elif [ "$need" = 1 ]; then
      verdict="FAIL (below 16 KB)"; FAIL=1
    else
      verdict="below 16 KB (32-bit ABI, not required)"
    fi
    printf '  %-12s %-32s LOAD align: %s -> %s\n' "$abi" "$(basename "$so")" "$aligns" "$verdict"
  done
  echo
  echo "Demonstration only, not a check (zipalign aligns the test zip itself, so this passes for"
  echo "any .so; run zipalign -c -P 16 -v 4 on the app's APK): zipalign -P 16 4, then -c, on a"
  echo "test zip holding lib/<abi>/*.so, stored:"
  mkdir -p "$WORK/apk/lib"
  cp -R "$WORK/aar/jni/." "$WORK/apk/lib/"
  ( cd "$WORK/apk" && zip -q -0 -r "$WORK/test-unaligned.zip" lib )
  "$ZIPALIGN" -f -P 16 4 "$WORK/test-unaligned.zip" "$WORK/test-aligned.zip"
  if "$ZIPALIGN" -c -P 16 -v 4 "$WORK/test-aligned.zip" > "$WORK/zipalign.log" 2>&1; then
    grep -E '\.so|Verification' "$WORK/zipalign.log" | sed 's/^/  /'
  else
    sed 's/^/  /' "$WORK/zipalign.log"
    echo "  zipalign verification FAILED"
    FAIL=1
  fi
  echo
  if [ "$FAIL" = 0 ]; then
    echo "RESULT: PASS (64-bit libraries have 16 KB PT_LOAD alignment)"
  else
    echo "RESULT: FAIL"
  fi
} | tee "$REPORT"

grep -q '^RESULT: PASS' "$REPORT"
