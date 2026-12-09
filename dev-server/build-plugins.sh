#!/usr/bin/env bash
#
# Builds the plugins the dev server hands out, into leaf-plugin-apps/dev-server/out/plugins:
# the shadowsocks plugin (Rust) and the Trojan, AnyTLS and ShadowTLS plugins
# (Go), for this Mac. The
# Android app downloads no plugin; it uses the ones linked into it.
#
# On Windows (Git Bash) it builds the Windows lab's instead: x64 DLLs named
# *-windows-x64.dll -- the lab is x64, as the NetFilter SDK has no ARM64
# nfapi.dll -- and the TLS plugin (Go) with them, which the Mac's app links
# in from the Go bundle. cgo needs a gcc for x86_64-w64-mingw32: WINDOWS_CC,
# else x86_64-w64-mingw32-gcc, else gcc if it is one.
#
# Run from anywhere; needs cargo and go.

set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=$here/out/plugins
mkdir -p "$out"
cd "$root"

case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*)
	cc=${WINDOWS_CC:-}
	if [ -z "$cc" ]; then
		if command -v x86_64-w64-mingw32-gcc >/dev/null; then
			cc=x86_64-w64-mingw32-gcc
		elif [ "$(gcc -dumpmachine 2>/dev/null)" = x86_64-w64-mingw32 ]; then
			cc=gcc
		else
			echo "no gcc for x86_64-w64-mingw32; set WINDOWS_CC" >&2
			exit 1
		fi
	fi
	echo "== windows x64 plugins"
	target=x86_64-pc-windows-msvc
	cargo build --release --target $target -p shadowsocks-cabi-rs
	cp "target/$target/release/shadowsocks_cabi_rs.dll" "$out/shadowsocks_cabi_rs-windows-x64.dll"
	for plugin in trojan anytls shadowtls tls; do
		(cd "leaf-plugins/$plugin-cabi-go" &&
			CGO_ENABLED=1 GOOS=windows GOARCH=amd64 CC="$cc" go build -trimpath -ldflags "-s -w" \
				-buildmode=c-shared -o "$out/${plugin}_cabi_go-windows-x64.dll" .)
	done
	rm -f "$out"/*.h
	ls -l "$out"
	exit 0
	;;
esac

host_ext=dylib
[ "$(uname -s)" = Darwin ] || host_ext=so

echo "== host plugins"
cargo build --release -p shadowsocks-cabi-rs
cp "target/release/libshadowsocks_cabi_rs.$host_ext" "$out/shadowsocks_cabi_rs-host.$host_ext"
for plugin in trojan anytls shadowtls; do
	(cd "leaf-plugins/$plugin-cabi-go" &&
		CGO_ENABLED=1 go build -trimpath -ldflags "-s -w" -buildmode=c-shared \
			-o "$out/${plugin}_cabi_go-host.$host_ext" .)
done
rm -f "$out"/*.h

ls -l "$out"
