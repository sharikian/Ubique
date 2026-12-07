# Ubique

![Ubique dashboard preview on desktop and mobile](assets/readme/hero.png)

Ubique is an open-source VPN and proxy client for Android, Windows, Linux, and
macOS. It uses Mihomo for connections and provides a dashboard for managing
profiles, subscriptions, routing rules, and traffic.

[Releases](https://github.com/sharikian/Ubique/releases) ·
[Issues](https://github.com/sharikian/Ubique/issues)

## Profiles and routing

Import a Mihomo or Clash configuration from a file, add a subscription URL, or
paste one or more proxy share links from the clipboard. A single copied link is
imported directly; multiple links open a checked-by-default selection list.
Ubique supports TUN and system proxy modes,
proxy and rule providers, DNS settings, and proxy groups with URL tests,
fallback, and load balancing. The dashboard shows traffic and active
connections.

Ubique can import NapsternetV `.npvt` files and supported `.npvs` variants. The
importer decrypts supported files offline, converts each recovered share link
through Mihomo, and shows convertible profiles in a checked-by-default list.
Entries Mihomo cannot parse are skipped and counted. NPVS legacy sealed exports
and files that require a recipient private key are not supported. Android and
desktop installations register NPVT/NPVS files for “Open with”; selecting a
file opens the same importer used by the in-app file picker.

NPVT/NPVS import code is adapted from [Pantegnos](https://github.com/FrontierTM/Pantegnos)
under its AGPL-3.0 license; see [core/npvimport/LICENSE](core/npvimport/LICENSE).

## Release builds

The [release workflow](.github/workflows/release.yml) targets a signed Android
APK with ARM64 and ARMv7, an x86-64 Windows installer, an x86-64 Linux AppImage,
and a Universal macOS DMG. The macOS package is built with an ad-hoc signature
and is not notarized. See each release for available downloads.

To work on the source, initialize the pinned submodules with
`git submodule update --init --recursive`. The workflow pins Flutter, Go, and
Android NDK versions. The build hook produces the native Mihomo integration
for each platform.

## License

Developed by [sharik](https://github.com/sharikian). Based on
[FlClash](https://github.com/concord-net/FlClash) and powered by
[Mihomo](https://github.com/MetaCubeX/mihomo). The application is distributed
under [GPL-3.0](LICENSE). Ubique's original contributions carry their
[MIT notice](LICENSE-UBIQUE).
