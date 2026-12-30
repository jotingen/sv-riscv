"""Compare LINPACK, SGEMM and DGEMM on the cached core with F+D off and on."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

from tool_env import setup_tool_path


ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / "build" / "float-bench"
PORT = ROOT / "dv" / "sw" / "coremark"
SOURCE = PORT.parent / "float-bench"
WORKLOADS = {"linpack": (16, 32, 64), "sgemm": (8, 16, 32), "dgemm": (8, 16, 32)}
CONFIG = ("--fetch-lines", "--store-buffer", "--no-ram-reads", "--l1-lines", "512")


def run(*command):
    return subprocess.check_output(command, cwd=ROOT, text=True)


def benchmark(args, gcc, workloads):
    objcopy = run(gcc, "-print-prog-name=objcopy").strip()
    nm = run(gcc, "-print-prog-name=nm").strip()
    WORK.mkdir(parents=True, exist_ok=True)
    modes = ("soft", "hard") if args.mode == "both" else (args.mode,)
    for mode in modes:
        hardware = mode == "hard"
        model = ROOT / "dv" / "sim" / "coremark" / (
            f"verilator-lines-sb-noram{'-fp' if hardware else ''}-l1x512")
        if not args.reuse_simulator:
            subprocess.run([sys.executable, ROOT / "util" / "run-coremark.py",
                            "--build-simulator", *CONFIG, "--mdir", model,
                            *(["--fpu"] if hardware else [])], cwd=ROOT, check=True)
        sim = model / ("riscv_tests_tb.exe" if os.name == "nt" else "riscv_tests_tb")
        if not sim.is_file():
            raise ValueError(f"{sim} missing; remove --reuse-simulator to build it")
        for workload, size in workloads:
            name = f"{workload}-{mode}-{size}x{size}-i{args.iterations}"
            elf, image, log = (WORK / f"{name}.{ext}" for ext in ("elf", "hex", "log"))
            march = "rv32imafdc_zicsr" if hardware else "rv32imac_zicsr"
            run(gcc, "-O2", "-ffp-contract=off", f"-march={march}", "-mabi=ilp32", "-mcmodel=medany",
                "-ffreestanding", "-msmall-data-limit=0", "-mno-relax", "-nostartfiles",
                "-Wl,--no-relax", f"-T{PORT / 'link.ld'}", f"-DN={size}", f"-DITERATIONS={args.iterations}",
                *(["-DHARD_FLOAT"] if hardware else []), *(["-DSINGLE_PRECISION"] if workload == "sgemm" else []),
                PORT / "start.S", SOURCE / ("linpack.c" if workload == "linpack" else "gemm.c"),
                "--specs=nosys.specs", "-o", elf)
            run(objcopy, "-O", "verilog", elf, image)
            symbols = {parts[-1]: parts[0] for line in run(nm, "--defined-only", elf).splitlines()
                       if len(parts := line.split()) == 3}
            print(f"Running {name}; output: {log.relative_to(ROOT)}", flush=True)
            with log.open("w", encoding="ascii") as report:
                result = subprocess.run([sim, f"+hex={image}", f"+tohost={symbols['tohost']}",
                                         f"+console={symbols['console']}", f"+name={name}",
                                         f"+timeout={args.cycles}", "+strict-traps"],
                                        cwd=ROOT, stdout=report, stderr=subprocess.STDOUT)
            text = log.read_text(encoding="ascii", errors="replace")
            timings = re.findall(r"(?m)^Timed cycles: ([1-9][0-9]*)$", text)
            if (result.returncode or f"riscv_tests_tb {name} passed" not in text
                    or "%Fatal:" in text or len(timings) != args.iterations):
                raise ValueError(f"{name} did not complete and validate every iteration; see {log}")
            cycles = sum(map(int, timings))
            work = 2 * size**3 / 3 + 2 * size**2 if workload == "linpack" else 2 * size**3
            flop_per_cycle = args.iterations * work / cycles
            print(f"{workload:7} {mode:4} {size:3}x{size:<3} {args.iterations} iter  {cycles:>10,} cycles"
                  f"  {flop_per_cycle:.6f} MFLOP/s/MHz", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workload", choices=WORKLOADS, action="append", help="repeat to select multiple workloads")
    parser.add_argument("--size", type=int, action="append", help="matrix order; repeat for a sweep")
    parser.add_argument("--iterations", type=int, default=1, help="timed kernels per workload and matrix size")
    parser.add_argument("--cycles", type=int, default=250_000_000, help="simulator timeout per run")
    parser.add_argument("--mode", choices=("soft", "hard", "both"), default="both")
    parser.add_argument("--reuse-simulator", action="store_true")
    parser.add_argument("--gcc", default=os.environ.get("RISCV_GCC"))
    args = parser.parse_args()
    workloads = [(name, size) for name in (args.workload or WORKLOADS)
                 for size in (args.size or WORKLOADS[name])]
    for name, size in workloads:
        limit = 96 if name == "dgemm" else 128
        if not 2 <= size <= limit:
            parser.error(f"--size for {name} must be 2..{limit} for the 256 KiB test memory")
    if not 0 < args.iterations < 2**31 or not 0 < args.cycles < 2**32:
        parser.error("--iterations and --cycles must be positive and fit their counters")
    gcc = args.gcc or next((path for prefix in ("riscv-none-elf", "riscv32-unknown-elf",
               "riscv64-unknown-elf") if (path := shutil.which(prefix + "-gcc"))), None)
    if not gcc:
        parser.error("bare-metal RISC-V GCC not found; pass --gcc or set RISCV_GCC")
    try:
        benchmark(args, gcc, workloads)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Floating-point benchmark: {error}\n")


if __name__ == "__main__":
    setup_tool_path()
    main()
