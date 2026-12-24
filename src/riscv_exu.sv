// Dispatch decoded instructions to execution units and collect their results.
import wishbone_pkg::*;
import riscv_pkg::*;

module riscv_exu (
    input logic clock,
    input logic reset,

    input wishbone_pkg::bus_rsp_t bus_rsp,
    output wishbone_pkg::bus_req_t bus_req,
    output logic bus_fault,

    input riscv_pkg::csr_t csr,

    input logic            idu_vld,
    input riscv_pkg::idu_t idu,

    input logic [31:0][31:0] register,
    input logic [31:0] register_locked,

    output logic [riscv_pkg::REGISTER_PORTS-1:0]      register_lock_en,
    output logic [riscv_pkg::REGISTER_PORTS-1:0][4:0] register_lock,

    output logic [riscv_pkg::REGISTER_PORTS-1:0]       register_write_en,
    output logic [riscv_pkg::REGISTER_PORTS-1:0][ 4:0] register_write,
    output logic [riscv_pkg::REGISTER_PORTS-1:0][31:0] register_write_data,

    output logic hold,

    output logic flush,
    output logic [31:0] flush_addr,
    output logic [63:0] flush_seq,

    output logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid,
    output riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi
);

   logic alu_vld;
   logic alu_done;

   logic ctl_vld;
   logic ctl_done;

   logic lsu_vld;
   logic lsu_done;
   logic lsu_busy;

   //Based on idu op, determine what block should process and if it can
   always_comb begin
      hold = lsu_busy | (idu_vld & idu.op.LW);
      alu_vld = '0;
      ctl_vld = '0;
      lsu_vld = '0;
      register_lock_en = '0;

      if (idu_vld) begin
         if(  idu.op.ADD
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
            | idu.op.XORI )
            if (alu_vld & ~alu_done) begin
               hold = '1;
            end else begin
               alu_vld = '1;
               if (idu.rd_used) begin
                  register_lock_en[0]   = '1;
                  register_lock[0][4:0] = idu.rd[4:0];
               end
            end

         if(  idu.op.BEQ
            | idu.op.BGE
            | idu.op.BGEU
            | idu.op.BLT
            | idu.op.BLTU
            | idu.op.BNE
            | idu.op.EBREAK
            | idu.op.ECALL
            | idu.op.FENCE
            | idu.op.JAL
            | idu.op.JALR
            | idu.op.ILLEGAL )
            if (ctl_vld & ~ctl_done) begin
               hold = '1;
            end else begin
               ctl_vld = '1;
               if (idu.rd_used) begin
                  register_lock_en[1]   = '1;
                  register_lock[1][4:0] = idu.rd[4:0];
               end
            end

         if(  idu.op.LW )
            if (lsu_vld & ~lsu_done) begin
               hold = '1;
            end else begin
               lsu_vld = '1;
               if (idu.rd_used) begin
                  register_lock_en[2]   = '1;
                  register_lock[2][4:0] = idu.rd[4:0];
               end
            end
      end
   end

   riscv_exu_alu riscv_exu_alu (
       .clock(clock),
       .reset(reset),

       .vld(alu_vld),
       .idu(idu),

       .rs1_data(register[idu.rs1][31:0]),
       .rs2_data(register[idu.rs2][31:0]),

       .register_write_en  (register_write_en[0]),
       .register_write     (register_write[0][4:0]),
       .register_write_data(register_write_data[0][31:0]),

       .done(alu_done),

       .rvfi_valid(rvfi_valid[0]),
       .rvfi      (rvfi[0])
   );

   riscv_exu_ctl riscv_exu_ctl (
       .clock(clock),
       .reset(reset),

       .csr(csr),

       .vld(ctl_vld),
       .idu(idu),

       .rs1_data(register[idu.rs1][31:0]),
       .rs2_data(register[idu.rs2][31:0]),

       .register_write_en  (register_write_en[1]),
       .register_write     (register_write[1][4:0]),
       .register_write_data(register_write_data[1][31:0]),

       .done(ctl_done),

       .flush(flush),
       .flush_addr(flush_addr[31:0]),
       .flush_seq(flush_seq[63:0]),

       .rvfi_valid(rvfi_valid[1]),
       .rvfi      (rvfi[1])
   );

   riscv_wishbone_lsu riscv_exu_lsu (
       .clock(clock),
       .reset(reset),

       .bus_rsp(bus_rsp),
       .bus_req(bus_req),
       .bus_fault(bus_fault),

       .idu_vld(lsu_vld),
       .idu(idu),

       .rs1_data(register[idu.rs1][31:0]),
       .rs2_data(register[idu.rs2][31:0]),

       .register_write_en  (register_write_en[2]),
       .register_write     (register_write[2][4:0]),
       .register_write_data(register_write_data[2][31:0]),

       .busy(lsu_busy),
       .done(lsu_done),

       .rvfi_valid(rvfi_valid[2]),
       .rvfi      (rvfi[2])
   );



endmodule : riscv_exu
