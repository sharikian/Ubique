"""Manage a cancellable desktop connection using the existing Xray helpers."""

from contextlib import suppress
from dataclasses import dataclass
import json
import math
from os import devnull
from pathlib import Path
import socket
import subprocess
from threading import Event, Thread
from time import monotonic

from npv_connect import (
    CommandError, ENGINE_ARGS, check_profile, executable, load_profile,
    stop, wait_for_socks,
)
from npv_input import inspect_npv, parse_open_configs
from npvt_envelope import MAX_ENVELOPE_BYTES, MalformedEnvelope, UnsupportedVersion
from xray_profile import ProfileError, prepare_xray_config

SOCKS_PORT = 10808
STATS_TAG = "desktop-proxy"
COUNTER_PREFIX = f"outbound>>>{STATS_TAG}>>>traffic>>>"
CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
DEFAULT_PROBE_URL = "https://cp.cloudflare.com/generate_204"
PROBE_INTERVAL = 15
PROBE_TIMEOUT = 12


@dataclass(frozen=True)
class Metrics:
    upload: float | None = None
    download: float | None = None
    latency_ms: float | None = None


def _with_stats(config, address):
    config = json.loads(config)
    config["outbounds"][0]["tag"] = STATS_TAG
    config["stats"] = {}
    config["policy"] = {"system": {"statsOutboundUplink": True, "statsOutboundDownlink": True}}
    config["api"] = {"tag": "desktop-stats", "listen": address, "services": ["StatsService"]}
    return json.dumps(config).encode("ascii")


def _counters(engine, address):
    try:
        result = subprocess.run(
            [engine, "api", "statsquery", f"--server={address}", "-timeout", "1",
             "-pattern", COUNTER_PREFIX],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=1.5, check=True, creationflags=CREATE_NO_WINDOW,
        )
        entries = json.loads(result.stdout)["stat"]
        counts = {
            entry["name"]: int(entry.get("value", 0))
            for entry in entries if entry["name"].startswith(COUNTER_PREFIX)
        }
        return tuple(counts[COUNTER_PREFIX + direction] for direction in ("uplink", "downlink"))
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        return None


def _start_probe(curl, url, head_only):
    method = ["--head"] if head_only else []
    process = subprocess.Popen(
        [curl, "--disable", "--noproxy", "",
         "--proxy", f"socks5h://127.0.0.1:{SOCKS_PORT}",
         "--fail", "--silent", "--max-time", str(PROBE_TIMEOUT),
         "--proto", "=http,https", "--output", devnull, "--write-out", "%{time_starttransfer}",
         *method, "--config", "-"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        creationflags=CREATE_NO_WINDOW,
    )
    try:
        with process.stdin as options:
            options.write(f"url = {json.dumps(url, ensure_ascii=False)}\n".encode("utf-8"))
        process.stdin = None
    except OSError:
        with process.stdout:
            stop(process)
        raise
    return process


def _read_latency(process):
    output, _ = process.communicate()
    if process.returncode == 0:
        try:
            latency = float(output) * 1000
        except ValueError:
            return None
        if math.isfinite(latency) and latency > 0:
            return latency
    return None


def read_profile(path: Path) -> tuple[bytes, tuple[str, ...], bool]:
    """Return the file, display labels, and whether a compatible decoder is needed."""
    with path.open("rb") as source:
        data = source.read(MAX_ENVELOPE_BYTES + 1)
    if len(data) > MAX_ENVELOPE_BYTES:
        raise MalformedEnvelope("input exceeds size limit")
    if data.lstrip().startswith(b"{"):
        prepare_xray_config(data, SOCKS_PORT)
        return data, ("Xray profile",), False
    if data.startswith(b"NPVO1\n"):
        entries = parse_open_configs(data)
        if not entries:
            raise ProfileError("empty open profile list")
        labels = []
        for index, entry in enumerate(entries, start=1):
            name = entry.get("name")
            if isinstance(name, str):
                name = "".join(char for char in name[:80] if char.isprintable()).strip()
            else:
                name = ""
            labels.append(f"{index}. {name}" if name else f"Profile {index}")
        return data, tuple(labels), False
    metadata = inspect_npv(data)
    return data, (metadata["version"],), True


class Connection(Thread):
    """Own the engine process from validation through final cleanup."""

    def __init__(self, data, profile, decoder, engine_name, url, notify):
        super().__init__(name="npv-connection")
        self.data = data
        self.profile = profile
        self.decoder = decoder
        self.engine_name = engine_name
        self.url = url
        self.notify = notify
        self.cancelled = Event()
        self.process = None

    def disconnect(self):
        self.cancelled.set()
        process = self.process
        if process is not None and process.poll() is None:
            with suppress(OSError):
                process.terminate()

    def run(self):
        status = "disconnected"
        try:
            self._run_connection()
        except UnsupportedVersion:
            status = "unsupported_version"
        except MalformedEnvelope:
            status = "malformed_envelope"
        except ProfileError:
            status = "invalid_profile"
        except CommandError as error:
            status = str(error)
        except OSError:
            status = "local_io_error"
        except Exception:
            status = "unexpected_error"
        finally:
            if self.process is not None:
                with suppress(OSError):
                    stop(self.process)
            self.notify("disconnected" if self.cancelled.is_set() else status)

    def _run_connection(self):
        self.notify("validating")
        data = self.data
        self.data = None
        if self.cancelled.is_set():
            return
        if self.decoder is not None:
            try:
                executable(self.decoder)
            except CommandError:
                raise CommandError("decoder_not_found") from None
        document = load_profile(data, self.decoder, self.profile)
        config = prepare_xray_config(document, SOCKS_PORT)
        if self.cancelled.is_set():
            return
        try:
            engine = executable(self.engine_name)
        except CommandError:
            raise CommandError("engine_not_found") from None
        try:
            curl = executable("curl")
        except CommandError:
            if self.url:
                raise CommandError("curl_not_found") from None
            curl = None

        with socket.socket() as api, socket.socket() as socks:
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                socks.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            else:
                socks.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                socks.bind(("127.0.0.1", SOCKS_PORT))
            except OSError:
                raise CommandError("socks_port_unavailable") from None
            api.bind(("127.0.0.1", 0))
            address = f"127.0.0.1:{api.getsockname()[1]}"
            config = _with_stats(config, address)
            check_profile(engine, config)
            if self.cancelled.is_set():
                return

        self.notify("starting")
        self.process = subprocess.Popen(
            [engine, *ENGINE_ARGS], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, creationflags=CREATE_NO_WINDOW,
        )
        with self.process.stdin as stream:
            if self.cancelled.is_set():
                return
            try:
                stream.write(config)
            except BrokenPipeError:
                raise CommandError("engine_exited") from None
        wait_for_socks(self.process, SOCKS_PORT)
        if self.cancelled.is_set():
            return
        self._monitor(engine, address, curl)

    def _monitor(self, engine, address, curl):
        verifying = bool(self.url)
        if verifying:
            self.notify("verifying")
        else:
            self.notify("connected")
        url = self.url or DEFAULT_PROBE_URL
        active_probe = None
        next_probe = next_sample = 0.0
        latency = previous = None
        try:
            while not self.cancelled.is_set():
                if self.process.poll() is not None:
                    raise CommandError("engine_exited")
                now = monotonic()
                if active_probe is not None and active_probe.poll() is not None:
                    latency = _read_latency(active_probe)
                    active_probe = None
                    if verifying:
                        if latency is None:
                            raise CommandError("probe_failed")
                        verifying = False
                        self.notify("verified")
                if curl and active_probe is None and now >= next_probe:
                    next_probe = now + PROBE_INTERVAL
                    try:
                        active_probe = _start_probe(curl, url, head_only=not self.url)
                    except OSError:
                        if verifying:
                            raise CommandError("probe_failed") from None
                        curl = None
                        latency = None
                if not verifying and now >= next_sample:
                    counters = _counters(engine, address)
                    sampled = monotonic()
                    next_sample = now + 1
                    upload = download = None
                    if counters is not None and previous is not None:
                        old_counts, previous_time = previous
                        elapsed = sampled - previous_time
                        if all(new >= old for new, old in zip(counters, old_counts)):
                            upload, download = (
                                (new - old) / elapsed for new, old in zip(counters, old_counts)
                            )
                    previous = (counters, sampled) if counters is not None else None
                    self.notify(Metrics(upload, download, latency))
                self.cancelled.wait(0.15)
        finally:
            if active_probe is not None:
                with active_probe.stdout:
                    with suppress(OSError):
                        stop(active_probe)
