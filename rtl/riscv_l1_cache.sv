// Direct-mapped L1 cache with 16-byte lines held in block RAM.
//
// CPU side: 32-bit pipelined Wishbone. A request is accepted each cycle while
// lookups hit; each is looked up the cycle after acceptance and answered (Ack
// or Err) the cycle after that, in request order. A miss services its line
// (victim writeback, then fill) while the request accepted behind it waits in a
// replay slot; Stall is held only while that slot is occupied, while a line is
// being serviced, or during a maintenance walk. A store hit forwards its line to
// the next lookup, so a following load of the same line sees the store.
// Line side: 128-bit Wishbone line reads and writes to the next level, one
// outstanding at a time; the cache holds Stb until Stall drops, then waits for
// Ack. Word w of a line occupies Data[w*32 +: 32].
//
// READ_ONLY=0 (data cache): write-back, write-allocate. A flush writes back
// every dirty line and invalidates the cache; a selective clean writes back the
// dirty lines in [clean_first, clean_last] and keeps them valid. The requester
// holds selective and both bounds stable until flush_done.
// READ_ONLY=1 (instruction cache): writes are answered with Err. A flush
// invalidates the cache, so refetches see data written back by the L1D.
// After reset the cache invalidates every line before serving requests. busy
// marks a pending or active reset/maintenance walk.
module riscv_l1_cache #(
   parameter int LINES = 512,
   parameter bit READ_ONLY = 1'b0,
   parameter int ADDR_W = 32,
   parameter bit CBO_ENABLED = 0
) (
   input logic clock,
   input logic reset,
   input logic flush_start,
   output logic flush_done,
   input logic selective,
   input logic [ADDR_W-1:4] clean_first, clean_last,
   output logic busy,
   input wishbone_pkg::bus_req_t bus_req,
   output wishbone_pkg::bus_rsp_t bus_rsp,
   // READ_ONLY caches return the full line alongside a successful word Ack.
   output logic [127:0] read_line,
   output wishbone_pkg::dst_req_t line_req,
   input wishbone_pkg::dst_rsp_t line_rsp,
   output riscv_pkg::l1_cache_events_t events
);
   localparam int IDX_W = $clog2(LINES);
   localparam int TAG_W = ADDR_W - IDX_W - 4;

   typedef struct packed {
      logic valid;
      logic dirty;
      logic [TAG_W-1:0] tag;
   } tag_t;

   import riscv_pkg::CBO_NONE, riscv_pkg::CBO_ZERO, riscv_pkg::CBO_CLEAN;
   import riscv_pkg::CBO_FLUSH, riscv_pkg::CBO_INVAL;
   typedef enum logic [2:0] {S_RUN, S_WB, S_FILL, S_WALK_RD, S_WALK_CHK, S_ZERO} state_t;

   function automatic logic [IDX_W-1:0] idx_of(input logic [31:0] adr);
      return adr[IDX_W+3:4];
   endfunction

   function automatic logic [TAG_W-1:0] tag_of(input logic [31:0] adr);
      return adr[ADDR_W-1:IDX_W+4];
   endfunction

   // Byte enables and data of a request's word within a line
   function automatic logic [15:0] line_be(input wishbone_pkg::bus_req_t req);
      return 16'(req.Sel) << (4 * req.Adr[3:2]);
   endfunction

   function automatic logic [127:0] merge(input logic [127:0] line, input wishbone_pkg::bus_req_t req);
      logic [15:0] be;
      be = line_be(req);
      for (int b = 0; b < 16; b++)
         if (req.We && be[b]) line[b*8+:8] = req.Data[(b%4)*8+:8];
      return line;
   endfunction

   state_t state;
   // Lookup stage: the RAMs present s1's line this cycle.
   logic s1_valid;
   wishbone_pkg::bus_req_t s1;
   // Accepted behind a miss; reread once the miss is serviced.
   logic pend_valid;
   wishbone_pkg::bus_req_t pend;
   // Request whose line is being written back and filled.
   wishbone_pkg::bus_req_t miss;
   logic accept, replay, s1_err, s1_hit, s1_miss, lookup_store;
   logic [3:0] s1_cbo, miss_cbo;
   logic cbo_wb, cbo_zero, cbo_inval, cbo_mgmt, cbo_wb_err;
   logic rsp_ack, rsp_err;
   logic [31:0] rsp_data;
   logic rsp_tga, rsp_tgd;
   logic [3:0] rsp_tgc;

   // Store-hit forwarding to the lookup that read the RAMs during the write
   logic fwd_valid;
   logic [IDX_W-1:0] fwd_idx;
   tag_t fwd_tag;
   logic [127:0] fwd_data;
   tag_t cur_tag;
   logic [127:0] cur_data;

   logic walking, walk_wb, walk_is_flush, walk_dirty, flush_pending;
   logic [IDX_W-1:0] walk_idx, walk_end;

   logic [ADDR_W-5:0] victim_line;
   logic [127:0] victim_data;
   logic line_acc;

   logic [IDX_W-1:0] raddr;
   tag_t tag_q;
   logic [127:0] data_q;
   logic tag_we, data_we;
   logic [IDX_W-1:0] tag_waddr, data_waddr;
   tag_t tag_wdata;
   logic [127:0] data_wdata;
   logic [15:0] data_be;
   logic [127:0] fill_line;

   assign busy =
        walking
      | flush_pending;

   assign walk_dirty =
        walk_wb
      & tag_q.valid
      & tag_q.dirty
      & (  !selective
         | (  ({tag_q.tag, walk_idx} >= clean_first)
            & ({tag_q.tag, walk_idx} <= clean_last)
           )
        );

   riscv_cache_ram #(.DEPTH(LINES), .WIDTH($bits(tag_t))) tag_ram (
      .clock(clock), .raddr(raddr), .rdata(tag_q),
      .we(tag_we), .waddr(tag_waddr), .wdata(tag_wdata), .be(1'b1)
   );

   riscv_cache_ram #(.DEPTH(LINES), .WIDTH(128), .BYTE_EN(1'b1)) data_ram (
      .clock(clock), .raddr(raddr), .rdata(data_q),
      .we(data_we), .waddr(data_waddr), .wdata(data_wdata), .be(data_be)
   );

   // ------------
   // CPU pipeline
   // ------------
   always_comb begin
      bus_rsp = '0;
      bus_rsp.Stall =
           (state != S_RUN)
         | pend_valid
         | flush_pending;
      bus_rsp.Ack = rsp_ack;
      bus_rsp.Err = rsp_err;
      bus_rsp.Data = rsp_data;
      bus_rsp.Tga = rsp_tga;
      bus_rsp.Tgd = rsp_tgd;
      bus_rsp.Tgc = rsp_tgc;
   end

   assign accept =
        bus_req.Cyc
      & bus_req.Stb
      & ~bus_rsp.Stall;
   assign replay =
        (state == S_RUN)
      & pend_valid;

   always_comb begin
      cur_tag = tag_q;
      cur_data = data_q;
      if (fwd_valid && fwd_idx == idx_of(s1.Adr)) begin
         cur_tag = fwd_tag;
         cur_data = fwd_data;
      end
   end

   assign s1_err =
        READ_ONLY
      & s1.We;
   assign s1_hit =
        cur_tag.valid
      & (cur_tag.tag == tag_of(s1.Adr));
   assign s1_cbo = !READ_ONLY && CBO_ENABLED ? s1.Tgc : CBO_NONE;
   assign miss_cbo = !READ_ONLY && CBO_ENABLED && !walking ? miss.Tgc : CBO_NONE;
   assign cbo_wb =
        cur_tag.valid && cur_tag.dirty
      && (  (s1_cbo == CBO_ZERO && !s1_hit)
         || ((s1_cbo == CBO_CLEAN || s1_cbo == CBO_FLUSH) && s1_hit)
         );
   assign cbo_zero = state == S_RUN && s1_valid && s1_cbo == CBO_ZERO && !cbo_wb;
   assign cbo_inval =
        state == S_RUN && s1_valid && s1_hit
      && (s1_cbo == CBO_INVAL || (s1_cbo == CBO_FLUSH && !cbo_wb));
   assign cbo_mgmt = miss_cbo == CBO_CLEAN || miss_cbo == CBO_FLUSH;
   assign cbo_wb_err = miss_cbo != CBO_NONE && (line_rsp.Err || line_rsp.Rty);
   assign s1_miss =
        (state == S_RUN)
      & s1_valid
      & ~s1_err
      & (s1_cbo == CBO_NONE ? !s1_hit : cbo_wb);
   assign lookup_store =
        (state == S_RUN)
      & s1_valid
      & ~s1_err
      & s1_hit
      & (s1_cbo == CBO_NONE)
      & s1.We;
   assign fill_line = merge(line_rsp.Data, miss);

   always_comb begin
      if (walking) raddr = walk_idx;
      else if (pend_valid) raddr = idx_of(pend.Adr);
      else raddr = idx_of(bus_req.Adr);
   end

   // Line-side master
   always_comb begin
      line_req = '0;
      line_req.Sel = 4'hF;
      if (state == S_WB) begin
         line_req.Cyc = 1'b1;
         line_req.Stb = !line_acc;
         line_req.We = 1'b1;
         line_req.Adr = 32'({victim_line, 4'd0});
         line_req.Data = victim_data;
         // The next level must not allocate a line on a clean miss.
         line_req.Tga = (walking && selective) || cbo_mgmt;
      end
      if (state == S_FILL) begin
         line_req.Cyc = 1'b1;
         line_req.Stb = !line_acc;
         line_req.Adr = 32'({miss.Adr[ADDR_W-1:4], 4'd0});
      end
   end

   // RAM write ports
   always_comb begin
      tag_we = 1'b0;
      tag_waddr = idx_of(s1.Adr);
      tag_wdata = '{valid: 1'b1, dirty: 1'b1, tag: tag_of(s1.Adr)};
      data_we = 1'b0;
      data_waddr = idx_of(s1.Adr);
      data_wdata = {4{s1.Data}};
      data_be = line_be(s1);
      case (state)
         S_RUN: begin
            if (!READ_ONLY && (lookup_store || cbo_zero)) begin
               tag_we = 1'b1;
               data_we = 1'b1;
               if (cbo_zero) begin
                  data_wdata = '0;
                  data_be = '1;
               end
            end else if (cbo_inval) begin
               tag_we = 1'b1;
               tag_wdata = '0;
            end
         end
         S_FILL:
            if (line_rsp.Ack) begin
               tag_we = 1'b1;
               tag_waddr = idx_of(miss.Adr);
               tag_wdata = '{valid: 1'b1, dirty: miss.We, tag: tag_of(miss.Adr)};
               data_we = 1'b1;
               data_waddr = idx_of(miss.Adr);
               data_wdata = fill_line;
               data_be = '1;
            end
         S_WALK_CHK:
            if (!(selective && walk_is_flush) && !walk_dirty) begin
               tag_we = 1'b1;
               tag_waddr = walk_idx;
               tag_wdata = '0;
            end
         S_WB:
            if (walking && line_rsp.Ack) begin
               tag_we = 1'b1;
               tag_waddr = walk_idx;
               tag_wdata = '0;
               if (selective) tag_wdata = '{valid: 1'b1, dirty: 1'b0, tag: victim_line[ADDR_W-5:IDX_W]};
            end else if (cbo_mgmt && line_rsp.Ack && !cbo_wb_err) begin
               tag_we = 1'b1;
               tag_waddr = idx_of(miss.Adr);
               tag_wdata = '{valid: miss_cbo == CBO_CLEAN, dirty: 1'b0, tag: tag_of(miss.Adr)};
            end
         S_ZERO:
            if (CBO_ENABLED && !READ_ONLY) begin
               tag_we = 1'b1;
               tag_waddr = idx_of(miss.Adr);
               tag_wdata = '{valid: 1'b1, dirty: 1'b1, tag: tag_of(miss.Adr)};
               data_we = 1'b1;
               data_waddr = idx_of(miss.Adr);
               data_wdata = '0;
               data_be = '1;
            end
         default: ;
      endcase
   end

   always_ff @(posedge clock) begin
      rsp_ack <= 1'b0;
      rsp_err <= 1'b0;
      flush_done <= 1'b0;
      fwd_valid <= 1'b0;
      if (flush_start) flush_pending <= 1'b1;
      case (state)
         S_RUN: begin
            if (s1_valid) begin
               rsp_tga <= s1.Tga;
               rsp_tgd <= s1.Tgd;
               rsp_tgc <= s1.Tgc;
            end
            if (s1_valid && s1_err) begin
               rsp_err <= 1'b1;
               rsp_data <= '0;
            end else if (s1_valid && s1_cbo != CBO_NONE && !cbo_wb) begin
               rsp_ack <= 1'b1;
               rsp_data <= '0;
               if (cbo_zero || cbo_inval) begin
                  fwd_valid <= 1'b1;
                  fwd_idx <= idx_of(s1.Adr);
                  fwd_tag <= tag_wdata;
                  fwd_data <= '0;
               end
            end else if (s1_valid && s1_cbo == CBO_NONE && s1_hit) begin
               rsp_ack <= 1'b1;
               rsp_data <= cur_data[s1.Adr[3:2]*32+:32];
               if (READ_ONLY) read_line <= cur_data;
               if (s1.We) begin
                  fwd_valid <= 1'b1;
                  fwd_idx <= idx_of(s1.Adr);
                  fwd_tag <= '{valid: 1'b1, dirty: 1'b1, tag: tag_of(s1.Adr)};
                  fwd_data <= merge(cur_data, s1);
               end
            end
            if (s1_miss) begin
               miss <= s1;
               victim_line <= {cur_tag.tag, idx_of(s1.Adr)};
               victim_data <= cur_data;
               state <= cur_tag.valid && cur_tag.dirty ? S_WB : S_FILL;
               s1_valid <= 1'b0;
               if (accept) begin
                  pend <= bus_req;
                  pend_valid <= 1'b1;
               end
            end else begin
               s1_valid <= accept || replay;
               s1 <= replay ? pend : bus_req;
               pend_valid <= 1'b0;
               if (!s1_valid && !pend_valid && flush_pending) begin
                  flush_pending <= 1'b0;
                  walking <= 1'b1;
                  walk_wb <= !READ_ONLY;
                  walk_is_flush <= 1'b1;
                  walk_idx <= selective ? IDX_W'(clean_first) : '0;
                  walk_end <=
                       !selective ? '1
                     : clean_last - clean_first >= (ADDR_W-4)'(LINES - 1) ? IDX_W'(clean_first) - 1'b1
                     : IDX_W'(clean_last);
                  state <= S_WALK_RD;
               end
            end
         end
         S_WB: begin
            if (line_req.Stb && !line_rsp.Stall) line_acc <= 1'b1;
            if (cbo_wb_err) begin
               line_acc <= 1'b0;
               rsp_err <= 1'b1;
               rsp_data <= '0;
               state <= S_RUN;
            end else if (line_rsp.Ack) begin
               line_acc <= 1'b0;
               state <= walking ? S_WALK_RD : S_FILL;
               if (miss_cbo == CBO_ZERO) state <= S_ZERO;
               else if (cbo_mgmt) begin
                  rsp_ack <= 1'b1;
                  rsp_data <= '0;
                  state <= S_RUN;
               end else if (walking) begin
                  walk_idx <= walk_idx + 1'b1;
                  if (walk_idx == walk_end) begin
                     walking <= 1'b0;
                     flush_done <= walk_is_flush;
                     state <= S_RUN;
                  end
               end
            end
         end
         S_ZERO: begin
            rsp_ack <= 1'b1;
            rsp_data <= '0;
            state <= S_RUN;
         end
         S_FILL: begin
            if (line_req.Stb && !line_rsp.Stall) line_acc <= 1'b1;
            if (line_rsp.Ack) begin
               line_acc <= 1'b0;
               rsp_ack <= 1'b1;
               rsp_data <= fill_line[miss.Adr[3:2]*32+:32];
               rsp_tga <= miss.Tga;
               rsp_tgd <= miss.Tgd;
               rsp_tgc <= miss.Tgc;
               if (READ_ONLY) read_line <= fill_line;
               state <= S_RUN;
            end
         end
         S_WALK_RD: state <= S_WALK_CHK;
         S_WALK_CHK:
            if (walk_dirty) begin
               victim_line <= {tag_q.tag, walk_idx};
               victim_data <= data_q;
               state <= S_WB;
            end else begin
               walk_idx <= walk_idx + 1'b1;
               state <= S_WALK_RD;
               if (walk_idx == walk_end) begin
                  walking <= 1'b0;
                  flush_done <= walk_is_flush;
                  state <= S_RUN;
               end
            end
         default: state <= S_RUN;
      endcase
      if (reset) begin
         state <= S_WALK_RD;
         walking <= 1'b1;
         walk_wb <= 1'b0;
         walk_is_flush <= 1'b0;
         walk_idx <= '0;
         walk_end <= '1;
         flush_pending <= 1'b0;
         s1_valid <= 1'b0;
         pend_valid <= 1'b0;
         fwd_valid <= 1'b0;
         line_acc <= 1'b0;
         rsp_ack <= 1'b0;
         rsp_err <= 1'b0;
         flush_done <= 1'b0;
      end
   end

   // ------------------
   // Performance events
   // ------------------
   logic lookup_done;
   assign lookup_done =
        (state == S_RUN)
      & s1_valid
      & (s1_cbo == CBO_NONE)
      & ~s1_err;
   always_comb begin
      events = '0;
      events.rd_hit = lookup_done && !s1.We && s1_hit;
      events.rd_miss = lookup_done && !s1.We && !s1_hit;
      events.wr_hit = lookup_done && s1.We && s1_hit;
      events.wr_miss = lookup_done && s1.We && !s1_hit;
      events.victim_wb =
           s1_miss && cur_tag.valid && cur_tag.dirty
         && (s1_cbo == CBO_NONE || s1_cbo == CBO_ZERO);
      events.fill = line_req.Stb && !line_acc && !line_rsp.Stall && state == S_FILL;
      events.clean_wb =
           (state == S_WALK_CHK && walk_dirty)
         || (s1_miss && (s1_cbo == CBO_CLEAN || s1_cbo == CBO_FLUSH));
      events.fill_busy = state == S_FILL;
      events.victim_busy = state == S_WB && !walking;
      events.clean_busy = state == S_WB && walking;
      events.stall = bus_req.Cyc && bus_req.Stb && bus_rsp.Stall;
      events.outstanding =
           2'(s1_valid)
         + 2'(pend_valid)
         + 2'((state == S_WB || state == S_FILL) && !walking);
   end
endmodule
