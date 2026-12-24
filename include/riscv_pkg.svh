// Shared core operation, pipeline, CSR, and RVFI types.
package riscv_pkg;

   // RVFI channels exposed by riscv_top; only channel 0 is driven (one retirement
   // per cycle at most).
   parameter REGISTER_PORTS = 3;
   parameter logic [31:0] RESET_PC = 32'h200;

   typedef riscv_csr_pkg::csr_regs_t csr_t;

   // Synchronous exception or interrupt: pc goes to mepc, value to mtval.
   typedef struct packed {
      logic valid;
      logic [31:0] pc;
      logic [31:0] cause;
      logic [31:0] value;
   } trap_t;

   typedef struct packed {
      logic ADD;
      logic ADDI;
      logic AMOADD_W;
      logic AMOAND_W;
      logic AMOMAX_W;
      logic AMOMAXU_W;
      logic AMOMIN_W;
      logic AMOMINU_W;
      logic AMOOR_W;
      logic AMOSWAP_W;
      logic AMOXOR_W;
      logic AND;
      logic ANDI;
      logic AUIPC;
      logic BEQ;
      logic BGE;
      logic BGEU;
      logic BLT;
      logic BLTU;
      logic BNE;
      logic CSRRC;
      logic CSRRCI;
      logic CSRRS;
      logic CSRRSI;
      logic CSRRW;
      logic CSRRWI;
      logic DIV;
      logic DIVU;
      logic EBREAK;
      logic ECALL;
      logic FENCE;
      logic FENCE_I;
      logic JAL;
      logic JALR;
      logic LB;
      logic LBU;
      logic LH;
      logic LHU;
      logic LR_W;
      logic LUI;
      logic LW;
      logic MRET;
      logic MUL;
      logic MULH;
      logic MULHSU;
      logic MULHU;
      logic OR;
      logic ORI;
      logic REM;
      logic REMU;
      logic SB;
      logic SC_W;
      logic SH;
      logic SLL;
      logic SLLI;
      logic SLT;
      logic SLTI;
      logic SLTIU;
      logic SLTU;
      logic SRA;
      logic SRAI;
      logic SRL;
      logic SRLI;
      logic SUB;
      logic SW;
      logic WFI;
      logic XOR;
      logic XORI;
      logic ILLEGAL;
   } op;

   // Fetched instruction; fault marks a bus error at fault_addr (data is then zero).
   typedef struct packed {
      logic [31:0] addr;
      logic [31:0] data;
      logic        fault;
      logic [31:0] fault_addr;
   } ifu_t;

   // Decoded instruction: seq is the retirement order, addr_next the fall-through
   // PC (+2 or +4), and compressed forms are already expanded to RV32I operands.
   typedef struct packed {
      logic [63:0]  seq;
      logic [31:0]  addr;
      logic [31:0]  addr_next;
      logic [31:0]  data;
      riscv_pkg::op op;
      logic         rd_used;
      logic [4:0]   rd;
      logic         rs1_used;
      logic [4:0]   rs1;
      logic         rs2_used;
      logic [4:0]   rs2;
      logic [31:0]  immed;
      logic         fault;
      logic [31:0]  fault_addr;
   } idu_t;

   typedef struct packed {
      logic [63:0] order;
      logic [31:0] insn;
      logic trap;
      logic halt;
      logic intr;
      logic [1:0] mode;
      logic [4:0] rs1_addr;
      logic [4:0] rs2_addr;
      logic [31:0] rs1_rdata;
      logic [31:0] rs2_rdata;
      logic [4:0] rd_addr;
      logic [31:0] rd_wdata;
      logic [31:0] pc_rdata;
      logic [31:0] pc_wdata;
      logic [31:0] mem_addr;
      logic [3:0] mem_rmask;
      logic [3:0] mem_wmask;
      logic [31:0] mem_rdata;
      logic [31:0] mem_wdata;
      logic mem_extamo;
   } rvfi_t;

endpackage : riscv_pkg
