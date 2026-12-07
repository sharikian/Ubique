# Ubique

![Ubique dashboard preview on desktop and mobile](assets/readme/hero.png)

Ubique is an open-source VPN and proxy client for Android, Windows, Linux, and
macOS. It uses Mihomo for connections and keeps the FlClash interface for
managing profiles, subscriptions, rules, and traffic.

[Releases](https://github.com/sharikian/Ubique/releases) ·
[Issues](https://github.com/sharikian/Ubique/issues)

## Profiles and routing

Import a Mihomo or Clash configuration from a file, add a subscription URL, or
paste a supported proxy share link. Ubique supports TUN and system proxy modes,
proxy and rule providers, DNS settings, and proxy groups with URL tests,
fallback, and load balancing. The dashboard shows traffic and active
connections.

Direct import of closed NapsternetV NPVT and NPVS files is unavailable. Use a
Mihomo configuration or share link supplied by the profile provider.

## Release builds

The [release workflow](.github/workflows/release.yml) targets a signed Android
APK with ARM64 and ARMv7, an x86-64 Windows installer, an x86-64 Linux AppImage,
and a Universal macOS DMG. The macOS package is built with an ad-hoc signature
and is not notarized. See each release for available downloads.

To work on the source, initialize the pinned submodules with
`git submodule update --init --recursive`. The workflow pins Flutter, Go, and
Android NDK versions. The existing FlClash build hook produces the native
Mihomo integrations for each platform.

## License

Developed by [sharik](https://github.com/sharikian). Based on
[FlClash](https://github.com/concord-net/FlClash) and powered by
[Mihomo](https://github.com/MetaCubeX/mihomo). The application is distributed
under [GPL-3.0](LICENSE). Ubique's original contributions carry their
[MIT notice](LICENSE-UBIQUE).
