"""The JSON arguments of the Go bundle's plugins, as conf takes them: base64,
since a conf value cannot hold the quotes JSON needs. Shared by run.sh and
deploy-manage.sh."""
import base64, json


def b64(args):
    return base64.b64encode(json.dumps(args, separators=(",", ":")).encode()).decode()


def render_plugin_args(text, password):
    values = {
        # The server's certificate is self-signed; the lab does not check it.
        "{{anytls-args}}": b64({"password": password, "insecure": True}),
        # The handshake is borrowed from a real site, whose certificate is checked.
        "{{shadowtls-args}}": b64({"password": password, "server_name": "www.microsoft.com",
                                   "fingerprint": "chrome"}),
        "{{tls-go-args}}": b64({"server_name": "lab.leaf", "insecure": True}),
    }
    for key, value in values.items():
        text = text.replace(key, value)
    return text
