"""Build a standalone closed-profile CLI on the current operating system."""

import argparse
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
    with tempfile.TemporaryDirectory(prefix="npvt-build-") as temp:
        tables = Path(temp) / "npvt_tables.bin"
        tables.write_bytes(blob)
        subprocess.run([
            sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--onefile",
            "--name", "npv-closed-import", "--add-data", f"{tables}:.",
            "--distpath", str(root / "dist" / target),
            "--workpath", str(root / "build" / (target + "-closed")),
            "--specpath", str(root / "build"), str(root / "tools" / "closed_cli.py"),
        ], check=True, cwd=root)


if __name__ == "__main__":
    main()
