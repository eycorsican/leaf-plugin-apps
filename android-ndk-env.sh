# Sourced, not run: exports what cargo and cgo need to build for Android with
# the NDK. Needs NDK_HOME (or ANDROID_NDK_HOME); with neither, the newest NDK
# under ~/Library/Android/sdk/ndk or $ANDROID_HOME/ndk is used.

if [ -z "${NDK_HOME:-}" ]; then
	NDK_HOME=${ANDROID_NDK_HOME:-}
fi
if [ -z "$NDK_HOME" ]; then
	for sdk in "${ANDROID_HOME:-}" "$HOME/Library/Android/sdk" "$HOME/Android/Sdk"; do
		if [ -n "$sdk" ] && [ -d "$sdk/ndk" ]; then
			NDK_HOME=$sdk/ndk/$(ls "$sdk/ndk" | sort -V | tail -1)
			break
		fi
	done
fi
if [ -z "$NDK_HOME" ] || [ ! -d "$NDK_HOME" ]; then
	echo "no Android NDK found; set NDK_HOME" >&2
	return 1 2>/dev/null || exit 1
fi
export NDK_HOME ANDROID_NDK_HOME="$NDK_HOME" ANDROID_NDK_ROOT="$NDK_HOME"

ANDROID_API=${ANDROID_API:-21}
_host=$(uname -s | tr '[:upper:]' '[:lower:]')
NDK_PREBUILT=$NDK_HOME/toolchains/llvm/prebuilt/$_host-x86_64
[ -d "$NDK_PREBUILT" ] || NDK_PREBUILT=$NDK_HOME/toolchains/llvm/prebuilt/$_host-$(uname -m)
NDK_BIN=$NDK_PREBUILT/bin
export NDK_PREBUILT NDK_BIN

# android_env <rust target>: the per-target variables cargo, cc-rs and bindgen read.
android_env() {
	case "$1" in
	aarch64-linux-android) _clang=aarch64-linux-android$ANDROID_API-clang ;;
	armv7-linux-androideabi) _clang=armv7a-linux-androideabi$ANDROID_API-clang ;;
	x86_64-linux-android) _clang=x86_64-linux-android$ANDROID_API-clang ;;
	*) echo "unknown Android target $1" >&2; return 1 ;;
	esac
	_t=$(echo "$1" | tr '-' '_')
	_T=$(echo "$_t" | tr '[:lower:]' '[:upper:]')
	export "CC_$_t=$NDK_BIN/$_clang"
	export "AR_$_t=$NDK_BIN/llvm-ar"
	export "CARGO_TARGET_${_T}_LINKER=$NDK_BIN/$_clang"
	export "BINDGEN_EXTRA_CLANG_ARGS_$_t=--sysroot=$NDK_PREBUILT/sysroot"
	# 16 KB pages: Android 15+ devices may use them, and NDK r27 still links
	# for 4 KB unless told. Applies to cargo and to cgo builds alike.
	export "CARGO_TARGET_${_T}_RUSTFLAGS=-C link-arg=-Wl,-z,max-page-size=16384"
	export CGO_LDFLAGS="-Wl,-z,max-page-size=16384"
}

# abi_target <android abi>: the rust target for it.
abi_target() {
	case "$1" in
	arm64-v8a) echo aarch64-linux-android ;;
	armeabi-v7a) echo armv7-linux-androideabi ;;
	x86_64) echo x86_64-linux-android ;;
	*) echo "unknown ABI $1" >&2; return 1 ;;
	esac
}

# abi_go <android abi>: GOARCH (and GOARM) for it.
abi_go() {
	case "$1" in
	arm64-v8a) echo "GOARCH=arm64" ;;
	armeabi-v7a) echo "GOARCH=arm GOARM=7" ;;
	x86_64) echo "GOARCH=amd64" ;;
	esac
}
