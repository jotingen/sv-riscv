// Reorder-buffer execution with register renaming. Instructions dispatch in order
// into a ROB_DEPTH-entry reorder buffer and execute as soon as their operands are
// ready; the ROB head is the single retirement point for traps, CSR updates, and RVFI.
//  - Every register value lives in a PHYS_REGS-entry physical register file (PRF).
//    A speculative map renames each architectural destination to a free physical
//    register at dispatch; a committed map is updated at retirement, which frees
//    the previous mapping. A flush restores the speculative map from the committed
//    one and the free list from the committed registers. Physical register 0 is x0.
//  - Rename (riscv_exu_rename) maps sources and allocates the destination,
//    issue (riscv_exu_issue) selects ready operations, register read
//    (riscv_exu_read) captures operands, and execute (riscv_exu_execute) runs
//    the functional units. There are ALU_UNITS ALU lanes, each issuing one of
//    the oldest ready ALU operations to its own ALU, plus one ordered lane that
//    issues control, load/store, and mul/div operations in program order to a
//    free unit among LSU_UNITS LSUs and MD_UNITS mul/div units.
//  - Every unit instance completes through its own writeback port carrying the
//    ROB tag and physical destination, so units finish independently.
//  - Each mul/div unit has at most one operation in flight; one memory access is
//    in flight at a time. A memory access waits for older mul/div results, so
//    every memory access is non-speculative.
//  - Branches and jumps that redirect, and every other control operation (CSRs,
//    fences, traps, WFI, xRET), stop dispatch until they retire; non-branch control
//    operations also wait for an empty ROB.
//  - Interrupts and issue-check Hardware Errors drain the ROB and then trap at the
//    architectural PC.
module riscv_exu #(
   parameter int BUS_TIMEOUT = 1024,
   parameter int ROB_DEPTH = 16,
   // At least 32 + ROB_DEPTH, so a full ROB never waits for a free register.
   parameter int PHYS_REGS = 48,
   parameter int IQ_DEPTH = 8,
   // Functional unit instances; each gets its own issue lane (ALU) or is
   // started from the ordered lane (LSU, mul/div), and its own writeback port.
   parameter int ALU_UNITS = 1,
   parameter int LSU_UNITS = 1,
   parameter int MD_UNITS = 1
) (
   input logic clock,
   input logic reset,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   output logic bus_fault,
   input riscv_pkg::csr_t csr,
   input logic [1:0] priv,
   input logic irq_supervisor_external,
   input riscv_pkg::mmu_ctx_t lsu_mmu,
   input logic tlb_flush,
   output riscv_pkg::walk_req_t lsu_walk_req,
   input logic lsu_walk_ready,
   input riscv_pkg::walk_rsp_t lsu_walk_rsp,
   output riscv_pkg::trap_t trap,
   output riscv_pkg::ras_error_t ras_error,
   output logic mret,
   output logic sret,
   output logic sfence,
   output logic retire,
   output logic csr_write_en,
   output logic [11:0] csr_write_addr,
   output logic [31:0] csr_write_data,
   input logic idu_vld,
   output logic idu_ready,
   output logic unsupported_instruction,
   input riscv_pkg::idu_t idu,
   // Architectural register write at retirement (informational).
   output logic register_write_en,
   output logic [4:0] register_write,
   output logic [31:0] register_write_data,
   output logic flush,
   output logic [31:0] flush_addr,
   output logic [63:0] flush_seq,
   output logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid,
   output riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi
);
   localparam int TAG_BITS = $clog2(ROB_DEPTH);
   localparam int PTAG_BITS = $clog2(PHYS_REGS);
   typedef logic [TAG_BITS-1:0] tag_t;
   typedef logic [PTAG_BITS-1:0] ptag_t;
   typedef enum logic [1:0] { UNIT_ALU, UNIT_CTL, UNIT_LSU, UNIT_MD } unit_t;
   typedef struct packed {
      riscv_pkg::idu_t idu;
      unit_t unit_sel;
      logic serial_ctl;
      tag_t tag;
      ptag_t pd;
   } uop_t;
   typedef struct packed {
      uop_t uop;
      logic [31:0] rs1, rs2;
   } execute_t;
   // One tagged writeback port per unit instance. data_only marks a result that
   // only adds rd_wdata to the RVFI record captured at launch (mul/div).
   typedef struct packed {
      logic valid;
      logic data_only;
      tag_t tag;
      ptag_t pd;
      logic [31:0] data;
      riscv_pkg::rvfi_t rvfi;
   } writeback_t;
   localparam int WB_ALU = 0;
   localparam int WB_CTL = WB_ALU + ALU_UNITS;
   localparam int WB_LSU = WB_CTL + 1;
   localparam int WB_MD = WB_LSU + LSU_UNITS;
   localparam int WB_PORTS = WB_MD + MD_UNITS;
   localparam int LSU_SEL_BITS = LSU_UNITS > 1 ? $clog2(LSU_UNITS) : 1;
   localparam int MD_SEL_BITS = MD_UNITS > 1 ? $clog2(MD_UNITS) : 1;
   writeback_t wb[WB_PORTS];

   // ROB entries, head (oldest) to tail (next free). rob_lost marks a mul/div or
   // LSU operation whose unit went idle without a result (rob_md tells which).
   // rob_alloc marks an entry that renamed rob_rd to rob_pd, replacing rob_old_pd.
   tag_t head, tail;
   logic [TAG_BITS:0] count;
   logic [ROB_DEPTH-1:0] rob_done, rob_alloc, rob_lost, rob_md;
   logic [4:0] rob_rd[ROB_DEPTH];
   ptag_t rob_pd[ROB_DEPTH], rob_old_pd[ROB_DEPTH];
   riscv_pkg::rvfi_t rob_rvfi[ROB_DEPTH];
   // Physical register data and scoreboard shared by all issue lanes.
   logic [31:0] prf[PHYS_REGS];
   logic [PHYS_REGS-1:0] prf_ready;
   // Trap, redirect, and CSR effects of the one ROB entry that may have them (the
   // in-flight LSU operation or a control operation), or of a pending interrupt or
   // Hardware Error trap. spec_block stops dispatch until that entry retires.
   logic spec_valid, spec_block, int_pending;
   // A lost unit result stops dispatch until its Hardware Error trap retires.
   logic lost_block;
   tag_t spec_tag;
   riscv_pkg::trap_t spec_trap;
   riscv_pkg::ras_error_t spec_ras;
   logic spec_flush, spec_mret, spec_sret, spec_sfence, spec_csr_write_en;
   logic [31:0] spec_flush_addr, spec_csr_write_data;
   logic [63:0] spec_flush_seq;
   logic [11:0] spec_csr_write_addr;
   // ROB entries waiting for each mul/div unit and LSU, and their destinations.
   logic [MD_UNITS-1:0] md_valid, md_free;
   logic [LSU_UNITS-1:0] lsu_valid, lsu_free;
   tag_t md_tag[MD_UNITS], lsu_tag[LSU_UNITS];
   ptag_t md_pd[MD_UNITS], lsu_pd[LSU_UNITS];
   logic [MD_SEL_BITS-1:0] md_sel;
   logic [LSU_SEL_BITS-1:0] lsu_sel;
   uop_t renamed, ordered;
   ptag_t renamed_pd, renamed_ps1, renamed_ps2;
   logic ordered_pending, control_pending, alu_ready, ordered_ready, ordered_lane_free;
   logic [3:0] ordered_eligible;
   // Lanes 0..ALU_UNITS-1 issue to the ALUs; the last lane is the ordered lane.
   localparam int ORDERED_LANE = ALU_UNITS, ISSUE_LANES = ALU_UNITS + 1;
   localparam int UOP_BITS = $bits(uop_t);
   logic [ISSUE_LANES-1:0] read_valid, exec_valid;
   uop_t read_uop[ISSUE_LANES];
   logic [UOP_BITS + 2*PTAG_BITS-1:0] read_packet[ISSUE_LANES];
   logic [UOP_BITS-1:0] read_payload[ISSUE_LANES], exec_payload[ISSUE_LANES];
   ptag_t read_ps1[ISSUE_LANES], read_ps2[ISSUE_LANES];
   logic [31:0] exec_rs1[ISSUE_LANES], exec_rs2[ISSUE_LANES];
   execute_t exec[ISSUE_LANES];
   execute_t ordered_exec;

   logic ctl_vld;
   logic [ALU_UNITS-1:0] alu_vld, alu_exec_valid;
   logic [LSU_UNITS-1:0] lsu_vld, lsu_done, lsu_busy, lsu_rvfi_valid;
   logic [MD_UNITS-1:0] md_vld, md_done, md_busy;
   logic alu_supported, ctl_supported, lsu_supported, md_supported, is_branch, is_system;
   logic [31:0] md_result[MD_UNITS], lsu_data[LSU_UNITS], alu_data[ALU_UNITS];
   logic [31:0] ctl_data;
   riscv_pkg::rvfi_t alu_rvfi[ALU_UNITS], lsu_rvfi[LSU_UNITS];
   riscv_pkg::rvfi_t ctl_rvfi, issue_rvfi;
   riscv_pkg::idu_t alu_idu[ALU_UNITS];
   logic [31:0] alu_rs1[ALU_UNITS], alu_rs2[ALU_UNITS];
   ptag_t alu_early_pd[ALU_UNITS];
   logic ctl_flush, ctl_special;
   logic [31:0] ctl_flush_addr;
   logic [63:0] ctl_flush_seq;
   riscv_pkg::trap_t ctl_trap, lsu_trap[LSU_UNITS];
   riscv_pkg::ras_error_t lsu_ras[LSU_UNITS];
   riscv_pkg::ras_error_t ctl_ras, lsu_bus_ras, hw_ras, lost_ras, ras_out;
   logic ctl_mret, ctl_sret, ctl_sfence;
   logic ctl_csr_write_en;
   logic [11:0] ctl_csr_write_addr;
   logic [31:0] ctl_csr_write_data;

   logic rob_empty, rob_full, dispatch, class_ready, irq_block;
   logic alloc_valid;
   ptag_t old_pd;
   // Retirement view of the head entry.
   logic retire_valid, head_special, ret_flush, ret_mret, ret_sret, ret_sfence, ret_csr_write_en;
   logic commit;
   riscv_pkg::rvfi_t ret_rvfi;
   riscv_pkg::trap_t ret_trap;
   riscv_pkg::ras_error_t ret_ras;
   logic [31:0] ret_flush_addr;
   logic [63:0] ret_flush_seq;
   // handler_pending marks the first retirement in a trap handler (RVFI intr).
   // next_pc/next_seq are the architectural PC and order of the next instruction to
   // retire (recorded in mepc by an interrupt); issue_pc/issue_seq are those of the
   // next instruction to dispatch, which the issue checks compare against.
   logic handler_pending;
   logic [31:0] next_pc, issue_pc;
   logic [63:0] next_seq, issue_seq;
   logic [31:0] irq_ip, irq_pending, irq_enabled, irq_deleg;
   logic irq_any, irq_take, hw_take, wfi_wait, wfi_legal, m_irq_enabled, s_irq_enabled;
   logic [4:0] irq_code;
   logic [31:0] irq_vector;
   // Issue-time consistency checks on the presented instruction. Any failure drains
   // the ROB and takes a precise Hardware Error trap (cause 19) instead of executing.
   logic [$bits(riscv_pkg::op)-1:0] op_bits;
   logic op_onehot, op_supported, decode_bad;

   assign ordered_exec = exec[ORDERED_LANE];
   genvar lane;
   generate
      for (lane = 0; lane < ISSUE_LANES; lane = lane + 1) begin : g_lane
         assign {read_payload[lane], read_ps1[lane], read_ps2[lane]} = read_packet[lane];
         assign read_uop[lane] = read_payload[lane];
         assign exec[lane] = {exec_payload[lane], exec_rs1[lane], exec_rs2[lane]};
      end
      for (lane = 0; lane < ALU_UNITS; lane = lane + 1) begin : g_alu_lane
         assign alu_exec_valid[lane] = exec_valid[lane];
         assign alu_idu[lane] = exec[lane].uop.idu;
         assign alu_rs1[lane] = exec[lane].rs1;
         assign alu_rs2[lane] = exec[lane].rs2;
         assign alu_early_pd[lane] = exec[lane].uop.pd;
      end
   endgenerate

   always_comb begin
      // The ordered lane starts the first free instance of the unit it needs.
      md_free = ~md_busy & ~md_valid;
      lsu_free = ~lsu_busy & ~lsu_valid;
      md_sel = '0;
      for (int u = MD_UNITS - 1; u >= 0; u--) begin
         if (md_free[u]) md_sel = MD_SEL_BITS'(u);
      end
      lsu_sel = '0;
      for (int u = LSU_UNITS - 1; u >= 0; u--) begin
         if (lsu_free[u]) lsu_sel = LSU_SEL_BITS'(u);
      end
      // LSU requests cannot pass older control, LSU, or mul/div operations.
      ordered_lane_free =
          ~read_valid[ORDERED_LANE]
         & ~exec_valid[ORDERED_LANE]
         & ~spec_block
         & ~lost_block;
      ordered_eligible[UNIT_ALU] = 1'b0;
      ordered_eligible[UNIT_CTL] = ordered_lane_free && !spec_valid;
      ordered_eligible[UNIT_LSU] = ordered_lane_free && |lsu_free && !spec_valid && !(|md_valid);
      ordered_eligible[UNIT_MD] = ordered_lane_free && |md_free;
      control_pending =
           (ordered_pending && ordered.unit_sel == UNIT_CTL)
         | (read_valid[ORDERED_LANE] && read_uop[ORDERED_LANE].unit_sel == UNIT_CTL)
         | (exec_valid[ORDERED_LANE] && ordered_exec.uop.unit_sel == UNIT_CTL);
   end

   always_comb begin
      alu_supported =
           idu.op.ADD
         | idu.op.ADDI
         | idu.op.AND
         | idu.op.ANDI
         | idu.op.AUIPC
         | idu.op.LUI
         | idu.op.OR
         | idu.op.ORI
         | idu.op.SLL
         | idu.op.SLLI
         | idu.op.SLT
         | idu.op.SLTI
         | idu.op.SLTIU
         | idu.op.SLTU
         | idu.op.SRA
         | idu.op.SRAI
         | idu.op.SRL
         | idu.op.SRLI
         | idu.op.SUB
         | idu.op.XOR
         | idu.op.XORI;
      is_branch =
           idu.op.BEQ
         | idu.op.BGE
         | idu.op.BGEU
         | idu.op.BLT
         | idu.op.BLTU
         | idu.op.BNE
         | idu.op.JAL
         | idu.op.JALR;
      ctl_supported =
           is_branch
         | idu.op.CSRRC
         | idu.op.CSRRCI
         | idu.op.CSRRS
         | idu.op.CSRRSI
         | idu.op.CSRRW
         | idu.op.CSRRWI
         | idu.op.ECALL
         | idu.op.EBREAK
         | idu.op.FENCE
         | idu.op.FENCE_I
         | idu.op.MRET
         | idu.op.SRET
         | idu.op.SFENCE_VMA
         | idu.op.WFI
         | idu.op.ILLEGAL
         | idu.fault;
      is_system = ctl_supported && !is_branch;
      lsu_supported =
           idu.op.LB | idu.op.LBU | idu.op.LH | idu.op.LHU | idu.op.LW
         | idu.op.SB | idu.op.SH | idu.op.SW
         | idu.op.LR_W | idu.op.SC_W
         | idu.op.AMOADD_W | idu.op.AMOAND_W | idu.op.AMOMAX_W | idu.op.AMOMAXU_W
         | idu.op.AMOMIN_W | idu.op.AMOMINU_W | idu.op.AMOOR_W | idu.op.AMOSWAP_W
         | idu.op.AMOXOR_W;
      md_supported =
           idu.op.MUL | idu.op.MULH | idu.op.MULHSU | idu.op.MULHU
         | idu.op.DIV | idu.op.DIVU | idu.op.REM | idu.op.REMU;

      // Interrupts are taken between instructions. M-level interrupts are enabled
      // below M mode or with mstatus.MIE; delegated ones go to S mode and are
      // enabled in U mode or in S mode with mstatus.SIE. Priority is MEI, MSI,
      // MTI, SEI, SSI, then STI.
      irq_ip = csr.mip;
      irq_ip[9] = irq_ip[9] | irq_supervisor_external;
      irq_pending = irq_ip & csr.mie;
      irq_deleg = csr.mideleg;
      m_irq_enabled = priv != riscv_pkg::PRIV_M || csr.mstatus.MIE;
      s_irq_enabled =
         priv == riscv_pkg::PRIV_U || (priv == riscv_pkg::PRIV_S && csr.mstatus.SIE);
      irq_enabled =
         irq_pending & ((~irq_deleg & {32{m_irq_enabled}}) | (irq_deleg & {32{s_irq_enabled}}));
      irq_any = |irq_pending;
      irq_code =
         irq_enabled[11] ? 5'd11
         : irq_enabled[3] ? 5'd3
         : irq_enabled[7] ? 5'd7
         : irq_enabled[9] ? 5'd9
         : irq_enabled[1] ? 5'd1
         : 5'd5;
      irq_vector = riscv_pkg::trap_vector(csr, priv, {1'b1, 26'b0, irq_code});
      // WFI waits for any enabled interrupt, even when globally disabled, then retires
      // so a taken interrupt records the following instruction in mepc. An illegal
      // WFI (U mode, or S mode with mstatus.TW) traps instead of waiting.
      wfi_legal =
         priv == riscv_pkg::PRIV_M || (priv == riscv_pkg::PRIV_S && !csr.mstatus.TW);
      wfi_wait = idu.op.WFI && !idu.fault && wfi_legal && !irq_any;

      rob_full = count == ROB_DEPTH;
      // A pending interrupt stops dispatch (except a presented WFI, which retires
      // first so mepc points past it) and is taken once the ROB has drained.
      irq_block = |irq_enabled && !(idu.op.WFI && !idu.fault);
      irq_take =
           rob_empty
         && !reset
         && !int_pending
         && |irq_enabled
         && !(idu_vld && idu.op.WFI && !idu.fault);

      op_bits = idu.op;
      op_onehot = op_bits != 0 && (op_bits & (op_bits - 1'b1)) == 0;
      op_supported = alu_supported || ctl_supported || lsu_supported || md_supported;
      // A fetch fault carries no operation; otherwise exactly one supported op.
      decode_bad = idu.fault ? op_bits != 0 : !(op_onehot && op_supported);
      hw_ras = '0;
      hw_ras.sev = riscv_pkg::RAS_UEC;
      hw_ras.c = 1'b1;
      hw_ras.pri = 2'd2;
      hw_ras.ec = riscv_pkg::RAS_EC_INTERNAL;
      hw_ras.pc = idu.addr;
      hw_ras.insn = idu.data;
      hw_ras.seq = idu.seq[31:0];
      hw_ras.unit = riscv_pkg::RAS_UNIT_EXU;
      if (decode_bad) begin
         hw_ras.valid = 1'b1;
         hw_ras.ait = riscv_pkg::RAS_AIT_SPA;
         hw_ras.addr = idu.addr;
         hw_ras.site = riscv_pkg::RAS_SITE_EXU_DECODE;
         hw_ras.detail = {13'b0, idu.fault, op_onehot, op_supported};
      end else if (idu.addr != issue_pc) begin
         hw_ras.valid = 1'b1;
         hw_ras.ait = riscv_pkg::RAS_AIT_EXPECTED_PC;
         hw_ras.addr = issue_pc;
         hw_ras.site = riscv_pkg::RAS_SITE_EXU_PC;
      end else if (idu.seq != issue_seq) begin
         hw_ras.valid = 1'b1;
         hw_ras.ait = riscv_pkg::RAS_AIT_EXPECTED_SEQ;
         hw_ras.addr = issue_seq[31:0];
         hw_ras.site = riscv_pkg::RAS_SITE_EXU_SEQ;
      end
      hw_take =
           rob_empty
         && !reset
         && !int_pending
         && !irq_take
         && idu_vld
         && hw_ras.valid;
      unsupported_instruction =
           rob_empty
         && !reset
         && !int_pending
         && !irq_take
         && idu_vld
         && !op_supported;

      renamed.idu = idu;
      renamed.unit_sel = alu_supported ? UNIT_ALU : ctl_supported ? UNIT_CTL
                       : lsu_supported ? UNIT_LSU : UNIT_MD;
      renamed.serial_ctl = is_system;
      renamed.tag = tail;
      renamed.pd = renamed_pd;

      class_ready =
           (alu_supported && alu_ready)
         | (!alu_supported && ordered_ready
            && (!is_system || (rob_empty && !wfi_wait)));
      idu_ready =
           !reset
         && !int_pending
         && !spec_block
         && !lost_block
         && !control_pending
         && !rob_full
         && (idu.rd == 0 || alloc_valid)
         && !hw_ras.valid
         && !irq_block
         && class_ready;
      dispatch = idu_vld && idu_ready;
   end

   always_comb begin
      for (int u = 0; u < ALU_UNITS; u++) begin
         wb[WB_ALU+u] = '0;
         wb[WB_ALU+u].valid = alu_vld[u];
         wb[WB_ALU+u].tag = exec[u].uop.tag;
         wb[WB_ALU+u].pd = exec[u].uop.pd;
         wb[WB_ALU+u].data = alu_data[u];
         wb[WB_ALU+u].rvfi = alu_rvfi[u];
      end
      wb[WB_CTL] = '0;
      wb[WB_CTL].valid = ctl_vld;
      wb[WB_CTL].tag = ordered_exec.uop.tag;
      wb[WB_CTL].pd = ordered_exec.uop.pd;
      wb[WB_CTL].data = ctl_data;
      wb[WB_CTL].rvfi = ctl_rvfi;
      for (int u = 0; u < LSU_UNITS; u++) begin
         wb[WB_LSU+u] = '0;
         wb[WB_LSU+u].valid = lsu_valid[u] && lsu_done[u] && lsu_rvfi_valid[u];
         wb[WB_LSU+u].tag = lsu_tag[u];
         wb[WB_LSU+u].pd = lsu_pd[u];
         wb[WB_LSU+u].data = lsu_data[u];
         wb[WB_LSU+u].rvfi = lsu_rvfi[u];
         if (lsu_trap[u].valid)
            wb[WB_LSU+u].rvfi.pc_wdata = riscv_pkg::trap_vector(csr, priv, lsu_trap[u].cause);
      end
      for (int u = 0; u < MD_UNITS; u++) begin
         wb[WB_MD+u] = '0;
         wb[WB_MD+u].valid = md_valid[u] && md_done[u];
         wb[WB_MD+u].data_only = 1'b1;
         wb[WB_MD+u].tag = md_tag[u];
         wb[WB_MD+u].pd = md_pd[u];
         wb[WB_MD+u].data = md_result[u];
         wb[WB_MD+u].rvfi.rd_wdata = md_pd[u] != 0 ? md_result[u] : 32'b0;
      end
   end

   always_comb begin
      rob_empty = count == 0;
      // Head retirement. A lost unit result retires as a Hardware Error trap at
      // that instruction (mtval = 0) that writes no register.
      head_special = spec_valid && spec_tag == head;
      retire_valid = !reset && !int_pending && !rob_empty && rob_done[head];
      ret_rvfi = rob_rvfi[head];
      ret_trap = '0;
      ret_ras = '0;
      ret_flush = 1'b0;
      ret_flush_addr = ret_rvfi.pc_wdata;
      ret_flush_seq = ret_rvfi.order + 1'b1;
      ret_mret = 1'b0;
      ret_sret = 1'b0;
      ret_sfence = 1'b0;
      ret_csr_write_en = 1'b0;
      if (head_special) begin
         ret_trap = spec_trap;
         ret_ras = spec_ras;
         ret_flush = spec_flush;
         ret_flush_addr = spec_flush_addr;
         ret_flush_seq = spec_flush_seq;
         ret_mret = spec_mret;
         ret_sret = spec_sret;
         ret_sfence = spec_sfence;
         ret_csr_write_en = spec_csr_write_en;
      end
      lost_ras = '0;
      lost_ras.valid = 1'b1;
      lost_ras.sev = riscv_pkg::RAS_UEC;
      lost_ras.c = 1'b1;
      lost_ras.pri = 2'd2;
      lost_ras.ec = riscv_pkg::RAS_EC_INTERNAL;
      lost_ras.pc = ret_rvfi.pc_rdata;
      lost_ras.insn = ret_rvfi.insn;
      lost_ras.seq = ret_rvfi.order[31:0];
      lost_ras.unit = riscv_pkg::RAS_UNIT_EXU;
      lost_ras.site = riscv_pkg::RAS_SITE_EXU_LOST;
      lost_ras.detail = {15'b0, rob_md[head]};
      if (rob_lost[head]) begin
         ret_trap = '0;
         ret_trap.valid = 1'b1;
         ret_trap.pc = ret_rvfi.pc_rdata;
         ret_trap.cause = riscv_pkg::CAUSE_HARDWARE_ERROR;
         ret_ras = lost_ras;
         ret_flush = 1'b1;
      end

      // Architectural side effects are only visible at retirement (or for a pending
      // interrupt or Hardware Error trap), so every result commits at a single point.
      // A trapping instruction commits no register.
      commit = retire_valid && rob_alloc[head] && !ret_trap.valid;
      register_write_en = commit;
      register_write = rob_rd[head];
      register_write_data = prf[rob_pd[head]];
      flush = (retire_valid && ret_flush) || int_pending;
      flush_addr = int_pending ? spec_flush_addr : ret_flush_addr;
      flush_seq = int_pending ? spec_flush_seq : ret_flush_seq;
      rvfi_valid = '0;
      rvfi = '0;
      rvfi_valid[0] = retire_valid;
      rvfi[0] = ret_rvfi;
      rvfi[0].mode = priv;
      rvfi[0].intr = handler_pending;
      trap = int_pending ? spec_trap : ret_trap;
      trap.valid = int_pending || (retire_valid && ret_trap.valid);
      mret = retire_valid && ret_mret;
      sret = retire_valid && ret_sret;
      sfence = retire_valid && ret_sfence;
      // Precise events report with their trap; imprecise LSU bus events any time.
      ras_out = int_pending ? spec_ras : ret_ras;
      ras_out.valid = ras_out.valid && (int_pending || retire_valid);
      ras_error = riscv_pkg::ras_merge(ras_out, lsu_bus_ras);
      retire = retire_valid && !ret_trap.valid;
      csr_write_en = retire_valid && ret_csr_write_en;
      csr_write_addr = spec_csr_write_addr;
      csr_write_data = spec_csr_write_data;
   end

   riscv_exu_rename #(.PHYS_REGS(PHYS_REGS)) rename_stage (
      .clock(clock), .reset(reset), .flush(flush), .dispatch(dispatch), .commit(commit),
      .rd(idu.rd), .rs1(idu.rs1), .rs2(idu.rs2),
      .commit_rd(rob_rd[head]), .commit_pd(rob_pd[head]), .commit_old_pd(rob_old_pd[head]),
      .alloc_valid(alloc_valid), .old_pd(old_pd), .pd(renamed_pd), .ps1(renamed_ps1), .ps2(renamed_ps2)
   );
   riscv_exu_issue #(
      .PHYS_REGS(PHYS_REGS), .IQ_DEPTH(IQ_DEPTH), .ALU_UNITS(ALU_UNITS), .PAYLOAD_BITS(UOP_BITS)
   ) issue_stage (
      .clock(clock), .reset(reset), .flush(flush), .renamed({renamed, renamed_ps1, renamed_ps2}),
      .dispatch(dispatch), .to_alu(alu_supported), .alu_ready(alu_ready), .ordered_ready(ordered_ready),
      .prf_ready(prf_ready), .early_valid(alu_exec_valid), .early_pd(alu_early_pd),
      .ordered_eligible(ordered_eligible[ordered.unit_sel]), .ordered_pending(ordered_pending), .ordered(ordered),
      .read_valid(read_valid), .read_uop(read_packet)
   );
   riscv_exu_read #(
      .PHYS_REGS(PHYS_REGS), .LANES(ISSUE_LANES), .UOP_BITS(UOP_BITS)
   ) read_stage (
      .clock(clock), .reset(reset), .flush(flush), .prf(prf),
      .read_valid(read_valid), .read_uop(read_payload), .ps1(read_ps1), .ps2(read_ps2),
      .exec_valid(exec_valid), .exec_uop(exec_payload), .rs1(exec_rs1), .rs2(exec_rs2)
   );
   riscv_exu_execute #(
      .BUS_TIMEOUT(BUS_TIMEOUT),
      .ALU_UNITS(ALU_UNITS), .LSU_UNITS(LSU_UNITS), .MD_UNITS(MD_UNITS),
      .CTL_UNIT(int'(UNIT_CTL)), .LSU_UNIT(int'(UNIT_LSU)), .MD_UNIT(int'(UNIT_MD))
   ) exec_stage (
      .clock(clock), .reset(reset), .flush(flush),
      .alu_valid(alu_exec_valid), .alu_idu(alu_idu), .alu_rs1(alu_rs1), .alu_rs2(alu_rs2),
      .ordered_valid(exec_valid[ORDERED_LANE]),
      .ordered_idu(ordered_exec.uop.idu), .ordered_rs1(ordered_exec.rs1), .ordered_rs2(ordered_exec.rs2),
      .ordered_unit(ordered_exec.uop.unit_sel), .serial_ctl(ordered_exec.uop.serial_ctl),
      .lsu_sel(lsu_sel), .md_sel(md_sel),
      .csr(csr), .priv(priv), .irq_supervisor_external(irq_supervisor_external),
      .reservation_clear(trap.valid || mret || sret || tlb_flush), .tlb_flush(tlb_flush),
      .lsu_mmu(lsu_mmu), .bus_rsp(bus_rsp), .bus_req(bus_req), .bus_fault(bus_fault),
      .lsu_walk_req(lsu_walk_req), .lsu_walk_ready(lsu_walk_ready), .lsu_walk_rsp(lsu_walk_rsp),
      .alu_vld(alu_vld), .alu_data(alu_data), .alu_rvfi(alu_rvfi),
      .ctl_vld(ctl_vld), .ctl_data(ctl_data), .ctl_rvfi(ctl_rvfi),
      .ctl_special(ctl_special), .ctl_flush(ctl_flush),
      .ctl_mret(ctl_mret), .ctl_sret(ctl_sret), .ctl_sfence(ctl_sfence), .ctl_csr_write_en(ctl_csr_write_en),
      .ctl_csr_write_addr(ctl_csr_write_addr), .ctl_csr_write_data(ctl_csr_write_data),
      .ctl_flush_addr(ctl_flush_addr), .ctl_flush_seq(ctl_flush_seq),
      .ctl_trap(ctl_trap), .ctl_ras(ctl_ras), .launch_rvfi(issue_rvfi),
      .lsu_start(lsu_vld), .lsu_done(lsu_done), .lsu_busy(lsu_busy), .lsu_rvfi_valid(lsu_rvfi_valid),
      .lsu_data(lsu_data), .lsu_rvfi(lsu_rvfi), .lsu_trap(lsu_trap), .lsu_ras(lsu_ras),
      .lsu_bus_ras(lsu_bus_ras),
      .md_start(md_vld), .md_done(md_done), .md_busy(md_busy), .md_result(md_result)
   );

   always_ff @(posedge clock) begin
      if (reset) begin
         head <= '0;
         tail <= '0;
         count <= '0;
         rob_done <= '0;
         rob_alloc <= '0;
         rob_lost <= '0;
         rob_md <= '0;
         for (int i = 0; i < PHYS_REGS; i++) prf[i] <= '0;
         prf_ready <= '1;
         spec_valid <= 1'b0;
         spec_block <= 1'b0;
         lost_block <= 1'b0;
         spec_tag <= '0;
         spec_trap <= '0;
         spec_ras <= '0;
         spec_flush <= 1'b0;
         spec_flush_addr <= '0;
         spec_flush_seq <= '0;
         spec_mret <= 1'b0;
         spec_sret <= 1'b0;
         spec_sfence <= 1'b0;
         spec_csr_write_en <= 1'b0;
         spec_csr_write_addr <= '0;
         spec_csr_write_data <= '0;
         int_pending <= 1'b0;
         md_valid <= '0;
         lsu_valid <= '0;
         for (int u = 0; u < MD_UNITS; u++) begin
            md_tag[u] <= '0;
            md_pd[u] <= '0;
         end
         for (int u = 0; u < LSU_UNITS; u++) begin
            lsu_tag[u] <= '0;
            lsu_pd[u] <= '0;
         end
         handler_pending <= 1'b0;
         next_pc <= riscv_pkg::RESET_PC;
         next_seq <= '0;
         issue_pc <= riscv_pkg::RESET_PC;
         issue_seq <= '0;
      end else begin
         // Mul/div completion; a unit that goes idle without a result is lost.
         for (int u = 0; u < MD_UNITS; u++) begin
            if (md_valid[u] && md_done[u]) begin
               md_valid[u] <= 1'b0;
            end else if (md_valid[u] && !md_busy[u]) begin
               rob_done[md_tag[u]] <= 1'b1;
               rob_lost[md_tag[u]] <= 1'b1;
               rob_rvfi[md_tag[u]].trap <= 1'b1;
               rob_rvfi[md_tag[u]].rd_addr <= '0;
               rob_rvfi[md_tag[u]].rd_wdata <= '0;
               rob_rvfi[md_tag[u]].pc_wdata <=
                  riscv_pkg::trap_vector(csr, priv, riscv_pkg::CAUSE_HARDWARE_ERROR);
               lost_block <= 1'b1;
               md_valid[u] <= 1'b0;
            end
         end
         // LSU completion. The LSU reports traps without a redirect, so a data trap
         // builds the flush to the trap vector here.
         for (int u = 0; u < LSU_UNITS; u++) begin
            if (lsu_valid[u] && lsu_done[u] && lsu_rvfi_valid[u]) begin
               if (lsu_trap[u].valid) spec_block <= 1'b1;
               spec_trap <= lsu_trap[u];
               spec_ras <= lsu_ras[u];
               spec_flush <= lsu_trap[u].valid;
               spec_flush_addr <= riscv_pkg::trap_vector(csr, priv, lsu_trap[u].cause);
               spec_flush_seq <= lsu_rvfi[u].order + 1'b1;
               lsu_valid[u] <= 1'b0;
            end else if (lsu_valid[u] && !lsu_busy[u] && !lsu_done[u]) begin
               rob_done[lsu_tag[u]] <= 1'b1;
               rob_lost[lsu_tag[u]] <= 1'b1;
               rob_rvfi[lsu_tag[u]].trap <= 1'b1;
               rob_rvfi[lsu_tag[u]].rd_addr <= '0;
               rob_rvfi[lsu_tag[u]].pc_wdata <=
                  riscv_pkg::trap_vector(csr, priv, riscv_pkg::CAUSE_HARDWARE_ERROR);
               lost_block <= 1'b1;
               lsu_valid[u] <= 1'b0;
            end
         end

         if (retire_valid) begin
            head <= head + 1'b1;
            if (head_special) begin
               spec_valid <= 1'b0;
               spec_block <= 1'b0;
            end
            handler_pending <= ret_trap.valid;
            next_pc <= ret_rvfi.pc_wdata;
            next_seq <= ret_rvfi.order + 1'b1;
         end

         if (dispatch) begin
            tail <= tail + 1'b1;
            issue_pc <= idu.addr_next;
            issue_seq <= idu.seq + 1'b1;
            rob_done[tail] <= 1'b0;
            rob_lost[tail] <= 1'b0;
            rob_md[tail] <= md_supported;
            rob_rd[tail] <= idu.rd;
            rob_alloc[tail] <= idu.rd != 0;
            rob_pd[tail] <= renamed.pd;
            rob_old_pd[tail] <= old_pd;
            if (renamed.pd != 0) prf_ready[renamed.pd] <= 1'b0;
         end

         if (ctl_vld && ctl_special) begin
            spec_valid <= 1'b1;
            spec_block <= 1'b1;
            spec_tag <= ordered_exec.uop.tag;
            spec_trap <= ctl_trap;
            spec_ras <= ctl_ras;
            spec_flush <= ctl_flush;
            spec_flush_addr <= ctl_flush_addr;
            spec_flush_seq <= ctl_flush_seq;
            spec_mret <= ctl_mret;
            spec_sret <= ctl_sret;
            spec_sfence <= ctl_sfence;
            spec_csr_write_en <= ctl_csr_write_en;
            spec_csr_write_addr <= ctl_csr_write_addr;
            spec_csr_write_data <= ctl_csr_write_data;
         end
         for (int u = 0; u < LSU_UNITS; u++) begin
            if (lsu_vld[u]) begin
               spec_valid <= 1'b1;
               spec_tag <= ordered_exec.uop.tag;
               spec_trap <= '0;
               spec_ras <= '0;
               spec_flush <= 1'b0;
               spec_mret <= 1'b0;
               spec_sret <= 1'b0;
               spec_sfence <= 1'b0;
               spec_csr_write_en <= 1'b0;
               lsu_valid[u] <= 1'b1;
               lsu_tag[u] <= ordered_exec.uop.tag;
               lsu_pd[u] <= ordered_exec.uop.pd;
               rob_rvfi[ordered_exec.uop.tag] <= issue_rvfi;
            end
         end
         for (int u = 0; u < MD_UNITS; u++) begin
            if (md_vld[u]) begin
               md_valid[u] <= 1'b1;
               md_tag[u] <= ordered_exec.uop.tag;
               md_pd[u] <= ordered_exec.uop.pd;
               rob_rvfi[ordered_exec.uop.tag] <= issue_rvfi;
            end
         end
         // Live completions own distinct ROB slots and physical destinations.
         for (int port = 0; port < WB_PORTS; port++) begin
            if (wb[port].valid && !flush) begin
               rob_done[wb[port].tag] <= 1'b1;
               if (wb[port].data_only) begin
                  rob_rvfi[wb[port].tag].rd_wdata <= wb[port].rvfi.rd_wdata;
               end else begin
                  rob_rvfi[wb[port].tag] <= wb[port].rvfi;
               end
               if (wb[port].pd != 0) begin
                  prf[wb[port].pd] <= wb[port].data;
                  prf_ready[wb[port].pd] <= 1'b1;
               end
            end
         end
         count <= count + (dispatch ? 1'b1 : 1'b0) - (retire_valid ? 1'b1 : 1'b0);

         // The stages discard younger work on the same edge as the ROB.
         if (retire_valid && ret_flush) begin
            head <= '0;
            tail <= '0;
            count <= '0;
            spec_valid <= 1'b0;
            spec_block <= 1'b0;
            lost_block <= 1'b0;
            md_valid <= '0;
            lsu_valid <= '0;
            issue_pc <= ret_flush_addr;
            issue_seq <= ret_flush_seq;
         end

         // Interrupts and issue-check Hardware Errors trap at next_pc without
         // consuming the presented instruction; the flush discards it and refetches
         // from the vector.
         if (int_pending) begin
            int_pending <= 1'b0;
            handler_pending <= 1'b1;
            next_pc <= spec_flush_addr;
            issue_pc <= spec_flush_addr;
         end else if (irq_take) begin
            spec_trap <= '0;
            spec_trap.valid <= 1'b1;
            spec_trap.pc <= next_pc;
            spec_trap.cause <= {1'b1, 26'b0, irq_code};
            spec_ras <= '0;
            spec_flush_addr <= irq_vector;
            spec_flush_seq <= next_seq;
            int_pending <= 1'b1;
         end else if (hw_take) begin
            // Hardware Error trap: epc = next_pc, tval = 0, vector to BASE.
            spec_trap <= '0;
            spec_trap.valid <= 1'b1;
            spec_trap.pc <= next_pc;
            spec_trap.cause <= riscv_pkg::CAUSE_HARDWARE_ERROR;
            spec_ras <= hw_ras;
            spec_flush_addr <=
               riscv_pkg::trap_vector(csr, priv, riscv_pkg::CAUSE_HARDWARE_ERROR);
            spec_flush_seq <= next_seq;
            int_pending <= 1'b1;
         end
      end
   end
endmodule
