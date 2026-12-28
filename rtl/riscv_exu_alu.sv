// Combinational RV32I arithmetic and logical execution with RVFI results. RV32M
// operations execute in the multi-cycle riscv_exu_muldiv.
import riscv_pkg::*;

module riscv_exu_alu (
   input logic clock,
   input logic reset,

   input logic            vld,
   input riscv_pkg::idu_t idu,

   input logic [31:0] rs1_data,
   input logic [31:0] rs2_data,

   output logic        register_write_en,
   output logic [ 4:0] register_write,
   output logic [31:0] register_write_data,

   output logic done,

   output logic rvfi_valid,
   output riscv_pkg::rvfi_t rvfi
);
   logic result_ready;
   logic active;

   // --------------------
   // ALU result selection
   // --------------------
   assign active = vld === 1'b1;
   assign done = result_ready && (reset !== 1'b1);
   assign register_write_en = done;
   assign register_write = active ? idu.rd : '0;
   assign rvfi_valid = active && (reset !== 1'b1);

   always_comb begin
      result_ready = 1'b0;
      register_write_data = '0;
      if (active) begin
         if (idu.op.ADD) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] + rs2_data[31:0];
         end
         if (idu.op.ADDI) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] + idu.immed[31:0];
         end
         if (idu.op.AND) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] & rs2_data[31:0];
         end
         if (idu.op.ANDI) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] & idu.immed[31:0];
         end
         if (idu.op.AUIPC) begin
            result_ready = 1'b1;
            register_write_data[31:0] = idu.addr[31:0] + idu.immed[31:0];
         end
         if (idu.op.LUI) begin
            result_ready = 1'b1;
            register_write_data[31:0] = idu.immed[31:0];
         end
         if (idu.op.OR) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] | rs2_data[31:0];
         end
         if (idu.op.ORI) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] | idu.immed[31:0];
         end
         if (idu.op.SLL) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] << rs2_data[4:0];
         end
         if (idu.op.SLLI) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] << idu.immed[4:0];
         end
         if (idu.op.SLT) begin
            result_ready = 1'b1;
            register_write_data[31:1] = '0;
            register_write_data[0] = $signed(rs1_data[31:0]) < $signed(rs2_data[31:0]);
         end
         if (idu.op.SLTI) begin
            result_ready = 1'b1;
            register_write_data[31:1] = '0;
            register_write_data[0] = $signed(rs1_data[31:0]) < $signed(idu.immed[31:0]);
         end
         if (idu.op.SLTIU) begin
            result_ready = 1'b1;
            register_write_data[31:1] = '0;
            register_write_data[0] = rs1_data[31:0] < idu.immed[31:0];
         end
         if (idu.op.SLTU) begin
            result_ready = 1'b1;
            register_write_data[31:1] = '0;
            register_write_data[0] = rs1_data[31:0] < rs2_data[31:0];
         end
         if (idu.op.SRA) begin
            result_ready = 1'b1;
            register_write_data[31:0] = $signed(rs1_data[31:0]) >>> rs2_data[4:0];
         end
         if (idu.op.SRAI) begin
            result_ready = 1'b1;
            register_write_data[31:0] = $signed(rs1_data[31:0]) >>> idu.immed[4:0];
         end
         if (idu.op.SRL) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] >> rs2_data[4:0];
         end
         if (idu.op.SRLI) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] >> idu.immed[4:0];
         end
         if (idu.op.SUB) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] - rs2_data[31:0];
         end
         if (idu.op.XOR) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] ^ rs2_data[31:0];
         end
         if (idu.op.XORI) begin
            result_ready = 1'b1;
            register_write_data[31:0] = rs1_data[31:0] ^ idu.immed[31:0];
         end
      end
   end

   // Retirement record
   always_comb begin
      rvfi = '0;
      if (active) begin
         rvfi.order[63:0] = idu.seq[63:0];
         rvfi.insn[31:0] = idu.data[31:0];
         rvfi.rs1_addr[4:0] = idu.rs1[4:0];
         rvfi.rs2_addr[4:0] = idu.rs2[4:0];
         rvfi.rs1_rdata[31:0] = rs1_data[31:0];
         rvfi.rs2_rdata[31:0] = rs2_data[31:0];
         rvfi.rd_addr[4:0] = idu.rd[4:0];
         rvfi.rd_wdata[31:0] = register_write_data[31:0];
         if (idu.rd[4:0] == 'd0) begin
            rvfi.rd_wdata[31:0] = '0;
         end
         rvfi.pc_rdata[31:0] = idu.addr[31:0];
         rvfi.pc_wdata[31:0] = idu.addr_next[31:0];
      end
   end

endmodule : riscv_exu_alu
