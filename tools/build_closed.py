"""Build a standalone closed-profile CLI on the current operating system."""

import argparse
import hashlib
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

from npvt_decoder import _tables


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apk", default="vendor/Npv.apk")
    parser.add_argument("--tables", type=Path, help="pre-extracted build input")
    parser.add_argument("--export-tables", type=Path, help="write build input for another OS")
    parser.add_argument("--engine-dir", type=Path, help="directory containing compatible Xray")
    args = parser.parse_args()
    if args.tables:
        blob = args.tables.read_bytes()
    else:
        byte_table, *word_tables = _tables(args.apk)
        blob = bytes(value for row in byte_table for value in row)
        blob += struct.pack(">8192I", *(value for table in word_tables for row in table for value in row))
    if len(blob) != 36864:
        raise SystemExit("invalid table data")
    if args.export_tables:
        args.export_tables.write_bytes(blob)
        return
    root = Path(__file__).resolve().parents[1]
    target = "windows-x64" if sys.platform == "win32" else "linux-x64"
    engine_dir = args.engine_dir or root / "vendor" / "engines" / ("windows-compat" if sys.platform == "win32" else "linux-compat")
    engine = engine_dir / ("xray.exe" if sys.platform == "win32" else "xray")
    expected = ("a6a37bbc73a1eaa08abf0537e1d22097afa14be0d92c3ce8b8a808c16c205366" if sys.platform == "win32"
                else "4d10fb6441551e5fcd084e473a7cf9ab1e98d361cb9ec7dfb38a6dc6bba5998f")
    if not engine.is_file() or hashlib.sha256(engine.read_bytes()).hexdigest() != expected:
        raise SystemExit("Xray 25.3.6 binary missing or failed integrity check")
    for name in ("LICENSE", "geoip.dat", "geosite.dat"):
        if not (engine_dir / name).is_file():
            raise SystemExit("Xray companion file missing: " + name)
    with tempfile.TemporaryDirectory(prefix="npvt-build-") as temp:
        tables = Path(temp) / "npvt_tables.bin"
        tables.write_bytes(blob)
        subprocess.run([
            sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--onefile",
            "--name", "npv-closed-import", "--add-data", f"{tables}:.",
            "--add-binary", f"{engine}:compat",
            "--add-data", f"{engine_dir / 'LICENSE'}:compat",
            "--add-data", f"{engine_dir / 'geoip.dat'}:compat",
            "--add-data", f"{engine_dir / 'geosite.dat'}:compat",
            "--distpath", str(root / "dist" / target),
            "--workpath", str(root / "build" / (target + "-closed")),
            "--specpath", str(root / "build"), str(root / "tools" / "closed_cli.py"),
        ], check=True, cwd=root)


if __name__ == "__main__":
    main()
