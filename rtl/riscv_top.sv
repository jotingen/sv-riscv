// Top-level core connecting the pipeline, register file, and Wishbone ports.
// BUS_TIMEOUT: cycles a Wishbone cycle may wait for Ack/Err/Rty before it is
// aborted with an access fault (0 disables; max 4096).
// Fetch and data accesses are translated by Sv32 TLBs (riscv_mmu_port) that share
// one page-table walker (riscv_ptw); PTE reads use the data bus.
// Optional L1 caches (riscv_cache) serve physical addresses in the cacheable
// window and refill over the 128-bit line ports; other addresses use the
// Wishbone ports. With an L1D and no explicit RAM window, early (pipelined)
// loads use the cacheable window. Requests stall during L1 reset and
// maintenance walks; the bus watchdog does not count those cycles.
module riscv_top #(
   parameter int BUS_TIMEOUT = 1024,
   // Optional side-effect-free physical RAM window with pipelined Wishbone reads.
   parameter logic [31:0] RAM_BASE = 0, RAM_BYTES = 0,
   // Optional side-effect-free physical window whose plain stores complete into a
   // post-commit store buffer (STORE_BUFFER_DEPTH entries, at least 2).
   parameter logic [31:0] STORE_BUFFER_BASE = 0, STORE_BUFFER_BYTES = 0,
   parameter int STORE_BUFFER_DEPTH = 4,
   parameter bit PIPELINED_STORES = 1,
   // Optional side-effect-free cacheable window and L1 sizes in 16-byte lines
   // (0 disables that cache).
   parameter logic [31:0] CACHE_BASE = 0, CACHE_BYTES = 0,
   parameter int L1I_LINES = 0,
   parameter int L1D_LINES = 0,
   parameter bit PREDICT_BRANCHES = 1,
   parameter bit FETCH_LINES = 0,
   parameter int ALU_UNITS = 1,
   parameter int DTLB_ENTRIES = 32,
   parameter bit ZICBOZ = 1,
   // Enable only when the L1D line port reaches the platform's point of
   // coherence for noncoherent agents.
   parameter bit ZICBOM = 0
) (
   input logic clock,
   input logic reset,
   input wishbone_pkg::bus_rsp_t bus_inst_rsp,
   input logic bus_inst_line_valid,
   input logic [127:0] bus_inst_line_data,
   output wishbone_pkg::bus_req_t bus_inst_req,
   input wishbone_pkg::bus_rsp_t bus_data_rsp,
   output wishbone_pkg::bus_req_t bus_data_req,
   // L1 line ports and maintenance (unused while both L1s are disabled)
   output wishbone_pkg::dst_req_t line_inst_req,
   input wishbone_pkg::dst_rsp_t line_inst_rsp,
   output wishbone_pkg::dst_req_t line_data_req,
   input wishbone_pkg::dst_rsp_t line_data_rsp,
   input logic cache_flush_start,
   output logic cache_flush_done,
   input logic cache_clean_start,
   input logic [31:4] cache_clean_first, cache_clean_last,
   output logic cache_clean_done,
   output riscv_pkg::l1_events_t l1_events,
   output logic bus_inst_fault,
   output logic bus_data_fault,
   output logic unsupported_instruction,
   input logic irq_software,
   input logic irq_timer,
   input logic irq_external,
   // Supervisor external interrupt (sip.SEIP), e.g. a PLIC S-mode context.
   input logic irq_supervisor_external,
   input logic [63:0] mtime,
   output riscv_pkg::ras_error_t ras_error,
   output logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid,
   output riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi
);
   riscv_pkg::csr_t csr;
   riscv_pkg::trap_t trap;
   logic mret, sret, sfence, retire;
   logic [1:0] priv, data_priv;
   riscv_pkg::mmu_ctx_t ifu_mmu, lsu_mmu;
   logic ifu_translate, ifu_user;
   logic [21:0] ifu_root_ppn;
   logic tlb_flush;
   riscv_pkg::walk_req_t ifu_walk_req, lsu_walk_req;
   riscv_pkg::walk_rsp_t ifu_walk_rsp, lsu_walk_rsp;
   logic ifu_walk_ready, lsu_walk_ready;
   wishbone_pkg::bus_req_t lsu_bus_req;
   wishbone_pkg::bus_rsp_t lsu_bus_rsp;
   logic lsu_bus_fault, ptw_bus_fault;
   logic csr_write_en;
   logic [11:0] csr_write_addr;
   logic [31:0] csr_write_data;
   logic ifu_vld, ifu_ready, idu_vld, idu_ready;
   riscv_pkg::ifu_t ifu;
   riscv_pkg::idu_t idu;
   logic register_write_en;
   logic [4:0] register_write;
   logic [31:0] register_write_data;
   logic flush;
   logic [31:0] flush_addr;
   logic [63:0] flush_seq;
   logic frontend_flush;
   logic [31:0] frontend_flush_addr;
   logic [63:0] frontend_flush_seq;
   logic br_invalidate;
   riscv_pkg::br_update_t br_update;
   riscv_pkg::ras_error_t ifu_ras, exu_ras, ptw_ras;
   wishbone_pkg::bus_req_t core_inst_req, core_data_req;
   wishbone_pkg::bus_rsp_t core_inst_rsp, core_data_rsp;
   logic core_inst_line_valid, fence_i_retire, cache_busy;
   logic [127:0] core_inst_line_data;
   localparam bit EARLY_CACHE_READS = L1D_LINES != 0 && RAM_BYTES == 0;
   localparam bit CBO_WINDOW =
        L1D_LINES != 0 && CACHE_BYTES >= 16
      && CACHE_BASE[3:0] == 0 && CACHE_BYTES[3:0] == 0;
   localparam bit CACHE_STORE_PIPELINE =
        PIPELINED_STORES && BUS_TIMEOUT == 0 && L1D_LINES != 0
      && STORE_BUFFER_BASE >= CACHE_BASE
      && ({1'b0, STORE_BUFFER_BASE} + {1'b0, STORE_BUFFER_BYTES}
         <= {1'b0, CACHE_BASE} + {1'b0, CACHE_BYTES});
   localparam logic [31:0] EXU_RAM_BASE = EARLY_CACHE_READS ? CACHE_BASE : RAM_BASE;
   localparam logic [31:0] EXU_RAM_BYTES = EARLY_CACHE_READS ? CACHE_BYTES : RAM_BYTES;

   // Local reset register. It keeps the SoC's reset net off the core's deep
   // paths and lets the fitter duplicate it near its loads; reset takes effect
   // and releases one cycle after the input.
   (* maxfan = 256 *) logic core_reset;
   always_ff @(posedge clock) core_reset <= reset;

   // Error aggregation
   // One RERI event per cycle; the most severe wins and a dropped one sets lost.
   assign ras_error = riscv_pkg::ras_merge(riscv_pkg::ras_merge(exu_ras, ifu_ras), ptw_ras);
   assign bus_data_fault = lsu_bus_fault || ptw_bus_fault;

   // Address translation and frontend invalidation
   assign fence_i_retire =
        retire
      & (rvfi[0].insn[14:12] == 3'b001)
      & (rvfi[0].insn[6:0] == 7'h0f);
   assign br_invalidate =
        tlb_flush
      | fence_i_retire;

   // Translation contexts. Fetch translates in S and U; data accesses use MPP as
   // their privilege when mstatus.MPRV is set in M-mode. Any satp write flushes the
   // TLBs, as does SFENCE.VMA (always a full flush: ASIDs are not implemented).
   assign data_priv = csr.mstatus.MPRV && priv == riscv_pkg::PRIV_M ? csr.mstatus.MPP : priv;
   // Fetch's context is registered: priv and satp change only at retirements
   // that flush the frontend, and the IFU's restart cycle holds its bus requests,
   // so no fetch sees the one-cycle-old value. mstatus.SUM/MXR do not affect fetch.
   always_ff @(posedge clock) begin
      ifu_translate <= csr.satp.MODE && priv != riscv_pkg::PRIV_M;
      ifu_user <= priv == riscv_pkg::PRIV_U;
      ifu_root_ppn <= csr.satp.PPN;
   end
   assign ifu_mmu.translate = ifu_translate;
   assign ifu_mmu.user = ifu_user;
   assign ifu_mmu.root_ppn = ifu_root_ppn;
   assign ifu_mmu.sum = csr.mstatus.SUM;
   assign ifu_mmu.mxr = csr.mstatus.MXR;
   assign lsu_mmu.translate = csr.satp.MODE && data_priv != riscv_pkg::PRIV_M;
   assign lsu_mmu.user = data_priv == riscv_pkg::PRIV_U;
   assign lsu_mmu.sum = csr.mstatus.SUM;
   assign lsu_mmu.mxr = csr.mstatus.MXR;
   assign lsu_mmu.root_ppn = csr.satp.PPN;
   assign tlb_flush = sfence || (csr_write_en && csr_write_addr == riscv_csr_pkg::CSR_ADDR_SATP);

   // ---------------------------
   // Privilege and pipeline units
   // ---------------------------
   riscv_csr #(.ZICBOZ(ZICBOZ && CBO_WINDOW), .ZICBOM(ZICBOM && CBO_WINDOW)) riscv_csr (
      .clock(clock),
      .reset(core_reset),
      .trap(trap),
      .mret(mret),
      .sret(sret),
      .retire(retire),
      .csr_write_en(csr_write_en),
      .csr_write_addr(csr_write_addr),
      .csr_write_data(csr_write_data),
      .irq_software(irq_software),
      .irq_timer(irq_timer),
      .irq_external(irq_external),
      .mtime(mtime),
      .csr(csr),
      .priv(priv)
   );

   riscv_ifu #(
      .BUS_TIMEOUT(BUS_TIMEOUT), .PREDICT_BRANCHES(PREDICT_BRANCHES), .FETCH_LINES(FETCH_LINES),
      .LOOKAHEAD_BYTES(L1I_LINES != 0 ? CACHE_BYTES : 32'b0), .LOOKAHEAD_BASE(CACHE_BASE)
   ) riscv_ifu (
      .clock(clock),
      .reset(core_reset),
      .bus_pause(cache_busy),
      .bus_rsp(core_inst_rsp),
      .bus_line_valid(core_inst_line_valid), .bus_line_data(core_inst_line_data),
      .bus_req(core_inst_req),
      .bus_fault(bus_inst_fault),
      .ras_error(ifu_ras),
      .mmu(ifu_mmu),
      .tlb_flush(tlb_flush),
      .walk_req(ifu_walk_req),
      .walk_ready(ifu_walk_ready),
      .walk_rsp(ifu_walk_rsp),
      .ifu_ready(ifu_ready),
      .flush(frontend_flush),
      .flush_addr(frontend_flush_addr),
      .br_update(br_update), .br_invalidate(br_invalidate),
      .ifu_vld(ifu_vld),
      .ifu(ifu)
   );
   riscv_idu #(.QUEUE_DEPTH(FETCH_LINES ? 4 : 1)) riscv_idu (
      .clock(clock),
      .reset(core_reset),
      .idu_ready(idu_ready),
      .ifu_ready(ifu_ready),
      .flush(frontend_flush),
      .flush_seq(frontend_flush_seq),
      .ifu_vld(ifu_vld),
      .ifu(ifu),
      .idu_vld(idu_vld),
      .idu(idu)
   );
   riscv_exu #(
      .ZICBOZ(ZICBOZ && CBO_WINDOW), .ZICBOM(ZICBOM && CBO_WINDOW),
      .BUS_TIMEOUT(BUS_TIMEOUT), .DTLB_ENTRIES(DTLB_ENTRIES),
      .RAM_BASE(EXU_RAM_BASE), .RAM_BYTES(EXU_RAM_BYTES),
      .STORE_BUFFER_BASE(STORE_BUFFER_BASE), .STORE_BUFFER_BYTES(STORE_BUFFER_BYTES),
      .STORE_BUFFER_DEPTH(STORE_BUFFER_DEPTH), .PIPELINED_STORES(CACHE_STORE_PIPELINE),
      .SPECULATE_ALU(FETCH_LINES), .ALU_UNITS(ALU_UNITS)
   ) riscv_exu (
      .clock(clock),
      .reset(core_reset),
      .bus_pause(cache_busy),
      .bus_rsp(lsu_bus_rsp),
      .bus_req(lsu_bus_req),
      .bus_fault(lsu_bus_fault),
      .csr(csr),
      .priv(priv),
      .irq_supervisor_external(irq_supervisor_external),
      .lsu_mmu(lsu_mmu),
      .tlb_flush(tlb_flush),
      .lsu_walk_req(lsu_walk_req),
      .lsu_walk_ready(lsu_walk_ready),
      .lsu_walk_rsp(lsu_walk_rsp),
      .trap(trap),
      .ras_error(exu_ras),
      .mret(mret),
      .sret(sret),
      .sfence(sfence),
      .retire(retire),
      .csr_write_en(csr_write_en),
      .csr_write_addr(csr_write_addr),
      .csr_write_data(csr_write_data),
      .idu_vld(idu_vld),
      .idu_ready(idu_ready),
      .unsupported_instruction(unsupported_instruction),
      .idu(idu),
      .register_write_en(register_write_en),
      .register_write(register_write),
      .register_write_data(register_write_data),
      .flush(flush),
      .flush_addr(flush_addr),
      .flush_seq(flush_seq),
      .frontend_flush(frontend_flush),
      .frontend_flush_addr(frontend_flush_addr),
      .frontend_flush_seq(frontend_flush_seq),
      .br_update(br_update),
      .rvfi_valid(rvfi_valid),
      .rvfi(rvfi)
   );
   // Shared data bus and page-table walker
   riscv_ptw #(
      .BUS_TIMEOUT(BUS_TIMEOUT)
   ) riscv_ptw (
      .clock(clock),
      .reset(core_reset),
      .bus_pause(cache_busy),
      .ifu_walk_req(ifu_walk_req),
      .ifu_walk_ready(ifu_walk_ready),
      .ifu_walk_rsp(ifu_walk_rsp),
      .lsu_walk_req(lsu_walk_req),
      .lsu_walk_ready(lsu_walk_ready),
      .lsu_walk_rsp(lsu_walk_rsp),
      .lsu_bus_req(lsu_bus_req),
      .lsu_bus_rsp(lsu_bus_rsp),
      .bus_req(core_data_req),
      .bus_rsp(core_data_rsp),
      .bus_fault(ptw_bus_fault),
      .ras_error(ptw_ras)
   );

   // Optional L1 caches
   riscv_cache #(
      .CBO_ENABLED((ZICBOZ || ZICBOM) && CBO_WINDOW),
      .BASE(CACHE_BASE), .BYTES(CACHE_BYTES), .L1I_LINES(L1I_LINES), .L1D_LINES(L1D_LINES)
   ) riscv_cache (
      .clock(clock),
      .reset(core_reset),
      .fence_i(fence_i_retire),
      .inst_req(core_inst_req),
      .inst_rsp(core_inst_rsp),
      .inst_line_valid(core_inst_line_valid),
      .inst_line_data(core_inst_line_data),
      .data_req(core_data_req),
      .data_rsp(core_data_rsp),
      .bus_inst_req(bus_inst_req),
      .bus_inst_rsp(bus_inst_rsp),
      .bus_inst_line_valid(bus_inst_line_valid),
      .bus_inst_line_data(bus_inst_line_data),
      .bus_data_req(bus_data_req),
      .bus_data_rsp(bus_data_rsp),
      .line_inst_req(line_inst_req),
      .line_inst_rsp(line_inst_rsp),
      .line_data_req(line_data_req),
      .line_data_rsp(line_data_rsp),
      .flush_start(cache_flush_start),
      .flush_done(cache_flush_done),
      .clean_start(cache_clean_start),
      .clean_first(cache_clean_first),
      .clean_last(cache_clean_last),
      .clean_done(cache_clean_done),
      .events(l1_events),
      .busy(cache_busy)
   );
endmodule : riscv_top
