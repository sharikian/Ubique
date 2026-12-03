import base64
from contextlib import redirect_stdout
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import threading
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))

from npv_connect import (
    ENGINE_ARGS, CommandError, check_profile, connect, default_engine, load_profile, stop,
)
from npv_input import inspect_npv, parse_open_configs
from npvo_profile import translate_open_profile
from npvt_envelope import MalformedEnvelope, UnsupportedVersion
from xray_profile import ProfileError, prepare_xray_config


def wrapped(value):
    return "npvs1:" + base64.urlsafe_b64encode(value.encode()).decode().rstrip("=")


def vless(**changes):
    values = {
        "configType": 5,
        "server": wrapped("127.0.0.1"),
        "serverPort": wrapped("443"),
        "password": wrapped("123e4567-e89b-12d3-a456-426614174000"),
        "method": wrapped("none"),
        "network": wrapped("ws"),
        "host": wrapped("example.test"),
        "path": wrapped("/tunnel"),
        "persistJson": False,
    }
    values.update(changes)
    return {"address": "", "name": "", "v2rayProfile": values}


def open_file(*entries):
    return b"NPVO1\n" + json.dumps({"configs": entries}).encode()


class EnvelopeTests(unittest.TestCase):
    def test_detect_open_by_content(self):
        blob = open_file(vless(), vless())
        self.assertEqual(inspect_npv(blob), {
            "status": "open_configs", "version": "NPVO1", "config_count": 2,
        })
        self.assertEqual(len(parse_open_configs(blob)), 2)

    def test_reject_ambiguous_open_documents(self):
        for blob in (
            b'NPVO1\n{"configs":[],"configs":[]}',
            b'NPVO1\n{"configs":[],"issuer_restricts_export":true}',
            b'NPVO1\n{"configs":[1]}',
            b'NPVO1\n{"configs":[{"x":Infinity}]}',
        ):
            with self.subTest(blob=blob), self.assertRaises(MalformedEnvelope):
                parse_open_configs(blob)

    def test_protected_framing_has_no_embedded_decoder(self):
        legacy = b"NPVT1\nYQ==,Yg==,Yw=="
        header = bytearray(53)
        header[0], header[50] = 1, 2
        modern = b"NPVS\x05" + len(header).to_bytes(4, "big") + bytes(header) + b"opaque"
        self.assertEqual(inspect_npv(modern)["advertised_method"], "app_key")
        for blob in (legacy, modern):
            with self.subTest(version=inspect_npv(blob)["version"]):
                with self.assertRaisesRegex(CommandError, "needs_authorized_decoder"):
                    load_profile(blob)

    def test_invalid_framing(self):
        with self.assertRaises(MalformedEnvelope):
            inspect_npv(b"NPVS\x05\x00\x00\x00\x40short")
        with self.assertRaises(UnsupportedVersion):
            inspect_npv(b"NPVO2\n{}")


class TranslationTests(unittest.TestCase):
    def test_vless_websocket_maps_host_and_path(self):
        result = prepare_xray_config(translate_open_profile(vless()), 12345)
        doc = json.loads(result)
        outbound = doc["outbounds"][0]
        self.assertEqual(outbound["protocol"], "vless")
        self.assertEqual(outbound["settings"]["vnext"][0]["port"], 443)
        self.assertEqual(outbound["streamSettings"]["wsSettings"], {
            "host": "example.test", "path": "/tunnel",
        })
        self.assertEqual(doc["inbounds"][0]["listen"], "127.0.0.1")

    def test_shadowsocks_method_is_preserved(self):
        entry = vless(configType=3, network=wrapped("tcp"), method=wrapped("2022-blake3-chacha20-poly1305"),
                      host="", path="")
        result = json.loads(translate_open_profile(entry))["outbounds"][0]
        self.assertEqual(result["protocol"], "shadowsocks")
        self.assertEqual(result["settings"]["servers"][0]["method"], "2022-blake3-chacha20-poly1305")

    def test_security_and_unknown_settings_fail_closed(self):
        for entry in (
            vless(tlsAllowInsecure=True),
            vless(persistJson=True),
            vless(network=wrapped("tcp"), headerType=wrapped("none")),
            vless(password="npvs1:$$$"),
            vless(lock=True),
        ):
            with self.assertRaises(ProfileError):
                translate_open_profile(entry)

    def test_select_profile_with_one_based_index(self):
        blob = open_file(vless(), vless(serverPort=wrapped("8443")))
        with self.assertRaisesRegex(CommandError, "profile_selection_required"):
            load_profile(blob)
        with self.assertRaisesRegex(CommandError, "profile_out_of_range"):
            load_profile(blob, profile=3)
        profile = json.loads(load_profile(blob, profile=2))
        self.assertEqual(profile["outbounds"][0]["settings"]["vnext"][0]["port"], 8443)


class ProbeTarget(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/test":
            self.send_error(404)
            return
        self.server.hits += 1
        self.send_response(204)
        self.end_headers()

    def log_message(self, _format, *args):
        pass


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_open(process, port):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline and process.poll() is None:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.25):
                return
        except ConnectionRefusedError:
            time.sleep(0.05)
    raise RuntimeError("local test server failed to start")


@unittest.skipUnless(shutil.which(default_engine()) and shutil.which("curl"), "Xray and curl required")
class LoopbackTests(unittest.TestCase):
    def test_open_profile_tunnels_http_and_cleans_up(self):
        password = base64.b64encode(bytes(range(32))).decode("ascii")
        method = "2022-blake3-chacha20-poly1305"
        user_id = "123e4567-e89b-12d3-a456-426614174000"
        vless_settings = {"clients": [{"id": user_id}], "decryption": "none"}
        ss_settings = {"network": "tcp", "method": method, "password": password}
        fixtures = (
            ("shadowsocks", ss_settings, {"network": "tcp"}, vless(
                configType=3, password=wrapped(password), method=wrapped(method),
                network=wrapped("tcp"), host="", path="",
            )),
            ("vless", vless_settings, {
                "network": "ws", "wsSettings": {"host": "example.test", "path": "/tunnel"},
            }, vless()),
            ("vless", vless_settings, {
                "network": "tcp",
                "tcpSettings": {"header": {"type": "http", "request": {
                    "path": ["/tunnel"], "headers": {"Host": ["example.test"]},
                }}},
            }, vless(network=wrapped("tcp"), headerType=wrapped("http"))),
        )
        with ThreadingHTTPServer(("127.0.0.1", 0), ProbeTarget) as target:
            target.hits = 0
            thread = threading.Thread(target=target.serve_forever, daemon=True)
            thread.start()
            try:
                for protocol, settings, stream, entry in fixtures:
                    with self.subTest(protocol=protocol, transport=stream["network"]):
                        self.exercise(target, protocol, settings, stream, entry)
            finally:
                target.shutdown()
                thread.join(timeout=3)

    def exercise(self, target, protocol, settings, stream, entry):
        engine = default_engine()
        server_port, client_port = free_port(), free_port()
        config = {
            "log": {"loglevel": "none"},
            "inbounds": [{
                "listen": "127.0.0.1", "port": server_port, "protocol": protocol,
                "settings": settings, "streamSettings": stream,
            }],
            "outbounds": [{"protocol": "freedom", "settings": {"finalRules": [
                {"action": "allow", "network": "tcp", "ip": ["127.0.0.1/32"],
                 "port": str(target.server_port)},
                {"action": "block"},
            ]}}],
        }
        process = subprocess.Popen(
            [engine, *ENGINE_ARGS], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            with process.stdin as stdin:
                stdin.write(json.dumps(config).encode("ascii"))
            wait_open(process, server_port)
            entry["v2rayProfile"]["serverPort"] = wrapped(str(server_port))
            outbound = load_profile(open_file(entry))
            prepared = prepare_xray_config(outbound, client_port)
            check_profile(engine, prepared)
            url = f"http://127.0.0.1:{target.server_port}/test"
            before = target.hits
            with redirect_stdout(io.StringIO()):
                connect(engine, shutil.which("curl"), prepared, client_port, url, once=True)
            self.assertEqual(target.hits, before + 1)
            with socket.socket() as sock:
                self.assertNotEqual(sock.connect_ex(("127.0.0.1", client_port)), 0)
        finally:
            stop(process)


if __name__ == "__main__":
    unittest.main()
