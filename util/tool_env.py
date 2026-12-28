"""Put the project's build tools on PATH so scripts work from a plain shell.

Call setup_tool_path() at script entry. Run directly to list the directories it adds.
"""

import os
from pathlib import Path
import shutil


ROOT = Path(__file__).resolve().parents[1]
VERILATOR_BIN = ROOT / "dv" / "sim" / "coremark" / "verilator-tool" / "verilator" / "bin"


def _newest(base, *patterns):
    found = []
    for pattern in patterns:
        found += sorted(Path(base).glob(pattern), reverse=True)
    return found


def tool_dirs():
    """Tool directories in required PATH order; only existing ones are returned."""
    dirs = []
    if os.name == "nt":
        local = os.getenv("LOCALAPPDATA")
        xpacks = Path(local) / "xPacks" if local else None
        # Git's sh must win over the build tools' busybox sh, or Verilator's make recipes fail.
        if git := shutil.which("git"):
            dirs.append(Path(git).resolve().parents[1] / "usr" / "bin")
        for variable in ("ProgramFiles", "ProgramW6432", "ProgramFiles(x86)"):
            if base := os.getenv(variable):
                dirs.append(Path(base) / "Git" / "usr" / "bin")
        if xpacks:
            dirs += _newest(xpacks, "xpack-windows-build-tools-*/bin")
            # Timing testbenches need C++20 coroutines, which Questa's older MinGW lacks.
            dirs += _newest(xpacks, "xpack-mingw-w64-gcc-*/bin")
        if questa := os.getenv("QUESTA_HOME"):
            dirs += _newest(questa, "gcc-*/bin")
        drive = Path(os.getenv("SystemDrive", "C:") + "\\")
        for vendor in ("altera", "intelFPGA*"):
            dirs += _newest(drive, f"{vendor}/*/questa_fse/gcc-*/bin")
        if xpacks:
            dirs += _newest(xpacks, "xpack-riscv-none-elf-gcc-*/bin", "srecord*/bin",
                            "srecord/srecord-*/bin")
    dirs.append(VERILATOR_BIN)
    unique = []
    for directory in dirs:
        if directory.is_dir() and all(os.path.normcase(directory) != os.path.normcase(seen)
                                      for seen in unique):
            unique.append(directory)
    return unique


def setup_tool_path():
    """Prepend tool_dirs() to PATH, dropping existing copies so this order wins."""
    dirs = [str(directory) for directory in tool_dirs()]
    wanted = {os.path.normcase(os.path.normpath(directory)) for directory in dirs}
    rest = [entry for entry in os.environ.get("PATH", "").split(os.pathsep)
            if entry and os.path.normcase(os.path.normpath(entry)) not in wanted]
    os.environ["PATH"] = os.pathsep.join(dirs + rest)
    return dirs


if __name__ == "__main__":
    for directory in setup_tool_path():
        print(directory)
