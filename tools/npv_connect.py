"""Inspect profiles and run an Xray connection through a loopback SOCKS port."""

import argparse
import json
from pathlib import Path
import platform
import shutil
import socket
import subprocess
import sys
import time
from urllib.parse import urlsplit

from npv_input import inspect_npv, parse_open_configs
from npvo_profile import translate_open_profile
from npvt_envelope import MAX_ENVELOPE_BYTES, MalformedEnvelope, UnsupportedVersion
from xray_profile import ProfileError, prepare_xray_config

ENGINE_ARGS = ("run", "-format", "json", "-config", "stdin:")
DECODER_ERRORS = {
    20: "passphrase_required",
    21: "recipient_key_required",
    22: "profile_expired",
    23: "unsupported_version",
    24: "issuer_restricts_export",
}


class CommandError(Exception):
    """A safe status that can be printed without revealing profile data."""


def executable(name):
    candidate = shutil.which(name)
    if candidate is None:
        raise CommandError("executable_not_found")
    return str(Path(candidate).resolve())


def default_engine():
    if platform.machine().lower() in {"x86_64", "amd64"}:
        engines = Path(__file__).resolve().parents[1] / "vendor" / "engines"
        if sys.platform.startswith("linux"):
            bundled = engines / "linux-x64" / "xray"
        elif sys.platform == "win32":
            bundled = engines / "windows-x64" / "xray.exe"
        else:
            bundled = None
        if bundled is not None and bundled.is_file():
            return str(bundled)
    return "xray"


def load_profile(data, decoder=None, profile=None):
    if data.lstrip().startswith(b"{"):
        if profile is not None:
            raise CommandError("profile_selection_not_applicable")
        return data
    if data.startswith(b"NPVO1\n"):
        entries = parse_open_configs(data)
        if profile is None:
            if len(entries) != 1:
                raise CommandError("profile_selection_required")
            profile = 1
        if not 1 <= profile <= len(entries):
            raise CommandError("profile_out_of_range")
        return translate_open_profile(entries[profile - 1])
    inspect_npv(data)
    if profile is not None:
        raise CommandError("profile_selection_not_applicable")
    if decoder is None:
        raise CommandError("needs_authorized_decoder")
    program = executable(decoder)
    try:
        result = subprocess.run(
            [program], input=data, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, timeout=15, check=False,
        )
    except subprocess.TimeoutExpired:
        raise CommandError("decoder_timeout") from None
    if result.returncode:
        raise CommandError(DECODER_ERRORS.get(result.returncode, "decoder_failed"))
    if not result.stdout.lstrip().startswith(b"{"):
        raise CommandError("decoder_invalid_output")
    return result.stdout


def check_profile(engine, config):
    try:
        result = subprocess.run(
            [engine, *ENGINE_ARGS, "-test"],
            input=config, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            timeout=10, check=False,
        )
    except subprocess.TimeoutExpired:
        raise CommandError("engine_validation_timeout") from None
    if result.returncode:
        raise CommandError("engine_rejected_profile")


def wait_for_socks(process, port):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise CommandError("engine_exited")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.25) as peer:
                peer.sendall(b"\x05\x01\x00")
                with peer.makefile("rb") as response:
                    if response.read(2) == b"\x05\x00" and process.poll() is None:
                        return
        except OSError:
            pass
        time.sleep(0.05)
    raise CommandError("socks_startup_timeout")


def probe_url(value):
    try:
        url = urlsplit(value)
        valid = (
            url.scheme in {"http", "https"} and url.hostname
            and url.username is None and url.password is None and not url.fragment
        )
        if valid:
            _ = url.port
            return value
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("expected an HTTP(S) URL without credentials")


def probe(curl, port, url):
    try:
        result = subprocess.run(
            [curl, "--disable", "--noproxy", "",
             "--proxy", f"socks5h://127.0.0.1:{port}",
             "--fail", "--silent", "--max-time", "12", "--proto", "=http,https",
             "--url", url],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, timeout=15, check=False,
        )
    except subprocess.TimeoutExpired:
        raise CommandError("probe_failed") from None
    if result.returncode:
        raise CommandError("probe_failed")


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def connect(engine, curl, config, port, url, once):
    with socket.socket() as reservation:
        # Permit a recently closed local connection in TIME_WAIT, while a
        # live listener on this port still prevents the bind on Linux.
        if sys.platform.startswith("linux"):
            reservation.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            reservation.bind(("127.0.0.1", port))
        except OSError:
            raise CommandError("socks_port_unavailable") from None
    process = subprocess.Popen(
        [engine, *ENGINE_ARGS], stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    try:
        with process.stdin as input_stream:
            try:
                input_stream.write(config)
            except BrokenPipeError:
                raise CommandError("engine_exited") from None
        wait_for_socks(process, port)
        probe(curl, port, url)
        print(json.dumps({"status": "connected", "listener": f"127.0.0.1:{port}"}), flush=True)
        if not once:
            process.wait()
            raise CommandError("engine_exited")
    finally:
        stop(process)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("inspect", "check", "connect"))
    parser.add_argument("file", type=Path)
    parser.add_argument("--decoder", help="explicitly trusted local decoder for protected NPV")
    parser.add_argument("--profile", type=int, help="1-based profile index in an open NPVO1 export")
    parser.add_argument("--xray", default=default_engine(), help="Xray executable path")
    parser.add_argument("--port", type=int, default=10808, help="loopback SOCKS port")
    parser.add_argument("--probe", type=probe_url, help="HTTP(S) test URL reached through the proxy")
    parser.add_argument("--once", action="store_true", help="stop immediately after a passing probe")
    args = parser.parse_args(argv)
    if args.action == "connect" and not args.probe:
        parser.error("connect requires --probe")
    try:
        with args.file.open("rb") as source:
            data = source.read(MAX_ENVELOPE_BYTES + 1)
        if len(data) > MAX_ENVELOPE_BYTES:
            raise MalformedEnvelope("input exceeds size limit")
        if args.action == "inspect":
            if data.lstrip().startswith(b"{"):
                prepare_xray_config(data, args.port)
                result = {"status": "xray_profile"}
            else:
                result = inspect_npv(data)
            print(json.dumps(result))
            return 0
        document = load_profile(data, args.decoder, args.profile)
        config = prepare_xray_config(document, args.port)
        engine = executable(args.xray)
        check_profile(engine, config)
        if args.action == "check":
            print(json.dumps({"status": "validated"}))
        else:
            connect(engine, executable("curl"), config, args.port, args.probe, args.once)
    except UnsupportedVersion:
        status = "unsupported_version"
    except MalformedEnvelope:
        status = "malformed_envelope"
    except ProfileError:
        status = "unsupported_or_invalid_xray_profile"
    except CommandError as error:
        status = str(error)
    except OSError:
        status = "local_io_error"
    except KeyboardInterrupt:
        return 130
    else:
        return 0
    print(json.dumps({"status": status}), file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
