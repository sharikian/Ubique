"""Experimental NPVS v5 compact-metadata cryptographic primitive.

This function does not validate the envelope, interpret the plaintext, or
derive its input key. It is not connected to the application or CLI.
"""

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF


def open_compact_metadata(key: bytes, nonce: bytes, ciphertext: bytes, aad: bytes) -> bytes:
    """Authenticate and open compact metadata using the caller's raw inputs.

    The nonce is also the HKDF salt. Authentication failures propagate as
    ``cryptography.exceptions.InvalidTag``. No input or plaintext is logged.
    """
    if len(nonce) != 12:
        raise ValueError("metadata nonce must be 12 bytes")
    metadata_key = HKDF(
        algorithm=hashes.SHA256(), length=32, salt=nonce, info=b"NPVS-v5/metadata"
    ).derive(key)
    return ChaCha20Poly1305(metadata_key).decrypt(nonce, ciphertext, aad)
