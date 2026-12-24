// Machine trap records; software CSR access and privileged return are not implemented.
import riscv_pkg::*;

module riscv_csr (
   input logic clock,
   input logic reset,
   input riscv_pkg::trap_t trap,

   output riscv_pkg::csr_t csr
);

   always_ff @(posedge clock) begin

      if (reset) begin
         csr <= '0;
      end else if (trap.valid) begin
         csr.mepc <= {trap.pc[31:1], 1'b0};
         csr.mcause <= trap.cause;
         csr.mtval <= trap.value;
      end

   end


endmodule : riscv_csr
