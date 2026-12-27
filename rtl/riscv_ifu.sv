// Fetch and assemble instructions using a halfword FIFO and Wishbone. Bus errors are
// tagged on the affected halfwords and delivered in order as precise fetch faults.
// Fetch addresses are virtual: riscv_mmu_port translates them under Sv32, and its
// page faults are tagged the same way.
module riscv_ifu #(
   parameter int BUS_TIMEOUT = 1024,
   parameter bit PREDICT_BRANCHES = 1,
   parameter bit FETCH_LINES = 0
) (
   input logic clock,
   input logic reset,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   input logic bus_line_valid,
   input logic [127:0] bus_line_data,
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
   input logic br_invalidate,
   input riscv_pkg::br_update_t br_update,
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
   logic predict_redirect, fetch_redirect;
   logic bus_redirect, replay_line;
   logic prediction_held;
   logic [31:0] fetch_target, insn;
   riscv_pkg::br_prediction_t prediction, held_prediction;
   // Errors on prefetched halfwords flushed before decode were never consumed, so
   // they are logged as uncorrected deferred errors (UED) without a trap.
   riscv_pkg::ras_error_t driver_ras, flushed_ras, flushed_ras_next;
   integer consumed;
   logic response_line, line_valid, line_pending, line_skip;
   logic [127:0] response_line_data, line_data;
   logic [31:4] line_addr;
   logic [2:0] line_word;
   logic feed_valid, feed_skip, feed_fault, feed_page_fault, feed_accept, take_line;
   logic [31:0] feed_addr, feed_data;
   riscv_pkg::bus_error_t feed_error;

   assign req_vld = !reset;
   assign compressed = buffer_data[0][1:0] != 2'b11;
   assign insn = compressed ? {16'b0, buffer_data[0]} : {buffer_data[1], buffer_data[0]};
   assign predict_redirect =
        ifu_vld
      & ifu_ready
      & ifu.br.taken
      & (ifu.br.target != ifu.addr + (compressed ? 32'd2 : 32'd4));
   assign fetch_redirect = flush || predict_redirect;
   assign fetch_target = flush ? flush_addr : ifu.br.target;
   // A predicted target within the retained line only rewinds the local
   // stream; the outstanding request for the following line can stay live.
   assign replay_line = FETCH_LINES && predict_redirect && line_valid && fetch_target[31:4] == line_addr;
   assign bus_redirect = flush || (predict_redirect && !replay_line);
   assign consumed = ifu_vld && ifu_ready ? (compressed || buffer_fault[0] ? 1 : 2) : 0;

   assign line_pending = FETCH_LINES && line_valid && !line_word[2];
   assign take_line = FETCH_LINES && rsp_vld && response_line && !rsp_err && !rsp_page_fault;
   assign feed_valid = line_pending || (rsp_vld && !take_line);
   assign feed_skip = line_pending ? line_skip : skip_first_half;
   assign feed_addr = line_pending ? {line_addr, line_word[1:0], 2'b00} : rsp_addr;
   assign feed_data = line_pending ? line_data[line_word[1:0]*32+:32] : rsp_data;
   assign feed_fault = !line_pending && (rsp_err || rsp_page_fault);
   assign feed_page_fault = !line_pending && rsp_page_fault;
   assign feed_error = line_pending ? '0 : rsp_error;

   generate
      if (PREDICT_BRANCHES) begin : g_br
         riscv_br_tage predictor (
            .clock(clock), .reset(reset), .invalidate(br_invalidate),
            .pc(buffer_addr[0]), .insn(insn), .update(br_update), .prediction(prediction)
         );
      end else begin : g_no_br
         assign prediction = '0;
      end
   endgenerate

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
      .flush(bus_redirect),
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
      ifu = '0;
      ifu_vld = !flush && count != 0 && (buffer_fault[0] || compressed || count >= 2);
      ifu.addr = buffer_addr[0];
      ifu.data = insn;
      // A faulting first halfword cannot be decoded, so report it alone.
      if (buffer_fault[0] || (!compressed && buffer_fault[1])) begin
         logic fault_half;
         fault_half = !buffer_fault[0];
         ifu.data = '0;
         ifu.fault = 1'b1;
         ifu.fault_page = buffer_page_fault[fault_half];
         ifu.fault_error = buffer_error[fault_half];
         ifu.fault_addr = buffer_addr[fault_half];
      end else if (ifu_vld) ifu.br = prediction_held ? held_prediction : prediction;
   end

   always_comb begin
      buffer_data_next = buffer_data;
      buffer_addr_next = buffer_addr;
      buffer_fault_next = buffer_fault;
      buffer_page_fault_next = buffer_page_fault;
      buffer_error_next = buffer_error;
      count_next = count;
      feed_accept = 1'b0;
      if (!fetch_redirect) begin
         if (consumed != 0) begin
            // Pop the consumed halfwords and shift the remainder to the front.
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

         if (feed_valid && (FETCH_LINES || ifu_ready) && count_next + (feed_skip ? 1 : 2) <= 3) begin
            feed_accept = 1'b1;
            if (!feed_skip) begin
               buffer_data_next[count_next] = feed_data[15:0];
               buffer_addr_next[count_next] = feed_addr;
               buffer_fault_next[count_next] = feed_fault;
               buffer_page_fault_next[count_next] = feed_page_fault;
               buffer_error_next[count_next] = feed_error;
               count_next = count_next + 1'b1;
            end
            buffer_data_next[count_next] = feed_data[31:16];
            buffer_addr_next[count_next] = feed_addr + 32'd2;
            buffer_fault_next[count_next] = feed_fault;
            buffer_page_fault_next[count_next] = feed_page_fault;
            buffer_error_next[count_next] = feed_error;
            count_next = count_next + 1'b1;
         end
      end

      flushed_ras_next = '0;
      if (fetch_redirect) begin
         count_next = '0;
         for (int i = 2; i >= 0; i--) begin
            if (i < count && i >= consumed && buffer_fault[i]) begin
               flushed_ras_next = riscv_pkg::bus_ras(buffer_error[i], riscv_pkg::RAS_UNIT_IFU_BUS,
                  1'b0, 1'b0, buffer_addr[i]);
            end
         end
      end
      ras_error = riscv_pkg::ras_merge(driver_ras, flushed_ras);
   end

   assign rsp_ack = !fetch_redirect && !line_pending && (take_line || feed_accept);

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
         prediction_held <= 1'b0;
         response_line <= 1'b0;
         line_valid <= 1'b0;
         line_word <= '0;
         line_skip <= 1'b0;
      end else begin
         if (!ifu_vld || ifu_ready) prediction_held <= 1'b0;
         else if (!prediction_held) begin
            prediction_held <= 1'b1;
            held_prediction <= prediction;
         end
         if (req_ack) pc <= pc + 32'd4;
         // The line sideband belongs to the same bus termination as Data.
         if (req_ack) response_line <= 1'b0;
         if (FETCH_LINES && bus_req.Cyc && bus_rsp.Ack) begin
            response_line <= bus_line_valid;
            response_line_data <= bus_line_data;
         end
         // Fetch restarts at the aligned word; an odd-halfword target drops its low half.
         if (bus_redirect) begin
            pc <= {fetch_target[31:2], 2'b00};
            skip_first_half <= fetch_target[1];
            line_valid <= 1'b0;
         end else if (rsp_vld && rsp_ack) begin
            skip_first_half <= 1'b0;
            if (take_line) begin
               pc <= {rsp_addr[31:4], 4'b0} + 32'd16;
               line_addr <= rsp_addr[31:4];
               line_data <= response_line_data;
               line_valid <= 1'b1;
               line_word <= {1'b0, rsp_addr[3:2]};
               line_skip <= skip_first_half;
            end else line_valid <= 1'b0;
         end
         if (replay_line) begin
            line_word <= {1'b0, fetch_target[3:2]};
            line_skip <= fetch_target[1];
         end else if (line_pending && feed_accept) begin
            line_word <= line_word + 1'b1;
            line_skip <= 1'b0;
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
