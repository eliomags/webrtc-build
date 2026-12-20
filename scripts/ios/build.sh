#!/bin/bash
# Builds WebRTC.xcframework from upstream WebRTC source by running stasel/WebRTC's
# public build script (scripts/build.sh) unmodified, at the pinned release tag.
#
# The script is run from /Users/runner/work/WebRTC/WebRTC, the same absolute path that
# stasel/WebRTC's own GitHub Actions job uses, so that any absolute path that might
# reach the binaries is identical. Nothing in the WebRTC source or in the outputs is
# changed. The differences from stasel's job: BRANCH is the pinned commit SHA instead of
# the branch name (same commit); depot_tools is staged at the pinned commit with its
# self-update turned off (stasel's script would otherwise clone and run depot_tools' main
# HEAD); and our files are copied out afterwards.
#
# Usage: scripts/ios/build.sh <dist-dir>
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
DIST="${1:?usage: build.sh <dist-dir>}"
# shellcheck source=../../config/webrtc.env
. "$REPO_DIR/config/webrtc.env"

BUILD_ROOT="${BUILD_ROOT:-/Users/runner/work/WebRTC/WebRTC}"
mkdir -p "$DIST"
DIST="$(cd "$DIST" && pwd)"

echo "::group::Select Xcode $XCODE_VERSION"
sudo xcode-select -s "/Applications/Xcode_${XCODE_VERSION}.app"
xcodebuild -version
echo "::endgroup::"

echo "::group::Fetch stasel/WebRTC build script at $STASEL_TAG ($STASEL_COMMIT)"
STASEL_DIR="$(mktemp -d)"
git -C "$STASEL_DIR" init -q
git -C "$STASEL_DIR" fetch -q --depth 1 "$STASEL_REPO" "$STASEL_COMMIT"
git -C "$STASEL_DIR" checkout -q FETCH_HEAD
test "$(git -C "$STASEL_DIR" rev-parse HEAD)" = "$STASEL_COMMIT"
echo "$STASEL_BUILD_SH_SHA256  $STASEL_DIR/scripts/build.sh" | shasum -a 256 -c -
echo "$STASEL_CLEAN_SH_SHA256  $STASEL_DIR/scripts/clean.sh" | shasum -a 256 -c -
echo "::endgroup::"

mkdir -p "$BUILD_ROOT/scripts"
cp "$STASEL_DIR/scripts/build.sh" "$STASEL_DIR/scripts/clean.sh" "$BUILD_ROOT/scripts/"
cd "$BUILD_ROOT"
df -h "$BUILD_ROOT"

# stasel's clean.sh removes depot_tools, src and out; it runs before depot_tools is staged.
sh scripts/clean.sh

# Stage depot_tools at the pinned commit. stasel's build.sh keeps an existing depot_tools
# directory and only runs `git pull origin main` in it; `origin` here is a local mirror
# whose main is the pinned commit, so that pull changes nothing. DEPOT_TOOLS_UPDATE=0
# (and the .disable_auto_update sentinel) stop gclient and fetch from updating themselves.
echo "::group::depot_tools at $DEPOT_TOOLS_COMMIT"
DT_MIRROR="$(mktemp -d)/depot_tools.git"
git init -q --bare "$DT_MIRROR"
git -C "$DT_MIRROR" fetch -q --depth 1 "$DEPOT_TOOLS_REPO" "$DEPOT_TOOLS_COMMIT"
git -C "$DT_MIRROR" update-ref refs/heads/main "$DEPOT_TOOLS_COMMIT"
git -C "$DT_MIRROR" symbolic-ref HEAD refs/heads/main
git clone -q --branch main "file://$DT_MIRROR" depot_tools
test "$(git -C depot_tools rev-parse HEAD)" = "$DEPOT_TOOLS_COMMIT"
touch depot_tools/.disable_auto_update
export DEPOT_TOOLS_UPDATE=0
export DEPOT_TOOLS_METRICS=0
git -C depot_tools log -1 --format='%H %cI %s'
echo "::endgroup::"

echo "::group::Run stasel/WebRTC scripts/build.sh (iOS + macOS + Mac Catalyst)"
BRANCH="$WEBRTC_COMMIT" IOS=true MACOS=true MAC_CATALYST=true sh scripts/build.sh
echo "::endgroup::"

HEAD_NOW="$(git -C src rev-parse HEAD)"
if [ "$HEAD_NOW" != "$WEBRTC_COMMIT" ]; then
  echo "::error::WebRTC checkout is at $HEAD_NOW, expected $WEBRTC_COMMIT"
  exit 1
fi
DT_NOW="$(git -C depot_tools rev-parse HEAD)"
if [ "$DT_NOW" != "$DEPOT_TOOLS_COMMIT" ]; then
  echo "::error::depot_tools is at $DT_NOW, expected $DEPOT_TOOLS_COMMIT"
  exit 1
fi

OUT="$BUILD_ROOT/out"
FW_ZIPS=( "$OUT"/WebRTC-*.xcframework.zip )
DSYM_ZIPS=( "$OUT"/WebRTC-*-dSYM.zip )
if [ "${#FW_ZIPS[@]}" -ne 1 ] || [ ! -f "${FW_ZIPS[0]}" ] || [ "${#DSYM_ZIPS[@]}" -ne 1 ] || [ ! -f "${DSYM_ZIPS[0]}" ]; then
  echo "::error::expected exactly one xcframework zip and one dSYM zip in $OUT"
  ls -la "$OUT"
  exit 1
fi
FW_NAME="WebRTC-M${MILESTONE}.xcframework.zip"
DSYM_NAME="WebRTC-M${MILESTONE}-dSYM.zip"
mv "${FW_ZIPS[0]}" "$DIST/$FW_NAME"
mv "${DSYM_ZIPS[0]}" "$DIST/$DSYM_NAME"

# One licence file for every slice in the zip. WebRTC's licence tool is run as-is, once for
# the iOS device, simulator and Mac Catalyst builds (GN target //sdk:framework_objc) and once
# for the macOS builds (//sdk:mac_framework_objc); scripts/ios/merge-licenses.py joins the two.
echo "::group::Third-party licences (WebRTC's tools_webrtc/libs/generate_licenses.py)"
gen_licenses() { # $1 = output dir, $2 = GN target, rest = build dirs
  local lic_out="$1" target="$2"
  shift 2
  ( cd "$BUILD_ROOT/src" && PATH="$BUILD_ROOT/depot_tools:$PATH" vpython3 tools_webrtc/libs/generate_licenses.py \
      --target "$target" "$lic_out" "$@" )
}
LIC_APPLE="$(mktemp -d)"
LIC_MAC="$(mktemp -d)"
if gen_licenses "$LIC_APPLE" //sdk:framework_objc \
     "$OUT/ios-arm64-device" "$OUT/ios-arm64-simulator" "$OUT/ios-x64-simulator" \
     "$OUT/catalyst-x64" "$OUT/catalyst-arm64" \
   && gen_licenses "$LIC_MAC" //sdk:mac_framework_objc "$OUT/macos-x64" "$OUT/macos-arm64" \
   && python3 "$REPO_DIR/scripts/ios/merge-licenses.py" \
     "$LIC_APPLE/LICENSE.md" "$LIC_MAC/LICENSE.md" "$DIST/THIRD_PARTY_LICENSES-ios.md"; then
  :
else
  rm -f "$DIST/THIRD_PARTY_LICENSES-ios.md"
  echo "::warning::licence generation failed; THIRD_PARTY_LICENSES-ios.md not produced (a release run stops before publishing)"
fi
echo "::endgroup::"

INFO="$DIST/BUILDINFO-ios.txt"
{
  echo "WebRTC iOS build"
  echo "================"
  echo "WebRTC source:      $WEBRTC_REPO"
  echo "WebRTC branch:      $WEBRTC_BRANCH (milestone M$MILESTONE)"
  echo "WebRTC commit:      $(git -C src log -1 --format='%H %cI %s')"
  echo "Build script:       $STASEL_REPO tag $STASEL_TAG commit $STASEL_COMMIT"
  echo "  scripts/build.sh  sha256 $STASEL_BUILD_SH_SHA256 (run unmodified)"
  echo "  invoked as:       BRANCH=$WEBRTC_COMMIT IOS=true MACOS=true MAC_CATALYST=true sh scripts/build.sh"
  echo "  build directory:  $BUILD_ROOT"
  echo "depot_tools:        $(git -C depot_tools rev-parse HEAD) (pinned; staged before build.sh, DEPOT_TOOLS_UPDATE=0)"
  echo "Xcode:              $(xcodebuild -version | tr '\n' ' ')"
  echo "iOS SDK:            $(xcrun --sdk iphoneos --show-sdk-version) ($(xcrun --sdk iphoneos --show-sdk-build-version))"
  echo "macOS:              $(sw_vers -productVersion) ($(sw_vers -buildVersion)) $(uname -m)"
  echo "Runner image:       ${ImageOS:-unknown} ${ImageVersion:-unknown}"
  echo "python3:            $(command -v python3) $(python3 --version 2>&1)"
  echo "clang:              $(src/third_party/llvm-build/Release+Asserts/bin/clang --version | head -1)"
  echo "Run:                ${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-} (attempt ${GITHUB_RUN_ATTEMPT:-})"
  echo
  for d in "$OUT"/*/; do
    if [ -f "$d/args.gn" ]; then
      echo "--- $(basename "$d")/args.gn"
      cat "$d/args.gn"
      echo
    fi
  done
} > "$INFO"
cat "$INFO"

# Keep the full `gn args --list` output of each slice for anyone who wants to diff flags.
( cd "$OUT" && tar -czf "$DIST/gn-args-ios.tar.gz" ./*/gn-args.txt )

ls -la "$DIST"
