#!/usr/bin/env bash
#
# Builds the Windows plugin lab (in Git Bash): the app, for x86_64 -- the
# NetFilter SDK ships nfapi.dll for x64 and x86 only, so on an ARM64 machine
# the lab runs under emulation, while the driver is ARM64 -- into
# build/LeafPluginLab.exe, with the SDK's nfapi.dll (its C API) beside it.
#
#   leaf-plugin-apps/windows/build.sh          build
#   leaf-plugin-apps/windows/build.sh run      build and start it (it asks to be elevated
#                                 from the window; nf needs that)
#
# NFSDK names the NetFilter SDK: its zip, or the directory it unzips to
# (default: the newest C:/opt/nfsdk-*.zip). NF_DRIVER names its driver, which
# the app puts for {NF_DRIVER} in a conf; by default, the name of the SDK's
# one driver file (<name>.sys). The defaults for the conf and
# test urls come from the dev server on manage, as dev-server/out/manage.env
# has them; without it, from a dev server on this machine.
#
# Needs cargo with the x86_64-pc-windows-msvc target and Visual Studio's x64
# tools.

set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
build=$here/build
target=x86_64-pc-windows-msvc
mkdir -p "$build"

# The SDK: a directory, or a zip unpacked into build/.
sdk=${NFSDK:-$(ls -t /c/opt/nfsdk-*.zip 2>/dev/null | head -1 || true)}
[ -n "$sdk" ] || { echo "set NFSDK to the NetFilter SDK's zip or directory" >&2; exit 1; }
if [ -f "$sdk" ]; then
	rm -rf "$build/nfsdk"
	mkdir -p "$build/nfsdk"
	unzip -q "$sdk" -d "$build/nfsdk"
	sdk=$build/nfsdk
fi
nfapi=$(find "$sdk" -path '*c_api/x64/nfapi.dll' | head -1)
[ -n "$nfapi" ] || { echo "no c_api/x64/nfapi.dll in $sdk" >&2; exit 1; }
if [ -z "${NF_DRIVER:-}" ]; then
	drivers=$(find "$sdk" -iname '*.sys' -exec basename {} .sys \; | sort -fu)
	[ "$(printf '%s\n' "$drivers" | grep -c .)" = 1 ] ||
		{ echo "set NF_DRIVER: the SDK's drivers are: ${drivers:-none}" >&2; exit 1; }
	NF_DRIVER=$drivers
fi
export LAB_NF_DRIVER=$NF_DRIVER

# The dev server on manage (leaf-plugin-apps/dev-server/deploy-manage.sh): the app's
# default conf and test urls.
env_file=$here/../dev-server/out/manage.env
if [ -f "$env_file" ]; then
	# shellcheck disable=SC1090
	. "$env_file"
	ip=${MANAGE_IP:?$env_file has no MANAGE_IP; run deploy-manage.sh with it}
	export LAB_CONF_URL="https://$ip:8443/$PREFIX/windows.conf"
	export LAB_TEST_URL="http://$ip:8080/$PREFIX/"
fi

cd "$here"
cargo build --release --target $target
cp "target/$target/release/LeafPluginLab.exe" "$build/"
cp "$nfapi" "$build/"
echo "built $build/LeafPluginLab.exe"
if [ "${1:-}" = run ]; then
	"$build/LeafPluginLab.exe" &
fi
