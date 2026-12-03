# NapsterDesktop

This checkout translates supported profiles from unencrypted NPVO1 exports
into Xray configuration and recognizes protected NPV envelopes. The desktop
probe starts Xray with a loopback SOCKS5 listener and checks an HTTP(S) URL
through that listener.

## Inspect the NPV sample

```bash
python3 -B tools/npv_connect.py inspect 'vendor/samples/VpnByZikkO • N17.npvt'
```

The supplied file has an `NPVT1` header and three Base64 fields. The command
prints the envelope version and length metadata. Its
`needs_authorized_decoder` status means that the envelope framing passed and a
decoder is needed to read the profile. The sample's protection mode is still
unverified. On the reference Android device, the official app imported
three V2Ray profiles from this sample. Their destinations are masked and the
list offers deletion without editing or sharing controls.

## Translate and connect an open NPV file

The CLI recognizes the format marker in the file. The same `.npvs` extension
can contain an open `NPVO1` document or an encrypted binary `NPVS` envelope.
The NPVO translator handles the supported VLESS and Shadowsocks fields
directly in memory. Multi-profile files use a 1-based selection.

```bash
python3 -B tools/npv_connect.py inspect 'vendor/samples/@poroxyip چنل کانفیگ رایگان (1).npvs'
python3 -B tools/npv_connect.py check 'vendor/samples/@poroxyip چنل کانفیگ رایگان (1).npvs' --profile 1
python3 -B tools/npv_connect.py connect 'vendor/samples/@poroxyip چنل کانفیگ رایگان (1).npvs' --profile 1 --probe https://www.gstatic.com/generate_204 --once
```

The check reports unsupported fields or settings and Xray configuration
errors as redacted statuses. TLS verification stays enabled. The binary
NPVS5 header includes an advertised unlock method when it is understood;
this metadata is unauthenticated. The file remains protected until an
authorized decoder successfully opens it.

[Open-format compatibility reference](https://github.com/TheLouisMahdi/npvt-terminal-converter/blob/main/docs/NPVS.md) · [Pinned Xray transport mapping](https://github.com/XTLS/Xray-core/blob/v26.9.9/infra/conf/transport_method.go)

## Check and connect an authorized Xray profile

Use an Xray JSON export containing a single supported proxy outbound. The
runner currently supports VLESS, VMess, Trojan, Shadowsocks, SOCKS and HTTP
within its restricted JSON schema. The runner replaces local inbound and
logging settings and rejects custom routing, unsupported transport options and
insecure TLS overrides.

```bash
python3 -B tools/npv_connect.py check profile.json
python3 -B tools/npv_connect.py connect profile.json --probe https://your-test-host.example/health --once
```

Supply a test URL you control. The runner reports a connection after Xray
accepts the configuration and the probe succeeds through SOCKS. Remove
`--once` to leave the foreground proxy running until Ctrl+C. Use `--port` to
choose a different loopback port and `--xray` to select an installed core. On
Windows, use `py -3` in place of `python3`. The connection probe uses the
system `curl` executable.

The runner detects verified Xray v26.9.9 binaries staged under
`vendor/engines` on Linux and Windows x64, or resolves an installed Xray from
PATH. The vendor directory is local to this checkout. See the [upstream
release](https://github.com/XTLS/Xray-core/releases/tag/v26.9.9) for the
original binaries and licensing.

### Authorized decoder interface

An explicitly selected local decoder can be used via
`--decoder /absolute/path/to/decoder` on `check` or `connect`. It reads the
original recognized NPVT1 or NPVS5 file on stdin. Exit 0 returns one Xray JSON profile on
stdout that the issuer permits exporting for use by this client. The
interface also recognizes exit 20 for a passphrase requirement, 21 for a
recipient key requirement, 22 for expiry, 23 for an unsupported version and
24 for an issuer export restriction. Provision credentials through the
decoder's authorized mechanism. The runner passes results to Xray via stdin
and suppresses child diagnostic output, which may contain secrets.

An authorized desktop NPV decoder, the Tauri app, system-wide TUN, and
desktop installers are subsequent deliverables.

## Android reference evidence

The installed Android package `com.napsternetlabs.napsternetv` build 577
was acquired from the ADB device after signature verification. The local base
APK SHA-256 is
`1999c5748b1ab1cc9a314573052665c96619cdd3bef570704e778ad5b5901a74`.
The base and five splits match the same APK signing certificate.

REA's static trace follows `uh.t4.w0` to `ah.m.i` and then to
`libnpvtunnel.Libnpvtunnel.openCompactEnvelopeForImport`. The caller consumes
a result containing a profile or subscription, header information and a
failure code. Passphrase and expiry failures have distinct branches.
REA observations include `ev_f5baa5ad…`, `ev_252f1e35…` and
`ev_e47250f3…`. The manifest declares `NpvTunnelVpnService` with
`BIND_VPN_SERVICE` in evidence `ev_9e5bca42…`. The DEX exposes native
Xray, SSH and Hysteria2 lifecycle interfaces. These observations describe
static code and component declarations.

The phone's ARM64 split contains `libgojni.so`, which imports Android's
`libandroid.so` and `liblog.so`, and the AArch64 `libnpvtunnel.so`.
Both were built for Android ARM64. Desktop interoperability requires an
authorized portable decoder or an export in a supported format.

## Verification performed

Run the translator and framing tests with `python3 -B -m unittest discover -s tests -v`.
Nine tests passed in a Bubblewrap sandbox with loopback-only networking.
The integration test verified HTTP forwarding and listener teardown for
NPVO1-derived Shadowsocks 2022, VLESS WebSocket and VLESS TCP HTTP headers.

### Supplied desktop samples

All four samples were identified by content. The open `NPVO1` file contained
22 profiles. Xray v26.9.9 accepted 18 configurations. HTTPS passed through
15 real profile tunnels in Bubblewrap with a read-only project and host
network access. One of those 15 passed on a bounded retry.

- Successful profile indices were 1, 3, 6, 7, 8, 10, 11, 12, 15, 16, 17,
  18, 19, 20 and 22.
- Profiles 2 and 5 requested insecure TLS. Xray rejected profile 4 and the
  translator rejected profile 14's TCP header settings.
- The probe remained unsuccessful for profiles 9 and 13 after a second
  attempt. Profile 21's configured TCP endpoint was unreachable on retry.
- The two `NPVT1` files and the binary `NPVS5` file still require an
  authorized decoder. The `NPVS5` header advertises AppKey mode.

### Earlier reference checks

- The Android reference imported three profiles from the bundled NPVT sample
  through its file picker. One profile measured 559 ms in the app and reached
  `CONNECTED` with the app reporting flowing traffic. The test VPN was then
  disconnected.
- A Bubblewrap desktop sandbox mounted the project read-only and exposed
  only loopback networking. Native Linux x64 Xray v26.9.9 validated the profile,
  carried an HTTP request through SOCKS5 and closed the listener after the
  probe. A synthetic NPVT envelope exercised the decoder interface through
  the same sandbox. The real sample returned `needs_authorized_decoder`.
- The same isolated loopback test passed with the Windows x64 Xray executable
  under Wine. Native Windows and a desktop connection using the real sample
  remain pending. The Linux and Windows x64 archive hashes were checked
  against the upstream release metadata.
