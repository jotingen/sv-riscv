// Fetch and assemble instructions using a halfword FIFO and Wishbone. Bus errors are
// tagged on the affected halfwords and delivered in order as precise fetch faults.
// Fetch addresses are virtual: riscv_mmu_port translates them under Sv32, and its
// page faults are tagged the same way.
module riscv_ifu #(
   parameter int BUS_TIMEOUT = 1024
) (
   input logic clock,
   input logic reset,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   output logic bus_fault,
   output riscv_pkg::ras_error_t ras_error,
   input riscv_pkg::mmu_ctx_t mmu,
   input logic tlb_flush,
   output riscv_pkg::walk_req_t walk_req,
   input logic walk_ready,
   input riscv_pkg::walk_rsp_t walk_rsp,
   input logic ifu_ready,
   input logic flush,
   input logic [31:0] flush_addr,
   output logic ifu_vld,
   output riscv_pkg::ifu_t ifu
);
   logic [31:0] pc;
   // Set after a redirect to an odd halfword: the first beat's low half is skipped.
   logic skip_first_half;
   logic req_vld, req_ack, rsp_vld, rsp_err, rsp_page_fault, rsp_ack;
   riscv_pkg::bus_error_t rsp_error;
   logic [31:0] rsp_addr, rsp_data;
   // Three-entry halfword FIFO (entry 0 is oldest) with per-halfword address and
   // fault tag. Three entries hold the second half of a 32-bit instruction plus a
   // full new beat.
   logic [2:0][15:0] buffer_data, buffer_data_next;
   logic [2:0][31:0] buffer_addr, buffer_addr_next;
   logic [2:0] buffer_fault, buffer_fault_next;
   // Set with buffer_fault when the halfword's fault is a page fault.
   logic [2:0] buffer_page_fault, buffer_page_fault_next;
   riscv_pkg::bus_error_t [2:0] buffer_error, buffer_error_next;
   logic [1:0] count, count_next;
   logic   compressed;
   // Errors on prefetched halfwords flushed before decode were never consumed, so
   // they are logged as uncorrected deferred errors (UED) without a trap.
   riscv_pkg::ras_error_t driver_ras, flushed_ras, flushed_ras_next;
   integer consumed;

   assign req_vld = !reset;
   riscv_mmu_port #(
      .TIMEOUT(BUS_TIMEOUT),
      .UNIT(riscv_pkg::RAS_UNIT_IFU_BUS),
      .FETCH(1'b1)
   ) mmu_port (
      .clock(clock),
      .reset(reset),
      .mmu(mmu),
      .tlb_flush(tlb_flush),
      .req_vld(req_vld),
      .req_store(1'b0),
      .req_rnw(1'b1),
      .req_addr(pc),
      .req_data(32'b0),
      .req_sel(4'b1111),
      .flush(flush),
      .req_ack(req_ack),
      .rsp_vld(rsp_vld),
      .rsp_err(rsp_err),
      .rsp_page_fault(rsp_page_fault),
      .rsp_error(rsp_error),
      .rsp_addr(rsp_addr),
      .rsp_data(rsp_data),
      .rsp_ack(rsp_ack),
      .idle(),
      .fault(bus_fault),
      .ras_error(driver_ras),
      .walk_req(walk_req),
      .walk_ready(walk_ready),
      .walk_rsp(walk_rsp),
      .bus_req(bus_req),
      .bus_rsp(bus_rsp)
   );

   always_comb begin
      buffer_data_next = buffer_data;
      buffer_addr_next = buffer_addr;
      buffer_fault_next = buffer_fault;
      buffer_page_fault_next = buffer_page_fault;
      buffer_error_next = buffer_error;
      count_next = count;
      rsp_ack = 1'b0;
      ifu_vld = 1'b0;
      ifu = '0;
      compressed = buffer_data[0][1:0] != 2'b11;
      consumed = 0;

      if (!flush) begin
         // A faulting first halfword cannot be decoded, so report it alone.
         ifu_vld = count != 0 && (buffer_fault[0] || compressed || count >= 2);
         ifu.addr = buffer_addr[0];
         ifu.data = compressed ? {16'b0, buffer_data[0]} : {buffer_data[1], buffer_data[0]};
         if (buffer_fault[0]) begin
            ifu.data = '0;
            ifu.fault = 1'b1;
            ifu.fault_page = buffer_page_fault[0];
            ifu.fault_error = buffer_error[0];
            ifu.fault_addr = buffer_addr[0];
         end else if (!compressed && buffer_fault[1]) begin
            ifu.data = '0;
            ifu.fault = 1'b1;
            ifu.fault_page = buffer_page_fault[1];
            ifu.fault_error = buffer_error[1];
            ifu.fault_addr = buffer_addr[1];
         end
         if (ifu_vld && ifu_ready) begin
            // Pop the consumed halfwords and shift the remainder to the front.
            consumed = compressed || buffer_fault[0] ? 1 : 2;
            for (int i = 0; i < 3; i++) begin
               if (i + consumed < 3) begin
                  buffer_data_next[i] = buffer_data[i+consumed];
                  buffer_addr_next[i] = buffer_addr[i+consumed];
                  buffer_fault_next[i] = buffer_fault[i+consumed];
                  buffer_page_fault_next[i] = buffer_page_fault[i+consumed];
                  buffer_error_next[i] = buffer_error[i+consumed];
               end
            end
            count_next = count - consumed;
         end

         // Accept a fetched beat only if its halfwords fit after this cycle's pop;
         // otherwise the driver holds the response until space frees up.
         if (rsp_vld && ifu_ready && count_next + (skip_first_half ? 1 : 2) <= 3) begin
            rsp_ack = 1'b1;
            if (!skip_first_half) begin
               buffer_data_next[count_next] = rsp_data[15:0];
               buffer_addr_next[count_next] = rsp_addr;
               buffer_fault_next[count_next] = rsp_err || rsp_page_fault;
               buffer_page_fault_next[count_next] = rsp_page_fault;
               buffer_error_next[count_next] = rsp_error;
               count_next = count_next + 1'b1;
            end
            buffer_data_next[count_next] = rsp_data[31:16];
            buffer_addr_next[count_next] = rsp_addr + 32'd2;
            buffer_fault_next[count_next] = rsp_err || rsp_page_fault;
            buffer_page_fault_next[count_next] = rsp_page_fault;
            buffer_error_next[count_next] = rsp_error;
            count_next = count_next + 1'b1;
         end
      end

      flushed_ras_next = '0;
      if (flush) begin
         count_next = '0;
         for (int i = 2; i >= 0; i--) begin
            if (i < count && buffer_fault[i]) begin
               flushed_ras_next = riscv_pkg::bus_ras(buffer_error[i], riscv_pkg::RAS_UNIT_IFU_BUS,
                  1'b0, 1'b0, buffer_addr[i]);
            end
         end
      end
      ras_error = riscv_pkg::ras_merge(driver_ras, flushed_ras);
   end

   always_ff @(posedge clock) begin
      if (reset) begin
         pc <= riscv_pkg::RESET_PC;
         skip_first_half <= 1'b0;
         count <= '0;
         buffer_data <= '0;
         buffer_addr <= '0;
         buffer_fault <= '0;
         buffer_page_fault <= '0;
         buffer_error <= '0;
         flushed_ras <= '0;
      end else begin
         if (req_ack) pc <= pc + 32'd4;
         // Fetch restarts at the aligned word; an odd-halfword target drops its low half.
         if (flush) begin
            pc <= {flush_addr[31:2], 2'b00};
            skip_first_half <= flush_addr[1];
         end else if (rsp_vld && rsp_ack) begin
            skip_first_half <= 1'b0;
         end
         count <= count_next;
         buffer_data <= buffer_data_next;
         buffer_addr <= buffer_addr_next;
         buffer_fault <= buffer_fault_next;
         buffer_page_fault <= buffer_page_fault_next;
         buffer_error <= buffer_error_next;
         flushed_ras <= flushed_ras_next;
      end
   end
endmodule
