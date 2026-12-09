#!/usr/bin/env bash
#
# Builds what the Android plugin lab links: libleaf.so (leaf-ffi with the
# plugin host and the plugins linked in -- the Go bundle's and the C SOCKS5
# one -- but no plugin downloads, which an app on Google Play may not use) and
# libleafgo.so (the bundle) into
# app/src/main/jniLibs/<abi>/, and leaf.h and leafgo_bundle.h into
# app/src/main/cpp/include/. Run it before the first gradle build, and again
# after changing leaf.
#
# ABIS picks the ABIs (default arm64-v8a, which phones and the emulator on an
# Apple Silicon Mac both are); give gradle the same list, -Pabis=a,b.
#
# Needs cargo, go, cbindgen and the Android NDK (NDK_HOME, or the newest one
# under the Android SDK).

set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
abis=${ABIS:-arm64-v8a}
jni=$here/app/src/main/jniLibs
include=$here/app/src/main/cpp/include

# shellcheck source=../android-ndk-env.sh
. "$root/leaf-plugin-apps/android-ndk-env.sh"
cd "$root"
NDK_HOME=$NDK_HOME scripts/build-go-bundle.sh android

for abi in $abis; do
	target=$(abi_target "$abi")
	rustup target add "$target" >/dev/null
	android_env "$target"
	echo "== libleaf.so for $abi"
	LEAF_GO_BUNDLE_DIR=$root/target/go-bundle/android/$abi \
		cargo build -p leaf-ffi --release --target "$target" --no-default-features \
		--features default-aws-lc,plugin-go-bundle,plugin-socks5-c
	mkdir -p "$jni/$abi"
	"$NDK_BIN/llvm-strip" --strip-unneeded -o "$jni/$abi/libleaf.so" \
		"target/$target/release/libleaf.so"
	cp "target/go-bundle/android/$abi/libleafgo.so" "$jni/$abi/"
done

mkdir -p "$include"
cbindgen --config leaf-ffi/cbindgen.toml leaf-ffi/src/lib.rs -o "$include/leaf.h" 2>/dev/null
cp leaf-plugins/go-bundle/include/leafgo_bundle.h "$include/"
ls -l "$jni"/*/
