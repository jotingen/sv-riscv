// In-order dependencies, delayed memory, FENCE, mixed-width calls/returns, and trap fetch.
`timescale 1ns / 1ps
module riscv_pipeline_tb;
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
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;
   logic [15:0] rvfi_errcode;
   integer retired = 0;
   integer data_delay = 0;
   integer data_requests = 0;

   riscv_top dut (.bus_inst_line_valid(1'b0), .bus_inst_line_data('0), .line_inst_req(), .line_inst_rsp('0), .line_data_req(), .line_data_rsp('0),
      .cache_flush_start(1'b0), .cache_flush_done(), .cache_clean_start(1'b0),
      .cache_clean_first('0), .cache_clean_last('0), .cache_clean_done(), .l1_events(), .*);
   bind riscv_top riscv_assert riscv_assert_inst (.*);
   riscv_event_checker events (
      .clock(clock), .reset(reset), .trap(dut.trap), .ras_error(ras_error),
      .retire_valid(rvfi_valid[0]), .retire_pc(rvfi[0].pc_rdata)
   );
   riscv_rvfimon monitor (
      .clock(clock),
      .reset(reset),
      .rvfi_valid(rvfi_valid),
      .rvfi_order({rvfi[2].order, rvfi[1].order, rvfi[0].order}),
      .rvfi_insn({rvfi[2].insn, rvfi[1].insn, rvfi[0].insn}),
      .rvfi_trap({rvfi[2].trap, rvfi[1].trap, rvfi[0].trap}),
      .rvfi_halt({rvfi[2].halt, rvfi[1].halt, rvfi[0].halt}),
      .rvfi_intr({rvfi[2].intr, rvfi[1].intr, rvfi[0].intr}),
      .rvfi_mode({rvfi[2].mode, rvfi[1].mode, rvfi[0].mode}),
      .rvfi_rs1_addr({rvfi[2].rs1_addr, rvfi[1].rs1_addr, rvfi[0].rs1_addr}),
      .rvfi_rs2_addr({rvfi[2].rs2_addr, rvfi[1].rs2_addr, rvfi[0].rs2_addr}),
      .rvfi_rs1_rdata({rvfi[2].rs1_rdata, rvfi[1].rs1_rdata, rvfi[0].rs1_rdata}),
      .rvfi_rs2_rdata({rvfi[2].rs2_rdata, rvfi[1].rs2_rdata, rvfi[0].rs2_rdata}),
      .rvfi_rd_addr({rvfi[2].rd_addr, rvfi[1].rd_addr, rvfi[0].rd_addr}),
      .rvfi_rd_wdata({rvfi[2].rd_wdata, rvfi[1].rd_wdata, rvfi[0].rd_wdata}),
      .rvfi_pc_rdata({rvfi[2].pc_rdata, rvfi[1].pc_rdata, rvfi[0].pc_rdata}),
      .rvfi_pc_wdata({rvfi[2].pc_wdata, rvfi[1].pc_wdata, rvfi[0].pc_wdata}),
      .rvfi_mem_addr({rvfi[2].mem_addr, rvfi[1].mem_addr, rvfi[0].mem_addr}),
      .rvfi_mem_rmask({rvfi[2].mem_rmask, rvfi[1].mem_rmask, rvfi[0].mem_rmask}),
      .rvfi_mem_wmask({rvfi[2].mem_wmask, rvfi[1].mem_wmask, rvfi[0].mem_wmask}),
      .rvfi_mem_rdata({rvfi[2].mem_rdata, rvfi[1].mem_rdata, rvfi[0].mem_rdata}),
      .rvfi_mem_wdata({rvfi[2].mem_wdata, rvfi[1].mem_wdata, rvfi[0].mem_wdata}),
      .rvfi_mem_extamo({rvfi[2].mem_extamo, rvfi[1].mem_extamo, rvfi[0].mem_extamo}),
      .errcode(rvfi_errcode)
   );
   always #5 clock = ~clock;

   // Program image by word address. Mixed-width code from 0x228 packs halfword-aligned
   // instructions across word boundaries; the comments name each word's halves.
   // Pipeline test program
   function automatic logic [31:0] instruction(input logic [31:0] addr);
      case (addr)
         32'h000: instruction = 32'h06054605;  // trap handler: c.li x12,1; c.addi x12,1
         32'h200: instruction = 32'h00500093;  // addi x1,x0,5
         32'h204: instruction = 32'h00308113;  // addi x2,x1,3
         32'h208: instruction = 32'h001101b3;  // add x3,x2,x1
         32'h20c: instruction = 32'h00002203;  // lw x4,0(x0)
         32'h210: instruction = 32'h003202b3;  // add x5,x4,x3
         32'h214: instruction = 32'h00528463;  // beq x5,x5,+8
         32'h218: instruction = 32'h06300313;  // skipped
         32'h21c: instruction = 32'h00128313;  // addi x6,x5,1
         32'h220: instruction = 32'h00602023;  // sw x6,0(x0)
         32'h224: instruction = 32'h0ff0000f;  // fence iorw,iorw
         32'h228: instruction = 32'h84932821;  // c.jal 0x240; low half addi x9,x1,1
         32'h22c: instruction = 32'h006f0010;  // high half addi; low half jal x0,0x248
         32'h230: instruction = 32'h000001a0;  // high half jal; skipped illegal
         32'h240: instruction = 32'h00018082;  // c.jr x1
         32'h248: instruction = 32'h02708513;  // addi x10,x1,39 => 0x251
         32'h24c: instruction = 32'h000505e7;  // jalr x11,0(x10) => 0x250
         32'h250: instruction = 32'h00730385;  // c.addi x7,1; low half ecall
         32'h254: instruction = 32'h00010000;  // high half ecall; c.nop
         default: instruction = 32'h00000013;
      endcase
   endfunction

   // Bus responses and in-order retirement checks
   always_ff @(posedge clock) begin
      if (reset) begin
         bus_inst_rsp <= '0;
         bus_data_rsp <= '0;
         data_delay <= 0;
         data_requests <= 0;
      end else begin
         bus_inst_rsp.Ack <= 1'b0;
         bus_data_rsp.Ack <= 1'b0;
         if (bus_inst_req.Cyc && bus_inst_req.Stb) begin
            bus_inst_rsp.Data <= instruction(bus_inst_req.Adr);
            bus_inst_rsp.Ack <= 1'b1;
         end
         // Expected data traffic: the LW at 0x20c then the SW at 0x220, both to address 0.
         // Each response is delayed five cycles and nothing may retire meanwhile.
         if (bus_data_req.Cyc && bus_data_req.Stb) begin
            if (bus_data_req.Adr != 0) $fatal(1, "unexpected data address");
            case (data_requests)
               0: if (bus_data_req.We || bus_data_req.Sel != 15) $fatal(1, "incorrect load");
               1: if (!bus_data_req.We || bus_data_req.Data != 24 || bus_data_req.Sel != 15)
                  $fatal(1, "incorrect store");
               default: $fatal(1, "unexpected data request after store");
            endcase
            if (data_delay != 0) $fatal(1, "request while waiting for memory");
            data_requests <= data_requests + 1;
            data_delay <= 1;
         end
         if (data_delay != 0 && rvfi_valid != '0)
            $fatal(1, "retired before the data response");
         if (data_delay > 0 && data_delay < 5) begin
            data_delay <= data_delay + 1;
         end else if (data_delay == 5) begin
            bus_data_rsp.Data <= 32'd10;
            bus_data_rsp.Ack <= 1'b1;
            data_delay <= 0;
         end
         if (rvfi_errcode !== 0) $fatal(1, "RVFI monitor error %h", rvfi_errcode);
         if (rvfi_valid[0]) begin
            // Expected values follow the program in instruction(), indexed by retirement.
            if (rvfi[0].order != retired) $fatal(1, "retirement order mismatch");
            case (retired)
               0: if (rvfi[0].rd_addr != 1 || rvfi[0].rd_wdata != 5) $fatal(1, "x1");
               1: if (rvfi[0].rd_addr != 2 || rvfi[0].rd_wdata != 8) $fatal(1, "x2 dependency");
               2: if (rvfi[0].rd_addr != 3 || rvfi[0].rd_wdata != 13) $fatal(1, "x3 dependency");
               3: if (rvfi[0].rd_addr != 4 || rvfi[0].rd_wdata != 10) $fatal(1, "load");
               4: if (rvfi[0].rd_addr != 5 || rvfi[0].rd_wdata != 23) $fatal(1, "load dependency");
               5: if (rvfi[0].pc_rdata != 'h214 || rvfi[0].pc_wdata != 'h21c) $fatal(1, "branch");
               6: begin
                  if (rvfi[0].pc_rdata != 'h21c || rvfi[0].rd_addr != 6 || rvfi[0].rd_wdata != 24)
                     $fatal(1, "branch flush");
               end
               7: if (rvfi[0].mem_wmask != 15 || rvfi[0].mem_wdata != 24)
                  $fatal(1, "store retirement");
               8: begin
                  if (data_requests != 2 || bus_data_req.Cyc
                     || rvfi[0].insn != 'h0ff0000f || rvfi[0].trap
                     || rvfi[0].pc_rdata != 'h224 || rvfi[0].pc_wdata != 'h228
                     || rvfi[0].rd_addr != 0 || rvfi[0].mem_rmask != 0 || rvfi[0].mem_wmask != 0)
                     $fatal(1, "FENCE did not retire after the store without side effects");
               end
               9: if (rvfi[0].pc_rdata != 'h228 || rvfi[0].pc_wdata != 'h240
                     || rvfi[0].rd_addr != 1 || rvfi[0].rd_wdata != 'h22a)
                  $fatal(1, "compressed call");
               10: if (rvfi[0].pc_rdata != 'h240 || rvfi[0].pc_wdata != 'h22a || rvfi[0].rd_addr != 0)
                  $fatal(1, "compressed return pc=%h next=%h rd=%0d", rvfi[0].pc_rdata,
                     rvfi[0].pc_wdata, rvfi[0].rd_addr);
               11: if (rvfi[0].pc_rdata != 'h22a || rvfi[0].rd_addr != 9 || rvfi[0].rd_wdata != 'h22b)
                  $fatal(1, "cross-word instruction/link dependency");
               12: if (rvfi[0].pc_rdata != 'h22e || rvfi[0].pc_wdata != 'h248 || rvfi[0].rd_addr != 0)
                  $fatal(1, "jump");
               13: if (rvfi[0].rd_addr != 10 || rvfi[0].rd_wdata != 'h251)
                  $fatal(1, "indirect jump target");
               14: if (rvfi[0].pc_wdata != 'h250 || rvfi[0].rd_addr != 11 || rvfi[0].rd_wdata != 'h250)
                  $fatal(1, "indirect jump/link");
               15: if (rvfi[0].pc_rdata != 'h250 || rvfi[0].rd_addr != 7 || rvfi[0].rd_wdata != 1)
                  $fatal(1, "compressed read-modify-write");
               16: if (rvfi[0].pc_rdata != 'h252 || !rvfi[0].trap || rvfi[0].pc_wdata != 0)
                  $fatal(1, "system trap");
               17: begin
                  if (rvfi[0].pc_rdata != 0 || !rvfi[0].intr
                     || rvfi[0].rd_addr != 12 || rvfi[0].rd_wdata != 1
                     || dut.csr.mepc != 'h252 || dut.csr.mcause != 11)
                     $fatal(1, "trap handler fetch/CSR state");
               end
               18: begin
                  if (rvfi[0].pc_rdata != 2 || rvfi[0].intr
                     || rvfi[0].rs1_rdata != 1 || rvfi[0].rd_addr != 12 || rvfi[0].rd_wdata != 2)
                     $fatal(1, "dependent compressed ALU result");
                  events.check("riscv_pipeline_tb");
                  $display("riscv_pipeline_tb passed");
                  $finish;
               end
               default: $fatal(1, "unexpected retirement");
            endcase
            retired <= retired + 1;
         end
      end
   end

   // Reset and watchdog
   initial begin
      // The program's only trap is the ECALL at 0x252; anything else fails the check.
      events.expect_trap(11, 'h252, 0);
      #20 reset = 0;
      #20000 events.hang("pipeline timeout");
   end
endmodule
