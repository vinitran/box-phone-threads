#!/bin/bash
set -euo pipefail

# Builds the headless Linux package: .build/phone-farm-linux/{PhoneFarm, Resources/...}.
# On Linux it builds natively (Swift, cargo, JDK + Android SDK). On macOS it builds the Swift binary
# and the gnirehtet relay inside Docker for linux/amd64 on Ubuntu 22.04's glibc, and the DEX with the
# Mac's Android SDK. The Swift runtime is linked statically, so the target only needs libsqlite3-0.
#
# Copy the folder to the Ubuntu machine and run, for example:
#   echo "<mật khẩu>" | ADB=/path/to/adb ./PhoneFarm --run-two-profiles SERIAL USER_A USER_B

cd "$(dirname "$0")/.."
out="${PHONE_FARM_OUT:-$PWD/.build/phone-farm-linux}"
platform="${PHONE_FARM_LINUX_PLATFORM:-linux/amd64}"
swift_image="${PHONE_FARM_SWIFT_IMAGE:-swift:6.2-jammy}"
rust_image="${PHONE_FARM_RUST_IMAGE:-rust:1-bullseye}"
rm -rf "$out"
mkdir -p "$out/Resources/gnirehtet"

if [[ "$(uname -s)" == "Darwin" && "${PHONE_FARM_NATIVE:-}" == "1" ]]; then
    # The same window-less core on the Mac itself (scripts/build-headless.sh): no Docker, no SwiftUI.
    command -v cargo >/dev/null || { printf '%s\n' "Cần Rust (cargo) để build relay gnirehtet: brew install rust" >&2; exit 1; }
    PHONE_FARM_HEADLESS=1 swift build -c release --scratch-path .build/headless
    cp "$(PHONE_FARM_HEADLESS=1 swift build -c release --scratch-path .build/headless --show-bin-path)/PhoneFarm" "$out/PhoneFarm"
    cargo build --release --locked --manifest-path gnirehtet-relay/Cargo.toml
    cp gnirehtet-relay/target/release/gnirehtet "$out/Resources/gnirehtet/gnirehtet"
elif [[ "$(uname -s)" == "Linux" ]]; then
    swift build -c release --static-swift-stdlib
    cp "$(swift build -c release --show-bin-path)/PhoneFarm" "$out/PhoneFarm"
    cargo build --release --locked --manifest-path gnirehtet-relay/Cargo.toml
    cp gnirehtet-relay/target/release/gnirehtet "$out/Resources/gnirehtet/gnirehtet"
else
    command -v docker >/dev/null || { printf "%s\n" "Cần Docker để build bản Linux trên macOS." >&2; exit 1; }
    # Named volumes keep the Linux build caches out of the Mac's .build and target folders.
    # SwiftPM writes Package.resolved next to Package.swift, so build from a writable copy of the sources.
    # PHONE_FARM_APT_MIRROR (for example http://mirrors.edge.kernel.org/ubuntu) replaces archive.ubuntu.com
    # when that host is unreachable.
    docker run --rm --platform "$platform" -e PHONE_FARM_APT_MIRROR="${PHONE_FARM_APT_MIRROR:-}" \
        -v "$PWD":/src:ro -v phone-farm-linux-swift:/build -v "$out":/out "$swift_image" \
        bash -c 'set -e
            if [ -n "$PHONE_FARM_APT_MIRROR" ]; then sed -i "s|http://archive.ubuntu.com/ubuntu|$PHONE_FARM_APT_MIRROR|g" /etc/apt/sources.list; fi
            apt-get update -qq && apt-get install -y -qq libsqlite3-dev >/dev/null
            mkdir -p /work && tar -C /src --exclude=./.build --exclude=./gnirehtet-relay/target -cf - . | tar -C /work -xf -
            cd /work
            swift build -c release --static-swift-stdlib --scratch-path /build -j "${PHONE_FARM_BUILD_JOBS:-4}"
            cp "$(swift build -c release --scratch-path /build --show-bin-path)/PhoneFarm" /out/PhoneFarm'
    docker run --rm --platform "$platform" -v "$PWD/gnirehtet-relay":/src:ro -v phone-farm-linux-cargo:/target \
        -v "$out/Resources/gnirehtet":/out -w /src "$rust_image" \
        bash -c 'cargo build --release --locked --target-dir /target && cp /target/release/gnirehtet /out/gnirehtet'
fi

# KeyboardReader.dex runs on the phone, so it is the same file for every host. A host without the Android
# SDK can pass one built elsewhere: PHONE_FARM_DEX=/path/KeyboardReader.dex. Otherwise build it like build-app.sh.
if [[ -n "${PHONE_FARM_DEX:-}" ]]; then
    cp "$PHONE_FARM_DEX" "$out/Resources/KeyboardReader.dex"
else
reader_dir="$PWD/.build/keyboard-reader-linux"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
for candidate in "$sdk" "$HOME/Library/Android/sdk" "$HOME/Android/Sdk"; do
    if [[ -n "$candidate" && -d "$candidate/platforms" ]]; then sdk="$candidate"; break; fi
done
android_jar=""
d8=""
for jar in "$sdk"/platforms/android-*/android.jar; do
    if [[ -f "$jar" ]]; then android_jar="$jar"; fi
done
for tool in "$sdk"/build-tools/*/d8; do
    if [[ -x "$tool" ]]; then d8="$tool"; fi
done
if [[ -z "$android_jar" || -z "$d8" ]] || ! command -v javac >/dev/null; then
    printf '%s\n' "Cần JDK và Android SDK có Platform cùng Build Tools (d8) để build KeyboardReader.dex." >&2
    exit 1
fi
rm -rf "$reader_dir" && mkdir -p "$reader_dir"
javac --release 8 -classpath "$android_jar" -d "$reader_dir" android/*.java
"$d8" --min-api 24 --lib "$android_jar" --output "$reader_dir" \
    "$reader_dir"/AccessibilitySession*.class "$reader_dir"/KeyboardReader*.class "$reader_dir"/ThreadsReader*.class \
    "$reader_dir"/ProxyCheck.class "$reader_dir"/KeyboardTyper*.class "$reader_dir"/HumanTouch.class "$reader_dir"/DeviceProfileReader.class "$reader_dir"/Gallery*.class "$reader_dir"/GboardSetup.class "$reader_dir"/ClipboardSetter.class "$reader_dir"/DisplayPower.class
cp "$reader_dir/classes.dex" "$out/Resources/KeyboardReader.dex"
fi

cp Resources/gnirehtet/gnirehtet.apk Resources/gnirehtet/LICENSE "$out/Resources/gnirehtet/"
cp -R Resources/ThreadsDefaults "$out/Resources/ThreadsDefaults"
cp Resources/usb_proxy_bridge.py "$out/Resources/usb_proxy_bridge.py"
cp Resources/rom-profiles-engine.apk "$out/Resources/rom-profiles-engine.apk"
if [[ -f Resources/ai-key.enc.json ]]; then
    cp Resources/ai-key.enc.json "$out/Resources/ai-key.enc.json"
else
    printf '%s\n' "Chưa có Resources/ai-key.enc.json; bản Linux sẽ không có khóa AI." >&2
fi
# Telegram key for comment links (CommentNotifier), encrypted with the same app password.
if [[ -f Resources/notify-key.enc.json ]]; then
    cp Resources/notify-key.enc.json "$out/Resources/notify-key.enc.json"
fi
printf '\n%s\n' "$out"
