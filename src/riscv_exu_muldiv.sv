// RV32M arithmetic with portable and optional Quartus LPM implementations.
module riscv_exu_muldiv (
   input riscv_pkg::op op,
   input logic [31:0] rs1_data,
   input logic [31:0] rs2_data,
   output logic [31:0] result
);
   logic signed [32:0] mul_a, mul_b;
   logic [65:0] product;
   logic [31:0] unsigned_quotient, unsigned_remainder;
   logic [31:0] signed_quotient, signed_remainder;
   logic [31:0] safe_divisor;

   // One 33x33 signed multiplier covers all four forms: bit 32 sign-extends an
   // operand only when that form treats it as signed (MULH both, MULHSU rs1 only).
   assign mul_a = {rs1_data[31] && (op.MULH || op.MULHSU), rs1_data};
   assign mul_b = {rs2_data[31] && op.MULH, rs2_data};
   // Avoid dividing by zero; the result mux substitutes the spec-defined values.
   assign safe_divisor = rs2_data == 0 ? 32'd1 : rs2_data;

`ifdef RISCV_QUARTUS_LPM
   lpm_mult #(
      .lpm_widtha(33),
      .lpm_widthb(33),
      .lpm_widthp(66),
      .lpm_widths(1),
      .lpm_representation("SIGNED"),
      .lpm_pipeline(0)
   ) multiplier (
      .dataa(mul_a),
      .datab(mul_b),
      .sum(1'b0),
      .aclr(1'b0),
      .sclr(1'b0),
      .clock(1'b0),
      .clken(1'b1),
      .result(product)
   );

   lpm_divide #(
      .lpm_widthn(32),
      .lpm_widthd(32),
      .lpm_pipeline(0),
      .lpm_nrepresentation("UNSIGNED"),
      .lpm_drepresentation("UNSIGNED")
   ) unsigned_divider (
      .numer(rs1_data),
      .denom(safe_divisor),
      .clock(1'b0),
      .aclr(1'b0),
      .clken(1'b1),
      .quotient(unsigned_quotient),
      .remain(unsigned_remainder)
   );

   lpm_divide #(
      .lpm_widthn(32),
      .lpm_widthd(32),
      .lpm_pipeline(0),
      .lpm_nrepresentation("SIGNED"),
      .lpm_drepresentation("SIGNED"),
      .lpm_hint("LPM_REMAINDERPOSITIVE=FALSE")
   ) signed_divider (
      .numer(rs1_data),
      .denom(safe_divisor),
      .clock(1'b0),
      .aclr(1'b0),
      .clken(1'b1),
      .quotient(signed_quotient),
      .remain(signed_remainder)
   );
`else
   assign product = mul_a * mul_b;
   assign unsigned_quotient = rs1_data / safe_divisor;
   assign unsigned_remainder = rs1_data % safe_divisor;
   assign signed_quotient = $signed(rs1_data) / $signed(safe_divisor);
   assign signed_remainder = $signed(rs1_data) % $signed(safe_divisor);
`endif

   always_comb begin
      // Division by zero and signed overflow (-2^31 / -1) return the values the
      // RISC-V spec defines instead of trapping.
      result = '0;
      if (op.MUL) result = product[31:0];
      if (op.MULH || op.MULHSU || op.MULHU) result = product[63:32];
      if (op.DIV) begin
         if (rs2_data == 0) result = '1;
         else if (rs1_data == 32'h80000000 && rs2_data == 32'hffffffff) result = 32'h80000000;
         else result = signed_quotient;
      end
      if (op.DIVU) result = rs2_data == 0 ? 32'hffffffff : unsigned_quotient;
      if (op.REM) begin
         if (rs2_data == 0) result = rs1_data;
         else if (rs1_data == 32'h80000000 && rs2_data == 32'hffffffff) result = '0;
         else result = signed_remainder;
      end
      if (op.REMU) result = rs2_data == 0 ? rs1_data : unsigned_remainder;
   end
endmodule
