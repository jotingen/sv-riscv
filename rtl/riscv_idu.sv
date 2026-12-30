// Decode instructions and register them with ready/valid flow control.
module riscv_idu #(
   parameter int QUEUE_DEPTH = 1,
   parameter bit FPU = 0
) (
   input logic clock,
   input logic reset,
   input logic idu_ready,
   output logic ifu_ready,
   input logic flush,
   input logic [63:0] flush_seq,
   input logic ifu_vld,
   input riscv_pkg::ifu_t ifu,
   output logic idu_vld,
   output riscv_pkg::idu_t idu
);
   logic [63:0] seq;
   riscv_pkg::idu_t idu_next;
   typedef logic [(QUEUE_DEPTH > 1 ? $clog2(QUEUE_DEPTH) : 1)-1:0] index_t;
   typedef logic [$clog2(QUEUE_DEPTH+1)-1:0] count_t;
   // Registers avoid the block-RAM read and write-through bypass on the
   // dispatch and fetch-backpressure paths.
   (* ramstyle = "logic" *) riscv_pkg::idu_t queue[QUEUE_DEPTH];
   index_t head, tail;
   count_t count;
   logic push, pop;
   riscv_pkg::fp_dec_t fp_dec;
   assign fp_dec = FPU ? riscv_pkg::decode_fp(ifu.data) : '0;

   logic dcd_SH1ADD, dcd_SH2ADD, dcd_SH3ADD;
   logic dcd_ANDN, dcd_ORN, dcd_XNOR, dcd_CLZ, dcd_CTZ, dcd_CPOP;
   logic dcd_MIN, dcd_MINU, dcd_MAX, dcd_MAXU, dcd_SEXT_B, dcd_SEXT_H, dcd_ZEXT_H;
   logic dcd_ROL, dcd_ROR, dcd_RORI, dcd_ORC_B, dcd_REV8;
   logic dcd_BCLR, dcd_BCLRI, dcd_BEXT, dcd_BEXTI, dcd_BINV, dcd_BINVI, dcd_BSET, dcd_BSETI;
   logic dcd_CZERO_EQZ, dcd_CZERO_NEZ;
   logic dcd_C_LBU, dcd_C_LH, dcd_C_LHU, dcd_C_SB, dcd_C_SH, dcd_C_MUL, dcd_C_NOT;
   logic dcd_C_SEXT_B, dcd_C_SEXT_H, dcd_C_ZEXT_B, dcd_C_ZEXT_H, pause_hint;
   logic dcd_CBO_ZERO, dcd_CBO_CLEAN, dcd_CBO_FLUSH, dcd_CBO_INVAL;

   logic        dcd_ADD;
   logic        dcd_ADDI;
   logic        dcd_AND;
   logic        dcd_ANDI;
   logic        dcd_AUIPC;
   logic        dcd_BEQ;
   logic        dcd_BGE;
   logic        dcd_BGEU;
   logic        dcd_BLT;
   logic        dcd_BLTU;
   logic        dcd_BNE;
   logic        dcd_C_ADD;
   logic        dcd_C_ADDI;
   logic        dcd_C_ADDI16SP;
   logic        dcd_C_ADDI4SPN;
   logic        dcd_C_AND;
   logic        dcd_C_ANDI;
   logic        dcd_C_BEQZ;
   logic        dcd_C_BNEZ;
   logic        dcd_C_EBREAK;
   logic        dcd_C_J;
   logic        dcd_C_JAL;
   logic        dcd_C_JALR;
   logic        dcd_C_JR;
   logic        dcd_C_LI;
   logic        dcd_C_LUI;
   logic        dcd_C_LW;
   logic        dcd_C_LWSP;
   logic        dcd_C_MV;
   logic        dcd_C_NOP;
   logic        dcd_C_OR;
   logic        dcd_C_SLLI;
   logic        dcd_C_SRAI;
   logic        dcd_C_SRLI;
   logic        dcd_C_SUB;
   logic        dcd_C_SW;
   logic        dcd_C_SWSP;
   logic        dcd_C_XOR;
   logic        dcd_DIV;
   logic        dcd_DIVU;
   logic        dcd_EBREAK;
   logic        dcd_ECALL;
   logic        dcd_FENCE;
   logic        dcd_JAL;
   logic        dcd_JALR;
   logic        dcd_LB;
   logic        dcd_LBU;
   logic        dcd_LH;
   logic        dcd_LHU;
   logic        dcd_LUI;
   logic        dcd_LW;
   logic        dcd_MRET;
   logic        dcd_MUL;
   logic        dcd_MULH;
   logic        dcd_MULHSU;
   logic        dcd_MULHU;
   logic        dcd_OR;
   logic        dcd_ORI;
   logic        dcd_REM;
   logic        dcd_REMU;
   logic        dcd_SB;
   logic        dcd_SH;
   logic        dcd_SLL;
   logic        dcd_SLLI;
   logic        dcd_SLT;
   logic        dcd_SLTI;
   logic        dcd_SLTIU;
   logic        dcd_SLTU;
   logic        dcd_SRA;
   logic        dcd_SRAI;
   logic        dcd_SRL;
   logic        dcd_SRLI;
   logic        dcd_SUB;
   logic        dcd_SW;
   logic        dcd_XOR;
   logic        dcd_XORI;
   logic        dcd_AMOADD_W;
   logic        dcd_AMOAND_W;
   logic        dcd_AMOMAX_W;
   logic        dcd_AMOMAXU_W;
   logic        dcd_AMOMIN_W;
   logic        dcd_AMOMINU_W;
   logic        dcd_AMOOR_W;
   logic        dcd_AMOSWAP_W;
   logic        dcd_AMOXOR_W;
   logic        dcd_CSRRC;
   logic        dcd_CSRRCI;
   logic        dcd_CSRRS;
   logic        dcd_CSRRSI;
   logic        dcd_CSRRW;
   logic        dcd_CSRRWI;
   logic        dcd_FENCE_I;
   logic        dcd_LR_W;
   logic        dcd_SC_W;
   logic        dcd_SFENCE_VMA;
   logic        dcd_SRET;
   logic        dcd_WFI;
   logic        dcd_defined;
   logic        dcd_compressed;
   logic        dcd_bimm12hi;
   logic        dcd_bimm12lo;
   logic        dcd_c_bimm9hi;
   logic        dcd_c_bimm9lo;
   logic        dcd_c_imm12;
   logic        dcd_c_imm6hi;
   logic        dcd_c_imm6lo;
   logic        dcd_c_nzimm10hi;
   logic        dcd_c_nzimm10lo;
   logic        dcd_c_nzimm18hi;
   logic        dcd_c_nzimm18lo;
   logic        dcd_c_nzimm6hi;
   logic        dcd_c_nzimm6lo;
   logic        dcd_c_nzuimm10;
   logic        dcd_c_rs2;
   logic        dcd_c_uimm7hi;
   logic        dcd_c_uimm7lo;
   logic        dcd_c_uimm8sp_s;
   logic        dcd_c_uimm8sphi;
   logic        dcd_c_uimm8splo;
   logic        dcd_fm;
   logic        dcd_imm12;
   logic        dcd_imm12hi;
   logic        dcd_imm12lo;
   logic        dcd_imm20;
   logic        dcd_jimm20;
   logic        dcd_pred;
   logic        dcd_rd;
   logic        dcd_rd_p;
   logic        dcd_rd_rs1;
   logic        dcd_rd_rs1_p;
   logic        dcd_rs1;
   logic        dcd_rs1_p;
   logic        dcd_rs2;
   logic        dcd_rs2_p;
   logic        dcd_shamtd;
   logic        dcd_succ;

   logic [31:0] immed_i;
   logic [31:0] immed_s;
   logic [31:0] immed_b;
   logic [31:0] immed_u;
   logic [31:0] immed_j;
   logic [31:0] shamt;
   logic        amo;

   // ---------------------
   // Opcode and field decode
   // ---------------------
   riscv_decode decode (
      .CBO_ZERO(dcd_CBO_ZERO), .CBO_CLEAN(dcd_CBO_CLEAN),
      .CBO_FLUSH(dcd_CBO_FLUSH), .CBO_INVAL(dcd_CBO_INVAL),
      .SH1ADD(dcd_SH1ADD), .SH2ADD(dcd_SH2ADD), .SH3ADD(dcd_SH3ADD),
      .ANDN(dcd_ANDN), .ORN(dcd_ORN), .XNOR(dcd_XNOR),
      .CLZ(dcd_CLZ), .CTZ(dcd_CTZ), .CPOP(dcd_CPOP),
      .MIN(dcd_MIN), .MINU(dcd_MINU), .MAX(dcd_MAX), .MAXU(dcd_MAXU),
      .SEXT_B(dcd_SEXT_B), .SEXT_H(dcd_SEXT_H), .ZEXT_H(dcd_ZEXT_H),
      .ROL(dcd_ROL), .ROR(dcd_ROR), .RORI(dcd_RORI), .ORC_B(dcd_ORC_B), .REV8(dcd_REV8),
      .BCLR(dcd_BCLR), .BCLRI(dcd_BCLRI), .BEXT(dcd_BEXT), .BEXTI(dcd_BEXTI),
      .BINV(dcd_BINV), .BINVI(dcd_BINVI), .BSET(dcd_BSET), .BSETI(dcd_BSETI),
      .CZERO_EQZ(dcd_CZERO_EQZ), .CZERO_NEZ(dcd_CZERO_NEZ),
      .C_LBU(dcd_C_LBU), .C_LH(dcd_C_LH), .C_LHU(dcd_C_LHU),
      .C_SB(dcd_C_SB), .C_SH(dcd_C_SH), .C_MUL(dcd_C_MUL), .C_NOT(dcd_C_NOT),
      .C_SEXT_B(dcd_C_SEXT_B), .C_SEXT_H(dcd_C_SEXT_H),
      .C_ZEXT_B(dcd_C_ZEXT_B), .C_ZEXT_H(dcd_C_ZEXT_H),
      .c_uimm1(), .c_uimm2(),
      .data       (ifu.data),
      .ADD        (dcd_ADD),
      .ADDI       (dcd_ADDI),
      .AND        (dcd_AND),
      .ANDI       (dcd_ANDI),
      .AUIPC      (dcd_AUIPC),
      .BEQ        (dcd_BEQ),
      .BGE        (dcd_BGE),
      .BGEU       (dcd_BGEU),
      .BLT        (dcd_BLT),
      .BLTU       (dcd_BLTU),
      .BNE        (dcd_BNE),
      .C_ADD      (dcd_C_ADD),
      .C_ADDI     (dcd_C_ADDI),
      .C_ADDI16SP (dcd_C_ADDI16SP),
      .C_ADDI4SPN (dcd_C_ADDI4SPN),
      .C_AND      (dcd_C_AND),
      .C_ANDI     (dcd_C_ANDI),
      .C_BEQZ     (dcd_C_BEQZ),
      .C_BNEZ     (dcd_C_BNEZ),
      .C_EBREAK   (dcd_C_EBREAK),
      .C_J        (dcd_C_J),
      .C_JAL      (dcd_C_JAL),
      .C_JALR     (dcd_C_JALR),
      .C_JR       (dcd_C_JR),
      .C_LI       (dcd_C_LI),
      .C_LUI      (dcd_C_LUI),
      .C_LW       (dcd_C_LW),
      .C_LWSP     (dcd_C_LWSP),
      .C_MV       (dcd_C_MV),
      .C_NOP      (dcd_C_NOP),
      .C_OR       (dcd_C_OR),
      .C_SLLI     (dcd_C_SLLI),
      .C_SRAI     (dcd_C_SRAI),
      .C_SRLI     (dcd_C_SRLI),
      .C_SUB      (dcd_C_SUB),
      .C_SW       (dcd_C_SW),
      .C_SWSP     (dcd_C_SWSP),
      .C_XOR      (dcd_C_XOR),
      .DIV        (dcd_DIV),
      .DIVU       (dcd_DIVU),
      .EBREAK     (dcd_EBREAK),
      .ECALL      (dcd_ECALL),
      .FENCE      (dcd_FENCE),
      .JAL        (dcd_JAL),
      .JALR       (dcd_JALR),
      .LB         (dcd_LB),
      .LBU        (dcd_LBU),
      .LH         (dcd_LH),
      .LHU        (dcd_LHU),
      .LUI        (dcd_LUI),
      .LW         (dcd_LW),
      .MRET       (dcd_MRET),
      .MUL        (dcd_MUL),
      .MULH       (dcd_MULH),
      .MULHSU     (dcd_MULHSU),
      .MULHU      (dcd_MULHU),
      .OR         (dcd_OR),
      .ORI        (dcd_ORI),
      .REM        (dcd_REM),
      .REMU       (dcd_REMU),
      .SB         (dcd_SB),
      .SH         (dcd_SH),
      .SLL        (dcd_SLL),
      .SLLI       (dcd_SLLI),
      .SLT        (dcd_SLT),
      .SLTI       (dcd_SLTI),
      .SLTIU      (dcd_SLTIU),
      .SLTU       (dcd_SLTU),
      .SRA        (dcd_SRA),
      .SRAI       (dcd_SRAI),
      .SRL        (dcd_SRL),
      .SRLI       (dcd_SRLI),
      .SUB        (dcd_SUB),
      .SW         (dcd_SW),
      .XOR        (dcd_XOR),
      .XORI       (dcd_XORI),
      .AMOADD_W   (dcd_AMOADD_W),
      .AMOAND_W   (dcd_AMOAND_W),
      .AMOMAX_W   (dcd_AMOMAX_W),
      .AMOMAXU_W  (dcd_AMOMAXU_W),
      .AMOMIN_W   (dcd_AMOMIN_W),
      .AMOMINU_W  (dcd_AMOMINU_W),
      .AMOOR_W    (dcd_AMOOR_W),
      .AMOSWAP_W  (dcd_AMOSWAP_W),
      .AMOXOR_W   (dcd_AMOXOR_W),
      .CSRRC      (dcd_CSRRC),
      .CSRRCI     (dcd_CSRRCI),
      .CSRRS      (dcd_CSRRS),
      .CSRRSI     (dcd_CSRRSI),
      .CSRRW      (dcd_CSRRW),
      .CSRRWI     (dcd_CSRRWI),
      .FENCE_I    (dcd_FENCE_I),
      .LR_W       (dcd_LR_W),
      .SC_W       (dcd_SC_W),
      .SFENCE_VMA (dcd_SFENCE_VMA),
      .SRET       (dcd_SRET),
      .WFI        (dcd_WFI),
      .defined    (dcd_defined),
      .compressed (dcd_compressed),
      .bimm12hi   (dcd_bimm12hi),
      .bimm12lo   (dcd_bimm12lo),
      .c_bimm9hi  (dcd_c_bimm9hi),
      .c_bimm9lo  (dcd_c_bimm9lo),
      .c_imm12    (dcd_c_imm12),
      .c_imm6hi   (dcd_c_imm6hi),
      .c_imm6lo   (dcd_c_imm6lo),
      .c_nzimm10hi(dcd_c_nzimm10hi),
      .c_nzimm10lo(dcd_c_nzimm10lo),
      .c_nzimm18hi(dcd_c_nzimm18hi),
      .c_nzimm18lo(dcd_c_nzimm18lo),
      .c_nzimm6hi (dcd_c_nzimm6hi),
      .c_nzimm6lo (dcd_c_nzimm6lo),
      .c_nzuimm10 (dcd_c_nzuimm10),
      .c_nzuimm6hi(),
      .c_nzuimm6lo(),
      .c_rs2      (dcd_c_rs2),
      .c_uimm7hi  (dcd_c_uimm7hi),
      .c_uimm7lo  (dcd_c_uimm7lo),
      .c_uimm8sp_s(dcd_c_uimm8sp_s),
      .c_uimm8sphi(dcd_c_uimm8sphi),
      .c_uimm8splo(dcd_c_uimm8splo),
      .aq         (),
      .csr        (),
      .fm         (dcd_fm),
      .imm12      (dcd_imm12),
      .imm12hi    (dcd_imm12hi),
      .imm12lo    (dcd_imm12lo),
      .imm20      (dcd_imm20),
      .jimm20     (dcd_jimm20),
      .pred       (dcd_pred),
      .rd         (dcd_rd),
      .rd_p       (dcd_rd_p),
      .rd_rs1     (dcd_rd_rs1),
      .rd_rs1_p   (dcd_rd_rs1_p),
      .rl         (),
      .rs1        (dcd_rs1),
      .rs1_p      (dcd_rs1_p),
      .rs2        (dcd_rs2),
      .rs2_p      (dcd_rs2_p),
      .shamtd     (dcd_shamtd),
      .succ       (dcd_succ),
      .zimm       ()
   );

   // PAUSE is a FENCE hint with an empty successor set; no delay is required.
   assign pause_hint = ifu.data == 32'h0100000f;

   // Operand and immediate expansion
   always_comb begin
      idu_next = '0;
      idu_next.seq = seq;

      idu_next.addr = ifu.addr;

      idu_next.addr_next = ifu.addr + 'd4;
      if (ifu.data[1:0] != 2'b11) begin
         idu_next.addr_next = ifu.addr + 'd2;
      end

      idu_next.data = ifu.data;
      idu_next.br = ifu.br;

      // Map compressed forms and PAUSE onto their execution operations.
      idu_next.op.ADD = dcd_ADD | dcd_C_ADD | dcd_C_MV;
      idu_next.op.ADDI =
           dcd_ADDI | dcd_C_ADDI | dcd_C_ADDI16SP | dcd_C_ADDI4SPN
         | dcd_C_LI | dcd_C_NOP | pause_hint;
      idu_next.op.AND = dcd_AND | dcd_C_AND;
      idu_next.op.ANDI = dcd_ANDI | dcd_C_ANDI | dcd_C_ZEXT_B;
      idu_next.op.AUIPC = dcd_AUIPC;
      idu_next.op.BEQ = dcd_BEQ | dcd_C_BEQZ;
      idu_next.op.BGE = dcd_BGE;
      idu_next.op.BGEU = dcd_BGEU;
      idu_next.op.BLT = dcd_BLT;
      idu_next.op.BLTU = dcd_BLTU;
      idu_next.op.BNE = dcd_BNE | dcd_C_BNEZ;
      idu_next.op.DIV = dcd_DIV;
      idu_next.op.DIVU = dcd_DIVU;
      idu_next.op.EBREAK = dcd_EBREAK | dcd_C_EBREAK;
      idu_next.op.ECALL = dcd_ECALL;
      idu_next.op.FENCE = dcd_FENCE & ~pause_hint;
      idu_next.op.JAL = dcd_JAL | dcd_C_J | dcd_C_JAL;
      idu_next.op.JALR = dcd_JALR | dcd_C_JALR | dcd_C_JR;
      idu_next.op.LB = dcd_LB;
      idu_next.op.LBU = dcd_LBU | dcd_C_LBU;
      idu_next.op.LH = dcd_LH | dcd_C_LH;
      idu_next.op.LHU = dcd_LHU | dcd_C_LHU;
      idu_next.op.LUI = dcd_LUI | dcd_C_LUI;
      idu_next.op.LW = dcd_LW | dcd_C_LW | dcd_C_LWSP;
      idu_next.op.MRET = dcd_MRET;
      idu_next.op.MUL = dcd_MUL | dcd_C_MUL;
      idu_next.op.MULH = dcd_MULH;
      idu_next.op.MULHSU = dcd_MULHSU;
      idu_next.op.MULHU = dcd_MULHU;
      idu_next.op.OR = dcd_OR | dcd_C_OR;
      idu_next.op.ORI = dcd_ORI;
      idu_next.op.REM = dcd_REM;
      idu_next.op.REMU = dcd_REMU;
      idu_next.op.SB = dcd_SB | dcd_C_SB;
      idu_next.op.SH = dcd_SH | dcd_C_SH;
      idu_next.op.SLL = dcd_SLL;
      idu_next.op.SLLI = dcd_SLLI | dcd_C_SLLI;
      idu_next.op.SLT = dcd_SLT;
      idu_next.op.SLTI = dcd_SLTI;
      idu_next.op.SLTIU = dcd_SLTIU;
      idu_next.op.SLTU = dcd_SLTU;
      idu_next.op.SRA = dcd_SRA;
      idu_next.op.SRAI = dcd_SRAI | dcd_C_SRAI;
      idu_next.op.SRL = dcd_SRL;
      idu_next.op.SRLI = dcd_SRLI | dcd_C_SRLI;
      idu_next.op.SUB = dcd_SUB | dcd_C_SUB;
      idu_next.op.SW = dcd_SW | dcd_C_SW | dcd_C_SWSP;
      idu_next.op.XOR = dcd_XOR | dcd_C_XOR;
      idu_next.op.XORI = dcd_XORI | dcd_C_NOT;

      idu_next.op.AMOADD_W = dcd_AMOADD_W;
      idu_next.op.AMOAND_W = dcd_AMOAND_W;
      idu_next.op.AMOMAX_W = dcd_AMOMAX_W;
      idu_next.op.AMOMAXU_W = dcd_AMOMAXU_W;
      idu_next.op.AMOMIN_W = dcd_AMOMIN_W;
      idu_next.op.AMOMINU_W = dcd_AMOMINU_W;
      idu_next.op.AMOOR_W = dcd_AMOOR_W;
      idu_next.op.AMOSWAP_W = dcd_AMOSWAP_W;
      idu_next.op.AMOXOR_W = dcd_AMOXOR_W;
      idu_next.op.CSRRC = dcd_CSRRC;
      idu_next.op.CSRRCI = dcd_CSRRCI;
      idu_next.op.CSRRS = dcd_CSRRS;
      idu_next.op.CSRRSI = dcd_CSRRSI;
      idu_next.op.CSRRW = dcd_CSRRW;
      idu_next.op.CSRRWI = dcd_CSRRWI;
      idu_next.op.FENCE_I = dcd_FENCE_I;
      idu_next.op.LR_W = dcd_LR_W;
      idu_next.op.SC_W = dcd_SC_W;
      idu_next.op.SFENCE_VMA = dcd_SFENCE_VMA;
      idu_next.op.SRET = dcd_SRET;
      idu_next.op.WFI = dcd_WFI;

      case (1'b1)
         dcd_SH1ADD: idu_next.bit_op = riscv_pkg::BIT_SH1ADD;
         dcd_SH2ADD: idu_next.bit_op = riscv_pkg::BIT_SH2ADD;
         dcd_SH3ADD: idu_next.bit_op = riscv_pkg::BIT_SH3ADD;
         dcd_ANDN: idu_next.bit_op = riscv_pkg::BIT_ANDN;
         dcd_ORN: idu_next.bit_op = riscv_pkg::BIT_ORN;
         dcd_XNOR: idu_next.bit_op = riscv_pkg::BIT_XNOR;
         dcd_CLZ: idu_next.bit_op = riscv_pkg::BIT_CLZ;
         dcd_CTZ: idu_next.bit_op = riscv_pkg::BIT_CTZ;
         dcd_CPOP: idu_next.bit_op = riscv_pkg::BIT_CPOP;
         dcd_MIN: idu_next.bit_op = riscv_pkg::BIT_MIN;
         dcd_MINU: idu_next.bit_op = riscv_pkg::BIT_MINU;
         dcd_MAX: idu_next.bit_op = riscv_pkg::BIT_MAX;
         dcd_MAXU: idu_next.bit_op = riscv_pkg::BIT_MAXU;
         dcd_SEXT_B | dcd_C_SEXT_B: idu_next.bit_op = riscv_pkg::BIT_SEXT_B;
         dcd_SEXT_H | dcd_C_SEXT_H: idu_next.bit_op = riscv_pkg::BIT_SEXT_H;
         dcd_ZEXT_H | dcd_C_ZEXT_H: idu_next.bit_op = riscv_pkg::BIT_ZEXT_H;
         dcd_ROL: idu_next.bit_op = riscv_pkg::BIT_ROL;
         dcd_ROR | dcd_RORI: idu_next.bit_op = riscv_pkg::BIT_ROR;
         dcd_ORC_B: idu_next.bit_op = riscv_pkg::BIT_ORC_B;
         dcd_REV8: idu_next.bit_op = riscv_pkg::BIT_REV8;
         dcd_BCLR | dcd_BCLRI: idu_next.bit_op = riscv_pkg::BIT_BCLR;
         dcd_BEXT | dcd_BEXTI: idu_next.bit_op = riscv_pkg::BIT_BEXT;
         dcd_BINV | dcd_BINVI: idu_next.bit_op = riscv_pkg::BIT_BINV;
         dcd_BSET | dcd_BSETI: idu_next.bit_op = riscv_pkg::BIT_BSET;
         dcd_CZERO_EQZ: idu_next.bit_op = riscv_pkg::BIT_CZERO_EQZ;
         dcd_CZERO_NEZ: idu_next.bit_op = riscv_pkg::BIT_CZERO_NEZ;
         default: idu_next.bit_op = riscv_pkg::BIT_NONE;
      endcase
      idu_next.op.BIT_ALU = idu_next.bit_op != riscv_pkg::BIT_NONE;
      idu_next.op.CBO = dcd_CBO_ZERO | dcd_CBO_CLEAN | dcd_CBO_FLUSH | dcd_CBO_INVAL;
      idu_next.op.ILLEGAL = ~dcd_defined;

      //Registers
      idu_next.rd_used = dcd_rd | dcd_rd_p | dcd_rd_rs1 | dcd_rd_rs1_p;
      idu_next.rd[4:0] = '0;
      if (idu_next.rd_used) begin
         idu_next.rd[4:0] = idu_next.data[11:7];
      end
      idu_next.rs1_used = dcd_rs1 | dcd_rs1_p;
      idu_next.rs1[4:0] = idu_next.data[19:15];
      idu_next.rs2_used = dcd_rs2 | dcd_rs2_p;
      idu_next.rs2[4:0] = idu_next.data[24:20];

      //Immediates
      immed_i[31:0] = {{20{idu_next.data[31]}}, idu_next.data[31:20]};
      immed_s[31:0] = {{20{idu_next.data[31]}}, idu_next.data[31:25], idu_next.data[11:7]};
      immed_b[31:0] =
         {
            {19{idu_next.data[31]}},
            idu_next.data[31],
            idu_next.data[7],
            idu_next.data[30:25],
            idu_next.data[11:8],
            1'd0
         };
      immed_u[31:0] = {idu_next.data[31:12], 12'd0};
      immed_j[31:0] =
         {
            {11{idu_next.data[31]}},
            idu_next.data[31],
            idu_next.data[19:12],
            idu_next.data[20],
            idu_next.data[30:21],
            1'd0
         };

      idu_next.immed[31:0] = '0;
      if (dcd_imm12) begin
         idu_next.immed[31:0] = immed_i[31:0];
      end else if (dcd_imm12hi) begin
         idu_next.immed[31:0] = immed_s[31:0];
      end else if (dcd_bimm12hi) begin
         idu_next.immed[31:0] = immed_b[31:0];
      end else if (dcd_imm20) begin
         idu_next.immed[31:0] = immed_u[31:0];
      end else if (dcd_jimm20) begin
         idu_next.immed[31:0] = immed_j[31:0];
      end else if (dcd_shamtd) begin
         idu_next.immed[31:0] = immed_i[31:0];
      end

      // Expand compressed operands: x8-x15 for 3-bit rd'/rs1'/rs2' fields, implicit
      // sp/ra/x0, and the scrambled immediate bit orders of each RV32C format.
      if (ifu.data[1:0] != 2'b11) begin
         idu_next.data[31:16] = '0;
         if (dcd_C_LBU || dcd_C_LH || dcd_C_LHU || dcd_C_SB || dcd_C_SH) begin
            idu_next.rd = {2'b01, idu_next.data[4:2]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.rs2 = {2'b01, idu_next.data[4:2]};
            idu_next.immed = {30'b0, idu_next.data[5], (dcd_C_LBU || dcd_C_SB) && idu_next.data[6]};
         end
         if (  dcd_C_MUL | dcd_C_NOT | dcd_C_SEXT_B | dcd_C_SEXT_H
            | dcd_C_ZEXT_B | dcd_C_ZEXT_H
         ) begin
            idu_next.rd = {2'b01, idu_next.data[9:7]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.rs2 = {2'b01, idu_next.data[4:2]};
            if (dcd_C_ZEXT_B) idu_next.immed = 32'd255;
            if (dcd_C_NOT) idu_next.immed = '1;
         end
         if (dcd_C_ADD) begin
            idu_next.rd = idu_next.data[11:7];
            idu_next.rs1 = idu_next.data[11:7];
            idu_next.rs2 = idu_next.data[6:2];
         end
         if (dcd_C_ADDI) begin
            idu_next.rd = idu_next.data[11:7];
            idu_next.rs1 = idu_next.data[11:7];
            idu_next.rs2 = idu_next.data[6:2];
            idu_next.immed[31:0] = {{27{idu_next.data[12]}}, idu_next.data[6:2]};
         end
         if (dcd_C_ADDI16SP) begin
            idu_next.rd = idu_next.data[11:7];
            idu_next.rs1 = idu_next.data[11:7];
            idu_next.immed[31:0] =
               {
                  {23{idu_next.data[12]}},
                  idu_next.data[4:3],
                  idu_next.data[5],
                  idu_next.data[2],
                  idu_next.data[6],
                  4'd0
               };
         end
         if (dcd_C_ADDI4SPN) begin
            idu_next.rd = {2'b01, idu_next.data[4:2]};
            idu_next.rs1 = 'd2;
            idu_next.immed[31:0] =
               {
                  22'd0,
                  idu_next.data[10:7],
                  idu_next.data[12:11],
                  idu_next.data[5],
                  idu_next.data[6],
                  2'd0
               };
         end
         if (dcd_C_AND) begin
            idu_next.rd = {2'b01, idu_next.data[9:7]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.rs2 = {2'b01, idu_next.data[4:2]};
         end
         if (dcd_C_ANDI) begin
            idu_next.rd = {2'b01, idu_next.data[9:7]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.immed[31:0] = {{27{idu_next.data[12]}}, idu_next.data[6:2]};
         end
         if (dcd_C_BEQZ) begin
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.rs2 = 'd0;
            idu_next.immed[31:0] =
               {
                  {24{idu_next.data[12]}},
                  idu_next.data[6:5],
                  idu_next.data[2],
                  idu_next.data[11:10],
                  idu_next.data[4:3],
                  1'd0
               };
         end
         if (dcd_C_BNEZ) begin
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.rs2 = 'd0;
            idu_next.immed[31:0] =
               {
                  {24{idu_next.data[12]}},
                  idu_next.data[6:5],
                  idu_next.data[2],
                  idu_next.data[11:10],
                  idu_next.data[4:3],
                  1'd0
               };
         end
         if (dcd_C_EBREAK) begin
         end
         if (dcd_C_J) begin
            idu_next.rd = 'd0;
            idu_next.immed[31:0] =
               {
                  {21{idu_next.data[12]}},
                  idu_next.data[8],
                  idu_next.data[10:9],
                  idu_next.data[6],
                  idu_next.data[7],
                  idu_next.data[2],
                  idu_next.data[11],
                  idu_next.data[5:3],
                  1'd0
               };
         end
         if (dcd_C_JAL) begin
            idu_next.rd = 'd1;
            idu_next.immed[31:0] =
               {
                  {21{idu_next.data[12]}},
                  idu_next.data[8],
                  idu_next.data[10:9],
                  idu_next.data[6],
                  idu_next.data[7],
                  idu_next.data[2],
                  idu_next.data[11],
                  idu_next.data[5:3],
                  1'd0
               };
         end
         if (dcd_C_JALR) begin
            idu_next.rd = 'd1;
            idu_next.rs1 = idu_next.data[11:7];
            idu_next.rs2 = idu_next.data[6:2];
            idu_next.immed[31:0] = 'd0;
         end
         if (dcd_C_JR) begin
            idu_next.rd = 'd0;
            idu_next.rs1 = idu_next.data[11:7];
            idu_next.rs2 = idu_next.data[6:2];
            idu_next.immed[31:0] = 'd0;
         end
         if (dcd_C_LI) begin
            idu_next.rd = idu_next.data[11:7];
            idu_next.rs1 = 'd0;
            idu_next.immed[31:0] = {{27{idu_next.data[12]}}, idu_next.data[6:2]};
         end
         if (dcd_C_LUI) begin
            idu_next.rd = idu_next.data[11:7];
            idu_next.immed[31:0] = {{15{idu_next.data[12]}}, idu_next.data[6:2], 12'd0};
         end
         if (dcd_C_LW) begin
            idu_next.rd = {2'b01, idu_next.data[4:2]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.immed[31:0] =
               {
                  25'd0, idu_next.data[5], idu_next.data[12:10], idu_next.data[6], 2'd0
               };
         end
         if (dcd_C_LWSP) begin
            idu_next.rd = idu_next.data[11:7];
            idu_next.rs1 = 'd2;
            idu_next.immed[31:0] =
               {
                  24'd0, idu_next.data[3:2], idu_next.data[12], idu_next.data[6:4], 2'd0
               };
         end
         if (dcd_C_MV) begin
            idu_next.rd = idu_next.data[11:7];
            idu_next.rs1 = '0;
            idu_next.rs2 = idu_next.data[6:2];
         end
         if (dcd_C_NOP) begin
            idu_next.rd = '0;
            idu_next.rs1 = '0;
            idu_next.immed[31:0] = '0;
         end
         if (dcd_C_OR) begin
            idu_next.rd = {2'b01, idu_next.data[9:7]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.rs2 = {2'b01, idu_next.data[4:2]};
         end
         if (dcd_C_SLLI) begin
            idu_next.rd = idu_next.data[11:7];
            idu_next.rs1 = idu_next.data[11:7];
            idu_next.immed[31:0] = {26'd0, idu_next.data[12], idu_next.data[6:2]};
         end
         if (dcd_C_SRLI) begin
            idu_next.rd = {2'b01, idu_next.data[9:7]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.immed[31:0] = {26'd0, idu_next.data[12], idu_next.data[6:2]};
         end
         if (dcd_C_SRAI) begin
            idu_next.rd = {2'b01, idu_next.data[9:7]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.immed[31:0] = {26'd0, idu_next.data[12], idu_next.data[6:2]};
         end
         if (dcd_C_SUB) begin
            idu_next.rd = {2'b01, idu_next.data[9:7]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.rs2 = {2'b01, idu_next.data[4:2]};
         end
         if (dcd_C_SW) begin
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.rs2 = {2'b01, idu_next.data[4:2]};
            idu_next.immed[31:0] =
               {
                  25'd0, idu_next.data[5], idu_next.data[12:10], idu_next.data[6], 2'd0
               };
         end
         if (dcd_C_SWSP) begin
            idu_next.rs1 = 'd2;
            idu_next.rs2 = idu_next.data[6:2];
            idu_next.immed[31:0] = {24'd0, idu_next.data[8:7], idu_next.data[12:9], 2'd0};
         end
         if (dcd_C_XOR) begin
            idu_next.rd = {2'b01, idu_next.data[9:7]};
            idu_next.rs1 = {2'b01, idu_next.data[9:7]};
            idu_next.rs2 = {2'b01, idu_next.data[4:2]};
         end
      end

      // Compressed legality and hints
      // RV32C reserves zero stack-adjust/LUI immediates, but defines no-op hints.
      if (  (dcd_C_ADDI4SPN && ifu.data[12:5] == 0)
         || ((dcd_C_ADDI16SP || dcd_C_LUI) && {ifu.data[12], ifu.data[6:2]} == 0)
      ) begin
         idu_next.op = '0;
         idu_next.op.ILLEGAL = 1'b1;
      end
      // HINTs with rd=x0: C.LI, C.SLLI, and C.MV execute as a canonical NOP.
      if (  (ifu.data[1:0] == 2'b01 && ifu.data[15:13] == 3'b010 && ifu.data[11:7] == 0)
         || (ifu.data[1:0] == 2'b10 && ifu.data[15:12] == 4'b0000 && ifu.data[11:7] == 0)
         || (  ifu.data[1:0] == 2'b10 && ifu.data[15:13] == 3'b100
            && ifu.data[11:7] == 0 && ifu.data[6:2] != 0
            )
      ) begin
         idu_next.op = '0;
         idu_next.op.ADDI = 1'b1;
         idu_next.rd = '0;
         idu_next.rs1 = '0;
         idu_next.immed = '0;
      end

      // Recompute register usage from the final operation so the hazard/RVFI view
      // ignores encoding bits that an operation does not read or write.
      amo =
           idu_next.op.AMOADD_W | idu_next.op.AMOAND_W | idu_next.op.AMOMAX_W
         | idu_next.op.AMOMAXU_W | idu_next.op.AMOMIN_W | idu_next.op.AMOMINU_W
         | idu_next.op.AMOOR_W | idu_next.op.AMOSWAP_W | idu_next.op.AMOXOR_W;
      idu_next.rs2_used =
           idu_next.op.ADD | idu_next.op.SUB | idu_next.op.AND | idu_next.op.OR
         | idu_next.op.XOR | idu_next.op.SLL | idu_next.op.SRL | idu_next.op.SRA
         | idu_next.op.SLT | idu_next.op.SLTU
         | idu_next.op.MUL | idu_next.op.MULH | idu_next.op.MULHSU | idu_next.op.MULHU
         | idu_next.op.DIV | idu_next.op.DIVU | idu_next.op.REM | idu_next.op.REMU
         | idu_next.op.BEQ | idu_next.op.BNE | idu_next.op.BLT | idu_next.op.BLTU
         | idu_next.op.BGE | idu_next.op.BGEU
         | idu_next.op.SB | idu_next.op.SH | idu_next.op.SW
         | idu_next.op.SC_W | amo
         | (idu_next.op.BIT_ALU && dcd_rs2);
      idu_next.rs1_used =
           idu_next.rs2_used
         | idu_next.op.ADDI | idu_next.op.ANDI | idu_next.op.ORI | idu_next.op.XORI
         | idu_next.op.SLLI | idu_next.op.SRLI | idu_next.op.SRAI
         | idu_next.op.SLTI | idu_next.op.SLTIU | idu_next.op.JALR
         | idu_next.op.LB | idu_next.op.LBU | idu_next.op.LH | idu_next.op.LHU | idu_next.op.LW
         | idu_next.op.LR_W | idu_next.op.CSRRW | idu_next.op.CSRRS | idu_next.op.CSRRC
         | idu_next.op.BIT_ALU | idu_next.op.CBO;
      idu_next.rd_used =
          !(  idu_next.op.BEQ | idu_next.op.BNE | idu_next.op.BLT | idu_next.op.BLTU
           | idu_next.op.BGE | idu_next.op.BGEU
           | idu_next.op.SB | idu_next.op.SH | idu_next.op.SW | idu_next.op.CBO
           | idu_next.op.ECALL | idu_next.op.EBREAK | idu_next.op.FENCE | idu_next.op.MRET
           | idu_next.op.SRET | idu_next.op.SFENCE_VMA | idu_next.op.FENCE_I | idu_next.op.WFI
           | idu_next.op.ILLEGAL
          );
      if (FPU && fp_dec.op != riscv_pkg::FP_NONE) begin
         idu_next.op = '0;
         idu_next.op.FP = 1'b1;
         idu_next.rs1_used = fp_dec.int_src;
         idu_next.rs2_used = 1'b0;
         idu_next.rd_used = fp_dec.int_dst;
         idu_next.rs1 = fp_dec.rs1;
         idu_next.rd = fp_dec.rd;
         idu_next.immed = fp_dec.offset;
      end
      // A fetch fault replaces the instruction so the EXU raises a precise trap.
      if (ifu.fault) begin
         idu_next.addr_next = ifu.addr + 'd2;
         idu_next.data = '0;
         idu_next.op = '0;
         idu_next.rd_used = 1'b0;
         idu_next.rs1_used = 1'b0;
         idu_next.rs2_used = 1'b0;
         idu_next.immed = '0;
         idu_next.fault = 1'b1;
         idu_next.fault_page = ifu.fault_page;
         idu_next.fault_error = ifu.fault_error;
         idu_next.fault_addr = ifu.fault_addr;
      end
      if (!idu_next.rs1_used) idu_next.rs1 = '0;
      if (!idu_next.rs2_used) idu_next.rs2 = '0;
      if (!idu_next.rd_used) idu_next.rd = '0;

   end
   // -------------------------
   // Speculative decode queue
   // -------------------------
   // Buffered instructions follow the predicted path; resolution can invalidate
   // the whole younger queue and restore the architectural instruction order.
   assign idu = queue[head];
   assign idu_vld = count != 0;
   // A multi-entry queue reports space from registered state only, keeping
   // dispatch readiness off the fetch path; a single entry still passes through.
   assign ifu_ready =
        (count != count_t'(QUEUE_DEPTH))
      | (  (QUEUE_DEPTH == 1)
         & pop
        );
   assign push = ifu_vld && ifu_ready;
   assign pop = idu_vld && idu_ready;

   always_ff @(posedge clock) begin
      if (reset || flush) begin
         head <= '0;
         tail <= '0;
         count <= '0;
         seq <= reset ? '0 : flush_seq;
      end else begin
         count <= count + count_t'(push) - count_t'(pop);
         if (pop) head <= head == index_t'(QUEUE_DEPTH - 1) ? '0 : head + 1'b1;
         if (push) begin
            tail <= tail == index_t'(QUEUE_DEPTH - 1) ? '0 : tail + 1'b1;
            queue[tail] <= idu_next;
            seq <= seq + 1'b1;
         end
      end
   end
endmodule
