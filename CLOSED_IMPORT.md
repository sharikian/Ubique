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
in memory and does not print them. It rejects restrictions it cannot evaluate.
NPVS5 is not implemented. Some profiles require an Xray version supporting
their original TLS settings; the importer warns when certificate verification
is disabled by the profile. An Xray release may reject such a profile.

Build with Python, JADX, the local Android APK, and the dependencies in
`requirements-build.txt`: `python tools/build_closed.py`. The build must run
on the target OS; `--export-tables` and `--tables` can pass the extracted
build input between build environments. Keep that input out of version control.
The binaries are not a claim of full Android import compatibility.
