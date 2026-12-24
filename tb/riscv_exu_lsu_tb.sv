// Directed tests for Wishbone word loads, retirement data, and faults.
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

   riscv_exu_lsu dut (.*);
   always #5 clock = ~clock;

   task automatic step();
      @(posedge clock);
      #1;
   endtask

   task automatic check(input logic condition, input string message);
      if (condition !== 1'b1) $fatal(1, "%s", message);
   endtask

   initial begin
      #5000;
      $fatal(1, "LSU test timeout");
   end

   initial begin
      bus_rsp = '0;
      idu = '0;
      idu_vld = 0;
      rs1_data = 0;
      rs2_data = 0;
      step();
      reset = 0;

      idu.op.LW = 1;
      idu.seq = 64'd7;
      idu.addr = 32'h200;
      idu.addr_next = 32'h204;
      idu.data = 32'h00c0a183;
      idu.rs1 = 1;
      idu.rd = 3;
      idu.immed = 12;
      rs1_data = 32'h100;
      rs2_data = 32'h1234;
      idu_vld = 1;
      step();
      idu_vld = 0;
      idu = '0;
      rs1_data = '0;
      check(busy, "LSU did not retain the load");
      step();
      check(
           bus_req.Cyc
         && bus_req.Stb
         && !bus_req.We
         && bus_req.Adr == 32'h10c
         && bus_req.Sel == 4'b1111,
         "incorrect load request");
      bus_rsp.Stall = 1;
      repeat (2) begin
         step();
         check(bus_req.Cyc && bus_req.Stb && bus_req.Adr == 32'h10c,
               "load request changed while stalled");
      end
      bus_rsp.Stall = 0;
      step();
      check(bus_req.Cyc && !bus_req.Stb, "load request was not accepted");
      bus_rsp.Data = 32'hdeadbeef;
      bus_rsp.Ack = 1;
      step();
      bus_rsp.Ack = 0;
      step();
      check(
           done
         && rvfi_valid
         && register_write_en
         && register_write == 3
         && register_write_data == 32'hdeadbeef,
         "incorrect load completion");
      check(
           rvfi.order == 7
         && rvfi.pc_rdata == 32'h200
         && rvfi.rs1_rdata == 32'h100
         && rvfi.mem_addr == 32'h10c
         && rvfi.mem_rmask == 4'b1111
         && rvfi.mem_rdata == 32'hdeadbeef,
         "incorrect load retirement information");
      step();
      check(!busy && !done && !rvfi_valid, "load completion did not clear");

      idu.op.LW = 1;
      idu.immed = 1;
      rs1_data = 32'h100;
      idu_vld = 1;
      step();
      idu_vld = 0;
      check(bus_fault && busy && !bus_req.Cyc && !rvfi_valid, "misaligned load was not reported");
      reset = 1;
      step();
      check(!bus_fault && !busy, "reset did not clear LSU fault");
      reset = 0;
      idu.immed = 0;
      idu_vld = 1;
      step();
      idu_vld = 0;
      step();
      check(bus_req.Cyc && bus_req.Stb, "second load did not issue");
      bus_rsp.Err = 1;
      step();
      bus_rsp.Err = 0;
      check(bus_fault && busy && !rvfi_valid && !register_write_en, "bus error was not reported");
      $display("riscv_exu_lsu_tb passed");
      $finish;
   end
endmodule
