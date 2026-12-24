// Branches, jumps, serialized fences, trap return, and synchronous instruction exceptions.
module riscv_exu_ctl (
   input logic clock,
   input logic reset,
   input riscv_pkg::csr_t csr,
   input logic vld,
   input riscv_pkg::idu_t idu,
   input logic [31:0] rs1_data,
   input logic [31:0] rs2_data,
   output logic register_write_en,
   output logic [4:0] register_write,
   output logic [31:0] register_write_data,
   output logic done,
   output logic flush,
   output logic [31:0] flush_addr,
   output logic [63:0] flush_seq,
   output logic rvfi_valid,
   output riscv_pkg::rvfi_t rvfi,
   output riscv_pkg::trap_t trap,
   output logic mret
);
   logic branch_taken;
   logic [31:0] target;

   always_comb begin
      branch_taken =
           (idu.op.BEQ && rs1_data == rs2_data)
         | (idu.op.BNE && rs1_data != rs2_data)
         | (idu.op.BLT && $signed(rs1_data) < $signed(rs2_data))
         | (idu.op.BGE && $signed(rs1_data) >= $signed(rs2_data))
         | (idu.op.BLTU && rs1_data < rs2_data)
         | (idu.op.BGEU && rs1_data >= rs2_data);
      target = idu.addr + idu.immed;
      if (idu.op.JALR) target = (rs1_data + idu.immed) & 32'hfffffffe;

      done = vld && !reset;
      rvfi_valid = done;
      register_write_en = done && (idu.op.JAL || idu.op.JALR) && idu.rd != 0;
      register_write = register_write_en ? idu.rd : 5'b0;
      register_write_data = register_write_en ? idu.addr_next : 32'b0;
      flush = done && (branch_taken || idu.op.JAL || idu.op.JALR);
      flush_addr = target;
      flush_seq = idu.seq + 1'b1;
      // Machine mode is the only privilege level, so MRET is always legal.
      mret = done && idu.op.MRET;
      if (mret) begin
         flush = 1'b1;
         flush_addr = csr.mepc;
      end
      trap = '0;
      if (done && (idu.op.ECALL || idu.op.EBREAK || idu.op.ILLEGAL)) begin
         trap.valid = 1'b1;
         trap.pc = idu.addr;
         if (idu.op.ILLEGAL) begin
            trap.cause = 32'd2;
            trap.value = idu.data;
         end else if (idu.op.EBREAK) begin
            trap.cause = 32'd3;
            trap.value = idu.addr;
         end else begin
            trap.cause = 32'd11;
         end
         flush = 1'b1;
         // All synchronous exceptions use BASE, including when mtvec is vectored.
         flush_addr = {csr.mtvec.BASE, 2'b00};
      end

      rvfi = '0;
      rvfi.order = idu.seq;
      rvfi.insn = idu.data;
      rvfi.trap = trap.valid;
      rvfi.rs1_addr = idu.rs1;
      rvfi.rs2_addr = idu.rs2;
      rvfi.rs1_rdata = rs1_data;
      rvfi.rs2_rdata = rs2_data;
      rvfi.rd_addr = register_write;
      rvfi.rd_wdata = register_write_data;
      rvfi.pc_rdata = idu.addr;
      rvfi.pc_wdata = flush ? flush_addr : idu.addr_next;
   end
endmodule : riscv_exu_ctl
