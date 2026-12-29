#!/usr/bin/env python3
"""Cross-compile the static workspace agent into the image build context."""
from pathlib import Path
import os
import subprocess

ROOT = Path(__file__).resolve().parents[1]
AGENT_DIR = ROOT / "agent"
OUTPUT = ROOT / "image" / "agent"


def main():
    env = os.environ.copy()
    env.setdefault("CGO_ENABLED", "0")
    env.setdefault("GOOS", "linux")
    env.setdefault("GOARCH", "amd64")
    env.setdefault("GOTOOLCHAIN", "local")
    subprocess.run(
        [
            "go",
            "build",
            "-trimpath",
            "-ldflags",
            "-s -w",
            "-o",
            str(OUTPUT),
            ".",
        ],
        cwd=AGENT_DIR,
        env=env,
        check=True,
    )
    OUTPUT.chmod(0o755)
    print(f"built {OUTPUT} ({OUTPUT.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
