// Directed test for the CLINT register map, byte writes, mtime ticking, and interrupt outputs.
`timescale 1ns / 1ps

module riscv_clint_tb;
   logic clock = 0;
   logic reset = 1;
   logic tick = 0;
   wishbone_pkg::bus_req_t bus_req;
   wishbone_pkg::bus_rsp_t bus_rsp;
   logic [63:0] mtime;
   logic irq_software, irq_timer;

   riscv_clint dut (.*);
   always #5 clock = ~clock;

   // Single-beat Wishbone access: strobes for one cycle and expects ACK (or ERR when
   // expect_err) by the next negedge.
   // Wishbone access helpers
   task automatic access(
      input logic write,
      input logic [31:0] addr,
      input logic [31:0] data,
      input logic [3:0] sel,
      output logic [31:0] rdata,
      input logic expect_err = 0
   );
      @(negedge clock);
      bus_req = '0;
      bus_req.Cyc = 1;
      bus_req.Stb = 1;
      bus_req.We = write;
      bus_req.Adr = addr;
      bus_req.Data = data;
      bus_req.Sel = sel;
      @(negedge clock);
      bus_req = '0;
      if (bus_rsp.Ack == expect_err || bus_rsp.Err != expect_err)
         $fatal(1, "response addr=%h ack=%b err=%b", addr, bus_rsp.Ack, bus_rsp.Err);
      rdata = bus_rsp.Data;
   endtask

   task automatic write(input logic [31:0] addr, input logic [31:0] data, input logic [3:0] sel = 4'hf);
      logic [31:0] unused;
      access(1, addr, data, sel, unused);
   endtask

   task automatic expect_read(input logic [31:0] addr, input logic [31:0] expected);
      logic [31:0] value;
      access(0, addr, 0, 4'hf, value);
      if (value !== expected) $fatal(1, "read %h = %h, expected %h", addr, value, expected);
   endtask

   // Timer and software-interrupt stimulus
   initial begin
      logic [31:0] value;
      bus_req = '0;
      repeat (2) @(negedge clock);
      reset = 0;
      if (mtime != 0 || irq_software || irq_timer) $fatal(1, "reset state");
      // Map: msip 0x0200_0000, mtimecmp 0x0200_4000/4004, mtime 0x0200_bff8/bffc.
      // mtimecmp resets to all ones so the timer interrupt starts deasserted.
      expect_read('h0200_4000, 32'hffff_ffff);
      expect_read('h0200_4004, 32'hffff_ffff);

      write('h0200_0000, 1);
      if (!irq_software) $fatal(1, "msip did not raise irq_software");
      expect_read('h0200_0000, 1);
      write('h0200_0000, 0, 4'b0010);
      if (!irq_software) $fatal(1, "msip written by an unselected byte lane");
      write('h0200_0000, 0);
      if (irq_software) $fatal(1, "msip clear");

      tick = 1;
      repeat (5) @(negedge clock);
      tick = 0;
      if (mtime != 5) $fatal(1, "mtime ticks: %0d", mtime);
      expect_read('h0200_bff8, 5);
      expect_read('h0200_bffc, 0);

      // 0x1_ffff_fffe + 3 ticks carries into the high word.
      write('h0200_bff8, 32'hffff_fffe);
      write('h0200_bffc, 32'h0000_0001);
      tick = 1;
      repeat (3) @(negedge clock);
      tick = 0;
      if (mtime != 64'h2_0000_0001) $fatal(1, "mtime carry: %h", mtime);

      // mtime is 0x2_0000_0001: mtimecmp 0x2_0000_0003 is not reached until a byte write
      // lowers it to 0x2_0000_0001.
      write('h0200_4004, 32'h0000_0002);
      write('h0200_4000, 32'h0000_0003);
      if (irq_timer) $fatal(1, "timer fired below mtimecmp");
      write('h0200_4000, 32'h0000_0001, 4'b0001);
      expect_read('h0200_4000, 32'h0000_0001);
      if (!irq_timer) $fatal(1, "timer did not fire at mtimecmp");
      write('h0200_4004, 32'h0000_0003);
      if (irq_timer) $fatal(1, "raising mtimecmp did not clear the timer");
      write('h0200_bffc, 32'h0000_0003, 4'b0001);
      if (!irq_timer) $fatal(1, "byte write to mtime high word");

      // Unmapped offsets inside the CLINT return ERR.
      access(0, 'h0200_0008, 0, 4'hf, value, 1);
      access(1, 'h0200_8000, 1, 4'hf, value, 1);
      expect_read('h0200_0000, 0);

      $display("riscv_clint_tb passed");
      $finish;
   end

   initial begin
      #10000 $fatal(1, "CLINT test timeout");
   end
endmodule
