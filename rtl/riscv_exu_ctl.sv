// Branches, jumps, serialized fences, Zicsr, WFI, trap return, and synchronous
// instruction exceptions.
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
   output riscv_pkg::ras_error_t ras_error,
   output logic mret,
   output logic csr_write_en,
   output logic [11:0] csr_write_addr,
   output logic [31:0] csr_write_data
);
   localparam logic [1:0] PRIV_M = 2'b11;

   logic branch_taken;
   logic [31:0] target;
   logic csr_op, csr_imm, csr_writes, csr_legal;
   logic [11:0] csr_addr;
   logic [31:0] csr_source, csr_old;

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

      csr_imm = idu.op.CSRRWI || idu.op.CSRRSI || idu.op.CSRRCI;
      csr_op = csr_imm || idu.op.CSRRW || idu.op.CSRRS || idu.op.CSRRC;
      csr_addr = idu.data[31:20];
      csr_source = csr_imm ? {27'b0, idu.data[19:15]} : rs1_data;
      // CSRRS/CSRRC with x0 or a zero immediate read without writing.
      csr_writes = idu.op.CSRRW || idu.op.CSRRWI || idu.data[19:15] != 0;
      csr_legal = riscv_csr_pkg::csr_access_legal(csr_addr, PRIV_M, csr_writes);
      csr_old = riscv_csr_pkg::csr_read(csr, csr_addr);

      done = vld && !reset;
      rvfi_valid = done;
      register_write_en = done && (idu.op.JAL || idu.op.JALR || csr_op) && idu.rd != 0;
      register_write = register_write_en ? idu.rd : 5'b0;
      register_write_data = '0;
      if (register_write_en) register_write_data = csr_op ? csr_old : idu.addr_next;
      csr_write_en = done && csr_op && csr_writes && csr_legal;
      csr_write_addr = csr_addr;
      csr_write_data = csr_source;
      if (idu.op.CSRRS || idu.op.CSRRSI) csr_write_data = csr_old | csr_source;
      if (idu.op.CSRRC || idu.op.CSRRCI) csr_write_data = csr_old & ~csr_source;
      flush = done && (branch_taken || idu.op.JAL || idu.op.JALR);
      flush_addr = target;
      flush_seq = idu.seq + 1'b1;
      // FENCE.I discards prefetched instructions so later fetches observe stores.
      if (done && idu.op.FENCE_I) begin
         flush = 1'b1;
         flush_addr = idu.addr_next;
      end
      // Machine mode is the only privilege level, so MRET is always legal.
      mret = done && idu.op.MRET;
      if (mret) begin
         flush = 1'b1;
         flush_addr = csr.mepc;
      end
      trap = '0;
      ras_error = '0;
      if (done && (idu.op.ECALL || idu.op.EBREAK || idu.op.ILLEGAL || idu.fault
         || (csr_op && !csr_legal))
      ) begin
         trap.valid = 1'b1;
         trap.pc = idu.addr;
         // A fetch fault takes priority because the instruction bits are invalid.
         if (idu.fault) begin
            trap.cause = 32'd1;
            trap.value = idu.fault_addr;
            ras_error = riscv_pkg::bus_ras(idu.fault_error, riscv_pkg::RAS_UNIT_IFU_BUS, 1'b1,
               1'b0, idu.fault_addr);
            ras_error.pc = idu.addr;
            ras_error.seq = idu.seq[31:0];
         end else if (idu.op.ILLEGAL || csr_op) begin
            trap.cause = 32'd2;
            trap.value = idu.data;
         end else if (idu.op.EBREAK) begin
            trap.cause = 32'd3;
            trap.value = idu.addr;
         end else begin
            trap.cause = 32'd11;
         end
         register_write_en = 1'b0;
         register_write = '0;
         register_write_data = '0;
         csr_write_en = 1'b0;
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
