"""Build the desktop bundle on the target operating system.

Install the pinned build dependencies in a dedicated environment first. Xray
and its license must be present in vendor/engines for the current platform.
"""

from pathlib import Path
import platform
import subprocess
import sys


def main():
    root = Path(__file__).resolve().parents[1]
    if platform.machine().lower() not in {"x86_64", "amd64"}:
        raise SystemExit("Only x86_64 builds are supported")
    if sys.platform.startswith("linux"):
        target = "linux-x64"
    elif sys.platform == "win32":
        target = "windows-x64"
    else:
        raise SystemExit("Build on Linux or Windows")
    engine = root / "vendor" / "engines" / target
    binary = engine / ("xray.exe" if sys.platform == "win32" else "xray")
    if not binary.is_file() or not (engine / "LICENSE").is_file():
        raise SystemExit("Xray and its license are required in " + str(engine))
    subprocess.run([
        sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean",
        "--windowed", "--name", "NapsterDesktop",
        "--add-data", f"{engine}:vendor/engines/{target}",
        "--distpath", str(root / "dist" / target),
        "--workpath", str(root / "build" / target),
        "--specpath", str(root / "build"),
        str(root / "tools" / "npv_desktop.py"),
    ], check=True, cwd=root)


if __name__ == "__main__":
    main()
