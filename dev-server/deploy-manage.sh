#!/usr/bin/env bash
#
# Deploys the dev server to a Linux host of yours (called manage here), so
# that the lab apps can test plugin downloads against a server on the internet
# rather than this Mac:
#
#   https://<ip>:8443/<prefix>/...   the plugins and the confs, behind a random
#                                    path prefix; nothing is served at / and
#                                    there is no listing
#   <ip>:8388 (shadowsocks), <ip>:8389 (trojan), <ip>:8390 (socks5)
#                                    leaf
#   <ip>:8391 (anytls), <ip>:8392 (shadowtls v3), <ip>:8394 (trojan over tls)
#                                    sing-box, for the Go bundle's anytls,
#                                    shadowtls and tls-go; same password, same
#                                    limits
#                                    the proxy server the confs point at, with
#                                    a random password; it will not connect to
#                                    the host itself or any private network,
#                                    except to the test page
#   http://<ip>:8080/<prefix>/       the test page, behind the prefix too; it
#                                    says whether the request came through the
#                                    proxy or straight from the client, so a
#                                    failover group's choice shows
#
# Confs served (all under the prefix):
#   macos.conf             plugins downloaded directly, and builtin ones
#   macos-redirect.conf    ss through an https redirect (followed), trojan
#                          through a redirect to http (refused)
#   android.conf           builtin plugins only: Android downloads none
#   ios.conf               the same, for iOS, which downloads none either
#   windows.conf           macos.conf for Windows: the nf inbound, the plugins
#                          as x64 DLLs (builtin= falls back to the url)
#   windows-redirect.conf  macos-redirect.conf for Windows
#                          (both only when out/plugins has the DLLs, which
#                          build-plugins.sh builds on Windows)
#
#   MANAGE_HOST=<ssh host> MANAGE_IP=<public ip> \
#       leaf-plugin-apps/dev-server/deploy-manage.sh      the first time
#   leaf-plugin-apps/dev-server/deploy-manage.sh          build, upload, (re)start
#   SKIP_BUILD=1 leaf-plugin-apps/dev-server/deploy-manage.sh
#   leaf-plugin-apps/dev-server/deploy-manage.sh status   the services and the urls
#   leaf-plugin-apps/dev-server/deploy-manage.sh remove   stop and remove everything
#
# MANAGE_HOST is what ssh and scp connect to (a Host in ~/.ssh/config, or
# user@address), with passwordless sudo there; MANAGE_IP is the address the
# apps reach it at. Both are kept in out/manage.env (mode 600, never
# committed), with the prefix and the password, which are generated once;
# set either again to change it, delete the file to get a new prefix and
# password.

set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
remote=/opt/leaf-dev-server
out=$here/out
stage=$out/manage
state=$out/manage.env
target=x86_64-unknown-linux-gnu
units="leaf-dev-plugins leaf-dev-proxy leaf-dev-testpage leaf-dev-singbox"

mkdir -p "$out"
given_host=${MANAGE_HOST:-}
given_ip=${MANAGE_IP:-}
if [ ! -f "$state" ]; then
	umask 077
	printf 'PREFIX=%s\nPASSWORD=%s\n' "$(openssl rand -hex 16)" \
		"$(openssl rand -base64 33 | tr -d '/+=\n')" >"$state"
	umask 022
fi
# shellcheck disable=SC1090
. "$state"
# What was given now wins over what was kept, and is kept for next time.
MANAGE_HOST=${given_host:-${MANAGE_HOST:-}}
MANAGE_IP=${given_ip:-${MANAGE_IP:-}}
: "${MANAGE_HOST:?set MANAGE_HOST to the ssh host to deploy to}"
: "${MANAGE_IP:?set MANAGE_IP to the address the apps reach it at}"
umask 077
{
	grep -vE '^MANAGE_(HOST|IP)=' "$state" || true
	printf 'MANAGE_HOST=%s\nMANAGE_IP=%s\n' "$MANAGE_HOST" "$MANAGE_IP"
} >"$state.new"
mv "$state.new" "$state"
umask 022
host=$MANAGE_HOST
ip=$MANAGE_IP

urls() {
	echo "confs:"
	for c in macos macos-redirect android ios windows windows-redirect; do
		echo "  https://$ip:8443/$PREFIX/$c.conf"
	done
	echo "test url (in the app): http://$ip:8080/$PREFIX/"
}

case "${1:-deploy}" in
status)
	ssh "$host" "systemctl --no-pager --lines=0 status $units; ufw status | grep leaf-dev"
	urls
	exit 0
	;;
remove)
	ssh "$host" bash -s <<EOF
set -e
systemctl disable --now $units 2>/dev/null || true
for u in $units; do rm -f /etc/systemd/system/\$u.service; done
systemctl daemon-reload
for rule in 8443/tcp 8388 8389/tcp 8390/tcp 8391/tcp 8392/tcp 8394/tcp 8080/tcp; do ufw delete allow \$rule >/dev/null 2>&1 || true; done
rm -rf $remote /var/lib/private/leaf-dev-server /var/lib/leaf-dev-server
EOF
	echo "removed from $host"
	exit 0
	;;
deploy) ;;
*)
	echo "usage: $0 [deploy|status|remove]" >&2
	exit 2
	;;
esac

if [ "${SKIP_BUILD:-}" != 1 ]; then
	"$here/build-plugins.sh"
	# zig as the C compiler and linker for Linux. cc-rs passes a rust target
	# triple zig does not parse, so the wrappers drop it.
	zigcc=$out/zigcc
	mkdir -p "$zigcc"
	for pair in cc:cc cxx:c++; do
		cat >"$zigcc/${pair%%:*}" <<EOF
#!/bin/bash
args=()
for a in "\$@"; do case "\$a" in --target=*) ;; *) args+=("\$a") ;; esac; done
exec zig ${pair##*:} -target x86_64-linux-gnu.2.28 "\${args[@]}"
EOF
	done
	printf '#!/bin/sh\nexec zig ar "$@"\n' >"$zigcc/ar"
	chmod +x "$zigcc"/*
	(cd "$root" &&
		CC_x86_64_unknown_linux_gnu=$zigcc/cc CXX_x86_64_unknown_linux_gnu=$zigcc/cxx \
			AR_x86_64_unknown_linux_gnu=$zigcc/ar \
			CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER=$zigcc/cc \
			cargo build --release --target $target -p leaf-cli -p leaf-e2e \
			--bin leaf --bin leaf-plugin-verify)
fi

# sing-box, from the source the e2e suite tests against (its fixture's tag).
singbox=$out/sing-box-linux-amd64
if [ ! -x "$singbox" ]; then
	src=$root/target/e2e-upstream/upstream-sing-box-v1.14.4/src
	[ -d "$src" ] || { echo "build the e2e upstream fixtures first (sing-box v1.14.4)" >&2; exit 1; }
	(cd "$src" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags "-s -w" \
		-o "$singbox" ./cmd/sing-box)
fi
# The certificate sing-box's TLS inbounds present; the clients do not check it.
if [ ! -f "$out/singbox-cert.pem" ]; then
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
		-subj /CN=lab.leaf -addext subjectAltName=DNS:lab.leaf \
		-keyout "$out/singbox-key.pem" -out "$out/singbox-cert.pem" 2>/dev/null
fi

rm -rf "$stage"
mkdir -p "$stage/plugins" "$stage/confs"
cp "$root/target/$target/release/leaf" "$root/target/$target/release/leaf-plugin-verify" "$stage/"
cp "$singbox" "$stage/sing-box"
cp "$out/singbox-cert.pem" "$out/singbox-key.pem" "$stage/"
# The Mac and Windows download plugins; Android and iOS use the ones linked
# into the app. The Windows DLLs are built on Windows (build-plugins.sh there).
cp "$out"/plugins/*-host.* "$stage/plugins/"
cp "$out"/plugins/*-windows-x64.dll "$stage/plugins/" 2>/dev/null || echo "no Windows plugins in $out/plugins: no windows.conf"

python3 - "$here" "$stage" "$ip" "$PREFIX" "$PASSWORD" <<'EOF'
import base64, hashlib, json, os, sys
here, stage, ip, prefix, password = sys.argv[1:]
sys.path.insert(0, here)
from plugin_args import render_plugin_args
plugins = os.path.join(stage, "plugins")
base = f"https://{ip}:8443/{prefix}"
template = open(os.path.join(here, "client.conf.in")).read()

def line(file, route=""):
    data = open(os.path.join(plugins, file), "rb").read()
    return (f"url={base}/{route}{file}, sha256={hashlib.sha256(data).hexdigest()}, "
            f"size={len(data)}")

def conf(ss, trojan, ss_route="", trojan_route=""):
    text = template
    text = text.replace("{{ss}}", line(ss, ss_route))
    text = text.replace("{{trojan}}", line(trojan, trojan_route))
    text = text.replace("{{anytls}}", line("anytls_cabi_go-host.dylib"))
    text = text.replace("{{shadowtls}}", line("shadowtls_cabi_go-host.dylib"))
    text = render_plugin_args(text, password)
    text = text.replace("SERVER", ip).replace("dev-password", password)
    return text

ss, trojan = "shadowsocks_cabi_rs-host.dylib", "trojan_cabi_go-host.dylib"
open(os.path.join(stage, "confs", "macos.conf"), "w").write(conf(ss, trojan))
# ss: an https redirect, which a download follows; trojan: a redirect to plain
# http, which it refuses.
open(os.path.join(stage, "confs", "macos-redirect.conf"), "w").write(
    conf(ss, trojan, "redirect/", "redirect-to-http/"))
# Android and iOS: builtin plugins only, nothing to download.
android = open(os.path.join(here, "client-android.conf.in")).read()
android = render_plugin_args(android, password)
android = android.replace("SERVER", ip).replace("dev-password", password)
open(os.path.join(stage, "confs", "android.conf"), "w").write(android)
# iOS loads no code it downloads either: the same conf.
open(os.path.join(stage, "confs", "ios.conf"), "w").write(android)
# Windows: the macOS confs with the nf inbound, and every plugin but socks5-c
# downloaded, as x64 DLLs; only when they were built (on Windows) and copied
# into out/plugins.
def windows_conf(ss_route="", trojan_route=""):
    text = open(os.path.join(here, "client-windows.conf.in")).read()
    dll = lambda name: f"{name}-windows-x64.dll"
    text = text.replace("{{ss}}", line(dll("shadowsocks_cabi_rs"), ss_route))
    text = text.replace("{{trojan}}", line(dll("trojan_cabi_go"), trojan_route))
    text = text.replace("{{anytls}}", line(dll("anytls_cabi_go")))
    text = text.replace("{{shadowtls}}", line(dll("shadowtls_cabi_go")))
    text = text.replace("{{tls-go}}", line(dll("tls_cabi_go")))
    text = render_plugin_args(text, password)
    return text.replace("SERVER", ip).replace("dev-password", password)

if os.path.exists(os.path.join(plugins, "shadowsocks_cabi_rs-windows-x64.dll")):
    open(os.path.join(stage, "confs", "windows.conf"), "w").write(windows_conf())
    open(os.path.join(stage, "confs", "windows-redirect.conf"), "w").write(
        windows_conf("redirect/", "redirect-to-http/"))

# The proxy server. It reaches the internet and the test page, and nothing
# else of the host's or of any private network.
blocked = ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
           "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/3",
           f"{ip}/32", "::/128", "::1/128", "fc00::/7", "fe80::/10", "ff00::/8"]
server = {
    "log": {"level": "info", "output": "console"},
    "inbounds": [
        {"tag": "ss-in", "protocol": "shadowsocks", "address": "0.0.0.0", "port": 8388,
         "settings": {"method": "aes-128-gcm", "password": password}},
        {"tag": "trojan-chain-in", "protocol": "chain", "address": "0.0.0.0", "port": 8389,
         "settings": {"actors": ["trojan-in"]}},
        {"tag": "trojan-in", "protocol": "trojan", "settings": {"passwords": [password]}},
        {"tag": "socks-in", "protocol": "socks", "address": "0.0.0.0", "port": 8390,
         "settings": {"username": "lab", "password": password}},
    ],
    "outbounds": [{"tag": "direct", "protocol": "direct"},
                  {"tag": "block", "protocol": "drop"}],
    "router": {"domainResolve": True, "rules": [
        {"ip": [f"{ip}/32"], "portRange": ["8080-8080"], "target": "direct"},
        {"ip": blocked, "target": "block"},
    ]},
}
open(os.path.join(stage, "server.json"), "w").write(json.dumps(server, indent=2))

# sing-box: the AnyTLS, ShadowTLS and Trojan-over-TLS servers the Go bundle's
# plugins talk to, held to what the leaf server is held to.
cert, key = "/opt/leaf-dev-server/singbox-cert.pem", "/opt/leaf-dev-server/singbox-key.pem"
users = [{"name": "lab", "password": password}]
tls = {"enabled": True, "certificate_path": cert, "key_path": key}
singbox = {
    "log": {"level": "info", "timestamp": False},
    "dns": {"servers": [{"type": "local", "tag": "local"}]},
    "inbounds": [
        {"type": "anytls", "tag": "anytls-in", "listen": "0.0.0.0", "listen_port": 8391,
         "users": users, "tls": tls},
        {"type": "shadowtls", "tag": "shadowtls-in", "listen": "0.0.0.0", "listen_port": 8392,
         "version": 3, "users": users, "strict_mode": True,
         "handshake": {"server": "www.microsoft.com", "server_port": 443},
         "detour": "shadowtls-ss"},
        {"type": "shadowsocks", "tag": "shadowtls-ss", "listen": "127.0.0.1", "listen_port": 8393,
         "method": "aes-128-gcm", "password": password},
        {"type": "trojan", "tag": "trojan-tls-in", "listen": "0.0.0.0", "listen_port": 8394,
         "users": users, "tls": tls},
    ],
    "outbounds": [{"type": "direct", "tag": "direct"}],
    "route": {
        "default_domain_resolver": "local",
        "rules": [
            {"ip_cidr": [f"{ip}/32"], "port": [8080], "action": "route", "outbound": "direct"},
            {"action": "resolve"},
            {"ip_cidr": [f"{ip}/32"], "action": "reject"},
            {"ip_is_private": True, "action": "reject"},
            {"ip_cidr": ["0.0.0.0/8", "100.64.0.0/10", "224.0.0.0/3", "::/128", "ff00::/8"],
             "action": "reject"},
        ],
        "final": "direct",
    },
}
open(os.path.join(stage, "singbox.json"), "w").write(json.dumps(singbox, indent=2))

# The test page: one path, no listing. The proxy reaches it from this host's
# own address; anything else came straight from a client.
open(os.path.join(stage, "testpage.py"), "w").write(f'''\
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Page(BaseHTTPRequestHandler):
    def do_GET(self):
        ok = self.path in ("/{prefix}", "/{prefix}/")
        self.send_response(200 if ok else 404)
        via = ("through the proxy" if self.client_address[0] == "{ip}"
               else "directly, from " + self.client_address[0])
        body = f"hello from the leaf plugin lab dev server on manage, {{via}}\\n".encode() if ok else b""
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

ThreadingHTTPServer(("{ip}", 8080), Page).serve_forever()
''')

files = sorted(os.listdir(plugins))
confs = sorted(os.listdir(os.path.join(stage, "confs")))
serve = " ".join(
    [f"{os.path.join('/opt/leaf-dev-server/plugins', f)}" for f in files]
    + [f"--also /opt/leaf-dev-server/confs/{c}" for c in confs]
    + ["--bind 0.0.0.0", f"--name {ip}", "--port 8443", f"--prefix {prefix}",
       "--redirects", "--ca-out /var/lib/leaf-dev-server/plugin-ca.pem"])
units = {
    "leaf-dev-plugins": ("plugins and confs over https, for the plugin lab apps",
                         f"/opt/leaf-dev-server/leaf-plugin-verify serve {serve}"),
    "leaf-dev-proxy": ("shadowsocks and trojan server for the plugin lab apps",
                       "/opt/leaf-dev-server/leaf -c /opt/leaf-dev-server/server.json"),
    "leaf-dev-singbox": ("anytls, shadowtls and trojan-over-tls servers for the plugin lab apps",
                         "/opt/leaf-dev-server/sing-box run -c /opt/leaf-dev-server/singbox.json"),
    "leaf-dev-testpage": ("test page for the plugin lab apps",
                          "/usr/bin/python3 /opt/leaf-dev-server/testpage.py"),
}
os.makedirs(os.path.join(stage, "units"))
for name, (desc, cmd) in units.items():
    # Only the plugin server writes anything: its CA.
    state = "StateDirectory=leaf-dev-server\n" if name == "leaf-dev-plugins" else ""
    open(os.path.join(stage, "units", f"{name}.service"), "w").write(f"""\
[Unit]
Description=leaf dev server: {desc}
After=network-online.target
Wants=network-online.target

[Service]
ExecStart={cmd}
DynamicUser=yes
{state}NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
""")
EOF
chmod 600 "$stage/server.json" "$stage/singbox.json" "$stage"/confs/*

echo "uploading to $host:$remote"
rsync -a --delete "$stage/" "$host:$remote/"
ssh "$host" bash -s <<EOF
set -e
chown -R root:root $remote
chmod 755 $remote $remote/leaf $remote/leaf-plugin-verify $remote/sing-box
# The services run as a dynamic user, which has to read the password.
chmod 644 $remote/server.json $remote/singbox.json $remote/singbox-*.pem $remote/confs/*
cp $remote/units/*.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable $units >/dev/null 2>&1
systemctl restart $units
ufw allow 8443/tcp comment 'leaf-dev plugins' >/dev/null
ufw allow 8388 comment 'leaf-dev shadowsocks' >/dev/null
ufw allow 8389/tcp comment 'leaf-dev trojan' >/dev/null
ufw allow 8390/tcp comment 'leaf-dev socks5' >/dev/null
ufw allow 8391/tcp comment 'leaf-dev anytls' >/dev/null
ufw allow 8392/tcp comment 'leaf-dev shadowtls' >/dev/null
ufw allow 8394/tcp comment 'leaf-dev trojan-tls' >/dev/null
ufw allow 8080/tcp comment 'leaf-dev test page' >/dev/null
sleep 2
systemctl --no-pager --lines=0 is-active $units
EOF
scp -q "$host:/var/lib/leaf-dev-server/plugin-ca.pem" "$out/manage-ca.pem" 2>/dev/null || true
urls
