# Closed-profile importer

`dist/linux-x64/npv-closed-import` and `dist/windows-x64/npv-closed-import.exe`
are single-file builds. They contain table data derived from the local APK;
the data can be recovered from the executables. They do not contain samples.

```
npv-closed-import inspect profile.npvt
npv-closed-import check profile.npvt --profile 1 --xray /path/to/xray
npv-closed-import connect profile.npvt --profile 1 --xray /path/to/xray --probe https://example.com/ --once
```

The connection uses a loopback SOCKS proxy and `curl` for the HTTP probe.
It does not configure a system VPN. The importer keeps decoded configurations
in memory and does not print them. It does not enforce legacy password, device,
expiration, or mobile-network restrictions; it reports when they are present.
NPVS5 is not implemented. Some profiles require an Xray version supporting
their original TLS settings; the importer warns when certificate verification
is disabled by the profile. An Xray release may reject such a profile.

Build with Python, JADX, the local Android APK, and the dependencies in
`requirements-build.txt`: `python tools/build_closed.py`. The build must run
on the target OS; `--export-tables` and `--tables` can pass the extracted
build input between build environments. Keep that input out of version control.
The binaries are not a claim of full Android import compatibility.

NPVS investigation: the recovered ARM entry checks its caller's mapped ELF
and reads the installed split APK. A Unicorn experiment using an isolated
synthetic process map progressed past locating the Go ELF and loading both
native libraries, but returned status 4 at the subsequent native check. This
is not an Android runtime and does not establish a working NPVS decoder.
The local, untracked `vendor/analysis/npvs/arm_harness_experimental.py`
retains the partial experiment; it requires Unicorn, pyelftools and the local
APK artifacts. It uses synthetic inputs and must not be used as a decoder.

A follow-up harness `vendor/analysis/npvs/arm_harness_diagnostic.py` models
separate descriptors, file-backed mappings, and maps derived from ELF load
segments. It still returns status 4 at the 32-byte integrity comparison.
During that execution, reads of the mapped Go library did not overlap the
standard ELF relocation destinations. This observation covers only that
execution and does not rule out packed relocations or initialization effects.
Another local experiment, `vendor/analysis/npvs/arm_loader_full_experimental.py`,
maps the entire Go BSS and approximates anonymous and RELRO mappings. It also
returned status 4. The actual Android process map and initialization remain
unverified; this result does not establish that the package is invalid.

Two isolated, experimental NPVS primitives are in `tools/npvs_metadata.py`
and `tools/npvs_wrapped_key.py` (dependencies: `requirements-npvs.txt`). They
are not connected to the importer and have only been exercised with synthetic
inputs; the envelope, derivation and full document path remain unverified.

`tools/npvs_envelope.py` implements structural NPVS5 framing and bounds from
static disassembly of `parseCompactHeader`. The local protected sample parses
as method 2, with no recipients. This does not authenticate or decrypt it.
