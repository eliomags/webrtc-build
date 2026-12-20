#!/bin/bash
# Builds libwebrtc.aar from upstream WebRTC source with Google's own
# tools_webrtc/android/build_aar.py, at the pinned commit. No source changes.
#
# Usage: scripts/android/build.sh <work-dir> <dist-dir>
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="${1:?usage: build.sh <work-dir> <dist-dir>}"
DIST="${2:?usage: build.sh <work-dir> <dist-dir>}"
# shellcheck source=../../config/webrtc.env
. "$REPO_DIR/config/webrtc.env"
mkdir -p "$WORK" "$DIST"
DIST="$(cd "$DIST" && pwd)"
cd "$WORK"

echo "::group::depot_tools at $DEPOT_TOOLS_COMMIT"
if [ ! -d depot_tools/.git ]; then
  git init -q depot_tools
  git -C depot_tools fetch -q --depth 1 "$DEPOT_TOOLS_REPO" "$DEPOT_TOOLS_COMMIT"
  git -C depot_tools checkout -q FETCH_HEAD
fi
test "$(git -C depot_tools rev-parse HEAD)" = "$DEPOT_TOOLS_COMMIT"
export PATH="$WORK/depot_tools:$PATH"
export DEPOT_TOOLS_UPDATE=0
export DEPOT_TOOLS_METRICS=0
ensure_bootstrap
echo "::endgroup::"

echo "::group::gclient sync (WebRTC $WEBRTC_COMMIT, target_os android)"
cat > .gclient <<EOF
solutions = [
  {
    'name': 'src',
    'url': '${WEBRTC_REPO}@${WEBRTC_COMMIT}',
    'deps_file': 'DEPS',
    'managed': False,
    'custom_deps': {},
  },
]
target_os = ['android']
EOF
cat .gclient
gclient sync --nohooks --no-history --jobs 8
HEAD_NOW="$(git -C src rev-parse HEAD)"
if [ "$HEAD_NOW" != "$WEBRTC_COMMIT" ]; then
  echo "::error::WebRTC checkout is at $HEAD_NOW, expected $WEBRTC_COMMIT"
  exit 1
fi
df -h "$WORK"
echo "::endgroup::"

echo "::group::Chromium build dependencies (apt)"
sudo src/build/install-build-deps.sh --no-prompt --no-chromeos-fonts --no-arm --no-syms \
  || echo "::warning::install-build-deps.sh failed; continuing (the build uses hermetic toolchains)"
echo "::endgroup::"

echo "::group::gclient runhooks"
gclient runhooks
df -h "$WORK"
echo "::endgroup::"

cd src
read -r -a ABIS <<< "$ANDROID_ABIS"
read -r -a EXTRA_GN <<< "$ANDROID_EXTRA_GN_ARGS"
AAR="$WORK/aar-out/libwebrtc.aar"
mkdir -p "$WORK/aar-out"

echo "::group::build_aar.py --arch ${ABIS[*]} --extra-gn-args ${EXTRA_GN[*]}"
vpython3 tools_webrtc/android/build_aar.py \
  --build-dir out/aar \
  --output "$AAR" \
  --arch "${ABIS[@]}" \
  --extra-gn-args "${EXTRA_GN[@]}"
echo "::endgroup::"
df -h "$WORK"

AAR_NAME="libwebrtc-M${MILESTONE}.aar"
cp "$AAR" "$DIST/$AAR_NAME"
if [ -s "$WORK/aar-out/LICENSE.md" ]; then
  cp "$WORK/aar-out/LICENSE.md" "$DIST/THIRD_PARTY_LICENSES-android.md"
else
  echo "::warning::build_aar.py did not write LICENSE.md (a release run stops before publishing)"
fi

echo "::group::16 KB page-size check"
bash "$REPO_DIR/scripts/android/check-16k.sh" "$DIST/$AAR_NAME" "$WORK/src" "$DIST/ALIGNMENT-16KB-android.txt" \
  || echo "::warning::16 KB page-size check did not pass (the workflow fails after uploading the output)"
echo "::endgroup::"

INFO="$DIST/BUILDINFO-android.txt"
{
  echo "WebRTC Android build"
  echo "===================="
  echo "WebRTC source:      $WEBRTC_REPO"
  echo "WebRTC branch:      $WEBRTC_BRANCH (milestone M$MILESTONE)"
  echo "WebRTC commit:      $(git log -1 --format='%H %cI %s')"
  echo "Build script:       tools_webrtc/android/build_aar.py from that commit (unmodified)"
  echo "  invoked as:       vpython3 tools_webrtc/android/build_aar.py --build-dir out/aar --output libwebrtc.aar --arch ${ABIS[*]} --extra-gn-args ${EXTRA_GN[*]}"
  echo "depot_tools:        $DEPOT_TOOLS_COMMIT"
  echo "Android NDK:        $(find third_party/android_toolchain -maxdepth 3 -name source.properties -exec grep -h 'Pkg.Revision' {} + 2>/dev/null | head -1 | sed 's/.*= *//' || true) (DEPS android_ndk_version $(grep -o "'android_ndk_version': Str('[^']*')" DEPS | sed "s/.*Str('//; s/')//" || true))"
  echo "clang:              $(third_party/llvm-build/Release+Asserts/bin/clang --version | head -1)"
  echo "OS:                 $(lsb_release -ds 2>/dev/null || uname -a)"
  echo "Runner image:       ${ImageOS:-unknown} ${ImageVersion:-unknown}"
  echo "Run:                ${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-} (attempt ${GITHUB_RUN_ATTEMPT:-})"
  echo
  for abi in "${ABIS[@]}"; do
    echo "--- out/aar/$abi/args.gn"
    cat "out/aar/$abi/args.gn"
    echo
  done
  echo "--- AAR contents"
  unzip -l "$DIST/$AAR_NAME"
} > "$INFO"
cat "$INFO"

for abi in "${ABIS[@]}"; do
  gn args "out/aar/$abi" --list > "out/aar/$abi/gn-args.txt" 2>/dev/null || true
done
( cd out/aar && tar -czf "$DIST/gn-args-android.tar.gz" ./*/args.gn ./*/gn-args.txt )

ls -la "$DIST"
