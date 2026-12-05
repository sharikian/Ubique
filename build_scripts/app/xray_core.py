"""Build libXray with Ubique's pinned Xray-core TLS compatibility patch."""

import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

from app.command_line import get_env, run_command


CORE_MODULE = "github.com/xtls/xray-core"
CORE_VERSION = "v1.260327.1-0.20261109052709-676eaf66f8f0"
PATCH = Path(__file__).resolve().parents[1] / "patches/xray-core-legacy-tls.patch"
GEODATA_FILES = ("geoip.dat", "geosite.dat")


def build_patched_libxray(lib_dir: Path, platform_args: list[str]):
    lib_dir = lib_dir.resolve()
    go_mod = (lib_dir / "go.mod").read_text(encoding="utf-8")
    pin = re.search(rf"(?m)^\s*{re.escape(CORE_MODULE)}\s+(\S+)", go_mod)
    if not pin or pin[1] != CORE_VERSION:
        raise RuntimeError(f"The TLS patch requires {CORE_MODULE}@{CORE_VERSION}")
    overrides = {}
    env = get_env()
    if env.get("GOPROXY") == "off":
        missing = [name for name in GEODATA_FILES if not (lib_dir / "dat" / name).is_file()]
        if missing:
            raise FileNotFoundError(
                f"Offline build requires preexisting libXray dat files: {', '.join(missing)}"
            )
        overrides = {
            "GONOPROXY": "none",
            "GOSUMDB": "off",
            "GOTOOLCHAIN": "local",
            "GOVCS": "*:off",
        }
        env.update(overrides)
    go = shutil.which("go", path=env["PATH"])
    if go is None:
        raise FileNotFoundError("Go is required to build the patched Xray-core")
    download = subprocess.run(
        [go, "mod", "download", "-json", f"{CORE_MODULE}@{CORE_VERSION}"],
        cwd=lib_dir,
        env=env,
        capture_output=True,
        text=True,
    )
    if download.returncode:
        detail = download.stderr.strip()
        if not detail:
            try:
                detail = json.loads(download.stdout)["Error"]
            except (ValueError, KeyError):
                detail = download.stdout.strip()
        raise RuntimeError(f"Could not resolve {CORE_MODULE}@{CORE_VERSION}: {detail}")
    cached = Path(json.loads(download.stdout)["Dir"])
    core_dir = lib_dir.with_name("Xray-core")
    # libXray's local build uses this exact sibling path. mkdir will refuse
    # any existing checkout and keeps parallel invocations from replacing it.
    core_dir.mkdir()
    try:
        for source in cached.rglob("*"):
            target = core_dir / source.relative_to(cached)
            if source.is_dir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, target)
        run_command(
            ["git", "-c", "core.autocrlf=false", "apply", "--no-index", str(PATCH)],
            cwd=str(core_dir),
            env={"GIT_CEILING_DIRECTORIES": str(core_dir.parent)},
        )
        run_command(
            [sys.executable, "build/main.py", *platform_args, "local"],
            cwd=str(lib_dir),
            env=overrides,
        )
    finally:
        shutil.rmtree(core_dir)


if __name__ == "__main__":
    build_patched_libxray(Path(sys.argv[1]), sys.argv[2:])
