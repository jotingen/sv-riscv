// Integer register file with explicit read and retirement write ports.
module riscv_reg (
   input logic clock,
   input logic reset,
   input logic [4:0] rs1_addr,
   input logic [4:0] rs2_addr,
   output logic [31:0] rs1_data,
   output logic [31:0] rs2_data,
   input logic write_en,
   input logic [4:0] write_addr,
   input logic [31:0] write_data
);
   logic [31:0] registers[31:0];

   assign rs1_data = rs1_addr == 0 ? 32'b0 : registers[rs1_addr];
   assign rs2_data = rs2_addr == 0 ? 32'b0 : registers[rs2_addr];

   always_ff @(posedge clock) begin
      if (reset) begin
         for (int i = 0; i < 32; i++) registers[i] <= '0;
      end else if (write_en && write_addr != 0) begin
         registers[write_addr] <= write_data;
      end
   end
endmodule
