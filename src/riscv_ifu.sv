// Fetch and assemble instructions using a halfword FIFO and Wishbone. Bus errors are
// tagged on the affected halfwords and delivered in order as precise fetch faults.
module riscv_ifu (
   input logic clock,
   input logic reset,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   output logic bus_fault,
   input logic ifu_ready,
   input logic flush,
   input logic [31:0] flush_addr,
   output logic ifu_vld,
   output riscv_pkg::ifu_t ifu
);
   logic [31:0] pc;
   // Set after a redirect to an odd halfword: the first beat's low half is skipped.
   logic skip_first_half;
   logic req_vld, req_ack, rsp_vld, rsp_err, rsp_ack;
   logic [31:0] rsp_addr, rsp_data;
   // Three-entry halfword FIFO (entry 0 is oldest) with per-halfword address and
   // fault tag. Three entries hold the second half of a 32-bit instruction plus a
   // full new beat.
   logic [2:0][15:0] buffer_data, buffer_data_next;
   logic [2:0][31:0] buffer_addr, buffer_addr_next;
   logic [2:0] buffer_fault, buffer_fault_next;
   logic [1:0] count, count_next;
   logic   compressed;
   integer consumed;

   assign req_vld = !reset;
   riscv_wishbone_driver bus_driver (
      .clock(clock),
      .reset(reset),
      .req_vld(req_vld),
      .req_rnw(1'b1),
      .req_addr(pc),
      .req_data(32'b0),
      .req_sel(4'b1111),
      .flush(flush),
      .req_ack(req_ack),
      .rsp_vld(rsp_vld),
      .rsp_err(rsp_err),
      .rsp_addr(rsp_addr),
      .rsp_data(rsp_data),
      .rsp_ack(rsp_ack),
      .fault(bus_fault),
      .bus_req(bus_req),
      .bus_rsp(bus_rsp)
   );

   always_comb begin
      buffer_data_next = buffer_data;
      buffer_addr_next = buffer_addr;
      buffer_fault_next = buffer_fault;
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
            ifu.fault_addr = buffer_addr[0];
         end else if (!compressed && buffer_fault[1]) begin
            ifu.data = '0;
            ifu.fault = 1'b1;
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
               buffer_fault_next[count_next] = rsp_err;
               count_next = count_next + 1'b1;
            end
            buffer_data_next[count_next] = rsp_data[31:16];
            buffer_addr_next[count_next] = rsp_addr + 32'd2;
            buffer_fault_next[count_next] = rsp_err;
            count_next = count_next + 1'b1;
         end
      end

      if (flush) count_next = '0;
   end

   always_ff @(posedge clock) begin
      if (reset) begin
         pc <= riscv_pkg::RESET_PC;
         skip_first_half <= 1'b0;
         count <= '0;
         buffer_data <= '0;
         buffer_addr <= '0;
         buffer_fault <= '0;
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
      end
   end
endmodule
