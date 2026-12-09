#!/usr/bin/env bash
#
# Builds the macOS plugin lab: libleaf.a (leaf-ffi with plugin downloads, the
# development-only plugin-fetch-insecure feature and the Go plugin bundle) and
# leaf.h into build/, then the app with xcodebuild, into
# build/Build/Products/Debug/LeafPluginLab.app.
#
#   leaf-plugin-apps/macos/build.sh          build
#   leaf-plugin-apps/macos/build.sh run      build and open it
#
# Needs Xcode, xcodegen, cbindgen, cargo and go.

set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
build=$here/build
case "$(uname -m)" in
arm64) target=aarch64-apple-darwin ;;
*) target=x86_64-apple-darwin ;;
esac
export MACOSX_DEPLOYMENT_TARGET=13.0

cd "$root"
# cgo's C objects default to this machine's macOS; hold them to the app's.
CGO_CFLAGS="-O2 -g -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
	CGO_LDFLAGS="-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
	scripts/build-go-bundle.sh host
LEAF_GO_BUNDLE_DIR=$root/target/go-bundle/host \
	cargo build -p leaf-ffi --release --target "$target" --no-default-features \
	--features default-aws-lc,plugin-fetch-insecure,plugin-go-bundle,plugin-socks5-c

mkdir -p "$build/lib" "$build/include"
cp "target/$target/release/libleaf.a" "$build/lib/"
cbindgen --config leaf-ffi/cbindgen.toml leaf-ffi/src/lib.rs -o "$build/include/leaf.h" 2>/dev/null
cp leaf-plugins/go-bundle/include/leafgo_bundle.h "$build/include/"

cd "$here"
xcodegen generate --quiet
xcodebuild -project LeafPluginLab.xcodeproj -scheme LeafPluginLab -configuration Debug \
	-derivedDataPath "$build" -destination "platform=macOS" build \
	| grep -E "error|warning: |BUILD (SUCCEEDED|FAILED)" || true
[ -d "$build/Build/Products/Debug/LeafPluginLab.app" ] || { echo "build failed" >&2; exit 1; }
app=$build/Build/Products/Debug/LeafPluginLab.app
echo "built $app"
if [ "${1:-}" = run ]; then
	open "$app"
fi
