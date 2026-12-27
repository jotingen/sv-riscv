// Reorder buffer: an independent ALU op completes behind a long divide, a slow load fills
// the ROB with younger completed ALU ops (backpressure and wraparound), retirement stays
// in program order, and a faulting load squashes the younger instruction behind it.
`timescale 1ns / 1ps
module riscv_rob_tb;
   localparam int ADDS = 24;
   localparam logic [31:0] ADDS_END = 'h214 + 4 * ADDS;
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

   riscv_top dut (.*);
   bind riscv_top riscv_assert riscv_assert_inst (.*);
   riscv_event_checker events (
      .clock(clock), .reset(reset), .trap(dut.trap), .ras_error(ras_error),
      .retire_valid(rvfi_valid[0]), .retire_pc(rvfi[0].pc_rdata)
   );
   always #5 clock = ~clock;

   function automatic logic [31:0] instruction(input logic [31:0] addr);
      if (addr >= 'h214 && addr < ADDS_END) return 32'h00120213;  // addi x4,x4,1
      case (addr)
         32'h000: instruction = 32'h00100413;   // trap handler: addi x8,x0,1
         32'h200: instruction = 32'h06400093;   // addi x1,x0,100
         32'h204: instruction = 32'h00700113;   // addi x2,x0,7
         32'h208: instruction = 32'h0220c1b3;   // div x3,x1,x2
         32'h20c: instruction = 32'h00100493;   // addi x9,x0,1 (completes before the divide)
         32'h210: instruction = 32'h00002303;   // lw x6,0(x0) (slow)
         ADDS_END: instruction = 32'h004302b3;  // add x5,x6,x4
         ADDS_END + 4: instruction = 32'h00402303;  // lw x6,4(x0) (bus error)
         ADDS_END + 8: instruction = 32'h00100393;  // addi x7,x0,1 (squashed)
         default: instruction = 32'h00000013;
      endcase
   endfunction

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
         if (bus_data_req.Cyc && bus_data_req.Stb && data_delay == 0) begin
            data_requests <= data_requests + 1;
            data_delay <= 1;
         end
         // The first load answers after 100 cycles; the second faults after 8.
         if (data_delay > 0 && data_delay < (data_requests == 1 ? 100 : 8)) begin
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
               if (rvfi[0].rd_addr != 9 || rvfi[0].rd_wdata != 1) $fatal(1, "x9");
            end else if (retired == 4) begin
               if (rvfi[0].rd_addr != 6 || rvfi[0].rd_wdata != 10) $fatal(1, "slow load");
               if (max_count != dut.riscv_exu.ROB_DEPTH)
                  $fatal(1, "ROB did not fill behind the load (max %0d)", max_count);
            end else if (retired >= 5 && retired < 5 + ADDS) begin
               if (rvfi[0].rd_addr != 4 || rvfi[0].rd_wdata != retired - 4)
                  $fatal(1, "in-order ALU retirement %0d", retired);
            end else if (retired == 5 + ADDS) begin
               if (rvfi[0].rd_addr != 5 || rvfi[0].rd_wdata != 10 + ADDS)
                  $fatal(1, "dependency on the load");
            end else if (retired == 6 + ADDS) begin
               if (rvfi[0].pc_rdata != ADDS_END + 4 || !rvfi[0].trap || rvfi[0].rd_addr != 0)
                  $fatal(1, "load access fault");
               if (!squashed_seen) $fatal(1, "nothing dispatched behind the faulting load");
            end else if (retired == 7 + ADDS) begin
               if (rvfi[0].pc_rdata != 0 || rvfi[0].rd_addr != 8)
                  $fatal(1, "younger instruction retired after the fault");
               if (dut.riscv_reg.registers[7] != 0) $fatal(1, "squashed write reached x7");
               events.check("riscv_rob_tb");
               $display("riscv_rob_tb passed");
               $finish;
            end
            retired <= retired + 1;
         end
      end
   end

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
      bus_error.seq = 6 + ADDS;
      bus_error.unit = riscv_pkg::RAS_UNIT_LSU_BUS;
      bus_error.site = riscv_pkg::BUS_ERR;
      events.expect_ras(bus_error);
      events.expect_trap(5, ADDS_END + 4, 4);
      #20 reset = 0;
      #20000 events.hang("ROB timeout");
   end
endmodule
