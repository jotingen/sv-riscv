// Optional L1 instruction and data caches in front of the core's Wishbone ports.
// Addresses in [BASE, BASE + BYTES) are cached; everything else passes through
// to the uncached ports unchanged. A side with zero lines passes everything
// through. The window must have no read or write side effects.
//
// Maintenance, one operation at a time:
// - flush_start: write back and invalidate the L1D, then invalidate the L1I.
// - clean_start: write back the L1D lines in [clean_first, clean_last] (line
//   addresses, inclusive, held until clean_done) and keep them valid.
// - fence_i: write back every dirty L1D line, then invalidate the L1I. Cached
//   instruction requests stall from the fence_i pulse until this finishes.
// busy marks a pending or active reset/maintenance walk; requests stalled by a
// walk are not bounded by the core's bus watchdog, which pauses while busy.
module riscv_cache #(
   parameter logic [31:0] BASE = 0, BYTES = 0,
   parameter int L1I_LINES = 0,
   parameter int L1D_LINES = 0,
   parameter bit CBO_ENABLED = 0
) (
   input logic clock,
   input logic reset,
   input logic fence_i,
   // Core side
   input wishbone_pkg::bus_req_t inst_req,
   output wishbone_pkg::bus_rsp_t inst_rsp,
   output logic inst_line_valid,
   output logic [127:0] inst_line_data,
   input wishbone_pkg::bus_req_t data_req,
   output wishbone_pkg::bus_rsp_t data_rsp,
   // Uncached ports
   output wishbone_pkg::bus_req_t bus_inst_req,
   input wishbone_pkg::bus_rsp_t bus_inst_rsp,
   input logic bus_inst_line_valid,
   input logic [127:0] bus_inst_line_data,
   output wishbone_pkg::bus_req_t bus_data_req,
   input wishbone_pkg::bus_rsp_t bus_data_rsp,
   // Next-level line ports
   output wishbone_pkg::dst_req_t line_inst_req,
   input wishbone_pkg::dst_rsp_t line_inst_rsp,
   output wishbone_pkg::dst_req_t line_data_req,
   input wishbone_pkg::dst_rsp_t line_data_rsp,
   // Maintenance
   input logic flush_start,
   output logic flush_done,
   input logic clean_start,
   input logic [31:4] clean_first, clean_last,
   output logic clean_done,
   output riscv_pkg::l1_events_t events,
   output logic busy
);
   typedef enum logic [1:0] {M_IDLE, M_DATA, M_INST} maint_state_t;
   typedef enum logic [1:0] {OP_FLUSH, OP_CLEAN, OP_FENCE_I} maint_op_t;

   maint_state_t state;
   maint_op_t op;
   logic flush_pending, clean_pending, fence_pending;
   logic d_start, d_done, d_selective, i_start, i_done;
   logic [31:4] d_first, d_last;
   logic inst_hold;
   logic d_busy, i_busy;

   // ----------------------
   // Maintenance sequencing
   // ----------------------
   // Registered only: a same-cycle fence_i term puts retire on the IFU's bus
   // Stall path. A fetch accepted in the retire cycle is flushed by the redirect.
   assign inst_hold =
        fence_pending
      | (  (state != M_IDLE)
         & (op == OP_FENCE_I)
        );

   // Registered terms only, like inst_hold: nothing is stalled by maintenance
   // until the cycle after a FENCE.I retires, and that retirement flushes fetch.
   assign busy =
        (L1I_LINES != 0 || L1D_LINES != 0)
      & (  (state != M_IDLE)
         | flush_pending
         | clean_pending
         | fence_pending
         | d_busy
         | i_busy
        );

   always_ff @(posedge clock) begin
      d_start <= 1'b0;
      i_start <= 1'b0;
      flush_done <= 1'b0;
      clean_done <= 1'b0;
      if (flush_start) flush_pending <= 1'b1;
      if (clean_start) clean_pending <= 1'b1;
      if (fence_i) fence_pending <= 1'b1;
      case (state)
         M_IDLE:
            if (flush_pending) begin
               flush_pending <= 1'b0;
               op <= OP_FLUSH;
               d_selective <= 1'b0;
               d_start <= 1'b1;
               state <= M_DATA;
            end else if (fence_pending) begin
               fence_pending <= fence_i;
               op <= OP_FENCE_I;
               d_selective <= 1'b1;
               d_first <= '0;
               d_last <= '1;
               d_start <= 1'b1;
               state <= M_DATA;
            end else if (clean_pending) begin
               clean_pending <= 1'b0;
               op <= OP_CLEAN;
               d_selective <= 1'b1;
               d_first <= clean_first;
               d_last <= clean_last;
               d_start <= 1'b1;
               state <= M_DATA;
            end
         M_DATA:
            if (d_done) begin
               if (op == OP_CLEAN) begin
                  clean_done <= 1'b1;
                  state <= M_IDLE;
               end else begin
                  i_start <= 1'b1;
                  state <= M_INST;
               end
            end
         M_INST:
            if (i_done) begin
               flush_done <= op == OP_FLUSH;
               state <= M_IDLE;
            end
         default: state <= M_IDLE;
      endcase
      if (reset) begin
         state <= M_IDLE;
         op <= OP_FLUSH;
         flush_pending <= 1'b0;
         clean_pending <= 1'b0;
         fence_pending <= 1'b0;
         d_start <= 1'b0;
         i_start <= 1'b0;
         flush_done <= 1'b0;
         clean_done <= 1'b0;
      end
   end

   // ----------
   // Data cache
   // ----------
   generate
      if (L1D_LINES != 0) begin : g_l1d
         wishbone_pkg::bus_req_t cached_req;
         wishbone_pkg::bus_rsp_t cached_rsp;
         riscv_bus_split #(.BASE(BASE), .BYTES(BYTES), .CBO_ENABLED(CBO_ENABLED)) split (
            .clock(clock), .reset(reset), .hold(1'b0),
            .bus_req(data_req), .bus_rsp(data_rsp),
            .cached_req(cached_req), .cached_rsp(cached_rsp),
            .uncached_req(bus_data_req), .uncached_rsp(bus_data_rsp),
            .rsp_cached()
         );
         riscv_l1_cache #(.LINES(L1D_LINES), .READ_ONLY(1'b0), .CBO_ENABLED(CBO_ENABLED)) l1d (
            .clock(clock), .reset(reset),
            .flush_start(d_start), .flush_done(d_done), .selective(d_selective),
            .clean_first(d_first), .clean_last(d_last), .busy(d_busy),
            .bus_req(cached_req), .bus_rsp(cached_rsp), .read_line(),
            .line_req(line_data_req), .line_rsp(line_data_rsp),
            .events(events.d)
         );
      end else begin : g_no_l1d
         assign bus_data_req = data_req;
         assign data_rsp = bus_data_rsp;
         assign line_data_req = '0;
         assign events.d = '0;
         assign d_busy = 1'b0;
         // Nothing to write back.
         always_ff @(posedge clock) d_done <= d_start;
      end
   endgenerate

   // -----------------
   // Instruction cache
   // -----------------
   generate
      if (L1I_LINES != 0) begin : g_l1i
         wishbone_pkg::bus_req_t cached_req;
         wishbone_pkg::bus_rsp_t cached_rsp;
         logic [127:0] cached_line;
         logic rsp_cached;
         riscv_bus_split #(.BASE(BASE), .BYTES(BYTES)) split (
            .clock(clock), .reset(reset), .hold(inst_hold),
            .bus_req(inst_req), .bus_rsp(inst_rsp),
            .cached_req(cached_req), .cached_rsp(cached_rsp),
            .uncached_req(bus_inst_req), .uncached_rsp(bus_inst_rsp),
            .rsp_cached(rsp_cached)
         );
         riscv_l1_cache #(.LINES(L1I_LINES), .READ_ONLY(1'b1)) l1i (
            .clock(clock), .reset(reset),
            .flush_start(i_start), .flush_done(i_done), .selective(1'b0),
            .clean_first('0), .clean_last('0), .busy(i_busy),
            .bus_req(cached_req), .bus_rsp(cached_rsp), .read_line(cached_line),
            .line_req(line_inst_req), .line_rsp(line_inst_rsp),
            .events(events.i)
         );
         assign inst_line_valid = rsp_cached ? cached_rsp.Ack : bus_inst_line_valid;
         assign inst_line_data = rsp_cached ? cached_line : bus_inst_line_data;
      end else begin : g_no_l1i
         assign bus_inst_req = inst_req;
         assign inst_rsp = bus_inst_rsp;
         assign inst_line_valid = bus_inst_line_valid;
         assign inst_line_data = bus_inst_line_data;
         assign line_inst_req = '0;
         assign events.i = '0;
         assign i_busy = 1'b0;
         always_ff @(posedge clock) i_done <= i_start;
      end
   endgenerate
endmodule
