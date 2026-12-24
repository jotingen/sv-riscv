#!/usr/bin/env python3
"""Generate the three-channel RVFI monitor from riscv-formal."""
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
MONITOR = ROOT / "submodules" / "riscv-formal" / "monitor"


def generate(output):
    with tempfile.TemporaryDirectory(prefix="rvfi-", dir=output.parent) as directory:
        generated = Path(directory) / output.name
        with generated.open("wb") as stream:
            subprocess.run(
                [sys.executable, "generate.py", "-i", "rv32imc", "-c", "3",
                 "-a", "-p", "riscv_rvfimon"],
                cwd=MONITOR,
                stdout=stream,
                check=True,
            )
        generated.replace(output)


if __name__ == "__main__":
    generate(ROOT / "tb" / "riscv_rvfimon.v")
