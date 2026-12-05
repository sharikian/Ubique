# Closed-profile importer

`dist/linux-x64/npv-closed-import` and `dist/windows-x64/npv-closed-import.exe`
are single-file builds with Xray 25.3.6 and its MPL 2.0 license bundled. They
contain table data derived from the local APK; the data can be recovered from
the executables. They do not contain samples.

```
npv-closed-import inspect profile.npvt
npv-closed-import check profile.npvt --profile 1
npv-closed-import connect profile.npvt --profile 1 --probe https://example.com/ --once
npv-closed-import export profile.npvt --profile 1 --output config.json
npv-closed-import copy profile.npvt --profile 1
```

`export` writes the validated Xray JSON to stdout, or creates a new file with
`--output`; it never overwrites an existing file. `copy` writes the same JSON
to the system clipboard (Wayland/X11 clipboard utility on Linux, native
clipboard on Windows). These outputs contain profile credentials: protect any
file or clipboard content and avoid terminal or shell logging. File creation
uses mode 0600 on POSIX; Windows access follows the destination directory ACL.

The connection uses a loopback SOCKS proxy and `curl` for the HTTP probe.
It does not configure a system VPN. The importer keeps decoded configurations
in memory except when `export` or `copy` is requested. It does not enforce legacy password, device,
expiration, or mobile-network restrictions; it reports when they are present.
NPVS5 is not implemented. Some profiles require an Xray version supporting
their original TLS settings; the importer warns when certificate verification
is disabled by the profile. An Xray release may reject such a profile.

Build with Python, JADX, the local Android APK, and the dependencies in
`requirements-build.txt`: `python tools/build_closed.py`. Put the official
[Xray 25.3.6 release](https://github.com/XTLS/Xray-core/releases/tag/v25.3.6)
and its license and geo data under `vendor/engines/linux-compat` or
`vendor/engines/windows-compat`. The build verifies the engine SHA-256. The
bundled version is older and selected for compatibility with legacy profiles;
`--xray` selects a different engine. The build must run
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
