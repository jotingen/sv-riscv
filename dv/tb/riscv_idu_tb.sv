// Exhaustively compare RV32C/Zcb decoding with an independent expansion.
`timescale 1ns / 1ps
module riscv_idu_tb;
   logic clock = 0, reset = 1;
   riscv_pkg::ifu_t compressed, expanded;
   riscv_pkg::idu_t actual, reference_idu;
   logic actual_valid, reference_valid, actual_ready, reference_ready;
   integer checked = 0;
   riscv_idu compressed_decoder (
      .clock(clock), .reset(reset), .idu_ready(1'b1), .ifu_ready(actual_ready),
      .flush(1'b0), .flush_seq(64'b0), .ifu_vld(1'b1), .ifu(compressed),
      .idu_vld(actual_valid), .idu(actual)
   );
   riscv_idu expanded_decoder (
      .clock(clock), .reset(reset), .idu_ready(1'b1), .ifu_ready(reference_ready),
      .flush(1'b0), .flush_seq(64'b0), .ifu_vld(1'b1), .ifu(expanded),
      .idu_vld(reference_valid), .idu(reference_idu)
   );
   always #5 clock = ~clock;

   // RV32I reference instruction encoders
   function automatic logic [31:0] imm_insn(
      input logic [6:0] opcode, input logic [2:0] f,
      input logic [4:0] rd, rs1, input integer imm
   );
      return {imm[11:0], rs1, f, rd, opcode};
   endfunction
   function automatic logic [31:0] reg_insn(
      input logic [6:0] f7, input logic [2:0] f, input logic [4:0] rd, rs1, rs2
   );
      return {f7, rs2, rs1, f, rd, 7'h33};
   endfunction
   function automatic logic [31:0] store_insn(
      input logic [4:0] rs1, rs2, input integer imm, input logic [2:0] f = 2
   );
      return {imm[11:5], rs2, rs1, f, imm[4:0], 7'h23};
   endfunction
   // Reference RV32C-to-RV32I expansion written from the spec tables. Reserved and
   // unsupported encodings return 32'hffffffff, which the reference decoder flags as
   // ILLEGAL. Most HINTs that write x0 expand to a NOP (32'h13).
   // Reference compressed expansion
   function automatic logic [31:0] expand(input logic [15:0] h);
      logic [4:0] rd, rs1p, rs2p;
      logic [31:0] result;
      integer imm, offset;
      rd = h[11:7];
      rs1p = 8 + h[9:7];
      rs2p = 8 + h[4:2];
      imm = $signed({h[12], h[6:2]});
      result = 32'hffffffff;
      case (h[1:0])
         0: case (h[15:13])
            // C.ADDI4SPN: nzuimm[5:4|9:6|2|3]
            0: begin
               offset =
                    (int'(h[10:7]) << 6) | (int'(h[12:11]) << 4)
                  | (int'(h[5]) << 3) | (int'(h[6]) << 2);
               if (offset != 0) result = imm_insn('h13, 0, rs2p, 2, offset);
            end
            // C.LW / C.SW: uimm[5:3] in [12:10], uimm[2|6] in [6:5]
            2, 6: begin
               offset = (int'(h[5]) << 6) | (int'(h[12:10]) << 3) | (int'(h[6]) << 2);
               if (h[15:13] == 2) result = imm_insn(3, 2, rs2p, rs1p, offset);
               else result = store_insn(rs1p, rs2p, offset);
            end
            // Zcb byte and halfword memory encodings.
            4: case (h[12:10])
               0: result = imm_insn(3, 4, rs2p, rs1p, int'({h[5], h[6]}));
               1: result = imm_insn(3, h[6] ? 3'd1 : 3'd5, rs2p, rs1p, int'(h[5]) * 2);
               2: result = store_insn(rs1p, rs2p, int'({h[5], h[6]}), 0);
               3: if (!h[6]) result = store_insn(rs1p, rs2p, int'(h[5]) * 2, 1);
               default: ;
            endcase
            default: begin end
         endcase
         1: case (h[15:13])
            0: result = rd == 0 ? 32'h13 : imm_insn('h13, 0, rd, rd, imm);
            // C.JAL / C.J: offset[11|4|9:8|10|6|7|3:1|5] re-encoded as a JAL to x1 / x0
            1, 5: begin
               offset =
                    (int'(h[12]) << 11) | (int'(h[8]) << 10) | (int'(h[10:9]) << 8)
                  | (int'(h[6]) << 7) | (int'(h[7]) << 6) | (int'(h[2]) << 5)
                  | (int'(h[11]) << 4) | (int'(h[5:3]) << 1);
               if (h[12]) offset -= 4096;
               result =
                  {offset[20], offset[10:1], offset[11], offset[19:12],
                   h[15:13] == 1 ? 5'd1 : 5'd0, 7'h6f};
            end
            2: result = rd == 0 ? 32'h13 : imm_insn('h13, 0, rd, 0, imm);
            // C.ADDI16SP (rd = x2, nzimm[9|4|6|8:7|5]) or C.LUI; zero immediates are reserved.
            3: if (imm != 0) begin
               if (rd == 2) begin
                  offset =
                       (int'(h[12]) << 9) | (int'(h[4:3]) << 7)
                     | (int'(h[5]) << 6) | (int'(h[2]) << 5) | (int'(h[6]) << 4);
                  if (h[12]) offset -= 1024;
                  result = imm_insn('h13, 0, 2, 2, offset);
               end else begin
                  offset = imm << 12;
                  result = {offset[31:12], rd, 7'h37};
               end
            end
            // C.SRLI, C.SRAI, C.ANDI, then C.SUB/XOR/OR/AND; shifts with shamt[5] are RV64-only.
            4: case (h[11:10])
               0: if (!h[12]) result = imm_insn('h13, 5, rs1p, rs1p, h[6:2]);
               1: if (!h[12]) result = imm_insn('h13, 5, rs1p, rs1p, 'h400 | h[6:2]);
               2: result = imm_insn('h13, 7, rs1p, rs1p, imm);
               3: if (!h[12]) case (h[6:5])
                  0: result = reg_insn('h20, 0, rs1p, rs1p, rs2p);
                  1: result = reg_insn(0, 4, rs1p, rs1p, rs2p);
                  2: result = reg_insn(0, 6, rs1p, rs1p, rs2p);
                  3: result = reg_insn(0, 7, rs1p, rs1p, rs2p);
               endcase else case (h[6:5])
                  2: result = reg_insn(1, 0, rs1p, rs1p, rs2p);
                  3: case (h[4:2])
                     0: result = imm_insn('h13, 7, rs1p, rs1p, 255);
                     1: result = imm_insn('h13, 1, rs1p, rs1p, 'h604);
                     2: result = reg_insn(4, 4, rs1p, rs1p, 0);
                     3: result = imm_insn('h13, 1, rs1p, rs1p, 'h605);
                     5: result = imm_insn('h13, 4, rs1p, rs1p, -1);
                     default: ;
                  endcase
                  default: ;
               endcase
            endcase
            // C.BEQZ / C.BNEZ: offset[8|4:3] in [12:10], offset[7:6|2:1|5] in [6:2]
            6, 7: begin
               offset =
                    (int'(h[12]) << 8) | (int'(h[6:5]) << 6) | (int'(h[2]) << 5)
                  | (int'(h[11:10]) << 3) | (int'(h[4:3]) << 1);
               if (h[12]) offset -= 512;
               result =
                  {offset[12], offset[10:5], 5'b0, rs1p,
                   h[15:13] == 6 ? 3'b000 : 3'b001, offset[4:1], offset[11], 7'h63};
            end
         endcase
         2: case (h[15:13])
            0: if (!h[12]) result = rd == 0 ? 32'h13 : imm_insn('h13, 1, rd, rd, h[6:2]);
            // C.LWSP (rd != x0): uimm[5] in [12], uimm[4:2|7:6] in [6:2]
            2: if (rd != 0) begin
               offset = (int'(h[3:2]) << 6) | (int'(h[12]) << 5) | (int'(h[6:4]) << 2);
               result = imm_insn(3, 2, rd, 2, offset);
            end
            // C.JR/C.JALR, C.EBREAK, C.MV/C.ADD; h[12] selects the second form of each.
            4: begin
               if (h[6:2] == 0) begin
                  if (rd != 0) result = imm_insn('h67, 0, h[12] ? 1 : 0, rd, 0);
                  else if (h[12]) result = 32'h00100073;
               end else if (rd == 0) result = 32'h13;
               else result = reg_insn(0, 0, rd, h[12] ? rd : 5'd0, h[6:2]);
            end
            // C.SWSP: uimm[5:2|7:6] in [12:7]
            6: begin
               offset = (int'(h[8:7]) << 6) | (int'(h[12:9]) << 2);
               result = store_insn(2, h[6:2], offset);
            end
            default: begin end
         endcase
         default: begin end
      endcase
      return result;
   endfunction

   // Exhaustive compressed decode comparison
   initial begin
      compressed = '0;
      expanded = '0;
      @(posedge clock);
      #1 reset = 0;
      for (int code = 0; code < 65536; code++) begin
         if ((code & 3) == 3) continue;
         // The 16'habcd upper halfword must not affect compressed decoding.
         @(negedge clock);
         compressed.addr = 'h100;
         compressed.data = {16'habcd, code[15:0]};
         expanded.addr = 'h100;
         expanded.data = expand(code[15:0]);
         @(posedge clock);
         #1;
         if (!actual_valid || !reference_valid || actual.data != code
            || actual.addr_next != 'h102 || !$onehot(actual.op)
            || actual.op !== reference_idu.op || actual.bit_op !== reference_idu.bit_op)
            $fatal(1, "compressed decode %h expands to %h: actual=%h expected=%h",
                   code[15:0], expanded.data, actual.op, reference_idu.op);
         // The 32-bit SRAI immediate carries funct7 bit 0x400; only the shamt must match.
         if (!actual.op.ILLEGAL
            && {actual.rd, actual.rs1, actual.rs2, actual.immed,
               actual.rd_used, actual.rs1_used, actual.rs2_used}
               !== {reference_idu.rd, reference_idu.rs1, reference_idu.rs2,
               reference_idu.immed & (reference_idu.op.SRAI ? 32'd31 : 32'hffffffff),
              reference_idu.rd_used, reference_idu.rs1_used, reference_idu.rs2_used})
            $fatal(1, "compressed operands %h expand=%h actual rd/rs1/rs2/imm=%d/%d/%d/%h expected=%d/%d/%d/%h",
                   code[15:0], expanded.data, actual.rd, actual.rs1, actual.rs2, actual.immed,
                   reference_idu.rd, reference_idu.rs1, reference_idu.rs2, reference_idu.immed);
         checked++;
      end
      $display("riscv_idu_tb passed (%0d compressed encodings)", checked);
      $finish;
   end
endmodule
