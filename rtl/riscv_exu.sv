// In-order execution, ALU forwarding, interrupt and Hardware Error trap entry,
// and single-point retirement.
module riscv_exu #(
   parameter int BUS_TIMEOUT = 1024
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
   input logic [31:0] rs1_data,
   input logic [31:0] rs2_data,
   output logic register_write_en,
   output logic [4:0] register_write,
   output logic [31:0] register_write_data,
   output logic flush,
   output logic [31:0] flush_addr,
   output logic [63:0] flush_seq,
   output logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid,
   output riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi
);
   // IDLE issues one instruction (or takes an interrupt); single-cycle ALU/CTL
   // results go straight to RETIRE, while LSU and mul/div operations wait in WAIT
   // (wait_md selects the unit). Interrupts are only taken in IDLE, so an operation
   // in flight always completes. RETIRE presents one latched result per cycle
   // and may also accept the next ALU instruction.
   typedef enum logic [1:0] {
      IDLE,
      WAIT,
      RETIRE,
      INTERRUPT
   } state_t;
   state_t state;
   logic alu_vld, ctl_vld, lsu_vld, md_vld;
   logic alu_overlap, commit_alu, forward_alu;
   logic [31:0] alu_rs1, alu_rs2;
   logic [63:0] retire_next_seq;
   logic alu_supported, ctl_supported, lsu_supported, md_supported;
   logic alu_done, ctl_done, lsu_done, lsu_busy, md_done, md_busy;
   logic [31:0] md_result;
   logic wait_md, wait_lost;
   riscv_pkg::rvfi_t issue_rvfi;
   riscv_pkg::ras_error_t lost_ras;
   logic alu_write_en, ctl_write_en, lsu_write_en;
   logic [4:0] alu_write, ctl_write, lsu_write;
   logic [31:0] alu_data, ctl_data, lsu_data;
   logic alu_rvfi_valid, ctl_rvfi_valid, lsu_rvfi_valid;
   riscv_pkg::rvfi_t alu_rvfi, ctl_rvfi, lsu_rvfi;
   logic ctl_flush;
   logic [31:0] ctl_flush_addr;
   logic [63:0] ctl_flush_seq;
   logic commit_write_en, commit_flush;
   logic [4:0] commit_write;
   logic [31:0] commit_data, commit_flush_addr;
   logic [63:0] commit_flush_seq;
   riscv_pkg::rvfi_t commit_rvfi;
   riscv_pkg::trap_t ctl_trap, lsu_trap, commit_trap;
   riscv_pkg::ras_error_t ctl_ras, lsu_ras, lsu_bus_ras, commit_ras, commit_ras_out, hw_ras;
   logic ctl_mret, commit_mret, ctl_sret, commit_sret, ctl_sfence, commit_sfence;
   logic ctl_csr_write_en, commit_csr_write_en;
   logic [11:0] ctl_csr_write_addr, commit_csr_write_addr;
   logic [31:0] ctl_csr_write_data, commit_csr_write_data;
   // handler_pending marks the first retirement in a trap handler (RVFI intr).
   // next_pc/next_seq track the architectural PC and retirement order of the
   // next instruction, which an interrupt records in mepc and the flush.
   logic handler_pending;
   logic [31:0] next_pc;
   logic [63:0] next_seq;
   logic [31:0] irq_ip, irq_pending, irq_enabled, irq_deleg;
   logic irq_any, irq_take, wfi_wait, wfi_legal, m_irq_enabled, s_irq_enabled;
   logic [4:0] irq_code;
   logic [31:0] irq_vector;
   // Issue-time consistency checks on the presented instruction. Any failure takes
   // a precise Hardware Error trap (cause 19) at next_pc instead of executing it.
   logic [$bits(riscv_pkg::op)-1:0] op_bits;
   logic op_onehot, op_supported, decode_bad, hw_error;

   assign retire_next_seq = commit_rvfi.order + 1'b1;
   assign forward_alu = state == RETIRE && commit_write_en && commit_write != 0;
   assign alu_rs1 = forward_alu && idu.rs1 == commit_write ? commit_data : rs1_data;
   assign alu_rs2 = forward_alu && idu.rs2 == commit_write ? commit_data : rs2_data;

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
      ctl_supported =
           idu.op.BEQ
         | idu.op.BGE
         | idu.op.BGEU
         | idu.op.BLT
         | idu.op.BLTU
         | idu.op.BNE
         | idu.op.CSRRC
         | idu.op.CSRRCI
         | idu.op.CSRRS
         | idu.op.CSRRSI
         | idu.op.CSRRW
         | idu.op.CSRRWI
         | idu.op.JAL
         | idu.op.JALR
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
      // A presented WFI retires first so mepc points past it.
      irq_take =
           state == IDLE
         && !reset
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
      end else if (idu.addr != next_pc) begin
         hw_ras.valid = 1'b1;
         hw_ras.ait = riscv_pkg::RAS_AIT_EXPECTED_PC;
         hw_ras.addr = next_pc;
         hw_ras.site = riscv_pkg::RAS_SITE_EXU_PC;
      end else if (idu.seq != next_seq) begin
         hw_ras.valid = 1'b1;
         hw_ras.ait = riscv_pkg::RAS_AIT_EXPECTED_SEQ;
         hw_ras.addr = next_seq[31:0];
         hw_ras.site = riscv_pkg::RAS_SITE_EXU_SEQ;
      end
      hw_error = state == IDLE && !reset && !irq_take && idu_vld && hw_ras.valid;

      // Preserve the interrupt and RERI checks. Defer malformed or
      // non-sequential instructions to IDLE, where the normal trap logic runs.
      alu_overlap =
           state == RETIRE
         && commit_alu
         && !reset
         && !(|irq_enabled)
         && alu_supported
         && op_onehot
         && !idu.fault
         && idu.addr == commit_rvfi.pc_wdata
         && idu.seq == retire_next_seq;
      idu_ready =
           alu_overlap
         || (  state == IDLE
            && !reset
            && !irq_take
            && !hw_error
            && !wfi_wait
            && op_supported
            );
      unsupported_instruction =
           state == IDLE
         && !reset
         && !irq_take
         && idu_vld
         && !op_supported;
      alu_vld = idu_vld && idu_ready && alu_supported;
      ctl_vld = idu_vld && idu_ready && ctl_supported;
      lsu_vld = idu_vld && idu_ready && lsu_supported;
      md_vld = idu_vld && idu_ready && md_supported;

      // Retirement record for a multi-cycle operation, captured at issue; the LSU
      // replaces it on completion and mul/div fills in rd_wdata.
      issue_rvfi = '0;
      issue_rvfi.order = idu.seq;
      issue_rvfi.insn = idu.data;
      issue_rvfi.rs1_addr = idu.rs1;
      issue_rvfi.rs2_addr = idu.rs2;
      issue_rvfi.rs1_rdata = rs1_data;
      issue_rvfi.rs2_rdata = rs2_data;
      issue_rvfi.rd_addr = idu.rd;
      issue_rvfi.pc_rdata = idu.addr;
      issue_rvfi.pc_wdata = idu.addr_next;

      // Both units stay busy until they report done, so a wait with neither busy
      // nor done would never end: a Hardware Error trap at the waiting instruction.
      wait_lost = state == WAIT && !lsu_busy && !lsu_done && !md_busy;
      lost_ras = '0;
      lost_ras.valid = wait_lost;
      lost_ras.sev = riscv_pkg::RAS_UEC;
      lost_ras.c = 1'b1;
      lost_ras.pri = 2'd2;
      lost_ras.ec = riscv_pkg::RAS_EC_INTERNAL;
      lost_ras.pc = commit_rvfi.pc_rdata;
      lost_ras.insn = commit_rvfi.insn;
      lost_ras.seq = commit_rvfi.order[31:0];
      lost_ras.unit = riscv_pkg::RAS_UNIT_EXU;
      lost_ras.site = riscv_pkg::RAS_SITE_EXU_LOST;
      lost_ras.detail = {15'b0, wait_md};

      // Architectural side effects are only visible in RETIRE (or INTERRUPT for
      // the trap and flush), so every result commits at a single point.
      register_write_en = state == RETIRE && commit_write_en;
      register_write = commit_write;
      register_write_data = commit_data;
      flush = (state == RETIRE && commit_flush) || state == INTERRUPT;
      flush_addr = commit_flush_addr;
      flush_seq = commit_flush_seq;
      rvfi_valid = '0;
      rvfi = '0;
      rvfi_valid[0] = state == RETIRE;
      rvfi[0] = commit_rvfi;
      rvfi[0].mode = priv;
      rvfi[0].intr = handler_pending;
      trap = commit_trap;
      trap.valid = (state == RETIRE || state == INTERRUPT) && commit_trap.valid;
      mret = state == RETIRE && commit_mret;
      sret = state == RETIRE && commit_sret;
      sfence = state == RETIRE && commit_sfence;
      // Precise events report with their trap; imprecise LSU bus events any time.
      commit_ras_out = commit_ras;
      commit_ras_out.valid = (state == RETIRE || state == INTERRUPT) && commit_ras.valid;
      ras_error = riscv_pkg::ras_merge(commit_ras_out, lsu_bus_ras);
      retire = state == RETIRE && !commit_trap.valid;
      csr_write_en = state == RETIRE && commit_csr_write_en;
      csr_write_addr = commit_csr_write_addr;
      csr_write_data = commit_csr_write_data;
   end

   riscv_exu_alu alu (
      .clock(clock),
      .reset(reset),
      .vld(alu_vld),
      .idu(idu),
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
      .rs1_data(rs1_data),
      .rs2_data(rs2_data),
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
      .rs1_data(rs1_data),
      .rs2_data(rs2_data),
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
      .rs1_data(rs1_data),
      .rs2_data(rs2_data),
      .busy(md_busy),
      .done(md_done),
      .result(md_result)
   );

   always_ff @(posedge clock) begin
      if (reset) begin
         state <= IDLE;
         commit_alu <= 1'b0;
         commit_write_en <= 1'b0;
         commit_flush <= 1'b0;
         commit_write <= '0;
         commit_data <= '0;
         commit_flush_addr <= '0;
         commit_flush_seq <= '0;
         commit_rvfi <= '0;
         commit_trap <= '0;
         commit_ras <= '0;
         commit_mret <= 1'b0;
         commit_sret <= 1'b0;
         commit_sfence <= 1'b0;
         commit_csr_write_en <= 1'b0;
         commit_csr_write_addr <= '0;
         commit_csr_write_data <= '0;
         handler_pending <= 1'b0;
         wait_md <= 1'b0;
         next_pc <= riscv_pkg::RESET_PC;
         next_seq <= '0;
      end else begin
         if (state == RETIRE) begin
            handler_pending <= commit_trap.valid;
            next_pc <= commit_rvfi.pc_wdata;
            next_seq <= retire_next_seq;
            state <= IDLE;
         end
         case (state)
            IDLE, RETIRE:
            // An interrupt traps at next_pc without consuming the presented
            // instruction; the flush discards it and refetches from the vector.
            if (irq_take) begin
               commit_write_en <= 1'b0;
               commit_csr_write_en <= 1'b0;
               commit_mret <= 1'b0;
               commit_sret <= 1'b0;
               commit_sfence <= 1'b0;
               commit_trap.valid <= 1'b1;
               commit_ras.valid <= 1'b0;
               commit_trap.pc <= next_pc;
               commit_trap.cause <= {1'b1, 26'b0, irq_code};
               commit_trap.value <= '0;
               commit_flush <= 1'b1;
               commit_flush_addr <= irq_vector;
               commit_flush_seq <= next_seq;
               state <= INTERRUPT;
            end else if (hw_error) begin
               // Hardware Error trap: epc = next_pc, tval = 0, vector to BASE.
               commit_write_en <= 1'b0;
               commit_csr_write_en <= 1'b0;
               commit_mret <= 1'b0;
               commit_sret <= 1'b0;
               commit_sfence <= 1'b0;
               commit_trap.valid <= 1'b1;
               commit_ras <= hw_ras;
               commit_trap.pc <= next_pc;
               commit_trap.cause <= riscv_pkg::CAUSE_HARDWARE_ERROR;
               commit_trap.value <= '0;
               commit_flush <= 1'b1;
               commit_flush_addr <=
                  riscv_pkg::trap_vector(csr, priv, riscv_pkg::CAUSE_HARDWARE_ERROR);
               commit_flush_seq <= next_seq;
               state <= INTERRUPT;
            end else if (idu_vld && idu_ready) begin
               commit_alu <= alu_vld;
               commit_flush <= 1'b0;
               commit_trap <= '0;
               commit_ras <= '0;
               commit_mret <= 1'b0;
               commit_sret <= 1'b0;
               commit_sfence <= 1'b0;
               commit_csr_write_en <= 1'b0;
               if (alu_vld && alu_done && alu_rvfi_valid) begin
                  commit_write_en <= alu_write_en;
                  commit_write <= alu_write;
                  commit_data <= alu_data;
                  commit_rvfi <= alu_rvfi;
                  state <= RETIRE;
               end else if (ctl_vld && ctl_done && ctl_rvfi_valid) begin
                  commit_write_en <= ctl_write_en;
                  commit_write <= ctl_write;
                  commit_data <= ctl_data;
                  commit_rvfi <= ctl_rvfi;
                  commit_trap <= ctl_trap;
                  commit_ras <= ctl_ras;
                  commit_mret <= ctl_mret;
                  commit_sret <= ctl_sret;
                  commit_sfence <= ctl_sfence;
                  commit_flush <= ctl_flush;
                  commit_flush_addr <= ctl_flush_addr;
                  commit_flush_seq <= ctl_flush_seq;
                  commit_csr_write_en <= ctl_csr_write_en;
                  commit_csr_write_addr <= ctl_csr_write_addr;
                  commit_csr_write_data <= ctl_csr_write_data;
                  state <= RETIRE;
               end else if (lsu_vld) begin
                  commit_rvfi <= issue_rvfi;
                  wait_md <= 1'b0;
                  state <= WAIT;
               end else if (md_vld) begin
                  commit_write_en <= 1'b1;
                  commit_write <= idu.rd;
                  commit_rvfi <= issue_rvfi;
                  wait_md <= 1'b1;
                  state <= WAIT;
               end
            end
            WAIT:
            // The LSU reports traps without a redirect, so a data trap builds
            // the flush to the trap vector base here.
            if (!wait_md && lsu_done && lsu_rvfi_valid) begin
               commit_write_en <= lsu_write_en;
               commit_write <= lsu_write;
               commit_data <= lsu_data;
               commit_rvfi <= lsu_rvfi;
               commit_trap <= lsu_trap;
               commit_ras <= lsu_ras;
               commit_flush <= lsu_trap.valid;
               commit_flush_addr <= riscv_pkg::trap_vector(csr, priv, lsu_trap.cause);
               commit_flush_seq <= lsu_rvfi.order + 1'b1;
               if (lsu_trap.valid)
                  commit_rvfi.pc_wdata <= riscv_pkg::trap_vector(csr, priv, lsu_trap.cause);
               state <= RETIRE;
            end else if (wait_md && md_done) begin
               commit_data <= md_result;
               commit_rvfi.rd_wdata <= commit_write != 0 ? md_result : 32'b0;
               state <= RETIRE;
            end else if (wait_lost) begin
               // Like an LSU lost response: a Hardware Error trap at the waiting
               // instruction (mtval = 0) that writes no register.
               commit_write_en <= 1'b0;
               commit_trap.valid <= 1'b1;
               commit_trap.pc <= commit_rvfi.pc_rdata;
               commit_trap.cause <= riscv_pkg::CAUSE_HARDWARE_ERROR;
               commit_trap.value <= '0;
               commit_ras <= lost_ras;
               commit_flush <= 1'b1;
               commit_flush_addr <=
                  riscv_pkg::trap_vector(csr, priv, riscv_pkg::CAUSE_HARDWARE_ERROR);
               commit_flush_seq <= commit_rvfi.order + 1'b1;
               commit_rvfi.trap <= 1'b1;
               commit_rvfi.rd_addr <= '0;
               commit_rvfi.pc_wdata <=
                  riscv_pkg::trap_vector(csr, priv, riscv_pkg::CAUSE_HARDWARE_ERROR);
               state <= RETIRE;
            end
            INTERRUPT: begin
               handler_pending <= 1'b1;
               next_pc <= commit_flush_addr;
               state <= IDLE;
            end
            default: state <= IDLE;
         endcase
      end
   end
endmodule
