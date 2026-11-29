#!/usr/bin/env python3
"""Install and load the per-user Claude Switcher usage collector on macOS."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time


LABEL = "com.lemelson.claude-usage"
INTERVAL = 120


def stable_python():
    """Prefer the unversioned Homebrew symlink so minor Python upgrades do not break the LaunchAgent."""
    for candidate in ("/opt/homebrew/bin/python3", "/usr/local/bin/python3"):
        if os.access(candidate, os.X_OK):
            return candidate
    found = shutil.which("python3")
    return found or sys.executable


def wait_unloaded(target, timeout=3.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if subprocess.run(["/bin/launchctl", "print", target], capture_output=True).returncode != 0:
            return
        time.sleep(0.15)


def bootstrap_with_retry(domain, path, attempts=3):
    last_err = None
    for i in range(attempts):
        try:
            subprocess.run(["/bin/launchctl", "bootstrap", domain, str(path)], check=True)
            return
        except subprocess.CalledProcessError as exc:
            last_err = exc
            if i + 1 < attempts:
                time.sleep(0.35)
    raise last_err


def atomic_write(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        temp = Path(tmp.name)
        try:
            tmp.write(data)
            tmp.close()
            temp.replace(path)
        finally:
            temp.unlink(missing_ok=True)


def main():
    tick = Path(__file__).resolve().with_name("tick.py")
    log_dir = Path.home() / "Library/Logs/ClaudeSwitcher"
    log_dir.mkdir(parents=True, exist_ok=True)
    log = str(log_dir / "usage-agent.log")
    path = Path.home() / "Library/LaunchAgents" / f"{LABEL}.plist"
    path.parent.mkdir(parents=True, exist_ok=True)
    settings = plistlib.dumps({
        "Label": LABEL,
        "ProgramArguments": [stable_python(), str(tick)],
        "RunAtLoad": True,
        "StartInterval": INTERVAL,
        "StandardOutPath": log,
        "StandardErrorPath": log,
    })

    domain = f"gui/{os.getuid()}"
    target = f"{domain}/{LABEL}"
    previous = path.read_bytes() if path.exists() else None
    loaded = subprocess.run(["/bin/launchctl", "print", target], capture_output=True).returncode == 0
    if loaded:
        subprocess.run(["/bin/launchctl", "bootout", target], check=True)
        wait_unloaded(target)
    try:
        atomic_write(path, settings)
        bootstrap_with_retry(domain, path)
    except (OSError, subprocess.CalledProcessError):
        if previous is None:
            path.unlink(missing_ok=True)
        else:
            atomic_write(path, previous)
            if loaded:
                bootstrap_with_retry(domain, path)
        raise
    print(f"Loaded {target} every {INTERVAL} seconds ({stable_python()})")


if __name__ == "__main__":
    main()
