"""Bounded structural parsing of NPVS v5 compact envelopes.

This module does not authenticate, decrypt, or import a configuration.
Field names intentionally describe layout rather than unverified semantics.
"""

from dataclasses import dataclass, field

from npvt_envelope import MAX_ENVELOPE_BYTES, MalformedEnvelope, UnsupportedVersion


@dataclass(frozen=True)
class CompactHeader:
    first: bytes = field(repr=False)
    second: bytes = field(repr=False)
    method: int
    recipients: tuple[bytes, ...] = field(repr=False)
    method_data: bytes = field(repr=False)
    tail: bytes = field(repr=False)


@dataclass(frozen=True)
class CompactEnvelope:
    header: CompactHeader
    body: bytes = field(repr=False)


def parse_npvs5(data: bytes) -> CompactEnvelope:
    """Parse framing and header bounds; source authenticity remains unknown."""
    if not isinstance(data, bytes):
        raise TypeError("data must be bytes")
    if len(data) > MAX_ENVELOPE_BYTES or len(data) < 9 or data[:4] != b"NPVS":
        raise MalformedEnvelope("invalid NPVS envelope")
    if data[4] != 5:
        raise UnsupportedVersion("unsupported NPVS version")
    size = int.from_bytes(data[5:9], "big")
    if size < 53 or size >= len(data) - 9:
        raise MalformedEnvelope("invalid header length")
    header = memoryview(data)[9:9 + size]
    if header[0] != 1:
        raise UnsupportedVersion("unsupported header revision")
    method = header[50]
    if method not in (0, 1, 2):
        raise UnsupportedVersion("unsupported key method")
    count = int.from_bytes(header[51:53], "big")
    if count > 1024 or (method == 0 and count):
        raise MalformedEnvelope("invalid recipient count")
    position = 53

    def take(length):
        nonlocal position
        if length < 0 or position + length > len(header):
            raise MalformedEnvelope("truncated header")
        out = bytes(header[position:position + length])
        position += length
        return out

    recipients = tuple(take(125) for _ in range(count))
    method_data = take((0, 80, 78)[method])
    if method == 2 and int.from_bytes(method_data[:2], "big") != 2:
        raise UnsupportedVersion("unsupported app key revision")
    length = int.from_bytes(take(4), "big")
    if not 16 <= length <= 262144:
        raise MalformedEnvelope("invalid final header field")
    tail = take(length)
    if position != len(header):
        raise MalformedEnvelope("unexpected trailing header data")
    return CompactEnvelope(CompactHeader(bytes(header[1:17]), bytes(header[17:50]),
                                         method, recipients, method_data, tail),
                           data[9 + size:])
