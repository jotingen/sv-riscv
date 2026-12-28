// Testbench scoreboard for trap/interrupt entries, RERI hardware error events, and hangs.
//
// Tests declare the traps and RERI events they expect, in order, with expect_trap() and
// expect_ras(). Every trap entry (trap.valid) and RERI event is recorded as it occurs and
// matched against the head of its expected queue; nothing stops the simulation there.
// check() at the end of the test fails on any unexpected or mismatched event, any
// expected event that never occurred, or a hang. A hang is HANG_CYCLES without a
// retirement or trap entry (or a test-level timeout passed to hang()); it ends the
// simulation immediately with the report. The report is also printed on any other
// $fatal through the final block, so every failure shows the event history.
`timescale 1ns / 1ps
module riscv_event_checker #(
   parameter int HANG_CYCLES = 5000
) (
   input logic                   clock,
   input logic                   reset,
   input riscv_pkg::trap_t       trap,
   input riscv_pkg::ras_error_t  ras_error,
   input logic                   retire_valid,
   input logic            [31:0] retire_pc
);
   typedef struct {
      logic [31:0] cause;
      logic [31:0] pc;
      logic [31:0] value;
   } trap_expect_t;

   // allow_traps records traps without matching them, for programs that check their own
   // trap handling (riscv-tests). RERI events are still matched.
   bit allow_traps = 0;
   trap_expect_t expected_traps[$];
   riscv_pkg::ras_error_t expected_ras[$];
   string problems[$];
   int traps = 0, interrupts = 0, ras_events = 0, retirements = 0;
   int cause_count[int];
   int idle = 0;
   logic [31:0] last_pc = 'x;
   bit hung = 0;
   bit checked = 0;

   // Expected event setup
   function automatic void expect_trap(input logic [31:0] cause, input logic [31:0] pc,
                                       input logic [31:0] value = 0);
      expected_traps.push_back('{cause, pc, value});
   endfunction

   // pri, detail, and lost are implementation choices and are not compared.
   function automatic void expect_ras(input riscv_pkg::ras_error_t event_);
      expected_ras.push_back(event_);
   endfunction

   function automatic riscv_pkg::ras_error_t ras_compared(input riscv_pkg::ras_error_t event_);
      ras_compared = event_;
      ras_compared.pri = 0;
      ras_compared.detail = 0;
      ras_compared.lost = 0;
   endfunction

   function automatic string trap_name(input logic [31:0] cause, pc, value);
      string kind;
      kind = cause[31] ? "interrupt" : "trap";
      return $sformatf("%s %0d pc=%h tval=%h", kind, cause[30:0], pc, value);
   endfunction

   // Trap and RAS scoreboard
   always @(posedge clock) begin
      if (reset) begin
         idle <= 0;
      end else begin
         idle <= retire_valid || trap.valid ? 0 : idle + 1;
         if (retire_valid) begin
            retirements++;
            last_pc = retire_pc;
         end
         if (trap.valid) begin
            traps++;
            if (trap.cause[31]) interrupts++;
            cause_count[trap.cause] = cause_count.exists(trap.cause) ? cause_count[trap.cause] + 1 : 1;
            if (!allow_traps) begin
               if (expected_traps.size() == 0) begin
                  problems.push_back($sformatf("unexpected %s at %0t",
                                               trap_name(trap.cause, trap.pc, trap.value), $time));
               end else begin
                  trap_expect_t want;
                  want = expected_traps.pop_front();
                  if (trap.cause !== want.cause || trap.pc !== want.pc || trap.value !== want.value)
                     problems.push_back($sformatf("%s at %0t, expected %s",
                                                  trap_name(trap.cause, trap.pc, trap.value), $time,
                                                  trap_name(want.cause, want.pc, want.value)));
               end
            end
         end
         if (ras_error.valid) begin
            ras_events++;
            if (expected_ras.size() == 0) begin
               problems.push_back($sformatf("unexpected RERI event at %0t: %p", $time, ras_error));
            end else begin
               riscv_pkg::ras_error_t want;
               want = expected_ras.pop_front();
               if (ras_compared(ras_error) !== ras_compared(want))
                  problems.push_back($sformatf("RERI event at %0t: %p, expected %p", $time,
                                               ras_error, want));
            end
         end
         if (idle >= HANG_CYCLES) hang($sformatf("no retirement or trap for %0d cycles", idle));
      end
   end

   // Diagnostics and end-of-test checks
   function automatic void report();
      $display("Event summary: %0d retirements, %0d traps (%0d interrupts), %0d RERI events%s",
               retirements, traps, interrupts, ras_events, hung ? ", HUNG" : "");
      foreach (cause_count[cause]) begin
         string kind;
         kind = cause[31] ? "interrupt" : "exception";
         $display("  %s %0d: %0d", kind, cause[30:0], cause_count[cause]);
      end
      foreach (problems[n]) $display("  FAIL: %s", problems[n]);
      foreach (expected_traps[n])
         $display("  FAIL: expected %s never occurred",
                  trap_name(expected_traps[n].cause, expected_traps[n].pc, expected_traps[n].value));
      foreach (expected_ras[n]) $display("  FAIL: expected RERI event never occurred: %p", expected_ras[n]);
   endfunction

   // Ends the test as hung (no forward progress, or a test-level timeout).
   function automatic void hang(input string why);
      hung = 1;
      problems.push_back($sformatf("hang at %0t: %s; %s", $time, why,
                                   retirements ? $sformatf("last retired pc=%h", last_pc) : "nothing retired"));
      checked = 1;
      report();
      $fatal(1, "%m: test hung");
   endfunction

   // End-of-test check: passes only if every event was expected and every expected
   // event occurred.
   function automatic void check(input string name);
      checked = 1;
      if (problems.size() != 0 || expected_traps.size() != 0 || expected_ras.size() != 0) begin
         report();
         $fatal(1, "%s: trap/RERI events did not match expectations", name);
      end
      $display("%s events: %0d traps (%0d interrupts), %0d RERI events, all expected", name,
               traps, interrupts, ras_events);
   endfunction

   // Any other failure ($fatal elsewhere) still shows the event history.
   final if (!checked) report();
endmodule
