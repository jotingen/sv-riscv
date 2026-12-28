// Directed tests for register-specified logical and arithmetic shifts.
`timescale 1ns / 1ps

module riscv_alu_shift_tb;
   logic clock = 0;
   logic reset = 0;
   logic vld = 0;
   riscv_pkg::idu_t idu;
   logic [31:0] rs1_data, rs2_data;
   logic register_write_en;
   logic [4:0] register_write;
   logic [31:0] register_write_data;
   logic done, rvfi_valid;
   logic branch_valid, branch_taken, branch_mispred;
   riscv_pkg::rvfi_t rvfi;

   riscv_exu_alu dut (.*);
   always #5 clock = ~clock;

   // Result checker
   task automatic check_shift(input logic [31:0] expected);
      @(negedge clock);
      vld = 1;
      @(negedge clock);
      if (!done || !register_write_en || register_write_data !== expected)
         $fatal(1, "incorrect register shift result: %h", register_write_data);
      vld = 0;
   endtask

   // Shift stimulus
   initial begin
      idu = '0;
      idu.rs2 = 5'd1;
      // Register shifts use only rs2[4:0], so 35 shifts by 3.
      rs2_data = 32'd35;
      rs1_data = 32'h80000001;
      idu.op.SLL = 1;
      check_shift(32'h00000008);
      idu.op.SLL = 0;
      idu.op.SRL = 1;
      check_shift(32'h10000000);
      idu.op.SRL = 0;
      idu.op.SRA = 1;
      check_shift(32'hf0000000);
      $display("riscv_alu_shift_tb passed");
      $finish;
   end
endmodule
