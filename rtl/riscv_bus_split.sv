// Routes a pipelined Wishbone master to a cached target (addresses in
// [BASE, BASE + BYTES)) or an uncached target. Requests to one target may
// overlap, but a request to the other target is stalled until every
// outstanding request has terminated, so responses stay in request order.
// hold stalls new cached requests (for example during cache maintenance).
// Dropping Cyc abandons outstanding requests.
module riscv_bus_split #(
   parameter logic [31:0] BASE = 0, BYTES = 0,
   parameter bit CBO_ENABLED = 0
) (
   input logic clock,
   input logic reset,
   input logic hold,
   input wishbone_pkg::bus_req_t bus_req,
   output wishbone_pkg::bus_rsp_t bus_rsp,
   output wishbone_pkg::bus_req_t cached_req,
   input wishbone_pkg::bus_rsp_t cached_rsp,
   output wishbone_pkg::bus_req_t uncached_req,
   input wishbone_pkg::bus_rsp_t uncached_rsp,
   // The current or most recent response came from the cached target.
   output logic rsp_cached
);
   logic [1:0] count;
   logic cur_cached, sel_cached, blocked, accept, terminated, local_cbo;
   wishbone_pkg::bus_rsp_t target_rsp, stall_rsp;

   localparam bit ALIGNED_WINDOW =
        BYTES != 0
      && (BYTES & (BYTES - 1)) == 0
      && (BASE & (BYTES - 1)) == 0;
   // An aligned power-of-two window decodes by upper-bit equality, which avoids
   // a subtract on the request-to-Stall path.
   assign sel_cached =
        ALIGNED_WINDOW ? (bus_req.Adr & ~(BYTES - 1)) == BASE
      : bus_req.Adr - BASE < BYTES;
   assign local_cbo = CBO_ENABLED && !sel_cached && bus_req.Tgc != riscv_pkg::CBO_NONE;
   // A request may not switch targets while responses are outstanding.
   assign blocked =
        (  (count != 0)
         & ((sel_cached != cur_cached) | local_cbo)
        )
      | (  sel_cached
         & hold
        );
   assign rsp_cached = count != 0 ? cur_cached : sel_cached;

   always_comb begin
      cached_req = bus_req;
      uncached_req = bus_req;
      cached_req.Cyc =
           bus_req.Cyc
         & (  count != 0 ? cur_cached
            : sel_cached
           );
      uncached_req.Cyc =
           bus_req.Cyc
         & (  count != 0 ? !cur_cached
            : !sel_cached && !local_cbo
           );
      cached_req.Stb =
           cached_req.Cyc
         & bus_req.Stb
         & sel_cached
         & ~blocked;
      uncached_req.Stb =
           uncached_req.Cyc
         & bus_req.Stb
         & !sel_cached
         & ~blocked;
   end

   always_comb begin
      target_rsp = rsp_cached ? cached_rsp : uncached_rsp;
      stall_rsp = sel_cached ? cached_rsp : uncached_rsp;
      // An uncached block has nothing to manage. Zero is only supported in
      // the RAM cache window; never turn an uncached CBO into an MMIO strobe.
      if (local_cbo && count == 0) begin
         target_rsp = '0;
         stall_rsp = '0;
         target_rsp.Ack = bus_req.Cyc && bus_req.Stb && bus_req.Tgc != riscv_pkg::CBO_ZERO;
         target_rsp.Err = bus_req.Cyc && bus_req.Stb && bus_req.Tgc == riscv_pkg::CBO_ZERO;
      end
      bus_rsp = target_rsp;
      bus_rsp.Stall = blocked || stall_rsp.Stall;
   end

   assign accept = bus_req.Cyc && bus_req.Stb && !bus_rsp.Stall;
   assign terminated =
        (  (count != 0)
         | accept
        )
      & (  target_rsp.Ack
         | target_rsp.Err
         | target_rsp.Rty
        );

   always_ff @(posedge clock) begin
      if (reset || !bus_req.Cyc) count <= '0;
      else count <= count + 2'(accept) - 2'(terminated);
      if (accept) cur_cached <= sel_cached;
      if (reset) cur_cached <= 1'b0;
   end
endmodule
