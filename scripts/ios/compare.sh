#!/bin/bash
# Compares two WebRTC.xcframework zips slice by slice (macOS only: needs lipo and codesign).
#
# For every library in the reference xcframework it records the SHA-256 of the WebRTC
# Mach-O file, of each architecture inside it (lipo -thin), and the same hashes after
# `codesign --remove-signature` (an ad-hoc signature that seals Info.plist changes when
# Info.plist changes, e.g. BuildMachineOSBuild). It also lists every other file that differs.
#
# Usage: compare.sh <this-build.zip> <reference.zip> <report.md> [reference-label]
# Exit status is 0 whether or not the files are equal; the verdict is in the report.
set -euo pipefail

OURS_ZIP="$1"
REF_ZIP="$2"
REPORT="$3"
REF_LABEL="${4:-reference}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/ours" "$WORK/ref" "$WORK/tmp"
unzip -q "$OURS_ZIP" -d "$WORK/ours"
unzip -q "$REF_ZIP" -d "$WORK/ref"
O="$WORK/ours/WebRTC.xcframework"
R="$WORK/ref/WebRTC.xcframework"

sha() { shasum -a 256 "$1" | awk '{print $1}'; }

# Path of the real Mach-O inside a framework (macOS-style bundles keep it in Versions/A).
macho() {
  if [ -f "$1/Versions/A/WebRTC" ] && [ ! -L "$1/Versions/A/WebRTC" ]; then
    echo "$1/Versions/A/WebRTC"
  else
    echo "$1/WebRTC"
  fi
}

unsigned_copy() { # $1 = input, $2 = output
  cp "$1" "$2"
  codesign --remove-signature "$2" 2>/dev/null || true
}

signer() {
  local s
  s="$(codesign -dv --verbose=2 "$1" 2>&1 || true)"
  if echo "$s" | grep -q "not signed at all"; then
    echo "unsigned"
  else
    echo "$s" | grep -E '^(Signature|Authority|TeamIdentifier|CodeDirectory)' | sed 's/|/\\|/g' | paste -sd ';' -
  fi
}

ALL_EQUAL=1
ALL_CODE_EQUAL=1
{
  echo "## Byte comparison with $REF_LABEL"
  echo
  echo "This build: \`$(basename "$OURS_ZIP")\` sha256 \`$(sha "$OURS_ZIP")\`  "
  echo "$REF_LABEL: \`$(basename "$REF_ZIP")\` sha256 \`$(sha "$REF_ZIP")\`"
  echo
  echo "(The zip files themselves always differ: zip stores file times.)"
  echo
  echo "| Library | Arch | This build (SHA-256) | $REF_LABEL (SHA-256) | Equal | Equal without code signature |"
  echo "|---|---|---|---|---|---|"
} > "$REPORT"

LIBS="$(cd "$R" && find . -mindepth 1 -maxdepth 1 -type d | sed 's|^\./||' | sort)"
for lib in $LIBS; do
  ofw="$O/$lib/WebRTC.framework"
  rfw="$R/$lib/WebRTC.framework"
  if [ ! -d "$ofw" ]; then
    echo "| $lib | - | missing | present | NO | NO |" >> "$REPORT"
    ALL_EQUAL=0; ALL_CODE_EQUAL=0
    continue
  fi
  ob="$(macho "$ofw")"; rb="$(macho "$rfw")"
  oh="$(sha "$ob")"; rh="$(sha "$rb")"
  unsigned_copy "$ob" "$WORK/tmp/o"; unsigned_copy "$rb" "$WORK/tmp/r"
  ouh="$(sha "$WORK/tmp/o")"; ruh="$(sha "$WORK/tmp/r")"
  eq=YES; [ "$oh" = "$rh" ] || { eq=NO; ALL_EQUAL=0; }
  ueq=YES; [ "$ouh" = "$ruh" ] || { ueq=NO; ALL_CODE_EQUAL=0; }
  echo "| $lib | all (file) | \`$oh\` | \`$rh\` | $eq | $ueq |" >> "$REPORT"
  for arch in $(lipo -archs "$rb"); do
    lipo -thin "$arch" -output "$WORK/tmp/oa" "$ob" 2>/dev/null || { echo "| $lib | $arch | missing | present | NO | NO |" >> "$REPORT"; ALL_EQUAL=0; ALL_CODE_EQUAL=0; continue; }
    lipo -thin "$arch" -output "$WORK/tmp/ra" "$rb"
    lipo -thin "$arch" -output "$WORK/tmp/oua" "$WORK/tmp/o"
    lipo -thin "$arch" -output "$WORK/tmp/rua" "$WORK/tmp/r"
    a1="$(sha "$WORK/tmp/oa")"; a2="$(sha "$WORK/tmp/ra")"
    u1="$(sha "$WORK/tmp/oua")"; u2="$(sha "$WORK/tmp/rua")"
    e1=YES; [ "$a1" = "$a2" ] || e1=NO
    e2=YES; [ "$u1" = "$u2" ] || e2=NO
    echo "| $lib | $arch | \`$a1\` | \`$a2\` | $e1 | $e2 |" >> "$REPORT"
  done
done

{
  echo
  echo "### Code signatures"
  echo
  echo "| Library | This build | $REF_LABEL |"
  echo "|---|---|---|"
  for lib in $LIBS; do
    [ -d "$O/$lib/WebRTC.framework" ] || continue
    echo "| $lib | $(signer "$(macho "$O/$lib/WebRTC.framework")") | $(signer "$(macho "$R/$lib/WebRTC.framework")") |"
  done
  echo
  echo "### Other files that differ"
  echo
  ( cd "$O" && find . -type f | sort ) > "$WORK/olist"
  ( cd "$R" && find . -type f | sort ) > "$WORK/rlist"
  diffs=0
  while read -r f; do
    case "$f" in */WebRTC.framework/WebRTC|*/WebRTC.framework/Versions/A/WebRTC) continue ;; esac
    if [ ! -f "$O/$f" ]; then echo "- \`$f\`: only in $REF_LABEL"; diffs=1; continue; fi
    if ! cmp -s "$O/$f" "$R/$f"; then
      echo "- \`$f\`: differs"
      case "$f" in
        *.plist)
          echo '  ```diff'
          diff <(plutil -convert xml1 -o - "$R/$f") <(plutil -convert xml1 -o - "$O/$f") | sed 's/^/  /' || true
          echo '  ```'
          ;;
      esac
      diffs=1
    fi
  done < "$WORK/rlist"
  comm -23 "$WORK/olist" "$WORK/rlist" | while read -r f; do echo "- \`$f\`: only in this build"; done
  [ "$diffs" = 1 ] || echo "- none"
  echo
  echo "### Verdict"
  echo
  if [ "$ALL_EQUAL" = 1 ]; then
    echo "EQUAL: every WebRTC Mach-O in this build is byte-identical to $REF_LABEL. This is about the Mach-O files only; any other file that differs (for example a framework's Info.plist) is listed above."
  elif [ "$ALL_CODE_EQUAL" = 1 ]; then
    echo "CODE-EQUAL: every WebRTC Mach-O is byte-identical to $REF_LABEL once the code signature is removed; the Mach-Os that differ as shipped differ only in their ad-hoc signature. Other files that differ (for example a framework's Info.plist) are listed above."
  else
    echo "DIFFERENT: at least one WebRTC Mach-O differs from $REF_LABEL even without its code signature (see the table)."
  fi
} >> "$REPORT"

cat "$REPORT"
