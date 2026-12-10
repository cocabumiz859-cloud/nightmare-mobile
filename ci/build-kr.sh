#!/usr/bin/env bash
# Nightmare KR — build an installable arm64 APK on a clean GitHub runner and
# publish it as a release asset.
#
# Called by .github/workflows/build-kr.yml, which is deliberately a dozen lines:
# the logic lives here, in the repository, so a fix to the build does not need
# the workflow file to be edited again.
#
#   GH_TOKEN=... bash ci/build-kr.sh
#
# What it does, in the order docs/BUILDING.md gives:
#   1. Android SDK packages (platform 35, build-tools 35, three NDKs, two CMakes)
#   2. the C++ backend            -> app/src/main/jniLibs/arm64-v8a/libstable_diffusion_core.so
#   3. QNN headers for libnmqnn.so
#   4. QuickJS (plugin runtime)
#   5. Foxlet (prompt translation) -> app/libs/foxlet-release.aar
#   6. the DiT skels and NPU canary (taken from a published release APK)
#   7. a signing key, generated once and kept in the Actions cache
#   8. ./gradlew assembleRelease  (assembleDebug if R8 fails)
#   9. a GitHub release with the APK attached
#
# Licence: the project is CC BY-NC 4.0 (LICENSE, NOTICE); this fork is a
# non-commercial Korean adaptation (README.md lists the changes).

set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"

: "${GH_TOKEN:?GH_TOKEN must be set (the workflow passes github.token)}"
: "${ANDROID_HOME:=/usr/local/lib/android/sdk}"
: "${GITHUB_RUN_NUMBER:=0}"
: "${GITHUB_RUN_ATTEMPT:=1}"
: "${GITHUB_SHA:=$(git rev-parse HEAD)}"
: "${GITHUB_STEP_SUMMARY:=/dev/null}"

NDK_VERSION="27.2.12479018"   # the backend (backend/build.sh)
APP_NDK="27.0.12077973"       # the app's own native code (AGP 8.7.3's default)
FOXLET_NDK="29.0.14206865"    # Foxlet only
KEYSTORE_DIR="$ROOT/.ci-keystore"
PROPS_DIR="$ROOT/../.secrets/nightmare-keystore"
KEYSTORE_PASS="nightmare-kr-ci"

step() { printf '\n=== %s ===\n' "$*"; }

# ---------------------------------------------------------------- JDK 17 ----
# ⚠ NOT `java` from PATH: ubuntu-latest images now default to JDK 25, and
# Kotlin 2.0.21's embedded JavaVersion parser cannot read "25.0.5.1" — the build
# dies with `IllegalArgumentException: 25.0.5.1` before compiling anything.
step "JDK 17"
export JAVA_HOME=""
for cand in "${JAVA_HOME_17_X86_64:-}" \
            /usr/lib/jvm/temurin-17-jdk-amd64 \
            /usr/lib/jvm/java-17-openjdk-amd64 \
            /usr/lib/jvm/msopenjdk-17-amd64 \
            /usr/lib/jvm/temurin-17-jdk; do
    if [ -n "$cand" ] && [ -x "$cand/bin/javac" ]; then JAVA_HOME="$cand"; break; fi
done
if [ -z "$JAVA_HOME" ]; then
    sudo apt-get update -qq
    sudo apt-get install -y -qq openjdk-17-jdk-headless
    for cand in /usr/lib/jvm/java-17-openjdk-amd64 /usr/lib/jvm/temurin-17-jdk-amd64; do
        if [ -x "$cand/bin/javac" ]; then JAVA_HOME="$cand"; break; fi
    done
fi
if [ -z "$JAVA_HOME" ]; then
    echo "::error::JDK 17 was not found and could not be installed."
    exit 1
fi
export PATH="$JAVA_HOME/bin:$PATH"
java -version 2>&1 | head -2
case "$(java -version 2>&1 | head -1)" in
    *'"17.'*) ;;
    *) echo "::error::the selected JDK is not 17 ($JAVA_HOME); Kotlin 2.0.21 cannot run on it."; exit 1 ;;
esac

# -------------------------------------------------------- Android SDK ------
step "Android SDK packages"
SDKMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
[ -x "$SDKMANAGER" ] || SDKMANAGER="$(command -v sdkmanager)"
yes | "$SDKMANAGER" --licenses >/dev/null 2>&1 || true
"$SDKMANAGER" --install \
    "platforms;android-35" "build-tools;35.0.0" \
    "cmake;3.22.1" "cmake;4.1.2" \
    "ndk;$APP_NDK" "ndk;$NDK_VERSION" "ndk;$FOXLET_NDK"
echo "sdk.dir=$ANDROID_HOME" > local.properties
export ANDROID_NDK_ROOT="$ANDROID_HOME/ndk/$NDK_VERSION"

# ------------------------------------------------------- host tools --------
step "Host tools"
sudo apt-get update -qq
# python-is-python3: Foxlet's build calls `python` (tools/foxlet-overrides.patch).
sudo apt-get install -y -qq ninja-build patch python-is-python3
rustup target add aarch64-linux-android
cmake --version | head -1
ninja --version
python --version
cargo --version

# ------------------------------------------------------------ backend ------
# 13 minutes on 8 cores. Stages libstable_diffusion_core.so into the app;
# the binary is never committed (.gitignore).
step "C++ backend"
bash backend/build.sh

step "QNN headers for libnmqnn.so"
python3 backend/fetch_qairt.py --app-headers

step "QuickJS"
bash tools/fetch_quickjs.sh

step "Foxlet AAR"
bash tools/build_foxlet.sh

step "DiT skels and the NPU canary"
bash tools/fetch_prebuilt_assets.sh

# ----------------------------------------------------------- signing -------
# Android identifies an app by its signature: the same key must sign every
# later update. Generated once, then restored from the Actions cache; the
# certificate's SHA-256 goes into the job summary so a changed key is visible.
step "Signing key"
mkdir -p "$KEYSTORE_DIR" "$PROPS_DIR"
if [ ! -f "$KEYSTORE_DIR/nightmare-kr.jks" ]; then
    keytool -genkeypair -v \
        -keystore "$KEYSTORE_DIR/nightmare-kr.jks" \
        -alias nightmarekr -keyalg RSA -keysize 4096 -validity 10000 \
        -storetype PKCS12 \
        -storepass "$KEYSTORE_PASS" -keypass "$KEYSTORE_PASS" \
        -dname "CN=Nightmare KR, O=Nightmare KR, C=KR"
    echo "::notice::A new signing key was made. If an older Nightmare KR is installed, uninstall it first."
else
    echo "::notice::Using the signing key from the cache."
fi
# ⚠ app/build.gradle.kts does `rootProject.file("../.secrets/nightmare-keystore/" + storeFile)`
# — it CONCATENATES, so storeFile has to be a bare file name and the key itself
# has to sit in that folder. ⚠ An absolute storeFile produced
# `.../nightmare-keystore/home/runner/work/.../nightmare-kr.jks` and
# :app:validateSigningRelease failed. The cached copy stays in .ci-keystore
# (inside the repo folder, which is what the cache step keeps) and is copied
# beside the properties file here.
cp -f "$KEYSTORE_DIR/nightmare-kr.jks" "$PROPS_DIR/nightmare-kr.jks"
for dir in "$PROPS_DIR" "$KEYSTORE_DIR"; do
    cat > "$dir/keystore.properties" <<EOF
storeFile=nightmare-kr.jks
storePassword=$KEYSTORE_PASS
keyAlias=nightmarekr
keyPassword=$KEYSTORE_PASS
EOF
done
{
    echo "### Signing certificate"
    echo
    keytool -list -v -keystore "$KEYSTORE_DIR/nightmare-kr.jks" -alias nightmarekr \
        -storepass "$KEYSTORE_PASS" | sed -n 's/^[[:space:]]*SHA256: /| SHA-256 | /p'
} | tee -a "$GITHUB_STEP_SUMMARY"

# ------------------------------------------------------------- Gradle ------
# ⭐ assembleRelease runs R8, as every release of the original app does; the
# proguard rules keep the JNI entry points nmjs.c looks up by string.
step "Gradle assembleRelease"
# ⚠ `bash gradlew`, not `./gradlew`: the wrapper is committed without the
# executable bit (the upstream author builds on Windows), so on Linux the
# direct call is "Permission denied".
chmod +x gradlew 2>/dev/null || true
if [ -x gradlew ]; then GRADLE=./gradlew; else GRADLE="bash gradlew"; fi
# -Dorg.gradle.java.home: the daemon must be JDK 17 whatever the shell's java is.
GRADLE_ARGS=(--stacktrace --no-daemon "-Dorg.gradle.java.home=$JAVA_HOME")
if $GRADLE "${GRADLE_ARGS[@]}" assembleRelease; then
    echo "release build ok"
else
    echo "::warning::assembleRelease failed; falling back to assembleDebug (debug key, no R8)."
    $GRADLE "${GRADLE_ARGS[@]}" assembleDebug
fi

APK="$(find app/build/outputs/apk/release app/build/outputs/apk/debug -name '*.apk' 2>/dev/null | sort | head -1 || true)"
if [ -z "${APK:-}" ]; then
    echo "::error::No APK was produced."
    exit 1
fi
OUT="nightmare-kr-$(date -u +%Y%m%d)-$(basename "$APK")"
cp "$APK" "$OUT"
SIZE="$(stat -c%s "$OUT")"
SHA="$(sha256sum "$OUT" | cut -d' ' -f1)"
step "APK"
echo "$OUT · $SIZE bytes · $SHA"
{
    echo
    echo "### APK"
    echo
    echo "| | |"
    echo "|---|---|"
    echo "| file | \`$OUT\` |"
    echo "| bytes | $SIZE |"
    echo "| sha256 | \`$SHA\` |"
    echo "| commit | \`$GITHUB_SHA\` |"
} >> "$GITHUB_STEP_SUMMARY"

# ------------------------------------------------------------ release ------
# A release asset is the one link that opens on a phone without signing in.
step "Release"
TAG="kr-build-${GITHUB_RUN_NUMBER}-${GITHUB_RUN_ATTEMPT}"
cat > release-notes.md <<'EOF'
Nightmare KR — 한국어판 빌드.

**설치**: 아래 `nightmare-kr-*.apk`를 폰에서 내려받아 열고, "알 수 없는 앱 설치"를 허용하면 됩니다.
기존 Nightmare(영어판)와 앱 ID가 달라서 나란히 설치됩니다. 모델은 `Download/Nightmare` 폴더를 함께 씁니다.

**업데이트**: 같은 서명 키로 빌드되므로 위에 덮어 설치하면 됩니다. 서명 키가 바뀐 빌드는 먼저 기존 앱을 삭제해야 합니다
(모델 폴더는 그대로 남습니다).

원본: AbrahamPaulJ/nightmare-mobile (CC BY-NC 4.0). 이 빌드는 비상업적 한국어 개작입니다.
EOF
publish() {
    gh release create "$TAG" "$OUT" \
        --title "Nightmare KR build ${GITHUB_RUN_NUMBER}" \
        --notes-file release-notes.md
}
# One retry: a lost upload should not lose the whole build.
if ! publish; then
    echo "::warning::the release upload failed; trying once more"
    sleep 10
    publish
fi
echo "::notice::Release $TAG created with $OUT"
