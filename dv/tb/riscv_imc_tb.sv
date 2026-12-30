// Instruction-level IDU/EXU/register/CSR integration with the RVFI ISA oracle, plus
// Zicsr, Zifencei, RV32A, WFI, interrupts, and fetch-fault checks.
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
   riscv_pkg::ras_error_t ras_error;
   logic mret, sret, sfence, retire, csr_write_en;
   logic [1:0] priv;
   logic irq_supervisor_external = 0;
   // Machine-mode only: data translation is off and no walks are requested.
   riscv_pkg::mmu_ctx_t lsu_mmu = '0;
   logic tlb_flush = 0, lsu_walk_ready = 0;
   riscv_pkg::walk_req_t lsu_walk_req;
   riscv_pkg::walk_rsp_t lsu_walk_rsp = '0;
   logic [11:0] csr_write_addr;
   logic [31:0] csr_write_data;
   logic irq_software = 0, irq_timer = 0, irq_external = 0;
   logic [63:0] mtime = '0;
   logic fetch_fault = 0;
   logic [2:0] fetch_fault_status = riscv_pkg::BUS_ERR;
   // RERI error event expected with the next instruction; registered with the event
   // checker when that instruction is presented.
   riscv_pkg::ras_error_t expect_ras = '0;
   logic [31:0] fetch_fault_addr = '0;
   riscv_pkg::op seen = '0;
   riscv_pkg::op expected_ops = '1;
   logic [31:0] register_write_data;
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
   logic [1:0] response_error = 0;
   logic mret_seen = 0;

   riscv_idu decode (.*);
   logic bus_pause = 1'b0;
   riscv_exu execute (.br_update(), .fp_commit(), .fp_flags(), .*);
   riscv_csr csrs (.fp_commit(1'b0), .fp_flags('0), .*);
   // Every trap/interrupt entry and RERI event must be one the test registered.
   riscv_event_checker events (
      .clock(clock), .reset(reset), .trap(trap), .ras_error(ras_error),
      .retire_valid(rvfi_valid[0]), .retire_pc(rvfi[0].pc_rdata)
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
   // The monitor assertion must stay silent through the injected bus errors, timeouts,
   // and fetch faults below, since those are handled by traps and RERI.
   bind monitor riscv_rvfimon_assert rvfimon_assert (.*);
   always #5 clock = ~clock;
   // Byte-addressed memory on the EXU data port, answering the cycle after each strobe.
   // response_error selects the termination: 0 ACK, 1 ERR, 2 RTY, 3 none (the driver
   // times out); nothing is written on error.
   // Memory bus model and oracle checks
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
         if (mret) begin
            if (!rvfi_valid[0] || rvfi[0].insn != 32'h30200073 || trap.valid)
               $fatal(1, "MRET retirement pulse");
            mret_seen <= 1;
         end
         if (monitor_enable && rvfi_errcode !== 0)
            $fatal(1, "RVFI error %h after instruction %0d", rvfi_errcode, retired);
      end
   end

   // Instruction encoders. r() always computes x5 = x1 op x2.
   function automatic logic [31:0] i(
      input logic [2:0] f, input logic [4:0] rd, rs1,
      input integer imm, input logic [6:0] opcode = 7'h13
   );
      return {imm[11:0], rs1, f, rd, opcode};
   endfunction
   function automatic logic [31:0] r(input logic [6:0] f7, input logic [2:0] f);
      return {f7, 5'd2, 5'd1, f, 5'd5, 7'h33};
   endfunction
   function automatic logic [31:0] rr(
      input logic [6:0] f7, input logic [2:0] f, input logic [4:0] rd, rs1, rs2
   );
      return {f7, rs2, rs1, f, rd, 7'h33};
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
   function automatic logic [31:0] csr_op(
      input logic [2:0] f, input logic [4:0] rd, rs1, input logic [11:0] addr
   );
      return {addr, rs1, f, rd, 7'h73};
   endfunction
   function automatic logic [31:0] amo(
      input logic [4:0] f5, input logic [4:0] rd, rs1, rs2
   );
      return {f5, 2'b00, rs2, rs1, 3'b010, rd, 7'h2f};
   endfunction
   // Instruction and event-driving helpers
   task automatic step();
      @(posedge clock);
      #1;
   endtask
   // Expected RERI event for the instruction about to run at pc (seq = retired).
   function automatic riscv_pkg::ras_error_t ras(
      input logic [7:0] unit, input logic [7:0] site, input logic [7:0] ec,
      input logic [2:0] tt, input logic [3:0] ait, input logic [31:0] addr,
      input logic [31:0] insn
   );
      ras = '0;
      ras.valid = 1;
      ras.sev = riscv_pkg::RAS_UEC;
      ras.c = 1;
      ras.ec = ec;
      ras.tt = tt;
      ras.ait = ait;
      ras.addr = addr;
      ras.pc = pc;
      ras.insn = insn;
      ras.seq = retired;
      ras.unit = unit;
      ras.site = site;
   endfunction
   // Registers the pending expect_ras (if any) with the event checker.
   function automatic void register_ras();
      if (expect_ras.valid) events.expect_ras(expect_ras);
      expect_ras = '0;
   endfunction
   // Presents an instruction that fails an EXU issue check (instead of executing it):
   // expects a Hardware Error trap (cause 19, mtval 0) at the architectural pc with no
   // retirement, a flush to the mtvec base, and an EXU RERI event at site.
   task automatic run_hw_error(
      input logic [31:0] insn, input logic [31:0] addr, input logic [7:0] site,
      input logic [3:0] ait, input logic [31:0] ras_addr
   );
      logic [31:0] old_pc;
      old_pc = pc;
      expect_ras =
         ras(riscv_pkg::RAS_UNIT_EXU, site, riscv_pkg::RAS_EC_INTERNAL,
            riscv_pkg::RAS_TT_UNSPECIFIED, ait, ras_addr, insn);
      expect_ras.pc = addr;
      events.expect_trap(riscv_pkg::CAUSE_HARDWARE_ERROR, old_pc, 0);
      register_ras();
      @(negedge clock);
      if (!ifu_ready) $fatal(1, "decoder not ready");
      ifu.addr = addr;
      ifu.data = insn;
      ifu.fault = 0;
      ifu.fault_error = '0;
      ifu_vld = 1;
      step();
      ifu_vld = 0;
      // A missing trap leaves this waiting; the event checker reports it as a hang.
      while (!trap.valid) step();
      if (rvfi_valid != 0 || !flush || flush_addr != {csr.mtvec.BASE, 2'b00})
         $fatal(1, "hardware error entry site %0d flush=%h", site, flush_addr);
      pc = flush_addr;
      step();
      if (csr.mepc != old_pc || csr.mcause != riscv_pkg::CAUSE_HARDWARE_ERROR || csr.mtval != 0)
         $fatal(1, "hardware error CSR capture");
      expect_intr = 1;
   endtask
   // Presents one instruction at pc to the IDU, waits for it to retire, and checks the
   // RVFI record against rd/data/next_pc. cause >= 0 expects a precise trap with
   // mtval = value; the next instruction is then expected to carry rvfi.intr as the
   // first instruction of the handler. The model pc advances to next_pc.
   task automatic run_insn(
      input logic [31:0] insn,
      input logic [4:0] rd,
      input logic [31:0] data,
      input logic [31:0] next_pc,
      input integer cause = -1,
      input logic [31:0] value = 0
   );
      logic [31:0] old_pc;
      logic [1:0] old_priv;
      old_pc = pc;
      old_priv = priv;
      if (cause >= 0) events.expect_trap(cause, pc, value);
      register_ras();
      @(negedge clock);
      if (!ifu_ready) $fatal(1, "decoder not ready");
      ifu.addr = pc;
      ifu.data = insn;
      ifu.fault = fetch_fault;
      ifu.fault_error = '0;
      if (fetch_fault) ifu.fault_error.status = fetch_fault_status;
      ifu.fault_addr = fetch_fault_addr;
      ifu_vld = 1;
      step();
      ifu_vld = 0;
      while (!rvfi_valid[0]) step();
      seen |= idu.op;
      if (fetch_fault ? idu.op != 0 : !$onehot(idu.op)) $fatal(1, "ambiguous decode %h", insn);
      if (rvfi_valid != 1 || rvfi[0].order != retired || rvfi[0].insn != insn
         || rvfi[0].pc_rdata != pc || rvfi[0].pc_wdata != next_pc
         || rvfi[0].rd_addr != rd || rvfi[0].rd_wdata != data
         || rvfi[0].trap != (cause >= 0) || rvfi[0].mode != old_priv
         || rvfi[0].intr != expect_intr)
         $fatal(1, "instruction %h pc=%h rd=%0d data=%h next=%h trap=%b",
                insn, pc, rvfi[0].rd_addr, rvfi[0].rd_wdata,
                rvfi[0].pc_wdata, rvfi[0].trap);
      if (cause >= 0 && register_write_en)
         $fatal(1, "trapping instruction %h wrote a register", insn);
      pc = next_pc;
      retired++;
      expect_intr = cause >= 0;
      step();
      if (cause >= 0 && (csr.mepc != old_pc || csr.mcause != cause || csr.mtval != value))
         $fatal(1, "trap CSR capture");
      if (monitor_enable && rvfi_errcode !== 0) $fatal(1, "RVFI error %h", rvfi_errcode);
   endtask
   // Waits for interrupt entry between instructions and moves to the handler. Interrupts
   // are taken while the EXU is idle and flush any presented instruction, so callers must
   // await the interrupt here before issuing the next run_insn.
   task automatic take_interrupt(input logic [31:0] cause, input logic [31:0] vector);
      logic [31:0] return_pc;
      return_pc = pc;
      events.expect_trap(cause, return_pc, 0);
      // An interrupt that is never taken leaves this waiting; the checker reports a hang.
      while (!trap.valid) step();
      if (rvfi_valid != 0 || !flush || flush_addr != vector)
         $fatal(1, "interrupt entry cause=%h flush=%h", trap.cause, flush_addr);
      step();
      if (csr.mepc != return_pc || csr.mcause != cause || csr.mtval != 0
         || csr.mstatus.MIE || !csr.mstatus.MPIE)
         $fatal(1, "interrupt CSR capture");
      pc = vector;
      expect_intr = 1;
   endtask

   // --------------------
   // Directed CPU program
   // --------------------
   initial begin
      ifu = '0;
      bus_rsp = '0;
      foreach (memory[n]) memory[n] = 0;
      step();
      reset = 0;
      // x1 = -8 and x2 = 3 feed the RV32I and RV32M register checks below.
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
      // Division by zero: quotient is all ones, remainder is the dividend.
      run_insn(i(0, 2, 0, 0), 2, 0, pc+4);
      run_insn(r(1, 4), 5, -1, pc+4);
      run_insn(r(1, 5), 5, -1, pc+4);
      run_insn(r(1, 6), 5, -8, pc+4);
      run_insn(r(1, 7), 5, -8, pc+4);
      // Signed overflow: 0x80000000 / -1 = 0x80000000, remainder 0.
      run_insn('h800000b7, 1, 'h80000000, pc+4);
      run_insn(i(0, 2, 0, -1), 2, -1, pc+4);
      run_insn(r(1, 4), 5, 'h80000000, pc+4);
      run_insn(r(1, 6), 5, 0, pc+4);
      // Dependent multi-cycle mul/div chain: each result is the next one's operand.
      run_insn(32'h0012d0b7, 1, 'h12d000, pc+4);              // LUI x1
      run_insn(i(0, 1, 1, 'h687), 1, 1234567, pc+4);
      run_insn(i(0, 2, 0, -89), 2, -89, pc+4);
      run_insn(rr(1, 0, 6, 1, 2), 6, -109876463, pc+4);       // MUL
      run_insn(rr(1, 4, 7, 6, 2), 7, 1234567, pc+4);          // DIV
      run_insn(rr(1, 3, 7, 7, 7), 7, 354, pc+4);              // MULHU x7*x7
      run_insn(rr(1, 6, 6, 6, 7), 6, -173, pc+4);             // REM
      run_insn(rr(1, 1, 0, 6, 2), 0, 0, pc+4);                // MULH to x0
      run_insn(rr(1, 5, 5, 2, 7), 5, 12132675, pc+4);         // DIVU
      run_insn(rr(1, 7, 5, 2, 7), 5, 257, pc+4);              // REMU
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
      // With x10 = 0x104, offsets -4..-1 hit each byte lane of the word at 0x100.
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
      run_insn('h0100000f, 0, 0, pc+4);              // PAUSE
      run_insn('h800000b7, 1, 'h80000000, pc+4);
      run_insn(i(0, 1, 1, 'h81), 1, 'h80000081, pc+4);
      run_insn(i(0, 2, 0, 3), 2, 3, pc+4);
      run_insn(r('h10, 2), 5, 'h105, pc+4);         // SH1ADD
      run_insn(r('h10, 4), 5, 'h207, pc+4);         // SH2ADD
      run_insn(r('h10, 6), 5, 'h40b, pc+4);         // SH3ADD
      run_insn(r('h20, 7), 5, 'h80000080, pc+4);    // ANDN
      run_insn(r('h20, 6), 5, 'hfffffffd, pc+4);    // ORN
      run_insn(r('h20, 4), 5, 'h7fffff7d, pc+4);    // XNOR
      run_insn(i(1, 5, 0, 'h600), 5, 32, pc+4);    // CLZ of zero
      run_insn(i(1, 5, 2, 'h600), 5, 30, pc+4);
      run_insn(i(1, 5, 5, 'h601), 5, 1, pc+4);     // CTZ (dependent on CLZ)
      run_insn(i(1, 5, 1, 'h602), 5, 3, pc+4);     // CPOP
      run_insn(r(5, 4), 5, 'h80000081, pc+4);       // MIN
      run_insn(r(5, 5), 5, 3, pc+4);               // MINU
      run_insn(r(5, 6), 5, 3, pc+4);               // MAX
      run_insn(r(5, 7), 5, 'h80000081, pc+4);       // MAXU
      run_insn(i(1, 5, 1, 'h604), 5, 'hffffff81, pc+4);
      run_insn(i(1, 5, 5, 'h605), 5, 'hffffff81, pc+4);
      run_insn(rr(4, 4, 5, 5, 0), 5, 'hff81, pc+4); // ZEXT.H
      run_insn(r('h30, 1), 5, 'h40c, pc+4);         // ROL
      run_insn(r('h30, 5), 5, 'h30000010, pc+4);    // ROR
      run_insn(i(5, 5, 1, 'h61f), 5, 'h103, pc+4); // RORI
      run_insn(i(5, 5, 1, 'h287), 5, 'hff0000ff, pc+4);
      run_insn(i(5, 5, 1, 'h698), 5, 'h81000080, pc+4);
      run_insn(r('h24, 1), 5, 'h80000081, pc+4);   // BCLR
      run_insn(i(1, 5, 1, 'h49f), 5, 'h81, pc+4);  // BCLRI
      run_insn(r('h24, 5), 5, 0, pc+4);            // BEXT
      run_insn(i(5, 5, 1, 'h49f), 5, 1, pc+4);     // BEXTI
      run_insn(r('h34, 1), 5, 'h80000089, pc+4);   // BINV
      run_insn(i(1, 5, 1, 'h680), 5, 'h80000080, pc+4);
      run_insn(r('h14, 1), 5, 'h80000089, pc+4);   // BSET
      run_insn(i(1, 5, 1, 'h281), 5, 'h80000083, pc+4);
      run_insn(r(7, 5), 5, 'h80000081, pc+4);       // CZERO.EQZ
      run_insn(rr(7, 5, 5, 1, 0), 5, 0, pc+4);
      run_insn(r(7, 7), 5, 0, pc+4);               // CZERO.NEZ
      run_insn(rr(7, 7, 5, 1, 0), 5, 'h80000081, pc+4);
      // Traps: mtvec is still 0, so each trapping instruction jumps to address 0.
      run_insn('h0040a00f, 0, 0, 0, 2, 'h0040a00f); // CBO.ZERO without an L1D
      run_insn('hf0000053, 0, 0, 0, 2, 'hf0000053); // FMV.W.X with FPU disabled
      run_insn(i(5, 5, 1, 'h620), 0, 0, 0, 2, i(5, 5, 1, 'h620)); // RV64-only RORI shamt[5]
      run_insn(i(1, 5, 1, 'h2a0), 0, 0, 0, 2, i(1, 5, 1, 'h2a0)); // RV64-only BSETI shamt[5]
      run_insn('h00000073, 0, 0, 0, 11, 0);
      run_insn('h30200073, 0, 0, csr.mepc);          // MRET to the ECALL
      // MRET returns to MPP (M, from the ECALL trap) and sets MPP to U.
      if (!mret_seen || !csr.mstatus.MPIE || csr.mstatus.MIE || csr.mstatus.MPP != 0
         || priv != riscv_pkg::PRIV_M)
         $fatal(1, "MRET mstatus update");
      // SRET from M returns to S (sstatus.SPP); SFENCE.VMA is legal in S; ECALL
      // from S traps back to M with cause 9.
      run_insn(i(0, 8, 0, 'h100), 8, 'h100, pc+4);
      run_insn(csr_op(2, 0, 8, 'h100), 0, 0, pc+4);         // set sstatus.SPP
      run_insn('h10200073, 0, 0, csr.sepc);                 // SRET
      if (priv != riscv_pkg::PRIV_S || csr.mstatus.SPP || !csr.mstatus.SPIE)
         $fatal(1, "SRET privilege/sstatus update");
      run_insn(csr_op(2, 5, 0, 'h14d), 0, 0, 0, 2, csr_op(2, 5, 0, 'h14d)); // STCE clear
      run_insn('h80000437, 8, 'h80000000, pc+4);
      run_insn(csr_op(1, 0, 8, 'h31a), 0, 0, pc+4);         // Set menvcfgh.STCE
      run_insn(csr_op(7, 0, 2, 'h306), 0, 0, pc+4);         // Clear mcounteren.TM
      run_insn('h30200073, 0, 0, csr.mepc);
      run_insn(csr_op(2, 5, 0, 'h15d), 0, 0, 0, 2, csr_op(2, 5, 0, 'h15d)); // TM clear
      run_insn(csr_op(6, 0, 2, 'h306), 0, 0, pc+4);
      run_insn('h30200073, 0, 0, csr.mepc);
      run_insn(csr_op(2, 5, 0, 'h15d), 5, '1, pc+4);        // S can read stimecmph
      run_insn(csr_op(5, 5, 7, 'h14d), 5, '1, pc+4);
      run_insn(csr_op(2, 5, 0, 'h14d), 5, 7, pc+4);
      run_insn('h12000073, 0, 0, pc+4);                     // SFENCE.VMA
      run_insn('h00000073, 0, 0, 0, 9, 0);                  // ECALL from S
      if (priv != riscv_pkg::PRIV_M || csr.mstatus.MPP != riscv_pkg::PRIV_S)
         $fatal(1, "S-mode ECALL privilege update");
      run_insn('h00002437, 8, 'h2000, pc+4);                // LUI x8, 2
      run_insn(i(0, 8, 8, -'h800), 8, 'h1800, pc+4);
      run_insn(csr_op(2, 0, 8, 'h300), 0, 0, pc+4);         // mstatus.MPP = M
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
      // x10 = 0x123 from C.LW: misaligned LW and SH.
      run_insn(i(2, 5, 10, 0, 3), 0, 0, 0, 4, 'h123);
      run_insn(s(1, 10, 11, 2), 0, 0, 0, 6, 'h125);
      // Bus ERR on a load and RTY on a store raise access faults; then a clean load.
      // Each also reports a RERI event: Err as a protocol error (ec 22) and Rty as
      // the custom retry code, with the transaction type, address, PC, instruction,
      // and the LSU bus unit/site of the failed termination.
      response_error = 1;
      expect_ras =
         ras(riscv_pkg::RAS_UNIT_LSU_BUS, riscv_pkg::BUS_ERR, riscv_pkg::RAS_EC_PROTOCOL_IO,
            riscv_pkg::RAS_TT_READ, riscv_pkg::RAS_AIT_SPA, 'h123, i(0, 5, 10, 0, 3));
      run_insn(i(0, 5, 10, 0, 3), 0, 0, 0, 5, 'h123);
      response_error = 2;
      expect_ras =
         ras(riscv_pkg::RAS_UNIT_LSU_BUS, riscv_pkg::BUS_RTY, riscv_pkg::RAS_EC_BUS_RETRY,
            riscv_pkg::RAS_TT_WRITE, riscv_pkg::RAS_AIT_SPA, 'h123, s(0, 10, 11, 0));
      run_insn(s(0, 10, 11, 0), 0, 0, 0, 7, 'h123);
      // A data access that never terminates times out into an access fault.
      response_error = 3;
      expect_ras =
         ras(riscv_pkg::RAS_UNIT_LSU_BUS, riscv_pkg::BUS_TIMEOUT,
            riscv_pkg::RAS_EC_PROTOCOL_TIMEOUT, riscv_pkg::RAS_TT_WRITE,
            riscv_pkg::RAS_AIT_SPA, 'h120, s(2, 10, 11, -3));
      run_insn(s(2, 10, 11, -3), 0, 0, 0, 7, 'h120);
      // A response lost inside the LSU (its driver idle while the LSU still waits)
      // is a Hardware Error trap with mtval = the access address.
      expect_ras =
         ras(riscv_pkg::RAS_UNIT_LSU, riscv_pkg::RAS_SITE_LSU_LOST,
            riscv_pkg::RAS_EC_INTERNAL, riscv_pkg::RAS_TT_READ,
            riscv_pkg::RAS_AIT_SPA, 'h124, i(2, 5, 10, 1, 3));
      fork
         run_insn(i(2, 5, 10, 1, 3), 0, 0, 0, riscv_pkg::CAUSE_HARDWARE_ERROR, 'h124);
         begin
            wait (execute.exec_stage.serial_lsu.state == 2 && execute.exec_stage.serial_lsu.mmu_port.bus_driver.state == 1);
            #1;
            /* verilator lint_off ENUMVALUE */
            force execute.exec_stage.serial_lsu.mmu_port.bus_driver.state = 2'd0;
            /* verilator lint_on ENUMVALUE */
            step();
            release execute.exec_stage.serial_lsu.mmu_port.bus_driver.state;
         end
      join
      response_error = 0;
      run_insn(i(0, 5, 10, 0, 3), 5, 0, pc+4);
      if (!bus_fault) $fatal(1, "access-fault diagnostic was not sticky");
      run_insn(i(0, 0, 0, 0), 0, 0, pc+4);
      // A mul/div unit that goes idle while the EXU still waits for its result is a
      // Hardware Error trap with mtval 0; the unit then works normally.
      expect_ras =
         ras(riscv_pkg::RAS_UNIT_EXU, riscv_pkg::RAS_SITE_EXU_LOST,
            riscv_pkg::RAS_EC_INTERNAL, riscv_pkg::RAS_TT_UNSPECIFIED,
            riscv_pkg::RAS_AIT_NONE, 0, rr(1, 4, 5, 10, 11));
      fork
         run_insn(rr(1, 4, 5, 10, 11), 0, 0, 0, riscv_pkg::CAUSE_HARDWARE_ERROR, 0);
         begin
            wait (execute.exec_stage.g_md[0].muldiv.state == 2);
            #1;
            /* verilator lint_off ENUMVALUE */
            force execute.exec_stage.g_md[0].muldiv.state = 2'd0;
            /* verilator lint_on ENUMVALUE */
            step();
            release execute.exec_stage.g_md[0].muldiv.state;
         end
      join
      run_insn(rr(1, 0, 5, 10, 11), 5, -37248, pc+4);        // MUL 0x123 * -128

      // Instruction fetch access fault: precise trap with the faulting address in mtval.
      fetch_fault = 1;
      fetch_fault_addr = pc + 2;
      expect_ras =
         ras(riscv_pkg::RAS_UNIT_IFU_BUS, riscv_pkg::BUS_ERR, riscv_pkg::RAS_EC_PROTOCOL_IO,
            riscv_pkg::RAS_TT_READ, riscv_pkg::RAS_AIT_SPA, pc + 2, 0);
      run_insn(0, 0, 0, 0, 1, pc + 2);
      // A fetch that ended in Rty reports the custom retry code.
      fetch_fault_status = riscv_pkg::BUS_RTY;
      fetch_fault_addr = pc;
      expect_ras =
         ras(riscv_pkg::RAS_UNIT_IFU_BUS, riscv_pkg::BUS_RTY, riscv_pkg::RAS_EC_BUS_RETRY,
            riscv_pkg::RAS_TT_READ, riscv_pkg::RAS_AIT_SPA, pc, 0);
      run_insn(0, 0, 0, 0, 1, pc);
      fetch_fault = 0;
      fetch_fault_status = riscv_pkg::BUS_ERR;

      // EXU issue checks: an instruction presented at the wrong PC, and a corrupted
      // (non-one-hot) decode, each take a Hardware Error trap instead of executing.
      run_hw_error(i(0, 5, 0, 1), pc + 8, riscv_pkg::RAS_SITE_EXU_PC,
                   riscv_pkg::RAS_AIT_EXPECTED_PC, pc);
      fork
         run_hw_error(i(0, 5, 0, 1), pc, riscv_pkg::RAS_SITE_EXU_DECODE, riscv_pkg::RAS_AIT_SPA, pc);
         begin
            wait (idu_vld);
            force idu.op = '0;
            wait (trap.valid);
            step();
            release idu.op;
         end
      join

      // Zicsr read/modify/write forms on mscratch.
      run_insn(csr_op(1, 0, 0, 'h340), 0, 0, pc+4);           // CSRRW x0, mscratch, x0
      run_insn(i(0, 6, 0, 'h0f0), 6, 'h0f0, pc+4);
      run_insn(i(0, 7, 0, 'h10f), 7, 'h10f, pc+4);
      run_insn(csr_op(1, 5, 6, 'h340), 5, 0, pc+4);           // CSRRW
      run_insn(csr_op(2, 5, 7, 'h340), 5, 'h0f0, pc+4);       // CSRRS
      run_insn(csr_op(3, 5, 6, 'h340), 5, 'h1ff, pc+4);       // CSRRC
      run_insn(csr_op(5, 5, 5, 'h340), 5, 'h10f, pc+4);       // CSRRWI 5
      run_insn(csr_op(6, 5, 'h18, 'h340), 5, 5, pc+4);        // CSRRSI
      run_insn(csr_op(7, 5, 1, 'h340), 5, 'h1d, pc+4);        // CSRRCI
      run_insn(csr_op(2, 5, 0, 'h340), 5, 'h1c, pc+4);        // CSRR
      if (csr.mscratch != 'h1c) $fatal(1, "mscratch after Zicsr sequence");
      run_insn(csr_op(2, 5, 0, 'hf14), 5, 0, pc+4);           // mhartid
      run_insn(csr_op(2, 5, 0, 'h301), 5, 'h40141107, pc+4);  // misa RV32IMACB, S, U
      run_insn(csr_op(1, 0, 6, 'hf14), 0, 0, 0, 2, csr_op(1, 0, 6, 'hf14));
      run_insn(csr_op(2, 5, 0, 'h5c0), 0, 0, 0, 2, csr_op(2, 5, 0, 'h5c0)); // unimplemented
      run_insn(csr_op(5, 0, 1, 'hc00), 0, 0, 0, 2, csr_op(5, 0, 1, 'hc00));
      // Counters: inhibit, write, and read back through the user aliases.
      run_insn(csr_op(5, 0, 5, 'h320), 0, 0, pc+4);           // mcountinhibit = CY|IR
      run_insn(csr_op(5, 0, 7, 'hb00), 0, 0, pc+4);           // mcycle = 7
      run_insn(csr_op(1, 0, 6, 'hb02), 0, 0, pc+4);           // minstret = 0xf0
      run_insn(csr_op(2, 5, 0, 'hc00), 5, 7, pc+4);           // cycle
      run_insn(csr_op(2, 5, 0, 'hc02), 5, 'h0f0, pc+4);       // instret
      run_insn(csr_op(2, 5, 0, 'hc80), 5, 0, pc+4);           // cycleh
      run_insn(csr_op(5, 0, 0, 'h320), 0, 0, pc+4);           // counters run again
      run_insn(csr_op(2, 5, 0, 'hb02), 5, 'h0f0, pc+4);
      run_insn(csr_op(2, 5, 0, 'hb02), 5, 'h0f1, pc+4);
      run_insn(32'h0000100f, 0, 0, pc+4);                     // FENCE.I

      // RV32A on data memory at 0x100.
      run_insn(i(0, 10, 0, 'h100), 10, 'h100, pc+4);
      run_insn(i(0, 11, 0, 5), 11, 5, pc+4);
      run_insn(s(2, 10, 11, 0), 0, 0, pc+4);
      run_insn(amo('b00011, 5, 10, 11), 5, 1, pc+4);          // SC without reservation
      run_insn(amo('b00010, 5, 10, 0), 5, 5, pc+4);           // LR
      run_insn(i(0, 11, 0, 9), 11, 9, pc+4);
      run_insn(amo('b00011, 5, 10, 11), 5, 0, pc+4);          // SC succeeds
      run_insn(amo('b00011, 5, 10, 11), 5, 1, pc+4);          // reservation consumed
      run_insn(i(2, 5, 10, 0, 3), 5, 9, pc+4);
      run_insn(amo('b00001, 5, 10, 11), 5, 9, pc+4);          // AMOSWAP
      run_insn(amo('b00000, 5, 10, 11), 5, 9, pc+4);          // AMOADD -> 18
      run_insn(amo('b00100, 5, 10, 11), 5, 18, pc+4);         // AMOXOR -> 27
      run_insn(amo('b01100, 5, 10, 11), 5, 27, pc+4);         // AMOAND -> 9
      run_insn(i(0, 11, 0, 6), 11, 6, pc+4);
      run_insn(amo('b01000, 5, 10, 11), 5, 9, pc+4);          // AMOOR -> 15
      run_insn(i(0, 11, 0, -3), 11, -3, pc+4);
      run_insn(amo('b10000, 5, 10, 11), 5, 15, pc+4);         // AMOMIN -> -3
      run_insn(i(0, 11, 0, 4), 11, 4, pc+4);
      run_insn(amo('b10100, 5, 10, 11), 5, -3, pc+4);         // AMOMAX -> 4
      run_insn(i(0, 11, 0, -3), 11, -3, pc+4);
      run_insn(amo('b11000, 5, 10, 11), 5, 4, pc+4);          // AMOMINU -> 4
      run_insn(amo('b11100, 5, 10, 11), 5, 4, pc+4);          // AMOMAXU -> -3
      run_insn(i(2, 5, 10, 0, 3), 5, -3, pc+4);
      run_insn(amo('b00010, 5, 10, 0), 5, -3, pc+4);          // LR
      run_insn('h00000073, 0, 0, 0, 11, 0);                   // trap clears reservation
      run_insn('h30200073, 0, 0, csr.mepc);
      run_insn(amo('b00011, 5, 10, 11), 5, 1, pc+4);
      run_insn(amo('b00000, 5, 11, 11), 0, 0, 0, 6, -3);      // misaligned AMO

      // WFI with nothing pending stalls until an enabled interrupt is pending.
      run_insn(i(0, 6, 0, 'h301), 6, 'h301, pc+4);
      run_insn(csr_op(1, 0, 6, 'h305), 0, 0, pc+4);           // mtvec vectored at 0x300
      run_insn(i(0, 6, 0, -'h778), 6, 'hfffff888, pc+4);
      run_insn(csr_op(1, 0, 6, 'h304), 0, 0, pc+4);           // mie = MEIE|MTIE|MSIE
      fork
         begin
            repeat (20) @(posedge clock);
            irq_timer <= 1;
         end
         begin
            run_insn(32'h10500073, 0, 0, pc+4);               // WFI, mstatus.MIE clear
            if (!irq_timer) $fatal(1, "WFI retired before the timer interrupt");
         end
      join
      run_insn(csr_op(2, 5, 0, 'h344), 5, 'h80, pc+4);        // mip.MTIP
      run_insn(csr_op(6, 0, 8, 'h300), 0, 0, pc+4);           // mstatus.MIE = 1
      take_interrupt(32'h8000_0007, 'h31c);
      run_insn(csr_op(2, 5, 0, 'h342), 5, 32'h8000_0007, pc+4);
      irq_timer = 0;
      run_insn('h30200073, 0, 0, csr.mepc);                   // back with MIE restored
      if (!csr.mstatus.MIE) $fatal(1, "MRET did not restore MIE");
      // External beats software and timer; software beats timer.
      irq_software = 1;
      irq_external = 1;
      irq_timer = 1;
      take_interrupt(32'h8000_000b, 'h32c);
      irq_external = 0;
      run_insn(i(0, 0, 0, 0), 0, 0, pc+4);
      run_insn('h30200073, 0, 0, csr.mepc);
      take_interrupt(32'h8000_0003, 'h30c);
      irq_software = 0;
      irq_timer = 0;
      run_insn('h30200073, 0, 0, csr.mepc);
      // Direct mode, WFI with MIE set: WFI retires, then the interrupt records the next pc.
      run_insn(csr_op(5, 0, 0, 'h305), 0, 0, pc+4);           // mtvec = 0, direct
      fork
         begin
            repeat (5) @(posedge clock);
            irq_software <= 1;
         end
         begin
            run_insn(32'h10500073, 0, 0, pc+4);
            if (!irq_software) $fatal(1, "WFI retired before the software interrupt");
         end
      join
      take_interrupt(32'h8000_0003, 0);
      irq_software = 0;
      run_insn('h30200073, 0, 0, csr.mepc);
      // An interrupt raised mid-divide waits for the divide to retire, then records
      // the following pc.
      run_insn(i(0, 6, 0, -100), 6, -100, pc+4);
      run_insn(i(0, 7, 0, 7), 7, 7, pc+4);
      fork
         begin
            wait (execute.exec_stage.g_md[0].muldiv.state == 2);
            irq_software <= 1;
         end
         begin
            run_insn(rr(1, 4, 5, 6, 7), 5, -14, pc+4);          // DIV
            if (!irq_software) $fatal(1, "divide retired before the software interrupt");
         end
      join
      take_interrupt(32'h8000_0003, 0);
      irq_software = 0;
      run_insn('h30200073, 0, 0, csr.mepc);
      // A clear mstatus.MIE holds off a pending interrupt until it is set.
      run_insn(csr_op(7, 0, 8, 'h300), 0, 0, pc+4);           // mstatus.MIE = 0
      irq_timer = 1;
      run_insn(i(0, 0, 0, 0), 0, 0, pc+4);
      run_insn(csr_op(6, 0, 8, 'h300), 0, 0, pc+4);
      take_interrupt(32'h8000_0007, 0);
      run_insn(csr_op(3, 0, 6, 'h304), 0, 0, pc+4);           // clear mie
      run_insn('h30200073, 0, 0, csr.mepc);
      run_insn(i(0, 0, 0, 0), 0, 0, pc+4);
      irq_timer = 0;
      expected_ops.FP = 1'b0;
      if (seen !== expected_ops) $fatal(1, "unexpected RV32IMAC operation coverage: %h", seen ^ expected_ops);
      events.check("riscv_imc_tb");
      $display("riscv_imc_tb passed (%0d instructions, all RV32IMAC/Zicsr/Zifencei operations plus MRET, WFI, interrupts, and traps)", retired);
      $finish;
   end
   initial begin
      #400000 events.hang("instruction integration timeout");
   end
endmodule
