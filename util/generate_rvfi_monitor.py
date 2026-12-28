#!/usr/bin/env python3
"""Generate the three-channel RVFI monitor from riscv-formal."""
import subprocess
import sys
import tempfile
from pathlib import Path

from tool_env import setup_tool_path


ROOT = Path(__file__).resolve().parent.parent
MONITOR = ROOT / "vendor" / "riscv-formal" / "monitor"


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
        text = generated.read_text(encoding="utf-8")
        # Isolate signed arithmetic from unsigned branches of the upstream ternary.
        for operator in ("/", "%"):
            expression = f"$signed(rvfi_rs1_rdata) {operator} $signed(rvfi_rs2_rdata)"
            if text.count(expression) != 1:
                raise RuntimeError(f"Expected one RVFI signed {operator} expression")
            text = text.replace(expression, f"$unsigned({expression})")
        # Questa evaluates the unselected DIVU arm too; the zero case is already handled.
        divu = "rvfi_rs1_rdata / rvfi_rs2_rdata"
        if text.count(divu) != 1:
            raise RuntimeError("Expected one RVFI unsigned division expression")
        text = text.replace(
            divu, "rvfi_rs1_rdata / (rvfi_rs2_rdata == 0 ? 32'd1 : rvfi_rs2_rdata)"
        )
        generated.write_text(text, encoding="utf-8", newline="\n")
        generated.replace(output)


if __name__ == "__main__":
    setup_tool_path()
    generate(ROOT / "dv" / "tb" / "riscv_rvfimon.v")
