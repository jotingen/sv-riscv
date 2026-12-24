// Little-endian byte, halfword, and word accesses over aligned Wishbone beats.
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
   output logic register_write_en,
   output logic [4:0] register_write,
   output logic [31:0] register_write_data,
   output logic busy,
   output logic done,
   output logic rvfi_valid,
   output riscv_pkg::rvfi_t rvfi,
   output riscv_pkg::trap_t trap
);
   typedef enum logic [1:0] {IDLE, REQUEST, WAIT_RESPONSE, COMPLETE} state_t;
   state_t state;
   riscv_pkg::idu_t pending_idu;
   riscv_pkg::trap_t pending_trap;
   logic [31:0] pending_rs1, pending_rs2, pending_addr, response_data;
   logic [3:0] pending_sel, access_sel;
   logic pending_store, store_access, misaligned;
   logic [31:0] access_addr, shifted_data, load_result;
   logic req_ack, rsp_vld, driver_fault, fault_latched;
   logic [31:0] rsp_addr, rsp_data;

   assign busy = state != IDLE;
   assign bus_fault = driver_fault || fault_latched;
   always_comb begin
      access_addr = rs1_data + idu.immed;
      store_access = idu.op.SB || idu.op.SH || idu.op.SW;
      access_sel = 4'b1111;
      misaligned = access_addr[1:0] != 0;
      if (idu.op.LB || idu.op.LBU || idu.op.SB) begin
         access_sel = 4'b0001 << access_addr[1:0];
         misaligned = 1'b0;
      end else if (idu.op.LH || idu.op.LHU || idu.op.SH) begin
         access_sel = 4'b0011 << access_addr[1:0];
         misaligned = access_addr[0];
      end
      shifted_data = response_data >> (8 * pending_addr[1:0]);
      load_result = shifted_data;
      if (pending_idu.op.LB) load_result = {{24{shifted_data[7]}}, shifted_data[7:0]};
      if (pending_idu.op.LBU) load_result = {24'b0, shifted_data[7:0]};
      if (pending_idu.op.LH) load_result = {{16{shifted_data[15]}}, shifted_data[15:0]};
      if (pending_idu.op.LHU) load_result = {16'b0, shifted_data[15:0]};
   end

   riscv_wishbone_driver bus_driver (
      .clock(clock),
      .reset(reset || (state == COMPLETE && pending_trap.valid)),
      .flush(1'b0),
      .req_vld(state == REQUEST),
      .req_rnw(!pending_store),
      .req_addr({pending_addr[31:2], 2'b00}),
      .req_data(pending_rs2 << (8 * pending_addr[1:0])),
      .req_sel(pending_sel),
      .req_ack(req_ack),
      .rsp_vld(rsp_vld),
      .rsp_addr(rsp_addr),
      .rsp_data(rsp_data),
      .rsp_ack(state == WAIT_RESPONSE),
      .fault(driver_fault),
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
         pending_sel <= '0;
         pending_store <= 1'b0;
         response_data <= '0;
         fault_latched <= 1'b0;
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
         if (driver_fault) fault_latched <= 1'b1;
         case (state)
            IDLE: if (idu_vld) begin
               pending_idu <= idu;
               pending_rs1 <= rs1_data;
               pending_rs2 <= rs2_data;
               pending_addr <= access_addr;
               pending_sel <= access_sel;
               pending_store <= store_access;
               pending_trap <= '0;
               if (misaligned) begin
                  pending_trap.valid <= 1'b1;
                  pending_trap.pc <= idu.addr;
                  pending_trap.cause <= store_access ? 32'd6 : 32'd4;
                  pending_trap.value <= access_addr;
                  state <= COMPLETE;
               end else state <= REQUEST;
            end
            REQUEST: if (req_ack) state <= WAIT_RESPONSE;
            WAIT_RESPONSE: begin
               if (driver_fault) begin
                  pending_trap.valid <= 1'b1;
                  pending_trap.pc <= pending_idu.addr;
                  pending_trap.cause <= pending_store ? 32'd7 : 32'd5;
                  pending_trap.value <= pending_addr;
                  state <= COMPLETE;
               end else if (rsp_vld) begin
                  response_data <= rsp_data;
                  state <= COMPLETE;
               end
            end
            COMPLETE: begin
               register_write_en <= !pending_store && !pending_trap.valid && pending_idu.rd != 0;
               register_write <= pending_store || pending_trap.valid ? 5'b0 : pending_idu.rd;
               register_write_data <= pending_store || pending_trap.valid ? 32'b0 : load_result;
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
               rvfi.rd_addr <= pending_store || pending_trap.valid ? 5'b0 : pending_idu.rd;
               rvfi.rd_wdata <=
                  pending_store || pending_trap.valid || pending_idu.rd == 0 ? 32'b0 : load_result;
               rvfi.pc_rdata <= pending_idu.addr;
               rvfi.pc_wdata <= pending_idu.addr_next;
               rvfi.mem_addr <= {pending_addr[31:2], 2'b00};
               rvfi.mem_rmask <= !pending_store && !pending_trap.valid ? pending_sel : 4'b0;
               rvfi.mem_wmask <= pending_store && !pending_trap.valid ? pending_sel : 4'b0;
               rvfi.mem_rdata <= response_data;
               rvfi.mem_wdata <= pending_rs2 << (8 * pending_addr[1:0]);
               state <= IDLE;
            end
            default: state <= IDLE;
         endcase
      end
   end
endmodule
