// All byte lanes, extension, stores, backpressure, and recoverable data traps.
`timescale 1ns / 1ps
module riscv_exu_lsu_tb;
   logic clock = 0;
   logic reset = 1;
   wishbone_pkg::bus_rsp_t bus_rsp;
   wishbone_pkg::bus_req_t bus_req;
   logic bus_fault, idu_vld;
   riscv_pkg::idu_t idu;
   logic [31:0] rs1_data, rs2_data;
   logic register_write_en;
   logic [4:0] register_write;
   logic [31:0] register_write_data;
   logic busy, done, rvfi_valid;
   riscv_pkg::rvfi_t rvfi;
   riscv_pkg::trap_t trap;
   integer sequence_number = 0;

   riscv_exu_lsu dut (.*);
   always #5 clock = ~clock;
   task automatic step();
      @(posedge clock);
      #1;
   endtask

   task automatic access(
      input integer kind,
      input logic [31:0] addr,
      input logic [31:0] result,
      input logic [3:0] sel,
      input integer error = 0,
      input logic misaligned = 0,
      input logic zero_rd = 0
   );
      logic store;
      logic [31:0] expected_cause;
      wishbone_pkg::bus_req_t stalled_request;
      store = kind >= 5;
      expected_cause = misaligned ? (store ? 6 : 4) : (store ? 7 : 5);
      idu = '0;
      case (kind)
         0: idu.op.LB = 1;
         1: idu.op.LBU = 1;
         2: idu.op.LH = 1;
         3: idu.op.LHU = 1;
         4: idu.op.LW = 1;
         5: idu.op.SB = 1;
         6: idu.op.SH = 1;
         7: idu.op.SW = 1;
         default: $fatal(1, "bad access kind");
      endcase
      idu.seq = sequence_number;
      idu.addr = 'h200;
      idu.addr_next = 'h204;
      idu.rs1 = 1;
      idu.rs2 = store ? 2 : 0;
      idu.rd = zero_rd || store ? 0 : 3;
      idu.immed = -4;
      rs1_data = addr + 4;
      rs2_data = store ? 32'ha5bcdeef : 0;
      idu_vld = 1;
      bus_rsp = '0;
      step();
      idu_vld = 0;
      idu = '0;
      rs1_data = 0;
      rs2_data = 0;
      if (!misaligned) begin
         step();
         if (!bus_req.Cyc || !bus_req.Stb || bus_req.We != store ||
             bus_req.Adr != (addr & ~32'd3) || bus_req.Sel != sel)
            $fatal(1, "request kind=%0d addr=%h req=%h", kind, addr, bus_req);
         if (store && bus_req.Data != (32'ha5bcdeef << (8 * addr[1:0])))
            $fatal(1, "incorrect shifted store data");
         stalled_request = bus_req;
         bus_rsp.Stall = 1;
         repeat (3) begin
            step();
            if (bus_req !== stalled_request) $fatal(1, "request changed under stall");
         end
         bus_rsp.Stall = 0;
         step();
         if (!bus_req.Cyc || bus_req.Stb) $fatal(1, "request acceptance");
         repeat (2) step();
         if (error == 1) bus_rsp.Err = 1;
         else if (error == 2) bus_rsp.Rty = 1;
         else bus_rsp.Ack = 1;
         bus_rsp.Data = 32'h80ff7f01;
         step();
         bus_rsp = '0;
      end
      while (!done) begin
         if (misaligned && bus_req.Cyc) $fatal(1, "misaligned request reached bus");
         step();
      end
      if (!rvfi_valid || rvfi.order != sequence_number ||
          rvfi.rs1_rdata != addr + 4 || rvfi.pc_rdata != 'h200)
         $fatal(1, "retirement metadata");
      if (misaligned || error != 0) begin
         if (!trap.valid || trap.cause != expected_cause || trap.value != addr ||
             trap.pc != 'h200 || !rvfi.trap || register_write_en ||
             rvfi.mem_rmask != 0 || rvfi.mem_wmask != 0)
            $fatal(1, "incorrect access trap kind=%0d cause=%0d", kind, trap.cause);
      end else begin
         if (trap.valid || rvfi.trap || rvfi.mem_addr != (addr & ~32'd3) ||
             rvfi.mem_rmask != (store ? 0 : sel) ||
             rvfi.mem_wmask != (store ? sel : 0))
            $fatal(1, "incorrect memory retirement");
         if (store) begin
            if (register_write_en || rvfi.rd_addr != 0 ||
                rvfi.mem_wdata != (32'ha5bcdeef << (8 * addr[1:0])))
               $fatal(1, "store writeback");
         end else if (zero_rd) begin
            if (register_write_en || rvfi.rd_addr != 0 || rvfi.rd_wdata != 0)
               $fatal(1, "load into x0");
         end else if (!register_write_en || register_write != 3 ||
                      register_write_data != result || rvfi.rd_wdata != result)
            $fatal(1, "load kind=%0d addr=%h got=%h expected=%h",
                   kind, addr, register_write_data, result);
      end
      step();
      if (busy || done || rvfi_valid || trap.valid) $fatal(1, "completion did not clear");
      sequence_number++;
   endtask

   initial begin
      bus_rsp = '0;
      idu = '0;
      idu_vld = 0;
      rs1_data = 0;
      rs2_data = 0;
      step();
      reset = 0;
      access(0, 'h100, 1, 1);
      access(0, 'h101, 127, 2);
      access(0, 'h102, 32'hffffffff, 4);
      access(0, 'h103, 32'hffffff80, 8);
      access(1, 'h100, 1, 1);
      access(1, 'h101, 127, 2);
      access(1, 'h102, 255, 4);
      access(1, 'h103, 128, 8);
      access(2, 'h100, 'h7f01, 3);
      access(2, 'h102, 32'hffff80ff, 12);
      access(3, 'h100, 'h7f01, 3);
      access(3, 'h102, 'h80ff, 12);
      access(4, 'h100, 32'h80ff7f01, 15);
      access(4, 'h100, 0, 15, 0, 0, 1);
      for (int lane = 0; lane < 4; lane++) access(5, 'h100 + lane, 0, 4'b1 << lane);
      access(6, 'h100, 0, 3);
      access(6, 'h102, 0, 12);
      access(7, 'h100, 0, 15);
      access(2, 'h101, 0, 0, 0, 1);
      access(4, 'h102, 0, 0, 0, 1);
      access(6, 'h103, 0, 0, 0, 1);
      access(7, 'h101, 0, 0, 0, 1);
      access(4, 'h100, 0, 15, 1);
      if (!bus_fault) $fatal(1, "bus error diagnostic was not retained");
      access(7, 'h100, 0, 15, 2);
      access(4, 'h100, 32'h80ff7f01, 15);
      reset = 1;
      step();
      if (bus_fault) $fatal(1, "reset did not clear fault diagnostic");
      $display("riscv_exu_lsu_tb passed");
      $finish;
   end
   initial begin
      #20000 $fatal(1, "LSU test timeout");
   end
endmodule
