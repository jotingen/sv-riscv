// Directed and randomized tests for the pipelined L1 data cache: back-to-back
// hits at one Ack per cycle, a miss that stalls only the requests behind it,
// same-line store-to-load ordering, in-order responses against a reference
// model under random line-side stalls and latency, and flush/clean writeback
// (including maintenance requested while traffic is in flight).
`timescale 1ns / 1ps
module riscv_l1_cache_tb;
   localparam int LINES = 4;
   localparam int BYTES = 256;

   logic clock = 0;
   logic reset = 1;
   logic flush_start = 0;
   logic selective = 0;
   logic [31:4] clean_first = '0, clean_last = '0;
   logic flush_done, busy;
   wishbone_pkg::bus_req_t bus_req;
   wishbone_pkg::bus_rsp_t bus_rsp;
   logic [127:0] read_line;
   wishbone_pkg::dst_req_t line_req;
   wishbone_pkg::dst_rsp_t line_rsp;
   riscv_pkg::l1_cache_events_t events;

   riscv_l1_cache #(.LINES(LINES), .READ_ONLY(1'b0)) dut (.*);
   always #5 clock = ~clock;

   logic [7:0] mem [BYTES];
   logic [7:0] model [BYTES];
   wishbone_pkg::bus_req_t pending[$];
   logic [31:0] expect_data[$];
   bit expect_we[$];
   int errors = 0;
   longint unsigned cycle = 0;
   int gap_pct = 0, line_stall_pct = 0, line_delay_max = 0;
   int accepts = 0, acks = 0, stall_cycles = 0;
   longint unsigned first_accept, first_ack, last_ack;

   task automatic check(input bit condition, input string message);
      if (!condition) begin
         errors++;
         $error("%0d: %s", cycle, message);
      end
   endtask

   // ---------------------------------
   // Line memory with random stall/delay
   // ---------------------------------
   bit line_busy = 0;
   int line_delay;
   wishbone_pkg::dst_req_t line_held;
   always @(posedge clock) begin
      line_rsp.Ack <= 1'b0;
      line_rsp.Err <= 1'b0;
      line_rsp.Rty <= 1'b0;
      line_rsp.Stall <= $urandom_range(99) < line_stall_pct;
      if (reset) begin
         line_busy = 0;
         line_rsp.Stall <= 1'b0;
      end else if (line_busy) begin
         if (line_delay == 0) begin
            line_busy = 0;
            line_rsp.Ack <= 1'b1;
            for (int b = 0; b < 16; b++) begin
               line_rsp.Data[b*8+:8] <= mem[line_held.Adr[7:4]*16 + b];
               if (line_held.We) mem[line_held.Adr[7:4]*16 + b] = line_held.Data[b*8+:8];
            end
         end else line_delay--;
      end else if (line_req.Cyc && line_req.Stb && !line_rsp.Stall) begin
         check(line_req.Adr[3:0] == 0 && line_req.Adr < BYTES, $sformatf("bad line address %h", line_req.Adr));
         line_busy = 1;
         line_held = line_req;
         line_delay = $urandom_range(line_delay_max);
      end
   end

   // ---------------------------
   // Pipelined master and checker
   // ---------------------------
   always @(posedge clock) begin
      cycle++;
      if (reset) begin
         bus_req <= '0;
      end else begin
         if (bus_rsp.Err) check(0, "unexpected Err");
         if (bus_rsp.Ack) begin
            if (expect_data.size() == 0) check(0, "Ack with nothing outstanding");
            else begin
               logic [31:0] value;
               bit we;
               value = expect_data.pop_front();
               we = expect_we.pop_front();
               if (!we) check(bus_rsp.Data == value, $sformatf("read data %h, expected %h", bus_rsp.Data, value));
               if (acks == 0) first_ack = cycle;
               last_ack = cycle;
               acks++;
            end
         end
         if (bus_req.Stb && bus_rsp.Stall) stall_cycles++;
         if (bus_req.Stb && !bus_rsp.Stall) begin
            logic [31:0] value;
            if (accepts == 0) first_accept = cycle;
            accepts++;
            for (int lane = 0; lane < 4; lane++) begin
               value[lane*8+:8] = model[bus_req.Adr[7:2]*4 + lane];
               if (bus_req.We && bus_req.Sel[lane]) model[bus_req.Adr[7:2]*4 + lane] = bus_req.Data[lane*8+:8];
            end
            expect_data.push_back(value);
            expect_we.push_back(bus_req.We);
            void'(pending.pop_front());
         end
         if (!(bus_req.Stb && bus_rsp.Stall)) begin
            bus_req.Stb <= 1'b0;
            if (pending.size() != 0 && $urandom_range(99) >= gap_pct) begin
               bus_req <= pending[0];
               bus_req.Cyc <= 1'b1;
               bus_req.Stb <= 1'b1;
            end
         end
         bus_req.Cyc <= 1'b1;
      end
   end

   function automatic wishbone_pkg::bus_req_t request(input logic we, input logic [31:0] adr,
                                                      input logic [31:0] data, input logic [3:0] sel);
      wishbone_pkg::bus_req_t req;
      req = '0;
      req.We = we;
      req.Adr = adr;
      req.Data = data;
      req.Sel = sel;
      return req;
   endfunction

   task automatic wait_idle();
      while (pending.size() != 0 || expect_data.size() != 0 || bus_req.Stb) @(posedge clock);
   endtask

   task automatic reset_counts();
      accepts = 0;
      acks = 0;
      stall_cycles = 0;
   endtask

   task automatic maintain(input bit sel, input logic [31:4] first, input logic [31:4] last);
      selective = sel;
      clean_first = first;
      clean_last = last;
      flush_start = 1;
      @(posedge clock);
      flush_start = 0;
      while (!flush_done) @(posedge clock);
   endtask

   task automatic check_memory(input int first_line, input int last_line, input string message);
      for (int a = first_line * 16; a < (last_line + 1) * 16; a++)
         check(mem[a] == model[a], $sformatf("%s: memory[%0h]=%h, expected %h", message, a, mem[a], model[a]));
   endtask

   initial begin
      for (int a = 0; a < BYTES; a++) begin
         mem[a] = 8'($urandom);
         model[a] = mem[a];
      end
      repeat (3) @(posedge clock);
      reset = 0;
      @(posedge clock);
      while (busy) @(posedge clock);

      // Back-to-back hits, including a store followed by loads of the same word.
      pending.push_back(request(0, 32'h00, 0, 4'hF));
      wait_idle();
      reset_counts();
      for (int i = 0; i < 4; i++) begin
         pending.push_back(request(0, 32'(i * 4), 0, 4'hF));
         pending.push_back(request(1, 32'(i * 4), 32'h1111_0000 * i + 32'h55, 4'(1 << i)));
         pending.push_back(request(0, 32'(i * 4), 0, 4'hF));
      end
      wait_idle();
      check(stall_cycles == 0, $sformatf("hits stalled for %0d cycles", stall_cycles));
      check(first_ack - first_accept == 2, $sformatf("hit latency %0d", first_ack - first_accept));
      check(last_ack - first_ack == 11, $sformatf("12 hits answered over %0d cycles", last_ack - first_ack + 1));

      // A miss accepts the request behind it, then stalls only later requests.
      reset_counts();
      pending.push_back(request(0, 32'h40, 0, 4'hF));
      pending.push_back(request(0, 32'h44, 0, 4'hF));
      pending.push_back(request(0, 32'h08, 0, 4'hF));
      wait_idle();
      check(stall_cycles != 0, "requests behind a miss were not stalled");

      // A dirty victim: store to line 1, then evict it through the same index.
      pending.push_back(request(1, 32'h10, 32'hDEAD_BEEF, 4'hF));
      pending.push_back(request(0, 32'h50, 0, 4'hF));
      pending.push_back(request(0, 32'h10, 0, 4'hF));
      wait_idle();
      check_memory(1, 1, "victim writeback");

      // Randomized traffic with maintenance requested in flight.
      gap_pct = 30;
      line_stall_pct = 30;
      line_delay_max = 3;
      fork
         begin
            for (int n = 0; n < 20000; n++) begin
               logic we;
               logic [3:0] sel;
               we = $urandom_range(1);
               sel = we ? 4'($urandom_range(1, 15)) : 4'hF;
               pending.push_back(request(we, {24'b0, 6'($urandom), 2'b00}, $urandom, sel));
               if ($urandom_range(3) == 0) while (pending.size() > 4) @(posedge clock);
            end
            wait_idle();
         end
         begin
            repeat (40) begin
               logic [31:4] first;
               repeat ($urandom_range(50, 400)) @(posedge clock);
               first = 28'($urandom_range(15));
               maintain($urandom_range(1), first, first + 28'($urandom_range(15 - int'(first))));
            end
         end
      join
      for (int line = 0; line < 16; line += 5) begin
         maintain(1, 28'(line), 28'(line + 2 > 15 ? 15 : line + 2));
         check_memory(line, line + 2 > 15 ? 15 : line + 2, "selective clean");
      end
      maintain(0, '0, '0);
      check_memory(0, 15, "flush");
      // Clean lines stay valid; flushed lines refill with the written data.
      gap_pct = 0;
      for (int a = 0; a < BYTES; a += 4) pending.push_back(request(0, 32'(a), 0, 4'hF));
      wait_idle();

      if (errors != 0) $fatal(1, "riscv_l1_cache_tb failed with %0d errors", errors);
      $display("riscv_l1_cache_tb passed");
      $finish;
   end

   initial begin
      #20ms;
      $fatal(1, "riscv_l1_cache_tb timed out");
   end
endmodule
