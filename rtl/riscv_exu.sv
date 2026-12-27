// Reorder-buffer execution with register renaming. Instructions dispatch in order
// into a ROB_DEPTH-entry reorder buffer and execute as soon as their operands are
// ready; the ROB head is the single retirement point for traps, CSR updates, and RVFI.
//  - Every register value lives in a PHYS_REGS-entry physical register file (PRF).
//    A speculative map renames each architectural destination to a free physical
//    register at dispatch; a committed map is updated at retirement, which frees
//    the previous mapping. A flush restores the speculative map from the committed
//    one and the free list from the committed registers. Physical register 0 is x0.
//  - Operands are read from the PRF through the speculative map. ALU instructions
//    dispatch into an IQ_DEPTH-entry issue queue without waiting for their
//    operands; each cycle the oldest queued ALU instruction whose physical sources
//    are ready issues to the ALU, or else a dispatching ALU instruction with ready
//    operands executes directly. ALU instructions therefore execute out of order.
//    Every other instruction dispatches only once its operands are ready.
//  - Control results complete at dispatch, ALU results when they execute, and
//    mul/div and LSU results in their physical register later, so independent
//    instructions keep dispatching behind them.
//  - Only one LSU operation and one mul/div operation are in flight. The LSU waits
//    for older mul/div results, so every memory access is non-speculative.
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
   parameter int IQ_DEPTH = 8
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

   // ROB entries, head (oldest) to tail (next free). rob_lost marks a mul/div or
   // LSU operation whose unit went idle without a result (rob_md tells which).
   // rob_alloc marks an entry that renamed rob_rd to rob_pd, replacing rob_old_pd.
   tag_t head, tail;
   logic [TAG_BITS:0] count;
   logic [ROB_DEPTH-1:0] rob_done, rob_alloc, rob_lost, rob_md;
   logic [4:0] rob_rd[ROB_DEPTH];
   ptag_t rob_pd[ROB_DEPTH], rob_old_pd[ROB_DEPTH];
   riscv_pkg::rvfi_t rob_rvfi[ROB_DEPTH];
   // Physical registers, speculative and committed rename maps, the free list, and
   // the physical registers named by the committed map.
   logic [31:0] prf[PHYS_REGS];
   logic [PHYS_REGS-1:0] prf_ready, free, cused;
   ptag_t map[32], cmap[32];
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
   // ROB entries waiting for the mul/div unit and the LSU, and their destinations.
   logic md_valid, lsu_valid;
   tag_t md_tag, lsu_tag;
   ptag_t md_pd, lsu_pd;
   // ALU issue queue, oldest first and compacted (iq_valid is contiguous from 0).
   localparam int IQ_BITS = $clog2(IQ_DEPTH);
   logic [IQ_DEPTH-1:0] iq_valid, iq_ready;
   riscv_pkg::idu_t iq_idu[IQ_DEPTH];
   tag_t iq_tag[IQ_DEPTH];
   ptag_t iq_pd[IQ_DEPTH], iq_ps1[IQ_DEPTH], iq_ps2[IQ_DEPTH];
   logic iq_issue, iq_insert, iq_full, alu_direct;
   logic [IQ_BITS-1:0] iq_sel;
   logic [IQ_BITS:0] iq_count, iq_slot;
   // The ALU operation this cycle: the selected queue entry or a direct dispatch.
   riscv_pkg::idu_t alu_idu;
   logic [31:0] alu_rs1, alu_rs2;
   tag_t alu_tag;
   ptag_t alu_pd;

   logic alu_vld, ctl_vld, lsu_vld, md_vld;
   logic alu_supported, ctl_supported, lsu_supported, md_supported, is_branch, is_system;
   logic alu_done, ctl_done, lsu_done, lsu_busy, md_done, md_busy;
   logic [31:0] md_result;
   logic alu_write_en, ctl_write_en, lsu_write_en;
   logic [4:0] alu_write, ctl_write, lsu_write;
   logic [31:0] alu_data, ctl_data, lsu_data;
   logic alu_rvfi_valid, ctl_rvfi_valid, lsu_rvfi_valid;
   riscv_pkg::rvfi_t alu_rvfi, ctl_rvfi, lsu_rvfi, issue_rvfi;
   logic ctl_flush, ctl_special;
   logic [31:0] ctl_flush_addr;
   logic [63:0] ctl_flush_seq;
   riscv_pkg::trap_t ctl_trap, lsu_trap;
   riscv_pkg::ras_error_t ctl_ras, lsu_ras, lsu_bus_ras, hw_ras, lost_ras, ras_out;
   logic ctl_mret, ctl_sret, ctl_sfence;
   logic ctl_csr_write_en;
   logic [11:0] ctl_csr_write_addr;
   logic [31:0] ctl_csr_write_data;

   logic rob_empty, rob_full, dispatch, class_ready, irq_block;
   logic rs1_ready, rs2_ready, alloc_valid;
   ptag_t rs1_ptag, rs2_ptag, alloc_tag, dispatch_pd;
   logic [31:0] op_rs1, op_rs2;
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

      rob_empty = count == 0;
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

      // Operands come from the PRF through the speculative map. Physical register 0
      // is x0: never allocated, always ready, and always zero.
      rs1_ptag = map[idu.rs1];
      rs2_ptag = map[idu.rs2];
      rs1_ready = prf_ready[rs1_ptag];
      rs2_ready = prf_ready[rs2_ptag];
      op_rs1 = prf[rs1_ptag];
      op_rs2 = prf[rs2_ptag];
      // The lowest free physical register renames a nonzero destination.
      alloc_valid = 1'b0;
      alloc_tag = '0;
      for (int i = PHYS_REGS - 1; i > 0; i--) begin
         if (free[i]) begin
            alloc_valid = 1'b1;
            alloc_tag = ptag_t'(i);
         end
      end
      dispatch_pd = idu.rd != 0 ? alloc_tag : '0;

      // Queued ALU operations wake up when both physical sources are ready; the
      // oldest ready one issues.
      iq_issue = 1'b0;
      iq_sel = '0;
      iq_count = '0;
      for (int i = IQ_DEPTH - 1; i >= 0; i--) begin
         iq_ready[i] = iq_valid[i] && prf_ready[iq_ps1[i]] && prf_ready[iq_ps2[i]];
         if (iq_ready[i]) begin
            iq_issue = 1'b1;
            iq_sel = IQ_BITS'(i);
         end
         iq_count = iq_count + (IQ_BITS + 1)'(iq_valid[i]);
      end
      iq_full = iq_valid[IQ_DEPTH-1];

      // Per-unit dispatch rules (see the header). An ALU operation needs a queue
      // slot unless it executes directly.
      class_ready =
           (alu_supported && (!iq_full || iq_issue || (rs1_ready && rs2_ready)))
         | (md_supported && !md_busy && !md_valid)
         | (lsu_supported && !lsu_busy && !spec_valid && !md_valid)
         | (is_branch && !spec_valid)
         | (is_system && rob_empty && !wfi_wait);
      idu_ready =
           !reset
         && !int_pending
         && !spec_block
         && !lost_block
         && !rob_full
         && (idu.rd == 0 || alloc_valid)
         && !hw_ras.valid
         && !irq_block
         && (alu_supported || (rs1_ready && rs2_ready))
         && class_ready;
      dispatch = idu_vld && idu_ready;
      alu_direct = dispatch && alu_supported && !iq_issue && rs1_ready && rs2_ready;
      iq_insert = dispatch && alu_supported && !alu_direct;
      iq_slot = iq_count - (iq_issue ? 1'b1 : 1'b0);
      alu_vld = iq_issue || alu_direct;
      alu_idu = iq_issue ? iq_idu[iq_sel] : idu;
      alu_rs1 = iq_issue ? prf[iq_ps1[iq_sel]] : op_rs1;
      alu_rs2 = iq_issue ? prf[iq_ps2[iq_sel]] : op_rs2;
      alu_tag = iq_issue ? iq_tag[iq_sel] : tail;
      alu_pd = iq_issue ? iq_pd[iq_sel] : dispatch_pd;
      ctl_vld = dispatch && ctl_supported;
      lsu_vld = dispatch && lsu_supported;
      md_vld = dispatch && md_supported;
      // Control operations with any architectural effect own the special record.
      ctl_special =
           is_system
         | ctl_flush
         | ctl_trap.valid
         | ctl_mret
         | ctl_sret
         | ctl_sfence
         | ctl_csr_write_en;

      // Retirement record for a multi-cycle operation, captured at dispatch; the
      // LSU replaces it on completion and mul/div fills in rd_wdata.
      issue_rvfi = '0;
      issue_rvfi.order = idu.seq;
      issue_rvfi.insn = idu.data;
      issue_rvfi.rs1_addr = idu.rs1;
      issue_rvfi.rs2_addr = idu.rs2;
      issue_rvfi.rs1_rdata = op_rs1;
      issue_rvfi.rs2_rdata = op_rs2;
      issue_rvfi.rd_addr = idu.rd;
      issue_rvfi.pc_rdata = idu.addr;
      issue_rvfi.pc_wdata = idu.addr_next;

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

   riscv_exu_alu alu (
      .clock(clock),
      .reset(reset),
      .vld(alu_vld),
      .idu(alu_idu),
      .rs1_data(alu_rs1),
      .rs2_data(alu_rs2),
      .register_write_en(alu_write_en),
      .register_write(alu_write),
      .register_write_data(alu_data),
      .done(alu_done),
      .rvfi_valid(alu_rvfi_valid),
      .rvfi(alu_rvfi)
   );
   riscv_exu_ctl ctl (
      .clock(clock),
      .reset(reset),
      .csr(csr),
      .priv(priv),
      .seip_external(irq_supervisor_external),
      .vld(ctl_vld),
      .idu(idu),
      .rs1_data(op_rs1),
      .rs2_data(op_rs2),
      .register_write_en(ctl_write_en),
      .register_write(ctl_write),
      .register_write_data(ctl_data),
      .done(ctl_done),
      .flush(ctl_flush),
      .flush_addr(ctl_flush_addr),
      .flush_seq(ctl_flush_seq),
      .rvfi_valid(ctl_rvfi_valid),
      .rvfi(ctl_rvfi),
      .trap(ctl_trap),
      .ras_error(ctl_ras),
      .mret(ctl_mret),
      .sret(ctl_sret),
      .sfence(ctl_sfence),
      .csr_write_en(ctl_csr_write_en),
      .csr_write_addr(ctl_csr_write_addr),
      .csr_write_data(ctl_csr_write_data)
   );
   riscv_exu_lsu #(
      .BUS_TIMEOUT(BUS_TIMEOUT)
   ) riscv_exu_lsu (
      .clock(clock),
      .reset(reset),
      .bus_rsp(bus_rsp),
      .bus_req(bus_req),
      .bus_fault(bus_fault),
      .mmu(lsu_mmu),
      .tlb_flush(tlb_flush),
      .walk_req(lsu_walk_req),
      .walk_ready(lsu_walk_ready),
      .walk_rsp(lsu_walk_rsp),
      .idu_vld(lsu_vld),
      .idu(idu),
      .rs1_data(op_rs1),
      .rs2_data(op_rs2),
      .reservation_clear(trap.valid || mret || sret || tlb_flush),
      .register_write_en(lsu_write_en),
      .register_write(lsu_write),
      .register_write_data(lsu_data),
      .busy(lsu_busy),
      .done(lsu_done),
      .rvfi_valid(lsu_rvfi_valid),
      .rvfi(lsu_rvfi),
      .trap(lsu_trap),
      .ras_error(lsu_ras),
      .bus_ras_error(lsu_bus_ras)
   );
   riscv_exu_muldiv muldiv (
      .clock(clock),
      .reset(reset),
      .start(md_vld),
      .op(idu.op),
      .rs1_data(op_rs1),
      .rs2_data(op_rs2),
      .busy(md_busy),
      .done(md_done),
      .result(md_result)
   );

   // Unused unit outputs: results are tracked by ROB tag and physical register.
   logic unused;
   assign unused =
        alu_done
      ^ ctl_done
      ^ ctl_rvfi_valid
      ^ alu_rvfi_valid
      ^ alu_write_en
      ^ ctl_write_en
      ^ lsu_write_en
      ^ (|alu_write)
      ^ (|ctl_write)
      ^ (|lsu_write)
      ^ (|ctl_flush_addr)
      ^ (|ctl_flush_seq);

   always_ff @(posedge clock) begin
      if (reset) begin
         head <= '0;
         tail <= '0;
         count <= '0;
         rob_done <= '0;
         rob_alloc <= '0;
         rob_lost <= '0;
         rob_md <= '0;
         for (int i = 0; i < PHYS_REGS; i++) begin
            prf[i] <= '0;
            free[i] <= i >= 32;
            cused[i] <= i < 32;
         end
         prf_ready <= '1;
         for (int i = 0; i < 32; i++) begin
            map[i] <= ptag_t'(i);
            cmap[i] <= ptag_t'(i);
         end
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
         md_valid <= 1'b0;
         md_tag <= '0;
         md_pd <= '0;
         lsu_valid <= 1'b0;
         lsu_tag <= '0;
         lsu_pd <= '0;
         iq_valid <= '0;
         handler_pending <= 1'b0;
         next_pc <= riscv_pkg::RESET_PC;
         next_seq <= '0;
         issue_pc <= riscv_pkg::RESET_PC;
         issue_seq <= '0;
      end else begin
         // Mul/div completion; a unit that goes idle without a result is lost.
         if (md_valid && md_done) begin
            rob_done[md_tag] <= 1'b1;
            if (md_pd != 0) begin
               prf[md_pd] <= md_result;
               prf_ready[md_pd] <= 1'b1;
            end
            rob_rvfi[md_tag].rd_wdata <= rob_rd[md_tag] != 0 ? md_result : 32'b0;
            md_valid <= 1'b0;
         end else if (md_valid && !md_busy) begin
            rob_done[md_tag] <= 1'b1;
            rob_lost[md_tag] <= 1'b1;
            rob_rvfi[md_tag].trap <= 1'b1;
            rob_rvfi[md_tag].rd_addr <= '0;
            rob_rvfi[md_tag].rd_wdata <= '0;
            rob_rvfi[md_tag].pc_wdata <=
               riscv_pkg::trap_vector(csr, priv, riscv_pkg::CAUSE_HARDWARE_ERROR);
            lost_block <= 1'b1;
            md_valid <= 1'b0;
         end
         // LSU completion. The LSU reports traps without a redirect, so a data trap
         // builds the flush to the trap vector here.
         if (lsu_valid && lsu_done && lsu_rvfi_valid) begin
            rob_done[lsu_tag] <= 1'b1;
            if (lsu_pd != 0) begin
               prf[lsu_pd] <= lsu_data;
               prf_ready[lsu_pd] <= 1'b1;
            end
            rob_rvfi[lsu_tag] <= lsu_rvfi;
            if (lsu_trap.valid) begin
               rob_rvfi[lsu_tag].pc_wdata <= riscv_pkg::trap_vector(csr, priv, lsu_trap.cause);
               spec_block <= 1'b1;
            end
            spec_trap <= lsu_trap;
            spec_ras <= lsu_ras;
            spec_flush <= lsu_trap.valid;
            spec_flush_addr <= riscv_pkg::trap_vector(csr, priv, lsu_trap.cause);
            spec_flush_seq <= lsu_rvfi.order + 1'b1;
            lsu_valid <= 1'b0;
         end else if (lsu_valid && !lsu_busy && !lsu_done) begin
            rob_done[lsu_tag] <= 1'b1;
            rob_lost[lsu_tag] <= 1'b1;
            rob_rvfi[lsu_tag].trap <= 1'b1;
            rob_rvfi[lsu_tag].rd_addr <= '0;
            rob_rvfi[lsu_tag].pc_wdata <=
               riscv_pkg::trap_vector(csr, priv, riscv_pkg::CAUSE_HARDWARE_ERROR);
            lost_block <= 1'b1;
            lsu_valid <= 1'b0;
         end

         // Retirement frees the head and commits its renaming, releasing the physical
         // register it replaced (never the one dispatch allocates below).
         if (retire_valid) begin
            head <= head + 1'b1;
            if (commit) begin
               cmap[rob_rd[head]] <= rob_pd[head];
               cused[rob_pd[head]] <= 1'b1;
               cused[rob_old_pd[head]] <= 1'b0;
               free[rob_old_pd[head]] <= 1'b1;
            end
            if (head_special) begin
               spec_valid <= 1'b0;
               spec_block <= 1'b0;
            end
            handler_pending <= ret_trap.valid;
            next_pc <= ret_rvfi.pc_wdata;
            next_seq <= ret_rvfi.order + 1'b1;
         end

         // The issued queue entry leaves; younger entries move down one slot. A
         // dispatch below inserts behind them.
         if (iq_issue) begin
            for (int i = 0; i < IQ_DEPTH; i++) begin
               if (i >= iq_sel) begin
                  if (i + 1 < IQ_DEPTH) begin
                     iq_valid[i] <= iq_valid[i+1];
                     iq_idu[i] <= iq_idu[i+1];
                     iq_tag[i] <= iq_tag[i+1];
                     iq_pd[i] <= iq_pd[i+1];
                     iq_ps1[i] <= iq_ps1[i+1];
                     iq_ps2[i] <= iq_ps2[i+1];
                  end else begin
                     iq_valid[i] <= 1'b0;
                  end
               end
            end
         end

         if (dispatch) begin
            tail <= tail + 1'b1;
            issue_pc <= idu.addr_next;
            issue_seq <= idu.seq + 1'b1;
            rob_done[tail] <= ctl_vld;
            rob_lost[tail] <= 1'b0;
            rob_md[tail] <= md_vld;
            rob_rd[tail] <= idu.rd;
            rob_alloc[tail] <= idu.rd != 0;
            rob_pd[tail] <= dispatch_pd;
            rob_old_pd[tail] <= map[idu.rd];
            rob_rvfi[tail] <= issue_rvfi;
            if (idu.rd != 0) begin
               map[idu.rd] <= alloc_tag;
               free[alloc_tag] <= 1'b0;
               prf_ready[alloc_tag] <= ctl_vld;
               prf[alloc_tag] <= ctl_data;
            end
            if (iq_insert) begin
               iq_valid[iq_slot[IQ_BITS-1:0]] <= 1'b1;
               iq_idu[iq_slot[IQ_BITS-1:0]] <= idu;
               iq_tag[iq_slot[IQ_BITS-1:0]] <= tail;
               iq_pd[iq_slot[IQ_BITS-1:0]] <= dispatch_pd;
               iq_ps1[iq_slot[IQ_BITS-1:0]] <= rs1_ptag;
               iq_ps2[iq_slot[IQ_BITS-1:0]] <= rs2_ptag;
            end
            if (ctl_vld) begin
               rob_rvfi[tail] <= ctl_rvfi;
               if (ctl_special) begin
                  spec_valid <= 1'b1;
                  spec_block <= 1'b1;
                  spec_tag <= tail;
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
            end
            if (lsu_vld) begin
               spec_valid <= 1'b1;
               spec_tag <= tail;
               spec_trap <= '0;
               spec_ras <= '0;
               spec_flush <= 1'b0;
               spec_mret <= 1'b0;
               spec_sret <= 1'b0;
               spec_sfence <= 1'b0;
               spec_csr_write_en <= 1'b0;
               lsu_valid <= 1'b1;
               lsu_tag <= tail;
               lsu_pd <= dispatch_pd;
            end
            if (md_vld) begin
               md_valid <= 1'b1;
               md_tag <= tail;
               md_pd <= dispatch_pd;
            end
         end
         // ALU result, from the queue or a direct dispatch (which it overrides above).
         if (alu_vld) begin
            rob_done[alu_tag] <= 1'b1;
            rob_rvfi[alu_tag] <= alu_rvfi;
            if (alu_pd != 0) begin
               prf[alu_pd] <= alu_data;
               prf_ready[alu_pd] <= 1'b1;
            end
         end
         count <= count + (dispatch ? 1'b1 : 1'b0) - (retire_valid ? 1'b1 : 1'b0);

         // A retiring trap or redirect discards every younger entry and their
         // renamings: the speculative map and free list return to the committed state
         // (including this retirement's commit). Dispatch is blocked whenever one is
         // pending, so nothing dispatches this cycle.
         if (retire_valid && ret_flush) begin
            head <= '0;
            tail <= '0;
            count <= '0;
            for (int i = 0; i < 32; i++) map[i] <= cmap[i];
            free <= ~cused;
            if (commit) begin
               map[rob_rd[head]] <= rob_pd[head];
               free[rob_pd[head]] <= 1'b0;
               free[rob_old_pd[head]] <= 1'b1;
            end
            spec_valid <= 1'b0;
            spec_block <= 1'b0;
            lost_block <= 1'b0;
            md_valid <= 1'b0;
            lsu_valid <= 1'b0;
            iq_valid <= '0;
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
