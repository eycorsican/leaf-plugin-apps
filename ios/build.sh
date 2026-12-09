#!/usr/bin/env bash
#
# Builds the iOS plugin lab, a VPN: the Go plugin bundle and leaf-ffi for iOS,
# with the C SOCKS5 plugin linked in too, then the app and its PacketTunnel
# extension (where leaf runs) with xcodegen and xcodebuild. iOS loads no code
# it downloads, so leaf is built without plugin-fetch: every plugin its conf
# names is a builtin. The simulator builds but cannot run a packet tunnel;
# the VPN needs a device.
#
#   leaf-plugin-apps/ios/build.sh            for the simulator (Apple silicon)
#   leaf-plugin-apps/ios/build.sh run        and install and launch it on a booted simulator
#   DEVELOPMENT_TEAM=XXXXXXXXXX leaf-plugin-apps/ios/build.sh device
#                               for a device, signed with that team
#
# Needs Xcode, xcodegen, cbindgen, go, and the rust targets aarch64-apple-ios
# and aarch64-apple-ios-sim.

set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
build=$here/build
what=${1:-sim}
export IPHONEOS_DEPLOYMENT_TARGET=17.0

cd "$root"
scripts/build-go-bundle.sh ios

rust() { # <rust target> <go bundle dir> <sdk>
	LEAF_GO_BUNDLE_DIR=$root/target/go-bundle/ios/$2 \
		cargo build -p leaf-ffi --release --target "$1" --no-default-features \
		--features default-aws-lc,plugin-go-bundle,plugin-socks5-c
	mkdir -p "$build/lib/$3"
	cp "target/$1/release/libleaf.a" "$build/lib/$3/"
}
case "$what" in
sim | run) rust aarch64-apple-ios-sim sim-arm64 iphonesimulator ;;
device) rust aarch64-apple-ios iphoneos iphoneos ;;
*) echo "usage: $0 [sim|run|device]" >&2; exit 2 ;;
esac

mkdir -p "$build/include"
cbindgen --config leaf-ffi/cbindgen.toml leaf-ffi/src/lib.rs -o "$build/include/leaf.h" 2>/dev/null

# The dev server on manage (leaf-plugin-apps/dev-server/deploy-manage.sh): the app's
# default conf and test urls.
env_file=$here/../dev-server/out/manage.env
[ -f "$env_file" ] || { echo "deploy the dev server first: $env_file is missing" >&2; exit 1; }
# shellcheck disable=SC1090
. "$env_file"
IP=${MANAGE_IP:?$env_file has no MANAGE_IP; run deploy-manage.sh with it}
urls=(LAB_CONF_URL="https://$IP:8443/$PREFIX/ios.conf" LAB_TEST_URL="http://$IP:8080/$PREFIX/")

cd "$here"
xcodegen generate --quiet
if [ "$what" = device ]; then
	: "${DEVELOPMENT_TEAM:?set DEVELOPMENT_TEAM to sign for a device}"
	xcodebuild -project LeafPluginLab.xcodeproj -scheme LeafPluginLab -configuration Debug \
		-derivedDataPath "$build" -destination "generic/platform=iOS" \
		DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" -allowProvisioningUpdates "${urls[@]}" build \
		>"$build/xcodebuild.log" 2>&1 || true
	app=$build/Build/Products/Debug-iphoneos/LeafPluginLab.app
else
	xcodebuild -project LeafPluginLab.xcodeproj -scheme LeafPluginLab -configuration Debug \
		-derivedDataPath "$build" -destination "generic/platform=iOS Simulator" \
		ARCHS=arm64 "${urls[@]}" build \
		>"$build/xcodebuild.log" 2>&1 || true
	app=$build/Build/Products/Debug-iphonesimulator/LeafPluginLab.app
fi
grep -E "error:|warning: |BUILD (SUCCEEDED|FAILED)" "$build/xcodebuild.log" | sort -u || true
grep -q "BUILD SUCCEEDED" "$build/xcodebuild.log" || { echo "build failed; see $build/xcodebuild.log" >&2; exit 1; }
echo "built $app"
if [ "$what" = run ]; then
	xcrun simctl install booted "$app"
	xcrun simctl launch booted dev.leaf.pluginlab
fi
