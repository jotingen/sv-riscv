// Multi-cycle RV32M multiply/divide unit. start is accepted while the unit is idle
// and captures the operation and operands; done is high for one cycle with the
// result, after which the unit is idle again.
//  - Multiply: registered 33x33 signed multiply (operand and product registers
//    around the multiplier so synthesis can use DSP blocks); done two cycles after
//    start.
//  - Divide/remainder: restoring division on operand magnitudes, DIV_BITS quotient
//    bits per cycle; the sign is applied as the result is read. done 32 / DIV_BITS
//    + 1 cycles after start. Division by zero and signed overflow (-2^31 / -1) fall
//    out of the magnitude algorithm with the values the RISC-V spec defines.
module riscv_exu_muldiv #(
   // Quotient bits per cycle (1, 2, 4, 8, or 16): each adds a 33-bit subtract and
   // mux to the per-cycle path.
   parameter int DIV_BITS = 2
) (
   input logic clock,
   input logic reset,
   input logic start,
   input riscv_pkg::op op,
   input logic [31:0] rs1_data,
   input logic [31:0] rs2_data,
   output logic busy,
   output logic done,
   output logic [31:0] result
);
   localparam int DIV_CYCLES = 32 / DIV_BITS;

   // MUL and DIV hold an operation in flight; DONE presents its result for one cycle.
   // All four encodings are used, so there is no illegal state to detect here; the
   // EXU traps if this unit goes idle while it still waits for a result.
   typedef enum logic [1:0] {
      IDLE,
      MUL,
      DIV,
      DONE
   } state_t;
   state_t state;
   logic [4:0] count;
   logic accept, is_mul, is_rem, rs1_negative, rs2_negative;
   logic [31:0] dividend_abs, divisor_abs;
   // Result selection captured at start.
   logic result_mul, result_high, result_rem, result_negate;
   // Datapath registers are not reset, so the multiplier's operand and product
   // registers can be packed into DSP blocks.
   logic signed [32:0] mul_a, mul_b;
   logic signed [65:0] product;
   // quotient starts as the dividend magnitude and shifts its bits out of the top
   // as quotient bits shift in at the bottom.
   logic [31:0] quotient, remainder, divisor;
   logic [31:0] quotient_next, remainder_next;
   logic [32:0] partial;
   logic [33:0] difference;
   logic [31:0] div_magnitude;

   // Operation and operand selection
   assign accept = state == IDLE && start;
   assign is_mul = op.MUL || op.MULH || op.MULHSU || op.MULHU;
   assign is_rem = op.REM || op.REMU;
   assign rs1_negative = (op.DIV || op.REM) && rs1_data[31];
   assign rs2_negative = (op.DIV || op.REM) && rs2_data[31];
   assign dividend_abs = rs1_negative ? -rs1_data : rs1_data;
   assign divisor_abs = rs2_negative ? -rs2_data : rs2_data;

   // Unrolled division steps
   always_comb begin
      quotient_next = quotient;
      remainder_next = remainder;
      partial = '0;
      difference = '0;
      for (int i = 0; i < DIV_BITS; i++) begin
         partial = {remainder_next, quotient_next[31]};
         difference = {1'b0, partial} - {2'b0, divisor};
         remainder_next = difference[33] ? partial[31:0] : difference[31:0];
         quotient_next = {quotient_next[30:0], !difference[33]};
      end
   end

   // Result selection
   assign div_magnitude = result_rem ? remainder : quotient;
   assign busy = state != IDLE;
   assign done = state == DONE;
   always_comb begin
      result = result_negate ? -div_magnitude : div_magnitude;
      if (result_mul) result = result_high ? product[63:32] : product[31:0];
   end

   // Sequencer
   always_ff @(posedge clock) begin
      if (reset) begin
         state <= IDLE;
         count <= '0;
      end else begin
         case (state)
            IDLE:
            if (start) begin
               count <= '0;
               state <= is_mul ? MUL : DIV;
            end
            MUL: state <= DONE;
            DIV: begin
               count <= count + 1'b1;
               if (count == 5'(DIV_CYCLES - 1)) state <= DONE;
            end
            DONE: state <= IDLE;
            default: state <= IDLE;
         endcase
      end
   end

   // Divider and result state
   always_ff @(posedge clock) begin
      if (accept) begin
         result_mul <= is_mul;
         result_high <= !op.MUL;
         result_rem <= is_rem;
         // The remainder takes the dividend's sign. The quotient is negative when
         // the signs differ, except that division by zero returns all ones.
         result_negate <=
              is_rem
            ? rs1_negative
            : (rs1_negative ^ rs2_negative) && rs2_data != 0;
         quotient <= dividend_abs;
         remainder <= '0;
         divisor <= divisor_abs;
      end else if (state == DIV) begin
         quotient <= quotient_next;
         remainder <= remainder_next;
      end
   end

   // Multiplier pipeline
   always_ff @(posedge clock) begin
      // Bit 32 sign-extends an operand only when the form treats it as signed
      // (MULH both, MULHSU rs1 only).
      if (accept && is_mul) begin
         mul_a <= {rs1_data[31] && (op.MULH || op.MULHSU), rs1_data};
         mul_b <= {rs2_data[31] && op.MULH, rs2_data};
      end
      product <= mul_a * mul_b;
   end
endmodule
