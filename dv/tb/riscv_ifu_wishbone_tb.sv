// Directed test for fetch backpressure, a halfword-aligned redirect, and fetch access faults.
`timescale 1ns / 1ps

module riscv_ifu_wishbone_tb;
   logic word_done, line_done, lookahead_done;

   riscv_ifu_wishbone_case #(.FETCH_LINES(0)) word_fetch (.done(word_done));
   riscv_ifu_wishbone_case #(.FETCH_LINES(1)) line_fetch (.done(line_done));
   riscv_ifu_lookahead_case lookahead_fetch (.done(lookahead_done));

   initial begin
      wait (word_done && line_done && lookahead_done);
      $display("riscv_ifu_wishbone_tb passed");
      $finish;
   end
endmodule

module riscv_ifu_lookahead_case (output bit done);
   logic clock = 0, reset = 1, flush = 0, br_invalidate = 0, ifu_vld;
   logic ifu_ready = 0;
   logic [31:0] flush_addr = 0;
   riscv_pkg::br_update_t br_update = '0;
   riscv_pkg::ifu_t ifu;
   wishbone_pkg::bus_req_t bus_req;
   wishbone_pkg::bus_rsp_t bus_rsp = '0;
   logic [127:0] bus_line_data;
   int requests, target_requests;

   riscv_ifu #(.FETCH_LINES(1), .LOOKAHEAD_BASE('h200), .LOOKAHEAD_BYTES('h100)) dut (
      .clock(clock), .reset(reset), .bus_pause(1'b0), .bus_rsp(bus_rsp),
      .bus_line_valid(bus_rsp.Ack), .bus_line_data(bus_line_data), .bus_req(bus_req),
      .bus_fault(), .ras_error(), .mmu('0), .tlb_flush(1'b0), .walk_req(),
      .walk_ready(1'b0), .walk_rsp('0), .ifu_ready(ifu_ready), .flush(flush),
      .flush_addr(flush_addr), .br_invalidate(br_invalidate), .br_update(br_update),
      .ifu_vld(ifu_vld), .ifu(ifu)
   );
   always #5 clock = ~clock;

   always @(posedge clock) begin
      bus_rsp.Ack <= !reset && bus_req.Cyc && bus_req.Stb;
      if (!reset && bus_req.Cyc && bus_req.Stb) begin
         requests <= requests + 1;
         if (bus_req.Adr[31:4] == 'h25) target_requests <= target_requests + 1;
         case (bus_req.Adr[31:4])
            'h20: bus_line_data <= {96'h000100010001000100010001, 32'h0560006f}; // jal x0,0x256
            // 0x256: c.li; 0x258: jal -> 0x25e; 0x25e: c.bnez.
            'h25: bus_line_data <= {32'he0090001, 32'h0060006f, 32'h42950001, 32'h00010001};
            default: bus_line_data <= {8{16'h0001}};
         endcase
      end
   end

   task automatic redirect(input logic [31:0] addr, input logic invalidate);
      flush_addr = addr;
      flush = 1;
      br_invalidate = invalidate;
      @(negedge clock);
      flush = 0;
      br_invalidate = 0;
      do @(negedge clock); while (!ifu_vld);
   endtask

   initial begin
      repeat (2) @(negedge clock);
      reset = 0;
      br_update.valid = 1;
      br_update.taken = 1;
      br_update.pc = 'h200;
      br_update.target = 'h256;
      @(negedge clock);
      br_update = '0;
      // Decode stays stalled. The trained target must nevertheless be fetched.
      repeat (16) @(negedge clock);
      if (target_requests != 1 || requests > 3 || !ifu_vld || ifu.addr != 'h200)
         $fatal(1, "BTB lookahead did not fetch a bounded target stream");
      ifu_ready = 1;
      @(negedge clock);
      ifu_ready = 0;
      if (target_requests != 1 || !ifu_vld || ifu.addr != 'h256 || ifu.data != 'h4295)
         $fatal(1, "predicted redirect bubbled or used the wrong halfword");
      ifu_ready = 1;
      @(negedge clock);
      if (!ifu_vld || ifu.addr != 'h258) $fatal(1, "missing jump after seeded target");
      @(negedge clock);
      if (ifu_vld) $fatal(1, "seeded conditional branch delivered with a stale lookup");
      @(negedge clock);
      ifu_ready = 0;
      if (!ifu_vld || ifu.addr != 'h25e || ifu.data != 'he009 || ifu.br.taken)
         $fatal(1, "seeded conditional branch did not use its own predictor lookup");
      redirect('h256, 0);
      if (target_requests != 1 || ifu.addr != 'h256 || ifu.data != 'h4295)
         $fatal(1, "buffered redirect target did not preserve its halfword offset");
      redirect('h256, 1);
      if (target_requests != 2 || ifu.addr != 'h256 || ifu.data != 'h4295)
         $fatal(1, "invalidation reused a buffered instruction line");
      done = 1;
   end

   initial begin
      #5000;
      if (!done) $fatal(1, "lookahead fetch test timeout");
   end
endmodule

module riscv_ifu_wishbone_case #(parameter bit FETCH_LINES = 0) (output bit done);
   logic clock = 0;
   logic reset = 1;
   logic ifu_ready = 1;
   logic flush = 0;
   logic [31:0] flush_addr = 0;
   wishbone_pkg::bus_rsp_t bus_rsp;
   logic bus_line_valid = 0;
   logic [127:0] bus_line_data;
   wishbone_pkg::bus_req_t bus_req;
   logic bus_fault, ifu_vld;
   riscv_pkg::ifu_t ifu;
   riscv_pkg::ras_error_t ras_error;
   // Translation is off (bare): the stage passes requests straight through.
   riscv_pkg::mmu_ctx_t mmu = '0;
   logic tlb_flush = 0, walk_ready = 0;
   riscv_pkg::walk_req_t walk_req;
   riscv_pkg::walk_rsp_t walk_rsp = '0;
   int requests = 0;
   // Fetch errors never consumed (flushed or discarded) are logged as UEDs.
   int ued_events = 0;
   logic [31:0] first_addr, second_addr;

   logic bus_pause = 1'b0;
   riscv_ifu #(.FETCH_LINES(FETCH_LINES)) dut (.br_update('0), .br_invalidate(1'b0), .*);
   always #5 clock = ~clock;

   // Discarded-fetch RAS checks
   always @(posedge clock) begin
      if (!reset && !done && ras_error.valid) begin
         if (ras_error.sev != riscv_pkg::RAS_UED || ras_error.c || ras_error.unit != riscv_pkg::RAS_UNIT_IFU_BUS
            || ras_error.ec != riscv_pkg::RAS_EC_PROTOCOL_IO || ras_error.addr[31:8] != 24'h4)
            $fatal(1, "unexpected fetch RERI event %p", ras_error);
         ued_events++;
      end
   end

   // Instruction memory and Wishbone response model
   function automatic logic [31:0] word_data(input logic [31:0] addr);
      // 0x202 and 0x3fe start "addi x5,x0,5" split across two words.
      case (addr)
         32'h200, 32'h3fc: return 32'h02930001;
         32'h204: return 32'h00010050;
         default: return 32'h00010001;
      endcase
   endfunction

   always @(posedge clock) begin
      bus_line_valid <= 0;
      if (reset) begin
         bus_rsp <= '0;
         requests <= 0;
      end else begin
         bus_rsp.Ack <= 0;
         bus_rsp.Err <= 0;
         if (bus_req.Cyc && bus_req.Stb && !bus_rsp.Stall) begin
            if (bus_req.We || bus_req.Sel != 4'b1111 || bus_req.Adr[1:0] != 0)
               $fatal(1, "invalid fetch request");
            if (requests == 0) first_addr <= bus_req.Adr;
            if (requests == 1) second_addr <= bus_req.Adr;
            requests <= requests + 1;
            bus_rsp.Data <= word_data(bus_req.Adr);
            if (FETCH_LINES && bus_req.Adr[31:8] != 24'h4) begin
               bus_line_valid <= 1;
               for (int w = 0; w < 4; w++)
                  bus_line_data[w*32+:32] <= word_data({bus_req.Adr[31:4], 4'b0} + 32'(4*w));
            end
            // The 0x400 page is unmapped and returns a bus error.
            bus_rsp.Ack <= bus_req.Adr[31:8] != 24'h4;
            bus_rsp.Err <= bus_req.Adr[31:8] == 24'h4;
         end
      end
   end

   initial begin
      #5000;
      if (!done) $fatal(1, "fetch test timeout (FETCH_LINES=%b)", FETCH_LINES);
   end

   initial begin
      bus_rsp = '0;
      repeat (2) @(negedge clock);
      reset = 0;
      // Redirect with the decoder stalled. Line mode may prefetch one more line;
      // word mode holds its first response until the decoder is ready.
      ifu_ready = 0;
      flush = 1;
      flush_addr = 32'h202;
      @(negedge clock);
      flush = 0;
      repeat (10) @(negedge clock);
      if (ifu_vld != FETCH_LINES || requests != (FETCH_LINES ? 2 : 1))
         $fatal(1, "fetch did not hold its buffered response (FETCH_LINES=%b)", FETCH_LINES);
      ifu_ready = 1;
      while (!ifu_vld) begin
         @(negedge clock);
         if (bus_fault) $fatal(1, "fetch fault");
      end
      if (ifu.addr !== 32'h202 || ifu.data !== 32'h00500293)
         $fatal(1, "incorrect unaligned instruction: %h at %h", ifu.data, ifu.addr);
      if (requests < 2 || first_addr !== 32'h200 || second_addr !== (FETCH_LINES ? 32'h210 : 32'h204))
         $fatal(1, "fetch did not use aligned Wishbone requests");
      ifu_ready = 0;
      repeat (3) begin
         @(negedge clock);
         if (!ifu_vld || ifu.addr !== 32'h202 || ifu.data !== 32'h00500293)
            $fatal(1, "fetch output changed while stalled");
      end
      ifu_ready = 1;
      @(negedge clock);
      if (!ifu_vld || ifu.addr !== 32'h206 || ifu.data !== 32'h00000001 || ifu.fault)
         $fatal(1, "incorrect instruction after cross-word fetch");

      // A 32-bit instruction whose upper halfword faults reports the second halfword.
      flush = 1;
      flush_addr = 32'h3fe;
      @(negedge clock);
      flush = 0;
      while (!ifu_vld) @(negedge clock);
      if (!ifu.fault || ifu.addr !== 32'h3fe || ifu.fault_addr !== 32'h400
         || ifu.fault_error.status != riscv_pkg::BUS_ERR)
         $fatal(1, "straddling fetch fault addr=%h fault_addr=%h", ifu.addr, ifu.fault_addr);
      if (!bus_fault) $fatal(1, "fetch fault diagnostic was not set");
      if (ued_events != 0) $fatal(1, "fetch error logged before it was discarded");

      // A fault on the first halfword reports the instruction address.
      flush = 1;
      flush_addr = 32'h402;
      @(negedge clock);
      flush = 0;
      while (!ifu_vld) @(negedge clock);
      if (!ifu.fault || ifu.addr !== 32'h402 || ifu.fault_addr !== 32'h402)
         $fatal(1, "fetch fault addr=%h fault_addr=%h", ifu.addr, ifu.fault_addr);

      // Fetch recovers after a redirect away from the faulting region.
      flush = 1;
      flush_addr = 32'h200;
      @(negedge clock);
      flush = 0;
      if (FETCH_LINES) begin
         while (!(dut.take_line && dut.rsp_ack)) @(negedge clock);
         @(negedge clock);
         if (!ifu_vld) $fatal(1, "first instruction not visible immediately after line install");
      end
      while (!ifu_vld) @(negedge clock);
      if (ifu.fault || ifu.addr !== 32'h200 || ifu.data !== 32'h00000001)
         $fatal(1, "fetch did not recover after a fault: %h at %h", ifu.data, ifu.addr);
      @(negedge clock);
      if (ued_events == 0) $fatal(1, "discarded fetch errors were not logged");

      if (FETCH_LINES) begin
         // With two older halfwords held, the new line must retain its first word.
         ifu_ready = 0;
         flush = 1;
         flush_addr = 32'h30c;
         @(negedge clock);
         flush = 0;
         while (!(dut.take_line && dut.rsp_ack && dut.rsp_addr == 32'h310)) @(negedge clock);
         @(negedge clock);
         ifu_ready = 1;
         for (logic [31:0] addr = 32'h30c; addr < 32'h314; addr += 2) begin
            if (!ifu_vld || ifu.addr !== addr || ifu.fault)
               $fatal(1, "lost buffered halfword at %h after stalled line install", addr);
            @(negedge clock);
         end
      end
      done = 1;
   end
endmodule
