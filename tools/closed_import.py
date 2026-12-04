"""Import legacy closed NPVT profiles without writing decoded data to disk."""

import json

from npvt_decoder import decrypt
from npvt_envelope import MalformedEnvelope, parse_envelope
from npvo_profile import _FIELD_NAMES, _stream, _text, translate_open_profile
from xray_profile import ProfileError
from uuid import UUID


class ImportErrorSafe(ValueError):
    """A redacted import error."""


def open_npvt(data: bytes, apk: str):
    envelope = parse_envelope(data)
    try:
        version, entries, lock = (decrypt(field, apk) for field in envelope.fields)
        if int(version.decode("utf-8")) > 1:
            raise ImportErrorSafe("unsupported_version")
        entries = json.loads(entries)
        lock = json.loads(lock)
    except ImportErrorSafe:
        raise
    except (ValueError, UnicodeError, RecursionError):
        raise ImportErrorSafe("invalid_encrypted_payload") from None
    if not isinstance(entries, list) or not all(isinstance(e, dict) for e in entries):
        raise ImportErrorSafe("invalid_profile_list")
    if not isinstance(lock, dict):
        raise ImportErrorSafe("invalid_lock")
    return entries, lock


def check_lock(lock):
    """Reject restrictions that cannot be established on this desktop host."""
    if not isinstance(lock, dict):
        raise ImportErrorSafe("invalid_lock")
    supported = {"version", "isLocked", "onlyMobileNetwork", "expiryDate", "message",
                 "customServerMessage", "password", "deviceIds", "onlyOfficialStores",
                 "blockRootedAndJailbroken"}
    if set(lock) - supported:
        raise ImportErrorSafe("unsupported_lock_fields")
    if type(lock.get("version", 2)) is not int or lock.get("version", 2) > 2:
        raise ImportErrorSafe("unsupported_lock_version")
    # This Android release's LockConfig serializer has no fields for the two
    # legacy flags above and its JSON reader ignores unknown fields.
    for key in ("isLocked", "onlyMobileNetwork"):
        if type(lock.get(key, False)) is not bool:
            raise ImportErrorSafe("invalid_lock")
    if lock.get("onlyMobileNetwork", False):
        raise ImportErrorSafe("mobile_network_required")
    for key, status in (("password", "passphrase_required"),
                        ("deviceIds", "device_restriction"),
                        ("expiryDate", "expiry_not_verified")):
        value = lock.get(key, "")
        if not isinstance(value, str):
            raise ImportErrorSafe("invalid_lock")
        if _text(value):
            raise ImportErrorSafe(status)


def profile_to_xray(entry):
    """Translate the supported Android V2Ray fields; never emit source values."""
    if not isinstance(entry, dict) or not isinstance(entry.get("v2rayProfile"), dict):
        raise ProfileError("Unsupported profile")
    v = entry["v2rayProfile"]
    if v.get("persistJson", False):
        raise ProfileError("Saved JSON is unsupported")
    if v.get("configType") == 1:
        return _vmess_profile(v)
    allowed_ignored = {"configVersion", "subscriptionId", "v2rayJson"}
    if set(v) - _FIELD_NAMES - allowed_ignored:
        raise ProfileError("Unsupported profile fields")
    fields = {k: value for k, value in v.items() if k in _FIELD_NAMES}
    if v.get("configType") == 3 and not fields.get("network"):
        fields["network"] = "tcp"
    return translate_open_profile({"name": "", "address": "", "v2rayProfile": fields})


def _vmess_profile(v):
    allowed = _FIELD_NAMES | {"configVersion", "subscriptionId", "v2rayJson", "alpn"}
    if set(v) - allowed or v.get("persistJson", False):
        raise ProfileError("Unsupported VMess settings")
    ignored = {"configType", "addedTime", "persistJson", "remarks", "insecure", "tlsAllowInsecure"}
    fields = {k: _text(value) for k, value in v.items() if k in _FIELD_NAMES - ignored}
    try:
        host, port = fields["server"], int(fields["serverPort"])
        identity = str(UUID(fields["password"]))
        if not host or not 1 <= port <= 65535:
            raise ValueError()
    except (ValueError, KeyError):
        raise ProfileError("Invalid VMess settings") from None
    stream = _stream(fields)
    if stream["security"] == "tls":
        insecure = v.get("tlsAllowInsecure", v.get("insecure", False))
        if type(insecure) is not bool:
            raise ProfileError("Invalid TLS setting")
        stream["tlsSettings"]["allowInsecure"] = insecure
        alpn = _text(v.get("alpn", ""))
        if alpn:
            stream["tlsSettings"]["alpn"] = [x.strip() for x in alpn.split(",") if x.strip()]
    user = {"id": identity, "security": fields.get("method") or "auto", "alterId": 0}
    return json.dumps({"outbounds": [{"protocol": "vmess", "settings": {"vnext": [
        {"address": host, "port": port, "users": [user]}]}, "streamSettings": stream}]}).encode()
