# Desktop application

Run the `NapsterDesktop` executable from the matching directory under `dist`.
Keep the accompanying `_internal` directory alongside it. The bundled Xray
license is in `_internal/vendor/engines/<platform>/LICENSE`.

Choose a file and a profile, then connect. Configure applications to use the
local SOCKS5 proxy on `127.0.0.1:10808`; this does not change the system proxy
or create a system-wide VPN. An optional HTTP(S) test URL checks traffic
through the proxy and requires `curl` on PATH. When no URL is entered and curl
is available, the app periodically requests Cloudflare's 204 endpoint through
the proxy to measure HTTP response latency. This is not an ICMP ping. Upload
and download rates come from Xray's outbound byte counters. The displayed
connection state distinguishes a listening proxy from a successful request.

Open NPVO1 exports and supported Xray JSON are handled locally. Protected
NPVT1 and NPVS5 require an externally supplied compatible trusted decoder;
the Android ARM library is not a desktop decoder. Input files remain local.
An imported profile may expose sensitive information in the application UI;
activity logs contain only status messages.

To rebuild on each target OS, install the pinned packages from
`requirements-build.txt` in a dedicated Python 3.12 environment and run
`python tools/build_desktop.py`. Xray and its license must be present in
`vendor/engines/<platform>`. PyInstaller builds are OS-specific. Linux
builds depend on the build host's glibc version and a compatible graphical
session; tray support also requires a working system tray host.
