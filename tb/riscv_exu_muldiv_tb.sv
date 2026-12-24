// Directed RV32M arithmetic edge cases for both implementations.
`timescale 1ns / 1ps
module riscv_exu_muldiv_tb;
   riscv_pkg::op op;
   logic [31:0] rs1_data, rs2_data, result;
   riscv_exu_muldiv dut (.*);

   task automatic check(input logic [31:0] expected);
      #1;
      if (result !== expected)
         $fatal(1, "mul/div %h %h: expected %h, got %h", rs1_data, rs2_data, expected, result);
   endtask

   initial begin
      op = '0;
      // INT_MIN * -1 and the INT_MIN / -1 overflow case.
      rs1_data = 32'h80000000;
      rs2_data = 32'hffffffff;
      op.MUL = 1;
      check(32'h80000000);
      op = '0;
      op.MULH = 1;
      check(32'h00000000);
      op = '0;
      op.MULHSU = 1;
      check(32'h80000000);
      op = '0;
      op.MULHU = 1;
      check(32'h7fffffff);
      op = '0;
      op.DIV = 1;
      check(32'h80000000);
      op = '0;
      op.REM = 1;
      check(32'h00000000);
      rs1_data = -32'd7;
      rs2_data = 32'd3;
      op = '0;
      op.DIV = 1;
      check(-32'd2);
      op = '0;
      op.REM = 1;
      check(-32'd1);
      rs1_data = 32'd7;
      rs2_data = -32'd3;
      op = '0;
      op.DIV = 1;
      check(-32'd2);
      op = '0;
      op.REM = 1;
      check(32'd1);
      rs1_data = -32'd7;
      op = '0;
      op.DIV = 1;
      check(32'd2);
      op = '0;
      op.REM = 1;
      check(-32'd1);
      rs1_data = 32'hffffffff;
      rs2_data = 32'd2;
      op = '0;
      op.DIVU = 1;
      check(32'h7fffffff);
      op = '0;
      op.REMU = 1;
      check(32'd1);
      // Division by zero: quotient all ones, remainder is the dividend.
      rs2_data = 0;
      op = '0;
      op.DIV = 1;
      check(32'hffffffff);
      op = '0;
      op.DIVU = 1;
      check(32'hffffffff);
      rs1_data = 32'h87654321;
      op = '0;
      op.REM = 1;
      check(32'h87654321);
      op = '0;
      op.REMU = 1;
      check(32'h87654321);
      $display("riscv_exu_muldiv_tb passed");
      $finish;
   end
endmodule
