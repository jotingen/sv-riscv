module riscv_sv32_walk_tb;
   timeunit 1ns;
   timeprecision 1ps;
   logic clock = 0;
   always #5 clock = ~clock;

   logic reset = 1, req_ready;
   riscv_pkg::walk_req_t req = '0;
   riscv_pkg::walk_rsp_t rsp;
   logic pte_req_valid, pte_req_ready = 0;
   logic [31:0] pte_addr, pte = 0;
   logic pte_rsp_valid = 0, pte_rsp_error = 0;

   localparam logic [7:0] V = 8'h01, R = 8'h02, W = 8'h04, X = 8'h08,
                          U = 8'h10, A = 8'h40, D = 8'h80;
   riscv_sv32_walk dut (.*);

   // Walk stimulus and response helpers
   task automatic start_walk();
      if (!req_ready) $fatal(1, "walker not idle");
      req.valid = 1;
      @(negedge clock);
      req.valid = 0;
   endtask

   task automatic read_pte(input logic [31:0] addr, data, input logic error = 0);
      repeat (2) begin
         if (!pte_req_valid || pte_addr !== addr || req_ready)
            $fatal(1, "expected PTE read of %h, got %h (valid=%b)", addr, pte_addr, pte_req_valid);
         @(negedge clock);
      end
      pte_req_ready = 1;
      @(negedge clock);
      pte_req_ready = 0;
      if (pte_req_valid || rsp.valid) $fatal(1, "walker did not wait for read data");
      pte = data;
      pte_rsp_error = error;
      pte_rsp_valid = 1;
      @(negedge clock);
      pte_rsp_valid = 0;
   endtask

   // The one-cycle response arrives within two cycles of the last PTE.
   task automatic check_result(input logic page, access, megapage = 0,
                               input logic [31:0] leaf = 0);
      repeat (2) if (!rsp.valid) @(negedge clock);
      if (!rsp.valid || pte_req_valid
         || {rsp.page_fault, rsp.access_fault} !== {page, access}
         || (!page && !access && {rsp.megapage, rsp.pte} !== {megapage, leaf}))
         $fatal(1, "expected page/access=%b%b leaf=%b %h, got %b%b %b %h (valid=%b)",
                page, access, megapage, leaf, rsp.page_fault, rsp.access_fault,
                rsp.megapage, rsp.pte, rsp.valid);
      @(negedge clock);
      if (rsp.valid) $fatal(1, "response held for more than one cycle");
   endtask

   task automatic megapage(input logic [21:0] ppn, input logic [7:0] flags, input logic fault);
      start_walk();
      read_pte(32'h1000_1404, {ppn, 2'b00, flags});
      check_result(fault, 0, 1, {ppn, 2'b00, flags});
   endtask

   task automatic permitted(input logic [7:0] flags, input logic user, sum, mxr, fetch, store,
                            input logic expected);
      if (riscv_pkg::sv32_permitted(flags, user, sum, mxr, fetch, store) !== expected)
         $fatal(1, "sv32_permitted(%h, u=%b sum=%b mxr=%b f=%b s=%b) != %b",
                flags, user, sum, mxr, fetch, store, expected);
   endtask

   // Directed translation and permission cases
   initial begin
      req.va = 32'h4060_3456;
      req.root_ppn = 22'h10001;
      @(negedge clock);
      reset = 0;
      @(negedge clock);

      // Two-level walk to a 4 KiB leaf.
      start_walk();
      read_pte(32'h1000_1404, {22'h10002, 2'b00, V});
      read_pte(32'h1000_280c, {22'h120ab, 2'b00, V | R | W | U | A | D});
      check_result(0, 0, 0, {22'h120ab, 2'b00, V | R | W | U | A | D});
      req.root_ppn = 22'h10011;
      start_walk();
      read_pte(32'h1001_1404, {22'h10012, 2'b00, V});
      read_pte(32'h1001_280c, {22'h120cd, 2'b00, V | X | A});
      check_result(0, 0, 0, {22'h120cd, 2'b00, V | X | A});
      req.root_ppn = 22'h10001;

      megapage(22'h11000, V | R | A, 0);
      megapage(22'h11000, V | X, 0); // Permissions are the TLB's job
      megapage(22'h11001, V | R | A, 1); // Misaligned 4 MiB leaf
      megapage(22'h11000, V | W | X | A, 1); // Reserved W without R
      megapage(22'h11000, R | A, 1); // Not valid
      start_walk();
      read_pte(32'h1000_1404, {22'h10002, 2'b00, V | A}); // A is reserved in a pointer
      check_result(1, 0);

      start_walk();
      read_pte(32'h1000_1404, {22'h10002, 2'b00, V});
      read_pte(32'h1000_280c, {22'h10003, 2'b00, V}); // No level below this one
      check_result(1, 0);
      start_walk();
      read_pte(32'h1000_1404, 0, 1);
      check_result(0, 1);
      start_walk();
      read_pte(32'h1000_1404, {22'h110000, 2'b00, V}); // Pointer above 4 GiB
      check_result(0, 1);
      req.root_ppn = 22'h110001;
      start_walk();
      check_result(0, 1);

      // Permission checks applied by the TLBs.
      permitted(V | R | W | U | A | D, 1, 0, 0, 0, 1, 1);
      permitted(V | R | W | U | A, 1, 0, 0, 0, 1, 0); // Svade dirty fault
      permitted(V | R | U, 1, 0, 0, 0, 0, 0); // Svade accessed fault
      permitted(V | R | A, 1, 0, 0, 0, 0, 0); // User cannot access a supervisor page
      permitted(V | R | U | A, 0, 0, 0, 0, 0, 0); // SUM disabled
      permitted(V | R | U | A, 0, 1, 0, 0, 0, 1);
      permitted(V | X | U | A, 0, 1, 0, 1, 0, 0); // SUM doesn't allow S-mode fetch
      permitted(V | X | A, 0, 0, 0, 1, 0, 1);
      permitted(V | X | A, 0, 0, 0, 0, 0, 0);
      permitted(V | X | A, 0, 0, 1, 0, 0, 1); // MXR
      permitted(V | R | A | D, 0, 0, 0, 0, 1, 0); // No W

      $display("riscv_sv32_walk_tb passed");
      $finish;
   end
endmodule