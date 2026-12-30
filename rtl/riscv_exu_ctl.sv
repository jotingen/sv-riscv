// Branches, jumps, serialized fences, Zicsr, WFI, trap returns, SFENCE.VMA, and
// synchronous instruction exceptions, with M/S/U privilege checks.
module riscv_exu_ctl #(
   parameter bit FPU = 0
) (
   input logic clock,
   input logic reset,
   input riscv_pkg::csr_t csr,
   input logic [1:0] priv,
   input logic seip_external,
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
   output logic sret,
   output logic sfence,
   output logic csr_write_en,
   output logic [11:0] csr_write_addr,
   output logic [31:0] csr_write_data
);
   import riscv_pkg::PRIV_M, riscv_pkg::PRIV_S, riscv_pkg::PRIV_U;

   logic branch_taken;
   logic [31:0] target;
   logic csr_op, csr_imm, csr_writes, csr_legal, counter_enabled, stimecmp_enabled, privileged_illegal;
   logic [11:0] csr_addr;
   logic [31:0] csr_source, csr_old, csr_value, mcounteren, scounteren;

   // Branch resolution
   assign branch_taken =
        (idu.op.BEQ && rs1_data == rs2_data)
      | (idu.op.BNE && rs1_data != rs2_data)
      | (idu.op.BLT && $signed(rs1_data) < $signed(rs2_data))
      | (idu.op.BGE && $signed(rs1_data) >= $signed(rs2_data))
      | (idu.op.BLTU && rs1_data < rs2_data)
      | (idu.op.BGEU && rs1_data >= rs2_data);
   assign target =
        idu.op.JALR === 1'b1
      ? (rs1_data + idu.immed) & 32'hfffffffe
      : idu.addr + idu.immed;

   // CSR access and privilege checks
   assign csr_imm = idu.op.CSRRWI || idu.op.CSRRSI || idu.op.CSRRCI;
   assign csr_op = csr_imm || idu.op.CSRRW || idu.op.CSRRS || idu.op.CSRRC;
   assign csr_addr = idu.data[31:20];
   assign csr_source = csr_imm ? {27'b0, idu.data[19:15]} : rs1_data;
   // CSRRS/CSRRC with x0 or a zero immediate read without writing.
   assign csr_writes = idu.op.CSRRW || idu.op.CSRRWI || idu.data[19:15] != 0;
   // cycle/time/instret and their high halves are gated by mcounteren in S
   // mode and by both counter-enable registers in U mode.
   assign mcounteren = csr.mcounteren;
   assign scounteren = csr.scounteren;
   assign counter_enabled =
        csr_addr[11:8] != 4'hC || csr_addr[6:2] != 0 || priv == PRIV_M
      || (mcounteren[csr_addr[4:0]] && (priv == PRIV_S || scounteren[csr_addr[4:0]]));
   assign stimecmp_enabled =
        priv == PRIV_M
      || (csr_addr != riscv_csr_pkg::CSR_ADDR_STIMECMP && csr_addr != riscv_csr_pkg::CSR_ADDR_STIMECMPH)
      || (csr.menvcfgh.STCE && csr.mcounteren.TM);
   assign csr_legal =
        riscv_csr_pkg::csr_access_legal(csr_addr, priv, csr_writes)
      && counter_enabled
      && stimecmp_enabled
      && (  csr_addr != riscv_csr_pkg::CSR_ADDR_FFLAGS && csr_addr != riscv_csr_pkg::CSR_ADDR_FRM
         && csr_addr != riscv_csr_pkg::CSR_ADDR_FCSR
         || (FPU && csr.mstatus.FS != 0)
         )
      &&!(csr_addr == riscv_csr_pkg::CSR_ADDR_SATP && priv == PRIV_S && csr.mstatus.TVM);
   assign csr_old = riscv_csr_pkg::csr_read(csr, csr_addr);
   always_comb begin
      // The external S interrupt line is visible in mip/sip.SEIP but read-modify-
      // write instructions only update the software-writable bit.
      csr_value = csr_old;
      if (csr_addr == riscv_csr_pkg::CSR_ADDR_MIP || csr_addr == riscv_csr_pkg::CSR_ADDR_SIP)
         csr_value[9] = csr_old[9] | seip_external;
      if (csr_addr == riscv_csr_pkg::CSR_ADDR_SIE || csr_addr == riscv_csr_pkg::CSR_ADDR_SIP)
         csr_value &= csr.mideleg;
   end

   // MRET needs M mode; SRET, SFENCE.VMA, and WFI need at least S mode, and
   // mstatus.TSR/TVM/TW trap them from S mode.
   assign privileged_illegal =
        (idu.op.MRET && priv != PRIV_M)
      || (idu.op.SRET && (priv == PRIV_U || (priv == PRIV_S && csr.mstatus.TSR)))
      || (idu.op.SFENCE_VMA && (priv == PRIV_U || (priv == PRIV_S && csr.mstatus.TVM)))
      || (idu.op.WFI && (priv == PRIV_U || (priv == PRIV_S && csr.mstatus.TW)));

   // -------------------------------
   // Writeback, redirects, and traps
   // -------------------------------
   assign done = vld;
   assign rvfi_valid = done;
   assign csr_write_addr = csr_addr;
   assign flush_seq = idu.seq + 1'b1;
   always_comb begin
      register_write_en = done && (idu.op.JAL || idu.op.JALR || csr_op) && idu.rd != 0;
      register_write = register_write_en ? idu.rd : 5'b0;
      register_write_data = '0;
      if (register_write_en)
         register_write_data =
              csr_op
            ? (csr_legal ? csr_value : '0)
            : idu.addr_next;
      csr_write_en = done && csr_op && csr_writes && csr_legal;
      csr_write_data = csr_source;
      if (idu.op.CSRRS || idu.op.CSRRSI) csr_write_data = csr_old | csr_source;
      if (idu.op.CSRRC || idu.op.CSRRCI) csr_write_data = csr_old & ~csr_source;
      if (csr_addr == riscv_csr_pkg::CSR_ADDR_SIE || csr_addr == riscv_csr_pkg::CSR_ADDR_SIP)
         csr_write_data = (csr_write_data & csr.mideleg) | (csr_old & ~csr.mideleg);
      flush = done && (branch_taken || idu.op.JAL || idu.op.JALR);
      flush_addr = target;
      // FENCE.I and SFENCE.VMA discard prefetched instructions so later fetches
      // observe stores and new translations.
      sfence = done && idu.op.SFENCE_VMA;
      if (done && (idu.op.FENCE_I || idu.op.SFENCE_VMA)) begin
         flush = 1'b1;
         flush_addr = idu.addr_next;
      end
      if (csr_write_en && csr_addr == riscv_csr_pkg::CSR_ADDR_SATP) begin
         flush = 1'b1;
         flush_addr = idu.addr_next;
      end
      mret = done && idu.op.MRET;
      if (mret) begin
         flush = 1'b1;
         flush_addr = csr.mepc;
      end
      sret = done && idu.op.SRET;
      if (sret) begin
         flush = 1'b1;
         flush_addr = csr.sepc;
      end
      // Exception priority and hardware-error record
      trap = '0;
      ras_error = '0;
      if (done && (idu.op.ECALL || idu.op.EBREAK || idu.op.ILLEGAL || idu.fault
         || (csr_op && !csr_legal) || privileged_illegal)
      ) begin
         trap.valid = 1'b1;
         trap.pc = idu.addr;
         // A fetch fault takes priority because the instruction bits are invalid.
         if (idu.fault && idu.fault_page) begin
            trap.cause = riscv_pkg::CAUSE_FETCH_PAGE_FAULT;
            trap.value = idu.fault_addr;
         end else if (idu.fault) begin
            trap.cause = 32'd1;
            trap.value = idu.fault_addr;
            ras_error =
               riscv_pkg::bus_ras(idu.fault_error, riscv_pkg::RAS_UNIT_IFU_BUS, 1'b1,
                  1'b0, idu.fault_addr);
            ras_error.pc = idu.addr;
            ras_error.seq = idu.seq[31:0];
         end else if (idu.op.ILLEGAL || csr_op || privileged_illegal) begin
            trap.cause = 32'd2;
            trap.value = idu.data;
         end else if (idu.op.EBREAK) begin
            trap.cause = 32'd3;
            trap.value = idu.addr;
         end else begin
            // Environment call from U (8), S (9), or M (11) mode.
            trap.cause = priv == PRIV_M ? 32'd11 : {30'd2, priv};
         end
         register_write_en = 1'b0;
         register_write = '0;
         // register_write_data is not gated by the full trap condition: the PRF
         // writes it under wb.valid alone and the trap flush frees the
         // destination, so only the illegal-CSR case (above) must hide data.
         // Gating it here put the whole trap decode ahead of the PRF write mux.
         csr_write_en = 1'b0;
         mret = 1'b0;
         sret = 1'b0;
         sfence = 1'b0;
         flush = 1'b1;
         // Synchronous exceptions always use the vector base.
         flush_addr = riscv_pkg::trap_vector(csr, priv, trap.cause);
      end

   end

   // Retirement record
   always_comb begin
      rvfi = '0;
      rvfi.order = idu.seq;
      rvfi.insn = idu.data;
      rvfi.trap = trap.valid;
      rvfi.mode = priv;
      rvfi.rs1_addr = idu.rs1;
      rvfi.rs2_addr = idu.rs2;
      rvfi.rs1_rdata = rs1_data;
      rvfi.rs2_rdata = rs2_data;
      rvfi.rd_addr = register_write;
      rvfi.rd_wdata = register_write_en ? register_write_data : '0;
      rvfi.pc_rdata = idu.addr;
      rvfi.pc_wdata = flush ? flush_addr : idu.addr_next;
   end
endmodule : riscv_exu_ctl