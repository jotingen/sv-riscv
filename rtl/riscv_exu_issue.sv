// Issue stage. ALU and branch operations wait in an IQ_DEPTH-entry queue (index 0 oldest)
// and up to ALU_UNITS of the oldest ready ones issue each cycle, one per ALU
// lane. The shared memory/control/mul-div lane has its own queue. A ready
// plain load can pass stalled arithmetic, but never another memory operation.
// Lanes 0..ALU_UNITS-1 are ALU lanes; lane ALU_UNITS is the ordered lane.
module riscv_exu_issue #(
   parameter int PHYS_REGS = 48,
   parameter int IQ_DEPTH = 8,
   parameter int ALU_UNITS = 1,
   parameter int PAYLOAD_BITS = 1,
   parameter int WAKE_PORTS = 1
) (
   input logic clock, reset, flush,
   // Renamed operation: {payload, ps1, ps2}.
   input logic [PAYLOAD_BITS + 2*$clog2(PHYS_REGS)-1:0] renamed,
   input logic dispatch, to_alu,
   output logic alu_ready, ordered_ready,
   // Source readiness is only looked up when an operation enters the scheduler
   // (from rename); waiting entries keep per-source ready bits that writebacks
   // set by tag broadcast.
   input logic ps1_ready, ps2_ready,
   input logic [WAKE_PORTS-1:0] wake_valid,
   input logic [$clog2(PHYS_REGS)-1:0] wake_pd[WAKE_PORTS],
   // ALU results in execute, written to the PRF on this edge.
   input logic [ALU_UNITS-1:0] early_valid,
   input logic [$clog2(PHYS_REGS)-1:0] early_pd[ALU_UNITS],
   input logic [1:0] ordered_unit,
   input logic ordered_load,
   input logic [3:0] ordered_eligible,
   output logic ordered_pending,
   output logic [PAYLOAD_BITS-1:0] ordered,
   output logic [ALU_UNITS:0] read_valid,
   output logic [PAYLOAD_BITS + 2*$clog2(PHYS_REGS)-1:0] read_uop[ALU_UNITS+1]
);
   localparam int LANES = ALU_UNITS + 1;
   localparam int PTAG_BITS = $clog2(PHYS_REGS);
   localparam int IQ_BITS = $clog2(IQ_DEPTH);
   localparam int SEL_BITS = $clog2(ALU_UNITS + 1);
   localparam int ORDERED_LANE = ALU_UNITS;
   localparam int ORDER_DEPTH = 3;
   localparam logic [1:0] MD_UNIT = 2'd3;
   // The scheduler treats the payload as opaque; only the two source tags matter.
   typedef struct packed {
      logic [PAYLOAD_BITS-1:0] payload;
      logic [PTAG_BITS-1:0] ps1, ps2;
   } queued_t;
   logic [IQ_DEPTH-1:0] iq_valid, iq_pick, iq_valid_next;
   // Source ready bits, before (iq_r*) and after (iq_r*_next) compaction.
   logic [IQ_DEPTH-1:0] iq_r1, iq_r2, iq_r1_woken, iq_r2_woken, iq_r1_next, iq_r2_next;
   typedef struct packed {
      queued_t packet;
      logic [1:0] unit_sel;
      logic load, r1, r2;
   } ordered_t;
   ordered_t oq[ORDER_DEPTH], oq_next[ORDER_DEPTH];
   logic [$clog2(ORDER_DEPTH+1)-1:0] oq_count, oq_count_next;
   logic ordered_pick, skip_md;
   logic renamed_r1, renamed_r2;
   queued_t incoming;
   queued_t iq[IQ_DEPTH], iq_next[IQ_DEPTH], selected[LANES];
   queued_t ordered_selected;
   // Number of picked entries older than each entry: its lane, and how far
   // the entry moves down when the picked ones leave.
   logic [SEL_BITS-1:0] older_picks[IQ_DEPTH];
   logic [SEL_BITS-1:0] picks;
   logic [IQ_BITS:0] iq_count, iq_slot;
   logic [LANES-1:0] select_valid;
   assign ordered = oq[0].packet.payload;
   assign ordered_pending = oq_count != 0;
   assign ordered_ready = int'(oq_count) < ORDER_DEPTH || ordered_pick;

   always_comb begin
      ordered_pick = 1'b0;
      ordered_selected = '0;
      skip_md = 1'b1;
      oq_count_next = oq_count;
      for (int i = 0; i < ORDER_DEPTH; i++) oq_next[i] = oq[i];
      for (int i = 0; i < ORDER_DEPTH; i++) begin
         if (i < int'(oq_count)) begin
            if (!ordered_pick && (i == 0 || (skip_md && oq[i].load))
               && ordered_eligible[oq[i].unit_sel]
               && source_available(oq[i].r1, oq[i].packet.ps1)
               && source_available(oq[i].r2, oq[i].packet.ps2)) begin
               ordered_pick = 1'b1;
               ordered_selected = oq[i].packet;
               oq_count_next = oq_count - 1'b1;
            end else begin
               oq_next[ordered_pick ? i-1 : i] = {
                  oq[i].packet, oq[i].unit_sel, oq[i].load,
                  oq[i].r1 | woken(oq[i].packet.ps1),
                  oq[i].r2 | woken(oq[i].packet.ps2)
               };
            end
            skip_md &= oq[i].unit_sel == MD_UNIT;
         end
      end
   end

   always_ff @(posedge clock) begin
      if (reset || flush) oq_count <= '0;
      else begin
         oq_count <= oq_count_next;
         for (int i = 0; i < ORDER_DEPTH; i++) begin
            if (dispatch && !to_alu && i == int'(oq_count_next))
               oq[i] <= {incoming, ordered_unit, ordered_load, renamed_r1, renamed_r2};
            else oq[i] <= oq_next[i];
         end
         if (dispatch && !to_alu) oq_count <= oq_count_next + 1'b1;
      end
   end

   // Operand readiness and forwarding
   // A selected consumer reads after the current ALU results reach the PRF.
   function automatic logic source_available(input logic ready, input logic [PTAG_BITS-1:0] src);
      logic available;
      available = ready;
      for (int u = 0; u < ALU_UNITS; u++) begin
         available = available | (early_valid[u] & (early_pd[u] == src));
      end
      return available;
   endfunction

   // Written to the PRF on this edge.
   function automatic logic woken(input logic [PTAG_BITS-1:0] src);
      logic hit;
      hit = 1'b0;
      for (int p = 0; p < WAKE_PORTS; p++) begin
         hit = hit | (wake_valid[p] & (wake_pd[p] == src));
      end
      return hit;
   endfunction

   assign incoming = renamed;
   // Include the wake bus that woken() reads so dispatch sees same-cycle writeback.
   always_comb begin
      renamed_r1 = ps1_ready | woken(incoming.ps1);
      renamed_r2 = ps2_ready | woken(incoming.ps2);
   end

   // ------------------------------
   // Issue selection and compaction
   // ------------------------------
   always_comb begin
      // Oldest-first pick of up to ALU_UNITS ready entries.
      picks = '0;
      iq_count = '0;
      for (int i = 0; i < IQ_DEPTH; i++) begin
         older_picks[i] = picks;
         iq_pick[i] =
              iq_valid[i]
            & (int'(picks) < ALU_UNITS)
            & source_available(iq_r1[i], iq[i].ps1)
            & source_available(iq_r2[i], iq[i].ps2);
         picks = picks + SEL_BITS'(iq_pick[i]);
         iq_count = iq_count + (IQ_BITS + 1)'(iq_valid[i]);
      end

      select_valid = '0;
      for (int lane = 0; lane < LANES; lane++) selected[lane] = '0;
      for (int lane = 0; lane < ALU_UNITS; lane++) begin
         for (int i = 0; i < IQ_DEPTH; i++) begin
            if (iq_pick[i] && int'(older_picks[i]) == lane) begin
               select_valid[lane] = 1'b1;
               selected[lane] = iq[i];
            end
         end
      end

      // Compact: an unpicked entry moves down by the number of older picks, so
      // each slot only looks at most ALU_UNITS entries above itself.
      iq_valid_next = '0;
      for (int i = 0; i < IQ_DEPTH; i++) begin
         iq_r1_woken[i] = iq_r1[i] | woken(iq[i].ps1);
         iq_r2_woken[i] = iq_r2[i] | woken(iq[i].ps2);
      end
      for (int j = 0; j < IQ_DEPTH; j++) begin
         iq_next[j] = iq[j];
         iq_r1_next[j] = iq_r1_woken[j];
         iq_r2_next[j] = iq_r2_woken[j];
         for (int k = 0; k <= ALU_UNITS; k++) begin
            if (j + k < IQ_DEPTH) begin
               if (iq_valid[j+k] && !iq_pick[j+k] && int'(older_picks[j+k]) == k) begin
                  iq_valid_next[j] = 1'b1;
                  iq_next[j] = iq[j+k];
                  iq_r1_next[j] = iq_r1_woken[j+k];
                  iq_r2_next[j] = iq_r2_woken[j+k];
               end
            end
         end
      end
      iq_slot = iq_count - (IQ_BITS + 1)'(picks);

      selected[ORDERED_LANE] = ordered_selected;
      select_valid[ORDERED_LANE] = ordered_pick;
      alu_ready = !iq_valid[IQ_DEPTH-1] || picks != 0;
   end

   // Queue and read-lane state
   always_ff @(posedge clock) begin
      if (reset || flush) begin
         iq_valid <= '0;
         read_valid <= '0;
      end else begin
         read_valid <= select_valid;
         for (int lane = 0; lane < LANES; lane++) begin
            if (select_valid[lane]) read_uop[lane] <= selected[lane];
         end
         iq_valid <= iq_valid_next;
         for (int i = 0; i < IQ_DEPTH; i++) iq[i] <= iq_next[i];
         iq_r1 <= iq_r1_next;
         iq_r2 <= iq_r2_next;
         if (dispatch && to_alu) iq_valid[iq_slot[IQ_BITS-1:0]] <= 1'b1;
      end
      // The first free slot after compaction holds no valid entry, so its payload
      // is written every cycle; only the valid bit waits on dispatch.
      if (int'(iq_slot) < IQ_DEPTH) begin
         iq[iq_slot[IQ_BITS-1:0]] <= incoming;
         iq_r1[iq_slot[IQ_BITS-1:0]] <= renamed_r1;
         iq_r2[iq_slot[IQ_BITS-1:0]] <= renamed_r2;
      end
   end
endmodule
