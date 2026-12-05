"""Import protected NPV configurations and verify selected Xray profiles."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

from closed_import import ImportErrorSafe, check_lock, open_npvt, profile_to_xray
from npv_connect import CommandError, check_profile, connect, default_engine, executable, probe_url
from npvt_decoder import DecoderError
from npvt_envelope import MAX_ENVELOPE_BYTES, MalformedEnvelope, UnsupportedVersion
from xray_profile import ProfileError, prepare_xray_config


def one_xray_preview(entries, lock):
    restricted = check_lock(lock)
    insecure_tls = False
    outbounds = []
    for index, entry in enumerate(entries, 1):
        try:
            restricted = check_lock(entry.get("lockConfig", {})) or restricted
            config = prepare_xray_config(profile_to_xray(entry), 10808, allow_insecure_tls=True)
        except (ImportErrorSafe, ProfileError):
            continue
        outbound = json.loads(config)["outbounds"][0]
        insecure_tls = insecure_tls or (
            outbound.get("streamSettings", {}).get("tlsSettings", {}).get("allowInsecure") is True
        )
        outbound["tag"] = f"NPVT {index}"
        outbounds.append(outbound)
    return {
        "version": 1,
        "profile_count": len(entries),
        "restrictions_ignored": restricted,
        "legacy_tls": insecure_tls,
        "outbounds": outbounds,
    }


def compatible_engine():
    name = "xray.exe" if sys.platform == "win32" else "xray"
    if getattr(sys, "frozen", False):
        candidate = Path(sys._MEIPASS) / "compat" / name
    else:
        target = "windows-compat" if sys.platform == "win32" else "linux-compat"
        candidate = Path(__file__).resolve().parents[1] / "vendor" / "engines" / target / name
    return str(candidate) if candidate.is_file() else default_engine()


def copy_config(config):
    """Copy explicit user-requested output without passing it in argv."""
    if sys.platform == "win32":
        import ctypes
        from ctypes import wintypes

        user32, kernel32 = ctypes.windll.user32, ctypes.windll.kernel32
        kernel32.GlobalAlloc.argtypes = (wintypes.UINT, ctypes.c_size_t)
        kernel32.GlobalAlloc.restype = wintypes.HGLOBAL
        kernel32.GlobalLock.argtypes = (wintypes.HGLOBAL,)
        kernel32.GlobalLock.restype = ctypes.c_void_p
        kernel32.GlobalUnlock.argtypes = (wintypes.HGLOBAL,)
        kernel32.GlobalFree.argtypes = (wintypes.HGLOBAL,)
        user32.SetClipboardData.argtypes = (wintypes.UINT, wintypes.HANDLE)
        user32.SetClipboardData.restype = wintypes.HANDLE
        data = config.decode("utf-8").encode("utf-16-le") + b"\x00\x00"
        handle = kernel32.GlobalAlloc(0x0002, len(data))
        if not handle:
            raise CommandError("clipboard_unavailable")
        opened = False
        try:
            ptr = kernel32.GlobalLock(handle)
            if not ptr:
                raise CommandError("clipboard_unavailable")
            ctypes.memmove(ptr, data, len(data))
            kernel32.GlobalUnlock(handle)
            if not user32.OpenClipboard(None):
                raise CommandError("clipboard_unavailable")
            opened = True
            if not user32.EmptyClipboard() or not user32.SetClipboardData(13, handle):
                raise CommandError("clipboard_unavailable")
            handle = None  # Ownership passes to the clipboard.
        finally:
            if opened:
                user32.CloseClipboard()
            if handle:
                kernel32.GlobalFree(handle)
        return
    candidates = []
    if os.environ.get("WAYLAND_DISPLAY"):
        candidates.append(("wl-copy", []))
    if os.environ.get("DISPLAY"):
        candidates.extend((("xclip", ["-selection", "clipboard"]), ("xsel", ["--clipboard", "--input"])))
    for name, options in candidates:
        program = shutil.which(name)
        if program:
            try:
                # Frozen apps alter the dynamic-library search path; native
                # desktop utilities must use the original host environment.
                env = os.environ.copy()
                if getattr(sys, "frozen", False):
                    original = env.get("LD_LIBRARY_PATH_ORIG")
                    if original is None:
                        env.pop("LD_LIBRARY_PATH", None)
                    else:
                        env["LD_LIBRARY_PATH"] = original
                result = subprocess.run([program, *options], input=config, stdout=subprocess.DEVNULL,
                                        stderr=subprocess.DEVNULL, timeout=5, check=False, env=env)
                if result.returncode == 0:
                    return
            except (OSError, subprocess.TimeoutExpired):
                pass
    raise CommandError("clipboard_unavailable")


def write_config(path, config):
    """Create a private file without overwriting an existing path."""
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags, 0o600)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(config + b"\n")
    except BaseException:
        try:
            os.unlink(path)
        except OSError:
            pass
        raise


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("inspect", "check", "connect", "export", "copy", "onexray-preview"))
    parser.add_argument("file", nargs="?", type=Path)
    parser.add_argument("--apk", default="vendor/Npv.apk", help="local Android APK (source mode)")
    parser.add_argument("--profile", type=int, help="1-based profile index")
    parser.add_argument("--xray", default=compatible_engine(), help="override the bundled Xray engine")
    parser.add_argument("--port", type=int, default=10808)
    parser.add_argument("--probe", type=probe_url)
    parser.add_argument("--once", action="store_true")
    parser.add_argument("--output", type=Path, help="write export to a new file instead of stdout")
    args = parser.parse_args(argv)
    if args.action == "connect" and not args.probe:
        parser.error("connect requires --probe")
    if args.output is not None and args.action != "export":
        parser.error("--output requires export")
    preview = args.action == "onexray-preview"
    if preview and args.file is not None:
        parser.error("onexray-preview reads its input from stdin")
    if not preview and args.file is None:
        parser.error("file is required")
    try:
        if preview:
            data = sys.stdin.buffer.read(MAX_ENVELOPE_BYTES + 1)
        else:
            with args.file.open("rb") as source:
                data = source.read(MAX_ENVELOPE_BYTES + 1)
        if len(data) > MAX_ENVELOPE_BYTES:
            raise MalformedEnvelope("input too large")
        if data.startswith(b"NPVS"):
            raise CommandError("npvs_decoder_unavailable")
        entries, lock = open_npvt(data, args.apk)
        if preview:
            response = json.dumps(one_xray_preview(entries, lock), separators=(",", ":")).encode("ascii")
            if len(response) > MAX_ENVELOPE_BYTES:
                raise CommandError("preview_too_large")
            sys.stdout.buffer.write(response)
            return 0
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
        elif args.action == "export":
            if args.output is None:
                sys.stdout.buffer.write(config + b"\n")
            else:
                write_config(args.output, config)
                print(json.dumps({"status": "exported"}), file=sys.stderr)
        elif args.action == "copy":
            copy_config(config)
            print(json.dumps({"status": "copied"}), file=sys.stderr)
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
