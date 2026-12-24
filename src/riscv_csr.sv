// Machine CSR state from the generated riscv_csr_pkg layout. Trap entry and MRET are
// handled here; software CSR access is not implemented.
import riscv_pkg::*;

module riscv_csr (
   input logic clock,
   input logic reset,
   input riscv_pkg::trap_t trap,
   input logic mret,

   output riscv_pkg::csr_t csr
);

   always_ff @(posedge clock) begin

      if (reset) begin
         csr <= riscv_csr_pkg::CSR_RESET;
      end else if (trap.valid) begin
         csr.mepc <= {trap.pc[31:1], 1'b0};
         csr.mcause <= trap.cause;
         csr.mtval <= trap.value;
         csr.mstatus.MPIE <= csr.mstatus.MIE;
         csr.mstatus.MIE <= 1'b0;
      end else if (mret) begin
         // MPP is fixed at M, which is also the least-privileged supported mode.
         csr.mstatus.MIE <= csr.mstatus.MPIE;
         csr.mstatus.MPIE <= 1'b1;
      end

   end


endmodule : riscv_csr
