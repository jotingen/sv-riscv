// Reorder buffer, renaming, and out-of-order ALU issue: an ALU op that depends on a long
// divide waits in the issue queue while a younger independent one executes, a slow
// load fills the ROB with younger completed ALU ops (backpressure, wraparound, and 16
// in-flight renamings of x4), retirement stays in program order, and a faulting load
// squashes the younger divide and its queued dependent ALU op. The late divide result
// must not reach the physical registers the trap handler reallocates.
`timescale 1ns / 1ps
module riscv_rob_tb;
   localparam int ADDS = 24;
   localparam logic [31:0] ADDS_END = 'h218 + 4 * ADDS;
   localparam logic [31:0] SQUASHED_DIV = ADDS_END + 8;
   localparam logic [31:0] SQUASHED_ADD = ADDS_END + 12;
   logic clock = 0;
   logic reset = 1;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   logic bus_inst_fault, bus_data_fault;
   logic unsupported_instruction;
   logic irq_software = 0;
   logic irq_timer = 0;
   logic irq_external = 0;
   logic irq_supervisor_external = 0;
   logic [63:0] mtime = '0;
   riscv_pkg::ras_error_t ras_error;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;
   integer retired = 0;
   integer data_delay = 0;
   integer data_requests = 0;
   integer max_count = 0;
   logic squashed_seen = 0;
   logic late_md_seen = 0;
   logic x9_executed = 0;
   logic add_queued = 0;
   logic flushed = 0;
   integer in_flight;

   riscv_top dut (.bus_inst_line_valid(1'b0), .bus_inst_line_data('0), .line_inst_req(), .line_inst_rsp('0), .line_data_req(), .line_data_rsp('0),
      .cache_flush_start(1'b0), .cache_flush_done(), .cache_clean_start(1'b0),
      .cache_clean_first('0), .cache_clean_last('0), .cache_clean_done(), .l1_events(), .*);
   bind riscv_top riscv_assert riscv_assert_inst (.*);
   riscv_event_checker events (
      .clock(clock), .reset(reset), .trap(dut.trap), .ras_error(ras_error),
      .retire_valid(rvfi_valid[0]), .retire_pc(rvfi[0].pc_rdata)
   );
   always #5 clock = ~clock;

   // Reorder-buffer test program
   function automatic logic [31:0] instruction(input logic [31:0] addr);
      if (addr >= 'h218 && addr < ADDS_END) return 32'h00120213;  // addi x4,x4,1
      case (addr)
         32'h000: instruction = 32'h00100413;   // trap handler: addi x8,x0,1
         32'h004: instruction = 32'h00200513;   // addi x10,x0,2
         32'h008: instruction = 32'h00300593;   // addi x11,x0,3
         32'h00c: instruction = 32'h00400613;   // addi x12,x0,4
         32'h010: instruction = 32'h00508013;   // addi x0,x1,5
         32'h040: instruction = 32'h00a406b3;   // add x13,x8,x10
         32'h044: instruction = 32'h00b686b3;   // add x13,x13,x11
         32'h048: instruction = 32'h00c686b3;   // add x13,x13,x12
         32'h200: instruction = 32'h06400093;   // addi x1,x0,100
         32'h204: instruction = 32'h00700113;   // addi x2,x0,7
         32'h208: instruction = 32'h0220c1b3;   // div x3,x1,x2
         32'h20c: instruction = 32'h00118713;   // addi x14,x3,1 (waits for the divide)
         32'h210: instruction = 32'h00100493;   // addi x9,x0,1 (executes first)
         32'h214: instruction = 32'h00002303;   // lw x6,0(x0) (slow)
         ADDS_END: instruction = 32'h004302b3;  // add x5,x6,x4
         ADDS_END + 4: instruction = 32'h00402303;  // lw x6,4(x0) (bus error)
         SQUASHED_DIV: instruction = 32'h0220c3b3;  // div x7,x1,x2 (squashed)
         SQUASHED_ADD: instruction = 32'h00138793;  // addi x15,x7,1 (squashed)
         default: instruction = 32'h00000013;
      endcase
   endfunction

   // Bus model, retirement, and rename accounting
   always_ff @(posedge clock) begin
      if (reset) begin
         bus_inst_rsp <= '0;
         bus_data_rsp <= '0;
         data_delay <= 0;
         data_requests <= 0;
      end else begin
         bus_inst_rsp.Ack <= 1'b0;
         bus_data_rsp.Ack <= 1'b0;
         bus_data_rsp.Err <= 1'b0;
         if (bus_inst_req.Cyc && bus_inst_req.Stb) begin
            bus_inst_rsp.Data <= instruction(bus_inst_req.Adr);
            bus_inst_rsp.Ack <= 1'b1;
         end
         if (dut.riscv_exu.count > max_count) max_count <= dut.riscv_exu.count;
         if (dut.riscv_exu.md_done && !dut.riscv_exu.md_valid) late_md_seen <= 1;
         if (dut.riscv_exu.wb[dut.riscv_exu.WB_ALU].valid && dut.riscv_exu.wb[dut.riscv_exu.WB_ALU].rvfi.pc_rdata == 'h210) x9_executed <= 1;
         if (dut.riscv_exu.wb[dut.riscv_exu.WB_ALU].valid && dut.riscv_exu.wb[dut.riscv_exu.WB_ALU].rvfi.pc_rdata == 'h20c && !x9_executed)
            $fatal(1, "the independent ALU op did not execute ahead of the dependent one");
         if (dut.riscv_exu.wb[dut.riscv_exu.WB_ALU].valid && dut.riscv_exu.wb[dut.riscv_exu.WB_ALU].rvfi.pc_rdata == SQUASHED_ADD)
            $fatal(1, "squashed ALU op executed");
         if (dut.riscv_exu.dispatch && dut.riscv_exu.renamed.idu.addr == SQUASHED_ADD)
            add_queued <= 1;
         if (flushed && (dut.riscv_exu.issue_stage.iq_valid != 0 || dut.riscv_exu.ordered_pending
                        || dut.riscv_exu.read_valid != 0 || dut.riscv_exu.exec_valid != 0))
            $fatal(1, "execution pipeline did not clear after flush");
         flushed <= dut.riscv_exu.flush;
         // Every physical register is x0, committed, renamed by a ROB entry, or free.
         in_flight = 0;
         for (int k = 0; k < dut.riscv_exu.count; k++)
            in_flight += 32'(dut.riscv_exu.rob_alloc[4'(dut.riscv_exu.head + k)]);
         if ($countones(dut.riscv_exu.rename_stage.free) != dut.riscv_exu.PHYS_REGS - 32 - in_flight)
            $fatal(1, "free list leak: %0d free, %0d renamed",
                   $countones(dut.riscv_exu.rename_stage.free), in_flight);
         if (dut.riscv_exu.prf[0] != 0 || dut.riscv_exu.rename_stage.free[0])
            $fatal(1, "x0 physical register");
         if (bus_data_req.Cyc && bus_data_req.Stb && data_delay == 0) begin
            data_requests <= data_requests + 1;
            data_delay <= 1;
         end
         // Leave time to launch the younger divide and queue its dependent ALU op.
         if (data_delay > 0 && data_delay < (data_requests == 1 ? 100 : 10)) begin
            data_delay <= data_delay + 1;
            if (data_requests == 2 && dut.riscv_exu.count > 1) squashed_seen <= 1;
         end else if (data_delay != 0) begin
            bus_data_rsp.Data <= 32'd10;
            bus_data_rsp.Ack <= data_requests == 1;
            bus_data_rsp.Err <= data_requests == 2;
            data_delay <= 0;
         end
         if (rvfi_valid[0]) begin
            if (rvfi[0].order != retired) $fatal(1, "retirement order mismatch");
            if (retired == 2) begin
               if (rvfi[0].rd_addr != 3 || rvfi[0].rd_wdata != 14) $fatal(1, "divide");
               if (max_count < 2) $fatal(1, "nothing completed behind the divide");
            end else if (retired == 3) begin
               if (rvfi[0].rd_addr != 14 || rvfi[0].rd_wdata != 15) $fatal(1, "dependency on the divide");
               if (!x9_executed) $fatal(1, "x9 did not execute out of order");
            end else if (retired == 4) begin
               if (rvfi[0].rd_addr != 9 || rvfi[0].rd_wdata != 1) $fatal(1, "x9");
            end else if (retired == 5) begin
               if (rvfi[0].rd_addr != 6 || rvfi[0].rd_wdata != 10) $fatal(1, "slow load");
               if (max_count != dut.riscv_exu.ROB_DEPTH)
                  $fatal(1, "ROB did not fill behind the load (max %0d)", max_count);
            end else if (retired >= 6 && retired < 6 + ADDS) begin
               if (rvfi[0].rd_addr != 4 || rvfi[0].rd_wdata != retired - 5)
                  $fatal(1, "in-order ALU retirement %0d", retired);
            end else if (retired == 6 + ADDS) begin
               if (rvfi[0].rd_addr != 5 || rvfi[0].rd_wdata != 10 + ADDS)
                  $fatal(1, "dependency on the load");
            end else if (retired == 7 + ADDS) begin
               if (rvfi[0].pc_rdata != ADDS_END + 4 || !rvfi[0].trap || rvfi[0].rd_addr != 0)
                  $fatal(1, "load access fault");
               if (!squashed_seen) $fatal(1, "nothing dispatched behind the faulting load");
               if (!add_queued || !dut.riscv_exu.md_valid)
                  $fatal(1, "expected a queued ALU op and an outstanding divide at the flush");
            end else if (retired > 7 + ADDS) begin
               if (rvfi[0].pc_rdata == SQUASHED_DIV || rvfi[0].pc_rdata == SQUASHED_ADD)
                  $fatal(1, "squashed instruction retired");
               if (retired == 8 + ADDS && (rvfi[0].pc_rdata != 0 || rvfi[0].rd_addr != 8))
                  $fatal(1, "trap handler");
               if (rvfi[0].pc_rdata == 'h48) begin
                  if (rvfi[0].rd_addr != 13 || rvfi[0].rd_wdata != 10)
                     $fatal(1, "registers renamed after the flush were corrupted");
                  if (!late_md_seen) $fatal(1, "the squashed divide did not finish after the flush");
                  if (dut.riscv_exu.prf[dut.riscv_exu.rename_stage.cmap[7]] != 0)
                     $fatal(1, "squashed write reached x7");
                  events.check("riscv_rob_tb");
                  $display("riscv_rob_tb passed");
                  $finish;
               end
            end
            retired <= retired + 1;
         end
      end
   end

   // Reset and watchdog
   initial begin
      riscv_pkg::ras_error_t bus_error;
      bus_error = '0;
      bus_error.valid = 1;
      bus_error.sev = riscv_pkg::RAS_UEC;
      bus_error.c = 1;
      bus_error.ec = riscv_pkg::RAS_EC_PROTOCOL_IO;
      bus_error.tt = riscv_pkg::RAS_TT_READ;
      bus_error.ait = riscv_pkg::RAS_AIT_SPA;
      bus_error.addr = 4;
      bus_error.pc = ADDS_END + 4;
      bus_error.insn = 32'h00402303;
      bus_error.seq = 7 + ADDS;
      bus_error.unit = riscv_pkg::RAS_UNIT_LSU_BUS;
      bus_error.site = riscv_pkg::BUS_ERR;
      events.expect_ras(bus_error);
      events.expect_trap(5, ADDS_END + 4, 4);
      #20 reset = 0;
      #20000 events.hang("ROB timeout");
   end
endmodule
