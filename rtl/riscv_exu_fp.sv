// One floating-point instruction at a time, at the head of the ROB.
module riscv_exu_fp (
   input logic clock, reset, start, retire,
   input riscv_pkg::idu_t idu,
   input logic [31:0] rs1_data,
   input riscv_pkg::csr_t csr,
   input logic [1:0] priv,
   output logic busy, done, commit,
   output logic [4:0] commit_flags,
   output riscv_pkg::rvfi_t rvfi,
   output riscv_pkg::trap_t trap,
   output riscv_pkg::ras_error_t ras,
   output logic mem_start,
   output riscv_pkg::idu_t mem_idu,
   output logic [31:0] mem_addr, mem_rs1, mem_wdata,
   input logic mem_busy, mem_done,
   input riscv_pkg::rvfi_t mem_rvfi,
   input riscv_pkg::trap_t mem_trap,
   input riscv_pkg::ras_error_t mem_ras
);
   import riscv_pkg::*;

   typedef enum logic [2:0] {IDLE, PREPARE, ARITH, MEM_REQ, MEM_WAIT, REPORT, RETIRE} state_t;
   state_t state;
   fp_dec_t decoded, operation;
   riscv_pkg::idu_t pending_idu;
   logic [63:0] registers[32];
   logic [63:0] src_a, src_b, src_c, result, arith_value;
   logic [4:0] arith_flags, flags;
   logic [31:0] int_operand, address, mem_low;
   logic [2:0] rounding, mode;
   logic high_beat, memory_op, invalid, misaligned, arith_done;
   logic [3:0] rmask, wmask;

   assign decoded = decode_fp(idu.data);
   assign busy = state != IDLE;
   assign done = state == REPORT;
   assign commit = state == RETIRE && retire;
   assign commit_flags = flags;
   assign memory_op = operation.op == FP_LOAD || operation.op == FP_STORE;
   assign invalid = csr.mstatus.FS == 0 || (operation.rounds && rounding > 4);
   assign misaligned = |address[1:0] || (operation.wide && address[2]);
   assign mem_start = state == MEM_REQ;
   assign mem_addr = high_beat ? address + 32'd4 : address;
   assign mem_rs1 = int_operand;
   assign mem_wdata = high_beat ? src_b[63:32] : src_b[31:0];
   always_comb begin
      mem_idu = pending_idu;
      mem_idu.op = '0;
      mem_idu.op.LW = operation.op == FP_LOAD;
      mem_idu.op.SW = operation.op == FP_STORE;
   end

   riscv_fp_arithmetic arithmetic (
      .clock(clock), .reset(reset), .start(state == PREPARE && !invalid && !memory_op),
      .op(operation.op), .wide(operation.wide), .rm(rounding), .mode(mode),
      .a(src_a), .b(src_b), .c(src_c), .int_value(int_operand),
      .done(arith_done), .value(arith_value), .flags(arith_flags)
   );

   always_comb begin
      rvfi = '0;
      rvfi.order = pending_idu.seq;
      rvfi.insn = pending_idu.data;
      rvfi.trap = trap.valid;
      rvfi.rs1_addr = pending_idu.rs1;
      rvfi.rs1_rdata = pending_idu.rs1 == 0 ? '0 : int_operand;
      rvfi.rd_addr = trap.valid ? '0 : pending_idu.rd;
      rvfi.rd_wdata = rvfi.rd_addr == 0 ? '0 : result[31:0];
      rvfi.pc_rdata = pending_idu.addr;
      rvfi.pc_wdata = trap.valid ? riscv_pkg::trap_vector(csr, priv, trap.cause) : pending_idu.addr_next;
      // RVFI here has one 32-bit memory beat; report the low word for FLD/FSD.
      if (memory_op && !trap.valid) begin
         rvfi.mem_addr = address;
         rvfi.mem_rmask = rmask;
         rvfi.mem_wmask = wmask;
         rvfi.mem_rdata = mem_low;
         rvfi.mem_wdata = wmask == 0 ? '0 : src_b[31:0];
      end
   end

   always_ff @(posedge clock) begin
      if (start) begin
         src_a <= registers[decoded.rs1];
         src_b <= registers[decoded.rs2];
         src_c <= registers[decoded.rs3];
      end
      if (!reset && commit && !operation.int_dst && operation.op != FP_STORE)
         registers[operation.rd] <= result;
   end

   always_ff @(posedge clock) begin
      if (reset) begin
         state <= IDLE;
         trap <= '0;
         ras <= '0;
      end else case (state)
         IDLE: if (start) begin
            state <= PREPARE;
            operation <= decoded;
            pending_idu <= idu;
            int_operand <= rs1_data;
            address <= rs1_data + idu.immed;
            rounding <= decoded.mode == 7 ? csr.fcsr.FRM : decoded.mode;
            mode <= decoded.op == FP_FMA ? {1'b0, idu.data[3:2]}
                 : decoded.op == FP_TO_INT || decoded.op == INT_TO_FP ? {2'b0, decoded.rs2[0]}
                 : decoded.mode;
            flags <= '0;
            high_beat <= 1'b0;
            mem_low <= '0;
            rmask <= '0;
            wmask <= '0;
            trap <= '0;
            ras <= '0;
         end
         PREPARE: begin
            if (invalid || (memory_op && misaligned)) begin
               trap <= '{valid: 1'b1, pc: pending_idu.addr,
                         cause: invalid ? 32'd2 : operation.op == FP_STORE ? 32'd6 : 32'd4,
                         value: invalid ? pending_idu.data : address};
               state <= REPORT;
            end else state <= memory_op ? MEM_REQ : ARITH;
         end
         ARITH: if (arith_done) begin
            result <= arith_value;
            flags <= arith_flags;
            state <= REPORT;
         end
         MEM_REQ: state <= MEM_WAIT;
         MEM_WAIT: begin
            if (mem_done) begin
               if (mem_trap.valid) begin
                  trap <= mem_trap;
                  ras <= mem_ras;
                  state <= REPORT;
               end else begin
                  if (!high_beat) begin
                     mem_low <= mem_rvfi.mem_rdata;
                     rmask <= mem_rvfi.mem_rmask;
                     wmask <= mem_rvfi.mem_wmask;
                  end
                  if (operation.wide && !high_beat) begin
                     high_beat <= 1'b1;
                     state <= MEM_REQ;
                  end else begin
                     result <= high_beat ? {mem_rvfi.mem_rdata, mem_low}
                            : {32'hffffffff, mem_rvfi.mem_rdata};
                     state <= REPORT;
                  end
               end
            end else if (!mem_busy) begin
               trap <= '{valid: 1'b1, pc: pending_idu.addr,
                         cause: riscv_pkg::CAUSE_HARDWARE_ERROR, value: '0};
               ras <= '0;
               ras.valid <= 1'b1;
               ras.sev <= riscv_pkg::RAS_UEC;
               ras.c <= 1'b1;
               ras.pri <= 2'd2;
               ras.ec <= riscv_pkg::RAS_EC_INTERNAL;
               ras.pc <= pending_idu.addr;
               ras.insn <= pending_idu.data;
               ras.seq <= pending_idu.seq[31:0];
               ras.unit <= riscv_pkg::RAS_UNIT_EXU;
               ras.site <= riscv_pkg::RAS_SITE_EXU_LOST;
               state <= REPORT;
            end
         end
         REPORT: state <= trap.valid ? IDLE : RETIRE;
         RETIRE: if (retire) state <= IDLE;
         default: state <= IDLE;
      endcase
   end
endmodule
