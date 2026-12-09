#!/usr/bin/env bash
#
# The plugin lab's development server, on this machine:
#
#   https://<this machine>:8443/   the Mac's plugins, over https with a
#                                  certificate from a CA made for the run, and
#                                  the confs: macos.conf, which downloads them,
#                                  and android.conf, which uses only builtins
#   <this machine>:8388-8390       a stock leaf server: shadowsocks, Trojan and SOCKS5,
#                                  which the plugins talk to
#   http://127.0.0.1:8080/         a page to fetch through the proxy, as the
#                                  leaf server sees it
#
# The macOS app downloads the plugins with certificate checks off, which only a
# build with leaf-ffi's plugin-fetch-insecure feature can do. The Android app
# downloads no plugin.
#
# Environment:
#   SKIP_BUILD=1      reuse the plugins and binaries built last time
#   MODE=slow         how the plugin downloads behave: ok (default), slow,
#                     corrupt, stall, missing -- to watch progress and failures
#   ANDROID_HOST=ip   the address an Android device reaches this machine at:
#                     10.0.2.2 (the emulator, default), or this machine's
#                     address on the LAN for a phone

set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=$here/out
plugins=$out/plugins
mode=${MODE:-ok}
android_host=${ANDROID_HOST:-10.0.2.2}
host_ext=dylib
[ "$(uname -s)" = Darwin ] || host_ext=so

cd "$root"
if [ "${SKIP_BUILD:-}" != 1 ]; then
	"$here/build-plugins.sh"
	cargo build --release -p leaf-cli
	cargo build --release -p leaf-e2e --bin leaf-plugin-verify
fi
leaf=$root/target/release/leaf
verify=$root/target/release/leaf-plugin-verify

# The Go bundle's JSON args, base64 for conf, with the local password.
args_filled() { # <template> -> stdout
	python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from plugin_args import render_plugin_args; print(render_plugin_args(open(sys.argv[2]).read(), "dev-password"), end="")' "$here" "$1"
}
args_filled "$here/client.conf.in" >"$out/client.conf.in"

render() { # <out> <base url> <server address>
	"$verify" render "$out/client.conf.in" "$1" --base-url "$2" \
		--file "ss=$plugins/shadowsocks_cabi_rs-host.$host_ext" \
		--file "trojan=$plugins/trojan_cabi_go-host.$host_ext" \
		--file "anytls=$plugins/anytls_cabi_go-host.$host_ext" \
		--file "shadowtls=$plugins/shadowtls_cabi_go-host.$host_ext" >/dev/null
	sed -i.bak "s/SERVER/$3/g" "$1" && rm -f "$1.bak"
	echo "rendered $1"
}
render "$out/macos.conf" https://127.0.0.1:8443 127.0.0.1
# Android downloads no plugin: its conf names only the ones linked into the app.
args_filled "$here/client-android.conf.in" | sed "s/SERVER/$android_host/g" >"$out/android.conf"
echo "rendered $out/android.conf"
# The iOS simulator shares the Mac's network, so it reaches the server here.
args_filled "$here/client-android.conf.in" | sed "s/SERVER/127.0.0.1/g" >"$out/ios.conf"
echo "rendered $out/ios.conf"

pids=()
cleanup() {
	for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
	wait 2>/dev/null || true
}
trap cleanup EXIT INT TERM

python3 -m http.server 8080 --bind 0.0.0.0 --directory "$here/www" >"$out/origin.log" 2>&1 &
pids+=($!)
"$leaf" -c "$here/server.json" >"$out/leaf-server.log" 2>&1 &
pids+=($!)
echo "leaf server log: $out/leaf-server.log"
echo

names=(--name 10.0.2.2)
[ "$android_host" = 10.0.2.2 ] || names+=(--name "$android_host")
files=("$plugins"/*-host.*)
"$verify" serve "${files[@]}" --also "$out/macos.conf" --also "$out/android.conf" --also "$out/ios.conf" \
	--bind 0.0.0.0 "${names[@]}" --port 8443 --mode "$mode" --ca-out "$out/plugin-ca.pem" &
serve=$!
pids+=("$serve")
wait "$serve"
