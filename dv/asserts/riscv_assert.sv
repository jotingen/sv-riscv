// Core-level simulation assertions, bound into riscv_top by the core testbenches with
// "bind riscv_top riscv_assert riscv_assert_inst (.*);": clock/reset, fetch input, and
// decoded instruction validity.
import riscv_pkg::*;
module riscv_assert (
   input logic clock,
   input logic reset,

   input logic            ifu_vld,
   input riscv_pkg::ifu_t ifu,

   input logic            idu_vld,
   input riscv_pkg::idu_t idu
);

   // Reset qualification
   logic reset_observed;
   logic enable_assert;

   always_ff @(posedge clock) begin

      reset_observed <= reset_observed;

      if (reset_observed === 'x) begin
         reset_observed <= '0;
      end

      if (reset === '1) begin
         reset_observed <= '1;
      end

   end

   assign enable_assert = reset_observed === 1'b1 && reset === 1'b0;

   // Clock and reset integrity
   always @* begin

      clock_x_assert :
      assert (clock !== 'x)
      else $fatal(1, "%m assertion fail");

      reset_x_assert :
      assert (reset !== 'x)
      else $fatal(1, "%m assertion fail");

   end


   // Fetch and decode interface checks
   // A slave that acknowledges a fetch must return known data.
   ifu_x_assert :
   assert property (@(posedge clock) if (enable_assert) if (ifu_vld) !$isunknown(ifu))
   else $fatal(1, "%m assertion fail");

   // Known fetch data must decode to known values.
   idu_x_assert :
   assert property (@(posedge clock) if (enable_assert) if (idu_vld) ^idu !== 'x)
   else $fatal(1, "%m assertion fail");

endmodule
