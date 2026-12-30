"""Build a Verilator simulator and run bare-metal EEMBC CoreMark on riscv_top."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess

from tool_env import setup_tool_path
import verilator_build


ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / "dv" / "sim" / "coremark"
MODEL = WORK / "verilator"
PORT = ROOT / "dv" / "sw" / "coremark"
TB = "riscv_tests_tb"
EXE = ".exe" if os.name == "nt" else ""
CLOCK_HZ = 100_000_000  # riscv_tests_tb toggles the clock every 5 ns.
REVISION = "96a71e474305e2ba177bcc5427a46f5429582bc8"
SOURCES = ("core_list_join", "core_main", "core_matrix", "core_state", "core_util")
CRCS = {
    "performance": (0xe9f5, 0xe714, 0x1fd7, 0x8e3a),
    "validation": (0x18f2, 0xe3c1, 0x0747, 0x8d84),
}


def run(*command, **kwargs):
    return subprocess.run(command, check=True, cwd=ROOT, **kwargs)


def output(*command):
    return run(*command, text=True, stdout=subprocess.PIPE).stdout.strip()


def build_simulator(args):
    sources = verilator_build.project_sources(
        lambda path: path.startswith("../../rtl/")
        or (args.fpu and path.startswith(("../../vendor/hardfloat/", "../../build/hardfloat/")))
        or Path(path).name in {"riscv_assert.sv", "riscv_event_checker.sv"})
    sources.append(ROOT / "dv" / "tb" / (TB + ".sv"))
    exe = verilator_build.build(
        TB, sources, args.mdir, timing=False, main_cpp=ROOT / "dv" / "tb" / "riscv_tests_main.cpp",
        waves=args.waves, verilator=args.verilator, cxx=args.cxx, jobs=args.jobs,
        defines=["EXTERNAL_CLOCK", *(["FETCH_LINES"] if args.fetch_lines else []),
                 *(["ENABLE_FPU"] if args.fpu else []),
                 *(["EXU_ALU_UNITS=" + str(args.alu_units)] if args.alu_units != 1 else []),
                 *(["STORE_BUFFER"] if args.store_buffer else []),
                 *([f"STORE_PIPELINE={args.store_pipeline}"] if args.store_pipeline is not None else []),
                 *(["NO_RAM_READS"] if args.no_ram_reads else []),
                 *([f"L1_LINES={args.l1_lines}"] if args.l1_lines else []),
                 *([f"DTLB_ENTRIES={args.dtlb_entries}"] if args.dtlb_entries is not None else [])])
    print(exe)


def source_tree(source):
    if source is None:
        source = WORK / "src"
        if not (source / ".git").is_dir():
            run("git", "init", "--quiet", source)
        git = ("git", "-C", source)
        if output(*git, "status", "--porcelain"):
            raise ValueError(f"CoreMark checkout has local changes: {source}")
        if subprocess.run([*git, "cat-file", "-e", REVISION], stderr=subprocess.DEVNULL).returncode:
            run(*git, "fetch", "--quiet", "--depth=1", "https://github.com/eembc/coremark.git", REVISION)
        run(*git, "checkout", "--quiet", "--detach", REVISION)
    git = ("git", "-C", source)
    if output(*git, "rev-parse", "HEAD") != REVISION or output(*git, "status", "--porcelain"):
        raise ValueError(f"CoreMark requires a clean checkout at {REVISION}: {source}")
    return source.resolve()


def benchmark(args):
    sim = args.mdir / (TB + EXE)
    if not sim.is_file():
        raise ValueError("simulator missing; run with --build-simulator first")
    gcc = args.gcc or next((path for prefix in ("riscv-none-elf", "riscv32-unknown-elf",
               "riscv64-unknown-elf") if (path := shutil.which(prefix + "-gcc"))), None)
    if not gcc:
        raise ValueError("bare-metal RISC-V GCC not found; pass --gcc or set RISCV_GCC")
    source = source_tree(args.source)
    stem = WORK / f"{args.mode}-{args.iterations}{'-lines' if args.fetch_lines else ''}"
    elf, image, log = (stem.with_suffix(ext) for ext in (".elf", ".hex", ".log"))
    flags = ("-O2", "-march=rv32imc_zicsr", "-mabi=ilp32", "-mcmodel=medany",
             "-ffreestanding", "-msmall-data-limit=0", "-mno-relax")
    run(gcc, *flags, "-nostartfiles", "--specs=nosys.specs", "-Wl,--no-relax", f"-T{PORT / 'link.ld'}",
        f"-I{source}", f"-I{PORT}", f"-D{args.mode.upper()}_RUN=1",
        f"-DITERATIONS={args.iterations}", f"-DCLOCK_HZ={CLOCK_HZ}u",
        '-DFLAGS_STR="' + " ".join(flags) + '"',
        PORT / "start.S", PORT / "core_portme.c", *(source / (name + ".c") for name in SOURCES),
        "-o", elf)
    run(output(gcc, "-print-prog-name=objcopy"), "-O", "verilog", elf, image)
    symbols = dict((parts[-1], parts[0]) for line in
                   output(output(gcc, "-print-prog-name=nm"), "--defined-only", elf).splitlines()
                   if len(parts := line.split()) == 3)
    print(f"Running {args.mode}; output: {log.relative_to(ROOT)}", flush=True)
    with log.open("w", encoding="ascii") as report:
        result = subprocess.run([
            sim, f"+hex={image}", f"+tohost={symbols['tohost']}", f"+console={symbols['console']}",
            "+name=CoreMark", f"+timeout={args.cycles}", "+strict-traps",
            *(["+profile"] if args.profile else []),
        ], cwd=WORK, stdout=report, stderr=subprocess.STDOUT)
    text = log.read_text(encoding="ascii", errors="replace")
    print(text, end="")
    if result.returncode or "riscv_tests_tb CoreMark passed" not in text or "%Fatal:" in text:
        raise ValueError(f"simulator failed ({result.returncode}); see {log}")
    fields = [re.search(r"(?m)^\s*(?:\[0\])?" + field + r"\s*:\s*0x([0-9a-f]+)", text, re.I)
              for field in ("seedcrc", "crclist", "crcmatrix", "crcstate")]
    ticks = re.search(r"(?m)^Total ticks\s*:\s*([1-9][0-9]*)", text)
    iterations = re.search(r"(?m)^Iterations\s*:\s*([1-9][0-9]*)", text)
    if not ticks or any(not field for field in fields):
        raise ValueError(f"benchmark did not print timing and CRCs; see {log}")
    if not iterations or int(iterations[1]) != args.iterations:
        raise ValueError(f"benchmark did not report the requested iteration count; see {log}")
    if tuple(int(field[1], 16) for field in fields) != CRCS[args.mode]:
        raise ValueError(f"CoreMark CRC mismatch; see {log}")
    duration = int(ticks[1]) / CLOCK_HZ
    if duration < 10:
        errors = re.findall(r"(?m)^.*ERROR!.*$", text)
        if errors != ["ERROR! Must execute for at least 10 secs for a valid result!"]:
            raise ValueError(f"unexpected CoreMark diagnostic; see {log}")
        label = "Preliminary (under 10 guest seconds)"
    elif "Correct operation validated." in text:
        label = "Validated"
    else:
        raise ValueError(f"CoreMark did not validate operation; see {log}")
    score = args.iterations * 1_000_000 / int(ticks[1])
    print(f"{label}: {args.iterations / duration:.3f} guest iter/s, {score:.3f} CoreMark/MHz")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-simulator", action="store_true")
    parser.add_argument("--verilator", default=os.getenv("VERILATOR"))
    parser.add_argument("--cxx", default=os.getenv("CXX"))
    parser.add_argument("--waves", action="store_true", help="build with VCD tracing (+waves=<file>)")
    parser.add_argument("--mdir", type=Path, help="override the simulator model directory")
    parser.add_argument("--fetch-lines", action="store_true", help="use the 128-bit instruction-line model")
    parser.add_argument("--alu-units", type=int, default=1, help="number of ALU execution lanes")
    parser.add_argument("--store-buffer", action="store_true", help="buffer stores to the test memory")
    parser.add_argument("--fpu", action="store_true", help="enable scalar RV32 F+D in the simulator")
    parser.add_argument("--store-pipeline", type=int, choices=(0, 1),
                        help="disable the testbench bus watchdog and select serial (0) or pipelined (1) drains")
    parser.add_argument("--no-ram-reads", action="store_true",
                        help="disable pipelined RAM reads (every load waits for the ROB head)")
    parser.add_argument("--l1-lines", type=int, default=0,
                        help="cache the test memory in L1I/L1D caches of this many 16-byte lines")
    parser.add_argument("--dtlb-entries", type=int, help="override the core's data TLB capacity")
    parser.add_argument("-j", "--jobs", type=int, default=min(os.cpu_count() or 1, 8))
    parser.add_argument("--gcc", default=os.getenv("RISCV_GCC"))
    parser.add_argument("--source", type=Path, help="reuse a clean checkout at the pinned revision")
    parser.add_argument("--mode", choices=CRCS, default="performance")
    parser.add_argument("--iterations", type=int, default=1)
    parser.add_argument("--cycles", type=int, default=20_000_000)
    parser.add_argument("--profile", action="store_true", help="print frontend and EXU stall counts")
    args = parser.parse_args()
    args.mdir_given = args.mdir is not None
    if args.mdir:
        args.mdir = args.mdir.resolve()
    elif args.fetch_lines:
        args.mdir = MODEL.with_name(
            "verilator-lines" if args.alu_units == 1 else f"verilator-lines-alu{args.alu_units}")
    else:
        args.mdir = MODEL if args.alu_units == 1 else MODEL.with_name(f"verilator-alu{args.alu_units}")
    if not args.mdir_given:
        args.mdir = args.mdir.with_name(args.mdir.name + "-sb" * args.store_buffer
                                        + "-noram" * args.no_ram_reads
                                        + "-fp" * args.fpu
                                        + (f"-l1x{args.l1_lines}" if args.l1_lines else "")
                                        + (f"-dtlb{args.dtlb_entries}" if args.dtlb_entries is not None else "")
                                        + (f"-pipe{args.store_pipeline}" if args.store_pipeline is not None else ""))
    if args.l1_lines and (args.l1_lines < 2 or args.l1_lines & (args.l1_lines - 1)):
        parser.error("L1 lines must be a power of two of at least 2")
    if args.dtlb_entries is not None and args.dtlb_entries < 1:
        parser.error("--dtlb-entries must be positive")
    if (args.jobs < 1 or args.alu_units < 1 or not 0 < args.iterations < 2**31
       or not 0 < args.cycles < 2**32):
        parser.error("jobs, ALU units, iterations and cycles must be positive and fit their counters")
    try:
        (build_simulator if args.build_simulator else benchmark)(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"CoreMark: {error}\n")


if __name__ == "__main__":
    setup_tool_path()
    main()
