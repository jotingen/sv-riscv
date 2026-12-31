// Compact TAGE: 64 bimodal entries, 32 tagged entries per history length
// (4 and 12), and a 16-entry indirect target cache. History shifts at retirement
// only; each prediction carries its lookup history back for training. Table
// lookups are made a cycle ahead from next_pc (the fetch head's next-state
// address), so a same-cycle training write to that entry is not seen.
module riscv_br_tage (
   input logic clock, reset, invalidate,
   input logic [31:0] pc, insn, next_pc,
   input riscv_pkg::br_update_t update,
   output riscv_pkg::br_prediction_t prediction,
   // The predicted target is the sequential successor, so no redirect is needed.
   output logic fallthrough,
   // The predicted target lies in the same 16-byte line as pc.
   output logic same_line,
   output logic uses_lookup
);
   // ---------------
   // Predictor state
   // ---------------
   typedef logic [riscv_pkg::BR_HISTORY_BITS-1:0] history_t;
   typedef struct packed {
      logic [6:0] tag;
      logic [2:0] counter;
      logic [1:0] useful;
   } tagged_t;
   typedef struct packed {
      logic short_hit, long_hit, taken, alternate, use_alternate;
   } lookup_t;
   localparam int FETCH = 0, RETIRE = 1;
   history_t history, history_next;
   logic [1:0] base[64];
   logic [31:0] short_valid, long_valid;
   tagged_t short_table[32], long_table[32];
   logic [15:0] btb_valid;
   logic [26:0] btb_tag[16];
   logic [30:0] btb_target[16];
   lookup_t train, lookup;
   logic btb_hit, btb_next2, btb_next4;
   logic [30:0] btb_hit_target;
   logic [4:0] train_short, train_long;
   logic [6:0] train_short_tag, train_long_tag;
   logic [2:0] train_counter;
   logic [1:0] train_useful;
   // Registered training reads (see Predictor training).
   riscv_pkg::br_update_t update_q;
   lookup_t train_q;
   logic [4:0] train_short_q, train_long_q;
   logic [6:0] train_short_tag_q, train_long_tag_q;
   logic [2:0] train_counter_q, short_counter_q;
   logic [1:0] train_useful_q, short_useful_q, long_useful_q, base_q;
   logic short_valid_q, long_valid_q;
   genvar port;

   // ---------------------
   // Direction table reads
   // ---------------------
   lookup_t lookup_next;
   generate
   for (port = FETCH; port <= RETIRE; port = port + 1) begin : g_direction
      logic [31:0] addr;
      history_t hist;
      logic [4:0] short_index, long_index;
      logic [6:0] pc_tag, short_tag, long_tag;
      tagged_t short_entry, long_entry, provider;
      logic short_hit, long_hit, taken, alternate, use_alternate;
      lookup_t result;

      assign addr = port == FETCH ? next_pc : update.pc;
      assign hist = port == FETCH ? history_next : update.history;
      assign short_index = addr[5:1] ^ addr[10:6] ^ {1'b0, hist[3:0]};
      assign long_index = addr[5:1] ^ addr[15:11] ^ hist[4:0] ^ hist[9:5] ^ {3'b0, hist[11:10]};
      assign pc_tag = addr[7:1] ^ addr[14:8] ^ addr[21:15] ^ addr[28:22] ^ {4'b0, addr[31:29]};
      assign short_tag = pc_tag ^ {hist[3:0], hist[0], hist[3:2]};
      assign long_tag = pc_tag ^ hist[11:5] ^ {hist[4:0], hist[11:10]};
      assign short_entry = short_table[short_index];
      assign long_entry = long_table[long_index];
      assign short_hit = short_valid[short_index] && short_entry.tag == short_tag;
      assign long_hit = long_valid[long_index] && long_entry.tag == long_tag;
      assign provider = long_hit ? long_entry : short_entry;
      assign alternate =
           long_hit && short_hit
         ? short_entry.counter[2]
         : base[addr[6:1]][1];
      // A newly allocated, weak provider defers to the shorter prediction.
      assign use_alternate = provider.useful == 0 && (provider.counter == 3 || provider.counter == 4);
      assign taken = short_hit || long_hit ? (use_alternate ? alternate : provider.counter[2]) : alternate;
      assign result = {short_hit, long_hit, taken, alternate, use_alternate};

      if (port == FETCH) begin : g_fetch
         assign lookup_next = result;
      end else begin : g_retire
         assign train = result;
         assign train_short = short_index;
         assign train_long = long_index;
         assign train_short_tag = short_tag;
         assign train_long_tag = long_tag;
         assign train_counter = provider.counter;
         assign train_useful = provider.useful;
      end
   end
   endgenerate

   // Registered fetch lookup
   assign history_next =
        reset || invalidate
      ? '0
      : update_q.conditional ? {history[riscv_pkg::BR_HISTORY_BITS-2:0], update_q.taken}
      : history;

   always_ff @(posedge clock) begin
      if (reset || invalidate) begin
         lookup <= '0;
         btb_hit <= 1'b0;
      end else begin
         lookup <= lookup_next;
         btb_hit <= btb_valid[next_pc[4:1]] && btb_tag[next_pc[4:1]] == next_pc[31:5];
      end
      btb_hit_target <= btb_target[next_pc[4:1]];
      btb_next2 <= {btb_target[next_pc[4:1]], 1'b0} == next_pc + 32'd2;
      btb_next4 <= {btb_target[next_pc[4:1]], 1'b0} == next_pc + 32'd4;
   end

   // -----------------------------
   // Instruction and target decode
   // -----------------------------
   logic word_insn, conditional, word_conditional, compressed_conditional;
   logic direct, indirect, compressed_indirect;
   logic [31:0] offset, word_offset, compressed_offset;
   logic [4:0] low_sum;

   // Select the corresponding branch only on a definite match, as with if.
   assign word_insn = insn[1:0] === 2'b11;
   assign word_conditional = insn[6:0] == 7'h63 && insn[14:13] != 2'b01;
   assign compressed_conditional = insn[1:0] == 2'b01 && insn[15:14] == 2'b11;
   assign conditional = word_insn ? word_conditional : compressed_conditional;
   assign direct =
        word_insn
      ? insn[6:0] == 7'h6f
      : insn[1:0] == 2'b01 && (insn[15:13] == 3'b001 || insn[15:13] == 3'b101);
   assign compressed_indirect =
        insn[1:0] == 2'b10 && insn[15:13] == 3'b100
      && insn[11:7] != 0 && insn[6:2] == 0;
   assign indirect = word_insn ? insn[6:0] == 7'h67 && insn[14:12] == 0 : compressed_indirect;
   assign word_offset =
        word_conditional === 1'b1
      ? {{20{insn[31]}}, insn[7], insn[30:25], insn[11:8], 1'b0}
      : {{12{insn[31]}}, insn[19:12], insn[20], insn[30:21], 1'b0};
   assign compressed_offset =
        compressed_conditional === 1'b1
      ? {{24{insn[12]}}, insn[6:5], insn[2], insn[11:10], insn[4:3], 1'b0}
      : {{21{insn[12]}}, insn[8], insn[10:9], insn[6], insn[7], insn[2], insn[11], insn[5:3], 1'b0};
   assign offset = word_insn ? word_offset : compressed_offset;
   assign prediction.history = history;
   assign uses_lookup = conditional || indirect;
   assign prediction.taken = direct || (conditional && lookup.taken) || (indirect && btb_hit);
   assign prediction.target = indirect ? {btb_hit_target, 1'b0} : pc + offset;
   assign fallthrough =
        indirect
      ? (insn[1:0] == 2'b11 ? btb_next4 : btb_next2)
      : offset == (insn[1:0] == 2'b11 ? 32'd4 : 32'd2);
   // Direct targets stay in pc's line when the offset's upper bits cancel the
   // carry out of the low nibble, avoiding the full-width add and compare.
   assign low_sum = {1'b0, pc[3:0]} + {1'b0, offset[3:0]};
   assign same_line =
        indirect
      ? btb_hit_target[30:3] == pc[31:4]
      : low_sum[4] ? &offset[31:4] : ~|offset[31:4];

   // ------------------
   // Predictor training
   // ------------------
   // Training reads the tables in one cycle and writes them the next, keeping the
   // update history's index hash and table reads off the write path. Back-to-back
   // updates to one entry may train from a stale read, which only costs accuracy.
   function automatic logic [2:0] step_counter(input logic [2:0] old, input logic up);
      if (up && old != 7) return old + 1'b1;
      if (!up && old != 0) return old - 1'b1;
      return old;
   endfunction

   always_ff @(posedge clock) begin
      if (reset || invalidate) update_q <= '0;
      else update_q <= update;
      train_q <= train;
      train_short_q <= train_short;
      train_long_q <= train_long;
      train_short_tag_q <= train_short_tag;
      train_long_tag_q <= train_long_tag;
      train_counter_q <= train_counter;
      train_useful_q <= train_useful;
      short_counter_q <= short_table[train_short].counter;
      short_useful_q <= short_table[train_short].useful;
      long_useful_q <= long_table[train_long].useful;
      short_valid_q <= short_valid[train_short];
      long_valid_q <= long_valid[train_long];
      base_q <= base[update.pc[6:1]];
   end

   always_ff @(posedge clock) begin
      if (reset || invalidate) begin
         history <= '0;
         short_valid <= '0;
         long_valid <= '0;
         btb_valid <= '0;
         for (int i = 0; i < 64; i++) base[i] <= 2'b01;
      end else begin
         if (update.indirect) begin
            btb_valid[update.pc[4:1]] <= 1'b1;
            btb_tag[update.pc[4:1]] <= update.pc[31:5];
            btb_target[update.pc[4:1]] <= update.target[31:1];
         end
         if (update_q.conditional) begin
            logic [1:0] useful_next;
            history <= {history[riscv_pkg::BR_HISTORY_BITS-2:0], update_q.taken};
            useful_next = train_useful_q;
            if (train_counter_q[2] != train_q.alternate) begin
               if (train_counter_q[2] == update_q.taken && train_useful_q != 3)
                  useful_next = train_useful_q + 1'b1;
               else if (train_counter_q[2] != update_q.taken && train_useful_q != 0)
                  useful_next = train_useful_q - 1'b1;
            end
            if (train_q.long_hit) begin
               long_table[train_long_q].counter <= step_counter(train_counter_q, update_q.taken);
               long_table[train_long_q].useful <= useful_next;
            end else if (train_q.short_hit) begin
               short_table[train_short_q].counter <= step_counter(train_counter_q, update_q.taken);
               short_table[train_short_q].useful <= useful_next;
            end
            if (train_q.long_hit && train_q.short_hit && train_q.use_alternate)
               short_table[train_short_q].counter <= step_counter(short_counter_q, update_q.taken);
            else if (!(train_q.short_hit || train_q.long_hit) || train_q.use_alternate) begin
               if (update_q.taken && base_q != 3)
                  base[update_q.pc[6:1]] <= base_q + 1'b1;
               else if (!update_q.taken && base_q != 0)
                  base[update_q.pc[6:1]] <= base_q - 1'b1;
            end

            if (update_q.predicted_taken != update_q.taken && !train_q.long_hit) begin
               if (!train_q.short_hit && (!short_valid_q || short_useful_q == 0)) begin
                  short_valid[train_short_q] <= 1'b1;
                  short_table[train_short_q] <=
                     {train_short_tag_q,
                        update_q.taken ? 3'd4 : 3'd3, 2'd0};
               end else if (!long_valid_q || long_useful_q == 0) begin
                  long_valid[train_long_q] <= 1'b1;
                  long_table[train_long_q] <=
                     {train_long_tag_q,
                        update_q.taken ? 3'd4 : 3'd3, 2'd0};
               end else begin
                  if (!train_q.short_hit) short_table[train_short_q].useful <= short_useful_q - 1'b1;
                  long_table[train_long_q].useful <= long_useful_q - 1'b1;
               end
            end
         end
      end
   end
endmodule
