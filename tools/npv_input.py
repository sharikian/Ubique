"""Recognize NPV containers and parse explicitly open configuration lists."""

import json

from npvt_envelope import (
    MAX_ENVELOPE_BYTES, MalformedEnvelope, UnsupportedVersion, inspect_envelope,
)


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise MalformedEnvelope("duplicate JSON key")
        result[key] = value
    return result


def _reject_constant(_value):
    raise MalformedEnvelope("invalid JSON constant")


def parse_open_configs(data: bytes) -> list[dict]:
    """Return raw entries from an NPVO1 document, without interpreting them."""
    _check_input(data)
    if not data.startswith(b"NPVO1\n"):
        if data.startswith(b"NPVO1"):
            raise MalformedEnvelope("invalid NPVO1 header")
        if data.startswith(b"NPVO"):
            raise UnsupportedVersion("unsupported NPVO version")
        raise MalformedEnvelope("not an NPVO1 document")
    try:
        document = json.loads(
            data[6:].decode("utf-8"), object_pairs_hook=_unique_object,
            parse_constant=_reject_constant,
        )
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError, ValueError) as exc:
        if isinstance(exc, MalformedEnvelope):
            raise
        raise MalformedEnvelope("invalid NPVO JSON") from None
    if (not isinstance(document, dict) or set(document) != {"configs"}
            or not isinstance(document["configs"], list)):
        raise MalformedEnvelope("expected a configs array")
    configs = document["configs"]
    if any(not isinstance(item, dict) for item in configs):
        raise MalformedEnvelope("expected config objects")
    return configs


def _check_input(data):
    if not isinstance(data, bytes):
        raise TypeError("data must be bytes")
    if len(data) > MAX_ENVELOPE_BYTES:
        raise MalformedEnvelope("input exceeds size limit")


def inspect_npv(data: bytes) -> dict:
    """Return redacted structural metadata; do not open protected content."""
    _check_input(data)
    if data.startswith(b"NPVO1\n"):
        return {"status": "open_configs", "version": "NPVO1",
                "config_count": len(parse_open_configs(data))}
    if data.startswith(b"NPVO1"):
        raise MalformedEnvelope("invalid NPVO1 header")
    if data.startswith(b"NPVO"):
        raise UnsupportedVersion("unsupported NPVO version")
    if data.startswith(b"NPVT"):
        return inspect_envelope(data)
    if data.startswith(b"NPVS"):
        if len(data) < 5:
            raise MalformedEnvelope("truncated NPVS version")
        if data[4] != 5:
            raise UnsupportedVersion("unsupported NPVS version")
        if len(data) < 9:
            raise MalformedEnvelope("truncated NPVS header length")
        length = int.from_bytes(data[5:9], "big")
        if length < 53 or length >= len(data) - 9:
            raise MalformedEnvelope("invalid NPVS header length")
        if data[9] != 1:
            raise UnsupportedVersion("unsupported NPVS header revision")
        advertised_method = {0: "recipient", 1: "passphrase", 2: "app_key"}.get(data[9 + 50], "unknown")
        return {
            "status": "needs_authorized_decoder",
            "version": "NPVS5",
            "advertised_method": advertised_method,
            "header_length": length,
            "remaining_length": len(data) - 9 - length,
        }
    raise MalformedEnvelope("unrecognized NPV format")
