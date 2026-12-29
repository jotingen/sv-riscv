// Combinational integer, bit manipulation, branch, and jump execution with
// RVFI results. RV32M operations execute in the multi-cycle riscv_exu_muldiv.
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
   output logic branch_valid,
   output logic branch_taken,
   output logic branch_mispred,

   output logic rvfi_valid,
   output riscv_pkg::rvfi_t rvfi
);
   logic result_ready;
   logic active;
   logic is_branch;
   logic [31:0] branch_target, branch_next_pc;
   logic [31:0] bit_result, count_input, add_input, bit_mask;
   logic [4:0] bit_index, rotate_right;

   function automatic logic [5:0] leading_zeros(input logic [31:0] word);
      logic [15:0] half;
      logic [7:0] byte_group;
      logic [3:0] nibble;
      logic [1:0] pair_bits;
      logic [4:0] count;
      count[4] = word[31:16] == 0;
      half = count[4] ? word[15:0] : word[31:16];
      count[3] = half[15:8] == 0;
      byte_group = count[3] ? half[7:0] : half[15:8];
      count[2] = byte_group[7:4] == 0;
      nibble = count[2] ? byte_group[3:0] : byte_group[7:4];
      count[1] = nibble[3:2] == 0;
      pair_bits = count[1] ? nibble[1:0] : nibble[3:2];
      count[0] = !pair_bits[1];
      return word == 0 ? 6'd32 : {1'b0, count};
   endfunction

   function automatic logic [5:0] population(input logic [31:0] word);
      logic [2:0] nibble[8];
      logic [3:0] octet[4];
      for (int i = 0; i < 8; i++) begin
         nibble[i] =
              (3'(word[4*i]) + 3'(word[4*i+1]))
            + (3'(word[4*i+2]) + 3'(word[4*i+3]));
      end
      for (int i = 0; i < 4; i++) octet[i] = 4'(nibble[2*i]) + 4'(nibble[2*i+1]);
      return (6'(octet[0]) + 6'(octet[1])) + (6'(octet[2]) + 6'(octet[3]));
   endfunction

   assign bit_index = idu.rs2_used ? rs2_data[4:0] : idu.immed[4:0];
   assign rotate_right = idu.bit_op == BIT_ROL ? -bit_index : bit_index;
   assign bit_mask = 32'd1 << bit_index;
   always_comb begin
      for (int i = 0; i < 32; i++)
         count_input[i] = idu.bit_op == BIT_CTZ ? rs1_data[31-i] : rs1_data[i];
      case (idu.bit_op)
         BIT_SH1ADD: add_input = rs1_data << 1;
         BIT_SH2ADD: add_input = rs1_data << 2;
         default: add_input = rs1_data << 3;
      endcase
      case (idu.bit_op)
         BIT_SH1ADD, BIT_SH2ADD, BIT_SH3ADD: bit_result = add_input + rs2_data;
         BIT_ANDN: bit_result = rs1_data & ~rs2_data;
         BIT_ORN: bit_result = rs1_data | ~rs2_data;
         BIT_XNOR: bit_result = rs1_data ^ ~rs2_data;
         BIT_CLZ, BIT_CTZ: bit_result = {26'b0, leading_zeros(count_input)};
         BIT_CPOP: bit_result = {26'b0, population(rs1_data)};
         BIT_MIN: bit_result = $signed(rs1_data) < $signed(rs2_data) ? rs1_data : rs2_data;
         BIT_MAX: bit_result = $signed(rs1_data) < $signed(rs2_data) ? rs2_data : rs1_data;
         BIT_MINU: bit_result = rs1_data < rs2_data ? rs1_data : rs2_data;
         BIT_MAXU: bit_result = rs1_data < rs2_data ? rs2_data : rs1_data;
         BIT_SEXT_B: bit_result = {{24{rs1_data[7]}}, rs1_data[7:0]};
         BIT_SEXT_H: bit_result = {{16{rs1_data[15]}}, rs1_data[15:0]};
         BIT_ZEXT_H: bit_result = {16'b0, rs1_data[15:0]};
         BIT_ROL, BIT_ROR: bit_result = 32'({rs1_data, rs1_data} >> rotate_right);
         BIT_ORC_B:
            for (int i = 0; i < 4; i++) bit_result[8*i+:8] = {8{|rs1_data[8*i+:8]}};
         BIT_REV8: bit_result = {rs1_data[7:0], rs1_data[15:8], rs1_data[23:16], rs1_data[31:24]};
         BIT_BCLR: bit_result = rs1_data & ~bit_mask;
         BIT_BEXT: bit_result = {31'b0, |(rs1_data & bit_mask)};
         BIT_BINV: bit_result = rs1_data ^ bit_mask;
         BIT_BSET: bit_result = rs1_data | bit_mask;
         BIT_CZERO_EQZ: bit_result = rs2_data == 0 ? '0 : rs1_data;
         BIT_CZERO_NEZ: bit_result = rs2_data != 0 ? '0 : rs1_data;
         default: bit_result = '0;
      endcase
   end

   // --------------------
   // ALU result selection
   // --------------------
   assign active = vld === 1'b1;
   assign done = result_ready && (reset !== 1'b1);
   assign register_write_en = done;
   assign register_write = active ? idu.rd : '0;
   assign rvfi_valid = active && (reset !== 1'b1);
   assign is_branch =
        idu.op.BEQ | idu.op.BNE | idu.op.BLT | idu.op.BGE | idu.op.BLTU | idu.op.BGEU
      | idu.op.JAL | idu.op.JALR;
   assign branch_valid = active && is_branch;
   assign branch_taken =
        idu.op.JAL | idu.op.JALR
      | (idu.op.BEQ && rs1_data == rs2_data)
      | (idu.op.BNE && rs1_data != rs2_data)
      | (idu.op.BLT && $signed(rs1_data) < $signed(rs2_data))
      | (idu.op.BGE && $signed(rs1_data) >= $signed(rs2_data))
      | (idu.op.BLTU && rs1_data < rs2_data)
      | (idu.op.BGEU && rs1_data >= rs2_data);
   assign branch_target =
        idu.op.JALR
      ? (rs1_data + idu.immed) & 32'hfffffffe
      : idu.addr + idu.immed;
   assign branch_next_pc = branch_taken ? branch_target : idu.addr_next;
   assign branch_mispred =
        branch_valid
      && (  (branch_taken != idu.br.taken)
         || (branch_taken && branch_target != idu.br.target)
         );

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
         if (idu.op.BIT_ALU) begin
            result_ready = idu.bit_op >= BIT_SH1ADD && idu.bit_op <= BIT_CZERO_NEZ;
            register_write_data = bit_result;
         end
         if (is_branch) begin
            result_ready = 1'b1;
            if (idu.op.JAL || idu.op.JALR) register_write_data = idu.addr_next;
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
         rvfi.pc_wdata[31:0] = is_branch ? branch_next_pc : idu.addr_next;
      end
   end

endmodule : riscv_exu_alu
