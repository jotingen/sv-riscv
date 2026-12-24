// Single-outstanding Wishbone adapter with flush handling and sticky faults.
module riscv_wishbone_driver (
   input logic clock,
   input logic reset,
   input logic flush,
   input logic req_vld,
   input logic req_rnw,
   input logic [31:0] req_addr,
   input logic [31:0] req_data,
   input logic [3:0] req_sel,
   output logic req_ack,
   output logic rsp_vld,
   output logic [31:0] rsp_addr,
   output logic [31:0] rsp_data,
   input logic rsp_ack,
   output logic fault,
   output wishbone_pkg::bus_req_t bus_req,
   input wishbone_pkg::bus_rsp_t bus_rsp
);
   typedef enum logic [1:0] {
      IDLE,
      BUS,
      RESPONSE,
      FAULT
   } state_t;
   state_t state;
   logic accepted;
   logic discarded;
   logic [31:0] address;
   logic [31:0] data;
   logic [3:0] select_bytes;
   logic write_request;
   logic [31:0] response_data;

   always_comb begin
      req_ack = !reset && !flush && state == IDLE && req_vld;
      rsp_vld = !reset && !flush && state == RESPONSE;
      rsp_addr = address;
      rsp_data = response_data;
      fault = state == FAULT;

      bus_req = '0;
      bus_req.Cyc = !reset && state == BUS;
      bus_req.Stb = bus_req.Cyc && !accepted;
      bus_req.We = write_request;
      bus_req.Adr = address;
      bus_req.Sel = select_bytes;
      bus_req.Data = data;
   end

   always_ff @(posedge clock) begin
      if (reset) begin
         state <= IDLE;
         accepted <= 1'b0;
         discarded <= 1'b0;
         address <= '0;
         data <= '0;
         select_bytes <= '0;
         write_request <= 1'b0;
         response_data <= '0;
      end else begin
         case (state)
            IDLE:
            if (req_ack) begin
               address <= req_addr;
               data <= req_data;
               select_bytes <= req_sel;
               write_request <= !req_rnw;
               accepted <= 1'b0;
               discarded <= 1'b0;
               state <= BUS;
            end
            BUS: begin
               if (flush) discarded <= 1'b1;
               if (bus_req.Stb && !bus_rsp.Stall) accepted <= 1'b1;
               if (  (accepted || (bus_req.Stb && !bus_rsp.Stall))
                  && (bus_rsp.Ack || bus_rsp.Err || bus_rsp.Rty)
               ) begin
                  if (bus_rsp.Err || bus_rsp.Rty) begin
                     state <= FAULT;
                  end else if (discarded || flush) begin
                     state <= IDLE;
                  end else begin
                     response_data <= bus_rsp.Data;
                     state <= RESPONSE;
                  end
               end
            end
            RESPONSE: if (flush || rsp_ack) state <= IDLE;
            FAULT: state <= FAULT;
            default: state <= FAULT;
         endcase
      end
   end
endmodule
