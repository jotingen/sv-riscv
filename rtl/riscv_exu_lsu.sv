// Little-endian byte, halfword, and word accesses over aligned Wishbone beats, plus
// RV32A LR/SC and AMO word operations. AMOs issue a read beat followed by a write
// beat; the core is single-hart and serialized, so no other hart can interleave.
// Addresses are virtual: riscv_mmu_port translates each beat under Sv32.
module riscv_exu_lsu #(
   parameter int BUS_TIMEOUT = 1024,
   parameter int DTLB_ENTRIES = 8
) (
   input logic clock,
   input logic reset,
   // Pauses the bus watchdog (cache maintenance walks may stall requests).
   input logic bus_pause,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   output logic bus_fault,
   input riscv_pkg::mmu_ctx_t mmu,
   input logic tlb_flush,
   output riscv_pkg::walk_req_t walk_req,
   input logic walk_ready,
   input riscv_pkg::walk_rsp_t walk_rsp,
   input logic idu_vld,
   input riscv_pkg::idu_t idu,
   // Effective byte address, rs1_data + idu.immed (precomputed by the issuer).
   input logic [31:0] idu_addr,
   input riscv_pkg::cbo_cmd_t idu_cbo,
   input logic [31:0] rs1_data,
   input logic [31:0] rs2_data,
   input logic reservation_clear,
   output logic register_write_en,
   output logic [4:0] register_write,
   output logic [31:0] register_write_data,
   output logic busy,
   output logic done,
   output logic rvfi_valid,
   output riscv_pkg::rvfi_t rvfi,
   output riscv_pkg::trap_t trap,
   output riscv_pkg::ras_error_t ras_error,
   // Imprecise events from the bus driver (not tied to the current instruction).
   output riscv_pkg::ras_error_t bus_ras_error
);
   // IDLE captures the operation and checks alignment/SC reservation; a plain
   // access or AMO presents its first beat in that same cycle. REQUEST waits for
   // the bus to accept a beat and WAIT_RESPONSE collects it (an AMO loops back to
   // REQUEST once for its write beat). A successful last beat reports the result
   // directly; traps and SC failures report it from COMPLETE.
   typedef enum logic [1:0] {IDLE, REQUEST, WAIT_RESPONSE, COMPLETE} state_t;
   state_t state;
   riscv_pkg::idu_t pending_idu;
   riscv_pkg::cbo_cmd_t pending_cbo, active_cbo;
   wishbone_pkg::bus_req_t translated_req;
   riscv_pkg::trap_t pending_trap;
   riscv_pkg::ras_error_t pending_ras;
   // pending_write selects the current beat's direction; pending_read and
   // pending_wrote record whether the whole operation read or wrote memory (RVFI).
   logic [31:0] pending_rs1, pending_rs2, pending_addr, pending_wdata, response_data;
   logic [3:0] pending_sel, access_sel;
   logic pending_write, pending_read, pending_wrote, sc_fail;
   logic store_access, misaligned, is_lr, is_sc, is_amo;
   logic pending_lr, pending_sc, pending_amo, pending_writes_memory;
   logic reservation_valid;
   logic [31:0] reservation_addr;
   logic [31:0] access_addr, amo_result, result;
   logic req_vld, req_ack, rsp_vld, rsp_err, rsp_page_fault, driver_idle;
   logic launch, finish_fast, finish, writes_rd;
   logic [31:0] final_word;
   riscv_pkg::trap_t final_trap;
   riscv_pkg::ras_error_t final_ras;
   riscv_pkg::bus_error_t rsp_error;
   logic [31:0] rsp_addr, rsp_data;

   assign busy = state != IDLE;

   // Access classification and result data
   always_comb begin
      is_lr = idu.op.LR_W;
      is_sc = idu.op.SC_W;
      is_amo =
           idu.op.AMOADD_W | idu.op.AMOAND_W | idu.op.AMOMAX_W | idu.op.AMOMAXU_W
         | idu.op.AMOMIN_W | idu.op.AMOMINU_W | idu.op.AMOOR_W | idu.op.AMOSWAP_W
         | idu.op.AMOXOR_W;
      access_addr = idu_addr;
      // SC and AMOs report store/AMO exceptions.
      store_access = idu.op.SB || idu.op.SH || idu.op.SW || is_sc || is_amo || idu.op.CBO;
      access_sel = riscv_pkg::mem_byte_select(access_addr[1:0], idu.op);
      misaligned = !idu.op.CBO && riscv_pkg::mem_misaligned(access_addr[1:0], idu.op);

      pending_lr = pending_idu.op.LR_W;
      pending_sc = pending_idu.op.SC_W;
      pending_amo =
           pending_idu.op.AMOADD_W | pending_idu.op.AMOAND_W | pending_idu.op.AMOMAX_W
         | pending_idu.op.AMOMAXU_W | pending_idu.op.AMOMIN_W | pending_idu.op.AMOMINU_W
         | pending_idu.op.AMOOR_W | pending_idu.op.AMOSWAP_W | pending_idu.op.AMOXOR_W;
      pending_writes_memory =
           pending_idu.op.SB || pending_idu.op.SH || pending_idu.op.SW
         || pending_sc || pending_amo || pending_idu.op.CBO;

      // A successful last beat finishes without COMPLETE. The reported word and
      // trap are selected by state, so only the control bits follow the response.
      finish_fast =
           state == WAIT_RESPONSE
         && rsp_vld
         && !rsp_page_fault
         && !rsp_err
         && !(pending_amo && !pending_write);
      finish = state == COMPLETE || finish_fast;
      final_word = state == WAIT_RESPONSE && !pending_write ? rsp_data : response_data;
      final_trap = state == COMPLETE ? pending_trap : '0;
      final_ras = state == COMPLETE ? pending_ras : '0;
      writes_rd =
           !final_trap.valid
         && !(pending_idu.op.SB || pending_idu.op.SH || pending_idu.op.SW || pending_idu.op.CBO);

      // Loads extract their bytes from the word-aligned beat; SC returns 0 on
      // success and 1 on failure. AMOs return the original word in rd.
      result =
           pending_sc
         ? {31'b0, sc_fail}
         : riscv_pkg::mem_load_value(final_word, pending_addr[1:0], pending_idu.op);

      // New memory value for an AMO, computed from the read beat's data.
      amo_result = pending_rs2;
      if (pending_idu.op.AMOADD_W) amo_result = rsp_data + pending_rs2;
      if (pending_idu.op.AMOAND_W) amo_result = rsp_data & pending_rs2;
      if (pending_idu.op.AMOOR_W) amo_result = rsp_data | pending_rs2;
      if (pending_idu.op.AMOXOR_W) amo_result = rsp_data ^ pending_rs2;
      if (pending_idu.op.AMOMIN_W)
         amo_result = $signed(rsp_data) < $signed(pending_rs2) ? rsp_data : pending_rs2;
      if (pending_idu.op.AMOMAX_W)
         amo_result = $signed(rsp_data) > $signed(pending_rs2) ? rsp_data : pending_rs2;
      if (pending_idu.op.AMOMINU_W) amo_result = rsp_data < pending_rs2 ? rsp_data : pending_rs2;
      if (pending_idu.op.AMOMAXU_W) amo_result = rsp_data > pending_rs2 ? rsp_data : pending_rs2;
   end

   // Data translation and bus access
   // LR checks load permission; SC and both AMO beats need store permission.
   // In IDLE the request comes straight from the issuing operation (launch).
   assign launch =
        state == IDLE
      && idu_vld
      && !misaligned
      && !is_sc
      && (!idu.op.CBO || idu_cbo != riscv_pkg::CBO_NONE);
   assign req_vld = state == REQUEST || launch;
   assign active_cbo = state == IDLE ? idu_cbo : pending_cbo;
   always_comb begin
      bus_req = translated_req;
      if (translated_req.Cyc) bus_req.Tgc = pending_cbo;
   end
   riscv_mmu_port #(
      .TIMEOUT(BUS_TIMEOUT),
      .TLB_ENTRIES(DTLB_ENTRIES),
      .UNIT(riscv_pkg::RAS_UNIT_LSU_BUS),
      .FETCH(1'b0),
      .FAST_READ_ACK(1'b1)
   ) mmu_port (
      .clock(clock),
      .reset(reset),
      .bus_pause(bus_pause),
      .flush(1'b0),
      .mmu(mmu),
      .tlb_flush(tlb_flush),
      .req_vld(req_vld),
      .req_rnw(state == IDLE ? !store_access || is_amo : !pending_write),
      .req_store(state == IDLE ? store_access : pending_writes_memory),
      .req_cbo_mgmt(active_cbo != riscv_pkg::CBO_NONE && active_cbo != riscv_pkg::CBO_ZERO),
      .req_addr(state == IDLE ? {access_addr[31:2], 2'b00} : {pending_addr[31:2], 2'b00}),
      .req_data(state == IDLE ? rs2_data << (8 * access_addr[1:0]) : pending_wdata),
      .req_sel(state == IDLE ? access_sel : pending_sel),
      .req_ack(req_ack),
      .req_take(),
      .rsp_vld(rsp_vld),
      .rsp_live(),
      .rsp_err(rsp_err),
      .rsp_page_fault(rsp_page_fault),
      .rsp_error(rsp_error),
      .rsp_addr(rsp_addr),
      .rsp_data(rsp_data),
      .rsp_ack(state == WAIT_RESPONSE),
      .idle(driver_idle),
      .fault(bus_fault),
      .ras_error(bus_ras_error),
      .walk_req(walk_req),
      .walk_ready(walk_ready),
      .walk_rsp(walk_rsp),
      .bus_req(translated_req),
      .bus_rsp(bus_rsp)
   );

   // Transaction sequencing and reservation state
   always_ff @(posedge clock) begin
      if (reset) begin
         state <= IDLE;
         pending_idu <= '0;
         pending_cbo <= riscv_pkg::CBO_NONE;
         pending_trap <= '0;
         pending_ras <= '0;
         pending_rs1 <= '0;
         pending_rs2 <= '0;
         pending_addr <= '0;
         pending_wdata <= '0;
         pending_sel <= '0;
         pending_write <= 1'b0;
         pending_read <= 1'b0;
         pending_wrote <= 1'b0;
         sc_fail <= 1'b0;
         reservation_valid <= 1'b0;
         reservation_addr <= '0;
         response_data <= '0;
         register_write_en <= 1'b0;
         register_write <= '0;
         register_write_data <= '0;
         done <= 1'b0;
         rvfi_valid <= 1'b0;
         rvfi <= '0;
         trap <= '0;
         ras_error <= '0;
      end else begin
         if (reservation_clear) reservation_valid <= 1'b0;
         case (state)
            IDLE: if (idu_vld) begin
               pending_idu <= idu;
               pending_cbo <= idu_cbo;
               pending_rs1 <= rs1_data;
               pending_rs2 <= rs2_data;
               pending_addr <= access_addr;
               pending_wdata <= rs2_data << (8 * access_addr[1:0]);
               pending_sel <= access_sel;
               pending_write <= store_access && !is_amo;
               pending_read <= !store_access || is_amo;
               pending_wrote <= store_access && !is_amo && !idu.op.CBO;
               sc_fail <= 1'b0;
               pending_trap <= '0;
               pending_ras <= '0;
               response_data <= '0;
               if (idu.op.CBO && idu_cbo == riscv_pkg::CBO_NONE) begin
                  pending_trap.valid <= 1'b1;
                  pending_trap.pc <= idu.addr;
                  pending_trap.cause <= 32'd2;
                  pending_trap.value <= idu.data;
                  state <= COMPLETE;
               end else if (misaligned) begin
                  pending_trap.valid <= 1'b1;
                  pending_trap.pc <= idu.addr;
                  pending_trap.cause <= store_access ? 32'd6 : 32'd4;
                  pending_trap.value <= access_addr;
                  state <= COMPLETE;
               end else if (is_sc) begin
                  // SC consumes the reservation whether or not it succeeds.
                  reservation_valid <= 1'b0;
                  if (reservation_valid && reservation_addr == access_addr) begin
                     state <= REQUEST;
                  end else begin
                     sc_fail <= 1'b1;
                     pending_wrote <= 1'b0;
                     state <= COMPLETE;
                  end
               end else state <= req_ack ? WAIT_RESPONSE : REQUEST;
            end
            REQUEST: if (req_ack) state <= WAIT_RESPONSE;
            WAIT_RESPONSE: if (rsp_vld) begin
               if (rsp_page_fault) begin
                  pending_trap.valid <= 1'b1;
                  pending_trap.pc <= pending_idu.addr;
                  pending_trap.cause <= pending_writes_memory ? 32'd15 : 32'd13;
                  pending_trap.value <= pending_addr;
                  state <= COMPLETE;
               end else if (rsp_err) begin
                  pending_trap.valid <= 1'b1;
                  pending_trap.pc <= pending_idu.addr;
                  pending_trap.cause <= pending_writes_memory ? 32'd7 : 32'd5;
                  pending_trap.value <= pending_addr;
                  // An AMO reports the beat that failed: its read or its write.
                  pending_ras <=
                     riscv_pkg::bus_ras(rsp_error, riscv_pkg::RAS_UNIT_LSU_BUS, 1'b1,
                        pending_write, pending_addr);
                  pending_ras.pc <= pending_idu.addr;
                  pending_ras.insn <= pending_idu.data;
                  pending_ras.seq <= pending_idu.seq[31:0];
                  state <= COMPLETE;
               end else if (pending_amo && !pending_write) begin
                  // AMO read beat done: keep the old value for rd and issue the write.
                  response_data <= rsp_data;
                  pending_wdata <= amo_result;
                  pending_write <= 1'b1;
                  pending_wrote <= 1'b1;
                  state <= REQUEST;
               end else if (pending_lr) begin
                  reservation_valid <= 1'b1;
                  reservation_addr <= pending_addr;
               end else if (pending_idu.op.CBO) begin
                  reservation_valid <= 1'b0;
               end
            end else if (driver_idle) begin
               // The driver accepted the beat but has nothing in flight and nothing
               // to return, so the response was lost: a hardware error trap.
               pending_trap.valid <= 1'b1;
               pending_trap.pc <= pending_idu.addr;
               pending_trap.cause <= riscv_pkg::CAUSE_HARDWARE_ERROR;
               pending_trap.value <= pending_addr;
               pending_ras <= '0;
               pending_ras.valid <= 1'b1;
               pending_ras.sev <= riscv_pkg::RAS_UEC;
               pending_ras.c <= 1'b1;
               pending_ras.pri <= 2'd2;
               pending_ras.ec <= riscv_pkg::RAS_EC_INTERNAL;
               pending_ras.tt <= pending_write ? riscv_pkg::RAS_TT_WRITE : riscv_pkg::RAS_TT_READ;
               pending_ras.ait <= riscv_pkg::RAS_AIT_SPA;
               pending_ras.addr <= pending_addr;
               pending_ras.pc <= pending_idu.addr;
               pending_ras.insn <= pending_idu.data;
               pending_ras.seq <= pending_idu.seq[31:0];
               pending_ras.unit <= riscv_pkg::RAS_UNIT_LSU;
               pending_ras.site <= riscv_pkg::RAS_SITE_LSU_LOST;
               pending_ras.detail <= {14'b0, pending_write, pending_amo};
               state <= COMPLETE;
            end
            default: state <= IDLE;
         endcase
         if (finish) state <= IDLE;
         // The report is loaded every cycle; only the control bits mark it valid.
         register_write_en <= finish && writes_rd && pending_idu.rd != 0;
         register_write <= writes_rd ? pending_idu.rd : 5'b0;
         register_write_data <= writes_rd ? result : 32'b0;
         done <= finish;
         rvfi_valid <= finish;
         trap <= final_trap;
         ras_error <= final_ras;
         rvfi <= '0;
         rvfi.order <= pending_idu.seq;
         rvfi.insn <= pending_idu.data;
         rvfi.trap <= final_trap.valid;
         rvfi.rs1_addr <= pending_idu.rs1;
         rvfi.rs2_addr <= pending_idu.rs2;
         rvfi.rs1_rdata <= pending_rs1;
         rvfi.rs2_rdata <= pending_rs2;
         rvfi.rd_addr <= writes_rd ? pending_idu.rd : 5'b0;
         rvfi.rd_wdata <= writes_rd && pending_idu.rd != 0 ? result : 32'b0;
         rvfi.pc_rdata <= pending_idu.addr;
         rvfi.pc_wdata <= pending_idu.addr_next;
         rvfi.mem_addr <= {pending_addr[31:2], 2'b00};
         rvfi.mem_rmask <= pending_read && !final_trap.valid ? pending_sel : 4'b0;
         rvfi.mem_wmask <= pending_wrote && !final_trap.valid ? pending_sel : 4'b0;
         rvfi.mem_rdata <= final_word;
         rvfi.mem_wdata <= pending_wrote ? pending_wdata : 32'b0;
      end
   end
endmodule
