<!-- Project overview, verification guidance, and known implementation gaps. -->
# RISC-V core

This is an unfinished 32-bit RISC-V core. The active design has separate
instruction and data Wishbone ports in `riscv_top`, using `bus_req_t` and
`bus_rsp_t` from `include\wishbone_pkg.svh`. Their field widths and ordering
match the DE10-Nano project's 32-bit Wishbone package.

The adapters allow one outstanding request per port. Addresses are byte
addresses; fetches and implemented word loads use aligned accesses and all
four byte selects. `Stb` stays asserted until the request is accepted, and
`Cyc` stays asserted until its response. Tags are zero. A bus `Err` or `Rty`
latches the corresponding `bus_inst_fault` or `bus_data_fault` until reset;
the core does not yet raise an architectural access-fault exception or retry.
Misaligned word loads similarly latch `bus_data_fault` rather than producing
an architectural misalignment exception.

The frontend uses a halfword fetch buffer and ready/valid decode interface.
Execution is serialized: one instruction completes and retires before the
next issues. Register writeback, redirects, and RVFI are emitted at retirement
on channel 0; the other RVFI channels remain inactive.
An unsupported instruction stops at the decode/execute boundary and asserts
`unsupported_instruction` until reset; it is not silently discarded or
reported as an architectural exception. Incomplete jump, system, fence,
non-word-load, and store instructions follow this policy.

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

## Multiplier and divider

The default RV32M implementation uses portable SystemVerilog arithmetic.
Define `RISCV_QUARTUS_LPM` to use Quartus `lpm_mult` and `lpm_divide`
primitives instead. Simulations using that option need Intel's `220model.v`
simulation library. Both implementations are combinational; their area and
timing should be checked for the target FPGA. Quartus synthesis has not yet
been verified.

## Verification

`config\riscv.prj` is the Vivado simulator project for the randomized
testbench. It includes a three-channel RV32IMC RVFI monitor. The directed
testbenches in `tb` exercise the Wishbone adapter, fetch redirect and
backpressure, word-load interface, register shifts, multiply/divide edge cases,
and in-order retirement with an RVFI monitor.
The randomized testbench compiles in Questa, but its `randomize()` calls need
a license with the `svverification` feature; the available Starter license
does not provide it. Formal proofs have not been set up for this core.

In VS Code, **Run Task** offers decoder and RVFI monitor generation, all or
individual directed tests, the Intel LPM mul/div test, and compilation of the
randomized testbench. The randomized task compiles only; it does not run the
test or perform a formal proof.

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
.\bin\run-directed-tests.ps1 -Test randomized_compile
python .\bin\generate_rvfi_monitor.py
```

The DE10-Nano regressions depend on its complete board system, peripherals,
firmware and toolchain; they are not standalone CPU tests for this core.

## Known gaps

- The load/store unit implements only aligned `LW`. Other loads, stores,
  misalignment traps and access-fault traps remain to be implemented.
- `JAL`, `JALR`, exceptions, CSRs, interrupts and fences are incomplete.
- Register dependencies and branch flushes have directed tests, but precise
  retirement and general pipeline behavior need further verification.
- Full RV32IMC compliance, directed instruction coverage, formal proofs and
  successful end-to-end software execution have not been established.
