// Wishbone load/store unit; currently implements aligned word loads only.
module riscv_wishbone_lsu (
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
    output riscv_pkg::rvfi_t rvfi
);
   typedef enum logic [1:0] {IDLE, REQUEST, WAIT_RESPONSE, FAULT} state_t;
   state_t state;
   riscv_pkg::idu_t pending_idu;
   logic [31:0] pending_rs1;
   logic [31:0] pending_rs2;
   logic [31:0] pending_addr;
   logic req_ack;
   logic rsp_vld;
   logic [31:0] rsp_addr;
   logic [31:0] rsp_data;
   logic driver_fault;

   assign busy = state != IDLE;
   assign bus_fault = driver_fault || state == FAULT;

   riscv_wishbone_driver bus_driver (
       .clock(clock),
       .reset(reset),
       .flush(1'b0),
       .req_vld(state == REQUEST),
       .req_rnw(1'b1),
       .req_addr(pending_addr),
       .req_data(32'b0),
       .req_sel(4'b1111),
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
         pending_rs1 <= '0;
         pending_rs2 <= '0;
         pending_addr <= '0;
         register_write_en <= 1'b0;
         register_write <= '0;
         register_write_data <= '0;
         done <= 1'b0;
         rvfi_valid <= 1'b0;
         rvfi <= '0;
      end else begin
         register_write_en <= 1'b0;
         done <= 1'b0;
         rvfi_valid <= 1'b0;
         case (state)
            IDLE: if (idu_vld && idu.op.LW) begin
               pending_idu <= idu;
               pending_rs1 <= rs1_data;
               pending_rs2 <= rs2_data;
               pending_addr <= rs1_data + idu.immed;
               if ((rs1_data + idu.immed) & 32'd3)
                  state <= FAULT;
               else
                  state <= REQUEST;
            end
            REQUEST: if (req_ack) state <= WAIT_RESPONSE;
            WAIT_RESPONSE: if (rsp_vld) begin
               register_write_en <= 1'b1;
               register_write <= pending_idu.rd;
               register_write_data <= rsp_data;
               done <= 1'b1;
               rvfi_valid <= 1'b1;
               rvfi <= '0;
               rvfi.order <= pending_idu.seq;
               rvfi.insn <= pending_idu.data;
               rvfi.rs1_addr <= pending_idu.rs1;
               rvfi.rs2_addr <= pending_idu.rs2;
               rvfi.rs1_rdata <= pending_rs1;
               rvfi.rs2_rdata <= pending_rs2;
               rvfi.rd_addr <= pending_idu.rd;
               rvfi.rd_wdata <= pending_idu.rd == 0 ? 32'b0 : rsp_data;
               rvfi.pc_rdata <= pending_idu.addr;
               rvfi.pc_wdata <= pending_idu.addr_next;
               rvfi.mem_addr <= rsp_addr;
               rvfi.mem_rmask <= 4'b1111;
               rvfi.mem_rdata <= rsp_data;
               state <= IDLE;
            end
            FAULT: state <= FAULT;
            default: state <= FAULT;
         endcase
      end
   end
endmodule
