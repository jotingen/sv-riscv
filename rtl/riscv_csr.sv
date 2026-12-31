// CSR state from the generated riscv_csr_pkg layout plus the current privilege
// level: software writes from Zicsr instructions, M/S trap entry with delegation,
// MRET/SRET, counters, and interrupt-pending inputs.
import riscv_pkg::*;

module riscv_csr #(
   parameter bit ZICBOZ = 0, ZICBOM = 0
) (
   input logic clock,
   input logic reset,
   input riscv_pkg::trap_t trap,
   input logic mret,
   input logic sret,
   input logic retire,
   input logic csr_write_en,
   input logic [11:0] csr_write_addr,
   input logic [31:0] csr_write_data,
   input logic irq_software,
   input logic irq_timer,
   input logic irq_external,
   input logic [63:0] mtime,

   output riscv_pkg::csr_t csr,
   output logic [1:0] priv
);
   riscv_pkg::csr_t next;
   logic [1:0] priv_next;
   logic stip_sw, stip_sw_next;

   // Counter, interrupt, and privilege next state
   always_comb begin
      next = csr;
      priv_next = priv;
      stip_sw_next = stip_sw;
      if (!csr.mcountinhibit.CY)
         {next.mcycleh.COUNT, next.mcycle.COUNT} = {csr.mcycleh.COUNT, csr.mcycle.COUNT} + 1'b1;
      if (retire && !csr.mcountinhibit.IR)
         {next.minstreth.COUNT, next.minstret.COUNT} =
            {csr.minstreth.COUNT, csr.minstret.COUNT} + 1'b1;
      {next.timeh.COUNT, next.time_csr.COUNT} = mtime;
      next.mip.MSIP = irq_software;
      next.mip.MTIP = irq_timer;
      next.mip.MEIP = irq_external;

      // Trap entry and return take priority over software CSR writes.
      if (trap.valid && riscv_pkg::trap_to_s(csr, priv, trap.cause)) begin
         next.sepc = {trap.pc[31:1], 1'b0};
         next.scause = trap.cause;
         next.stval = trap.value;
         next.mstatus.SPP = priv[0];
         next.mstatus.SPIE = csr.mstatus.SIE;
         next.mstatus.SIE = 1'b0;
         priv_next = riscv_pkg::PRIV_S;
      end else if (trap.valid) begin
         next.mepc = {trap.pc[31:1], 1'b0};
         next.mcause = trap.cause;
         next.mtval = trap.value;
         next.mstatus.MPP = priv;
         next.mstatus.MPIE = csr.mstatus.MIE;
         next.mstatus.MIE = 1'b0;
         priv_next = riscv_pkg::PRIV_M;
      end else if (mret) begin
         priv_next = csr.mstatus.MPP;
         next.mstatus.MIE = csr.mstatus.MPIE;
         next.mstatus.MPIE = 1'b1;
         next.mstatus.MPP = riscv_pkg::PRIV_U;
         if (csr.mstatus.MPP != riscv_pkg::PRIV_M) next.mstatus.MPRV = 1'b0;
      end else if (sret) begin
         priv_next = {1'b0, csr.mstatus.SPP};
         next.mstatus.SIE = csr.mstatus.SPIE;
         next.mstatus.SPIE = 1'b1;
         next.mstatus.SPP = 1'b0;
         next.mstatus.MPRV = 1'b0;
      end else if (csr_write_en) begin
         // Software writes override the same-cycle counter increment.
         next = riscv_csr_pkg::csr_write(next, csr_write_addr, csr_write_data);
         if (csr_write_addr == riscv_csr_pkg::CSR_ADDR_MIP && !csr.menvcfgh.STCE)
            stip_sw_next = next.mip.STIP;
      end
      // Use the sampled time CSR so the platform mtime input is not on the
      // comparator path. With STCE off, keep the SBI software interrupt path.
      next.mip.STIP =
           next.menvcfgh.STCE
         ? {csr.timeh.COUNT, csr.time_csr.COUNT} >= {csr.stimecmph.TIME, csr.stimecmp.TIME}
         : stip_sw_next;
      if (!ZICBOZ) begin
         next.menvcfg.CBZE = 1'b0;
         next.senvcfg.CBZE = 1'b0;
      end
      if (!ZICBOM) begin
         {next.menvcfg.CBIE, next.menvcfg.CBCFE} = '0;
         {next.senvcfg.CBIE, next.senvcfg.CBCFE} = '0;
      end
   end

   // Architectural state
   always_ff @(posedge clock) begin
      if (reset) begin
         csr <= riscv_csr_pkg::CSR_RESET;
         priv <= riscv_pkg::PRIV_M;
         stip_sw <= 1'b0;
      end else begin
         csr <= next;
         priv <= priv_next;
         stip_sw <= stip_sw_next;
      end
   end
endmodule : riscv_csr