"""Translate supported profiles from the unencrypted NPVO1 export."""

import base64
import binascii
import json
import re
from uuid import UUID

from xray_profile import ProfileError

_FIELD_NAMES = {
    "addedTime", "configType", "fingerPrint", "flow", "headerType", "host",
    "insecure", "method", "network", "password", "path", "persistJson",
    "publicKey", "remarks", "security", "server", "serverPort", "shortId",
    "sni", "tlsAllowInsecure",
}
_PROTOCOLS = {3: "shadowsocks", 5: "vless"}
_OPEN_PREFIX = "npvs1:"


def _text(value):
    if not isinstance(value, str) or len(value) > 16384:
        raise ProfileError("Invalid open profile value")
    if value.startswith(_OPEN_PREFIX):
        encoded = value[len(_OPEN_PREFIX):]
        if not re.fullmatch(r"[A-Za-z0-9+/_-]*={0,2}", encoded):
            raise ProfileError("Invalid open field encoding")
        if "=" in encoded and len(encoded) % 4:
            raise ProfileError("Invalid open field padding")
        try:
            padded = encoded + "=" * (-len(encoded) % 4)
            decoded = base64.b64decode(padded, altchars=b"-_", validate=True)
            canonical = base64.urlsafe_b64encode(decoded).decode("ascii").rstrip("=")
            if canonical != encoded.replace("+", "-").replace("/", "_").rstrip("="):
                raise ProfileError("Invalid open field encoding")
            value = decoded.decode("utf-8")
        except (binascii.Error, UnicodeError):
            raise ProfileError("Invalid open field encoding") from None
    if any(ord(char) < 32 or ord(char) == 127 for char in value):
        raise ProfileError("Invalid control character in profile")
    return value


def _nonempty(fields, key):
    value = fields.get(key, "")
    if not value:
        raise ProfileError(f"Missing open profile field {key}")
    return value


def _stream(fields, *, allow_insecure_tls=False):
    network = _nonempty(fields, "network")
    security = fields.get("security") or "none"
    header_type = fields.get("headerType") or "none"
    host = fields.get("host", "")
    path = fields.get("path", "")
    if network not in {"tcp", "raw", "ws"}:
        raise ProfileError("Unsupported open profile transport")
    stream = {"network": network, "security": security}

    if network == "ws":
        if header_type != "none" or (path and not path.startswith("/")) or "," in host:
            raise ProfileError("Unsupported WebSocket settings")
        stream["wsSettings"] = {"path": path or "/"}
        if host:
            stream["wsSettings"]["host"] = host
    elif header_type == "http":
        if path and not path.startswith("/"):
            raise ProfileError("Invalid TCP HTTP header path")
        request = {"path": [path or "/"]}
        if host:
            hosts = [part.strip() for part in host.split(",")]
            if not all(hosts):
                raise ProfileError("Invalid TCP HTTP Host header")
            request["headers"] = {"Host": hosts}
        stream["tcpSettings"] = {"header": {"type": "http", "request": request}}
    elif header_type != "none" or path:
        raise ProfileError("Unsupported TCP header settings")

    fingerprint = fields.get("fingerPrint", "")
    # Android uses the TCP host as a fallback server name for TLS/REALITY,
    # even when the TCP header itself is disabled.
    sni = fields.get("sni", "") or (host if network in {"tcp", "raw"} else "")
    public_key = fields.get("publicKey", "")
    short_id = fields.get("shortId", "")
    if security == "tls":
        if public_key or short_id:
            raise ProfileError("Unexpected REALITY settings on TLS profile")
        stream["tlsSettings"] = {"allowInsecure": allow_insecure_tls}
        if sni:
            stream["tlsSettings"]["serverName"] = sni
        if fingerprint:
            stream["tlsSettings"]["fingerprint"] = fingerprint
    elif security == "reality":
        if not sni:
            raise ProfileError("Missing open profile server name")
        settings = {
            "serverName": sni,
            "fingerprint": _nonempty(fields, "fingerPrint"),
            "publicKey": _nonempty(fields, "publicKey"),
            "shortId": short_id,
        }
        stream["realitySettings"] = settings
    elif security != "none" or fields.get("sni") or fingerprint or public_key or short_id:
        raise ProfileError("Unsupported open profile security settings")
    return stream


def translate_open_profile(entry: dict, *, allow_insecure_tls=False) -> bytes:
    """Return one Xray outbound document. Errors omit source values."""
    if not isinstance(entry, dict) or set(entry) != {"address", "name", "v2rayProfile"}:
        raise ProfileError("Unsupported open profile entry")
    if not isinstance(entry["address"], str) or not isinstance(entry["name"], str):
        raise ProfileError("Unsupported open profile metadata")
    profile = entry["v2rayProfile"]
    if not isinstance(profile, dict) or not set(profile).issubset(_FIELD_NAMES):
        raise ProfileError("Unsupported open profile fields")
    if type(profile.get("configType")) is not int:
        raise ProfileError("Invalid open profile protocol")
    protocol = _PROTOCOLS.get(profile["configType"])
    if protocol is None:
        raise ProfileError("Unsupported open profile protocol")
    if not isinstance(profile.get("remarks", ""), str):
        raise ProfileError("Invalid profile remarks")
    if type(profile.get("addedTime", 0)) is not int:
        raise ProfileError("Invalid profile timestamp")
    for key in ("tlsAllowInsecure", "insecure", "persistJson"):
        if type(profile.get(key, False)) is not bool:
            raise ProfileError("Invalid open profile flag")
    if profile.get("persistJson"):
        raise ProfileError("Saved JSON requires a separate importer")
    # Android gives tlsAllowInsecure precedence over the legacy insecure flag.
    insecure = profile.get("tlsAllowInsecure", profile.get("insecure", False))
    security = _text(profile.get("security", ""))
    if insecure and security != "reality" and not (allow_insecure_tls and security == "tls"):
        raise ProfileError("Insecure TLS is not supported")

    ignored = {"addedTime", "configType", "insecure", "persistJson", "remarks", "tlsAllowInsecure"}
    fields = {key: _text(value) for key, value in profile.items() if key not in ignored}
    host = _nonempty(fields, "server")
    port_string = _nonempty(fields, "serverPort")
    if not re.fullmatch(r"[0-9]{1,5}", port_string) or not 1 <= int(port_string) <= 65535:
        raise ProfileError("Invalid open profile port")
    port = int(port_string)
    password = _nonempty(fields, "password")
    method = _nonempty(fields, "method")
    stream = _stream(fields, allow_insecure_tls=insecure)
    if protocol == "shadowsocks":
        if fields.get("flow"):
            raise ProfileError("Unexpected VLESS flow on Shadowsocks profile")
        settings = {"servers": [{"address": host, "port": port, "method": method, "password": password}]}
    else:
        try:
            uuid = str(UUID(password))
        except ValueError:
            raise ProfileError("Invalid VLESS identity") from None
        user = {"id": uuid, "encryption": method}
        if flow := fields.get("flow"):
            user["flow"] = flow
        settings = {"vnext": [{"address": host, "port": port, "users": [user]}]}
    outbound = {"protocol": protocol, "settings": settings, "streamSettings": stream}
    return json.dumps({"outbounds": [outbound]}, ensure_ascii=True).encode("ascii")
