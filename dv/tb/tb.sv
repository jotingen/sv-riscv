// Randomized core simulation with Wishbone memory and RVFI checking.
`timescale 1ns / 1ps
import wishbone_pkg::*;

module tb ();
   localparam int PASSES = 100;
   localparam int RETIREMENTS_PER_PASS = 128;
   localparam int MAX_CYCLES_PER_PASS = 4000;
   logic clock = 0;
   logic reset = 1;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   logic bus_inst_fault, bus_data_fault;
   logic unsupported_instruction;
   logic irq_software = 0;
   logic irq_timer = 0;
   logic irq_external = 0;
   logic irq_supervisor_external = 0;
   logic [63:0] mtime = '0;
   riscv_pkg::ras_error_t ras_error;
   wishbone_pkg::bus_req_t [1:0] bus_req;
   wishbone_pkg::bus_rsp_t [1:0] bus_rsp;
   wishbone_pkg::bus_req_t [1:0] pending_req;
   logic [1:0] pending;
   int retired;
   int pass;
   int compressed = 0, loads = 0, redirects = 0;

   // Bus model connections
   assign bus_req[0] = bus_data_req;
   assign bus_req[1] = bus_inst_req;
   assign bus_data_rsp = bus_rsp[0];
   assign bus_inst_rsp = bus_rsp[1];

   logic               [riscv_pkg::REGISTER_PORTS-1:0]                               rvfi_valid;
   riscv_pkg::rvfi_t [                                riscv_pkg::REGISTER_PORTS-1:0] rvfi;
   logic               [                         15:0]                               rvfi_errcode;

   `include "instruction.svh"
   `include "memory.svh"

   memory mem = new();

   // Bus transactions and RVFI checking
   always @(posedge clock) begin
      if (reset) begin
         bus_rsp <= '0;
         pending <= '0;
         pending_req <= '0;
         retired <= 0;
      end else begin
         // Traps, faults, and RERI events are recorded by the event checker; the random
         // program expects none, so any one fails the end-of-test check.
         if (rvfi_valid[0]) begin
            if (rvfi[0].trap)
               $display("Pass %0d: trap at %h: %h (%s)",
                        pass, rvfi[0].pc_rdata, rvfi[0].insn, mem.inst.disasm(rvfi[0].insn));
            retired <= retired + 1;
            if (rvfi[0].insn[1:0] != 2'b11) compressed <= compressed + 1;
            if (rvfi[0].mem_rmask != 0) loads <= loads + 1;
            // A non-sequential next pc is a redirect (only branches can redirect here).
            if (rvfi[0].pc_wdata != rvfi[0].pc_rdata + (rvfi[0].insn[1:0] == 2'b11 ? 4 : 2))
               redirects <= redirects + 1;
         end
         // Port 0 is data, port 1 is fetch. Each port allows one outstanding request, stalls
         // 1 cycle in 20, and acknowledges with a 50% chance per cycle once accepted.
         for (int i = 0; i < 2; i++) begin
            bus_rsp[i].Ack <= 1'b0;
            bus_rsp[i].Stall <= $urandom_range(19, 0) == 0;
            if (bus_req[i].Cyc && bus_req[i].Stb && !bus_rsp[i].Stall) begin
               if (pending[i]) $fatal(1, "Unexpected outstanding Wishbone request");
               if (bus_req[i].Adr[1:0] != 0)
                  $fatal(1, "Unaligned Wishbone request: %h", bus_req[i].Adr);
               pending_req[i] <= bus_req[i];
               pending[i] <= 1'b1;
            end
            if (pending[i] && $urandom_range(1, 0)) begin
               if (!bus_req[i].Cyc) $fatal(1, "Wishbone cycle ended before response");
               if (pending_req[i].We) $fatal(1, "Unexpected write in randomized read-only program");
               bus_rsp[i].Data <= mem.memory_read(pending_req[i].Adr, i == 1);
               bus_rsp[i].Tga <= pending_req[i].Tga;
               bus_rsp[i].Tgd <= pending_req[i].Tgd;
               bus_rsp[i].Tgc <= pending_req[i].Tgc;
               bus_rsp[i].Ack <= 1'b1;
               pending[i] <= 1'b0;
            end
         end
      end
   end

   riscv_top DUT (.bus_inst_line_valid(1'b0), .bus_inst_line_data('0), .line_inst_req(), .line_inst_rsp('0), .line_data_req(), .line_data_rsp('0),
      .cache_flush_start(1'b0), .cache_flush_done(), .cache_clean_start(1'b0),
      .cache_clean_first('0), .cache_clean_last('0), .cache_clean_done(), .l1_events(), .*);

   bind riscv_top riscv_assert riscv_assert_inst (.*);

   riscv_event_checker events (
      .clock,
      .reset,
      .trap        (DUT.trap),
      .ras_error,
      .retire_valid(rvfi_valid[0]),
      .retire_pc   (rvfi[0].pc_rdata)
   );

   riscv_rvfimon rvfimon (
      .clock,
      .reset,
      .rvfi_valid     ({rvfi_valid[2:0]}),
      .rvfi_order     ({rvfi[2].order, rvfi[1].order, rvfi[0].order}),
      .rvfi_insn      ({rvfi[2].insn, rvfi[1].insn, rvfi[0].insn}),
      .rvfi_trap      ({rvfi[2].trap, rvfi[1].trap, rvfi[0].trap}),
      .rvfi_halt      ({rvfi[2].halt, rvfi[1].halt, rvfi[0].halt}),
      .rvfi_intr      ({rvfi[2].intr, rvfi[1].intr, rvfi[0].intr}),
      .rvfi_mode      ({rvfi[2].mode, rvfi[1].mode, rvfi[0].mode}),
      .rvfi_rs1_addr  ({rvfi[2].rs1_addr, rvfi[1].rs1_addr, rvfi[0].rs1_addr}),
      .rvfi_rs2_addr  ({rvfi[2].rs2_addr, rvfi[1].rs2_addr, rvfi[0].rs2_addr}),
      .rvfi_rs1_rdata ({rvfi[2].rs1_rdata, rvfi[1].rs1_rdata, rvfi[0].rs1_rdata}),
      .rvfi_rs2_rdata ({rvfi[2].rs2_rdata, rvfi[1].rs2_rdata, rvfi[0].rs2_rdata}),
      .rvfi_rd_addr   ({rvfi[2].rd_addr, rvfi[1].rd_addr, rvfi[0].rd_addr}),
      .rvfi_rd_wdata  ({rvfi[2].rd_wdata, rvfi[1].rd_wdata, rvfi[0].rd_wdata}),
      .rvfi_pc_rdata  ({rvfi[2].pc_rdata, rvfi[1].pc_rdata, rvfi[0].pc_rdata}),
      .rvfi_pc_wdata  ({rvfi[2].pc_wdata, rvfi[1].pc_wdata, rvfi[0].pc_wdata}),
      .rvfi_mem_addr  ({rvfi[2].mem_addr, rvfi[1].mem_addr, rvfi[0].mem_addr}),
      .rvfi_mem_rmask ({rvfi[2].mem_rmask, rvfi[1].mem_rmask, rvfi[0].mem_rmask}),
      .rvfi_mem_wmask ({rvfi[2].mem_wmask, rvfi[1].mem_wmask, rvfi[0].mem_wmask}),
      .rvfi_mem_rdata ({rvfi[2].mem_rdata, rvfi[1].mem_rdata, rvfi[0].mem_rdata}),
      .rvfi_mem_wdata ({rvfi[2].mem_wdata, rvfi[1].mem_wdata, rvfi[0].mem_wdata}),
      .rvfi_mem_extamo({rvfi[2].mem_extamo, rvfi[1].mem_extamo, rvfi[0].mem_extamo}),
      .errcode        (rvfi_errcode)
   );

   bind rvfimon riscv_rvfimon_assert riscv_rvfimon_assert_inst (.*);

   always #10 clock = ~clock;

   // Randomized program run control
   initial begin
      // Each pass resets the core into a fresh random program and runs until a fixed
      // number of retirements; the totals then confirm every stimulus class occurred.
      for (pass = 0; pass < PASSES; pass++) begin
         reset = 1;
         mem.reset(RETIREMENTS_PER_PASS);
         repeat (2) @(negedge clock);
         reset = 0;
         for (int cycle = 0; cycle < MAX_CYCLES_PER_PASS && retired < RETIREMENTS_PER_PASS; cycle++)
            @(negedge clock);
         if (retired != RETIREMENTS_PER_PASS)
            events.hang($sformatf("pass %0d timed out after %0d retirements", pass, retired));
         if (rvfi_errcode !== 0) $fatal(1, "RVFI error %h at end of pass %0d", rvfi_errcode, pass);
      end
      if (compressed == 0 || compressed == PASSES * RETIREMENTS_PER_PASS || loads == 0 || redirects == 0)
         $fatal(1, "Missing randomized stimulus: %0d compressed, %0d loads, %0d redirects",
                compressed, loads, redirects);
      events.check("tb");
      $display("tb passed (%0d passes, %0d retirements; %0d compressed, %0d loads, %0d redirects)",
               PASSES, PASSES * RETIREMENTS_PER_PASS, compressed, loads, redirects);
      $finish;
   end

endmodule : tb
