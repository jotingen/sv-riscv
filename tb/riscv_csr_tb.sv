// Directed tests for the generated CSR package and riscv_csr trap entry and MRET.
`timescale 1ns / 1ps

module riscv_csr_tb;
   import riscv_csr_pkg::*;

   logic clock = 0;
   logic reset = 1;
   riscv_pkg::trap_t trap = '0;
   logic mret = 0;
   riscv_pkg::csr_t csr;
   csr_regs_t regs;

   riscv_csr dut (.*);
   always #5 clock = ~clock;

   task automatic check(input logic condition, input string message);
      if (!condition) $fatal(1, "%s", message);
   endtask

   initial begin
      regs = CSR_RESET;
      check(csr_read(regs, CSR_ADDR_MISA) == 32'h4000_1104, "misa reset is not RV32IMC");
      check(regs.mstatus.MPP == 2'b11, "mstatus.MPP is not machine mode");
      check(csr_read(regs, CSR_ADDR_MSTATUS) == 32'h0000_1800, "mstatus reset value");
      check(csr_read(regs, CSR_ADDR_CYCLE) == '0, "unimplemented CSR reads nonzero");

      check(csr_access_legal(CSR_ADDR_MSCRATCH, 2'b11, 1'b1), "mscratch write rejected");
      check(csr_access_legal(CSR_ADDR_MHARTID, 2'b11, 1'b0), "mhartid read rejected");
      check(!csr_access_legal(CSR_ADDR_MHARTID, 2'b11, 1'b1), "read-only CSR write accepted");
      check(!csr_access_legal(CSR_ADDR_MSCRATCH, 2'b00, 1'b0), "user access to M CSR accepted");
      check(!csr_access_legal(CSR_ADDR_SSTATUS, 2'b11, 1'b0), "unimplemented CSR accepted");

      regs = csr_write(regs, CSR_ADDR_MSCRATCH, 32'hDEAD_BEEF);
      check(regs.mscratch == 32'hDEAD_BEEF, "mscratch write");
      regs = csr_write(regs, CSR_ADDR_MEPC, 32'h1234_5679);
      check(regs.mepc == 32'h1234_5678, "mepc bit 0 is writable");
      regs = csr_write(regs, CSR_ADDR_MISA, '0);
      check(regs.misa == CSR_MISA_RESET, "misa is writable");
      regs = csr_write(regs, CSR_ADDR_MSTATUS, '1);
      check(regs.mstatus == 32'h0000_1888, "mstatus writable bits");
      regs = csr_write(regs, CSR_ADDR_MTVEC, 32'h0000_1001);
      check(regs.mtvec.BASE == 30'h400 && regs.mtvec.MODE == 2'd1, "mtvec vectored write");
      regs = csr_write(regs, CSR_ADDR_MTVEC, 32'h0000_2002);
      check(regs.mtvec.BASE == 30'h800 && regs.mtvec.MODE == 2'd1, "mtvec reserved mode accepted");

      repeat (2) @(negedge clock);
      reset = 0;
      check(csr == CSR_RESET, "riscv_csr reset value");
      regs = CSR_RESET;
      regs.mstatus.MIE = 1'b1;
      force dut.csr = regs;
      @(negedge clock);
      release dut.csr;
      trap = '{valid: 1'b1, pc: 32'h0000_0103, cause: 32'd2, value: 32'h0000_0013};
      @(negedge clock);
      trap = '0;
      check(csr.mepc == 32'h0000_0102, "trap mepc");
      check(csr.mcause == 32'd2 && csr.mtval == 32'h13, "trap mcause or mtval");
      check(csr.mstatus.MPIE && !csr.mstatus.MIE, "trap mstatus interrupt stack");
      check(csr.mstatus.MPP == 2'b11, "trap mstatus.MPP");

      // A nested trap stacks MIE=0; MRET restores it and sets MPIE.
      trap = '{valid: 1'b1, pc: 32'h0000_0000, cause: 32'd11, value: 32'h0};
      @(negedge clock);
      trap = '0;
      check(!csr.mstatus.MPIE && !csr.mstatus.MIE, "nested trap mstatus");
      mret = 1;
      @(negedge clock);
      check(!csr.mstatus.MIE && csr.mstatus.MPIE, "MRET with MPIE clear");
      @(negedge clock);
      check(csr.mstatus.MIE && csr.mstatus.MPIE, "MRET with MPIE set");
      mret = 0;
      check(csr.mepc == 32'h0 && csr.mstatus.MPP == 2'b11, "MRET changed mepc or MPP");

      $display("riscv_csr_tb passed");
      $finish;
   end
endmodule
