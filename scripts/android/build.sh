#!/bin/bash
# Builds libwebrtc.aar from upstream WebRTC source with Google's own
# tools_webrtc/android/build_aar.py, at the pinned commit. No source changes.
# Then scripts/android/repack-aar.py compiles the AAR's Java classes again, from the same
# sources, for an older Java release (ANDROID_JAVA_RELEASE in config/webrtc.env), and adds
# jni_zero's JNI glue (the <Class>Jni classes, J.N and GEN_JNI, which build_aar.py leaves
# out). The .so files are not touched.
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
FIRST="out/aar/${ABIS[0]}"

echo "::group::JNI glue: libjingle_peerconnection_so's final JNI srcjar (jni_zero)"
# The generate_final_jni target of the native library (sdk/android:libjingle_peerconnection_so
# is a shared_library_with_jni); WebRTC's own APKs compile it in. build_aar.py does not build it.
third_party/siso/cipd/siso ninja -C "$FIRST" sdk/android:libjingle_peerconnection_so__jni_registration
echo "::endgroup::"

gn_arg() { gn args "$FIRST" --list="$1" --short | sed -E 's/^[^=]*= *"?([^"]*)"?$/\1/'; }
SDK_ROOT="$(gn_arg android_sdk_root)"
ANDROID_JAR="$PWD/${SDK_ROOT#//}/platforms/android-$(gn_arg android_sdk_platform_version)/android.jar"
JAVAC="$PWD/third_party/jdk/current/bin/javac"

echo "::group::Java classes for Java $ANDROID_JAVA_RELEASE and the JNI glue (repack-aar.py)"
read -r -a JAVA_SOURCE_DIRS <<< "$ANDROID_JAVA_SOURCE_DIRS"
python3 "$REPO_DIR/scripts/android/repack-aar.py" \
  --aar "$AAR" --output "$DIST/$AAR_NAME" --report "$DIST/JAVA-android.txt" \
  --src "$PWD" --out-dir "$FIRST" \
  --final-jni-srcjar "$FIRST/gen/sdk/android/libjingle_peerconnection_so__jni_registration.srcjar" \
  --javac "$JAVAC" --classpath "$ANDROID_JAR" --release "$ANDROID_JAVA_RELEASE" \
  --source-dirs "${JAVA_SOURCE_DIRS[@]}" --find-jars-in third_party/androidx
echo "::endgroup::"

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
  echo "  its AAR:          SHA-256 $(sha256sum "$AAR" | cut -d' ' -f1) (not published; its .so files and AndroidManifest.xml are in the published AAR byte for byte)"
  echo "Java classes:       scripts/android/repack-aar.py: build_aar.py's classes compiled again from the same sources with --release $ANDROID_JAVA_RELEASE,"
  echo "                    plus jni_zero's JNI glue (sdk/android:libjingle_peerconnection_so__jni_registration and the generate_jni srcjars); JAVA-android.txt"
  echo "  javac:            ${JAVAC#"$PWD"/} ($("$JAVAC" -version 2>&1))"
  echo "  android.jar:      ${ANDROID_JAR#"$PWD"/}"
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
