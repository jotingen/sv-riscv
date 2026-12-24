// Instruction-level IDU/EXU/register/CSR integration with the RVFI ISA oracle.
`timescale 1ns / 1ps
module riscv_imc_tb;
   logic clock = 0, reset = 1;
   logic ifu_vld = 0, ifu_ready, idu_vld, idu_ready;
   logic flush, unsupported_instruction, bus_fault;
   logic [31:0] flush_addr;
   logic [63:0] flush_seq;
   riscv_pkg::ifu_t ifu;
   riscv_pkg::idu_t idu;
   riscv_pkg::csr_t csr;
   riscv_pkg::trap_t trap;
   logic mret;
   riscv_pkg::op seen = '0;
   logic [31:0] rs1_data, rs2_data, register_write_data;
   logic register_write_en;
   logic [4:0] register_write;
   wishbone_pkg::bus_req_t bus_req;
   wishbone_pkg::bus_rsp_t bus_rsp;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;
   logic [15:0] rvfi_errcode;
   logic monitor_enable = 1;
   logic [31:0] pc = 'h200;
   logic [7:0] memory [0:1023];
   integer retired = 0;
   integer requests = 0;
   logic expect_intr = 0;
   logic allow_bus_fault = 0;
   logic [1:0] response_error = 0;
   logic mret_seen = 0;

   riscv_idu decode (.*);
   riscv_exu execute (.*);
   riscv_csr csrs (.*);
   riscv_reg registers (
      .clock(clock), .reset(reset),
      .rs1_addr(idu.rs1), .rs2_addr(idu.rs2),
      .rs1_data(rs1_data), .rs2_data(rs2_data),
      .write_en(register_write_en), .write_addr(register_write), .write_data(register_write_data)
   );
   riscv_rvfimon monitor (
      .clock(clock), .reset(reset || !monitor_enable),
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
   always @(posedge clock) begin
      if (reset) bus_rsp <= '0;
      else begin
         bus_rsp.Ack <= 0;
         bus_rsp.Err <= 0;
         bus_rsp.Rty <= 0;
         if (bus_req.Cyc && bus_req.Stb) begin
            if (bus_req.Adr > 1020 || bus_req.Adr[1:0] != 0)
               $fatal(1, "invalid memory address %h", bus_req.Adr);
            requests <= requests + 1;
            bus_rsp.Ack <= response_error == 0;
            bus_rsp.Err <= response_error == 1;
            bus_rsp.Rty <= response_error == 2;
            for (int lane = 0; lane < 4; lane++) begin
               bus_rsp.Data[8*lane +: 8] <= memory[bus_req.Adr + lane];
               if (bus_req.We && bus_req.Sel[lane] && response_error == 0)
                  memory[bus_req.Adr + lane] <= bus_req.Data[8*lane +: 8];
            end
         end
         if (unsupported_instruction || (bus_fault && !allow_bus_fault))
            $fatal(1, "unexpected execution fault");
         if (mret) begin
            if (!rvfi_valid[0] || rvfi[0].insn != 32'h30200073 || trap.valid)
               $fatal(1, "MRET retirement pulse");
            mret_seen <= 1;
         end
         if (monitor_enable && rvfi_errcode !== 0)
            $fatal(1, "RVFI error %h after instruction %0d", rvfi_errcode, retired);
      end
   end

   function automatic logic [31:0] i(
      input logic [2:0] f, input logic [4:0] rd, rs1,
      input integer imm, input logic [6:0] opcode = 7'h13
   );
      return {imm[11:0], rs1, f, rd, opcode};
   endfunction
   function automatic logic [31:0] r(input logic [6:0] f7, input logic [2:0] f);
      return {f7, 5'd2, 5'd1, f, 5'd5, 7'h33};
   endfunction
   function automatic logic [31:0] s(
      input logic [2:0] f, input logic [4:0] rs1, rs2, input integer imm
   );
      return {imm[11:5], rs2, rs1, f, imm[4:0], 7'h23};
   endfunction
   function automatic logic [31:0] b(
      input logic [2:0] f, input logic [4:0] rs1, rs2, input integer imm
   );
      return {imm[12], imm[10:5], rs2, rs1, f, imm[4:1], imm[11], 7'h63};
   endfunction
   function automatic logic [31:0] j(input logic [4:0] rd, input integer imm);
      return {imm[20], imm[10:1], imm[11], imm[19:12], rd, 7'h6f};
   endfunction
   function automatic logic [31:0] ci(
      input logic [2:0] f, input logic [4:0] rd, input integer imm
   );
      return {16'b0, f, imm[5], rd, imm[4:0], 2'b01};
   endfunction
   task automatic step();
      @(posedge clock);
      #1;
   endtask
   task automatic run_insn(
      input logic [31:0] insn,
      input logic [4:0] rd,
      input logic [31:0] data,
      input logic [31:0] next_pc,
      input integer cause = -1,
      input logic [31:0] value = 0
   );
      logic [31:0] old_pc;
      old_pc = pc;
      @(negedge clock);
      if (!ifu_ready) $fatal(1, "decoder not ready");
      ifu.addr = pc;
      ifu.data = insn;
      ifu_vld = 1;
      step();
      ifu_vld = 0;
      while (!rvfi_valid[0]) step();
      seen |= idu.op;
      if (!$onehot(idu.op)) $fatal(1, "ambiguous decode %h", insn);
      if (rvfi_valid != 1 || rvfi[0].order != retired || rvfi[0].insn != insn ||
          rvfi[0].pc_rdata != pc || rvfi[0].pc_wdata != next_pc ||
          rvfi[0].rd_addr != rd || rvfi[0].rd_wdata != data ||
          rvfi[0].trap != (cause >= 0) || rvfi[0].mode != 3 ||
          rvfi[0].intr != expect_intr)
         $fatal(1, "instruction %h pc=%h rd=%0d data=%h next=%h trap=%b",
                insn, pc, rvfi[0].rd_addr, rvfi[0].rd_wdata,
                rvfi[0].pc_wdata, rvfi[0].trap);
      if (cause >= 0 && (!trap.valid || trap.cause != cause ||
                         trap.value != value || trap.pc != pc || register_write_en))
         $fatal(1, "incorrect precise exception insn=%h", insn);
      pc = next_pc;
      retired++;
      expect_intr = cause >= 0;
      step();
      if (cause >= 0 && (csr.mepc != old_pc || csr.mcause != cause || csr.mtval != value))
         $fatal(1, "trap CSR capture");
      if (monitor_enable && rvfi_errcode !== 0) $fatal(1, "RVFI error %h", rvfi_errcode);
   endtask

   initial begin
      ifu = '0;
      bus_rsp = '0;
      foreach (memory[n]) memory[n] = 0;
      step();
      reset = 0;
      run_insn(i(0, 1, 0, -8), 1, -8, pc+4);
      run_insn(i(0, 2, 0, 3), 2, 3, pc+4);
      run_insn(r(0, 0), 5, -5, pc+4);
      run_insn(r('h20, 0), 5, -11, pc+4);
      run_insn(r(0, 1), 5, 32'hffffffc0, pc+4);
      run_insn(r(0, 2), 5, 1, pc+4);
      run_insn(r(0, 3), 5, 0, pc+4);
      run_insn(r(0, 4), 5, 32'hfffffffb, pc+4);
      run_insn(r(0, 5), 5, 32'h1fffffff, pc+4);
      run_insn(r('h20, 5), 5, -1, pc+4);
      run_insn(r(0, 6), 5, 32'hfffffffb, pc+4);
      run_insn(r(0, 7), 5, 0, pc+4);
      run_insn(i(0, 5, 1, -2), 5, -10, pc+4);
      run_insn(i(2, 5, 1, -1), 5, 1, pc+4);
      run_insn(i(3, 5, 1, -1), 5, 1, pc+4);
      run_insn(i(4, 5, 1, 3), 5, 32'hfffffffb, pc+4);
      run_insn(i(6, 5, 1, 3), 5, 32'hfffffffb, pc+4);
      run_insn(i(7, 5, 1, 3), 5, 0, pc+4);
      run_insn(i(1, 5, 1, 3), 5, 32'hffffffc0, pc+4);
      run_insn(i(5, 5, 1, 3), 5, 32'h1fffffff, pc+4);
      run_insn(i(5, 5, 1, 'h403), 5, -1, pc+4);
      run_insn(32'h123452b7, 5, 'h12345000, pc+4);
      run_insn(32'h12345297, 5, pc+'h12345000, pc+4);
      run_insn(i(0, 0, 1, 10), 0, 0, pc+4);
      run_insn(r(1, 0), 5, -24, pc+4);
      run_insn(r(1, 1), 5, -1, pc+4);
      run_insn(r(1, 2), 5, -1, pc+4);
      run_insn(r(1, 3), 5, 2, pc+4);
      run_insn(r(1, 4), 5, -2, pc+4);
      run_insn(r(1, 5), 5, 'h55555552, pc+4);
      run_insn(r(1, 6), 5, -2, pc+4);
      run_insn(r(1, 7), 5, 2, pc+4);
      run_insn(i(0, 2, 0, 0), 2, 0, pc+4);
      run_insn(r(1, 4), 5, -1, pc+4);
      run_insn(r(1, 5), 5, -1, pc+4);
      run_insn(r(1, 6), 5, -8, pc+4);
      run_insn(r(1, 7), 5, -8, pc+4);
      run_insn('h800000b7, 1, 'h80000000, pc+4);
      run_insn(i(0, 2, 0, -1), 2, -1, pc+4);
      run_insn(r(1, 4), 5, 'h80000000, pc+4);
      run_insn(r(1, 6), 5, 0, pc+4);
      run_insn(i(0, 1, 0, -8), 1, -8, pc+4);
      run_insn(i(0, 2, 0, 3), 2, 3, pc+4);
      run_insn(b(0, 1, 1, -4), 0, 0, pc-4);
      run_insn(b(0, 1, 2, 8), 0, 0, pc+4);
      run_insn(b(1, 1, 2, 8), 0, 0, pc+8);
      run_insn(b(1, 1, 1, -4), 0, 0, pc+4);
      run_insn(b(4, 1, 2, -4), 0, 0, pc-4);
      run_insn(b(4, 2, 1, 8), 0, 0, pc+4);
      run_insn(b(5, 2, 1, 8), 0, 0, pc+8);
      run_insn(b(5, 1, 2, -4), 0, 0, pc+4);
      run_insn(b(6, 2, 1, -4), 0, 0, pc-4);
      run_insn(b(6, 1, 2, 8), 0, 0, pc+4);
      run_insn(b(7, 1, 2, 8), 0, 0, pc+8);
      run_insn(b(7, 2, 1, -4), 0, 0, pc+4);
      run_insn(j(5, -8), 5, pc+4, pc-8);
      run_insn(i(0, 10, 0, 'h345), 10, 'h345, pc+4);
      run_insn(i(0, 10, 10, -4, 'h67), 10, pc+4, 'h340);
      run_insn(i(0, 10, 0, 'h104), 10, 'h104, pc+4);
      run_insn(i(0, 11, 0, -128), 11, -128, pc+4);
      for (int lane = 0; lane < 4; lane++) begin
         run_insn(s(0, 10, 11, lane-4), 0, 0, pc+4);
         run_insn(i(0, 5, 10, lane-4, 3), 5, -128, pc+4);
         run_insn(i(4, 5, 10, lane-4, 3), 5, 128, pc+4);
      end
      run_insn(s(1, 10, 11, -4), 0, 0, pc+4);
      run_insn(i(1, 5, 10, -4, 3), 5, -128, pc+4);
      run_insn(i(5, 5, 10, -4, 3), 5, 'hff80, pc+4);
      run_insn(s(2, 10, 11, -4), 0, 0, pc+4);
      run_insn(i(2, 5, 10, -4, 3), 5, -128, pc+4);
      run_insn(i(2, 0, 10, -4, 3), 0, 0, pc+4);
      run_insn(32'h0ff0000f, 0, 0, pc+4);
      run_insn(32'h8330000f, 0, 0, pc+4);           // FENCE.TSO
      run_insn(i(0, 2, 0, 'h180), 2, 'h180, pc+4);
      run_insn('h717d, 2, 'h170, pc+2);               // C.ADDI16SP -16
      run_insn('h0040, 8, 'h174, pc+2);               // C.ADDI4SPN +4
      run_insn(ci(2, 9, -3), 9, -3, pc+2);
      run_insn(ci(0, 9, 2), 9, -1, pc+2);
      run_insn(ci(3, 12, 1), 12, 'h1000, pc+2);
      run_insn('h0486, 9, -2, pc+2);                 // C.SLLI
      run_insn('h8085, 9, 'h7fffffff, pc+2);         // C.SRLI
      run_insn(ci(2, 9, -4), 9, -4, pc+2);
      run_insn('h8485, 9, -2, pc+2);                 // C.SRAI
      run_insn('h8885, 9, 0, pc+2);                  // C.ANDI
      run_insn(ci(2, 8, -8), 8, -8, pc+2);
      run_insn(ci(2, 9, 3), 9, 3, pc+2);
      run_insn('h8c05, 8, -11, pc+2);                // C.SUB
      run_insn('h8c25, 8, 32'hfffffff6, pc+2);       // C.XOR
      run_insn('h8c45, 8, 32'hfffffff7, pc+2);       // C.OR
      run_insn('h8c65, 8, 3, pc+2);                  // C.AND
      run_insn('h86a2, 13, 3, pc+2);                 // C.MV
      run_insn('h96a6, 13, 6, pc+2);                 // C.ADD
      run_insn(i(0, 8, 0, 'h100), 8, 'h100, pc+4);
      run_insn(i(0, 9, 0, 'h123), 9, 'h123, pc+4);
      run_insn('hc004, 0, 0, pc+2);                  // C.SW
      run_insn('h4008, 10, 'h123, pc+2);             // C.LW
      run_insn('hc226, 0, 0, pc+2);                  // C.SWSP +4
      run_insn('h4712, 14, 'h123, pc+2);             // C.LWSP +4
      run_insn('hbffd, 0, 0, pc-2);                  // C.J -2
      run_insn('h3ffd, 1, pc+2, pc-2);               // C.JAL -2
      run_insn(i(0, 13, 0, 'h333), 13, 'h333, pc+4);
      run_insn('h8682, 0, 0, 'h332);                 // C.JR x13
      run_insn('h9682, 1, pc+2, 'h332);              // C.JALR x13
      run_insn(ci(2, 9, 0), 9, 0, pc+2);
      run_insn('hdcfd, 0, 0, pc-2);                  // C.BEQZ -2, taken
      run_insn('hfcfd, 0, 0, pc+2);                  // C.BNEZ, not taken
      run_insn(ci(2, 9, 1), 9, 1, pc+2);
      run_insn('hdcfd, 0, 0, pc+2);
      run_insn('hfcfd, 0, 0, pc-2);
      run_insn('h0001, 0, 0, pc+2);                  // C.NOP
      // The old ISA monitor excludes some valid HINTs and precise trap side effects.
      // Check those explicitly rather than weakening the real RVFI trap records.
      monitor_enable = 0;
      run_insn('h4005, 0, 0, pc+2);                  // C.LI x0,1
      run_insn('h800e, 0, 0, pc+2);                  // C.MV x0,x3
      run_insn('h900e, 0, 0, pc+2);                  // C.ADD x0,x3
      run_insn('h0006, 0, 0, pc+2);                  // C.SLLI x0,1
      run_insn('h0005, 0, 0, pc+2);                  // C.ADDI x0,1
      run_insn('h00000073, 0, 0, 0, 11, 0);
      run_insn('h30200073, 0, 0, csr.mepc);          // MRET to the ECALL
      if (!mret_seen || !csr.mstatus.MPIE || csr.mstatus.MIE || csr.mstatus.MPP != 3)
         $fatal(1, "MRET mstatus update");
      run_insn('h00100073, 0, 0, 0, 3, pc);
      run_insn('h9002, 0, 0, 0, 3, pc);             // C.EBREAK
      run_insn('h0000, 0, 0, 0, 2, 0);              // reserved C.ADDI4SPN
      run_insn('h6101, 0, 0, 0, 2, 'h6101);        // reserved C.ADDI16SP
      run_insn('h6181, 0, 0, 0, 2, 'h6181);        // reserved C.LUI
      run_insn('h1086, 0, 0, 0, 2, 'h1086);        // RV32C six-bit shift
      run_insn('h9085, 0, 0, 0, 2, 'h9085);
      run_insn('h9485, 0, 0, 0, 2, 'h9485);
      run_insn('h02009293, 0, 0, 0, 2, 'h02009293); // RV64 SLLI
      run_insn('h0200d293, 0, 0, 0, 2, 'h0200d293); // RV64 SRLI
      run_insn('h4200d293, 0, 0, 0, 2, 'h4200d293); // RV64 SRAI
      run_insn(i(2, 5, 10, 0, 3), 0, 0, 0, 4, 'h123);
      run_insn(s(1, 10, 11, 2), 0, 0, 0, 6, 'h125);
      allow_bus_fault = 1;
      response_error = 1;
      run_insn(i(0, 5, 10, 0, 3), 0, 0, 0, 5, 'h123);
      response_error = 2;
      run_insn(s(0, 10, 11, 0), 0, 0, 0, 7, 'h123);
      response_error = 0;
      run_insn(i(0, 5, 10, 0, 3), 5, 0, pc+4);
      if (!bus_fault) $fatal(1, "access-fault diagnostic was not sticky");
      run_insn(i(0, 0, 0, 0), 0, 0, pc+4);
      if (&seen !== 1'b1) $fatal(1, "missing RV32IMC operation coverage: %h", ~seen);
      $display("riscv_imc_tb passed (%0d instructions, all 48 I/M operations plus MRET and illegal)", retired);
      $finish;
   end
   initial begin
      #100000 $fatal(1, "instruction integration timeout");
   end
endmodule
