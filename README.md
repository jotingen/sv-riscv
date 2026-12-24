<!-- Project overview, verification guidance, and known implementation gaps. -->
# RISC-V core

This is a 32-bit core with RV32IMC instruction execution implemented; the
privileged architecture and system integration remain unfinished.
The active design has separate
instruction and data Wishbone ports in `riscv_top`, using `bus_req_t` and
`bus_rsp_t` from `include\wishbone_pkg.svh`. Their field widths and ordering
match the DE10-Nano project's 32-bit Wishbone package.

The adapters allow one outstanding request per port. Addresses are byte
addresses; bus beats are word-aligned, with little-endian byte selects and
shifted store data for byte and halfword accesses.
`Stb` stays asserted until the request is accepted, and
`Cyc` stays asserted until its response. Tags are zero. A bus `Err` or `Rty`
latches the corresponding `bus_inst_fault` or `bus_data_fault` until reset.
Data-bus errors retire as load/store access-fault exceptions; `Rty` is treated
as an access fault, not retried. The LSU releases its adapter afterward so
the handler can access memory despite the retained diagnostic.
Misaligned halfword/word accesses trap without issuing a bus request.
Instruction-bus faults still stop fetch until reset rather than raising a
precise instruction access fault.

The frontend uses a halfword fetch buffer and ready/valid decode interface.
Execution is serialized: one instruction completes and retires before the
next issues. Register writeback, redirects, and RVFI are emitted at retirement
on channel 0; the other RVFI channels remain inactive.
All 40 RV32I and eight RV32M operations, plus the 27 integer RV32C forms, have
execution paths. `FENCE` completes without an additional bus operation because
older memory transactions have already completed in this serialized design.
`JAL`/`JALR` write the instruction-length-dependent return address; `JALR`
clears target bit 0. Integer compressed HINTs act without architectural effects,
and reserved compressed/RV64 shift encodings are rejected.

Illegal instructions, `ECALL`, `EBREAK`/`C.EBREAK`, misaligned data accesses,
and data access faults retire as synchronous traps, suppressing register
writeback and redirecting to the base of `mtvec`. Trap retirement records
`mepc`, `mcause`, and `mtval`, and stacks `mstatus.MIE` into `MPIE`. Execution
is machine-mode only (`mstatus.MPP` is fixed at M); `mtvec` resets to zero and
is not yet software-writable. `MRET` returns to `mepc`, restoring `MIE` from
`MPIE` and setting `MPIE`. This is a limited execution environment, not a
complete privileged trap implementation: without CSR instructions, a handler
cannot read the trap cause or advance `mepc`, so `MRET` re-executes the
trapping instruction.
Unknown extensions decode as illegal instructions rather than stalling.
`unsupported_instruction` remains an internal-consistency diagnostic for a
decoded operation without an execution path.

The RTL is under `src`. `bin\isa_decode.py` generates `src\riscv_decode.sv`
and `tb\riscv_decode_fn.svh` from `config\instr_dict.yaml`; edit the input or
generator rather than the generated files. Its PLA helper is in `lib\PLA.py`.

On Windows, run `.\bin\isa_decode.cmd` from PowerShell or Command Prompt to
regenerate them. The launcher uses the local `.venv-decode` environment if
present, otherwise it uses `python` on `PATH` with PyYAML and PyEDA installed.
The generator resolves its paths relative to its own location.

To recreate the local environment, install
[micromamba](https://mamba.readthedocs.io/en/latest/installation/micromamba-installation.html)
and run:

```powershell
micromamba create -p .\.venv-decode -f .\config\decode-environment.yml
```

## CSR generation

`bin\generate_csr.py` generates `include\riscv_csr_pkg.svh` (run
`.\bin\generate_csr.cmd`, which uses the same Python selection as the decoder
launcher; only PyYAML is required). Its inputs are:

- `submodules\riscv-opcodes` `csrs.csv` and `csrs32.csv`: a `CSR_ADDR_*`
  constant for every RV32 CSR.
- `submodules\riscv-unified-db` (shallow, pinned): the RV32 field layout of
  each implemented CSR, cross-checked against the riscv-opcodes address.
- `config\csr.yaml`: which CSRs this core implements and, per field, its
  software access (`ro`/`rw`), reset value, writable-bit mask, and WARL legal
  values. Unlisted fields are read-only zero.

The package provides a packed struct per implemented CSR, reset and write
masks, `csr_regs_t`/`CSR_RESET` for the CSR state, `csr_access_legal` for
implemented/privilege/read-only checks, and `csr_read`/`csr_write` for software
accesses. Hardware updates such as trap entry remain hand-written in
`src\riscv_csr.sv`; UDB's behavioral IDL is not translated. Pass `--check` to
verify the generated file is current.

Non-standard CSRs go in the `custom` section of `config\csr.yaml` with explicit
field locations. The generator rejects addresses outside the privileged
specification's custom ranges (for example `0x7C0`-`0x7FF` machine read/write
and `0xFC0`-`0xFFF` machine read-only), standard names/addresses, and writable
fields at read-only addresses.

Initialize the submodules after cloning with
`git submodule update --init --depth 1`.

## Multiplier and divider

The default RV32M implementation uses portable SystemVerilog arithmetic.
Define `RISCV_QUARTUS_LPM` to use Quartus `lpm_mult` and `lpm_divide`
primitives instead. Simulations using that option need Intel's `220model.v`
simulation library. Both implementations are combinational; their area and
timing should be checked for the target FPGA. Quartus synthesis has not yet
been verified.

## Verification

`.\bin\run-directed-tests.ps1 -Test all` runs nine directed Questa testbenches.
The instruction coverage is split across these suites:

| Testbench | What it checks |
| --- | --- |
| `riscv_imc_tb` | All 40 RV32I and 8 RV32M instructions and all 27 integer RV32C forms through decode, execution, and retirement, including divide-by-zero and signed division overflow. Uses the RVFI ISA monitor where supported, with explicit checks for HINTs, fences, traps, and `MRET`. |
| `riscv_idu_tb` | All 49,152 encodings with a compressed instruction prefix, compared against an independent RV32I expansion for legality, register operands, and immediates. |
| `riscv_pipeline_tb` | Actual Wishbone fetch, mixed-width calls/returns, in-order retirement, `FENCE` after a delayed store, and fetch from the trap vector. |
| `riscv_exu_lsu_tb` | Load/store widths and byte lanes, sign extension, backpressure, and data traps and recovery. |
| `riscv_csr_tb` | Generated CSR reset values, access checks, write masks and WARL retention, and `mstatus` updates on trap entry and `MRET`. |

Separate tests cover the Wishbone adapter, fetch backpressure/redirects,
register shifts, and portable or Intel LPM multiply/divide arithmetic. This
is simulation coverage, not ISA certification.
The RVFI generator isolates signed DIV/REM expressions from unsigned ternary
context in the pinned upstream model so simulation uses signed arithmetic.
`config\riscv.prj` is the Vivado simulator project for the randomized
testbench, which includes a three-channel RV32IMC RVFI monitor. The
randomized testbench uses `$urandom_range` for weighted instruction choices
and Wishbone timing, and `$urandom` for operand bits and load data. It runs
on Questa Starter without `svverification`. Each run checks 100 programs of
128 retirements each, mixing 16- and 32-bit instructions, aligned word loads,
and forward branches to known instruction boundaries. The seed defaults to
`1`; pass `-Seed` to vary or replay a run. These simulations are not formal
proofs.

In VS Code, **Run Task** offers decoder, CSR package, and RVFI monitor
generation, all or
individual directed tests, the Intel LPM mul/div test, and a separate task
to run the randomized testbench.

The simulation tasks require Questa on Windows. The runner uses `vlog.exe` on
`PATH`, or searches `C:\altera`; set `QUESTA_HOME` to select an installation
explicitly. It reads `SALT_LICENSE_SERVER` from the process or user environment.
For the Intel LPM test, `220model.v` is found under the Questa installation;
set `INTEL_LPM_MODEL` to its full path if it is elsewhere. Simulation output
and logs are saved in an ignored `sim\questa-*` directory for each run.

From PowerShell at the repository root, the equivalent commands include:

```powershell
.\bin\run-directed-tests.ps1 -Test all
.\bin\run-directed-tests.ps1 -Test riscv_exu_muldiv_tb -QuartusLpm
.\bin\run-directed-tests.ps1 -Test randomized -Seed 1
python .\bin\generate_rvfi_monitor.py
```

The DE10-Nano regressions depend on its complete board system, peripherals,
firmware and toolchain; they are not standalone CPU tests for this core.

## Known gaps

- Zicsr, Zifencei (`FENCE.I`), atomics (A), interrupts, `WFI`, supervisor/user
  modes and their trap returns, privilege transitions, and address translation
  are absent. Machine-mode `MRET` is implemented.
- Instruction fetch bus faults are sticky, not precise architectural exceptions.
- Full architectural compliance, formal proofs, FPGA synthesis/timing, and
  compiled-software/Linux boot have not been established.

## Linux requirements

The upstream kernel build baseline is **RV32IMA_Zicsr_Zifencei** (or the RV64
equivalent). C is optional; floating point and vector support can be disabled.
Thus RV32IMC is not sufficient: A, CSR instructions, and instruction-fetch
synchronization are additional requirements.
See the upstream [RISC-V Makefile](https://github.com/torvalds/linux/blob/master/arch/riscv/Makefile).

A conventional RV32 Linux system also needs supervisor/user privilege support,
the required privileged CSRs and instructions (including trap return and
translation fencing), an Sv32 MMU, timekeeping/timer interrupts and interrupt
delivery, RAM, platform devices/drivers, and a suitable firmware/SBI and
devicetree boot environment. The kernel's [boot requirements](https://docs.kernel.org/arch/riscv/boot.html)
specify the entry state and hardware-description handoff; an ISA string alone
does not make a machine Linux-ready.

An MMU is not universal: upstream also supports a **NOMMU machine-mode kernel**,
which avoids supervisor-mode firmware and page translation. It still needs
the kernel's instruction baseline and working privileged trap/CSR, timer,
memory, and platform support. See `RISCV_M_MODE`, `RISCV_SBI`, and `MMU` in
[Kconfig](https://github.com/torvalds/linux/blob/master/arch/riscv/Kconfig).
Neither Linux configuration is currently supported by this core.
