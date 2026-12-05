#!/bin/bash
# Starts the Phone Farm web page on this computer (Linux or macOS): http://127.0.0.1:8077
# First time: node server.mjs set-password   (reads the login password from stdin).
# Needs: node 22, adb, tmux (automatic runs), the folder laid out by scripts/install-headless.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
export PF_DIR="${PF_DIR:-$(dirname "$here")}"
export PHONE_FARM_DIR="$PF_DIR"
export SUPERVISOR="${SUPERVISOR:-$here/phone-farm-supervise.sh}"
if [[ -z "${ADB:-}" ]]; then
    for candidate in "${ANDROID_HOME:-}/platform-tools/adb" "${ANDROID_SDK_ROOT:-}/platform-tools/adb" \
        "$HOME/Library/Android/sdk/platform-tools/adb" "$HOME/.local/share/rom-profiles/platform-tools/adb" "$(command -v adb || true)"; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then ADB="$candidate"; break; fi
    done
fi
[[ -n "${ADB:-}" ]] || { echo "Không thấy adb: đặt ADB=/đường/dẫn/adb" >&2; exit 1; }
export ADB
command -v node >/dev/null || { echo "Cần Node 22: brew install node" >&2; exit 1; }
command -v tmux >/dev/null || echo "Chưa có tmux: xem trực tiếp và đổi profile chạy được, nhưng 'Chạy' tự động cần tmux (brew install tmux)." >&2
cd "$here"
exec node server.mjs
