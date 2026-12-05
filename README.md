# Ubique

Ubique is a cross-platform Xray client with a desktop interface for managing
connections, importing configurations, and inspecting connection status.

## NPVT profiles

On Linux and Windows, NPVT import uses a local companion executable. The import
preview checks profiles independently and reports unsupported entries. Some
legacy profiles disable TLS certificate verification; the application warns
when this setting or legacy file restrictions are present. NPVS files are not
supported by this importer.

The companion is built from the local Android APK and lookup tables; neither
the APK nor private configuration files are part of this repository. See
[the importer notes](CLOSED_IMPORT.md) for its build inputs and limitations.

## Development

Flutter and the native libXray toolchain are required. The platform build
instructions are in [build_scripts/README.md](build_scripts/README.md).
To select Myket for Flutter package and SDK artifacts for a single command,
run `tool/flutter-myket.sh` with the usual Flutter arguments. Android Gradle
resolution tries Myket first and retains the existing fallback repositories.
Local analysis inputs and tests are kept out of version control; do not commit
private profiles, credentials, signing keys, or extracted Android artifacts.

## License

The application is distributed under [GPL-3.0](LICENSE). Additional licensing
information is provided in [LICENSE-EXCEPTION](LICENSE-EXCEPTION) and
[licenses](licenses/).

Powered by [OneXray](https://github.com/YuanDevTeam/OneXray).
