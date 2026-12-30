"""Fit the standalone core on Cyclone V and report the worst TimeQuest corner."""

import argparse
import io
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import zipfile

from tool_env import setup_tool_path
import hardfloat


ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / "build" / "quartus-timing"
PROJECT = "core_timing"
COREMARK_MEMORY_BYTES = 1 << 18


def quartus():
    if home := os.getenv("QUARTUS_ROOTDIR"):
        for directory in ("bin64", "bin"):
            for name in ("quartus_sh.exe", "quartus_sh"):
                tool = Path(home) / directory / name
                if tool.is_file():
                    return tool
        raise ValueError("QUARTUS_ROOTDIR does not contain quartus_sh")
    if tool := shutil.which("quartus_sh"):
        return tool
    if os.name == "nt":
        roots = Path(os.environ.get("SystemDrive", "C:") + "\\")
        for vendor in ("altera", "intelFPGA", "intelFPGA_lite"):
            if tools := sorted((roots / vendor).glob("*/quartus/bin64/quartus_sh.exe"), reverse=True):
                return tools[0]
    raise ValueError("quartus_sh not found; add it to PATH or set QUARTUS_ROOTDIR")


def stage_hardfloat(work, ref):
    source = ROOT / hardfloat.SOURCE_DIR
    target = work / hardfloat.SOURCE_DIR
    if not (source.parent / ".git").exists():
        raise ValueError(r"HardFloat is missing; run: git submodule update --init -- vendor\hardfloat")
    if ref:
        submodule = hardfloat.SOURCE_DIR.parent.as_posix()
        entry = subprocess.check_output(
            ["git", "ls-tree", ref, "--", submodule], cwd=ROOT, text=True,
        ).split("\t", 1)[0].split()
        if len(entry) != 3 or entry[:2] != ["160000", "commit"]:
            raise ValueError(f"{ref} does not pin the HardFloat submodule")
        revision = entry[2]
        archive = subprocess.run(
            ["git", "archive", "--format=zip", revision, source.name],
            cwd=source.parent, capture_output=True,
        )
        if archive.returncode:
            raise ValueError(f"Unable to archive HardFloat at {revision}; "
                             f"fetch the pinned revision in {submodule}: "
                             f"{archive.stderr.decode(errors='replace').strip()}")
        with zipfile.ZipFile(io.BytesIO(archive.stdout)) as snapshot:
            snapshot.extractall(target.parent)
    else:
        shutil.copytree(source, target)
    hardfloat.prepare(work)


def prepare(work, ref, goal_mhz, parameters):
    config = ROOT / "fpga" / "timing"
    sources = work / "dv" / "sim" / "riscv.prj"
    if ref:
        archive = subprocess.check_output(
            ["git", "archive", "--format=zip", ref, "rtl", "dv/sim/riscv.prj"], cwd=ROOT
        )
        with zipfile.ZipFile(io.BytesIO(archive)) as snapshot:
            snapshot.extractall(work)
    else:
        shutil.copytree(ROOT / "rtl", work / "rtl")
        sources.parent.mkdir(parents=True)
        shutil.copyfile(ROOT / "dv" / "sim" / sources.name, sources)
    sdc = (config / "core.sdc").read_text()
    (work / "core.sdc").write_text(f"set core_period_ns {1000 / goal_mhz:.6f}\n{sdc}")
    (work / f"{PROJECT}.qpf").write_text(f'PROJECT_REVISION = "{PROJECT}"\n')
    qsf = [config.joinpath("core.qsf").read_text(),
           "set_global_assignment -name SDC_FILE core.sdc"]
    rtl_paths = [fields[2] for line in sources.read_text().splitlines()
                 if len(fields := line.split()) == 3 and fields[0] == "sv"]
    fp_paths = ("../../vendor/hardfloat/", "../../build/hardfloat/")
    use_hardfloat = parameters.get("FPU") and any(path.startswith(fp_paths) for path in rtl_paths)
    if use_hardfloat:
        stage_hardfloat(work, ref)
        for directory in (hardfloat.SOURCE_DIR, hardfloat.SOURCE_DIR / "RISCV"):
            qsf.append(f"set_global_assignment -name SEARCH_PATH {directory.as_posix()}")
    if work.joinpath("rtl", "hardfloat").is_dir():
        qsf.append("set_global_assignment -name SEARCH_PATH rtl/hardfloat")
    qsf.extend(f"set_parameter -name {name} {value}" for name, value in parameters.items())
    for relative in rtl_paths:
        if relative.startswith("../../rtl/") or (use_hardfloat and relative.startswith(fp_paths)):
            path = (sources.parent / relative).resolve().relative_to(work.resolve())
            qsf.append(f'set_global_assignment -name SYSTEMVERILOG_FILE "{path.as_posix()}"')
    (work / f"{PROJECT}.qsf").write_text("\n".join(qsf) + "\n")


def timing_summary(report):
    text = report.read_text(errors="replace")
    fmax = re.findall(r";\s*([\d.]+) MHz\s*;\s*[\d.]+ MHz\s*;\s*core_clock\s*;", text)
    slack = re.search(
        r"; Worst-case Slack\s*;\s*(-?[\d.]+)\s*;\s*(-?[\d.]+)\s*;[^\n]*\n;\s*core_clock\s*;", text
    )
    if not fmax or not slack:
        raise ValueError(f"core_clock Fmax or slack missing in {report}")
    return min(map(float, fmax)), float(slack[1]), float(slack[2])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    stage = parser.add_mutually_exclusive_group()
    stage.add_argument("--elaborate", action="store_true", help="analysis and elaboration only; no fit or STA")
    stage.add_argument("--synth", action="store_true", help="analysis and synthesis only; no fit or STA")
    parser.add_argument("--ref", help="fit a Git revision instead of the working tree")
    parser.add_argument("--goal-mhz", type=int, default=150, help="target core clock in MHz (default: 150)")
    parser.add_argument("--ram-bytes", type=lambda value: int(value, 0), default=0,
                        help="enable the pipelined RAM window of this size at address zero")
    parser.add_argument("--no-branch-prediction", action="store_true",
                        help="fit the core with the branch predictor disabled")
    parser.add_argument("--fetch-lines", action="store_true", help="enable the 128-bit instruction-line frontend")
    parser.add_argument("--store-buffer", action="store_true", help="buffer stores to the 256 KiB CoreMark window")
    parser.add_argument("--fpu", action="store_true", help="enable scalar RV32 F+D")
    parser.add_argument("--no-bus-timeout", action="store_true", help="match the SoC with the bus watchdog disabled")
    parser.add_argument("--l1-lines", type=int, default=0,
                        help="cache the 256 KiB CoreMark window in L1I/L1D caches of this many 16-byte lines each")
    parser.add_argument("--dtlb-entries", type=int, help="override the core's data TLB capacity")
    args = parser.parse_args()
    if args.goal_mhz <= 0:
        parser.error("--goal-mhz must be positive")
    if not 0 <= args.ram_bytes < 2**32 or args.ram_bytes % 4:
        parser.error("--ram-bytes must be a nonnegative multiple of four below 2**32")
    if args.l1_lines and (args.l1_lines < 2 or args.l1_lines & (args.l1_lines - 1)):
        parser.error("--l1-lines must be a power of two of at least 2")
    if args.dtlb_entries is not None and args.dtlb_entries < 1:
        parser.error("--dtlb-entries must be positive")
    try:
        tool = Path(quartus())
        ref = None
        if args.ref:
            ref = subprocess.check_output(
                ["git", "rev-parse", "--verify", "--end-of-options", f"{args.ref}^{{commit}}"],
                cwd=ROOT, text=True,
            ).strip()
        config = f"{args.goal_mhz}mhz"
        parameters = {}
        if args.ram_bytes:
            config += f"-ram{args.ram_bytes}"
            parameters["RAM_BYTES"] = args.ram_bytes
        if args.no_branch_prediction:
            config += "-no-br"
            parameters["PREDICT_BRANCHES"] = 0
        if args.fetch_lines:
            config += "-lines"
            parameters["FETCH_LINES"] = 1
        if args.store_buffer:
            config += "-sb"
            parameters["STORE_BUFFER_BYTES"] = COREMARK_MEMORY_BYTES
        if args.fpu:
            config += "-fp"
            parameters["FPU"] = 1
        if args.no_bus_timeout:
            config += "-no-watchdog"
            parameters["BUS_TIMEOUT"] = 0
        if args.l1_lines:
            config += f"-l1x{args.l1_lines}"
            parameters.update(CACHE_BYTES=COREMARK_MEMORY_BYTES, L1I_LINES=args.l1_lines, L1D_LINES=args.l1_lines)
        if args.dtlb_entries is not None:
            config += f"-dtlb{args.dtlb_entries}"
            parameters["DTLB_ENTRIES"] = args.dtlb_entries
        phase = "elaborate" if args.elaborate else "synth" if args.synth else "fit"
        results = WORK / phase / (ref[:12] if ref else "worktree") / config
        results.mkdir(parents=True, exist_ok=True)
        report = results / f"{PROJECT}.sta.rpt"
        if args.elaborate or args.synth:
            mapper = tool.with_name("quartus_map" + tool.suffix)
            command = [mapper, PROJECT, *(["--analysis_and_elaboration"] if args.elaborate else [])]
        else:
            report.unlink(missing_ok=True)
            command = [tool, "--flow", "compile", PROJECT]
        log = results / "quartus.log"
        # Quartus writes an incremental database even for a clean fit. Keep it
        # on a local temp volume rather than under a potentially synced checkout.
        with tempfile.TemporaryDirectory(prefix="sv-riscv-quartus-") as temp:
            work = Path(temp)
            prepare(work, ref, args.goal_mhz, parameters)
            print(f"Quartus output: {log.relative_to(ROOT)}", flush=True)
            with log.open("w") as stream:
                result = subprocess.run(command, cwd=work, stdout=stream, stderr=subprocess.STDOUT)
            for path in (work / "output").glob("*.rpt"):
                shutil.copyfile(path, results / path.name)
            if result.returncode:
                print("\n".join(log.read_text(errors="replace").splitlines()[-24:]))
                result.check_returncode()
            if args.synth:
                summary = work / "output" / f"{PROJECT}.map.summary"
                shutil.copyfile(summary, results / summary.name)
                print(summary.read_text(errors="replace"), end="")
        if phase == "fit":
            fmax, setup, hold = timing_summary(report)
            print(f"Worst core_clock Fmax: {fmax:.2f} MHz")
            print(f"Worst slack at {args.goal_mhz} MHz: {setup:+.3f} ns setup, {hold:+.3f} ns hold")
            print(f"Timing report: {report.relative_to(ROOT)}")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Quartus timing: {error}\n")


if __name__ == "__main__":
    setup_tool_path()
    main()
