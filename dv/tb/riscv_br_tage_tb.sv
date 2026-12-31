`timescale 1ns / 1ps
module riscv_br_tage_tb;
   logic clock = 0, reset = 1, invalidate = 0;
   logic [31:0] pc = 'h200, insn = 'h00000463;
   riscv_pkg::br_update_t update = '0;
   riscv_pkg::br_prediction_t prediction;
   logic fallthrough, same_line;
   // Lookups are registered from next_pc; the tests hold pc steady.
   wire [31:0] next_pc = pc;
   riscv_br_tage dut (.uses_lookup(), .*);
   always #5 clock = ~clock;

   // Training helpers
   task automatic train(input logic [31:0] addr,
                        input logic [11:0] hist, input logic guess, taken);
      update =
         '{
            conditional: 1'b1, pc: addr, history: hist, predicted_taken: guess,
            taken: taken, default: '0
         };
      @(negedge clock);
      update = '0;
      // Training reads are registered; let each write land before the next read.
      @(negedge clock);
   endtask

   task automatic set_history(input logic [11:0] hist);
      for (int i = 11; i >= 0; i--) train('h24a, '0, hist[i], hist[i]);
      @(negedge clock);
   endtask

   // Direction and target prediction cases
   initial begin
      @(negedge clock);
      reset = 0;
      if (prediction.taken) $fatal(1, "cold branch should not be taken");

      // Direction prediction
      // Same PC and low four history bits, opposite outcomes. The long tagged
      // entry must override the short one only at its trained history.
      train('h200, 'h000, 0, 1);
      if (prediction.taken) $fatal(1, "lookup saw a same-edge training write");
      train('h200, 'h000, 1, 0);
      repeat (6) train('h200, 'h400, 1, 1);
      repeat (6) train('h200, 'h000, 0, 0);
      repeat (4) train('h280, 'h000, 0, 0); // Saturate the shared base entry not-taken.
      set_history('h400);
      if (!prediction.taken || prediction.target != 'h208) $fatal(1, "short-history prediction");
      set_history('h000);
      if (prediction.taken) $fatal(1, "long history did not override the short entry");

      // Indirect target lookup and invalidation
      insn = 32'h00010067; // jalr x0,x2,0
      update = '{indirect: 1'b1, pc: 'h200, target: 'h316, default: '0};
      @(negedge clock);
      update = '0;
      @(negedge clock);
      if (!prediction.taken || prediction.target != 'h316) $fatal(1, "missing indirect target");
      pc = 'h220; // Same BTB index, different full PC tag.
      @(negedge clock);
      if (prediction.taken) $fatal(1, "BTB alias used");
      @(negedge clock);
      pc = 'h200;
      invalidate = 1;
      @(negedge clock);
      invalidate = 0;
      if (prediction.taken) $fatal(1, "BTB survived invalidation");
      // Direct targets and line replay
      insn = 32'h00000463; // beq x0,x0,+8
      #1;
      if (!same_line) $fatal(1, "same-line target not detected");
      pc = 'h20c;
      #1;
      if (same_line) $fatal(1, "cross-line target reported as same line");
      insn = 32'h0000a009; // c.j +2
      #1;
      if (!prediction.taken || prediction.target != 'h20e || !fallthrough || !same_line)
         $fatal(1, "compressed sequential target");
      pc = 'h210;
      insn = 32'h0000bffd; // c.j -2
      #1;
      if (!prediction.taken || prediction.target != 'h20e || fallthrough || same_line)
         $fatal(1, "compressed backward target");
      $display("riscv_br_tage_tb passed");
      $finish;
   end
endmodule
