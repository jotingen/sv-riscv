"""Run fixed-work memory microbenchmarks on the standalone cached RISC-V core."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

from tool_env import setup_tool_path


ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / "build" / "memory-bench"
PORT = ROOT / "dv" / "sw" / "coremark"
SOURCE = PORT.parent / "memory-bench" / "memory_bench.c"
WORKLOADS = ("startup", "render", "sv32")


def run(*args):
    return subprocess.run(args, check=True, cwd=ROOT, text=True, stdout=subprocess.PIPE).stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workload", choices=WORKLOADS, action="append")
    parser.add_argument("--drain", choices=("serial", "pipelined", "both"), default="both")
    parser.add_argument("--line-delay", type=int, default=8, help="extra cycles per line request (default: 8)")
    parser.add_argument("--reuse-simulator", action="store_true", help="skip building the simulator models")
    parser.add_argument("--gcc", default=os.getenv("RISCV_GCC"))
    args = parser.parse_args()
    if not 0 <= args.line_delay <= 1024:
        parser.error("--line-delay must be in 0..1024")
    try:
        gcc = args.gcc or next((path for prefix in ("riscv-none-elf", "riscv32-unknown-elf",
                   "riscv64-unknown-elf") if (path := shutil.which(prefix + "-gcc"))), None)
        if not gcc:
            raise ValueError("bare-metal RISC-V GCC not found; pass --gcc or set RISCV_GCC")
        objcopy = run(gcc, "-print-prog-name=objcopy").strip()
        nm = run(gcc, "-print-prog-name=nm").strip()
        WORK.mkdir(parents=True, exist_ok=True)
        binaries = {}
        for workload in args.workload or WORKLOADS:
            elf, image = (WORK / f"{workload}.{ext}" for ext in ("elf", "hex"))
            run(gcc, "-O2", "-march=rv32imac_zicsr", "-mabi=ilp32", "-mcmodel=medany",
                "-ffreestanding", "-nostdlib", "-msmall-data-limit=0", "-mno-relax", "-Wl,--no-relax",
                f"-T{PORT / 'link.ld'}", f"-D{workload.upper()}", PORT / "start.S", SOURCE, "-o", elf)
            run(objcopy, "-O", "verilog", elf, image)
            symbols = dict((parts[-1], parts[0]) for line in run(nm, "--defined-only", elf).splitlines()
                           if len(parts := line.split()) == 3)
            binaries[workload] = (image, symbols)
        for drain in ("serial", "pipelined") if args.drain == "both" else (args.drain,):
            model = WORK / drain
            if not args.reuse_simulator:
                print(f"Building {drain} drain model", flush=True)
                subprocess.run([sys.executable, ROOT / "util" / "run-coremark.py", "--build-simulator",
                                "--fetch-lines", "--store-buffer", "--no-ram-reads", "--l1-lines", "512",
                                "--store-pipeline", str(int(drain == "pipelined")), "--mdir", model],
                               check=True, cwd=ROOT)
            sim = model / ("riscv_tests_tb.exe" if os.name == "nt" else "riscv_tests_tb")
            for workload, (image, syms) in binaries.items():
                log = WORK / f"{workload}-{drain}-delay{args.line_delay}.log"
                with log.open("w", encoding="ascii") as report:
                    result = subprocess.run([
                        sim, f"+hex={image}", f"+tohost={syms['tohost']}", f"+name={workload}",
                        f"+line-delay={args.line_delay}", f"+measure-start={syms['bench_start']}",
                        f"+measure-end={syms['bench_end']}", "+timeout=20000000", "+strict-traps", "+profile",
                    ], cwd=ROOT, stdout=report, stderr=subprocess.STDOUT)
                text = log.read_text(encoding="ascii", errors="replace")
                windows = re.findall(r"Benchmark window: (\d+) cycles, (\d+) instructions", text)
                if result.returncode or f"riscv_tests_tb {workload} passed" not in text or len(windows) != 1:
                    raise ValueError(f"{workload}/{drain} did not complete correctly; see {log}")
                overlap = re.search(r"store drain accepts with a previous response pending: (\d+)", text)
                if not overlap or (workload != "sv32" and (int(overlap[1]) > 0) != (drain == "pipelined")):
                    raise ValueError(f"{workload}/{drain} did not exercise the selected drain mode; see {log}")
                cycles, instructions = windows[0]
                print(f"{workload:8} {drain:9} {cycles:>9} cycles  {instructions:>8} instructions", flush=True)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Memory benchmark: {error}\n")


if __name__ == "__main__":
    setup_tool_path()
    main()
