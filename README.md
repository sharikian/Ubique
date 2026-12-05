# Ubique

<p align="center">
  <img src="assets/readme/hero.png" alt="Ubique — Your connection. Your rules." width="100%">
</p>

<p align="center">
  <strong>Your connection. Your rules.</strong>
  <br>
  An open-source, cross-platform Xray client.
</p>

<p align="center">
  <a href="https://github.com/sharikian/Ubique/releases">Releases</a>
  <img alt="Version" src="https://img.shields.io/badge/version-26.11.7%2B1-blue">
  <a href="LICENSE"><img alt="License" src="https://img.shields.io/github/license/sharikian/Ubique"></a>
  <a href="https://github.com/sharikian/Ubique/actions/workflows/validate.yml"><img alt="Build" src="https://github.com/sharikian/Ubique/actions/workflows/validate.yml/badge.svg"></a>
  <img alt="Platforms" src="https://img.shields.io/badge/platforms-Android%20%7C%20iOS%20%7C%20Windows%20%7C%20Linux%20%7C%20macOS-informational">
</p>

<p align="center">
  <a href="https://github.com/sharikian/Ubique/stargazers"><img alt="GitHub stars" src="https://img.shields.io/github/stars/sharikian/Ubique"></a>
  <a href="https://github.com/sharikian/Ubique/releases">Release downloads</a>
</p>

<p align="center">
  <a href="https://github.com/sharikian/Ubique/releases">Download</a> ·
  <a href="docs/README.md">Documentation</a> ·
  <a href="https://github.com/sharikian/Ubique/issues">Report an Issue</a>
</p>

---

## Overview

**Ubique** is an open-source, cross-platform Xray client designed to make connection management simple, intuitive, and accessible.

Built with Flutter and powered by Xray, Ubique brings server management, automatic selection, smart routing, and local proxy controls together in a clean desktop and mobile interface.

Whether you're managing multiple server configurations or looking for a straightforward way to establish and monitor your connection, Ubique provides a unified place to do it.

## Features

- **Cross-platform:** A consistent interface across supported desktop and mobile platforms.
- **Xray Core:** Powered by the native Xray toolchain.
- **Automatic Server Selection:** Select from available candidates through an automatic connection plan.
- **Smart Routing:** Manage traffic routing through configurable routing rules.
- **Local Proxy:** Built-in HTTP/HTTPS and SOCKS5 proxy endpoints.
- **NPVT Profile Import:** Import supported NPVT profiles on Windows and Linux.
- **Connection Monitoring:** Inspect connection state and local proxy information.
- **Modern Interface:** A responsive interface designed for both desktop and mobile screens.

## Screenshots

The supplied desktop and mobile concept artwork is shown below. It is branding artwork, not a capture from a running build.

<p align="center"><img src="assets/readme/hero.png" alt="Ubique desktop and mobile concept artwork" width="90%"></p>

## Supported Platforms

| Platform | Application | NPVT Import |
|---|---|---|
| Windows | Desktop build configured | Supported |
| Linux | Desktop build configured | Supported |
| Android | Mobile build configured | Not supported by current importer |
| macOS | Desktop build configured | Not supported by current importer |

> Platform availability and feature support may vary by release.

## Getting Started

### Download

Get the latest version from GitHub Releases.

<p align="center"><a href="https://github.com/sharikian/Ubique/releases">Browse available release downloads</a></p>

Available packages:

- Windows: See available assets on the Releases page
- Linux: See available assets on the Releases page
- Android: See available assets on the Releases page
- macOS: See available assets on the Releases page

For installation instructions, see the [build and packaging guide](build_scripts/README.md).

### Importing NPVT Profiles

Ubique supports importing NPVT profiles on Windows and Linux through a local companion executable.

The NPVT importer is a local companion executable for Windows and Linux. It provides a preview before applying imported configurations:

- Profiles are checked independently.
- Unsupported entries are reported individually.
- Import limitations are displayed before proceeding.
- Legacy TLS certificate verification settings are detected and reported.

**Import limitations:**

- NPVS files are not supported by the current importer.
- Some legacy profiles disable TLS certificate verification. Ubique warns when this configuration is detected.
- The companion is built from local Android APK artifacts and lookup tables; it is not included in this repository. The original APK and private configuration artifacts are not included.

The companion executable is not distributed as part of this repository. Neither the original APK nor private configuration artifacts are included.

For technical details, see [NPVT importer notes](CLOSED_IMPORT.md).

## Development

Ubique is built with Flutter and uses a native libXray toolchain.

### Requirements

- Flutter SDK: `>=3.50.0` (pubspec constraint)
- Dart SDK: `>=3.14.0 <4.0.0` (pubspec constraint)
- Native libXray toolchain: [sibling libXray checkout and Go toolchain](build_scripts/README.md)
- Platform-specific build dependencies: [platform-specific prerequisites](build_scripts/README.md)

### Clone the Repository

```bash
git clone https://github.com/sharikian/Ubique.git
cd Ubique
```

### Build

See the platform-specific build instructions:

[Build and packaging guide](build_scripts/README.md)

### Flutter Package Resolution

For environments where Myket is preferred for Flutter package and SDK artifacts, the repository provides:

```bash
tool/flutter-myket.sh <flutter arguments>
```

Android Gradle dependency resolution also tries Myket first while retaining the existing fallback repositories.

### Development Notes

- Local analysis inputs and test artifacts are excluded from version control.
- Never commit private profiles, credentials, signing keys, or extracted Android artifacts.
- Follow the platform-specific instructions before building native components.

## Architecture & Credits

Ubique uses Flutter for its application interface and integrates the native Xray toolchain for connection functionality.

The project is powered by [OneXray](https://github.com/YuanDevTeam/OneXray).

Additional implementation details and third-party dependencies are documented in the repository's licensing files.

## Contributing

Contributions, bug reports, and suggestions are welcome.

Before submitting a contribution:

1. Check existing issues to avoid duplicate reports.
2. Provide clear reproduction steps for bugs.
3. Include relevant platform and version information.
4. Avoid submitting private configuration files or credentials.

Use [GitHub Issues](https://github.com/sharikian/Ubique/issues) for bug reports and feature requests.

- Bug reports: https://github.com/sharikian/Ubique/issues
- Feature requests: https://github.com/sharikian/Ubique/issues

## License

Ubique is distributed under the **GNU General Public License v3.0 (GPL-3.0)**.

Additional licensing information and applicable exceptions are provided in:

- [LICENSE](LICENSE)
- [LICENSE-EXCEPTION](LICENSE-EXCEPTION)
- [licenses/](licenses/)

Please review these files before redistributing or modifying the application.

---

<p align="center">
  <strong>Ubique</strong>
  <br>
  Your connection. Your rules.
  <br><br>
  [github.com/sharikian/Ubique](https://github.com/sharikian/Ubique)
</p>