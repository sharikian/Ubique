"""Open the NPVS source wrapped-key primitive with a caller-provided KDK.

This implements only the authenticated unwrap observed at ARM64 address
0x1f4c040. Envelope parsing, signature verification, KDK derivation, and
document decryption belong to separate stages and are deliberately outside
this helper. Inputs and returned key are raw bytes, never logged or printed.
"""

from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305


def open_wrapped_key(kdk: bytes, associated_data: bytes, wrapped: bytes) -> bytes:
    """Authenticate and unwrap nonce || ciphertext || tag into a 32-byte key.

    ``kdk`` is a temporary 32-byte key supplied by the caller; ``associated_data``
    is the exact byte string used when sealing. Authentication failures propagate
    as ``cryptography.exceptions.InvalidTag``.
    """
    if len(kdk) != 32:
        raise ValueError("KDK must be 32 bytes")
    if len(wrapped) != 12 + 32 + 16:
        raise ValueError("wrapped key must be 60 bytes")
    key = ChaCha20Poly1305(kdk).decrypt(wrapped[:12], wrapped[12:], associated_data)
    if len(key) != 32:
        raise ValueError("unwrapped key must be 32 bytes")
    return key
