// Issue stage. ALU and branch operations wait in an IQ_DEPTH-entry queue (index 0 oldest)
// and up to ALU_UNITS of the oldest ready ones issue each cycle, one per ALU
// lane. Control, load/store, and mul/div operations wait in a single in-order
// slot and issue on the ordered lane (ALU_UNITS) once the unit class they need
// is eligible; execute steers them to a free unit of that class.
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
   // prf_ready is only looked up when an operation enters the scheduler; waiting
   // entries keep per-source ready bits that writebacks set by tag broadcast.
   input logic [PHYS_REGS-1:0] prf_ready,
   input logic [WAKE_PORTS-1:0] wake_valid,
   input logic [$clog2(PHYS_REGS)-1:0] wake_pd[WAKE_PORTS],
   // ALU results in execute, written to the PRF on this edge.
   input logic [ALU_UNITS-1:0] early_valid,
   input logic [$clog2(PHYS_REGS)-1:0] early_pd[ALU_UNITS],
   input logic ordered_eligible,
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
   // The scheduler treats the payload as opaque; only the two source tags matter.
   typedef struct packed {
      logic [PAYLOAD_BITS-1:0] payload;
      logic [PTAG_BITS-1:0] ps1, ps2;
   } queued_t;
   logic [IQ_DEPTH-1:0] iq_valid, iq_pick, iq_valid_next;
   // Source ready bits, before (iq_r*) and after (iq_r*_next) compaction.
   logic [IQ_DEPTH-1:0] iq_r1, iq_r2, iq_r1_woken, iq_r2_woken, iq_r1_next, iq_r2_next;
   logic ordered_r1, ordered_r2, renamed_r1, renamed_r2;
   queued_t incoming;
   queued_t iq[IQ_DEPTH], iq_next[IQ_DEPTH], ordered_entry, selected[LANES];
   // Number of picked entries older than each entry: its lane, and how far
   // the entry moves down when the picked ones leave.
   logic [SEL_BITS-1:0] older_picks[IQ_DEPTH];
   logic [SEL_BITS-1:0] picks;
   logic [IQ_BITS:0] iq_count, iq_slot;
   logic [LANES-1:0] select_valid;
   assign ordered = ordered_entry.payload;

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
      renamed_r1 = prf_ready[incoming.ps1] | woken(incoming.ps1);
      renamed_r2 = prf_ready[incoming.ps2] | woken(incoming.ps2);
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

      selected[ORDERED_LANE] = ordered_entry;
      select_valid[ORDERED_LANE] =
           ordered_pending
         & ordered_eligible
         & source_available(ordered_r1, ordered_entry.ps1)
         & source_available(ordered_r2, ordered_entry.ps2);
      alu_ready = !iq_valid[IQ_DEPTH-1] || picks != 0;
      ordered_ready = !ordered_pending || select_valid[ORDERED_LANE];
   end

   // Queue and read-lane state
   always_ff @(posedge clock) begin
      if (reset || flush) begin
         iq_valid <= '0;
         ordered_pending <= 1'b0;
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
         ordered_r1 <= ordered_r1 | woken(ordered_entry.ps1);
         ordered_r2 <= ordered_r2 | woken(ordered_entry.ps2);
         if (select_valid[ORDERED_LANE]) ordered_pending <= 1'b0;
         if (dispatch) begin
            if (to_alu) begin
               iq_valid[iq_slot[IQ_BITS-1:0]] <= 1'b1;
            end else begin
               ordered_pending <= 1'b1;
               ordered_entry <= incoming;
               ordered_r1 <= renamed_r1;
               ordered_r2 <= renamed_r2;
            end
         end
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
