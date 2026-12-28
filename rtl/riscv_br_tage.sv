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
   output logic same_line
);
   typedef logic [riscv_pkg::BR_HISTORY_BITS-1:0] history_t;
   typedef struct packed {
      logic [6:0] tag;
      logic [2:0] counter;
      logic [1:0] useful;
   } tagged_t;
   typedef struct packed {
      logic short_hit, long_hit, taken, alternate, use_alternate;
   } lookup_t;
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
   logic [2:0] train_counter;
   logic [1:0] train_useful;

   function automatic logic [4:0] index_short(input logic [31:0] addr, input history_t hist);
      return addr[5:1] ^ addr[10:6] ^ {1'b0, hist[3:0]};
   endfunction

   function automatic logic [4:0] index_long(input logic [31:0] addr, input history_t hist);
      return addr[5:1] ^ addr[15:11] ^ hist[4:0] ^ hist[9:5] ^ {3'b0, hist[11:10]};
   endfunction

   function automatic logic [6:0] pc_tag(input logic [31:0] addr);
      return addr[7:1] ^ addr[14:8] ^ addr[21:15] ^ addr[28:22] ^ {4'b0, addr[31:29]};
   endfunction

   function automatic logic [6:0] tag_short(input logic [31:0] addr, input history_t hist);
      return pc_tag(addr) ^ {hist[3:0], hist[0], hist[3:2]};
   endfunction

   function automatic logic [6:0] tag_long(input logic [31:0] addr, input history_t hist);
      return pc_tag(addr) ^ hist[11:5] ^ {hist[4:0], hist[11:10]};
   endfunction

   function automatic lookup_t select_direction(input logic [31:0] addr, input history_t hist);
      lookup_t sel;
      logic [4:0] si, li;
      tagged_t provider;
      si = index_short(addr, hist);
      li = index_long(addr, hist);
      sel = '0;
      sel.short_hit = short_valid[si] && short_table[si].tag == tag_short(addr, hist);
      sel.long_hit = long_valid[li] && long_table[li].tag == tag_long(addr, hist);
      provider = sel.long_hit ? long_table[li] : short_table[si];
      sel.alternate = sel.long_hit && sel.short_hit ? short_table[si].counter[2] : base[addr[6:1]][1];
      // A newly allocated, weak provider defers to the shorter prediction.
      sel.use_alternate = provider.useful == 0 && (provider.counter == 3 || provider.counter == 4);
      sel.taken = sel.short_hit || sel.long_hit
         ? (sel.use_alternate ? sel.alternate : provider.counter[2]) : sel.alternate;
      return sel;
   endfunction

   function automatic logic [2:0] step_counter(input logic [2:0] old, input logic up);
      if (up && old != 7) return old + 1'b1;
      if (!up && old != 0) return old - 1'b1;
      return old;
   endfunction

   assign history_next =
        reset || invalidate ? '0
      : update.conditional ? {history[riscv_pkg::BR_HISTORY_BITS-2:0], update.taken}
      : history;

   always_ff @(posedge clock) begin
      if (reset || invalidate) begin
         lookup <= '0;
         btb_hit <= 1'b0;
      end else begin
         lookup <= select_direction(next_pc, history_next);
         btb_hit <= btb_valid[next_pc[4:1]] && btb_tag[next_pc[4:1]] == next_pc[31:5];
      end
      btb_hit_target <= btb_target[next_pc[4:1]];
      btb_next2 <= {btb_target[next_pc[4:1]], 1'b0} == next_pc + 32'd2;
      btb_next4 <= {btb_target[next_pc[4:1]], 1'b0} == next_pc + 32'd4;
   end

   assign train = select_direction(update.pc, update.history);
   assign train_short = index_short(update.pc, update.history);
   assign train_long = index_long(update.pc, update.history);
   assign train_counter = train.long_hit ? long_table[train_long].counter : short_table[train_short].counter;
   assign train_useful = train.long_hit ? long_table[train_long].useful : short_table[train_short].useful;

   always_comb begin
      logic conditional, direct, indirect;
      logic [31:0] offset;
      logic [4:0] low_sum;
      conditional = 1'b0;
      direct = 1'b0;
      indirect = 1'b0;
      offset = '0;
      if (insn[1:0] == 2'b11) begin
         conditional = insn[6:0] == 7'h63 && insn[14:13] != 2'b01;
         direct = insn[6:0] == 7'h6f;
         indirect = insn[6:0] == 7'h67 && insn[14:12] == 0;
         if (conditional)
            offset = {{20{insn[31]}}, insn[7], insn[30:25], insn[11:8], 1'b0};
         else
            offset = {{12{insn[31]}}, insn[19:12], insn[20], insn[30:21], 1'b0};
      end else begin
         conditional = insn[1:0] == 2'b01 && insn[15:14] == 2'b11;
         direct = insn[1:0] == 2'b01 && (insn[15:13] == 3'b001 || insn[15:13] == 3'b101);
         indirect = insn[1:0] == 2'b10 && insn[15:13] == 3'b100
            && insn[11:7] != 0 && insn[6:2] == 0;
         if (conditional)
            offset = {{24{insn[12]}}, insn[6:5], insn[2], insn[11:10], insn[4:3], 1'b0};
         else
            offset = {{21{insn[12]}}, insn[8], insn[10:9], insn[6], insn[7],
               insn[2], insn[11], insn[5:3], 1'b0};
      end
      prediction.history = history;
      prediction.taken = direct || (conditional && lookup.taken) || (indirect && btb_hit);
      prediction.target = indirect ? {btb_hit_target, 1'b0} : pc + offset;
      fallthrough =
           indirect ? (insn[1:0] == 2'b11 ? btb_next4 : btb_next2)
         : offset == (insn[1:0] == 2'b11 ? 32'd4 : 32'd2);
      // Direct targets stay in pc's line when the offset's upper bits cancel the
      // carry out of the low nibble, avoiding the full-width add and compare.
      low_sum = {1'b0, pc[3:0]} + {1'b0, offset[3:0]};
      same_line =
           indirect ? btb_hit_target[30:3] == pc[31:4]
         : low_sum[4] ? &offset[31:4]
         : ~|offset[31:4];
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
         if (update.conditional) begin
            logic [1:0] useful_next;
            history <= {history[riscv_pkg::BR_HISTORY_BITS-2:0], update.taken};
            useful_next = train_useful;
            if (train_counter[2] != train.alternate) begin
               if (train_counter[2] == update.taken && train_useful != 3)
                  useful_next = train_useful + 1'b1;
               else if (train_counter[2] != update.taken && train_useful != 0)
                  useful_next = train_useful - 1'b1;
            end
            if (train.long_hit) begin
               long_table[train_long].counter <= step_counter(train_counter, update.taken);
               long_table[train_long].useful <= useful_next;
            end else if (train.short_hit) begin
               short_table[train_short].counter <= step_counter(train_counter, update.taken);
               short_table[train_short].useful <= useful_next;
            end
            if (train.long_hit && train.short_hit && train.use_alternate)
               short_table[train_short].counter <= step_counter(short_table[train_short].counter, update.taken);
            else if (!(train.short_hit || train.long_hit) || train.use_alternate) begin
               if (update.taken && base[update.pc[6:1]] != 3)
                  base[update.pc[6:1]] <= base[update.pc[6:1]] + 1'b1;
               else if (!update.taken && base[update.pc[6:1]] != 0)
                  base[update.pc[6:1]] <= base[update.pc[6:1]] - 1'b1;
            end

            if (update.predicted_taken != update.taken && !train.long_hit) begin
               if (!train.short_hit && (!short_valid[train_short] || short_table[train_short].useful == 0)) begin
                  short_valid[train_short] <= 1'b1;
                  short_table[train_short] <= {tag_short(update.pc, update.history),
                     update.taken ? 3'd4 : 3'd3, 2'd0};
               end else if (!long_valid[train_long] || long_table[train_long].useful == 0) begin
                  long_valid[train_long] <= 1'b1;
                  long_table[train_long] <= {tag_long(update.pc, update.history),
                     update.taken ? 3'd4 : 3'd3, 2'd0};
               end else begin
                  if (!train.short_hit) short_table[train_short].useful <= short_table[train_short].useful - 1'b1;
                  long_table[train_long].useful <= long_table[train_long].useful - 1'b1;
               end
            end
         end
      end
   end
endmodule
