#!/bin/bash
set -euo pipefail

# Lays out the web page and its core in one folder, the same way on Linux and macOS:
#   DIR/{PhoneFarm, Resources/, remote/{server.mjs, public/, start-local.sh, scrcpy-server, phone-farm-supervise.sh}}
# DIR defaults to ~/phone-farm-browse (where the run supervisor looks for it). Build first: scripts/build-headless.sh
# (or scripts/build-linux.sh). Then:  DIR/remote/start-local.sh
cd "$(dirname "$0")/.."
dir="${1:-$HOME/phone-farm-browse}"
package="${PHONE_FARM_PACKAGE:-}"
if [[ -z "$package" ]]; then
    for candidate in .build/phone-farm-headless .build/phone-farm-linux; do
        if [[ -x "$candidate/PhoneFarm" ]]; then package="$candidate"; break; fi
    done
fi
[[ -n "$package" && -x "$package/PhoneFarm" ]] || { echo "Chưa build: chạy scripts/build-headless.sh trước." >&2; exit 1; }
mkdir -p "$dir/remote"
# Keep the previous binary next to the new one, like the Linux box does by hand.
if [[ -f "$dir/PhoneFarm" ]]; then cp -p "$dir/PhoneFarm" "$dir/PhoneFarm.prev"; fi
cp "$package/PhoneFarm" "$dir/PhoneFarm.new" && mv "$dir/PhoneFarm.new" "$dir/PhoneFarm"
rm -rf "$dir/Resources" && cp -R "$package/Resources" "$dir/Resources"
cp remote/server.mjs remote/start-local.sh remote/phone-farm-supervise.sh "$dir/remote/"
rm -rf "$dir/remote/public" && cp -R remote/public "$dir/remote/public"
chmod +x "$dir/remote/start-local.sh" "$dir/remote/phone-farm-supervise.sh"
# scrcpy's server jar must match the version in server.mjs (5.0.1). Homebrew's scrcpy ships it on macOS.
if [[ ! -f "$dir/remote/scrcpy-server" ]]; then
    for candidate in /opt/homebrew/share/scrcpy/scrcpy-server /usr/local/share/scrcpy/scrcpy-server /usr/share/scrcpy/scrcpy-server; do
        if [[ -f "$candidate" ]]; then cp "$candidate" "$dir/remote/scrcpy-server"; break; fi
    done
fi
[[ -f "$dir/remote/scrcpy-server" ]] || echo "Chưa có scrcpy-server (màn hình trực tiếp cần nó): brew install scrcpy, rồi chạy lại." >&2
echo "$dir"
