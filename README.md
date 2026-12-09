# Plugin lab apps

Four development apps, for macOS, Windows, Android and iOS, that exercise
leaf's plugins end to end: fetch a conf from a dev server, run leaf on it with
the plugins it names, and send a request through it. On macOS the request goes
to leaf's SOCKS inbound. Windows captures the machine's traffic with leaf's nf
inbound (the NetFilter SDK driver), and Android and iOS run leaf as a VPN;
those three send the request as any app would. The conf is editable in each.

| app     | plugins                                   | conf          |
|---------|-------------------------------------------|---------------|
| macOS   | downloaded (url=) and builtin             | `macos.conf`  |
| Windows | downloaded (x64 DLLs), and builtin `socks5-c` | `windows.conf` |
| Android | builtin only: an app on Google Play may not load code it downloads | `android.conf` |
| iOS     | builtin only: iOS runs no code outside the signed app | `ios.conf` |

The builtins are the Go bundle's `anytls`, `shadowtls`, `tls-go` and
`trojan-go`, and the C plugin `socks5-c`. The macOS app also links leaf-ffi
with `plugin-fetch-insecure`, which lets `PLUGIN_FETCH_INSECURE=1` turn off
certificate checks for plugin downloads (development only; not in any default
feature set).

## Dev server

On a Linux host of yours (called manage here), deployed from here:

    MANAGE_HOST=<ssh host> MANAGE_IP=<public ip> \
        leaf-plugin-apps/dev-server/deploy-manage.sh     # the first time
    leaf-plugin-apps/dev-server/deploy-manage.sh [deploy|status|remove]
    SKIP_BUILD=1 leaf-plugin-apps/dev-server/deploy-manage.sh     # reuse the last build

`MANAGE_HOST` is what ssh connects to (passwordless sudo there), `MANAGE_IP`
the address the apps use; both are kept in `out/manage.env` for the next run
and for the iOS and Windows builds. It serves, under a random path prefix (in
`out/manage.env` too, never to be
committed):

- `https://<ip>:8443/<prefix>/`: the plugins and the confs `macos.conf`,
  `macos-redirect.conf`, `android.conf`, `ios.conf` and, when out/plugins has
  the Windows DLLs, `windows.conf`.
- leaf, for `SS` (8388), `Trojan` (8389) and `Socks5C` (8390).
- sing-box, for `AnyTLS` (8391), `ShadowTLS` (8392, a chain of the shadowtls
  plugin and ss) and `TrojanTLS` (8394, a chain of tls-go and trojan-go).
- `http://<ip>:8080/<prefix>/`: the test page, which says whether a request
  came through a proxy.

`leaf-plugin-apps/dev-server/run.sh` runs the same on this machine (without sing-box), for
`https://127.0.0.1:8443`.

## macOS

    leaf-plugin-apps/macos/build.sh run

Needs Xcode, xcodegen and cbindgen. Data lives in
`~/Library/Application Support/LeafPluginLab`.

## Windows

    leaf-plugin-apps/dev-server/build-plugins.sh   # the x64 plugin DLLs, into dev-server/out/plugins
    leaf-plugin-apps/windows/build.sh run          # NFSDK=<the SDK's zip or directory> [NF_DRIVER=<driver name>]

In Git Bash. The app is Rust (egui), linking the `leaf` crate with
`inbound-nf` and `plugin-fetch-insecure`, and with the C `socks5-c` compiled
in. It is built for x86_64 even on an ARM64 machine, which runs it under
emulation: the NetFilter SDK has no ARM64 `nfapi.dll`. Go builds its
libraries with a GNU toolchain, which an MSVC target cannot link, so the Go
bundle is not linked in; the Go plugins, `tls-go` included, are downloaded as
DLLs like the shadowsocks one. build-plugins.sh builds them on Windows, with a
MinGW gcc for cgo; deploy-manage.sh, which runs on the Mac, serves them and
`windows.conf` once they are copied into its `out/plugins`.

The driver has to be installed once, elevated, from the SDK: on x64,
`install_nfsdk_driver_x64.bat`; on ARM64, the same steps with
the ARM64 driver in `setup\driver_arm64` (the bat copies the x64 one). Its
name is what the conf's `nf = {NF_DRIVER}, {NFAPI}` names: build.sh takes it
from `NF_DRIVER`, or else from the SDK's driver file, and the app puts it for
`{NF_DRIVER}` and the `nfapi.dll` beside it (the SDK's `c_api\x64` one, whose
exports are plain C) for `{NFAPI}`. Opening the driver needs the app elevated: the
window offers to restart it so.

While leaf runs, nf hands it every TCP connection and UDP datagram of the
machine except leaf's own (the driver leaves a local proxy's connections
alone) and loopback ones, and FakeDNS answers every name
(`always-fake-ip = *`). The test request is made by `curl.exe`, a process of
its own, so nf captures it as it would any app's; "经 SOCKS" sends it to the
SOCKS inbound instead. The test url must not be on loopback, which nf does
not capture. Stopping leaf flushes Windows' DNS cache, which would otherwise
keep the fake addresses. Data lives in `%LOCALAPPDATA%\LeafPluginLab`.

## Android

    leaf-plugin-apps/android/build-native.sh       # libleaf.so + libleafgo.so into jniLibs
    cd leaf-plugin-apps/android && ./gradlew installDebug

`ABIS` (default `arm64-v8a`) picks the ABIs; pass the same list to gradle as
`-Pabis=...`.

The Android app is a VPN too, through `VpnService`: `LeafVpnService`
establishes a TUN device (172.19.0.1/30, default route, DNS 172.19.0.2) and
runs leaf on it in the app's process, with `tun-fd` and, unless the conf says
otherwise, `always-fake-ip = *` and a DNS server added to [General]. The app
leaves itself out of the VPN (`addDisallowedApplication`), so leaf's own
connections go straight to the network; the app's test request therefore goes
through leaf's SOCKS inbound, while other apps' traffic goes through the VPN.
The first connect asks for the VPN permission; for an emulator or a test
device, `adb shell appops set dev.leaf.pluginlab ACTIVATE_VPN allow` grants it
without the dialog. While it is on, all of the device's traffic goes through
the lab's servers.

## iOS

    leaf-plugin-apps/ios/build.sh                  # for the simulator (Apple silicon)
    DEVELOPMENT_TEAM=<team id> leaf-plugin-apps/ios/build.sh device
    xcrun devicectl device install app --device <udid> \
        leaf-plugin-apps/ios/build/Build/Products/Debug-iphoneos/LeafPluginLab.app

The iOS app is a VPN. leaf runs in its PacketTunnel extension, on the utun
device iOS opens for the tunnel. The extension adds `tun-fd` to the conf's
[General], and, unless the conf says otherwise, FakeDNS for every name
(`always-fake-ip = *`) and a DNS server. The app manages the VPN
configuration, connects and disconnects it, shows the plugin outbounds'
states and leaf's log (both fetched from the extension by message), and sends
the test request as any app would. The conf goes to the extension in the
start options, and is kept in the VPN configuration for a start from
Settings. The simulator builds but cannot run a packet tunnel, so the VPN
needs a device.

Needs Xcode, xcodegen, cbindgen, go and the rust targets `aarch64-apple-ios`
and `aarch64-apple-ios-sim`. The device build is signed with the team
DEVELOPMENT_TEAM names (your Apple developer team id); automatic signing registers the Network Extension capability.
build.sh reads the dev server's prefix from `dev-server/out/manage.env` and
writes the default conf and test urls into Info.plist.

The first time, iOS asks the user to allow the app online (on a phone sold in
China) and to add the VPN configuration. While the VPN is on, all of the
phone's traffic goes through the lab's servers. The extension's log is
`Library/Caches/leaf.log` in its container:

    xcrun devicectl device copy from --device <udid> --domain-type appDataContainer \
        --domain-identifier dev.leaf.pluginlab.tunnel --source Library/Caches/leaf.log \
        --destination leaf.log

## Self-test

Each app can repeat what a person does on its screen: load the conf (on macOS
and Windows, also empty the cache and download), then for each proxy and chain
start leaf, check its plugin outbounds are ready, fetch the test page and
stop. It exits or logs SELFTEST PASSED or SELFTEST FAILED.

    LeafPluginLab.app/Contents/MacOS/LeafPluginLab --selftest <conf url> <test url>
    leaf-plugin-apps/windows/build/LeafPluginLab.exe --selftest [<conf url> <test url>] [--via socks]
    adb shell am start -S -n dev.leaf.pluginlab/.MainActivity \
        --es selftest <conf url> --es testurl <test url>
    adb logcat -s PluginLabSelfTest
    xcrun devicectl device process launch --device <udid> --console \
        --terminate-existing dev.leaf.pluginlab --selftest

On Android and iOS it connects the VPN for each proxy, and the test page has
to say the request came through the proxy (on Android the request goes
through the SOCKS inbound, the app being outside its VPN). Android needs the VPN permission
already (see above). iOS needs an unlocked phone that stays unlocked, as a
locked one suspends the app; its urls default to manage's.

On Windows the test page has to say the same, with nf capturing curl.exe's
request; that needs the shell it runs in elevated. `--via socks` takes the nf
line out of the conf and fetches through the SOCKS inbound, without elevation.
The lines also go to `selftest.log` in the data directory.

Options, to test a few proxies harder: macOS, Windows and iOS take `--only A,B`,
`--repeat N` and `--also-url <url>` (iOS also `--loglevel trace`); Android takes `--es only A,B`,
`--ei repeat N` and `--es alsourl <url>`. The extra url is fetched with each
round, a site on the internet say.
