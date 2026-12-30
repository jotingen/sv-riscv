"""Prepare the tool-compatible HardFloat divider without editing the submodule."""

from pathlib import Path
import tempfile


SOURCE_DIR = Path("vendor") / "hardfloat" / "source"
DIVIDER = Path("build") / "hardfloat" / "divSqrtRecFN_small.v"


def prepare(root):
    source = root / SOURCE_DIR / DIVIDER.name
    if not source.is_file():
        raise FileNotFoundError(r"HardFloat is missing; run: git submodule update --init -- vendor\hardfloat")

    text = source.read_bytes().replace(b"\r\n", b"\n")
    # Release 1 already declares sqrtOpOut in the ANSI port list.
    duplicate = b"    wire sqrtOpOut;\n"
    if text.count(duplicate) != 1:
        raise ValueError(f"{source}: expected exactly one redundant sqrtOpOut declaration")
    patched = text.replace(duplicate, b"")
    output = root / DIVIDER
    if output.is_file() and output.read_bytes() == patched:
        return
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        staged = Path(temp) / output.name
        staged.write_bytes(patched)
        staged.replace(output)


if __name__ == "__main__":
    try:
        prepare(Path(__file__).resolve().parents[1])
    except (OSError, ValueError) as error:
        raise SystemExit(f"HardFloat: {error}")
