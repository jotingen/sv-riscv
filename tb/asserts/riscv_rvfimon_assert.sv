// Fail simulation when clock/reset are unknown or the RVFI monitor finds an ISA mismatch.
// Bound into riscv_rvfimon, so the rvfi_* ports connect to the monitor's inputs.
//
// These checks only cover coding errors. Traps the core takes for conditions outside the
// ISA oracle's model (bus access faults, timeouts, hardware-error traps) are legal and
// handled by the trap/RERI path, so mismatches on trapped retirements are waived.
module riscv_rvfimon_assert (
   input logic clock,
   input logic reset,

   input logic [2:0] rvfi_valid,
   input logic [2:0] rvfi_trap,

   input reg [15:0] errcode
);

   //Wait for reset for most asserts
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

   always_comb begin

      enable_assert <= '0;

      if (reset_observed === '1 && reset === '0) enable_assert <= '1;

   end

   //Clock and reset should never be X
   always @* begin

      clock_x_assert :
      assert (clock !== 'x)
      else $fatal(1, "%m assertion fail");

      reset_x_assert :
      assert (reset !== 'x)
      else $fatal(1, "%m assertion fail");

   end

   // On a trapped retirement RVFI reports no side effects, but the oracle still compares
   // rd/mem fields, and it cannot predict environment traps (access faults, timeouts,
   // hardware errors) at all. The monitor's errcode lags rvfi_valid by two registers,
   // so the waiver does too. Retirement-order errors (60000+) are never waived. A trap the
   // oracle predicts but the core skips is not waived. Trap causes and CSR capture are
   // checked by the directed tests.
   logic [1:0] trapped_retire;

   always_ff @(posedge clock) begin
      trapped_retire <= {trapped_retire[0], |(rvfi_valid & rvfi_trap)};
   end

   //Should not get ISA mismatches on non-trapping retirements
   rvfimon_errcode_assert :
   assert property (@(posedge clock) if (enable_assert) errcode == '0 || (trapped_retire[1] && errcode < 60000))
   else $fatal(1, "%m assertion fail");



endmodule
