"""Import protected NPV configurations and verify selected Xray profiles."""

import argparse
import json
from pathlib import Path
import sys

from closed_import import ImportErrorSafe, check_lock, open_npvt, profile_to_xray
from npv_connect import CommandError, check_profile, connect, default_engine, executable, probe_url
from npvt_decoder import DecoderError
from npvt_envelope import MAX_ENVELOPE_BYTES, MalformedEnvelope, UnsupportedVersion
from xray_profile import ProfileError, prepare_xray_config


def compatible_engine():
    name = "xray.exe" if sys.platform == "win32" else "xray"
    if getattr(sys, "frozen", False):
        candidate = Path(sys._MEIPASS) / "compat" / name
    else:
        target = "windows-compat" if sys.platform == "win32" else "linux-compat"
        candidate = Path(__file__).resolve().parents[1] / "vendor" / "engines" / target / name
    return str(candidate) if candidate.is_file() else default_engine()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("inspect", "check", "connect"))
    parser.add_argument("file", type=Path)
    parser.add_argument("--apk", default="vendor/Npv.apk", help="local Android APK (source mode)")
    parser.add_argument("--profile", type=int, help="1-based profile index")
    parser.add_argument("--xray", default=compatible_engine(), help="override the bundled Xray engine")
    parser.add_argument("--port", type=int, default=10808)
    parser.add_argument("--probe", type=probe_url)
    parser.add_argument("--once", action="store_true")
    args = parser.parse_args(argv)
    if args.action == "connect" and not args.probe:
        parser.error("connect requires --probe")
    try:
        with args.file.open("rb") as source:
            data = source.read(MAX_ENVELOPE_BYTES + 1)
        if len(data) > MAX_ENVELOPE_BYTES:
            raise MalformedEnvelope("input too large")
        if data.startswith(b"NPVS"):
            raise CommandError("npvs_decoder_unavailable")
        entries, lock = open_npvt(data, args.apk)
        restricted = check_lock(lock)
        if args.action == "inspect":
            for entry in entries:
                restricted = check_lock(entry.get("lockConfig", {})) or restricted
            print(json.dumps({"status": "imported", "profile_count": len(entries),
                              "restrictions_ignored": restricted}))
            return 0
        if args.profile is None or not 1 <= args.profile <= len(entries):
            raise CommandError("profile_selection_required")
        entry = entries[args.profile - 1]
        restricted = check_lock(entry.get("lockConfig", {})) or restricted
        if restricted:
            print(json.dumps({"warning": "restrictions_ignored"}), file=sys.stderr)
        config = prepare_xray_config(profile_to_xray(entry), args.port, allow_insecure_tls=True)
        outbound = json.loads(config)["outbounds"][0]
        if outbound.get("streamSettings", {}).get("tlsSettings", {}).get("allowInsecure") is True:
            print(json.dumps({"warning": "tls_verification_disabled"}), file=sys.stderr)
        engine = executable(args.xray)
        check_profile(engine, config)
        if args.action == "check":
            print(json.dumps({"status": "validated"}))
        else:
            connect(engine, executable("curl"), config, args.port, args.probe, args.once)
        return 0
    except (ImportErrorSafe, CommandError) as exc:
        status = str(exc)
    except UnsupportedVersion:
        status = "unsupported_version"
    except (MalformedEnvelope, DecoderError):
        status = "invalid_or_unreadable_input"
    except ProfileError:
        status = "unsupported_profile"
    except OSError:
        status = "local_io_error"
    except KeyboardInterrupt:
        return 130
    print(json.dumps({"status": status}), file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
