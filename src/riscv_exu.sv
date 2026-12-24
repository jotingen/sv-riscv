// In-order execution, hazard serialization, interrupt and Hardware Error trap entry,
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
   output riscv_pkg::trap_t trap,
   output riscv_pkg::ras_error_t ras_error,
   output logic mret,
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
   // results go straight to RETIRE, while LSU operations wait in WAIT_LSU. RETIRE
   // and INTERRUPT each last one cycle and present the latched commit_* results.
   typedef enum logic [1:0] {
      IDLE,
      WAIT_LSU,
      RETIRE,
      INTERRUPT
   } state_t;
   state_t state;
   logic alu_vld, ctl_vld, lsu_vld;
   logic alu_supported, ctl_supported, lsu_supported;
   logic alu_done, ctl_done, lsu_done, lsu_busy;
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
   logic ctl_mret, commit_mret;
   logic ctl_csr_write_en, commit_csr_write_en;
   logic [11:0] ctl_csr_write_addr, commit_csr_write_addr;
   logic [31:0] ctl_csr_write_data, commit_csr_write_data;
   // handler_pending marks the first retirement in a trap handler (RVFI intr).
   // next_pc/next_seq track the architectural PC and retirement order of the
   // next instruction, which an interrupt records in mepc and the flush.
   logic handler_pending;
   logic [31:0] next_pc;
   logic [63:0] next_seq;
   logic [2:0] irq_pending;
   logic irq_any, irq_take, wfi_wait;
   logic [4:0] irq_code;
   logic [31:0] irq_vector;
   // Issue-time consistency checks on the presented instruction. Any failure takes
   // a precise Hardware Error trap (cause 19) at next_pc instead of executing it.
   logic [$bits(riscv_pkg::op)-1:0] op_bits;
   logic op_onehot, op_supported, decode_bad, hw_error;

   always_comb begin
      alu_supported =
           idu.op.ADD
         | idu.op.ADDI
         | idu.op.AND
         | idu.op.ANDI
         | idu.op.AUIPC
         | idu.op.DIV
         | idu.op.DIVU
         | idu.op.LUI
         | idu.op.MUL
         | idu.op.MULH
         | idu.op.MULHSU
         | idu.op.MULHU
         | idu.op.OR
         | idu.op.ORI
         | idu.op.REM
         | idu.op.REMU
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

      // Priority is MEI, MSI, then MTI. Interrupts are taken between instructions.
      irq_pending =
         {
            csr.mip.MEIP && csr.mie.MEIE,
            csr.mip.MSIP && csr.mie.MSIE,
            csr.mip.MTIP && csr.mie.MTIE
         };
      irq_any = |irq_pending;
      irq_code = irq_pending[2] ? 5'd11 : irq_pending[1] ? 5'd3 : 5'd7;
      irq_vector = {csr.mtvec.BASE, 2'b00};
      if (csr.mtvec.MODE == 1) irq_vector = irq_vector + {25'b0, irq_code, 2'b00};
      // WFI waits for any enabled interrupt, even with mstatus.MIE clear, then retires
      // so a taken interrupt records the following instruction in mepc.
      wfi_wait = idu.op.WFI && !idu.fault && !irq_any;
      // A presented WFI retires first so mepc points past it.
      irq_take =
           state == IDLE
         && !reset
         && csr.mstatus.MIE
         && irq_any
         && !(idu_vld && idu.op.WFI && !idu.fault);

      op_bits = idu.op;
      op_onehot = op_bits != 0 && (op_bits & (op_bits - 1'b1)) == 0;
      op_supported = alu_supported || ctl_supported || lsu_supported;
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

      idu_ready =
           state == IDLE
         && !reset
         && !irq_take
         && !hw_error
         && !wfi_wait
         && (alu_supported || ctl_supported || lsu_supported);
      unsupported_instruction =
           state == IDLE
         && !reset
         && !irq_take
         && idu_vld
         && !(alu_supported || ctl_supported || lsu_supported);
      alu_vld = idu_vld && idu_ready && alu_supported;
      ctl_vld = idu_vld && idu_ready && ctl_supported;
      lsu_vld = idu_vld && idu_ready && lsu_supported;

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
      rvfi[0].mode = 2'b11;
      rvfi[0].intr = handler_pending;
      trap = commit_trap;
      trap.valid = (state == RETIRE || state == INTERRUPT) && commit_trap.valid;
      mret = state == RETIRE && commit_mret;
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
      .rs1_data(rs1_data),
      .rs2_data(rs2_data),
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
      .idu_vld(lsu_vld),
      .idu(idu),
      .rs1_data(rs1_data),
      .rs2_data(rs2_data),
      .reservation_clear(trap.valid || mret),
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

   always_ff @(posedge clock) begin
      if (reset) begin
         state <= IDLE;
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
         commit_csr_write_en <= 1'b0;
         commit_csr_write_addr <= '0;
         commit_csr_write_data <= '0;
         handler_pending <= 1'b0;
         next_pc <= riscv_pkg::RESET_PC;
         next_seq <= '0;
      end else begin
         case (state)
            IDLE:
            // An interrupt traps at next_pc without consuming the presented
            // instruction; the flush discards it and refetches from the vector.
            if (irq_take) begin
               commit_write_en <= 1'b0;
               commit_csr_write_en <= 1'b0;
               commit_mret <= 1'b0;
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
               // Hardware Error trap: mepc = next_pc, mtval = 0, vector to BASE.
               commit_write_en <= 1'b0;
               commit_csr_write_en <= 1'b0;
               commit_mret <= 1'b0;
               commit_trap.valid <= 1'b1;
               commit_ras <= hw_ras;
               commit_trap.pc <= next_pc;
               commit_trap.cause <= riscv_pkg::CAUSE_HARDWARE_ERROR;
               commit_trap.value <= '0;
               commit_flush <= 1'b1;
               commit_flush_addr <= {csr.mtvec.BASE, 2'b00};
               commit_flush_seq <= next_seq;
               state <= INTERRUPT;
            end else if (idu_vld && idu_ready) begin
               commit_flush <= 1'b0;
               commit_trap <= '0;
               commit_ras <= '0;
               commit_mret <= 1'b0;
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
                  commit_flush <= ctl_flush;
                  commit_flush_addr <= ctl_flush_addr;
                  commit_flush_seq <= ctl_flush_seq;
                  commit_csr_write_en <= ctl_csr_write_en;
                  commit_csr_write_addr <= ctl_csr_write_addr;
                  commit_csr_write_data <= ctl_csr_write_data;
                  state <= RETIRE;
               end else if (lsu_vld) begin
                  state <= WAIT_LSU;
               end
            end
            WAIT_LSU:
            // The LSU reports traps without a redirect, so a data trap builds
            // the flush to the mtvec base here.
            if (lsu_done && lsu_rvfi_valid) begin
               commit_write_en <= lsu_write_en;
               commit_write <= lsu_write;
               commit_data <= lsu_data;
               commit_rvfi <= lsu_rvfi;
               commit_trap <= lsu_trap;
               commit_ras <= lsu_ras;
               commit_flush <= lsu_trap.valid;
               commit_flush_addr <= {csr.mtvec.BASE, 2'b00};
               commit_flush_seq <= lsu_rvfi.order + 1'b1;
               if (lsu_trap.valid) commit_rvfi.pc_wdata <= {csr.mtvec.BASE, 2'b00};
               state <= RETIRE;
            end
            RETIRE: begin
               handler_pending <= commit_trap.valid;
               next_pc <= commit_rvfi.pc_wdata;
               next_seq <= commit_rvfi.order + 1'b1;
               state <= IDLE;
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
