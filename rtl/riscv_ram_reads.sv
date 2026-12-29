// Two in-order outstanding reads to a pipelined, side-effect-free Wishbone RAM.
// A flush drains the old reads without returning their results. On timeout the
// whole bus cycle is aborted; the oldest read faults and younger reads are killed.
module riscv_ram_reads #(
   parameter int TOKEN_BITS = 1,
   parameter int TIMEOUT = 1024
) (
   input logic clock, reset, flush,
   // Pauses the bus watchdog (cache maintenance walks may stall requests).
   input logic bus_pause,
   input logic req_valid,
   output logic req_ready,
   input logic [31:0] req_addr,
   input logic [3:0] req_sel,
   input logic [TOKEN_BITS-1:0] req_token,
   output logic busy,
   output logic rsp_valid,
   output logic [TOKEN_BITS-1:0] rsp_token,
   output logic [31:0] rsp_data,
   output riscv_pkg::bus_error_t rsp_error,
   output wishbone_pkg::bus_req_t bus_req,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output logic bus_fault,
   output riscv_pkg::ras_error_t ras_error
);
   typedef struct packed {
      logic [31:0] addr;
      logic [3:0] sel;
      logic [TOKEN_BITS-1:0] token;
   } request_t;
   request_t queue[2];
   logic [1:0] count, sent, remaining;
   localparam logic [11:0] LIMIT = 12'(TIMEOUT - 1);
   logic [11:0] wait_count, wait_inc;
   // wait_count >= LIMIT, registered so the compare stays off the response path.
   logic at_limit;
   logic discarded, push, accept, live, terminated, stalled_term, finish, timeout;
   logic [2:0] terms;
   riscv_pkg::ras_error_t dropped, spurious, stalled;

   // ----------------
   // Request handshakes
   // ----------------
   assign busy = count != 0;
   assign req_ready = count != 2 && !discarded && !flush;
   assign push = req_valid && req_ready;

   always_comb begin
      bus_req = '0;
      bus_req.Cyc = busy;
      bus_req.Stb = bus_req.Cyc && sent < count;
      bus_req.Adr = queue[sent[0]].addr;
      bus_req.Sel = queue[sent[0]].sel;
   end

   // Response handshakes. A target only terminates beats it accepted, so with
   // none outstanding a termination answers the beat on the bus; live does not
   // wait on this cycle's Stall. A termination of a beat still stalled is a
   // protocol violation: the response stays independent of Stall (timing), so the
   // beat is consumed as answered and reported as an uncontained error.
   assign accept = bus_req.Stb && !bus_rsp.Stall;
   assign live = busy && (sent != 0 || bus_req.Stb);
   assign terms = {bus_rsp.Rty, bus_rsp.Err, bus_rsp.Ack};
   assign terminated = live && terms != 0;
   assign stalled_term = terminated && sent == 0 && !accept;
   assign timeout = TIMEOUT != 0 && busy && !terminated && at_limit && !bus_pause;
   assign finish = terminated || timeout;
   assign remaining = count - 2'(finish);
   assign wait_inc = wait_count != '1 ? wait_count + 1'b1 : wait_count;
   // Not gated by this cycle's flush (kept off that path); the consumer
   // discards a response that arrives with a flush.
   assign rsp_valid = finish && !discarded;
   assign rsp_token = queue[0].token;
   assign rsp_data = timeout ? '0 : bus_rsp.Data;

   // Response status and RAS events
   always_comb begin
      rsp_error.detail = {wait_count, bus_rsp.Stall, terms};
      if (timeout) rsp_error.status = riscv_pkg::BUS_TIMEOUT;
      else if ((terms & (terms - 3'd1)) != 0) rsp_error.status = riscv_pkg::BUS_MULTI;
      else if (bus_rsp.Err) rsp_error.status = riscv_pkg::BUS_ERR;
      else if (bus_rsp.Rty) rsp_error.status = riscv_pkg::BUS_RTY;
      else rsp_error.status = riscv_pkg::BUS_OK;

      dropped = riscv_pkg::bus_ras(rsp_error, riscv_pkg::RAS_UNIT_LSU_BUS, 1'b0, 1'b0, queue[0].addr);
      dropped.valid = dropped.valid && finish && (discarded || flush);
      spurious = '0;
      spurious.valid = terms != 0 && !live;
      spurious.sev = riscv_pkg::RAS_UED;
      spurious.ec = riscv_pkg::RAS_EC_PROTOCOL_STATE;
      spurious.unit = riscv_pkg::RAS_UNIT_LSU_BUS;
      spurious.site = riscv_pkg::RAS_SITE_BUS_SPURIOUS;
      spurious.addr = queue[0].addr;
      spurious.detail = {10'b0, count, bus_rsp.Stall, terms};
      stalled = riscv_pkg::bus_stalled_ras(
         riscv_pkg::RAS_UNIT_LSU_BUS, !(discarded || flush), 1'b0, queue[0].addr, rsp_error.detail
      );
      stalled.valid = stalled_term;
   end

   // Queue and timeout state
   always_ff @(posedge clock) begin
      if (reset) begin
         count <= '0;
         sent <= '0;
         discarded <= 1'b0;
         wait_count <= '0;
         at_limit <= LIMIT == 0;
         bus_fault <= 1'b0;
         ras_error <= '0;
      end else begin
         ras_error <= riscv_pkg::ras_merge(dropped, riscv_pkg::ras_merge(stalled, spurious));
         if (terminated && (bus_rsp.Err || bus_rsp.Rty || stalled_term)) bus_fault <= 1'b1;
         if (finish || !busy) begin
            wait_count <= '0;
            at_limit <= LIMIT == 0;
         end else if (!bus_pause) begin
            wait_count <= wait_inc;
            at_limit <= wait_inc >= LIMIT;
         end

         count <= timeout ? '0 : remaining + 2'(push);
         sent <= timeout ? '0 : sent + 2'(accept) - 2'(terminated && !stalled_term);
         discarded <= (discarded || flush) && !timeout && remaining != 0;
         if (terminated) queue[0] <= queue[1];
         if (push && !timeout) queue[remaining[0]] <= {req_addr, req_sel, req_token};
      end
   end
endmodule
