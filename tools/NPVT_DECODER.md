# NPVT decoder verification

The decoder implements the table transform in `wh.d.a` from the local APK. It
extracts three tables with JADX on first use and caches them in the process.
A private temporary directory holds decompiled table source while it is loaded.
The standalone binary embeds the tables from the supplied APK; these are
recoverable from the binary and must not be treated as confidential.

To reproduce the JVM comparison, from the repository root, provide the local
APK as `vendor/Npv.apk`. Python 3.10+, JADX, `javac`, and
`java` must already be on PATH. Run:

```sh
python tools/npvt_verify.py
```

The verifier extracts tables into private temporary directories, compiles a
standalone JVM transcription of the APK nibble operations, and compares it
byte-for-byte against the Python implementation. It exercises synthetic data
at different lengths and a counter rollover. It prints no decrypted data or tables. Temporary files
are removed on normal completion, including failure exceptions; an external
kill may leave temporary files behind.

The JVM comparison checks the translation and counter handling independently,
but it does not execute the original Android DEX or establish profile or lock
semantics. Those require separate validation. Extraction takes several seconds
per process; cached calls avoid repeated extraction. Embedding the tables in
an executable would make them recoverable and is not a confidentiality measure.
