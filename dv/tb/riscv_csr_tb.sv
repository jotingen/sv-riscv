// Directed tests for the generated CSR package and riscv_csr trap entry, MRET,
// software writes, counters, and interrupt-pending inputs.
`timescale 1ns / 1ps

module riscv_csr_tb;
   import riscv_csr_pkg::*;

   logic clock = 0;
   logic reset = 1;
   riscv_pkg::trap_t trap = '0;
   logic mret = 0;
   logic sret = 0;
   logic retire = 0;
   logic csr_write_en = 0;
   logic [11:0] csr_write_addr = '0;
   logic [31:0] csr_write_data = '0;
   logic irq_software = 0;
   logic irq_timer = 0;
   logic irq_external = 0;
   logic [63:0] mtime = '0;
   riscv_pkg::csr_t csr;
   logic [1:0] priv;
   csr_regs_t regs;

   riscv_csr dut (.fp_commit(1'b0), .fp_flags('0), .*);
   always #5 clock = ~clock;

   // Result checker
   task automatic check(input logic condition, input string message);
      if (!condition) $fatal(1, "%s", message);
   endtask

   task automatic write_csr(input logic [11:0] addr, input logic [31:0] data);
      csr_write_en = 1;
      csr_write_addr = addr;
      csr_write_data = data;
      @(negedge clock);
      csr_write_en = 0;
   endtask

   // CSR, trap, and counter stimulus
   initial begin
      regs = CSR_RESET;
      check(csr_read(regs, CSR_ADDR_MISA) == 32'h4014_1107, "misa reset is not RV32IMACB with S/U");
      check(regs.mstatus.MPP == 2'b11, "mstatus.MPP is not machine mode");
      check(csr_read(regs, CSR_ADDR_MSTATUS) == 32'h0000_1800, "mstatus reset value");
      check(csr_read(regs, CSR_ADDR_SATP) == '0, "satp did not reset to Bare");

      check(csr_access_legal(CSR_ADDR_MSCRATCH, 2'b11, 1'b1), "mscratch write rejected");
      check(csr_access_legal(CSR_ADDR_MHARTID, 2'b11, 1'b0), "mhartid read rejected");
      check(!csr_access_legal(CSR_ADDR_MHARTID, 2'b11, 1'b1), "read-only CSR write accepted");
      check(!csr_access_legal(CSR_ADDR_MSCRATCH, 2'b00, 1'b0), "user access to M CSR accepted");
      check(csr_access_legal(CSR_ADDR_SSTATUS, 2'b01, 1'b0), "supervisor sstatus read rejected");
      check(!csr_access_legal(CSR_ADDR_SSTATUS, 2'b00, 1'b0), "user sstatus read accepted");

      check(csr_access_legal(CSR_ADDR_CYCLE, 2'b11, 1'b0), "cycle read rejected");
      check(!csr_access_legal(CSR_ADDR_CYCLE, 2'b11, 1'b1), "cycle alias write accepted");
      check(!csr_access_legal(CSR_ADDR_TIME, 2'b11, 1'b1), "time write accepted");
      check(csr_access_legal(CSR_ADDR_MCYCLEH, 2'b11, 1'b1), "mcycleh write rejected");
      regs = csr_write(regs, CSR_ADDR_MCYCLE, 32'h1234_5678);
      check(csr_read(regs, CSR_ADDR_CYCLE) == 32'h1234_5678, "cycle alias read");
      regs = csr_write(regs, CSR_ADDR_MIP, '1);
      check(csr_read(regs, CSR_ADDR_MIP) == 32'h0000_0222, "wrong mip software-writable bits");
      regs = csr_write(regs, CSR_ADDR_MIE, '1);
      check(csr_read(regs, CSR_ADDR_MIE) == 32'h0000_0aaa, "mie writable bits");
      regs = CSR_RESET;
      regs = csr_write(regs, CSR_ADDR_MSCRATCH, 32'hDEAD_BEEF);
      check(regs.mscratch == 32'hDEAD_BEEF, "mscratch write");
      regs = csr_write(regs, CSR_ADDR_MEPC, 32'h1234_5679);
      check(regs.mepc == 32'h1234_5678, "mepc bit 0 is writable");
      regs = csr_write(regs, CSR_ADDR_MISA, '0);
      check(regs.misa == CSR_MISA_RESET, "misa is writable");
      regs = csr_write(regs, CSR_ADDR_MSTATUS, '1);
      check(regs.mstatus == 32'h007e_79aa, "mstatus writable bits");
      regs = csr_write(regs, CSR_ADDR_MTVEC, 32'h0000_1001);
      check(regs.mtvec.BASE == 30'h400 && regs.mtvec.MODE == 2'd1, "mtvec vectored write");
      regs = csr_write(regs, CSR_ADDR_MTVEC, 32'h0000_2002);
      check(regs.mtvec.BASE == 30'h800 && regs.mtvec.MODE == 2'd1, "mtvec reserved mode accepted");

      repeat (2) @(negedge clock);
      reset = 0;
      check(csr == CSR_RESET, "riscv_csr reset value");
      write_csr(CSR_ADDR_MSTATUS, 32'h0000_7800);
      check(csr.mstatus == 32'h0000_1800, "mstatus.FS must stay off without an FPU");
      regs = CSR_RESET;
      regs.mstatus.MIE = 1'b1;
      // Load MIE = 1 into the DUT for one cycle so trap entry has an enable to stack.
      force dut.csr = regs;
      @(negedge clock);
      release dut.csr;
      // An odd trap pc checks that mepc bit 0 is cleared on capture.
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
      mret = 0;
      check(csr.mepc == 32'h0 && csr.mstatus.MPP == riscv_pkg::PRIV_U
         && priv == riscv_pkg::PRIV_M, "MRET mepc or privilege");

      // Counters: mcycle every clock, minstret on retire, both inhibited by mcountinhibit.
      begin
         logic [63:0] cycle0, instret0;
         cycle0 = {csr.mcycleh.COUNT, csr.mcycle.COUNT};
         instret0 = {csr.minstreth.COUNT, csr.minstret.COUNT};
         repeat (3) @(negedge clock);
         check({csr.mcycleh.COUNT, csr.mcycle.COUNT} == cycle0 + 3, "mcycle increment");
         check({csr.minstreth.COUNT, csr.minstret.COUNT} == instret0, "minstret without retire");
         retire = 1;
         repeat (2) @(negedge clock);
         retire = 0;
         check({csr.minstreth.COUNT, csr.minstret.COUNT} == instret0 + 2, "minstret increment");
      end
      csr_write_en = 1;
      csr_write_addr = CSR_ADDR_MCYCLE;
      csr_write_data = 32'hFFFF_FFFF;
      @(negedge clock);
      csr_write_addr = CSR_ADDR_MCYCLEH;
      csr_write_data = 32'h0000_0007;
      @(negedge clock);
      csr_write_en = 0;
      // The mcycle low word incremented to wrap on the mcycleh write cycle.
      check(csr.mcycleh.COUNT == 32'd7 && csr.mcycle.COUNT == 32'd0, "mcycle 64-bit write");
      @(negedge clock);
      check(csr.mcycleh.COUNT == 32'd7 && csr.mcycle.COUNT == 32'd1, "mcycle after write");
      // mcountinhibit = CY|IR freezes both counters despite clocks and retirements.
      csr_write_en = 1;
      csr_write_addr = CSR_ADDR_MCOUNTINHIBIT;
      csr_write_data = 32'h0000_0005;
      @(negedge clock);
      csr_write_en = 0;
      retire = 1;
      repeat (3) @(negedge clock);
      retire = 0;
      check(csr.mcycle.COUNT == 32'd2, "mcountinhibit.CY ignored");
      check(csr.mcountinhibit.CY && csr.mcountinhibit.IR, "mcountinhibit write");

      mtime = 64'h0000_0012_3456_789A;
      irq_software = 1;
      irq_external = 1;
      @(negedge clock);
      check(csr.time_csr.COUNT == 32'h3456_789A && csr.timeh.COUNT == 32'h12, "time mirrors mtime");
      check(csr.mip.MSIP && !csr.mip.MTIP && csr.mip.MEIP, "mip inputs");
      irq_software = 0;
      irq_external = 0;
      irq_timer = 1;
      @(negedge clock);
      check(!csr.mip.MSIP && csr.mip.MTIP && !csr.mip.MEIP, "mip timer input");

      // RV32 Sstc compares both halves; STCE also gives hardware ownership of STIP.
      write_csr(CSR_ADDR_MIP, 32'h20);
      check(csr.mip.STIP, "software STIP with STCE clear");
      write_csr(CSR_ADDR_STIMECMPH, 32'h13);
      write_csr(CSR_ADDR_STIMECMP, 32'h0);
      write_csr(CSR_ADDR_MENVCFGH, 32'h8000_0000);
      check(!csr.mip.STIP, "stimecmp ignored high half");
      write_csr(CSR_ADDR_MIP, 32'h20);
      check(!csr.mip.STIP, "software write set hardware STIP");
      mtime = 64'h0000_0013_0000_0000;
      repeat (2) @(negedge clock);
      check(csr.mip.STIP, "supervisor timer did not pend at equality");
      write_csr(CSR_ADDR_MIP, '0);
      check(csr.mip.STIP, "software write cleared hardware STIP");
      write_csr(CSR_ADDR_STIMECMP, 32'd1);
      @(negedge clock);
      check(!csr.mip.STIP, "supervisor timer did not clear on rearm");
      write_csr(CSR_ADDR_MENVCFGH, '0);
      check(csr.mip.STIP, "clearing STCE did not restore software STIP");
      write_csr(CSR_ADDR_MIP, '0);
      check(!csr.mip.STIP, "software STIP did not clear");

      // Trap entry wins over a same-cycle software write.
      csr_write_en = 1;
      csr_write_addr = CSR_ADDR_MSCRATCH;
      csr_write_data = 32'h1111_1111;
      trap = '{valid: 1'b1, pc: 32'h0000_0040, cause: 32'h8000_0007, value: 32'h0};
      @(negedge clock);
      trap = '0;
      csr_write_en = 0;
      check(csr.mcause == 32'h8000_0007 && csr.mscratch != 32'h1111_1111, "trap and write priority");

      $display("riscv_csr_tb passed");
      $finish;
   end
endmodule
