#!/usr/bin/env python3
# Generate the RV32 CSR package from riscv-opcodes, riscv-unified-db, and data/csr.yaml.
import argparse
import csv
import re
import sys
from pathlib import Path

import yaml

from tool_env import setup_tool_path

root = Path(__file__).resolve().parent.parent
XLEN = 32

# Custom address ranges from the privileged specification's CSR address map.
CUSTOM_RANGES = [
    (0x800, 0x8FF), (0xCC0, 0xCFF),
    (0x5C0, 0x5FF), (0x9C0, 0x9FF), (0xDC0, 0xDFF),
    (0x6C0, 0x6FF), (0xAC0, 0xAFF), (0xEC0, 0xEFF),
    (0x7C0, 0x7FF), (0xBC0, 0xBFF), (0xFC0, 0xFFF),
]
PRIV_MODES = {"U": 0, "S": 1, "VS": 1, "H": 2, "M": 3, "D": 3}
SV_KEYWORDS = {
    "bit", "byte", "do", "else", "end", "for", "if", "int", "logic", "new", "null",
    "output", "input", "reg", "string", "time", "type", "var", "wire", "with",
}


class CsrError(Exception):
    pass


def member(name):
    return name if name not in SV_KEYWORDS else f"{name}_csr"


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__ or "Generate the CSR package.")
    parser.add_argument("--config", type=Path, default=root / "data" / "csr.yaml")
    parser.add_argument("--opcodes", type=Path, default=root / "vendor" / "riscv-opcodes")
    parser.add_argument(
        "--udb", type=Path,
        default=root / "vendor" / "riscv-unified-db" / "spec" / "std" / "isa" / "csr",
    )
    parser.add_argument("--output", type=Path, default=root / "rtl" / "riscv_csr_pkg.svh")
    parser.add_argument("--check", action="store_true", help="fail if the output is stale")
    return parser.parse_args()


def load_addresses(opcodes):
    addresses = {}
    for name in ("csrs.csv", "csrs32.csv"):
        with (opcodes / name).open(newline="", encoding="utf-8") as csv_file:
            for row in csv.reader(csv_file, skipinitialspace=True):
                if not row:
                    continue
                address, csr = int(row[0], 0), row[1].strip()
                if csr in addresses and addresses[csr] != address:
                    raise CsrError(f"{csr} has conflicting riscv-opcodes addresses")
                addresses[csr] = address
    return addresses


def bit_range(location):
    if isinstance(location, int):
        return location, location
    match = re.fullmatch(r"\s*(\d+)\s*-\s*(\d+)\s*", str(location))
    if not match:
        raise CsrError(f"unsupported field location {location!r}")
    hi, lo = int(match[1]), int(match[2])
    if hi < lo:
        raise CsrError(f"field location {location!r} is reversed")
    return hi, lo


def rv32_location(field, split64=False):
    if field.get("base") == 64:
        return None
    for key in ("location_rv32", "location"):
        if key in field:
            hi, lo = bit_range(field[key])
            # 64-bit counters are split on RV32; the low half lives in the base CSR
            # and the high half in its separate *h CSR.
            if split64 and lo < XLEN <= hi:
                hi = XLEN - 1
            return (hi, lo) if hi < XLEN else None
    return None


def find_udb(udb, name):
    for path in sorted(udb.rglob(f"{name}.yaml")):
        with path.open(encoding="utf-8") as udb_file:
            data = yaml.safe_load(udb_file)
        if data.get("kind") == "csr" and data.get("name") == name:
            return path, data
    raise CsrError(f"{name} was not found in {udb}")


def to_int(value, context):
    if isinstance(value, bool) or not isinstance(value, int):
        raise CsrError(f"{context} must be an integer")
    return value


def build_fields(csr, layout, impl_fields):
    unknown = set(impl_fields) - set(layout)
    if unknown:
        raise CsrError(f"{csr}: unknown fields {sorted(unknown)}")
    fields = []
    used = 0
    for name, (hi, lo, description) in layout.items():
        impl = impl_fields.get(name) or {}
        extra = set(impl) - {"access", "reset", "mask", "legal", "location", "description"}
        if extra:
            raise CsrError(f"{csr}.{name}: unknown keys {sorted(extra)}")
        width = hi - lo + 1
        full = (1 << width) - 1
        access = impl.get("access", "ro")
        if access not in ("ro", "rw"):
            raise CsrError(f"{csr}.{name}: access must be ro or rw")
        reset = to_int(impl.get("reset", 0), f"{csr}.{name}.reset")
        mask = to_int(impl.get("mask", full), f"{csr}.{name}.mask") if access == "rw" else 0
        legal = [to_int(value, f"{csr}.{name}.legal") for value in impl.get("legal", [])]
        if "mask" in impl and access != "rw":
            raise CsrError(f"{csr}.{name}: mask requires access: rw")
        if legal and access != "rw":
            raise CsrError(f"{csr}.{name}: legal requires access: rw")
        for value in [reset, mask, *legal]:
            if value < 0 or value > full:
                raise CsrError(f"{csr}.{name}: value {value:#x} exceeds {width} bits")
        if legal and reset not in legal:
            raise CsrError(f"{csr}.{name}: reset value is not legal")
        bits = full << lo
        if used & bits:
            raise CsrError(f"{csr}.{name}: overlaps another field")
        used |= bits
        member = name if name not in SV_KEYWORDS else f"{name}_F"
        fields.append({
            "name": member, "hi": hi, "lo": lo, "reset": reset, "mask": mask,
            "legal": legal, "access": access, "description": description,
        })
    return sorted(fields, key=lambda field: field["hi"], reverse=True)


def standard_csr(name, impl, addresses, udb):
    if name not in addresses:
        raise CsrError(f"{name} is not an RV32 CSR in riscv-opcodes")
    path, data = find_udb(udb, name)
    if data.get("base") == 64:
        raise CsrError(f"{name} is RV64-only in riscv-unified-db")
    if int(data["address"]) != addresses[name]:
        raise CsrError(f"{name}: riscv-opcodes and riscv-unified-db addresses differ")
    layout = {}
    split64 = data.get("length") == 64
    for field_name, field in (data.get("fields") or {}).items():
        location = rv32_location(field, split64)
        if location:
            layout[field_name] = (*location, "")
    return {
        "name": name,
        "address": addresses[name],
        "long_name": data.get("long_name", ""),
        "priv": data.get("priv_mode", "M"),
        "source": path.relative_to(root).as_posix() if path.is_relative_to(root) else path.as_posix(),
        "fields": build_fields(name, layout, impl.get("fields") or {}),
    }


def custom_csr(name, impl, addresses):
    if name in addresses:
        raise CsrError(f"custom CSR {name} reuses a standard name")
    address = to_int(impl.get("address"), f"{name}.address")
    if address in addresses.values():
        raise CsrError(f"custom CSR {name} reuses a standard address")
    if not any(lo <= address <= hi for lo, hi in CUSTOM_RANGES):
        raise CsrError(f"custom CSR {name} address {address:#05x} is outside the custom ranges")
    layout = {}
    impl_fields = impl.get("fields") or {}
    if not impl_fields:
        raise CsrError(f"custom CSR {name} has no fields")
    for field_name, field in impl_fields.items():
        if "location" not in (field or {}):
            raise CsrError(f"{name}.{field_name}: custom fields need a location")
        hi, lo = bit_range(field["location"])
        if hi >= XLEN:
            raise CsrError(f"{name}.{field_name}: location exceeds RV32")
        layout[field_name] = (hi, lo, field.get("description", ""))
    priv = ["U", "S", "H", "M"][(address >> 8) & 3]
    return {
        "name": name, "address": address, "long_name": impl.get("long_name", ""),
        "priv": priv, "source": "data/csr.yaml",
        "fields": build_fields(name, layout, impl_fields),
    }


def hex32(value):
    return f"32'h{value >> 16:04X}_{value & 0xFFFF:04X}"


def generate(config_path, opcodes, udb):
    with config_path.open(encoding="utf-8") as config_file:
        config = yaml.safe_load(config_file) or {}
    extra = set(config) - {"csrs", "custom"}
    if extra:
        raise CsrError(f"unknown top-level keys {sorted(extra)}")
    addresses = load_addresses(opcodes)
    standard = {name: impl or {} for name, impl in (config.get("csrs") or {}).items()}
    alias_impl = {name: impl for name, impl in standard.items() if "alias" in impl}
    view_impl = {name: impl for name, impl in standard.items() if "view" in impl}
    csrs = [
        standard_csr(name, impl, addresses, udb)
        for name, impl in standard.items() if name not in alias_impl and name not in view_impl
    ]
    custom = [custom_csr(name, impl or {}, addresses) for name, impl in (config.get("custom") or {}).items()]
    implemented = csrs + custom
    implemented_names = {csr["name"] for csr in implemented}
    aliases = []
    for name, impl in alias_impl.items():
        if set(impl) != {"alias"}:
            raise CsrError(f"{name}: alias CSRs take no other keys")
        if name not in addresses:
            raise CsrError(f"{name} is not an RV32 CSR in riscv-opcodes")
        if impl["alias"] not in implemented_names:
            raise CsrError(f"{name}: alias target {impl['alias']!r} is not implemented")
        if (addresses[name] >> 10) != 3:
            raise CsrError(f"{name}: aliases must use a read-only CSR address")
        aliases.append({"name": name, "address": addresses[name], "target": impl["alias"]})
    by_name = {csr["name"]: csr for csr in implemented}
    views = []
    for name, impl in view_impl.items():
        if set(impl) - {"view", "fields"}:
            raise CsrError(f"{name}: view CSRs take only view and fields")
        target = by_name.get(impl["view"])
        if target is None:
            raise CsrError(f"{name}: view target {impl['view']!r} is not implemented")
        view = standard_csr(name, {}, addresses, udb)
        target_fields = {field["name"]: field for field in target["fields"]}
        rmask = wmask = 0
        for field_name, field_impl in (impl.get("fields") or {}).items():
            field_impl = field_impl or {}
            if set(field_impl) - {"access"}:
                raise CsrError(f"{name}.{field_name}: view fields take only access")
            mine = next((f for f in view["fields"] if f["name"] == field_name), None)
            theirs = target_fields.get(field_name)
            if mine is None or theirs is None or (mine["hi"], mine["lo"]) != (theirs["hi"], theirs["lo"]):
                raise CsrError(f"{name}.{field_name}: not a field of both {name} and {target['name']}")
            bits = ((1 << (mine["hi"] - mine["lo"] + 1)) - 1) << mine["lo"]
            rmask |= bits
            access = field_impl.get("access", "ro")
            if access == "rw":
                if (theirs["mask"] << theirs["lo"]) & bits != bits:
                    raise CsrError(f"{name}.{field_name}: target field is not writable")
                wmask |= bits
            elif access != "ro":
                raise CsrError(f"{name}.{field_name}: access must be ro or rw")
        views.append({
            "name": name, "address": addresses[name], "target": target,
            "priv": view["priv"], "rmask": rmask, "wmask": wmask,
        })
    seen = {alias["address"]: alias["name"] for alias in aliases}
    for view in views:
        if view["address"] in seen:
            raise CsrError(f"{view['name']} and {seen[view['address']]} share an address")
        seen[view["address"]] = view["name"]
    for csr in implemented:
        if csr["address"] in seen:
            raise CsrError(f"{csr['name']} and {seen[csr['address']]} share an address")
        seen[csr["address"]] = csr["name"]
        expected = PRIV_MODES.get(csr["priv"])
        if expected is None or ((csr["address"] >> 8) & 3) > expected:
            raise CsrError(f"{csr['name']}: privilege {csr['priv']} disagrees with its address")
        writable = any(field["mask"] for field in csr["fields"])
        if writable and (csr["address"] >> 10) == 3:
            raise CsrError(f"{csr['name']}: writable fields in a read-only CSR address")
        reset = wmask = 0
        for field in csr["fields"]:
            reset |= field["reset"] << field["lo"]
            wmask |= field["mask"] << field["lo"]
        csr["reset"], csr["wmask"] = reset, wmask

    out = []
    out.append("// CSR package generated by generate_csr.py from riscv-opcodes, riscv-unified-db,")
    out.append("// and data/csr.yaml. Do not edit by hand.")
    out.append("package riscv_csr_pkg;")
    out.append("")
    out.append("   // RV32 CSR addresses from riscv-opcodes.")
    width = max(len(name) for name in list(addresses) + [csr["name"] for csr in custom])
    for name, address in sorted(addresses.items(), key=lambda item: (item[1], item[0])):
        out.append(f"   localparam logic [11:0] CSR_ADDR_{name.upper():<{width}} = 12'h{address:03X};")
    if custom:
        out.append("")
        out.append("   // Custom CSR addresses from data/csr.yaml.")
        for csr in custom:
            out.append(f"   localparam logic [11:0] CSR_ADDR_{csr['name'].upper():<{width}} = 12'h{csr['address']:03X};")

    for csr in implemented:
        out.append("")
        title = f"{csr['name']} ({csr['long_name']})" if csr["long_name"] else csr["name"]
        out.append(f"   // {title}, layout from {csr['source']}.")
        out.append("   typedef struct packed {")
        next_bit = XLEN - 1
        members = []
        for field in csr["fields"]:
            if field["hi"] < next_bit:
                members.append((f"RSVD_{next_bit}_{field['hi'] + 1}", next_bit, field["hi"] + 1, ""))
            note = "rw" if field["access"] == "rw" else "ro"
            if field["legal"]:
                note += ", legal " + ", ".join(str(value) for value in field["legal"])
            members.append((field["name"], field["hi"], field["lo"], note))
            next_bit = field["lo"] - 1
        if next_bit >= 0:
            members.append((f"RSVD_{next_bit}_0", next_bit, 0, ""))
        for name, hi, lo, note in members:
            kind = "logic" if hi == lo else f"logic [{hi - lo}:0]"
            comment = f" // {note}" if note else ""
            out.append(f"      {kind} {name};{comment}")
        out.append(f"   }} csr_{csr['name']}_t;")
        out.append(f"   localparam logic [31:0] CSR_{csr['name'].upper()}_RESET = {hex32(csr['reset'])};")
        out.append(f"   localparam logic [31:0] CSR_{csr['name'].upper()}_WMASK = {hex32(csr['wmask'])};")

    for view in views:
        out.append("")
        out.append(f"   // {view['name']}: masked view of {view['target']['name']} (no storage).")
        out.append(f"   localparam logic [31:0] CSR_{view['name'].upper()}_RMASK = {hex32(view['rmask'])};")
        out.append(f"   localparam logic [31:0] CSR_{view['name'].upper()}_WMASK = {hex32(view['wmask'])};")

    out.append("")
    out.append("   typedef struct packed {")
    for csr in implemented:
        out.append(f"      csr_{csr['name']}_t {member(csr['name'])};")
    out.append("   } csr_regs_t;")
    out.append("")
    out.append("   localparam csr_regs_t CSR_RESET = {")
    out.append(",\n".join(f"      CSR_{csr['name'].upper()}_RESET" for csr in implemented))
    out.append("   };")

    out.append("")
    out.append("   // Software access is legal for implemented CSRs at or below the current")
    out.append("   // privilege; writes to read-only address space (addr[11:10] == 2'b11) are illegal.")
    out.append("   function automatic logic csr_access_legal(")
    out.append("      input logic [11:0] addr,")
    out.append("      input logic [1:0] priv,")
    out.append("      input logic write")
    out.append("   );")
    out.append("      logic implemented;")
    out.append("      case (addr)")
    for csr in implemented + aliases + views:
        out.append(f"         CSR_ADDR_{csr['name'].upper()}: implemented = 1'b1;")
    out.append("         default: implemented = 1'b0;")
    out.append("      endcase")
    out.append("      return implemented")
    out.append("         && priv >= addr[9:8]")
    out.append("         && !(write && addr[11:10] == 2'b11);")
    out.append("   endfunction")

    out.append("")
    out.append("   function automatic logic [31:0] csr_read(")
    out.append("      input csr_regs_t regs,")
    out.append("      input logic [11:0] addr")
    out.append("   );")
    out.append("      case (addr)")
    for csr in implemented:
        out.append(f"         CSR_ADDR_{csr['name'].upper()}: return regs.{member(csr['name'])};")
    for alias in aliases:
        out.append(f"         CSR_ADDR_{alias['name'].upper()}: return regs.{member(alias['target'])};")
    for view in views:
        upper = view["name"].upper()
        out.append(f"         CSR_ADDR_{upper}: return regs.{member(view['target']['name'])} & CSR_{upper}_RMASK;")
    out.append("         default: return '0;")
    out.append("      endcase")
    out.append("   endfunction")

    out.append("")
    out.append("   // Applies a software write after access checks; hardware updates stay in RTL.")
    out.append("   function automatic csr_regs_t csr_write(")
    out.append("      input csr_regs_t regs,")
    out.append("      input logic [11:0] addr,")
    out.append("      input logic [31:0] value")
    out.append("   );")
    out.append("      csr_regs_t next;")
    out.append("      next = regs;")
    out.append("      case (addr)")
    for csr in implemented:
        if not csr["wmask"]:
            continue
        name, upper = member(csr["name"]), csr["name"].upper()
        out.append(f"         CSR_ADDR_{upper}: begin")
        out.append(f"            next.{name} = (regs.{name} & ~CSR_{upper}_WMASK)")
        out.append(f"               | (value & CSR_{upper}_WMASK);")
        for field in csr["fields"]:
            if not field["legal"]:
                continue
            # Explicit comparisons instead of 'inside', which Quartus Lite rejects here.
            legal = " || ".join(
                f"next.{name}.{field['name']} == {value}" for value in field["legal"]
            )
            out.append(f"            if (!({legal}))")
            out.append(f"               next.{name}.{field['name']} = regs.{name}.{field['name']};")
        out.append("         end")
    for view in views:
        if not view["wmask"]:
            continue
        name, upper = member(view["target"]["name"]), view["name"].upper()
        out.append(f"         CSR_ADDR_{upper}:")
        out.append(f"            next.{name} = (regs.{name} & ~CSR_{upper}_WMASK)")
        out.append(f"               | (value & CSR_{upper}_WMASK);")
    out.append("         default: ;")
    out.append("      endcase")
    out.append("      return next;")
    out.append("   endfunction")
    out.append("")
    out.append("endpackage : riscv_csr_pkg")
    return "\n".join(out) + "\n"


def main():
    args = parse_args()
    try:
        text = generate(args.config, args.opcodes, args.udb)
    except (CsrError, OSError, KeyError, yaml.YAMLError) as error:
        print(f"generate_csr.py: {error}", file=sys.stderr)
        return 1
    if args.check:
        current = args.output.read_text(encoding="utf-8") if args.output.exists() else None
        if current != text:
            print(f"generate_csr.py: {args.output} is out of date", file=sys.stderr)
            return 1
        print(f"{args.output} is up to date")
        return 0
    args.output.write_text(text, encoding="utf-8", newline="\n")
    print(f"Wrote {args.output}")
    return 0


if __name__ == "__main__":
    setup_tool_path()
    sys.exit(main())
