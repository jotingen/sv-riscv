module riscv_exu_read #(
   parameter int PHYS_REGS = 48,
   parameter int LANES = 2,
   parameter int UOP_BITS = 1
) (
   input logic clock, reset, flush,
   input logic [31:0] prf[PHYS_REGS],
   input logic [LANES-1:0] read_valid,
   input logic [UOP_BITS-1:0] read_uop[LANES],
   input logic [$clog2(PHYS_REGS)-1:0] ps1[LANES], ps2[LANES],
   output logic [LANES-1:0] exec_valid,
   output logic [UOP_BITS-1:0] exec_uop[LANES],
   output logic [31:0] rs1[LANES], rs2[LANES]
);
   // Operand and payload capture
   always_ff @(posedge clock) begin
      if (reset || flush) begin
         exec_valid <= '0;
      end else begin
         exec_valid <= read_valid;
         for (int lane = 0; lane < LANES; lane++) begin
            if (read_valid[lane]) begin
               exec_uop[lane] <= read_uop[lane];
               rs1[lane] <= prf[ps1[lane]];
               rs2[lane] <= prf[ps2[lane]];
            end
         end
      end
   end
endmodule
