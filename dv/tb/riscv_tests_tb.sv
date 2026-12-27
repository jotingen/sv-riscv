// Harness for riscv-tests p-environment programs: loads a byte hex image into a shared
// memory behind both Wishbone ports and finishes when the program writes tohost.
// Plusargs: +hex=<file> +tohost=<hex address> [+entry=<hex address>] [+name=<test>]
// [+timeout=<cycles>] [+trace]. An entry point away from RESET_PC gets a JAL trampoline.
// Bare-metal programs can use +console=<hex address> and +strict-traps.
`timescale 1ns / 1ps

module riscv_tests_tb
`ifdef EXTERNAL_CLOCK
   (input logic clock)
`endif
   ;
   localparam int MEMORY_BYTES = 1 << 18;

`ifndef EXTERNAL_CLOCK
   logic clock = 0;
   always #5 clock = ~clock;
`endif
   logic reset = 1;
   bit reset_edge_seen = 0;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   wishbone_pkg::bus_req_t bus_req [2];
   wishbone_pkg::bus_rsp_t bus_rsp [2];
   logic bus_inst_fault, bus_data_fault;
   logic unsupported_instruction;
   logic irq_software = 0;
   logic irq_timer = 0;
   logic irq_external = 0;
   logic irq_supervisor_external = 0;
   logic [63:0] mtime = '0;
   riscv_pkg::ras_error_t ras_error;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;

   logic [7:0] memory [0:MEMORY_BYTES-1];
   logic [31:0] tohost;
   logic [31:0] console;
   bit console_enabled;
   logic [31:0] entry = riscv_pkg::RESET_PC;
   logic [31:0] offset, jump;
   string hex, name;
   longint unsigned timeout = 200000;
   longint unsigned cycles = 0;
   longint unsigned retired = 0;
   logic trace = 0;

   riscv_top dut (.*);
   bind riscv_top riscv_assert riscv_assert_inst (.*);
   // The programs check their own traps, so traps are only recorded; RERI events and
   // hangs still fail.
   riscv_event_checker #(.HANG_CYCLES(20000)) events (
      .clock(clock), .reset(reset), .trap(dut.trap), .ras_error(ras_error),
      .retire_valid(rvfi_valid[0]), .retire_pc(rvfi[0].pc_rdata)
   );
   assign bus_req[0] = bus_data_req;
   assign bus_req[1] = bus_inst_req;
   assign bus_data_rsp = bus_rsp[0];
   assign bus_inst_rsp = bus_rsp[1];

   always @(negedge clock) begin
      if (reset_edge_seen)
         reset <= 0;
      else
         reset_edge_seen <= 1;
   end

   function automatic logic mapped(input logic [31:0] addr);
      return addr < MEMORY_BYTES;
   endfunction

   // riscv-tests tohost protocol: 1 means pass; any other nonzero value is
   // (failing test number << 1) | 1.
   task automatic finish_test(input logic [31:0] value);
      if (value == 1) begin
         events.check(name);
         $display("riscv_tests_tb %s passed (%0d retirements, %0d cycles)", name, retired, cycles);
         $finish;
      end else
         $fatal(1, "%s failed: test %0d (tohost=%h)", name, value >> 1, value);
   endtask

   always @(posedge clock) begin
      if (reset) begin
         bus_rsp[0] <= '0;
         bus_rsp[1] <= '0;
      end else begin
         // Zero-wait-state memory shared by both ports; unmapped addresses return ERR.
         // Writes are blocking so a same-cycle fetch on port 1 sees a port 0 store.
         for (int port = 0; port < 2; port++) begin
            logic [31:0] base;
            base = {bus_req[port].Adr[31:2], 2'b00};
            bus_rsp[port].Ack <= 1'b0;
            bus_rsp[port].Err <= 1'b0;
            if (bus_req[port].Cyc && bus_req[port].Stb) begin
               if (!mapped(base)) begin
                  bus_rsp[port].Err <= 1'b1;
               end else begin
                  bus_rsp[port].Ack <= 1'b1;
                  for (int lane = 0; lane < 4; lane++) begin
                     bus_rsp[port].Data[8*lane+:8] <= memory[base + lane];
                     if (bus_req[port].We && bus_req[port].Sel[lane])
                        memory[base + lane] = bus_req[port].Data[8*lane+:8];
                  end
                  if (port == 0 && bus_req[port].We && base == tohost && bus_req[port].Data != 0)
                     finish_test(bus_req[port].Data);
                  if (console_enabled && port == 0 && bus_req[port].We &&
                      base == console && bus_req[port].Sel[0])
                     $write("%c", bus_req[port].Data[7:0]);
               end
            end
         end
         mtime <= mtime + 1;
         cycles++;
         if (rvfi_valid[0]) begin
            retired++;
            if (trace)
               $display("%0d pc=%h insn=%h rd=x%0d=%h trap=%b next=%h", retired, rvfi[0].pc_rdata,
                        rvfi[0].insn, rvfi[0].rd_addr, rvfi[0].rd_wdata, rvfi[0].trap, rvfi[0].pc_wdata);
         end
         if (cycles > timeout)
            events.hang($sformatf("%s: timeout after %0d cycles, %0d retirements", name, cycles, retired));
      end
   end

   initial begin
      events.allow_traps = !$test$plusargs("strict-traps");
      foreach (memory[n]) memory[n] = 0;
      if (!$value$plusargs("hex=%s", hex)) $fatal(1, "missing +hex=<file>");
      if (!$value$plusargs("tohost=%h", tohost)) $fatal(1, "missing +tohost=<address>");
      console_enabled = $value$plusargs("console=%h", console);
      if (!$value$plusargs("name=%s", name)) name = hex;
      void'($value$plusargs("timeout=%d", timeout));
      trace = $test$plusargs("trace");
      $readmemh(hex, memory);
      void'($value$plusargs("entry=%h", entry));
      if (entry != riscv_pkg::RESET_PC) begin
         // Place "jal x0, entry" at the reset vector; J-type immediate is scrambled as
         // imm[20|10:1|11|19:12].
         offset = entry - riscv_pkg::RESET_PC;
         jump = {offset[20], offset[10:1], offset[11], offset[19:12], 5'd0, 7'h6f};
         for (int lane = 0; lane < 4; lane++) memory[riscv_pkg::RESET_PC + lane] = jump[8*lane+:8];
      end
   end
endmodule
