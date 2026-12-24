// Randomized core simulation with Wishbone memory and RVFI checking.
import wishbone_pkg::*;

module tb ();
   logic                                                                             clock;
   logic                                                                             reset;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   logic bus_inst_fault, bus_data_fault;
   wishbone_pkg::bus_req_t [1:0] bus_req;
   wishbone_pkg::bus_rsp_t [1:0] bus_rsp;
   wishbone_pkg::bus_req_t [1:0] pending_req;
   logic [1:0] pending;
   int retired;

   assign bus_req[0] = bus_data_req;
   assign bus_req[1] = bus_inst_req;
   assign bus_data_rsp = bus_rsp[0];
   assign bus_inst_rsp = bus_rsp[1];

   logic               [riscv_pkg::REGISTER_PORTS-1:0]                               rvfi_valid;
   riscv_pkg::rvfi_t [                                riscv_pkg::REGISTER_PORTS-1:0] rvfi;
   logic               [                         15:0]                               rvfi_errcode;

   `include "instruction.svh"
   `include "memory.svh"

   //Memory
   memory mem = new();

   always_ff @(posedge clock) begin
      if (!mem.randomize()) $fatal(1, "mem randomization failed");
   end

   always_ff @(posedge clock) begin
      if (reset) begin
         bus_rsp <= '0;
         pending <= '0;
         pending_req <= '0;
         retired <= 0;
      end else begin
         if (bus_inst_fault || bus_data_fault) $fatal(1, "Wishbone fault");
         for (int i = 0; i < riscv_pkg::REGISTER_PORTS; i++) begin
            if (rvfi_valid[i]) retired <= retired + 1;
         end
         for (int i = 0; i < 2; i++) begin
            bus_rsp[i].Ack <= 1'b0;
            bus_rsp[i].Stall <= $urandom_range(0, 19) == 0;
            if (bus_req[i].Cyc && bus_req[i].Stb && !bus_rsp[i].Stall) begin
               if (pending[i]) $fatal(1, "Unexpected outstanding Wishbone request");
               if (bus_req[i].Adr[1:0] != 0)
                  $fatal(1, "Unaligned Wishbone request: %h", bus_req[i].Adr);
               pending_req[i] <= bus_req[i];
               pending[i] <= 1'b1;
            end
            if (pending[i] && $urandom_range(0, 1)) begin
               if (!bus_req[i].Cyc) $fatal(1, "Wishbone cycle ended before response");
               if (pending_req[i].We) begin
                  if (pending_req[i].Sel != 4'b1111)
                     $fatal(1, "Subword writes are not supported by this memory model");
                  mem.memory_write(pending_req[i].Adr, pending_req[i].Data);
               end else begin
                  bus_rsp[i].Data <= mem.memory_read(pending_req[i].Adr);
               end
               bus_rsp[i].Tga <= pending_req[i].Tga;
               bus_rsp[i].Tgd <= pending_req[i].Tgd;
               bus_rsp[i].Tgc <= pending_req[i].Tgc;
               bus_rsp[i].Ack <= 1'b1;
               pending[i] <= 1'b0;
            end
         end
      end
   end

   riscv_top DUT (.*);

   bind DUT.riscv_idu riscv_idu_assert riscv_idu_assert_inst (.*);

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

   //initial begin
   //   reset = 1;
   //   #50;
   //   #0 reset = 0;
   //end

   //After each pass, reset memory and restart
   int passes = 100;
   initial begin
      clock = 0;
      for (int pass = 0; pass < passes; pass++) begin
         reset = 1;
         for (int cycle = 0; cycle < 50; cycle++) begin
            mem.reset();
            #10;
         end
         #10;
         #0 reset = 0;
         #10000;
         if (retired == 0) $fatal(1, "No instructions retired");
      end
      $display("TB passed");
      $finish;
   end

endmodule : tb
