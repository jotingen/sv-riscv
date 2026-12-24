// In-order execution, hazard serialization, and single-point retirement.
module riscv_exu (
   input logic clock,
   input logic reset,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   output logic bus_fault,
   input riscv_pkg::csr_t csr,
   output riscv_pkg::trap_t trap,
   output logic mret,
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
   typedef enum logic [1:0] {
      IDLE,
      WAIT_LSU,
      RETIRE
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
   logic ctl_mret, commit_mret;
   logic handler_pending;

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
         | idu.op.JAL
         | idu.op.JALR
         | idu.op.ECALL
         | idu.op.EBREAK
         | idu.op.FENCE
         | idu.op.MRET
         | idu.op.ILLEGAL;
      lsu_supported =
           idu.op.LB | idu.op.LBU | idu.op.LH | idu.op.LHU | idu.op.LW
         | idu.op.SB | idu.op.SH | idu.op.SW;

      idu_ready =
           state == IDLE
         && !reset
         && (alu_supported || ctl_supported || lsu_supported);
      unsupported_instruction =
           state == IDLE
         && !reset
         && idu_vld
         && !(alu_supported || ctl_supported || lsu_supported);
      alu_vld = idu_vld && idu_ready && alu_supported;
      ctl_vld = idu_vld && idu_ready && ctl_supported;
      lsu_vld = idu_vld && idu_ready && lsu_supported;

      register_write_en = state == RETIRE && commit_write_en;
      register_write = commit_write;
      register_write_data = commit_data;
      flush = state == RETIRE && commit_flush;
      flush_addr = commit_flush_addr;
      flush_seq = commit_flush_seq;
      rvfi_valid = '0;
      rvfi = '0;
      rvfi_valid[0] = state == RETIRE;
      rvfi[0] = commit_rvfi;
      rvfi[0].mode = 2'b11;
      rvfi[0].intr = handler_pending;
      trap = commit_trap;
      trap.valid = state == RETIRE && commit_trap.valid;
      mret = state == RETIRE && commit_mret;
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
      .mret(ctl_mret)
   );
   riscv_exu_lsu riscv_exu_lsu (
      .clock(clock),
      .reset(reset),
      .bus_rsp(bus_rsp),
      .bus_req(bus_req),
      .bus_fault(bus_fault),
      .idu_vld(lsu_vld),
      .idu(idu),
      .rs1_data(rs1_data),
      .rs2_data(rs2_data),
      .register_write_en(lsu_write_en),
      .register_write(lsu_write),
      .register_write_data(lsu_data),
      .busy(lsu_busy),
      .done(lsu_done),
      .rvfi_valid(lsu_rvfi_valid),
      .rvfi(lsu_rvfi),
      .trap(lsu_trap)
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
         commit_mret <= 1'b0;
         handler_pending <= 1'b0;
      end else begin
         case (state)
            IDLE:
            if (idu_vld && idu_ready) begin
               commit_flush <= 1'b0;
               commit_trap <= '0;
               commit_mret <= 1'b0;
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
                  commit_mret <= ctl_mret;
                  commit_flush <= ctl_flush;
                  commit_flush_addr <= ctl_flush_addr;
                  commit_flush_seq <= ctl_flush_seq;
                  state <= RETIRE;
               end else if (lsu_vld) begin
                  state <= WAIT_LSU;
               end
            end
            WAIT_LSU:
            if (lsu_done && lsu_rvfi_valid) begin
               commit_write_en <= lsu_write_en;
               commit_write <= lsu_write;
               commit_data <= lsu_data;
               commit_rvfi <= lsu_rvfi;
               commit_trap <= lsu_trap;
               commit_flush <= lsu_trap.valid;
               commit_flush_addr <= {csr.mtvec.BASE, 2'b00};
               commit_flush_seq <= lsu_rvfi.order + 1'b1;
               if (lsu_trap.valid) commit_rvfi.pc_wdata <= {csr.mtvec.BASE, 2'b00};
               state <= RETIRE;
            end
            RETIRE: begin
               handler_pending <= commit_trap.valid;
               state <= IDLE;
            end
            default: state <= IDLE;
         endcase
      end
   end
endmodule
