"""Bounded, redacted inspection of NPVT1 envelopes; no payload interpretation."""

import base64
import binascii
from dataclasses import dataclass, field

MAX_ENVELOPE_BYTES = 16 * 1024 * 1024


class EnvelopeError(ValueError):
    """An envelope cannot be parsed."""


class UnsupportedVersion(EnvelopeError):
    """The envelope advertises an unsupported NPVT version."""


class MalformedEnvelope(EnvelopeError):
    """The envelope does not conform to the supported framing."""


@dataclass(frozen=True)
class Envelope:
    version: str
    fields: tuple[bytes, bytes, bytes] = field(repr=False)
    encoded_lengths: tuple[int, int, int]


def parse_envelope(data: bytes) -> Envelope:
    """Parse an NPVT1 envelope, retaining fields as opaque bytes."""
    if not isinstance(data, bytes):
        raise TypeError("data must be bytes")
    if len(data) > MAX_ENVELOPE_BYTES:
        raise MalformedEnvelope("envelope exceeds size limit")
    header, separator, body = data.partition(b"\n")
    if header != b"NPVT1":
        if header.startswith(b"NPVT") and header[4:].isdigit():
            raise UnsupportedVersion("unsupported NPVT version")
        raise MalformedEnvelope("invalid NPVT header")
    if not separator:
        raise MalformedEnvelope("missing envelope body")
    parts = body.split(b",")
    if len(parts) != 3 or any(not part for part in parts):
        raise MalformedEnvelope("expected three nonempty fields")
    try:
        decoded = tuple(base64.b64decode(part, validate=True) for part in parts)
    except (binascii.Error, ValueError):
        raise MalformedEnvelope("invalid base64 field") from None
    if any(base64.b64encode(value) != part for value, part in zip(decoded, parts)):
        raise MalformedEnvelope("noncanonical base64 field")
    return Envelope("NPVT1", decoded, tuple(map(len, parts)))


def inspect_envelope(data: bytes) -> dict:
    envelope = parse_envelope(data)
    return {
        "status": "needs_authorized_decoder",
        "version": envelope.version,
        "encoded_lengths": list(envelope.encoded_lengths),
        "decoded_lengths": [len(value) for value in envelope.fields],
    }
