// Little-endian byte, halfword, and word accesses over aligned Wishbone beats, plus
// RV32A LR/SC and AMO word operations. AMOs issue a read beat followed by a write
// beat; the core is single-hart and serialized, so no other hart can interleave.
module riscv_exu_lsu (
   input logic clock,
   input logic reset,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   output logic bus_fault,
   input logic idu_vld,
   input riscv_pkg::idu_t idu,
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
   output riscv_pkg::trap_t trap
);
   // IDLE captures the operation and checks alignment/SC reservation, REQUEST waits
   // for the bus to accept a beat, WAIT_RESPONSE collects it (an AMO loops back to
   // REQUEST once for its write beat), and COMPLETE reports the result for one cycle.
   typedef enum logic [1:0] {IDLE, REQUEST, WAIT_RESPONSE, COMPLETE} state_t;
   state_t state;
   riscv_pkg::idu_t pending_idu;
   riscv_pkg::trap_t pending_trap;
   // pending_write selects the current beat's direction; pending_read and
   // pending_wrote record whether the whole operation read or wrote memory (RVFI).
   logic [31:0] pending_rs1, pending_rs2, pending_addr, pending_wdata, response_data;
   logic [3:0] pending_sel, access_sel;
   logic pending_write, pending_read, pending_wrote, sc_fail;
   logic store_access, misaligned, is_lr, is_sc, is_amo;
   logic pending_lr, pending_sc, pending_amo, pending_writes_memory;
   logic reservation_valid;
   logic [31:0] reservation_addr;
   logic [31:0] access_addr, shifted_data, load_result, amo_result, result;
   logic req_ack, rsp_vld, rsp_err;
   logic [31:0] rsp_addr, rsp_data;

   assign busy = state != IDLE;

   always_comb begin
      is_lr = idu.op.LR_W;
      is_sc = idu.op.SC_W;
      is_amo =
           idu.op.AMOADD_W | idu.op.AMOAND_W | idu.op.AMOMAX_W | idu.op.AMOMAXU_W
         | idu.op.AMOMIN_W | idu.op.AMOMINU_W | idu.op.AMOOR_W | idu.op.AMOSWAP_W
         | idu.op.AMOXOR_W;
      access_addr = rs1_data + idu.immed;
      // SC and AMOs report store/AMO exceptions.
      store_access = idu.op.SB || idu.op.SH || idu.op.SW || is_sc || is_amo;
      access_sel = 4'b1111;
      misaligned = access_addr[1:0] != 0;
      if (idu.op.LB || idu.op.LBU || idu.op.SB) begin
         access_sel = 4'b0001 << access_addr[1:0];
         misaligned = 1'b0;
      end else if (idu.op.LH || idu.op.LHU || idu.op.SH) begin
         access_sel = 4'b0011 << access_addr[1:0];
         misaligned = access_addr[0];
      end

      pending_lr = pending_idu.op.LR_W;
      pending_sc = pending_idu.op.SC_W;
      pending_amo =
           pending_idu.op.AMOADD_W | pending_idu.op.AMOAND_W | pending_idu.op.AMOMAX_W
         | pending_idu.op.AMOMAXU_W | pending_idu.op.AMOMIN_W | pending_idu.op.AMOMINU_W
         | pending_idu.op.AMOOR_W | pending_idu.op.AMOSWAP_W | pending_idu.op.AMOXOR_W;
      pending_writes_memory =
         pending_idu.op.SB || pending_idu.op.SH || pending_idu.op.SW || pending_sc || pending_amo;

      // Loads extract their bytes from the word-aligned beat; SC returns 0 on
      // success and 1 on failure. AMOs return the original word in rd.
      shifted_data = response_data >> (8 * pending_addr[1:0]);
      load_result = shifted_data;
      if (pending_idu.op.LB) load_result = {{24{shifted_data[7]}}, shifted_data[7:0]};
      if (pending_idu.op.LBU) load_result = {24'b0, shifted_data[7:0]};
      if (pending_idu.op.LH) load_result = {{16{shifted_data[15]}}, shifted_data[15:0]};
      if (pending_idu.op.LHU) load_result = {16'b0, shifted_data[15:0]};
      result = pending_sc ? {31'b0, sc_fail} : load_result;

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

   riscv_wishbone_driver bus_driver (
      .clock(clock),
      .reset(reset),
      .flush(1'b0),
      .req_vld(state == REQUEST),
      .req_rnw(!pending_write),
      .req_addr({pending_addr[31:2], 2'b00}),
      .req_data(pending_wdata),
      .req_sel(pending_sel),
      .req_ack(req_ack),
      .rsp_vld(rsp_vld),
      .rsp_err(rsp_err),
      .rsp_addr(rsp_addr),
      .rsp_data(rsp_data),
      .rsp_ack(state == WAIT_RESPONSE),
      .fault(bus_fault),
      .bus_req(bus_req),
      .bus_rsp(bus_rsp)
   );

   always_ff @(posedge clock) begin
      if (reset) begin
         state <= IDLE;
         pending_idu <= '0;
         pending_trap <= '0;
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
      end else begin
         register_write_en <= 1'b0;
         done <= 1'b0;
         rvfi_valid <= 1'b0;
         trap.valid <= 1'b0;
         if (reservation_clear) reservation_valid <= 1'b0;
         case (state)
            IDLE: if (idu_vld) begin
               pending_idu <= idu;
               pending_rs1 <= rs1_data;
               pending_rs2 <= rs2_data;
               pending_addr <= access_addr;
               pending_wdata <= rs2_data << (8 * access_addr[1:0]);
               pending_sel <= access_sel;
               pending_write <= store_access && !is_amo;
               pending_read <= !store_access || is_amo;
               pending_wrote <= store_access && !is_amo;
               sc_fail <= 1'b0;
               pending_trap <= '0;
               response_data <= '0;
               if (misaligned) begin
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
               end else state <= REQUEST;
            end
            REQUEST: if (req_ack) state <= WAIT_RESPONSE;
            WAIT_RESPONSE: if (rsp_vld) begin
               if (rsp_err) begin
                  pending_trap.valid <= 1'b1;
                  pending_trap.pc <= pending_idu.addr;
                  pending_trap.cause <= pending_writes_memory ? 32'd7 : 32'd5;
                  pending_trap.value <= pending_addr;
                  state <= COMPLETE;
               end else if (pending_amo && !pending_write) begin
                  // AMO read beat done: keep the old value for rd and issue the write.
                  response_data <= rsp_data;
                  pending_wdata <= amo_result;
                  pending_write <= 1'b1;
                  pending_wrote <= 1'b1;
                  state <= REQUEST;
               end else begin
                  if (!pending_write) response_data <= rsp_data;
                  if (pending_lr) begin
                     reservation_valid <= 1'b1;
                     reservation_addr <= pending_addr;
                  end
                  state <= COMPLETE;
               end
            end
            COMPLETE: begin
               logic writes_rd;
               writes_rd =
                  !pending_trap.valid
                  && !(pending_idu.op.SB || pending_idu.op.SH || pending_idu.op.SW);
               register_write_en <= writes_rd && pending_idu.rd != 0;
               register_write <= writes_rd ? pending_idu.rd : 5'b0;
               register_write_data <= writes_rd ? result : 32'b0;
               done <= 1'b1;
               rvfi_valid <= 1'b1;
               trap <= pending_trap;
               rvfi <= '0;
               rvfi.order <= pending_idu.seq;
               rvfi.insn <= pending_idu.data;
               rvfi.trap <= pending_trap.valid;
               rvfi.rs1_addr <= pending_idu.rs1;
               rvfi.rs2_addr <= pending_idu.rs2;
               rvfi.rs1_rdata <= pending_rs1;
               rvfi.rs2_rdata <= pending_rs2;
               rvfi.rd_addr <= writes_rd ? pending_idu.rd : 5'b0;
               rvfi.rd_wdata <= writes_rd && pending_idu.rd != 0 ? result : 32'b0;
               rvfi.pc_rdata <= pending_idu.addr;
               rvfi.pc_wdata <= pending_idu.addr_next;
               rvfi.mem_addr <= {pending_addr[31:2], 2'b00};
               rvfi.mem_rmask <= pending_read && !pending_trap.valid ? pending_sel : 4'b0;
               rvfi.mem_wmask <= pending_wrote && !pending_trap.valid ? pending_sel : 4'b0;
               rvfi.mem_rdata <= response_data;
               rvfi.mem_wdata <= pending_wrote ? pending_wdata : 32'b0;
               state <= IDLE;
            end
            default: state <= IDLE;
         endcase
      end
   end
endmodule
