<!-- Project overview, verification guidance, and known implementation gaps. -->
# RISC-V core

This is a 32-bit RV32IMAC core with Zicsr, Zifencei, Zba, Zbb, Zbs, Zcb, Zicond,
and Zihintpause. It supports machine, supervisor and user privilege modes,
Sv32 translation, Sstc, a CLINT, optional cache-block operations, and optional F+D.
The active design has separate
instruction and data Wishbone ports in `riscv_top`, using `bus_req_t` and
`bus_rsp_t` from `rtl\wishbone_pkg.svh`. Their field widths and ordering
match the DE10-Nano project's 32-bit Wishbone package.

## Performance

### Current benchmarks: F+D off vs. on

Both configurations use the same Verilator model settings: 128-bit line fetch,
512 lines each in L1I and L1D, a store buffer, no direct RAM reads, and
zero-wait-state backing memory. The F+D setting is the only RTL difference.
Rates are normalized by core clock so they do not imply a fitted frequency.
Neither current configuration has a measured Fmax. CoreMark uses the same
integer binary in both configurations.

| Benchmark | Matrix | Iterations per mode | F+D off cycles | F+D on cycles | F+D off rate | F+D on rate |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| CoreMark performance | — | 3 | 1,979,215 | 1,979,215 | 1.516 | 1.516 |
| CoreMark validation | — | 1 | 663,818 | 663,818 | 1.506 | 1.506 |
| LINPACK (double) | 16 × 16 | 1 | 817,586 | 203,986 | 0.003966 | 0.015897 |
| LINPACK (double) | 32 × 32 | 1 | 5,656,347 | 1,402,277 | 0.004224 | 0.017039 |
| LINPACK (double) | 64 × 64 | 1 | 43,014,292 | 10,472,504 | 0.004253 | 0.017470 |
| SGEMM (single) | 8 × 8 | 3 | 494,212 | 98,004 | 0.006216 | 0.031346 |
| SGEMM (single) | 16 × 16 | 2 | 2,525,425 | 505,399 | 0.006488 | 0.032418 |
| SGEMM (single) | 32 × 32 | 2 | 19,881,730 | 3,965,879 | 0.006593 | 0.033050 |
| DGEMM (double) | 8 × 8 | 3 | 668,057 | 114,516 | 0.004598 | 0.026826 |
| DGEMM (double) | 16 × 16 | 2 | 3,222,296 | 590,353 | 0.005085 | 0.027753 |
| DGEMM (double) | 32 × 32 | 2 | 26,517,486 | 4,647,055 | 0.004943 | 0.028205 |

Rates are iterations/s/MHz for CoreMark (both seed sets matched their
reference CRCs; preliminary because runs lasted under ten guest seconds)
and MFLOP/s/MHz for the floating-point kernels.

The floating-point sweep runs the same kernels with software floating point
(`rv32imac_zicsr`) and hardware floating point (`rv32imafdc_zicsr`). Both use
xPack GCC 15.2.0 with `-O2 -ffp-contract=off -mabi=ilp32`. Matrix setup and
result verification are outside the timed interval. Each reported cycle
count is the sum over the listed iterations.

- **LINPACK:** a local double-precision implementation of the
  [LINPACK dense solve](https://netlib.org/utk/papers/latbw/node10.html):
  column-major Gaussian elimination with partial pivoting and back
  substitution. Each solve checks the residual and the known solution.
  The rate uses the conventional `2N^3/3 + 2N^2` operation count, not a
  published LINPACK or HPL score.
- **SGEMM/DGEMM:** local single-/double-precision `C = A * B` kernels with
  transposed storage for `B`. An independent integer calculation checks each
  output element exactly. The rate uses `2N^3` operations. These are
  unblocked kernels, not tuned BLAS results.

Run the default sweep, select sizes explicitly, or request the classic
100 × 100 LINPACK size (slower in software floating-point simulation):

```powershell
python util\run-float-bench.py
python util\run-float-bench.py --workload linpack --size 32 --size 64 --iterations 3
python util\run-float-bench.py --workload linpack --size 100
```

### Historical CoreMark and FPGA timing

| Design | CoreMark results (guest iter/s) | CoreMark/MHz | Cyclone V Fmax | CoreMark at Fmax |
| --- | --- | ---: | ---: | ---: |
| Serialized baseline (`378a746` RTL, fitted at `2ba5a13eb905`) | Performance: 73.402 (1 iteration), 73.405 (3 iterations). Validation: 73.404 (1 iteration). Both seed sets matched reference CRCs. | 0.734 (preliminary) | 74.06 MHz | 54.36 |
| In-order ALU overlap with writeback forwarding | Performance: 73.506 (3 iterations). Validation: 73.504 (1 iteration). Both seed sets matched reference CRCs. | 0.735 (preliminary) | 72.56 MHz | 53.34 |
| 16-entry ROB, in-order dispatch, out-of-order completion | Performance: 77.999 (3 iterations). Validation: 77.976 (1 iteration). Both seed sets matched reference CRCs. | 0.780 (preliminary) | 52.53 MHz | 40.97 |
| Register renaming (48 physical registers) | Performance: 77.999 (3 iterations). Validation: 77.976 (1 iteration). Both seed sets matched reference CRCs. | 0.780 (preliminary) | 51.80 MHz | 40.40 |
| Out-of-order ALU issue (8-entry issue queue) | Performance: 78.339 (3 iterations). Validation: 78.311 (1 iteration). Both seed sets matched reference CRCs. | 0.783 (preliminary) | 43.19 MHz | 33.83 |
| Separate rename, issue, register read, and execute stages (one ALU, LSU, and mul/div unit) | Performance: 65.590 (3 iterations). Validation: 65.529 (1 iteration). Both seed sets matched reference CRCs. | 0.656 (preliminary) | 68.82 MHz | 45.14 |
| Prepared memory queue, byte-level disambiguation, and pipelined RAM reads (before TAGE) | Performance: 74.824 (3 iterations). Validation: 74.840 (1 iteration). Both seed sets matched reference CRCs. | 0.748 (preliminary) | 73.15 MHz | 54.73 |
| Compact TAGE and indirect target cache | Performance: 89.303 (3 iterations). Validation: 89.249 (1 iteration). Both seed sets matched reference CRCs. | 0.893 (preliminary) | 62.70 MHz | 55.99 |
| Native 128-bit instruction fetch, four-entry decode queue, and speculative ALU dispatch | Performance: 124.304 (3 iterations). Validation: 123.885 (1 iteration). Both seed sets matched reference CRCs. | 1.243 (preliminary) | 57.47 MHz | 71.44 |
| Timing pass: registered flush/restart and predictor lookup, issue-queue ready bits, flush-independent writeback | Performance: 123.515 (3 iterations). Validation: 123.035 (1 iteration). Both seed sets matched reference CRCs. | 1.235 (preliminary) | 78.92 MHz | 97.47 |
| Line-fetch speculation, branch ALU execution, byte forwarding, and parallel free-list allocation | Performance: 159.868 (3 iterations). Validation: 159.298 (1 iteration). Both matched reference CRCs; preliminary (<10 guest seconds). | 1.599 (preliminary) | 76.42 MHz | 122.17 |
| L1 Imported, no more direct memory connection |
| Pipelined 8 KiB L1I/L1D, early cacheable loads, and four-entry store buffer (changed cached-memory interface) | Performance: 145.297 (3 iterations). Validation: 144.606 (1 iteration). Both matched reference CRCs; preliminary (<10 guest seconds). | 1.453 (preliminary) | 66.58 MHz | 96.74 |
| Cached core with frontend, timing, and serial LSU improvements (`0d75caf`) | Performance: 151.575 (3 iterations). Validation: 150.644 (1 iteration). Both matched reference CRCs; preliminary (<10 guest seconds). | 1.516 (preliminary) | 69.35 MHz (68 MHz fit goal) | 105.12 |
| Cached core with Zba/Zbb/Zbs, Zicond, Zcb, Zihintpause, Sstc, and optional cache-block operations (`52c7d5a`) | Performance: 151.575 (3 iterations). Validation: 150.644 (1 iteration). Both matched reference CRCs; preliminary (<10 guest seconds). | 1.516 (preliminary) | Not measured (synthesis only) | N/A |

The baseline used Verilator 5.054 and xPack GCC 15.2.0 with
`-O2 -march=rv32imc_zicsr -mabi=ilp32`. CoreMark/MHz is performance
iterations multiplied by one million and divided by measured core cycles.
CoreMark at Fmax is the estimated real-time score, CoreMark/MHz multiplied by
Fmax, so it reflects both per-cycle gains and clock-rate losses.
CoreMark was simulated at 100 MHz with the RV32IMAC core and zero-wait-state
backing memory, behind the L1 caches when enabled. Fmax is the worst-corner
TimeQuest result, normally from a fit with a 150 MHz goal so the fitter
optimizes beyond the board's target frequency. It is not a
measurement from a DE10-Nano board.
The ISA-extension row uses the same CoreMark binary for comparison. Quartus
25.1std synthesis at the 68 MHz goal reported 26,926 registers, 152,768 RAM
bits, and 3 DSP blocks; ALM usage and Fmax require a fit.

Branches now resolve on ALU lanes, so the former control-pending dispatch stall
is nearly eliminated; a resolved misprediction blocks dispatch until its ROB
entry retires. A ten-iteration line-fetch smoke run took 6,412,539 cycles
with one ALU lane and 6,368,264 with two (about 0.7% fewer). The 2-ALU run
reduced ready ALU/branch operations left waiting from 690,466 to 83,294
op-cycles, but the small total-cycle gain does not justify widening the
single-wide decode/rename path. These sub-10-second runs are comparisons, not
reportable CoreMark scores.

To reproduce the results, see [CoreMark in the simulator](#coremark-in-the-simulator)
and [Quartus timing on Cyclone V](#quartus-timing-on-cyclone-v).

## Repository layout

The repository follows the lowRISC Ibex layout for an IP core:

- `rtl\`: synthesizable RTL and its packages (`riscv_pkg.svh`,
  `riscv_csr_pkg.svh`, `wishbone_pkg.svh`), including the generated
  `riscv_decode.sv` and `riscv_csr_pkg.svh`.
- `dv\`: verification. `dv\tb\` holds the testbenches, their `.svh` helpers,
  and the generated RVFI monitor; `dv\asserts\` holds bound assertion modules;
  `dv\sim\` holds the simulator project (`riscv.prj`), XSim configuration, and
  ignored simulation output.
- `data\`: specification inputs for the generators (`csr.yaml`,
  `instr_dict.yaml`).
- `util\`: generators, their launchers and Python environment, and test runners.
- `vendor\`: git submodules (`riscv-opcodes`, `riscv-unified-db`,
  `riscv-formal`, `riscv-tests`, and `hardfloat`).

The VS Code SystemVerilog formatter settings expect
[Verible](https://github.com/chipsalliance/verible/releases); install a release
and put `verible-verilog-format` on `PATH`.

## Wishbone interface

The instruction and ordinary data adapters allow one outstanding request each.
An optional RAM read path can have two accepted requests on the data port with
in-order responses. Addresses are byte addresses; bus beats are word-aligned,
with little-endian byte selects and shifted store data for byte and halfword
accesses.
`Stb` stays asserted until the request is accepted, and
`Cyc` stays asserted until its response. Tags are zero. A bus `Err` or `Rty`
latches the corresponding `bus_inst_fault` or `bus_data_fault` diagnostic until
reset. A cycle that receives no `Ack`/`Err`/`Rty` within `BUS_TIMEOUT` cycles
(a `riscv_top` parameter, default 1024; 0 disables, maximum 4096) is aborted
by dropping `Cyc` and completes as an error, as does a response asserting more
than one termination signal. The timeout does not count cycles in which the
internal L1 caches are busy with their reset walk, a flush, a clean, or
`FENCE.I` maintenance.
Data-bus errors retire as load/store access-fault exceptions; `Rty` is treated
as an access fault, not retried. The LSU releases its adapter afterward so
the handler can access memory despite the retained diagnostic.
Misaligned halfword/word accesses trap without issuing a bus request.
An instruction-bus fault tags the fetched parcel and retires as a precise
instruction access fault (cause 1) with `mtval` set to the faulting address,
including the second half of a straddling 32-bit instruction; fetch resumes
at the trap vector.

The frontend uses a halfword fetch buffer and ready/valid decode interface.
`riscv_br_tage.sv` predicts conditional branches with a 64-entry bimodal
table and two 32-entry tagged tables using 4- and 12-branch histories.
Direct jumps decode their targets in fetch; indirect jumps use a 16-entry
target cache. The predictor's tables and history use 1,916 state bits.
The DE10-Nano workspace's December 26 board fit, with an older core,
left 31,047 ALMs and 170 M10Ks free. The standalone TAGE build used
19,267 of 41,910 ALMs (46%) and three M10Ks, two for the predictor's
indirect target cache. The predictor trains only on retired branches.
A correct prediction avoids a pipeline flush; a wrong direction or target
refetches the resolved path at retirement. `FENCE.I` and TLB flushes
invalidate prediction state. Set `PREDICT_BRANCHES=0` in `riscv_top` to
disable it.

Set `FETCH_LINES=1` to accept native 16-byte instruction lines. A slave can
assert `bus_inst_line_valid` with a successful instruction `Ack` and supply the
aligned line containing the requested word on `bus_inst_line_data[127:0]`.
The first word is in `[31:0]`, with its lowest byte in `[7:0]`. The request is
still an aligned word address; when the sideband is not valid, the core uses
the ordinary `Data` word. The DE10-Nano L1I supplies lines on hits and refills
while the boot ROM keeps its word interface. L1D, L2, and DDR3 are unchanged.

The frontend starts at the requested word and halfword offset, assembles both
16- and 32-bit instructions (including those crossing a line), and queues up to
four decoded instructions, one per cycle. It prefetches the following line
while consuming the current one. A taken prediction discards the rest of the
stream, replaying the retained line for an in-line target or fetching the
target line otherwise. Each line still goes through translation and execute
permission checks; a 16-byte aligned line never crosses an Sv32 page.

Conditional branches and jumps execute on the ALU lanes. In line mode, ALU,
load, and mul/div operations may dispatch behind unresolved branches, and
multiple branches can be in flight. A resolved misprediction stops further
dispatch; in-order retirement redirects and discards younger work, restoring
the committed register map. Word-only mode (`FETCH_LINES=0`, the default)
waits for each branch to resolve before dispatching younger instructions.
System and privilege-control operations remain serialized.

Instructions dispatch in program order into a 16-entry reorder buffer (ROB)
and retire from it in order. Rename maps the sources and allocates each
nonzero destination in a 48-entry physical register file. Issue selects up to
`ALU_UNITS` of the oldest ready ALU and branch operations from an 8-entry
queue, one per ALU lane; a separate in-order slot feeds control, load/store, and mul/div
operations to an ordered lane that feeds control, the memory queue, and
`MD_UNITS` mul/div units. A register-read stage captures operands before
execution. Tagged writeback ports let units finish independently. The ALU and
mul/div counts are `riscv_exu` parameters (one of each by default).
The stages live in `riscv_exu_rename.sv`, `riscv_exu_issue.sv`,
`riscv_exu_read.sv`, and `riscv_exu_execute.sv`; `riscv_exu.sv` connects
them and owns the shared physical register file, ROB, and retirement.

Each mul/div unit holds at most one operation. A four-entry memory queue holds
prepared addresses, byte masks, and operands. Stores, atomics, translated
accesses, and accesses outside the configured RAM window issue from the ROB
head through the serial LSU. The serial LSU presents an access's bus request in
the cycle it starts, from the address the queue already computed, and a read
completes in the cycle after its delayed acknowledgement. Plain untranslated RAM loads may pass buffered
RAM stores when they do not conflict; if older stores fully cover the load's
requested bytes, the queue forwards them directly. Partially covered overlaps
wait for the store to complete before issuing a normal load. The pipelined
path keeps up to two RAM reads outstanding; a timeout aborts the cycle and
reports the oldest read.
`RAM_BASE` and `RAM_BYTES` configure the window in `riscv_top`; it is disabled
by default (`RAM_BYTES=0`). Enable it only for side-effect-free RAM whose
Wishbone slave supports pipelined reads, in-order responses, and cancellation
on a dropped `Cyc`. CoreMark uses a 256 KiB RAM window at address zero.
`STORE_BUFFER_BASE` and `STORE_BUFFER_BYTES` enable an optional post-commit
store buffer (`STORE_BUFFER_DEPTH` entries, default 4; disabled by default with
`STORE_BUFFER_BYTES=0`). Plain aligned, untranslated stores in the window
complete as soon as they reach the head of the memory queue, retire without
waiting for the bus, and drain in order through a dedicated Wishbone driver
while later instructions continue. A successful write frees its entry on
the bus acknowledgement cycle. A flush drops entries that have not
retired. Loads in the window take fully covered bytes from the buffer, bypass
non-overlapping entries (a waiting load wins the bus over a drain unless the
buffer is full), and wait on partial overlaps. Other memory operations, CSR
accesses, and fences wait until the buffer is empty. Enable it only for
memory without read or write side effects; because stores retire before the
bus responds, a drain error cannot trap and is reported imprecisely through
RERI.
With L1D enabled, a store window entirely inside the cacheable window, and
`BUS_TIMEOUT=0`, `PIPELINED_STORES` (default on) lets up to three committed
writes await ordered responses. The buffer retains each store for forwarding
until the response and stops extending a burst when an early load is ready.
Other configurations keep the single-outstanding drain and its watchdog.
System, CSR, and fence instructions dispatch only into an empty ROB.
Retirement commits the mapping, frees the register it replaced, and
emits architectural writeback, redirects, traps, and RVFI on channel 0. A
retiring trap or redirect clears the issue queues and pipeline stages,
discards younger ROB entries, and restores the committed rename map and free
list.
All 40 RV32I, eight RV32M, and eleven RV32A operations, the 27 integer RV32C
forms, the six Zicsr instructions, `FENCE.I`, `MRET`, and `WFI` have
execution paths. `FENCE` completes without an additional bus operation because
older memory transactions have already completed before the fence issues.
`FENCE.I` flushes the fetch buffer and refetches the next instruction.
Zba, Zbb, Zbs and Zicond execute on the integer ALU; `misa.B` advertises
Zba/Zbb/Zbs. Zcb expands to the same integer, multiply and load/store paths
as its uncompressed equivalents.
`PAUSE` is a no-op hint. To use these instructions in compiled bare-metal code,
build with `-march=rv32imac_zba_zbb_zbs_zcb_zicond_zicsr_zifencei_zihintpause -mabi=ilp32`.

Set `riscv_top.FPU=1` for scalar F+D and the RV32 compressed floating-point
loads and stores. The default is off. When enabled, `misa.F/D` are set, and
firmware must enable `mstatus.FS` before accessing FP registers or CSRs.
The FPU uses Berkeley HardFloat with RISC-V rounding and accrued exception
flags. FP instructions issue alone at the ROB head; the single/double arithmetic
paths have registered fused multiply-add stages and iterative divide/square
root. `FLD`/`FSD` use two 32-bit accesses through the existing LSU and Sv32
translation. An `FLD` does not write the FP register unless both beats succeed.
Initialize the pinned [HardFloat Release 1 mirror](https://github.com/hailinzeng/HardFloat-Verilog)
for FPU builds:

```powershell
git submodule update --init -- vendor\hardfloat
```

The build scripts use the submodule's Verilog directly except for the divider.
They generate `build\hardfloat\divSqrtRecFN_small.v` with one redundant
`sqrtOpOut` declaration removed, leaving the submodule untouched.
For external builds or direct use of `dv\sim\riscv.prj`, run
`python util\hardfloat.py` first and add `vendor\hardfloat\source` and
`vendor\hardfloat\source\RISCV` to the Verilog include path.
Core-only builds with `FPU=0` can omit the HardFloat files.

`LR.W`/`SC.W` use a single-word reservation, cleared by `SC`, traps, and
`MRET`. AMOs are a read then a write on the data port without bus locking,
which is sufficient for a single hart with no other bus masters; `aq`/`rl` are
ignored because atomics order accesses on both sides.
`JAL`/`JALR` write the instruction-length-dependent return address; `JALR`
clears target bit 0. Integer compressed HINTs act without architectural effects,
and reserved compressed/RV64 shift encodings are rejected.

Illegal instructions (including illegal CSR accesses), `ECALL`,
`EBREAK`/`C.EBREAK`, instruction access faults, misaligned data accesses, and
data access faults and page faults retire as synchronous traps and suppress
register writeback. Traps go to `mtvec`, or to `stvec` for traps delegated
from S/U mode. The receiving mode records the EPC, cause and trap value and
stacks its interrupt enable. `MRET` and `SRET` restore the saved privilege and
interrupt enable. Reset starts in machine mode at `RESET_PC` (`0x200`).

Implemented CSRs are the machine information registers, `misa`, `mstatus`/
`mstatush`, `mtvec` (direct and vectored modes), `mie`, `mip`, `mscratch`,
`mepc`, `mcause`, `mtval`, `mcountinhibit`, the 64-bit `mcycle`/`minstret`
counters, and the read-only `cycle`, `instret`, and `time` views. `time`
mirrors the `mtime` input. Supervisor CSRs include the trap registers,
`sstatus`, `sie`, `sip`, and `satp`; delegation and counter enables are
controlled through `medeleg`, `mideleg`, `mcounteren` and `scounteren`.
Sstc adds `stimecmp`/`stimecmph`. When firmware sets `menvcfgh.STCE`,
`mip.STIP` is driven by `time >= stimecmp`; supervisor access to the compare
also requires `mcounteren.TM`. With STCE clear, firmware can still set or clear
`mip.STIP` for the SBI timer path.

Machine software, timer, and external interrupts come from the `irq_software`,
`irq_timer`, and `irq_external` inputs of `riscv_top` and appear in `mip`.
An enabled pending interrupt is taken between instructions, with priority
external > software > timer; vectored `mtvec` jumps to `base + 4*cause`.
`WFI` stalls until any interrupt is pending in `mip` and enabled in `mie`,
regardless of `mstatus.MIE`. There is no PLIC: `irq_external` is a raw
level-sensitive input.

`rtl\riscv_clint.sv` is a Wishbone CLINT with the SiFive/OpenSBI layout:
`msip` at offset `0x0000`, `mtimecmp` at `0x4000`, and `mtime` at `0xBFF8`
(64-bit registers as two words). `mtime` advances on its `tick` input. It
drives `mtime`, `irq_software`, and `irq_timer` for the core; unmapped
offsets return `Err`. Its base address is chosen by the system interconnect.
Unknown extensions decode as illegal instructions rather than stalling.

## L1 caches

`L1I_LINES` and `L1D_LINES` (16-byte lines, power of two; 0 disables, the
default) add direct-mapped L1 caches inside `riscv_top` for the cacheable
window `CACHE_BASE`/`CACHE_BYTES`. Requests in the window go to the L1s, whose
128-bit line masters `line_inst_req/rsp` and `line_data_req/rsp`
(`wishbone_pkg::dst_req_t`/`dst_rsp_t`) connect to an outer cache or memory;
`bus_inst` and `bus_data` then carry only uncached traffic. A
`riscv_bus_split` per port routes each request and keeps responses in order
across both targets. L1D is write-back and write-allocate; L1I is read-only
and supplies whole lines to the line-fetch frontend.

L1D is pipelined: it accepts a request every cycle while lookups hit, answers
two cycles after acceptance, and sustains one `Ack` per cycle. A miss accepts
the request behind it and stalls only later requests while it writes back a
dirty victim and fills the line (one line outstanding). A store hit forwards
its merged line to the next lookup, so a load right behind a store to the same
line returns the stored data. With `L1D_LINES` nonzero and `RAM_BYTES=0`, the
EXU's pipelined read window defaults to the cache window, so plain cacheable
loads issue before they reach the ROB head.

`ZICBOZ` is on by default when L1D has a 16-byte-aligned cache window.
`cbo.zero` waits for older buffered stores, zeros an entire 16-byte block, and
allocates it without a fill on a miss. Dirty victims still write back.
Zeroing outside the cache window raises a store access fault without touching
the uncached bus. Only advertise Zicboz if all platform main memory is in that
window. `ZICBOM` is opt-in: L1D writebacks must reach the point shared with
noncoherent devices, and invalidating L1D must not leave a stale copy in an
outer cache. The core does not forward management commands to outer caches,
even on an L1D miss. `menvcfg` and `senvcfg` control lower-privilege access to
these operations.

`cache_flush_start` writes back and invalidates both L1s and pulses
`cache_flush_done`; `cache_clean_start` writes back dirty lines in the
inclusive line range `cache_clean_first`..`cache_clean_last` (address bits
31:4, held until done), leaves them valid, and pulses `cache_clean_done`. Only
one operation runs at a time. `FENCE.I` cleans L1D
and invalidates L1I inside the core. `l1_events` (`riscv_pkg::l1_events_t`,
`.d`/`.i`) reports per-cycle hit, miss, fill, victim, clean, stall, and busy
events plus the number of outstanding requests.

## Hardware error reporting (RERI)

Every detected hardware error is reported on the `ras_error` output of
`riscv_top` (at most one event per cycle) for `rtl\riscv_reri.sv`, a RISC-V
[RERI v1.0](https://github.com/riscv-non-isa/riscv-ras-eri) error bank with
one error record on a 4 KiB Wishbone page. Errors that an instruction consumes
also raise a precise trap, so software sees both the exception and a record
saying exactly what failed and where.

| Unit (`info_0[39:32]`) | Site (`info_0[47:40]`) | Condition | Class, `ec` | Trap |
| --- | --- | --- | --- | --- |
| 1 IFU bus | 1 `Err`, 2 `Rty`, 3 timeout, 4 multiple terminations | Fetch error on a decoded instruction | UEC (c=1); `ec` 22, `0x80` (custom retry), 24, 23 | Instruction access fault (1) |
| 1 IFU bus | 1-4 | Fetch error on a prefetched or flushed request (never executed) | UED (c=0) | none |
| 2 LSU bus | 1-4 | Load, store, LR/SC, or AMO beat error | UEC (c=1); as above | Load (5) or store/AMO (7) access fault |
| 2 LSU bus | 1-4 | Store-buffer drain error (the store already retired) | UEC (c=0); as above | none |
| 1/2 bus | 5 | `Ack`/`Err`/`Rty` with no bus cycle outstanding (ignored) | UED (c=0), 23 | none |
| 1/2 bus | 6 | Illegal Wishbone adapter state (recovers to idle) | UEC (c=0, pri 3), 17 | none |
| 3 EXU | 1 | Issued operation not one-hot, not executable, or present on a fetch fault | UEC (c=1), 17 | Hardware error (19) |
| 3 EXU | 2 | Issued instruction PC differs from the architectural next PC | UEC (c=1), 17 | Hardware error (19) |
| 3 EXU | 3 | Issued instruction order differs from the retirement order | UEC (c=1), 17 | Hardware error (19) |
| 3 EXU | 4 | Multiply/divide result lost (unit idle while the EXU waits) | UEC (c=1), 17 | Hardware error (19) |
| 4 LSU | 1 | Data response lost (adapter idle while the LSU waits) | UEC (c=1), 17 | Hardware error (19) |

Classes follow RERI: errors an instruction consumed are uncorrected critical
(UEC). Uncorrected errors that no instruction consumed (a failed fetch that was
discarded, a flushed access, an ignored spurious termination) need no immediate
action and are uncorrected deferred (UED). No current check corrects an error, so
the core never reports CE; the bank still implements the CE class for future
correcting checks (for example ECC) and software injection.

Hardware error traps (privileged exception code 19) do not execute or retire
the instruction: `mepc` is the instruction's PC, `mtval` is 0 (the access
address for an LSU lost response), and execution resumes at the `mtvec` base.
Misaligned accesses, illegal instructions, and other architectural exceptions
are not hardware errors and produce no record.

Record contents:

| Register | Contents |
| --- | --- |
| `status_0` | `v`, class bits `ce`/`ued`/`uec` (sticky history), `pri`, `mo`, `c`, `tt` (4 read/fetch, 5 write, 0 internal), `iv`, `ait`, `siv`, `tsv`, `rdip`, `ec` |
| `addr_info_0` | Failing bus address (`ait` 1); for EXU site 2 the expected PC (`ait` 4, custom) and for site 3 the expected retirement order (`ait` 5, custom) |
| `info_0` | `[31:0]` instruction PC, `[39:32]` unit, `[47:40]` site, `[63:48]` detail |
| `suppl_info_0` | `[31:0]` instruction bits, `[63:32]` retirement order (RVFI `order`) |
| `timestamp_0` | `mtime` when logged |

`detail` is `{cycles waited[11:0], Stall, Rty, Err, Ack}` at termination for bus
errors, `{Stall, Rty, Err, Ack}` plus the adapter state for a spurious
termination, the illegal state for site 6, `{fetch fault, one-hot, executable}`
for EXU site 1, `{write, AMO}` for an LSU lost response, and `{mul/div}` (1)
for EXU site 4.

A valid record is overwritten by a more severe error, or by one of equal
severity and higher priority; an equal-severity error or a second event dropped
in the same cycle sets `mo`. `control_0` provides `else` and the `ces`, `ueds`,
and `uecs` signal selections; the selection for the most severe recorded class
drives `ras_signal_low`, `ras_signal_high`, or `ras_signal_platform` while
the record is valid. Without an AIA, the platform should connect the selected
signal to `irq_external`. `sinv`/`srdp`, the status write rules, and the WARL
`status_0` mask (which lets software inject a record) follow the
specification; error counters, `cece`, and `eid` are not implemented.
`unsupported_instruction` remains a diagnostic that pulses alongside an EXU
site 1 error.

### Platform integration

`riscv_reri` is not tied to the core: a platform can instantiate more banks
for device errors, each with its own `INST_ID` (reported in `bank_info`) and
its own 4 KiB page. Devices drive `riscv_pkg::ras_error_t` events (one per
cycle per source) and `riscv_pkg::ras_merge` combines several sources into
one bank input, keeping the most severe event and setting `lost` (reported as
`mo`) when two collide. Events from another clock domain must be synchronized
first. Recommended conventions, used by the DE10-Nano SoC:

- Terminate accesses to unmapped addresses or offsets with `Err`, so the core
  raises a precise access fault and logs it in the hart bank.
- Report errors that no access consumes (receive overruns, device timeouts,
  protocol violations) as UED events to a platform bank, and keep a
  write-1-to-clear status bit in the device for its driver.
- Without an AIA, route each bank's `ras_signal_*` outputs to PLIC sources
  so handlers can claim them like any other interrupt.

See the DE10-Nano [README](https://github.com/jotingen/RISCV-DE10-Nano#error-handling-and-interrupts)
for a complete example with a CLINT, PLIC, and hart and SoC banks.

The RTL is under `rtl`. `util\isa_decode.py` generates `rtl\riscv_decode.sv`
and `dv\tb\riscv_decode_fn.svh` from `data\instr_dict.yaml`; edit the input or
generator rather than the generated files. Its PLA helper is `util\PLA.py`.

On Windows, run `.\util\isa_decode.cmd` from PowerShell or Command Prompt to
regenerate them. The launcher uses the local `.venv-decode` environment if
present, otherwise it uses `python` on `PATH` with PyYAML and PyEDA installed.
The generator resolves its paths relative to its own location.

To recreate the local environment, install
[micromamba](https://mamba.readthedocs.io/en/latest/installation/micromamba-installation.html)
and run:

```powershell
micromamba create -p .\.venv-decode -f .\util\decode-environment.yml
```

## CSR generation

`util\generate_csr.py` generates `rtl\riscv_csr_pkg.svh` (run
`.\util\generate_csr.cmd`, which uses the same Python selection as the decoder
launcher; only PyYAML is required). Its inputs are:

- `vendor\riscv-opcodes` `csrs.csv` and `csrs32.csv`: a `CSR_ADDR_*`
  constant for every RV32 CSR.
- `vendor\riscv-unified-db` (shallow, pinned): the RV32 field layout of
  each implemented CSR, cross-checked against the riscv-opcodes address.
- `data\csr.yaml`: which CSRs this core implements and, per field, its
  software access (`ro`/`rw`), reset value, writable-bit mask, and WARL legal
  values. Unlisted fields are read-only zero.

The package provides a packed struct per implemented CSR, reset and write
masks, `csr_regs_t`/`CSR_RESET` for the CSR state, `csr_access_legal` for
implemented/privilege/read-only checks, and `csr_read`/`csr_write` for software
accesses. Hardware updates such as trap entry remain hand-written in
`rtl\riscv_csr.sv`; UDB's behavioral IDL is not translated. Pass `--check` to
verify the generated file is current.

Non-standard CSRs go in the `custom` section of `data\csr.yaml` with explicit
field locations. The generator rejects addresses outside the privileged
specification's custom ranges (for example `0x7C0`-`0x7FF` machine read/write
and `0xFC0`-`0xFFF` machine read-only), standard names/addresses, and writable
fields at read-only addresses.

Initialize the submodules after cloning with
`git submodule update --init --depth 1`.

## Multiplier and divider

`rtl\riscv_exu_muldiv.sv` is a multi-cycle unit with a `start`/`busy`/`done`
handshake, written in portable SystemVerilog. The EXU starts it at dispatch,
records the result in the operation's physical register when the unit signals `done`,
and keeps dispatching independent instructions meanwhile. A multiply registers its sign-extended 33-bit operands, then
registers the 66-bit product; neither has a reset, so Quartus packs them into
the DSP block input and output registers. MUL, MULH, MULHSU and MULHU take 2
cycles in the unit. Divides run a restoring divider on the operand magnitudes,
`DIV_BITS` (default 2) quotient bits per cycle, and fix the signs at the end;
each step is one 33-bit subtract and select. DIV, DIVU, REM and REMU take 17
cycles. Divide-by-zero and signed overflow results fall out of the algorithm.
Only one operation occupies the unit at a time. Interrupts are taken only
when the ROB is empty, so a divide is never interrupted; a divide younger than
a redirect keeps running and its result is discarded.

## Verification

`.\util\run-directed-tests.ps1 -Test all` runs fourteen directed testbenches in
Verilator (no simulator license needed); pass `-Simulator Questa` to use Questa.
The instruction coverage is split across these suites:

| Testbench | What it checks |
| --- | --- |
| `riscv_imc_tb` | Every RV32IMAC, Zicsr, and Zifencei operation, `MRET`, and `WFI` through decode, execution, and retirement, including divide-by-zero, signed division overflow, illegal CSR accesses, counters, LR/SC and AMOs, fetch faults, data bus errors and timeouts, `WFI` stalls, direct/vectored interrupt priority and masking, and dependent back-to-back multiply/divide chains, an interrupt raised during a divide, and hardware error traps (wrong PC, corrupted decode, lost LSU response, lost multiply/divide result) with their RERI events. Uses the RVFI ISA monitor where supported, with explicit checks elsewhere. |
| `riscv_idu_tb` | All 49,152 encodings with a compressed instruction prefix, compared against an independent RV32C/Zcb expansion for legality, register operands, and immediates. |
| `riscv_pipeline_tb` | Actual Wishbone fetch, mixed-width calls/returns, in-order retirement, `FENCE` after a delayed store, and fetch from the trap vector. |
| `riscv_rob_tb` | Reorder buffer, renaming, and the issue pipeline: an ALU op dependent on a divide waiting in the issue queue while a younger independent ALU op executes first, a slow load filling all 16 entries (backpressure, wraparound, and 16 in-flight renamings of one register), in-order retirement, a faulting load squashing a younger divide and its queued dependent ALU op with every issue, read, and execute stage empty after the flush, the late divide result being dropped, x0 writes, and free-list accounting every cycle. |
| `riscv_l1_cache_tb` | Back-to-back L1D hits sustain one `Ack` per cycle at two-cycle latency, a miss stalls only later requests, store-then-load to one line returns the store data, dirty victims write back, and 20,000 random requests match a reference model under random line-side stalls with concurrent flushes and selective cleans. |
| `riscv_cbo_tb` | Addresses within a block, store-buffer ordering, zero allocation without a fill, clean/flush/invalidate behavior, uncached isolation, and Sv32 permissions. |
| `riscv_fp_tb` | Compressed FP transfers, `misa.F/D`, FS-off traps, FP CSR aliases, and a double load faulting on the second word without writeback. |
| `riscv_store_buffer_tb` | With every load on the serial path and the store buffer enabled, a load takes a buffered word, a load bypasses buffered stores, a partial overlap waits, an MMIO store waits for the buffer to drain, wrong-path stores are dropped on a mispredict, and a drain error raises an imprecise RERI event without a trap. Checks write order and byte selects. |
| `riscv_memory_queue_tb` | Non-overlapping byte lanes bypass a buffered store, overlapping loads wait, two RAM requests are outstanding, and the oldest fault wins. Checks timeout cancellation and handler recovery. |
| `riscv_br_tage_tb` | Standalone TAGE checks same-edge training visibility, long/short table selection, indirect target tags and invalidation, and direct target line replay. |
| `riscv_branch_tb` | Full-core mixed word/line replies, same-line replay, a cross-line instruction, warm loop predictions and exit recovery, stale indirect targets, multiple unresolved branches, and speculative ALU, load, and mul/div dispatch with precise recovery. |
| `riscv_exu_lsu_tb` | Load/store widths and byte lanes, sign extension, backpressure, data traps and recovery, LR/SC reservations, all AMOs, and atomic misalignment and bus errors. |
| `riscv_csr_tb` | Generated CSR reset values, access checks, write masks and WARL retention, aliases, `mip`/`mie`, counters and inhibit, the `time` input, and `mstatus` updates on trap entry and `MRET`. |
| `riscv_ifu_wishbone_tb` | Word and line modes: fetch backpressure and redirects, precise faults on straddling instructions, recovery, and uncorrected deferred (UED) events for discarded fetch errors. |
| `riscv_clint_tb` | CLINT `msip`, byte lanes, `mtime` counting and carry, `mtimecmp` comparison, and `Err` on unmapped offsets. |
| `riscv_reri_tb` | RERI bank header, record-writing rules across CE/UED/UEC (severity, priority, `mo`, lost events, sticky history), info/supplemental registers, per-class signaling, `sinv`/`srdp`, status write protection, and logging disable. |

Separate tests cover the Wishbone adapter (including timeout, multiple terminations, spurious terminations, discarded errors, and illegal state recovery), register shifts, and the multiply/divide unit (every operation on corner and random operands with exact latency, handshake, and reset checks). This
is simulation coverage, not ISA certification.
The RVFI generator isolates signed DIV/REM expressions from unsigned ternary
context in the pinned upstream model so simulation uses signed arithmetic.
`dv\sim\riscv.prj` is the Vivado simulator project for the randomized
testbench, which includes a three-channel RV32IMC RVFI monitor. The
randomized testbench uses `$urandom_range` for weighted instruction choices
and Wishbone timing, and `$urandom` for operand bits and load data. It runs
on Questa Starter without `svverification`. Each run checks 100 programs of
128 retirements each, mixing 16- and 32-bit instructions, aligned word loads,
and forward branches to known instruction boundaries. The seed defaults to
`1`; pass `-Seed` to vary or replay a run (`+verilator+seed+N` in Verilator,
`-sv_seed` in Questa). These simulations are not formal
proofs. The randomized, pipeline, and riscv-tests benches also fail on any
hardware error event, so the EXU PC, order, and decode checks run continuously.

In VS Code, **Run Task** offers decoder, CSR package, and RVFI monitor
generation, all or
individual directed tests (optionally with waves, or all on Questa), and a
separate task to run the randomized testbench.

The directed and randomized testbenches use their own delays, so Verilator
builds them with `--timing`, which needs a C++20 host compiler.
[`util\verilator_build.py`](util/verilator_build.py) builds every Verilator
model (also for riscv-tests and CoreMark) and prefers the
[xPack MinGW-w64 GCC](https://github.com/xpack-dev-tools/mingw-w64-gcc-xpack/releases)
unzipped under `%LOCALAPPDATA%\xPacks`; set `CXX` to use another compiler.
Every Python script calls `setup_tool_path()` from
[`util\tool_env.py`](util/tool_env.py) at startup. It puts, in this order,
Git's `usr\bin`, the xPack Windows build tools (GNU Make), xPack MinGW-w64 GCC,
Questa's bundled MinGW, xPack RISC-V GCC, SRecord and the local Verilator wheel
ahead of the existing `PATH`, so the scripts work from a plain shell. Git's `sh`
must come before the build tools' `sh`, or the generated makefiles fail. Run
`python util\tool_env.py` to list the directories it found.
Each testbench model and its log are kept in the ignored `dv\sim\verilator\<test>`
directory, and rebuilds are incremental.

With `-Waves`, the Verilator model is built with tracing and each test writes a
VCD (all signals, including internal RTL state) next to its log; open it in
[GTKWave](https://gtkwave.sourceforge.net/) or
[Surfer](https://surfer-project.org/). Traced models build into a separate
`-waves` directory so normal runs stay fast.

For waveform debugging, the handwritten RTL keeps intermediate decisions as
named signals where useful; for example, `riscv_exu_ctl` exposes `branch_taken`,
`counter_enabled`, and `csr_legal` before writeback and trap priority logic.
Shared helpers remain functions where the waveform is clearer at the call site.

In TAGE waveforms, `g_direction[0]` is the fetch lookup and `g_direction[1]`
is the retirement lookup. Each shows the indices, tags, table hits, provider,
and alternate selection. `lookup` holds the registered fetch result.

Questa runs use `vlog.exe` on
`PATH`, or search `C:\altera`; set `QUESTA_HOME` to select an installation
explicitly. They read `SALT_LICENSE_SERVER` from the process or user environment.
Questa output
and logs are saved in an ignored `dv\sim\questa-*` directory for each run.

Assertions catch only coding errors and protocol violations that are assumed
never to happen. `dv\asserts\riscv_assert.sv` is bound into `riscv_top` by
`tb`, `riscv_pipeline_tb` and `riscv_tests_tb`. It checks for unknown
clock, reset, fetch data and decode output. `dv\asserts\riscv_rvfimon_assert.sv`
is bound in `riscv_imc_tb` and flags RVFI ISA mismatches on retirements that
did not trap. Conditions the core handles with a trap or a RERI record never
stop simulation; these include bus errors, timeouts, bad terminations and
hardware-error traps.

Instead, `dv\tb\riscv_event_checker.sv` scoreboards those events. Each test
registers the traps, interrupts and RERI records it expects. At the end of the
test, `check` fails if an event was unexpected, did not match (cause, `mepc`,
`mtval`, RERI type and address), or never occurred. A watchdog reports a hang
if nothing retires or traps for `HANG_CYCLES` cycles. On any failure, the
event history is printed. `riscv_tests_tb` permits traps because the
riscv-tests programs trap on purpose.
From PowerShell at the repository root, the equivalent commands include:

```powershell
.\util\run-directed-tests.ps1 -Test all
.\util\run-directed-tests.ps1 -Test riscv_exu_muldiv_tb
.\util\run-directed-tests.ps1 -Test riscv_pipeline_tb -Waves
.\util\run-directed-tests.ps1 -Test randomized -Seed 1
.\util\run-directed-tests.ps1 -Test all -Simulator Questa
python .\util\generate_rvfi_monitor.py
```

### riscv-tests

`.\util\run-riscv-tests.ps1` builds the official
[riscv-tests](https://github.com/riscv-software-src/riscv-tests) `p`-environment
programs from `vendor\riscv-tests` and runs each one on `riscv_top` in
`dv\tb\riscv_tests_tb.sv`, which provides a shared 256 KiB memory and ends on a
`tohost` write. By default it simulates with the Verilator model that
`util\run-coremark.py --build-simulator` builds (rebuilt automatically when RTL
changes), so no Questa license is needed; pass `-Simulator Questa` to use Questa
instead. With `-Waves`, a separately built traced model writes
`dv\sim\riscv-tests\build\<test>.vcd` for each test. It needs a RISC-V GCC (`riscv-none-elf-gcc` or
`riscv64-unknown-elf-gcc`) on `PATH`, in `RISCV_GCC`, passed with `-Gcc`, or
installed as an xPack under `%LOCALAPPDATA%\xPacks`.
Programs are linked at `RESET_PC`; a test whose entry is further aligned is
reached through a `JAL` the harness places at `RESET_PC`. Build output and logs
are in `dv\sim\riscv-tests`.

`powershell
.\util\run-riscv-tests.ps1 -Gcc C:\path\to\riscv-none-elf-gcc.exe
.\util\run-riscv-tests.ps1 -Suite rv32ua -Test lrsc
.\util\run-riscv-tests.ps1 -Suite rv32ui -Test add -Waves
.\util\run-riscv-tests.ps1 -Suite rv32uf,rv32ud
`

The default suites are `rv32ui`, `rv32um`, `rv32ua`, `rv32uc`, `rv32mi`, and
`rv32si`. The runner skips tests for hardware misaligned accesses, Sdtrig,
counter overflow extensions, and PMP. These are physical-environment tests;
the directed `riscv_sv32_tb` separately exercises S/U-mode instruction-line
fetches and loads, remapping with `SFENCE.VMA`, and delegated page faults.

The DE10-Nano regressions depend on its complete board system, peripherals,
firmware and toolchain; they are not standalone CPU tests for this core.

### CoreMark in the simulator

[`util\run-coremark.py`](util/run-coremark.py) builds unmodified
[EEMBC CoreMark](https://github.com/eembc/coremark) at the pinned revision
`96a71e474305e2ba177bcc5427a46f5429582bc8`. It runs the image directly from
the reset vector on `riscv_top` in Verilator, with one M-mode context, Sv32
inactive, and a shared 256 KiB zero-wait-state Wishbone memory. No firmware,
OS, board model, or Questa license is needed. `rdtime` advances once per
simulated core cycle; scores are not based on wall-clock time.

Use Python 3.10+, Git, GNU Make, a host GCC/MinGW C++ compiler, and bare-metal
RISC-V GCC with RV32 newlib (such as xPack RISC-V GCC). The host C++ compiler
is found as described under [Verification](#verification) (`CXX`, the xPack
MinGW-w64 GCC, `g++` on `PATH`, then Questa's bundled MinGW). Put the RISC-V
compiler on `PATH` or set
`RISCV_GCC`. The runner also adds the standard Windows xPack install paths
and Git for Windows' `sh.exe` to its `PATH` (see `util\tool_env.py`).

With Verilator on `PATH`, skip the install command. Otherwise on Windows:

```powershell
python -m pip install --target dv\sim\coremark\verilator-tool verilator==5.54.0
python util\run-coremark.py --build-simulator
python util\run-coremark.py
python util\run-coremark.py --mode validation
```

For native instruction-line fetch, add `--fetch-lines` to both the simulator
build and benchmark commands. The model and result files are separate from the
word-mode run. The ISA suite supports the same mode via
`.\util\run-riscv-tests.ps1 -FetchLines`.
Use `--alu-units 2` on both CoreMark commands to compare a two-ALU configuration;
the default remains one ALU lane.
Add `--store-buffer` to enable the store buffer over the test memory, and
`--no-ram-reads` to disable the separate pipelined RAM read window. Without
L1D this leaves loads on the serial path; with L1D, early loads automatically
use the cacheable window. Both flags select separate model directories, and
the ISA suite accepts `-StoreBuffer` and `-NoRamReads`.
`--l1-lines N` (ISA suite: `-L1Lines N`) caches the test memory in L1I/L1D
caches of N lines behind a line-memory model. With `--fetch-lines
--no-ram-reads`, 512 lines raised preliminary CoreMark/MHz from 1.063 to 1.417.

To reproduce the table's L1 and store-buffer row:

```powershell
python util\run-coremark.py --fetch-lines --no-ram-reads --store-buffer --l1-lines 512 --build-simulator
python util\run-coremark.py --fetch-lines --no-ram-reads --store-buffer --l1-lines 512 --iterations 3
python util\run-coremark.py --fetch-lines --no-ram-reads --store-buffer --l1-lines 512 --mode validation
```

Add `--profile` to see why decode had nothing to dispatch: the report splits
cycles by pipeline stage and by ordinary fetch, same-line branch
replay, cross-line predicted redirect, or recovery after a flush. The `ROB
empty` column counts only those cycles in which no older work remained.
In the three-iteration 512-line run, cross-line predicted redirects accounted
for 687,309 of 1,023,941 decode-empty cycles, while L1I misses and refills
accounted for only 3,210. Feeding the first word into the halfword buffer as
the line is installed cut timed cycles from 2,065,576 to 1,980,565 (4.1%) and
raised preliminary CoreMark/MHz from 1.452 to 1.515. A validated
1600-iteration run (1.06 billion cycles) also scores 1.515 CoreMark/MHz.

VS Code provides **Build: CPU simulator (Verilator)** and **CoreMark**
tasks for both performance and validation. Each smoke task runs one
iteration. Each full-run task runs 750 iterations with a 1.1-billion-cycle
budget and is estimated to take about 21 minutes. The first run fetches
CoreMark; `--source` can reuse a clean checkout at the pinned revision.
Images and logs are in `dv\sim\coremark`. Use `--iterations` and `--cycles`
to extend a run. Both seed sets must match reference CRCs, and a reportable
score requires at least 10 guest seconds (one billion cycles at the harness's
100 MHz). Smoke runs report preliminary values only.

### Core-only memory benchmarks

```powershell
python util\run-memory-bench.py
python util\run-memory-bench.py --reuse-simulator --workload render --line-delay 0
python util\run-memory-bench.py --drain pipelined --workload sv32-fit --workload sv32-mid --workload sv32 --dtlb-entries 8 --dtlb-entries 16 --dtlb-entries 32
```

The suite compares single-outstanding and pipelined store draining with 8 KiB
L1I/L1D, a four-entry store buffer, and a fixed backing-memory delay (eight
additional cycles by default). It measures a 64 KiB copy and shuffled table
lookups for Doom startup, strided column stores and a 64 KiB copy for rendering,
uncached timer loads mixed with cached loads and stores (`mmio`), unrolled word
stores over 4 KiB (`memset`),
and dependent loads across 24 Sv32 pages in supervisor mode for Linux. The
runner checks the results and reports cycles, retired instructions and accepted
data page-table walks between guest markers, excluding initialization and
result checking. The optional `sv32-fit` and `sv32-mid` workloads run the same
768 dependent loads across 6 and 12 pages, respectively. Compare TLB sizes on
the same workload: changing the number of pages also changes the data-cache
working set. Profiles and images are under `build\memory-bench`. These are
workload proxies, not a model of the DE10-Nano's DDR controller or display.
With `+profile`, the testbench also splits cycles where the ROB head is not done
by cause (store buffer full, serial LSU wait/start/bus, early loads, and so on).

With the default line delay, pipelined draining cut startup cycles from
461,963 to 429,212 (7.1%) and rendering cycles from 622,658 to 557,136 (10.5%).
The timed Sv32 pointer chase was unchanged at 32,045 cycles.
Starting serial accesses in the issue cycle and finishing reads on the
acknowledgement cut `mmio` from 114,747 to 106,559 cycles (7.1%, 2 cycles per
iteration); startup, render, memset and CoreMark were unchanged. `memset` runs at
45,475 cycles: the store buffer already drains one store per cycle on L1D hits,
so it is bound by the loop's taken-branch redirect.

With the same delay and pipelined draining, the DTLB sweep gives these
**cycles / data page walks** for the same 768 loads in each run:

| Sv32 working set | 8 entries | 16 entries | 32 entries (default) |
| --- | ---: | ---: | ---: |
| 6 pages | 20,124 / 6 | 20,124 / 6 | 20,124 / 6 |
| 12 pages | 33,325 / 768 | 20,221 / 12 | 20,221 / 12 |
| 24 pages | 32,045 / 768 | 32,045 / 768 | 20,389 / 24 |

These are proxy cycle counts, not Linux boot measurements. `DTLB_ENTRIES=8`
selects the smaller configuration. On the cached Cyclone V timing project,
Quartus synthesis went from 27,888 to 27,986 combinational ALUTs and from
25,600 to 26,802 registers, with unchanged block memory use. Pass
`--dtlb-entries 8` or `--dtlb-entries 32` to the Quartus runner to compare.

### Quartus timing on Cyclone V

The timing-only project fits `riscv_top` on the DE10-Nano's
`5CSEBA6U23I7`, with fitter seed 1 and a 150 MHz constraint by default.
The goal should stay above the achievable Fmax so the fitter keeps optimizing;
raise it if a design ever meets it. It is not the achieved Fmax.
The clock is on the board's `PIN_V11`; all other ports are virtual and board I/O paths are
excluded from TimeQuest. This keeps the core logic in the netlist without
requiring a board or peripherals. Compare the worst-corner core Fmax from
the same device, Quartus version, seed, and constraints across RTL revisions.

```powershell
python util\run-quartus-timing.py --elaborate
python util\run-quartus-timing.py --ref 2ba5a13eb905
python util\run-quartus-timing.py
python util\run-quartus-timing.py --ram-bytes 262144
python util\run-quartus-timing.py --ram-bytes 262144 --no-branch-prediction
python util\run-quartus-timing.py --ram-bytes 262144 --fetch-lines
python util\run-quartus-timing.py --fetch-lines --store-buffer --l1-lines 512
python util\run-quartus-timing.py --elaborate --fetch-lines --store-buffer --l1-lines 512 --no-bus-timeout
python util\run-quartus-timing.py --synth --goal-mhz 68 --fetch-lines --store-buffer --l1-lines 512 --no-bus-timeout --fpu
python util\run-quartus-timing.py --goal-mhz 100
```

Use `--elaborate` (or **Quartus: Elaborate core** in VS Code) for a quick
compile check during RTL iteration. **Quartus: Fit core and report timing**
fits the working tree; `--ref` fits the specified Git revision using the same
constraints. `--ram-bytes 262144` enables the original uncached CoreMark RAM window,
`--no-branch-prediction` gives the memory-queue-only comparison, and
`--fetch-lines` enables the native-line frontend. `--l1-lines 512` enables
8 KiB each of L1I and L1D over the 256 KiB CoreMark window, and `--store-buffer`
enables the default four-entry buffer over the same window. Reports
and logs under `build\quartus-timing` are separated by revision, frequency
goal, and configuration. The TimeQuest report (`core_timing.sta.rpt`)
lists the 20 worst setup paths per corner. Use Quartus Prime Standard or Lite
with Cyclone V device support; if it isn't detected automatically, put
`quartus_sh` on `PATH` or set `QUARTUS_ROOTDIR` to the Quartus directory.

Baseline: Quartus Prime Lite 25.1std.0 Build 1129. The Fitter used one
physical pin and 1,638 virtual pins; TimeQuest found no unconstrained clocks.

The TAGE fit's worst setup path was PRF readiness to the indirect target
cache's tag-bypass register (-9.282 ns at 150 MHz). Other limiting paths
ran from issue operands into that same bypass, PRF readiness to the IFU
buffer address, and the ROB head/retired PC into the TAGE counter tables.
Worst hold slack was +0.105 ns, from register read into a multiplier input.

The native-line fit used 19,644 ALMs and 13 M10Ks. The worst setup paths ran
from the inferred decode queue's RAM/write-through logic back into the IFU
halfword buffer (-10.735 ns at 150 MHz) and into the indirect-target cache's
read address and bypass. ROB head to the TAGE counter/usefulness tables
remained a limiting path class. Worst hold was +0.107 ns, from register
read into a multiplier input.

The timing-pass fit used 20,834 ALMs. Flushes and restarts reach fetch a
cycle after retirement, predictor lookups are registered from the next head
address, issue-queue entries keep source-ready bits, and writebacks no longer
wait on the flush decision. Fmax was 78.9-82.1 MHz over the last three fits of
near-identical RTL, so remaining path classes sit within placement noise
(-5.3 to -6.0 ns at 150 MHz): decode-queue head through the op one-hot check
into rename and issue, page-walker and LSU bus state into writeback, RAM-read
count into the PRF, and fetch buffer into the decode queue. Worst hold was
+0.120 ns.

The final line-fetch fit with speculative branches and the 256 KiB RAM window
used 21,041 ALMs, 1 M10K, and 3 DSP blocks. Worst-corner Fmax was 76.42 MHz,
with -6.419 ns setup slack at 150 MHz and +0.082 ns worst hold slack. All 20
reported worst setup paths ran from decode-queue head bits into the physical
register map, making decode-to-rename the timing bottleneck in that fit.

The L1 and store-buffer fit used 23,717 ALMs (including 1,238 containing
virtual pins), 28 M10Ks, and 3 DSP blocks. Worst-corner Fmax was 66.58 MHz,
with -8.353 ns setup slack at 150 MHz and +0.093 ns worst hold slack. The
worst setup path ran from the early-read request count into the ROB's
writeback record. The preceding row bypasses L1 and uses zero-wait-state
RAM directly, so the table does not measure a speedup on the DE10-Nano's
DDR path.

Removing the extra store-buffer response cycle reduced the DE10-Nano Doom
startup time to `R_InitTextures` from 28.93M to 28.58M core cycles (1.2%) in
headless RTL simulation with both L1s and the four-entry store buffer.
Cache-enabled CoreMark remained at about 1.45 per MHz. This measures startup,
not gameplay or board timing.

## Known gaps

- Sv32 supports 4 KiB and 4 MiB pages using an 8-entry instruction TLB, a
  configurable data TLB (`riscv_top.DTLB_ENTRIES`, default 32), and a shared
  page-table walker. `SFENCE.VMA` and `satp` writes flush
  both TLBs in full; there are no ASIDs. Svade faults on unset accessed/dirty
  bits rather than updating PTEs in hardware. The physical bus is limited to
  32 bits; PMP is not implemented.
- Misaligned loads and stores trap; firmware (for example OpenSBI) must emulate
  them.
- AMOs are not bus-locked, and there is no PLIC or debug/trigger support.
- Hardware error detection covers the bus, the LSU and multiply/divide response
  paths, and EXU issue consistency. There is no register-file or CSR parity/ECC, no double-trap
  detection (Smdbltrp), and RERI signals reach the hart only through
  `irq_external` (no AIA).
- Full architectural certification, formal proofs, and Linux boot have not
  been established. The pre-MMU core ran compiled firmware in the DE10-Nano
  SoC and met timing at 50 MHz on a Cyclone V (Quartus 25.1 Lite).

## Linux requirements

The upstream kernel build baseline is **RV32IMA_Zicsr_Zifencei** (or the RV64
equivalent). C is optional; floating point and vector support can be disabled.
This core now meets that instruction baseline.
See the upstream [RISC-V Makefile](https://github.com/torvalds/linux/blob/master/arch/riscv/Makefile).
Firmware must advertise the extensions present in the platform's devicetree.
For Sstc, it must also delegate the supervisor timer interrupt and enable STCE
and TM; for cache-block operations, advertise the 16-byte block size and
enable the appropriate environment CSR bits.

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
Neither Linux configuration has been booted on this core. The NOMMU M-mode
route mainly needs a platform (RAM, UART, devicetree) around the existing CLINT;
the MMU route additionally needs an SBI firmware and supervisor interrupt
delivery at the platform level.
