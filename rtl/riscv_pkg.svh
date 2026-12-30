// Shared core operation, pipeline, CSR, and RVFI types.
package riscv_pkg;

   // RVFI channels exposed by riscv_top; only channel 0 is driven (one retirement
   // per cycle at most).
   parameter REGISTER_PORTS = 3;
   parameter logic [31:0] RESET_PC = 32'h200;

   typedef riscv_csr_pkg::csr_regs_t csr_t;

   // Traps and privilege
   // Synchronous exception or interrupt: pc goes to mepc, value to mtval.
   typedef struct packed {
      logic valid;
      logic [31:0] pc;
      logic [31:0] cause;
      logic [31:0] value;
   } trap_t;

   // Exception code for internal hardware errors (privileged spec "Hardware error").
   localparam logic [31:0] CAUSE_HARDWARE_ERROR = 32'd19;
   localparam logic [31:0] CAUSE_FETCH_PAGE_FAULT = 32'd12;
   localparam logic [31:0] CAUSE_LOAD_PAGE_FAULT = 32'd13;
   localparam logic [31:0] CAUSE_STORE_PAGE_FAULT = 32'd15;

   // Privilege levels (mstatus.MPP encoding).
   localparam logic [1:0] PRIV_U = 2'd0;
   localparam logic [1:0] PRIV_S = 2'd1;
   localparam logic [1:0] PRIV_M = 2'd3;

   // A trap taken in S or U mode goes to S mode when M mode delegated its cause.
   function automatic logic trap_to_s(
      input csr_t csr,
      input logic [1:0] priv,
      input logic [31:0] cause
   );
      logic [31:0] deleg;
      deleg = cause[31] ? csr.mideleg : csr.medeleg;
      return priv != PRIV_M && deleg[cause[4:0]];
   endfunction

   // Trap handler address: stvec or mtvec, offset by 4*cause for interrupts in
   // vectored mode.
   function automatic logic [31:0] trap_vector(
      input csr_t csr,
      input logic [1:0] priv,
      input logic [31:0] cause
   );
      logic vector_mode;
      if (trap_to_s(csr, priv, cause)) begin
         trap_vector = {csr.stvec.BASE, 2'b00};
         vector_mode = csr.stvec.MODE == 1;
      end else begin
         trap_vector = {csr.mtvec.BASE, 2'b00};
         vector_mode = csr.mtvec.MODE == 1;
      end
      if (cause[31] && vector_mode) trap_vector = trap_vector + {25'b0, cause[4:0], 2'b00};
   endfunction

   // Address translation
   // Sv32 translation context for one port, sampled at each lookup. translate is
   // set when satp.MODE is Sv32 and the effective privilege is S or U.
   typedef struct packed {
      logic translate;
      logic user;
      logic sum;
      logic mxr;
      logic [21:0] root_ppn;
   } mmu_ctx_t;

   // Page-table walk request from a TLB miss, and the walker's answer: the leaf
   // PTE (megapage for a 4 MiB leaf) or a page/access fault.
   typedef struct packed {
      logic valid;
      logic [31:0] va;
      logic [21:0] root_ppn;
   } walk_req_t;
   typedef struct packed {
      logic valid;
      logic [31:0] pte;
      logic megapage;
      logic page_fault;
      logic access_fault;
   } walk_rsp_t;

   // Sv32 leaf permission check (PTE bits 7:0 = D A G U X W R V), including Svade:
   // A clear, or D clear on a store, faults so software can update the PTE.
   function automatic logic sv32_permitted(
      input logic [7:0] flags,
      input logic user,
      input logic sum,
      input logic mxr,
      input logic fetch,
      input logic store
   );
      logic privilege_ok, access_ok;
      privilege_ok = user ? flags[4] : (!flags[4] || (!fetch && sum));
      access_ok =
           fetch
         ? flags[3]
         : store ? flags[2]
         : (flags[1] || (mxr && flags[3]));
      return privilege_ok && access_ok && flags[6] && !(store && !flags[7]);
   endfunction

   // Bus outcomes and RAS events
   // Wishbone termination outcome reported by riscv_wishbone_driver with each
   // response. detail = {cycles waited in the bus cycle (saturating), Stall, Rty,
   // Err, Ack} sampled at termination.
   localparam logic [2:0] BUS_OK = 3'd0;
   localparam logic [2:0] BUS_ERR = 3'd1;  // Slave Err
   localparam logic [2:0] BUS_RTY = 3'd2;  // Slave Rty (the core does not retry)
   localparam logic [2:0] BUS_TIMEOUT = 3'd3;  // No termination: cycle aborted
   localparam logic [2:0] BUS_MULTI = 3'd4;  // More than one of Ack/Err/Rty
   typedef struct packed {
      logic [2:0] status;
      logic [15:0] detail;
   } bus_error_t;


   // Hardware error event for the RISC-V RERI error record (riscv_reri). sev, c,
   // pri, ec, tt, and ait use the RERI encodings. The record's info register holds
   // {detail, site, unit, pc} and its supplemental info {seq, insn}, so unit/site
   // name the exact RTL detection point. lost marks another same-cycle event that
   // was dropped (logged as a multiple occurrence).
   localparam logic [1:0] RAS_CE = 2'd1;  // Corrected
   localparam logic [1:0] RAS_UED = 2'd2;  // Uncorrected, deferred
   localparam logic [1:0] RAS_UEC = 2'd3;  // Uncorrected, critical
   localparam logic [7:0] RAS_EC_INTERNAL = 8'd17;  // Internal datapath/execution unit
   localparam logic [7:0] RAS_EC_PROTOCOL_IO = 8'd22;  // Bus Err: illegal input/output
   localparam logic [7:0] RAS_EC_PROTOCOL_STATE = 8'd23;  // Illegal/unexpected bus state
   localparam logic [7:0] RAS_EC_PROTOCOL_TIMEOUT = 8'd24;
   localparam logic [7:0] RAS_EC_BUS_RETRY = 8'h80;  // Custom: Wishbone Rty, not retried
   localparam logic [2:0] RAS_TT_UNSPECIFIED = 3'd0;
   localparam logic [2:0] RAS_TT_READ = 3'd4;  // Explicit read, including fetch
   localparam logic [2:0] RAS_TT_WRITE = 3'd5;  // Explicit write
   localparam logic [3:0] RAS_AIT_NONE = 4'd0;
   localparam logic [3:0] RAS_AIT_SPA = 4'd1;  // Physical bus address
   localparam logic [3:0] RAS_AIT_EXPECTED_PC = 4'd4;  // Custom: expected next PC
   localparam logic [3:0] RAS_AIT_EXPECTED_SEQ = 4'd5;  // Custom: expected retirement order

   // Detecting units (info[39:32]) and their detection sites (info[47:40]).
   localparam logic [7:0] RAS_UNIT_IFU_BUS = 8'd1;  // IFU Wishbone driver
   localparam logic [7:0] RAS_UNIT_LSU_BUS = 8'd2;  // LSU Wishbone driver
   localparam logic [7:0] RAS_UNIT_EXU = 8'd3;  // EXU issue and completion checks
   localparam logic [7:0] RAS_UNIT_LSU = 8'd4;  // LSU sequencer
   localparam logic [7:0] RAS_UNIT_PTW_BUS = 8'd5;  // Page-table walker Wishbone driver
   // Bus driver sites 1-4 equal the BUS_* status of the failed termination.
   localparam logic [7:0] RAS_SITE_BUS_SPURIOUS = 8'd5;  // Termination with no cycle
   localparam logic [7:0] RAS_SITE_BUS_STATE = 8'd6;  // Illegal driver FSM state
   localparam logic [7:0] RAS_SITE_BUS_STALLED = 8'd7;  // Termination of a stalled beat
   localparam logic [7:0] RAS_SITE_EXU_DECODE = 8'd1;  // op not one-hot or unsupported
   localparam logic [7:0] RAS_SITE_EXU_PC = 8'd2;  // Issued PC != architectural PC
   localparam logic [7:0] RAS_SITE_EXU_SEQ = 8'd3;  // Issued seq != retirement order
   localparam logic [7:0] RAS_SITE_EXU_LOST = 8'd4;  // LSU and mul/div idle while EXU waits
   localparam logic [7:0] RAS_SITE_LSU_LOST = 8'd1;  // Driver idle while awaiting data

   typedef struct packed {
      logic valid;
      logic lost;
      logic [1:0] sev;
      logic c;
      logic [1:0] pri;
      logic [7:0] ec;
      logic [2:0] tt;
      logic [3:0] ait;
      logic [31:0] addr;
      logic [31:0] pc;
      logic [31:0] insn;
      logic [31:0] seq;
      logic [7:0] unit;
      logic [7:0] site;
      logic [15:0] detail;
   } ras_error_t;

   // RERI event for a failed bus termination. Errors consumed by an instruction
   // are containable UECs (the access-fault trap stops the instruction). Errors on
   // discarded requests were not corrected, but no instruction consumed the failed
   // data, so no immediate action is needed: they are UEDs. CE is reserved for
   // errors the hardware actually corrected, which no current check does.
   function automatic ras_error_t bus_ras(
      input bus_error_t error,
      input logic [7:0] unit,
      input logic consumed,
      input logic write,
      input logic [31:0] addr
   );
      bus_ras = '0;
      bus_ras.valid = error.status != BUS_OK;
      bus_ras.sev = consumed ? RAS_UEC : RAS_UED;
      bus_ras.c = consumed;
      bus_ras.pri = error.status == BUS_TIMEOUT || error.status == BUS_MULTI ? 2'd2 : 2'd1;
      case (error.status)
         BUS_RTY: bus_ras.ec = RAS_EC_BUS_RETRY;
         BUS_TIMEOUT: bus_ras.ec = RAS_EC_PROTOCOL_TIMEOUT;
         BUS_MULTI: bus_ras.ec = RAS_EC_PROTOCOL_STATE;
         default: bus_ras.ec = RAS_EC_PROTOCOL_IO;
      endcase
      bus_ras.tt = write ? RAS_TT_WRITE : RAS_TT_READ;
      bus_ras.ait = RAS_AIT_SPA;
      bus_ras.addr = addr;
      bus_ras.unit = unit;
      bus_ras.site = {5'b0, error.status};
      bus_ras.detail = error.detail;
   endfunction

   // RERI event for a termination of a beat the target had not accepted (still
   // stalled). Requesters complete on the termination without waiting on that
   // cycle's Stall, so the beat was consumed as answered. A consumed one is
   // critical and not containable; a discarded one is deferred.
   function automatic ras_error_t bus_stalled_ras(
      input logic [7:0] unit,
      input logic consumed,
      input logic write,
      input logic [31:0] addr,
      input logic [15:0] detail
   );
      bus_stalled_ras = '0;
      bus_stalled_ras.valid = 1'b1;
      bus_stalled_ras.sev = consumed ? RAS_UEC : RAS_UED;
      bus_stalled_ras.pri = 2'd3;
      bus_stalled_ras.ec = RAS_EC_PROTOCOL_STATE;
      bus_stalled_ras.tt = write ? RAS_TT_WRITE : RAS_TT_READ;
      bus_stalled_ras.ait = RAS_AIT_SPA;
      bus_stalled_ras.addr = addr;
      bus_stalled_ras.unit = unit;
      bus_stalled_ras.site = RAS_SITE_BUS_STALLED;
      bus_stalled_ras.detail = detail;
   endfunction

   // Single RERI event per cycle: keeps the more severe (then higher priority)
   // event, a winning on ties, and marks lost when both were valid.
   function automatic ras_error_t ras_merge(input ras_error_t a, input ras_error_t b);
      if (!a.valid) return b;
      if (!b.valid) return a;
      ras_merge = {b.sev, b.pri} > {a.sev, a.pri} ? b : a;
      ras_merge.lost = 1'b1;
   endfunction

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
      logic BIT_ALU;
      logic CBO;
      logic FP;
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
      logic SFENCE_VMA;
      logic SH;
      logic SLL;
      logic SLLI;
      logic SLT;
      logic SLTI;
      logic SLTIU;
      logic SLTU;
      logic SRA;
      logic SRAI;
      logic SRET;
      logic SRL;
      logic SRLI;
      logic SUB;
      logic SW;
      logic WFI;
      logic XOR;
      logic XORI;
      logic ILLEGAL;
   } op;

   typedef enum logic [4:0] {
      BIT_NONE, BIT_SH1ADD, BIT_SH2ADD, BIT_SH3ADD, BIT_ANDN, BIT_ORN, BIT_XNOR,
      BIT_CLZ, BIT_CTZ, BIT_CPOP, BIT_MIN, BIT_MINU, BIT_MAX, BIT_MAXU,
      BIT_SEXT_B, BIT_SEXT_H, BIT_ZEXT_H, BIT_ROL, BIT_ROR, BIT_ORC_B, BIT_REV8,
      BIT_BCLR, BIT_BEXT, BIT_BINV, BIT_BSET, BIT_CZERO_EQZ, BIT_CZERO_NEZ
   } bit_op_t;

   typedef enum logic [4:0] {
      FP_NONE, FP_LOAD, FP_STORE, FP_ADD, FP_SUB, FP_MUL, FP_FMA, FP_DIV, FP_SQRT,
      FP_SIGN, FP_MINMAX, FP_COMPARE, FP_CLASS, FP_TO_INT, INT_TO_FP,
      FP_TO_FP, FP_MOVE_X, FP_MOVE_F
   } fp_op_t;

   typedef struct packed {
      fp_op_t op;
      logic wide, rounds, int_src, int_dst;
      logic [2:0] mode;
      logic [4:0] rs1, rs2, rs3, rd;
      logic [31:0] offset;
   } fp_dec_t;

   function automatic fp_dec_t decode_fp(input logic [31:0] insn);
      fp_dec_t d;
      d = '0;
      d.rs1 = insn[19:15];
      d.rs2 = insn[24:20];
      d.rs3 = insn[31:27];
      d.rd = insn[11:7];
      d.mode = insn[14:12];
      d.wide = insn[25];
      case (insn[1:0])
         2'b00, 2'b10: begin
            case (insn[15:13])
               3'b001, 3'b011: d.op = FP_LOAD;
               3'b101, 3'b111: d.op = FP_STORE;
               default: d.op = FP_NONE;
            endcase
            d.wide = !insn[14];
            d.rs1 = insn[1] ? 5'd2 : {2'b01, insn[9:7]};
            d.rs2 = insn[1] ? insn[6:2] : {2'b01, insn[4:2]};
            d.rd = insn[1] ? insn[11:7] : {2'b01, insn[4:2]};
            if (!insn[1])
               d.offset =
                    d.wide ? {24'b0, insn[6:5], insn[12:10], 3'b0}
                  : {25'b0, insn[5], insn[12:10], insn[6], 2'b0};
            else if (d.op == FP_LOAD)
               d.offset =
                    d.wide ? {23'b0, insn[4:2], insn[12], insn[6:5], 3'b0}
                  : {24'b0, insn[3:2], insn[12], insn[6:4], 2'b0};
            else
               d.offset =
                    d.wide ? {23'b0, insn[9:7], insn[12:10], 3'b0}
                  : {24'b0, insn[8:7], insn[12:9], 2'b0};
         end
         2'b11: case (insn[6:0])
            7'h07, 7'h27: begin
               if (d.mode == 3'd2 || d.mode == 3'd3)
                  d.op = insn[5] ? FP_STORE : FP_LOAD;
               d.wide = d.mode[0];
               d.offset =
                    insn[5] ? {{20{insn[31]}}, insn[31:25], insn[11:7]}
                  : {{20{insn[31]}}, insn[31:20]};
            end
            7'h43, 7'h47, 7'h4b, 7'h4f: begin
               if (!insn[26]) d.op = FP_FMA;
               d.rounds = 1'b1;
            end
            7'h53: if (!insn[26]) begin
               case (insn[31:27])
                  5'h00: d.op = FP_ADD;
                  5'h01: d.op = FP_SUB;
                  5'h02: d.op = FP_MUL;
                  5'h03: d.op = FP_DIV;
                  5'h04: if (d.mode <= 2) d.op = FP_SIGN;
                  5'h05: if (d.mode <= 1) d.op = FP_MINMAX;
                  5'h08: if (d.rs2 == {4'b0, !d.wide}) d.op = FP_TO_FP;
                  5'h0b: if (d.rs2 == 0) d.op = FP_SQRT;
                  5'h14: if (d.mode <= 2) d.op = FP_COMPARE;
                  5'h18: if (d.rs2 <= 1) d.op = FP_TO_INT;
                  5'h1a: if (d.rs2 <= 1) d.op = INT_TO_FP;
                  5'h1c: if (d.rs2 == 0) begin
                     if (d.mode == 1) d.op = FP_CLASS;
                     if (d.mode == 0 && !d.wide) d.op = FP_MOVE_X;
                  end
                  5'h1e: if (d.rs2 == 0 && d.mode == 0 && !d.wide) d.op = FP_MOVE_F;
                  default: ;
               endcase
               case (d.op)
                  FP_ADD, FP_SUB, FP_MUL, FP_DIV, FP_SQRT, FP_TO_FP, FP_TO_INT, INT_TO_FP:
                     d.rounds = 1'b1;
                  default: ;
               endcase
            end
            default: ;
         endcase
         default: ;
      endcase
      if (d.rounds && (d.mode == 5 || d.mode == 6)) d.op = FP_NONE;
      d.int_src = d.op == FP_LOAD || d.op == FP_STORE || d.op == INT_TO_FP || d.op == FP_MOVE_F;
      d.int_dst = d.op == FP_COMPARE || d.op == FP_CLASS || d.op == FP_TO_INT || d.op == FP_MOVE_X;
      return d;
   endfunction

   // Internal core-to-L1D Wishbone Tgc values, never sent to the uncached bus.
   typedef enum logic [3:0] {
      CBO_NONE, CBO_ZERO, CBO_CLEAN, CBO_FLUSH, CBO_INVAL
   } cbo_cmd_t;

   // Memory operand helpers
   function automatic logic [3:0] mem_byte_select(input logic [1:0] offset, input op ops);
      if (ops.LB || ops.LBU || ops.SB) return 4'b0001 << offset;
      if (ops.LH || ops.LHU || ops.SH) return 4'b0011 << offset;
      return 4'b1111;
   endfunction

   function automatic logic mem_misaligned(input logic [1:0] offset, input op ops);
      if (ops.LB || ops.LBU || ops.SB) return 1'b0;
      if (ops.LH || ops.LHU || ops.SH) return offset[0];
      return offset != 0;
   endfunction

   function automatic logic [31:0] mem_load_value(
      input logic [31:0] word, input logic [1:0] offset, input op ops
   );
      logic [31:0] shifted;
      shifted = word >> (8 * offset);
      if (ops.LB) return {{24{shifted[7]}}, shifted[7:0]};
      if (ops.LBU) return {24'b0, shifted[7:0]};
      if (ops.LH) return {{16{shifted[15]}}, shifted[15:0]};
      if (ops.LHU) return {16'b0, shifted[15:0]};
      return shifted;
   endfunction

   // Prediction and pipeline interfaces
   localparam int BR_HISTORY_BITS = 12;
   typedef struct packed {
      logic taken;
      logic [31:0] target;
      logic [BR_HISTORY_BITS-1:0] history;
   } br_prediction_t;
   typedef struct packed {
      logic conditional, indirect, taken, predicted_taken;
      logic [31:0] pc, target;
      logic [BR_HISTORY_BITS-1:0] history;
   } br_update_t;

   // Fetched instruction; fault marks a fetch fault at fault_addr (data is then
   // zero): an instruction page fault if fault_page, otherwise an access fault with
   // fault_error the failed termination.
   typedef struct packed {
      logic [31:0] addr;
      logic [31:0] data;
      br_prediction_t br;
      logic        fault;
      logic        fault_page;
      bus_error_t  fault_error;
      logic [31:0] fault_addr;
   } ifu_t;

   // Decoded instruction: seq is the retirement order, addr_next the fall-through
   // PC (+2 or +4), and compressed forms are already expanded to base operands.
   typedef struct packed {
      logic [63:0]  seq;
      logic [31:0]  addr;
      logic [31:0]  addr_next;
      logic [31:0]  data;
      br_prediction_t br;
      riscv_pkg::op op;
      bit_op_t bit_op;
      logic         rd_used;
      logic [4:0]   rd;
      logic         rs1_used;
      logic [4:0]   rs1;
      logic         rs2_used;
      logic [4:0]   rs2;
      logic [31:0]  immed;
      logic         fault;
      logic         fault_page;
      bus_error_t   fault_error;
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

   // Per-cycle L1 cache events for performance counters. Lookup results and
   // line-transfer starts pulse once per event; *_busy and stall (a presented
   // request held by Stall) are asserted per cycle. outstanding counts accepted
   // requests not yet answered.
   typedef struct packed {
      logic [1:0] outstanding;
      logic rd_hit;
      logic rd_miss;
      logic wr_hit;
      logic wr_miss;
      logic fill;
      logic victim_wb;
      logic clean_wb;
      logic fill_busy;
      logic victim_busy;
      logic clean_busy;
      logic stall;
   } l1_cache_events_t;

   typedef struct packed {
      l1_cache_events_t d;
      l1_cache_events_t i;
   } l1_events_t;

endpackage : riscv_pkg
