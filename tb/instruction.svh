// Generate randomized 16- and 32-bit instructions for the core testbench.

`include "riscv_decode_fn.svh"

class instruction;
   // Weights are indexed by the opcode numbers used in data() and cdata(). A zero weight
   // excludes encodings the randomized tb cannot model: stores (read-only memory), loads
   // other than the x0-relative LW built below, jumps (no controlled target), and
   // anything that traps. Branches are rare so most of the stream runs straight-line.
   localparam int unsigned BASE_WEIGHTS[49] = '{
      0: 0, 3: 0, 12: 0, 13: 0,                             // Illegal and stores
      // LHU, LH, LBU, LB, JALR, JAL, FENCE, ECALL, EBREAK
      24: 0, 25: 0, 26: 0, 27: 0, 28: 0, 29: 0, 30: 0, 31: 0, 32: 0,
      35: 10, 36: 10, 37: 10, 38: 10, 39: 10, 40: 10,       // Branches
      default: 100
   };
   localparam int unsigned COMPRESSED_WEIGHTS[27] = '{
      // C.SWSP, C.SW, C.LWSP, C.LW, C.LI, C.JR, C.JALR, C.JAL, C.J, C.EBREAK
      1: 0, 2: 0, 7: 0, 8: 0, 10: 0, 11: 0, 12: 0, 13: 0, 14: 0, 15: 0,
      16: 10, 17: 10,                                      // C.BNEZ and C.BEQZ
      default: 100
   };

   // Returns an index with probability weights[i] / sum(weights).
   function int pick_weighted(input int unsigned weights[]);
      int unsigned total = 0;
      int unsigned draw;
      foreach (weights[i]) total += weights[i];
      if (total == 0) $fatal(1, "Empty instruction distribution");
      draw = $urandom_range(total - 1, 0);
      foreach (weights[i]) begin
         if (draw < weights[i]) return i;
         draw -= weights[i];
      end
      $fatal(1, "Instruction weight selection failed");
   endfunction

   // Builds a 32-bit instruction of a randomly chosen opcode: random operand bits are
   // overlaid with the opcode's match bits, and the draw is repeated until the generated
   // decoder recognizes it as that opcode (index 0 instead requires an undefined encoding).
   // Branches get branch_offset; LW reads a random word of the load region via x0.
   function logic [31:0] data(input int branch_offset, input int data_words);
      int instr_op_ndx = pick_weighted(BASE_WEIGHTS);
      int attempts = 0;
      logic [9:0] load_word;
      do begin
         if (attempts++ == 64) $fatal(1, "Could not generate base opcode %0d", instr_op_ndx);
         data = $urandom();
         if (instr_op_ndx == 48) begin
            data &= ~riscv_decode_slli_mask();
            data |= riscv_decode_slli_match();
         end
         if (instr_op_ndx == 47) begin
            data &= ~riscv_decode_srai_mask();
            data |= riscv_decode_srai_match();
         end
         if (instr_op_ndx == 46) begin
            data &= ~riscv_decode_srli_mask();
            data |= riscv_decode_srli_match();
         end
         if (instr_op_ndx == 45) begin
            data &= ~riscv_decode_add_mask();
            data |= riscv_decode_add_match();
         end
         if (instr_op_ndx == 44) begin
            data &= ~riscv_decode_addi_mask();
            data |= riscv_decode_addi_match();
         end
         if (instr_op_ndx == 43) begin
            data &= ~riscv_decode_and_mask();
            data |= riscv_decode_and_match();
         end
         if (instr_op_ndx == 42) begin
            data &= ~riscv_decode_andi_mask();
            data |= riscv_decode_andi_match();
         end
         if (instr_op_ndx == 41) begin
            data &= ~riscv_decode_auipc_mask();
            data |= riscv_decode_auipc_match();
         end
         if (instr_op_ndx == 40) begin
            data &= ~riscv_decode_beq_mask();
            data |= riscv_decode_beq_match();
         end
         if (instr_op_ndx == 39) begin
            data &= ~riscv_decode_bge_mask();
            data |= riscv_decode_bge_match();
         end
         if (instr_op_ndx == 38) begin
            data &= ~riscv_decode_bgeu_mask();
            data |= riscv_decode_bgeu_match();
         end
         if (instr_op_ndx == 37) begin
            data &= ~riscv_decode_blt_mask();
            data |= riscv_decode_blt_match();
         end
         if (instr_op_ndx == 36) begin
            data &= ~riscv_decode_bltu_mask();
            data |= riscv_decode_bltu_match();
         end
         if (instr_op_ndx == 35) begin
            data &= ~riscv_decode_bne_mask();
            data |= riscv_decode_bne_match();
         end
         if (instr_op_ndx == 34) begin
            data &= ~riscv_decode_div_mask();
            data |= riscv_decode_div_match();
         end
         if (instr_op_ndx == 33) begin
            data &= ~riscv_decode_divu_mask();
            data |= riscv_decode_divu_match();
         end
         if (instr_op_ndx == 32) begin
            data &= ~riscv_decode_ebreak_mask();
            data |= riscv_decode_ebreak_match();
         end
         if (instr_op_ndx == 31) begin
            data &= ~riscv_decode_ecall_mask();
            data |= riscv_decode_ecall_match();
         end
         if (instr_op_ndx == 30) begin
            data &= ~riscv_decode_fence_mask();
            data |= riscv_decode_fence_match();
         end
         if (instr_op_ndx == 29) begin
            data &= ~riscv_decode_jal_mask();
            data |= riscv_decode_jal_match();
         end
         if (instr_op_ndx == 28) begin
            data &= ~riscv_decode_jalr_mask();
            data |= riscv_decode_jalr_match();
         end
         if (instr_op_ndx == 27) begin
            data &= ~riscv_decode_lb_mask();
            data |= riscv_decode_lb_match();
         end
         if (instr_op_ndx == 26) begin
            data &= ~riscv_decode_lbu_mask();
            data |= riscv_decode_lbu_match();
         end
         if (instr_op_ndx == 25) begin
            data &= ~riscv_decode_lh_mask();
            data |= riscv_decode_lh_match();
         end
         if (instr_op_ndx == 24) begin
            data &= ~riscv_decode_lhu_mask();
            data |= riscv_decode_lhu_match();
         end
         if (instr_op_ndx == 23) begin
            data &= ~riscv_decode_lui_mask();
            data |= riscv_decode_lui_match();
         end
         if (instr_op_ndx == 22) begin
            data &= ~riscv_decode_lw_mask();
            data |= riscv_decode_lw_match();
         end
         if (instr_op_ndx == 21) begin
            data &= ~riscv_decode_mul_mask();
            data |= riscv_decode_mul_match();
         end
         if (instr_op_ndx == 20) begin
            data &= ~riscv_decode_mulh_mask();
            data |= riscv_decode_mulh_match();
         end
         if (instr_op_ndx == 19) begin
            data &= ~riscv_decode_mulhsu_mask();
            data |= riscv_decode_mulhsu_match();
         end
         if (instr_op_ndx == 18) begin
            data &= ~riscv_decode_mulhu_mask();
            data |= riscv_decode_mulhu_match();
         end
         if (instr_op_ndx == 17) begin
            data &= ~riscv_decode_or_mask();
            data |= riscv_decode_or_match();
         end
         if (instr_op_ndx == 16) begin
            data &= ~riscv_decode_ori_mask();
            data |= riscv_decode_ori_match();
         end
         if (instr_op_ndx == 15) begin
            data &= ~riscv_decode_rem_mask();
            data |= riscv_decode_rem_match();
         end
         if (instr_op_ndx == 14) begin
            data &= ~riscv_decode_remu_mask();
            data |= riscv_decode_remu_match();
         end
         if (instr_op_ndx == 13) begin
            data &= ~riscv_decode_sb_mask();
            data |= riscv_decode_sb_match();
         end
         if (instr_op_ndx == 12) begin
            data &= ~riscv_decode_sh_mask();
            data |= riscv_decode_sh_match();
         end
         if (instr_op_ndx == 11) begin
            data &= ~riscv_decode_sll_mask();
            data |= riscv_decode_sll_match();
         end
         if (instr_op_ndx == 10) begin
            data &= ~riscv_decode_slt_mask();
            data |= riscv_decode_slt_match();
         end
         if (instr_op_ndx == 9) begin
            data &= ~riscv_decode_slti_mask();
            data |= riscv_decode_slti_match();
         end
         if (instr_op_ndx == 8) begin
            data &= ~riscv_decode_sltiu_mask();
            data |= riscv_decode_sltiu_match();
         end
         if (instr_op_ndx == 7) begin
            data &= ~riscv_decode_sltu_mask();
            data |= riscv_decode_sltu_match();
         end
         if (instr_op_ndx == 6) begin
            data &= ~riscv_decode_sra_mask();
            data |= riscv_decode_sra_match();
         end
         if (instr_op_ndx == 5) begin
            data &= ~riscv_decode_srl_mask();
            data |= riscv_decode_srl_match();
         end
         if (instr_op_ndx == 4) begin
            data &= ~riscv_decode_sub_mask();
            data |= riscv_decode_sub_match();
         end
         if (instr_op_ndx == 3) begin
            data &= ~riscv_decode_sw_mask();
            data |= riscv_decode_sw_match();
         end
         if (instr_op_ndx == 2) begin
            data &= ~riscv_decode_xor_mask();
            data |= riscv_decode_xor_match();
         end
         if (instr_op_ndx == 1) begin
            data &= ~riscv_decode_xori_mask();
            data |= riscv_decode_xori_match();
         end

         // B-type immediate scrambling: imm[12|10:5] in [31:25], imm[4:1|11] in [11:7].
         if (instr_op_ndx >= 35 && instr_op_ndx <= 40)
            {data[31], data[7], data[30:25], data[11:8]} =
               {branch_offset[12], branch_offset[11], branch_offset[10:5], branch_offset[4:1]};
         // LW with rs1 = x0 and a word-aligned immediate inside the load region.
         if (instr_op_ndx == 22) begin
            load_word = 10'($urandom_range(data_words - 1, 0));
            data[31:20] = {load_word, 2'b00};
            data[19:15] = 0;
         end

      end while (!(((instr_op_ndx == 48) & riscv_decode_slli(
         data
      )) | ((instr_op_ndx == 47) & riscv_decode_srai(
         data
      )) | ((instr_op_ndx == 46) & riscv_decode_srli(
         data
      )) | ((instr_op_ndx == 45) & riscv_decode_add(
         data
      )) | ((instr_op_ndx == 44) & riscv_decode_addi(
         data
      )) | ((instr_op_ndx == 43) & riscv_decode_and(
         data
      )) | ((instr_op_ndx == 42) & riscv_decode_andi(
         data
      )) | ((instr_op_ndx == 41) & riscv_decode_auipc(
         data
      )) | ((instr_op_ndx == 40) & riscv_decode_beq(
         data
      )) | ((instr_op_ndx == 39) & riscv_decode_bge(
         data
      )) | ((instr_op_ndx == 38) & riscv_decode_bgeu(
         data
      )) | ((instr_op_ndx == 37) & riscv_decode_blt(
         data
      )) | ((instr_op_ndx == 36) & riscv_decode_bltu(
         data
      )) | ((instr_op_ndx == 35) & riscv_decode_bne(
         data
      )) | ((instr_op_ndx == 34) & riscv_decode_div(
         data
      )) | ((instr_op_ndx == 33) & riscv_decode_divu(
         data
      )) | ((instr_op_ndx == 32) & riscv_decode_ebreak(
         data
      )) | ((instr_op_ndx == 31) & riscv_decode_ecall(
         data
      )) | ((instr_op_ndx == 30) & riscv_decode_fence(
         data
      )) | ((instr_op_ndx == 29) & riscv_decode_jal(
         data
      )) | ((instr_op_ndx == 28) & riscv_decode_jalr(
         data
      )) | ((instr_op_ndx == 27) & riscv_decode_lb(
         data
      )) | ((instr_op_ndx == 26) & riscv_decode_lbu(
         data
      )) | ((instr_op_ndx == 25) & riscv_decode_lh(
         data
      )) | ((instr_op_ndx == 24) & riscv_decode_lhu(
         data
      )) | ((instr_op_ndx == 23) & riscv_decode_lui(
         data
      )) | ((instr_op_ndx == 22) & riscv_decode_lw(
         data
      )) | ((instr_op_ndx == 21) & riscv_decode_mul(
         data
      )) | ((instr_op_ndx == 20) & riscv_decode_mulh(
         data
      )) | ((instr_op_ndx == 19) & riscv_decode_mulhsu(
         data
      )) | ((instr_op_ndx == 18) & riscv_decode_mulhu(
         data
      )) | ((instr_op_ndx == 17) & riscv_decode_or(
         data
      )) | ((instr_op_ndx == 16) & riscv_decode_ori(
         data
      )) | ((instr_op_ndx == 15) & riscv_decode_rem(
         data
      )) | ((instr_op_ndx == 14) & riscv_decode_remu(
         data
      )) | ((instr_op_ndx == 13) & riscv_decode_sb(
         data
      )) | ((instr_op_ndx == 12) & riscv_decode_sh(
         data
      )) | ((instr_op_ndx == 11) & riscv_decode_sll(
         data
      )) | ((instr_op_ndx == 10) & riscv_decode_slt(
         data
      )) | ((instr_op_ndx == 9) & riscv_decode_slti(
         data
      )) | ((instr_op_ndx == 8) & riscv_decode_sltiu(
         data
      )) | ((instr_op_ndx == 7) & riscv_decode_sltu(
         data
      )) | ((instr_op_ndx == 6) & riscv_decode_sra(
         data
      )) | ((instr_op_ndx == 5) & riscv_decode_srl(
         data
      )) | ((instr_op_ndx == 4) & riscv_decode_sub(
         data
      )) | ((instr_op_ndx == 3) & riscv_decode_sw(
         data
      )) | ((instr_op_ndx == 2) & riscv_decode_xor(
         data
      )) | ((instr_op_ndx == 1) & riscv_decode_xori(
         data
      )) | ((instr_op_ndx == 0) & !riscv_decode_defined(
         data
      ))));
      return data;
   endfunction

   // Compressed counterpart of data(); only C.BEQZ/C.BNEZ use branch_offset.
   function logic [15:0] cdata(input int branch_offset);
      int instr_cop_ndx = pick_weighted(COMPRESSED_WEIGHTS);
      int attempts = 0;
      logic [31:0] data;
      logic valid_operands;
      do begin
         if (attempts++ == 64) $fatal(1, "Could not generate compressed opcode %0d", instr_cop_ndx);
         data = $urandom();
         if (instr_cop_ndx == 26) begin
            data &= ~riscv_decode_c_slli_mask();
            data |= riscv_decode_c_slli_match();
         end
         if (instr_cop_ndx == 25) begin
            data &= ~riscv_decode_c_srai_mask();
            data |= riscv_decode_c_srai_match();
         end
         if (instr_cop_ndx == 24) begin
            data &= ~riscv_decode_c_srli_mask();
            data |= riscv_decode_c_srli_match();
         end
         if (instr_cop_ndx == 23) begin
            data &= ~riscv_decode_c_add_mask();
            data |= riscv_decode_c_add_match();
         end
         if (instr_cop_ndx == 22) begin
            data &= ~riscv_decode_c_addi_mask();
            data |= riscv_decode_c_addi_match();
         end
         if (instr_cop_ndx == 21) begin
            data &= ~riscv_decode_c_addi16sp_mask();
            data |= riscv_decode_c_addi16sp_match();
         end
         if (instr_cop_ndx == 20) begin
            data &= ~riscv_decode_c_addi4spn_mask();
            data |= riscv_decode_c_addi4spn_match();
         end
         if (instr_cop_ndx == 19) begin
            data &= ~riscv_decode_c_and_mask();
            data |= riscv_decode_c_and_match();
         end
         if (instr_cop_ndx == 18) begin
            data &= ~riscv_decode_c_andi_mask();
            data |= riscv_decode_c_andi_match();
         end
         if (instr_cop_ndx == 17) begin
            data &= ~riscv_decode_c_beqz_mask();
            data |= riscv_decode_c_beqz_match();
         end
         if (instr_cop_ndx == 16) begin
            data &= ~riscv_decode_c_bnez_mask();
            data |= riscv_decode_c_bnez_match();
         end
         if (instr_cop_ndx == 15) begin
            data &= ~riscv_decode_c_ebreak_mask();
            data |= riscv_decode_c_ebreak_match();
         end
         if (instr_cop_ndx == 14) begin
            data &= ~riscv_decode_c_j_mask();
            data |= riscv_decode_c_j_match();
         end
         if (instr_cop_ndx == 13) begin
            data &= ~riscv_decode_c_jal_mask();
            data |= riscv_decode_c_jal_match();
         end
         if (instr_cop_ndx == 12) begin
            data &= ~riscv_decode_c_jalr_mask();
            data |= riscv_decode_c_jalr_match();
         end
         if (instr_cop_ndx == 11) begin
            data &= ~riscv_decode_c_jr_mask();
            data |= riscv_decode_c_jr_match();
         end
         if (instr_cop_ndx == 10) begin
            data &= ~riscv_decode_c_li_mask();
            data |= riscv_decode_c_li_match();
         end
         if (instr_cop_ndx == 9) begin
            data &= ~riscv_decode_c_lui_mask();
            data |= riscv_decode_c_lui_match();
         end
         if (instr_cop_ndx == 8) begin
            data &= ~riscv_decode_c_lw_mask();
            data |= riscv_decode_c_lw_match();
         end
         if (instr_cop_ndx == 7) begin
            data &= ~riscv_decode_c_lwsp_mask();
            data |= riscv_decode_c_lwsp_match();
         end
         if (instr_cop_ndx == 6) begin
            data &= ~riscv_decode_c_mv_mask();
            data |= riscv_decode_c_mv_match();
         end
         if (instr_cop_ndx == 5) begin
            data &= ~riscv_decode_c_nop_mask();
            data |= riscv_decode_c_nop_match();
         end
         if (instr_cop_ndx == 4) begin
            data &= ~riscv_decode_c_or_mask();
            data |= riscv_decode_c_or_match();
         end
         if (instr_cop_ndx == 3) begin
            data &= ~riscv_decode_c_sub_mask();
            data |= riscv_decode_c_sub_match();
         end
         if (instr_cop_ndx == 2) begin
            data &= ~riscv_decode_c_sw_mask();
            data |= riscv_decode_c_sw_match();
         end
         if (instr_cop_ndx == 1) begin
            data &= ~riscv_decode_c_swsp_mask();
            data |= riscv_decode_c_swsp_match();
         end
         if (instr_cop_ndx == 0) begin
            data &= ~riscv_decode_c_xor_mask();
            data |= riscv_decode_c_xor_match();
         end

         // CB-format offset scrambling: offset[8|4:3] in [12:10], offset[7:6|2:1|5] in [6:2].
         if (instr_cop_ndx == 16 || instr_cop_ndx == 17)
            {data[12], data[6:5], data[2], data[11:10], data[4:3]} =
               {branch_offset[8], branch_offset[7:6], branch_offset[5],
                branch_offset[4:3], branch_offset[2:1]};

         // Keep reserved encodings and hints not modeled by RVFI out of this stream.
         case (instr_cop_ndx)
            20: valid_operands = data[12:5] != 0;                          // C.ADDI4SPN
            21: valid_operands = {data[12], data[6:2]} != 0;              // C.ADDI16SP
            9:  valid_operands = {data[12], data[6:2]} != 0 && data[11:7] != 0;  // C.LUI
            6, 23: valid_operands = data[11:7] != 0;                     // C.MV/C.ADD
            default: valid_operands = 1'b1;
         endcase
      end while (!valid_operands || !(((instr_cop_ndx == 26) & riscv_decode_c_slli(
         data
      )) | ((instr_cop_ndx == 25) & riscv_decode_c_srai(
         data
      )) | ((instr_cop_ndx == 24) & riscv_decode_c_srli(
         data
      )) | ((instr_cop_ndx == 23) & riscv_decode_c_add(
         data
      )) | ((instr_cop_ndx == 22) & riscv_decode_c_addi(
         data
      )) | ((instr_cop_ndx == 21) & riscv_decode_c_addi16sp(
         data
      )) | ((instr_cop_ndx == 20) & riscv_decode_c_addi4spn(
         data
      )) | ((instr_cop_ndx == 19) & riscv_decode_c_and(
         data
      )) | ((instr_cop_ndx == 18) & riscv_decode_c_andi(
         data
      )) | ((instr_cop_ndx == 17) & riscv_decode_c_beqz(
         data
      )) | ((instr_cop_ndx == 16) & riscv_decode_c_bnez(
         data
      )) | ((instr_cop_ndx == 15) & riscv_decode_c_ebreak(
         data
      )) | ((instr_cop_ndx == 14) & riscv_decode_c_j(
         data
      )) | ((instr_cop_ndx == 13) & riscv_decode_c_jal(
         data
      )) | ((instr_cop_ndx == 12) & riscv_decode_c_jalr(
         data
      )) | ((instr_cop_ndx == 11) & riscv_decode_c_jr(
         data
      )) | ((instr_cop_ndx == 10) & riscv_decode_c_li(
         data
      )) | ((instr_cop_ndx == 9) & riscv_decode_c_lui(
         data
      )) | ((instr_cop_ndx == 8) & riscv_decode_c_lw(
         data
      )) | ((instr_cop_ndx == 7) & riscv_decode_c_lwsp(
         data
      )) | ((instr_cop_ndx == 6) & riscv_decode_c_mv(
         data
      )) | ((instr_cop_ndx == 5) & riscv_decode_c_nop(
         data
      )) | ((instr_cop_ndx == 4) & riscv_decode_c_or(
         data
      )) | ((instr_cop_ndx == 3) & riscv_decode_c_sub(
         data
      )) | ((instr_cop_ndx == 2) & riscv_decode_c_sw(
         data
      )) | ((instr_cop_ndx == 1) & riscv_decode_c_swsp(
         data
      )) | ((instr_cop_ndx == 0) & riscv_decode_c_xor(
         data
      ))));
      return data[15:0];
   endfunction

   function string disasm(input [31:0] data);

      if (riscv_decode_add(data)) begin
         return "ADD";
      end else if (riscv_decode_addi(data)) begin
         return "ADDI";
      end else if (riscv_decode_and(data)) begin
         return "AND";
      end else if (riscv_decode_andi(data)) begin
         return "ANDI";
      end else if (riscv_decode_auipc(data)) begin
         return "AUIPC";
      end else if (riscv_decode_beq(data)) begin
         return "BEQ";
      end else if (riscv_decode_bge(data)) begin
         return "BGE";
      end else if (riscv_decode_bgeu(data)) begin
         return "BGEU";
      end else if (riscv_decode_blt(data)) begin
         return "BLT";
      end else if (riscv_decode_bltu(data)) begin
         return "BLTU";
      end else if (riscv_decode_bne(data)) begin
         return "BNE";
      end else if (riscv_decode_c_add(data)) begin
         return "C.ADD";
      end else if (riscv_decode_c_addi(data)) begin
         return "C.ADDI";
      end else if (riscv_decode_c_addi16sp(data)) begin
         return "C.ADDI16SP";
      end else if (riscv_decode_c_addi4spn(data)) begin
         return "C.ADDI4SPN";
      end else if (riscv_decode_c_and(data)) begin
         return "C.AND";
      end else if (riscv_decode_c_andi(data)) begin
         return "C.ANDI";
      end else if (riscv_decode_c_beqz(data)) begin
         return "C.BEQZ";
      end else if (riscv_decode_c_bnez(data)) begin
         return "C.BNEZ";
      end else if (riscv_decode_c_ebreak(data)) begin
         return "C.EBREAK";
      end else if (riscv_decode_c_j(data)) begin
         return "C.J";
      end else if (riscv_decode_c_jal(data)) begin
         return "C.JAL";
      end else if (riscv_decode_c_jalr(data)) begin
         return "C.JALR";
      end else if (riscv_decode_c_jr(data)) begin
         return "C.JR";
      end else if (riscv_decode_c_li(data)) begin
         return "C.LI";
      end else if (riscv_decode_c_lui(data)) begin
         return "C.LUI";
      end else if (riscv_decode_c_lw(data)) begin
         return "C.LW";
      end else if (riscv_decode_c_lwsp(data)) begin
         return "C.LWSP";
      end else if (riscv_decode_c_mv(data)) begin
         return "C.MV";
      end else if (riscv_decode_c_nop(data)) begin
         return "C.NOP";
      end else if (riscv_decode_c_or(data)) begin
         return "C.OR";
      end else if (riscv_decode_c_slli(data)) begin
         return "C.SLLI";
      end else if (riscv_decode_c_srai(data)) begin
         return "C.SRAI";
      end else if (riscv_decode_c_srli(data)) begin
         return "C.SRLI";
      end else if (riscv_decode_c_sub(data)) begin
         return "C.SUB";
      end else if (riscv_decode_c_sw(data)) begin
         return "C.SW";
      end else if (riscv_decode_c_swsp(data)) begin
         return "C.SWSP";
      end else if (riscv_decode_c_xor(data)) begin
         return "C.XOR";
      end else if (riscv_decode_div(data)) begin
         return "DIV";
      end else if (riscv_decode_divu(data)) begin
         return "DIVU";
      end else if (riscv_decode_ebreak(data)) begin
         return "EBREAK";
      end else if (riscv_decode_ecall(data)) begin
         return "ECALL";
      end else if (riscv_decode_fence(data)) begin
         return "FENCE";
      end else if (riscv_decode_jal(data)) begin
         return "JAL";
      end else if (riscv_decode_jalr(data)) begin
         return "JALR";
      end else if (riscv_decode_lb(data)) begin
         return "LB";
      end else if (riscv_decode_lbu(data)) begin
         return "LBU";
      end else if (riscv_decode_lh(data)) begin
         return "LH";
      end else if (riscv_decode_lhu(data)) begin
         return "LHU";
      end else if (riscv_decode_lui(data)) begin
         return "LUI";
      end else if (riscv_decode_lw(data)) begin
         return "LW";
      end else if (riscv_decode_mul(data)) begin
         return "MUL";
      end else if (riscv_decode_mulh(data)) begin
         return "MULH";
      end else if (riscv_decode_mulhsu(data)) begin
         return "MULHSU";
      end else if (riscv_decode_mulhu(data)) begin
         return "MULHU";
      end else if (riscv_decode_or(data)) begin
         return "OR";
      end else if (riscv_decode_ori(data)) begin
         return "ORI";
      end else if (riscv_decode_rem(data)) begin
         return "REM";
      end else if (riscv_decode_remu(data)) begin
         return "REMU";
      end else if (riscv_decode_sb(data)) begin
         return "SB";
      end else if (riscv_decode_sh(data)) begin
         return "SH";
      end else if (riscv_decode_sll(data)) begin
         return "SLL";
      end else if (riscv_decode_slli(data)) begin
         return "SLLI";
      end else if (riscv_decode_slt(data)) begin
         return "SLT";
      end else if (riscv_decode_slti(data)) begin
         return "SLTI";
      end else if (riscv_decode_sltiu(data)) begin
         return "SLTIU";
      end else if (riscv_decode_sltu(data)) begin
         return "SLTU";
      end else if (riscv_decode_sra(data)) begin
         return "SRA";
      end else if (riscv_decode_srai(data)) begin
         return "SRAI";
      end else if (riscv_decode_srl(data)) begin
         return "SRL";
      end else if (riscv_decode_srli(data)) begin
         return "SRLI";
      end else if (riscv_decode_sub(data)) begin
         return "SUB";
      end else if (riscv_decode_sw(data)) begin
         return "SW";
      end else if (riscv_decode_xor(data)) begin
         return "XOR";
      end else if (riscv_decode_xori(data)) begin
         return "XORI";
      end else begin
         return "ILLEGAL";
      end


      return "ERROR";

   endfunction

endclass
