// Machine CSR state from the generated riscv_csr_pkg layout: software writes from
// Zicsr instructions, trap entry, MRET, counters, and interrupt-pending inputs.
import riscv_pkg::*;

module riscv_csr (
   input logic clock,
   input logic reset,
   input riscv_pkg::trap_t trap,
   input logic mret,
   input logic retire,
   input logic csr_write_en,
   input logic [11:0] csr_write_addr,
   input logic [31:0] csr_write_data,
   input logic irq_software,
   input logic irq_timer,
   input logic irq_external,
   input logic [63:0] mtime,

   output riscv_pkg::csr_t csr
);
   riscv_pkg::csr_t next;

   always_comb begin
      next = csr;
      if (!csr.mcountinhibit.CY)
         {next.mcycleh.COUNT, next.mcycle.COUNT} = {csr.mcycleh.COUNT, csr.mcycle.COUNT} + 1'b1;
      if (retire && !csr.mcountinhibit.IR)
         {next.minstreth.COUNT, next.minstret.COUNT} =
            {csr.minstreth.COUNT, csr.minstret.COUNT} + 1'b1;
      {next.timeh.COUNT, next.time_csr.COUNT} = mtime;
      next.mip.MSIP = irq_software;
      next.mip.MTIP = irq_timer;
      next.mip.MEIP = irq_external;

      if (trap.valid) begin
         next.mepc = {trap.pc[31:1], 1'b0};
         next.mcause = trap.cause;
         next.mtval = trap.value;
         next.mstatus.MPIE = csr.mstatus.MIE;
         next.mstatus.MIE = 1'b0;
      end else if (mret) begin
         // MPP is fixed at M, which is also the least-privileged supported mode.
         next.mstatus.MIE = csr.mstatus.MPIE;
         next.mstatus.MPIE = 1'b1;
      end else if (csr_write_en) begin
         // Software writes override the same-cycle counter increment.
         next = riscv_csr_pkg::csr_write(next, csr_write_addr, csr_write_data);
      end
   end

   always_ff @(posedge clock) begin
      if (reset) csr <= riscv_csr_pkg::CSR_RESET;
      else csr <= next;
   end
endmodule : riscv_csr
