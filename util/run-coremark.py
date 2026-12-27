"""Build a Verilator simulator and run bare-metal EEMBC CoreMark on riscv_top."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / "dv" / "sim" / "coremark"
MODEL = WORK / "verilator"
PORT = ROOT / "dv" / "sw" / "coremark"
TB = "riscv_tests_tb"
EXE = ".exe" if os.name == "nt" else ""
SIM = MODEL / (TB + EXE)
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


def xpack(tool, package):
    if local := os.getenv("LOCALAPPDATA"):
        return next(iter(sorted(
            (Path(local) / "xPacks").glob(f"xpack-{package}-*/bin/{tool}.exe"),
            reverse=True)), None)
    return None


def build_simulator(args):
    wheel = WORK / "verilator-tool" / "verilator"
    local = wheel / "bin" / ("verilator_bin.exe" if EXE else "verilator")
    verilator = args.verilator or (local if local.is_file() else "verilator")
    cxx = shutil.which(args.cxx)
    if not cxx and EXE and args.cxx == "g++" and (vsim := shutil.which("vsim")):
        questa = Path(vsim).parent.parent
        cxx = next(iter(sorted(questa.glob("gcc-*-mingw*/bin/g++.exe"), reverse=True)), None)
    make = shutil.which("make") or shutil.which("mingw32-make") or xpack("make", "windows-build-tools")
    if not (shutil.which(verilator) and cxx and make):
        raise ValueError("Verilator, GNU Make and a host C++ compiler are required (see README)")
    env = os.environ.copy()
    if Path(verilator).resolve() == local.resolve():
        env["VERILATOR_ROOT"] = wheel.as_posix()
    env["PATH"] = str(Path(cxx).parent) + os.pathsep + env["PATH"]
    make_args = []
    if EXE:
        git_path = shutil.which("git")
        git_shell = Path(git_path).parent.parent / "usr" / "bin" / "sh.exe" if git_path else None
        shell = shutil.which("sh") or (git_shell if git_shell and git_shell.is_file() else None)
        if not shell:
            raise ValueError("a POSIX shell (sh.exe) is required for the generated makefile")
        env["PATH"] = str(Path(shell).parent) + os.pathsep + env["PATH"]
        make_args.append("SHELL=sh.exe")
    project = ROOT / "dv" / "sim" / "riscv.prj"
    sources = [project.parent / parts[2] for line in project.read_text().splitlines()
               if len(parts := line.split()) == 3 and parts[0] == "sv"
               and (parts[2].startswith("../../rtl/") or Path(parts[2]).name in
                    {"riscv_assert.sv", "riscv_event_checker.sv"})]
    sources.append(ROOT / "dv" / "tb" / (TB + ".sv"))
    MODEL.mkdir(parents=True, exist_ok=True)
    run(verilator, "--cc", "--exe", "--no-timing", "--assert", "-Wno-fatal", "+define+EXTERNAL_CLOCK",
        "--Mdir", MODEL, "--top-module", TB, "-o", SIM.name, "-CFLAGS", "-DVL_TIME_CONTEXT",
        *(["-LDFLAGS", "-static -lpsapi -lgdi32"] if EXE else []), *sources,
        (ROOT / "dv" / "tb" / "riscv_tests_main.cpp").as_posix(), env=env)
    compiler = Path(cxx).resolve().as_posix()
    archiver = shutil.which(output(cxx, "-print-prog-name=ar"))
    if not archiver:
        raise ValueError(f"archiver not found for {cxx}")
    ar = Path(archiver).resolve().as_posix().replace(" ", r"\ ")
    run(make, "-C", MODEL, "-f", f"V{TB}.mk", f"-j{args.jobs}", *make_args,
        f'CXX="{compiler}"', f'LINK="{compiler}"', f"AR={ar}",
        f'PYTHON3="{Path(sys.executable).as_posix()}"', "CFG_CXXFLAGS_STD=-std=c++17", env=env)
    print(SIM.relative_to(ROOT))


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
    if not SIM.is_file():
        raise ValueError("simulator missing; run with --build-simulator first")
    gcc = args.gcc or next((path for prefix in ("riscv-none-elf", "riscv32-unknown-elf",
               "riscv64-unknown-elf") if (path := shutil.which(prefix + "-gcc"))), None)
    gcc = gcc or xpack("riscv-none-elf-gcc", "riscv-none-elf-gcc")
    if not gcc:
        raise ValueError("bare-metal RISC-V GCC not found; pass --gcc or set RISCV_GCC")
    source = source_tree(args.source)
    stem = WORK / f"{args.mode}-{args.iterations}"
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
            SIM, f"+hex={image}", f"+tohost={symbols['tohost']}", f"+console={symbols['console']}",
            "+name=CoreMark", f"+timeout={args.cycles}", "+strict-traps",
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
    parser.add_argument("--cxx", default=os.getenv("CXX", "g++"))
    parser.add_argument("-j", "--jobs", type=int, default=min(os.cpu_count() or 1, 8))
    parser.add_argument("--gcc", default=os.getenv("RISCV_GCC"))
    parser.add_argument("--source", type=Path, help="reuse a clean checkout at the pinned revision")
    parser.add_argument("--mode", choices=CRCS, default="performance")
    parser.add_argument("--iterations", type=int, default=1)
    parser.add_argument("--cycles", type=int, default=20_000_000)
    args = parser.parse_args()
    if args.jobs < 1 or not 0 < args.iterations < 2**31 or not 0 < args.cycles < 2**32:
        parser.error("jobs, iterations and cycles must be positive and fit their counters")
    try:
        (build_simulator if args.build_simulator else benchmark)(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"CoreMark: {error}\n")


if __name__ == "__main__":
    main()
