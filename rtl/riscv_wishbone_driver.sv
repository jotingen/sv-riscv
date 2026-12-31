// Single-outstanding Wishbone adapter with flush handling. Every response carries
// its termination outcome so callers can raise precise traps:
//  - Err, Rty, or more than one of Ack/Err/Rty (protocol violation) is an error.
//  - A cycle with no termination after TIMEOUT cycles is aborted (Cyc dropped) and
//    answered with a timeout error; TIMEOUT = 0 disables the watchdog (max 4096).
//    Cycles with bus_pause set are not counted.
// Errors that no caller will consume (flushed requests), terminations with no
// cycle outstanding, and an illegal FSM state are reported directly on ras_error.
// fault is a sticky diagnostic of any Err/Rty.
module riscv_wishbone_driver #(
   parameter int TIMEOUT = 1024,
   parameter logic [7:0] UNIT = riscv_pkg::RAS_UNIT_LSU_BUS,
   // For an always-ready consumer: deliver successful writes on the bus Ack.
   parameter bit FAST_WRITE_ACK = 0,
   // Deliver a clean read Ack of an already-accepted beat directly, skipping
   // RESPONSE. Data and error are selected by state, so only rsp_vld follows Ack.
   parameter bit FAST_READ_ACK = 0
) (
   input logic clock,
   input logic reset,
   // Pauses the bus watchdog (cache maintenance walks may stall requests).
   input logic bus_pause,
   input logic flush,
   input logic req_vld,
   input logic req_rnw,
   input logic [31:0] req_addr,
   input logic [31:0] req_data,
   input logic [3:0] req_sel,
   output logic req_ack,
   output logic rsp_vld,
   // rsp_vld before the flush gate, for paths that are unused when flushing.
   output logic rsp_live,
   output logic rsp_err,
   output riscv_pkg::bus_error_t rsp_error,
   output logic [31:0] rsp_addr,
   output logic [31:0] rsp_data,
   input logic rsp_ack,
   output logic idle,
   output logic fault,
   output riscv_pkg::ras_error_t ras_error,
   output wishbone_pkg::bus_req_t bus_req,
   input wishbone_pkg::bus_rsp_t bus_rsp
);
   typedef enum logic [1:0] {
      IDLE,
      BUS,
      RESPONSE
   } state_t;
   state_t state;
   // accepted: the slave took Stb (not stalled), so Stb drops while Cyc waits for
   // the response. discarded: a flush arrived mid-cycle, so the response is dropped.
   logic accepted;
   logic discarded;
   logic [31:0] address;
   logic [31:0] data;
   logic [3:0] select_bytes;
   logic write_request;
   logic [31:0] response_data;
   riscv_pkg::bus_error_t response_error;
   logic fault_seen;
   // Cycles spent in BUS for the current request (saturating).
   logic [11:0] wait_count;
   logic live, terminated, stalled_term, timed_out, drop, write_ack, read_ack, fast_bus;
   logic [2:0] terminations;
   riscv_pkg::bus_error_t outcome;
   riscv_pkg::ras_error_t spurious, stalled, dropped, event_next;

   // ---------------------
   // Transaction interface
   // ---------------------
   // state is reset, so these handshakes need no reset term.
   assign req_ack = !flush && state == IDLE && req_vld;
   assign rsp_live = state == RESPONSE || write_ack || read_ack;
   assign rsp_vld = !flush && rsp_live;
   assign rsp_err = rsp_error.status != riscv_pkg::BUS_OK;
   // A read in BUS can only be delivered by read_ack, which is always clean.
   assign fast_bus =
        FAST_READ_ACK
      & ~write_request
      & (state == BUS);
   assign rsp_error = write_ack || fast_bus ? '0 : response_error;
   assign rsp_addr = address;
   assign rsp_data = write_ack || fast_bus ? bus_rsp.Data : response_data;
   assign idle = state == IDLE;
   assign fault = fault_seen;

   always_comb begin
      bus_req = '0;
      bus_req.Cyc = state == BUS;
      bus_req.Stb = bus_req.Cyc && !accepted;
      bus_req.We = write_request;
      bus_req.Adr = address;
      bus_req.Sel = select_bytes;
      bus_req.Data = data;
   end
   // Pipelined Wishbone allows the response in the same cycle as acceptance. A
   // target only terminates a beat it accepted, so a termination while Stb is
   // up answers it; live does not wait on this cycle's Stall. A termination of a
   // still-stalled beat is a protocol violation: the registered response becomes
   // BUS_MULTI, and a fast write ack (not delayed by Stall) is reported as an
   // uncontained error.
   assign live = state == BUS;
   assign terminations = {bus_rsp.Rty, bus_rsp.Err, bus_rsp.Ack};
   assign terminated = terminations != 0;
   assign stalled_term = live && terminated && bus_req.Stb && bus_rsp.Stall;
   assign timed_out =
        TIMEOUT != 0 && state == BUS && !(live && terminated) && !bus_pause
      && wait_count >= 12'(TIMEOUT - 1);
   assign drop = discarded || flush;
   assign write_ack =
        FAST_WRITE_ACK
      && write_request
      && rsp_ack
      && !drop
      && live
      && terminations == 3'b001;
   // Only for a beat accepted in an earlier cycle, so Stall plays no part.
   assign read_ack =
        fast_bus
      && rsp_ack
      && !drop
      && accepted
      && terminations == 3'b001;

   // Response classification and RAS events
   always_comb begin
      outcome.detail = {wait_count, bus_rsp.Stall, terminations};
      if (timed_out) outcome.status = riscv_pkg::BUS_TIMEOUT;
      else if (stalled_term || (terminations & (terminations - 3'd1)) != 0)
         outcome.status = riscv_pkg::BUS_MULTI;
      else if (bus_rsp.Err) outcome.status = riscv_pkg::BUS_ERR;
      else if (bus_rsp.Rty) outcome.status = riscv_pkg::BUS_RTY;
      else outcome.status = riscv_pkg::BUS_OK;

      // A failed termination or timeout of a flushed request was never consumed (UED).
      dropped = riscv_pkg::bus_ras(outcome, UNIT, 1'b0, write_request, address);
      dropped.valid = dropped.valid && drop && (timed_out || (live && terminated));

      // A termination with no request on the bus is ignored: an uncorrected
      // protocol error that affected no instruction (UED).
      spurious = '0;
      spurious.valid = terminated && !live;
      spurious.sev = riscv_pkg::RAS_UED;
      spurious.ec = riscv_pkg::RAS_EC_PROTOCOL_STATE;
      spurious.unit = UNIT;
      spurious.site = riscv_pkg::RAS_SITE_BUS_SPURIOUS;
      spurious.addr = address;
      spurious.detail = {10'b0, state, bus_rsp.Stall, terminations};

      stalled = riscv_pkg::bus_stalled_ras(UNIT, 1'b1, 1'b1, address, outcome.detail);
      stalled.valid = stalled_term && write_ack;

      event_next = riscv_pkg::ras_merge(dropped, riscv_pkg::ras_merge(stalled, spurious));
      // An illegal FSM state may have lost an in-flight transaction: critical and
      // not containable. The driver recovers to IDLE.
      if (!(state == IDLE || state == BUS || state == RESPONSE)) begin
         event_next = '0;
         event_next.valid = 1'b1;
         event_next.lost = spurious.valid || dropped.valid;
         event_next.sev = riscv_pkg::RAS_UEC;
         event_next.c = 1'b0;
         event_next.pri = 2'd3;
         event_next.ec = riscv_pkg::RAS_EC_INTERNAL;
         event_next.tt = riscv_pkg::RAS_TT_UNSPECIFIED;
         event_next.ait = riscv_pkg::RAS_AIT_SPA;
         event_next.addr = address;
         event_next.unit = UNIT;
         event_next.site = riscv_pkg::RAS_SITE_BUS_STATE;
         event_next.detail = {14'b0, state};
      end
   end

   // Transaction state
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
         response_error <= '0;
         fault_seen <= 1'b0;
         wait_count <= '0;
         ras_error <= '0;
      end else begin
         ras_error <= event_next;
         case (state)
            IDLE:
            if (req_ack) begin
               address <= req_addr;
               data <= req_data;
               select_bytes <= req_sel;
               write_request <= !req_rnw;
               accepted <= 1'b0;
               discarded <= 1'b0;
               wait_count <= '0;
               state <= BUS;
            end
            BUS: begin
               if (flush) discarded <= 1'b1;
               if (bus_req.Stb && !bus_rsp.Stall) accepted <= 1'b1;
               if (wait_count != '1 && !bus_pause) wait_count <= wait_count + 1'b1;
               if ((live && terminated) || timed_out) begin
                  if (bus_rsp.Err || bus_rsp.Rty || stalled_term) fault_seen <= 1'b1;
                  if (drop || write_ack || read_ack) begin
                     state <= IDLE;
                  end else begin
                     response_data <= timed_out ? '0 : bus_rsp.Data;
                     response_error <= outcome;
                     state <= RESPONSE;
                  end
               end
            end
            RESPONSE: if (flush || rsp_ack) state <= IDLE;
            default: state <= IDLE;
         endcase
      end
   end
endmodule