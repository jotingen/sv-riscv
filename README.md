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

## Verification

`config\riscv.prj` is the Vivado simulator project for the randomized
testbench. It includes a three-channel RV32IMC RVFI monitor. The directed
testbenches in `tb` exercise the Wishbone adapter, fetch redirect and
backpressure, word-load interface, and register shifts.

For example, from the repository root with Vivado tools on `PATH`:

```powershell
xvlog --sv --work riscv include\wishbone_pkg.svh src\riscv_wishbone_driver.sv tb\wishbone_driver_tb.sv
xelab riscv.wishbone_driver_tb -snapshot wishbone_driver_tb
xsim wishbone_driver_tb -runall
```

The DE10-Nano regressions depend on its complete board system, peripherals,
firmware and toolchain; they are not standalone CPU tests for this core.

## Known gaps

- The load/store unit implements only aligned `LW`. Other loads, stores,
  misalignment traps and access-fault traps remain to be implemented.
- `JAL`, `JALR`, exceptions, CSRs, interrupts and fences are incomplete.
- Register dependencies, branch flushes, precise retirement and general
  pipeline hazard handling need further work and verification.
- Full RV32IMC compliance, directed instruction coverage, formal proofs and
  successful end-to-end software execution have not been established.
