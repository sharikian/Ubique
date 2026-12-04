"""Build a narrowly scoped Xray client configuration from user-owned JSON.

This module does not start Xray or inspect proprietary profile formats.
Errors deliberately omit input values, which may contain credentials.
"""

import json
import math


class ProfileError(ValueError):
    """The supplied JSON cannot be used as a restricted Xray profile."""


_PROTOCOLS = {"vless", "vmess", "trojan", "shadowsocks", "socks", "http"}
_STREAM_KEYS = {
    "network", "security", "tlsSettings", "realitySettings", "tcpSettings",
    "wsSettings", "grpcSettings", "httpSettings", "kcpSettings", "quicSettings",
}
_FORBIDDEN_KEYS = {
    "sockopt", "dialerproxy", "proxysettings", "downloadsettings", "keylog",
    "certificatefile", "keyfile", "cafile", "masterkeylog", "alpnfile",
}


def _object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ProfileError("Invalid profile JSON")
        result[key] = value
    return result


def _constant(_value):
    raise ProfileError("Invalid profile JSON")


def _validate_tree(value, depth=0, allow_insecure_tls=False):
    if depth > 16:
        raise ProfileError("Profile settings are too deeply nested")
    if isinstance(value, dict):
        if len(value) > 128:
            raise ProfileError("Profile settings are too large")
        for key, item in value.items():
            name = key.lower().replace("_", "").replace("-", "")
            if name in _FORBIDDEN_KEYS or name.endswith("file"):
                raise ProfileError("Unsupported profile setting")
            if name == "allowinsecure" and item is not False and not (allow_insecure_tls and item is True):
                raise ProfileError("Insecure TLS is not supported")
            _validate_tree(item, depth + 1, allow_insecure_tls)
    elif isinstance(value, list):
        if len(value) > 128:
            raise ProfileError("Profile settings are too large")
        for item in value:
            _validate_tree(item, depth + 1, allow_insecure_tls)
    elif isinstance(value, float) and not math.isfinite(value):
        raise ProfileError("Invalid profile setting")
    elif not isinstance(value, (str, int, float, bool, type(None))):
        raise ProfileError("Invalid profile setting")


def prepare_xray_config(document: bytes, socks_port: int, *, allow_insecure_tls=False) -> bytes:
    """Return a JSON config with one local SOCKS inbound and one proxy outbound.

    Only the selected outbound's settings, streamSettings, and mux are copied.
    Xray itself must still validate supported protocol-specific settings.
    """
    if isinstance(socks_port, bool) or not isinstance(socks_port, int) or not 1 <= socks_port <= 65535:
        raise ProfileError("Invalid SOCKS port")
    if not isinstance(document, bytes) or len(document) > 1024 * 1024:
        raise ProfileError("Invalid profile JSON")
    try:
        profile = json.loads(document, object_pairs_hook=_object, parse_constant=_constant)
    except (ValueError, UnicodeError, RecursionError):
        raise ProfileError("Invalid profile JSON") from None
    if not isinstance(profile, dict):
        raise ProfileError("Invalid profile structure")
    if not set(profile).issubset({"outbounds", "inbounds", "log", "remarks"}):
        raise ProfileError("Unsupported profile section")
    outbounds = profile.get("outbounds")
    if not isinstance(outbounds, list) or len(outbounds) != 1 or not isinstance(outbounds[0], dict):
        raise ProfileError("Profile must contain exactly one outbound")
    source = outbounds[0]
    if not set(source).issubset({"protocol", "settings", "streamSettings", "mux", "tag"}):
        raise ProfileError("Unsupported outbound setting")
    protocol = source.get("protocol")
    if not isinstance(protocol, str) or protocol not in _PROTOCOLS:
        raise ProfileError("Unsupported outbound protocol")
    settings = source.get("settings")
    expected = "vnext" if protocol in {"vless", "vmess"} else "servers"
    if not isinstance(settings, dict) or set(settings) != {expected}:
        raise ProfileError("Unsupported outbound settings")
    servers = settings[expected]
    if not isinstance(servers, list) or not servers or len(servers) > 16:
        raise ProfileError("Invalid outbound servers")
    for server in servers:
        if not isinstance(server, dict):
            raise ProfileError("Invalid outbound server")
        address, port = server.get("address"), server.get("port")
        if not isinstance(address, str) or not address or len(address) > 253:
            raise ProfileError("Invalid outbound server")
        if isinstance(port, bool) or not isinstance(port, int) or not 1 <= port <= 65535:
            raise ProfileError("Invalid outbound server")
    outbound = {"protocol": protocol, "settings": settings}
    for key in ("streamSettings", "mux"):
        if key in source:
            if not isinstance(source[key], dict):
                raise ProfileError("Invalid outbound setting")
            if key == "streamSettings" and not set(source[key]).issubset(_STREAM_KEYS):
                raise ProfileError("Unsupported stream setting")
            outbound[key] = source[key]
    _validate_tree(outbound, allow_insecure_tls=allow_insecure_tls)
    config = {
        "log": {"loglevel": "none"},
        "inbounds": [{"listen": "127.0.0.1", "port": socks_port, "protocol": "socks",
                      "settings": {"auth": "noauth", "udp": False}}],
        "outbounds": [outbound],
    }
    return json.dumps(config, ensure_ascii=True, separators=(",", ":"), allow_nan=False).encode("ascii")
