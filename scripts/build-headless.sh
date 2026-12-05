#!/bin/bash
set -euo pipefail

# Builds the window-less core (the same code on Linux and macOS) that the web page drives:
#   .build/phone-farm-headless/{PhoneFarm, Resources/...}
# Linux builds natively; macOS builds natively too (PHONE_FARM_HEADLESS=1, no SwiftUI). Needs JDK + Android SDK
# (KeyboardReader.dex) and Rust (gnirehtet relay), like build-app.sh.
cd "$(dirname "$0")/.."
export PHONE_FARM_OUT="${PHONE_FARM_OUT:-$PWD/.build/phone-farm-headless}"
export PHONE_FARM_NATIVE=1
exec scripts/build-linux.sh
