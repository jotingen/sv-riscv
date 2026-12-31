// Shared Sv32 page-table walker for the fetch and data TLBs, and the data-bus
// arbiter it needs. Walk requests are served one at a time, data side first. PTE
// reads use their own Wishbone driver and share the data bus with the LSU: a
// master keeps the bus while it holds Cyc, otherwise the LSU wins. The waiting
// master sees Stall and no terminations.
module riscv_ptw #(
   parameter int BUS_TIMEOUT = 1024
) (
   input logic clock,
   input logic reset,
   // Pauses the bus watchdog (cache maintenance walks may stall requests).
   input logic bus_pause,
   input riscv_pkg::walk_req_t ifu_walk_req,
   output logic ifu_walk_ready,
   output riscv_pkg::walk_rsp_t ifu_walk_rsp,
   input riscv_pkg::walk_req_t lsu_walk_req,
   output logic lsu_walk_ready,
   output riscv_pkg::walk_rsp_t lsu_walk_rsp,
   input wishbone_pkg::bus_req_t lsu_bus_req,
   output wishbone_pkg::bus_rsp_t lsu_bus_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output logic bus_fault,
   output riscv_pkg::ras_error_t ras_error
);
   riscv_pkg::walk_req_t walk_req;
   riscv_pkg::walk_rsp_t walk_rsp;
   logic walk_ready, owner_lsu;
   logic pte_req_valid, pte_req_ready, pte_rsp_valid, pte_rsp_error;
   logic [31:0] pte_addr, pte;
   riscv_pkg::bus_error_t pte_error;
   riscv_pkg::ras_error_t driver_ras, pte_ras;
   wishbone_pkg::bus_req_t ptw_bus_req;
   wishbone_pkg::bus_rsp_t ptw_bus_rsp;
   logic grant_ptw, grant_next, select_ptw;

   // Walk arbitration and response ownership
   assign walk_req = lsu_walk_req.valid ? lsu_walk_req : ifu_walk_req;
   assign lsu_walk_ready = walk_ready && lsu_walk_req.valid;
   assign ifu_walk_ready = walk_ready && !lsu_walk_req.valid && ifu_walk_req.valid;
   always_comb begin
      lsu_walk_rsp = walk_rsp;
      lsu_walk_rsp.valid = walk_rsp.valid && owner_lsu;
      ifu_walk_rsp = walk_rsp;
      ifu_walk_rsp.valid = walk_rsp.valid && !owner_lsu;
   end

   // Shared bus arbitration and RAS reporting. Ownership switches one cycle after
   // the owner releases Cyc, so the bus mux and LSU response gating depend only
   // on a register, not on the walker's request.
   assign bus_req = select_ptw ? ptw_bus_req : lsu_bus_req;
   assign ras_error = riscv_pkg::ras_merge(pte_ras, driver_ras);
   assign select_ptw = grant_ptw;
   always_comb begin
      if (grant_ptw ? ptw_bus_req.Cyc : lsu_bus_req.Cyc) grant_next = grant_ptw;
      else grant_next = !lsu_bus_req.Cyc && ptw_bus_req.Cyc;
      lsu_bus_rsp = bus_rsp;
      ptw_bus_rsp = bus_rsp;
      if (select_ptw) begin
         lsu_bus_rsp.Stall = 1'b1;
         lsu_bus_rsp.Ack = 1'b0;
         lsu_bus_rsp.Err = 1'b0;
         lsu_bus_rsp.Rty = 1'b0;
      end else begin
         ptw_bus_rsp.Stall = 1'b1;
         ptw_bus_rsp.Ack = 1'b0;
         ptw_bus_rsp.Err = 1'b0;
         ptw_bus_rsp.Rty = 1'b0;
      end
   end

   // Walker and PTE read interface
   riscv_sv32_walk walker (
      .clock(clock),
      .reset(reset),
      .req(walk_req),
      .req_ready(walk_ready),
      .pte_req_valid(pte_req_valid),
      .pte_req_ready(pte_req_ready),
      .pte_addr(pte_addr),
      .pte_rsp_valid(pte_rsp_valid),
      .pte_rsp_error(pte_rsp_error),
      .pte(pte),
      .rsp(walk_rsp)
   );

   riscv_wishbone_driver #(
      .TIMEOUT(BUS_TIMEOUT),
      .UNIT(riscv_pkg::RAS_UNIT_PTW_BUS)
   ) bus_driver (
      .clock(clock),
      .reset(reset),
      .bus_pause(bus_pause),
      .flush(1'b0),
      .req_vld(pte_req_valid),
      .req_rnw(1'b1),
      .req_addr(pte_addr),
      .req_data(32'b0),
      .req_sel(4'b1111),
      .req_ack(pte_req_ready),
      .rsp_vld(pte_rsp_valid),
      .rsp_live(),
      .rsp_err(pte_rsp_error),
      .rsp_error(pte_error),
      .rsp_addr(),
      .rsp_data(pte),
      .rsp_ack(1'b1),
      .idle(),
      .fault(bus_fault),
      .ras_error(driver_ras),
      .bus_req(ptw_bus_req),
      .bus_rsp(ptw_bus_rsp)
   );

   // Walk and bus ownership
   always_ff @(posedge clock) begin
      if (reset) begin
         owner_lsu <= 1'b0;
         grant_ptw <= 1'b0;
         pte_ras <= '0;
      end else begin
         if (walk_ready && walk_req.valid) owner_lsu <= lsu_walk_req.valid;
         grant_ptw <= grant_next;
         // A failed PTE read becomes an access fault. Data-side walks belong to the
         // current instruction (UEC); fetch walks may be speculative (UED).
         pte_ras <=
            riscv_pkg::bus_ras(pte_error, riscv_pkg::RAS_UNIT_PTW_BUS, owner_lsu, 1'b0,
               pte_addr);
         pte_ras.valid <= pte_rsp_valid && pte_rsp_error;
      end
   end
endmodule