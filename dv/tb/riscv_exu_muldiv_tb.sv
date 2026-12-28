// RV32M multiply/divide unit: every operation on corner-case operand pairs and on
// random operands against a reference model, the start/done handshake and fixed
// latencies, back-to-back operations, and reset while a divide is in flight.
`timescale 1ns / 1ps
module riscv_exu_muldiv_tb;
   localparam int MUL_LATENCY = 2;
   localparam int DIV_LATENCY = 17;
   localparam logic [31:0] CORNERS[12] =
      '{
         32'h00000000, 32'h00000001, 32'hffffffff, 32'h00000002, 32'hfffffffe, 32'h80000000,
         32'h7fffffff, 32'h80000001, 32'h00000007, 32'hfffffff9, 32'h00010000, 32'h87654321
      };
   logic clock = 0, reset = 1, start = 0;
   logic busy, done;
   riscv_pkg::op op;
   logic [31:0] rs1_data, rs2_data, result;
   integer checked = 0;

   riscv_exu_muldiv dut (.*);
   always #5 clock = ~clock;

   // Operation encoding and reference model
   function automatic riscv_pkg::op op_of(input int kind);
      op_of = '0;
      case (kind)
         0: op_of.MUL = 1;
         1: op_of.MULH = 1;
         2: op_of.MULHSU = 1;
         3: op_of.MULHU = 1;
         4: op_of.DIV = 1;
         5: op_of.DIVU = 1;
         6: op_of.REM = 1;
         default: op_of.REMU = 1;
      endcase
   endfunction

   function automatic logic [31:0] model(input int kind, input logic [31:0] a, b);
      logic [63:0] product;
      logic signed [31:0] sa, sb, sr;
      sa = a;
      sb = b;
      case (kind)
         0: product = {32'b0, a} * {32'b0, b};
         1: product = {{32{a[31]}}, a} * {{32{b[31]}}, b};
         2: product = {{32{a[31]}}, a} * {32'b0, b};
         3: product = {32'b0, a} * {32'b0, b};
         default: product = '0;
      endcase
      if (kind == 0) return product[31:0];
      if (kind <= 3) return product[63:32];
      if (b == 0) return kind == 4 || kind == 5 ? 32'hffffffff : a;
      if (kind == 5) return a / b;
      if (kind == 7) return a % b;
      if (a == 32'h80000000 && b == 32'hffffffff) return kind == 4 ? a : 32'h0;
      if (kind == 4) sr = sa / sb;
      else sr = sa % sb;
      return sr;
   endfunction

   // Starts one operation at a negative edge, checks busy and the exact cycle done
   // rises, and returns once the unit is idle again (a following call starts back
   // to back).
   // Unit handshake and result checker
   task automatic run(input int kind, input logic [31:0] a, b);
      int cycles;
      op = op_of(kind);
      rs1_data = a;
      rs2_data = b;
      start = 1;
      @(negedge clock);
      start = 0;
      // Operands may change once captured.
      rs1_data = $urandom;
      rs2_data = $urandom;
      op = op_of($urandom_range(7));
      cycles = 1;
      while (!done) begin
         if (!busy) $fatal(1, "op %0d idle before done", kind);
         @(negedge clock);
         cycles++;
         if (cycles > 40) $fatal(1, "op %0d never finished", kind);
      end
      if (cycles != (kind <= 3 ? MUL_LATENCY : DIV_LATENCY))
         $fatal(1, "op %0d took %0d cycles", kind, cycles);
      if (result !== model(kind, a, b))
         $fatal(1, "op %0d %h %h: expected %h, got %h", kind, a, b, model(kind, a, b), result);
      checked++;
      @(negedge clock);
      if (busy || done) $fatal(1, "op %0d not idle after done", kind);
   endtask

   // Corner-case and randomized operands
   initial begin
      op = '0;
      rs1_data = '0;
      rs2_data = '0;
      repeat (2) @(negedge clock);
      reset = 0;
      if (busy || done) $fatal(1, "not idle after reset");
      for (int kind = 0; kind < 8; kind++)
         foreach (CORNERS[a])
            foreach (CORNERS[b]) run(kind, CORNERS[a], CORNERS[b]);
      // Random operands, sometimes narrowed so divides see small and equal values.
      repeat (20000) begin
         logic [31:0] a, b;
         a = $urandom;
         b = $urandom;
         if ($urandom_range(3) == 0) a = a >> $urandom_range(31);
         if ($urandom_range(3) == 0) b = b >> $urandom_range(31);
         if ($urandom_range(15) == 0) b = a;
         run($urandom_range(7), a, b);
         if ($urandom_range(3) == 0) @(negedge clock);
      end
      // Reset mid-divide abandons it; the next operation is unaffected.
      op = op_of(4);
      rs1_data = 32'd100;
      rs2_data = 32'd7;
      start = 1;
      @(negedge clock);
      start = 0;
      repeat (5) @(negedge clock);
      reset = 1;
      @(negedge clock);
      reset = 0;
      if (busy || done) $fatal(1, "reset did not cancel the divide");
      run(6, -32'd100, 32'd7);
      $display("riscv_exu_muldiv_tb passed (%0d operations)", checked);
      $finish;
   end
endmodule
