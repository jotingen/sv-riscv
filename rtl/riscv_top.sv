// Top-level core connecting the pipeline, register file, and Wishbone ports.
// BUS_TIMEOUT: cycles a Wishbone cycle may wait for Ack/Err/Rty before it is
// aborted with an access fault (0 disables; max 4096).
// Fetch and data accesses are translated by Sv32 TLBs (riscv_mmu_port) that share
// one page-table walker (riscv_ptw); PTE reads use the data bus.
module riscv_top #(
   parameter int BUS_TIMEOUT = 1024,
   // Optional side-effect-free physical RAM window with pipelined Wishbone reads.
   parameter logic [31:0] RAM_BASE = 0, RAM_BYTES = 0,
   // Optional side-effect-free physical window whose plain stores complete into a
   // post-commit store buffer (STORE_BUFFER_DEPTH entries, at least 2).
   parameter logic [31:0] STORE_BUFFER_BASE = 0, STORE_BUFFER_BYTES = 0,
   parameter int STORE_BUFFER_DEPTH = 4,
   parameter bit PREDICT_BRANCHES = 1,
   parameter bit FETCH_LINES = 0,
   parameter int ALU_UNITS = 1
) (
   input logic clock,
   input logic reset,
   input wishbone_pkg::bus_rsp_t bus_inst_rsp,
   input logic bus_inst_line_valid,
   input logic [127:0] bus_inst_line_data,
   output wishbone_pkg::bus_req_t bus_inst_req,
   input wishbone_pkg::bus_rsp_t bus_data_rsp,
   output wishbone_pkg::bus_req_t bus_data_req,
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
   logic br_invalidate;
   riscv_pkg::br_update_t br_update;
   riscv_pkg::ras_error_t ifu_ras, exu_ras, ptw_ras;

   // Error aggregation
   // One RERI event per cycle; the most severe wins and a dropped one sets lost.
   assign ras_error = riscv_pkg::ras_merge(riscv_pkg::ras_merge(exu_ras, ifu_ras), ptw_ras);
   assign bus_data_fault = lsu_bus_fault || ptw_bus_fault;

   // Address translation and frontend invalidation
   assign br_invalidate =
        tlb_flush
      | (  retire
         & (rvfi[0].insn[14:12] == 3'b001)
         & (rvfi[0].insn[6:0] == 7'h0f)
        );

   // Translation contexts. Fetch translates in S and U; data accesses use MPP as
   // their privilege when mstatus.MPRV is set in M-mode. Any satp write flushes the
   // TLBs, as does SFENCE.VMA (always a full flush: ASIDs are not implemented).
   assign data_priv = csr.mstatus.MPRV && priv == riscv_pkg::PRIV_M ? csr.mstatus.MPP : priv;
   assign ifu_mmu.translate = csr.satp.MODE && priv != riscv_pkg::PRIV_M;
   assign ifu_mmu.user = priv == riscv_pkg::PRIV_U;
   assign ifu_mmu.sum = csr.mstatus.SUM;
   assign ifu_mmu.mxr = csr.mstatus.MXR;
   assign ifu_mmu.root_ppn = csr.satp.PPN;
   assign lsu_mmu.translate = csr.satp.MODE && data_priv != riscv_pkg::PRIV_M;
   assign lsu_mmu.user = data_priv == riscv_pkg::PRIV_U;
   assign lsu_mmu.sum = ifu_mmu.sum;
   assign lsu_mmu.mxr = ifu_mmu.mxr;
   assign lsu_mmu.root_ppn = ifu_mmu.root_ppn;
   assign tlb_flush = sfence || (csr_write_en && csr_write_addr == riscv_csr_pkg::CSR_ADDR_SATP);

   // ---------------------------
   // Privilege and pipeline units
   // ---------------------------
   riscv_csr riscv_csr (
      .clock(clock),
      .reset(reset),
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
      .BUS_TIMEOUT(BUS_TIMEOUT), .PREDICT_BRANCHES(PREDICT_BRANCHES), .FETCH_LINES(FETCH_LINES)
   ) riscv_ifu (
      .clock(clock),
      .reset(reset),
      .bus_rsp(bus_inst_rsp),
      .bus_line_valid(bus_inst_line_valid), .bus_line_data(bus_inst_line_data),
      .bus_req(bus_inst_req),
      .bus_fault(bus_inst_fault),
      .ras_error(ifu_ras),
      .mmu(ifu_mmu),
      .tlb_flush(tlb_flush),
      .walk_req(ifu_walk_req),
      .walk_ready(ifu_walk_ready),
      .walk_rsp(ifu_walk_rsp),
      .ifu_ready(ifu_ready),
      .flush(flush),
      .flush_addr(flush_addr),
      .br_update(br_update), .br_invalidate(br_invalidate),
      .ifu_vld(ifu_vld),
      .ifu(ifu)
   );
   riscv_idu #(.QUEUE_DEPTH(FETCH_LINES ? 4 : 1)) riscv_idu (
      .clock(clock),
      .reset(reset),
      .idu_ready(idu_ready),
      .ifu_ready(ifu_ready),
      .flush(flush),
      .flush_seq(flush_seq),
      .ifu_vld(ifu_vld),
      .ifu(ifu),
      .idu_vld(idu_vld),
      .idu(idu)
   );
   riscv_exu #(
      .BUS_TIMEOUT(BUS_TIMEOUT), .RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES),
      .STORE_BUFFER_BASE(STORE_BUFFER_BASE), .STORE_BUFFER_BYTES(STORE_BUFFER_BYTES),
      .STORE_BUFFER_DEPTH(STORE_BUFFER_DEPTH), .SPECULATE_ALU(FETCH_LINES), .ALU_UNITS(ALU_UNITS)
   ) riscv_exu (
      .clock(clock),
      .reset(reset),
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
      .br_update(br_update),
      .rvfi_valid(rvfi_valid),
      .rvfi(rvfi)
   );
   // Shared data bus and page-table walker
   riscv_ptw #(
      .BUS_TIMEOUT(BUS_TIMEOUT)
   ) riscv_ptw (
      .clock(clock),
      .reset(reset),
      .ifu_walk_req(ifu_walk_req),
      .ifu_walk_ready(ifu_walk_ready),
      .ifu_walk_rsp(ifu_walk_rsp),
      .lsu_walk_req(lsu_walk_req),
      .lsu_walk_ready(lsu_walk_ready),
      .lsu_walk_rsp(lsu_walk_rsp),
      .lsu_bus_req(lsu_bus_req),
      .lsu_bus_rsp(lsu_bus_rsp),
      .bus_req(bus_data_req),
      .bus_rsp(bus_data_rsp),
      .bus_fault(ptw_bus_fault),
      .ras_error(ptw_ras)
   );
endmodule : riscv_top
