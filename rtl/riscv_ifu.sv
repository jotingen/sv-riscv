// Fetch and assemble instructions using a halfword FIFO and Wishbone. Bus errors are
// tagged on the affected halfwords and delivered in order as precise fetch faults.
// Fetch addresses are virtual: riscv_mmu_port translates them under Sv32, and its
// page faults are tagged the same way.
module riscv_ifu #(
   parameter int BUS_TIMEOUT = 1024,
   parameter bit PREDICT_BRANCHES = 1,
   parameter bit FETCH_LINES = 0,
   parameter logic [31:0] LOOKAHEAD_BASE = 0, LOOKAHEAD_BYTES = 0
) (
   input logic clock,
   input logic reset,
   // Pauses the bus watchdog (cache maintenance walks may stall requests).
   input logic bus_pause,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   input logic bus_line_valid,
   input logic [127:0] bus_line_data,
   output wishbone_pkg::bus_req_t bus_req,
   output logic bus_fault,
   output riscv_pkg::ras_error_t ras_error,
   input riscv_pkg::mmu_ctx_t mmu,
   input logic tlb_flush,
   output riscv_pkg::walk_req_t walk_req,
   input logic walk_ready,
   input riscv_pkg::walk_rsp_t walk_rsp,
   input logic ifu_ready,
   input logic flush,
   input logic [31:0] flush_addr,
   input logic br_invalidate,
   input riscv_pkg::br_update_t br_update,
   output logic ifu_vld,
   output riscv_pkg::ifu_t ifu
);
   logic [31:0] pc;
   // Set after a redirect to an odd halfword: the first beat's low half is skipped.
   logic skip_first_half;
   // req_ack is only probed by the testbench profile.
   logic req_vld, req_ack, req_take, rsp_vld, rsp_live, rsp_err, rsp_page_fault, rsp_ack;
   riscv_pkg::bus_error_t rsp_error;
   logic [31:0] rsp_addr, rsp_data;
   // Three-entry halfword FIFO (entry 0 is oldest) with per-halfword address and
   // fault tag. Three entries hold the second half of a 32-bit instruction plus a
   // full new beat.
   logic [2:0][15:0] buffer_data, buffer_data_next;
   logic [2:0][31:0] buffer_addr, buffer_addr_next;
   logic [2:0] buffer_fault, buffer_fault_next;
   // Set with buffer_fault when the halfword's fault is a page fault.
   logic [2:0] buffer_page_fault, buffer_page_fault_next;
   riscv_pkg::bus_error_t [2:0] buffer_error, buffer_error_next;
   logic [1:0] count, count_next;
   logic   compressed;
   logic predict_redirect, fetch_redirect;
   logic bus_redirect, replay_line;
   logic prediction_held, fallthrough, held_fallthrough, same_line, held_same_line;
   logic [31:0] fetch_target, insn;
   riscv_pkg::br_prediction_t prediction, held_prediction;
   // Errors on prefetched halfwords flushed before decode were never consumed, so
   // they are logged as uncorrected deferred errors (UED) without a trap.
   riscv_pkg::ras_error_t driver_ras, flushed_ras, flushed_ras_next;
   integer consumed, popped, lookup_pop;
   logic ifu_present, restart;
   logic [31:0] restart_addr;
   riscv_pkg::br_update_t br_train;
   logic br_clear;
   logic response_line, line_valid, line_pending, line_skip;
   logic [127:0] response_line_data, line_data;
   logic [31:4] line_addr;
   logic [2:0] line_word;
   logic feed_valid, feed_skip, feed_fault, feed_page_fault, feed_accept, take_line;
   logic [31:0] feed_addr, feed_data, lookup_pc, lookup_feed_addr;
   logic lookup_take_line;
   riscv_pkg::bus_error_t feed_error;
   localparam bit LOOKAHEAD = FETCH_LINES && LOOKAHEAD_BYTES >= 16
      && LOOKAHEAD_BASE[3:0] == 0 && LOOKAHEAD_BYTES[3:0] == 0;
   logic lookahead_active, ahead_request, request_ahead, save_response, reuse_response;
   logic use_saved, install_line, saved_hit, ahead_hit;
   logic redirect_hit, redirect_seed;
   logic redirect_seeded, uses_lookup, lookup_wait, lookahead_paused;
   logic [31:0] request_addr, install_addr, ahead_pc;
   logic [127:0] install_data, saved_data;
   logic [127:0] redirect_data, redirect_line_data;
   logic [31:0] redirect_word;
   logic [1:0] ahead_left;
   logic ahead_demand, demand_pending;
   riscv_pkg::ras_error_t ahead_ras;

   function automatic logic cacheable(input logic [31:4] addr);
      return {addr, 4'b0} - LOOKAHEAD_BASE < LOOKAHEAD_BYTES;
   endfunction

   // --------------------
   // Fetch head and redirects
   // --------------------
   assign compressed = buffer_data[0][1:0] != 2'b11;
   assign insn = compressed ? {16'b0, buffer_data[0]} : {buffer_data[1], buffer_data[0]};
   // ROB flushes act on the next cycle, keeping retirement off the fetch-state
   // paths. The flush cycle only gates delivery, acknowledgement, and RAS logging.
   assign predict_redirect =
        ifu_present
      & ~restart
      & ifu_ready
      & ifu.br.taken
      & ~(prediction_held ? held_fallthrough : fallthrough);
   assign fetch_redirect = restart || predict_redirect;
   assign fetch_target = restart ? restart_addr : ifu.br.target;
   // A predicted target within the retained line only rewinds the local
   // stream; the outstanding request for the following line can stay live.
   // Only targets in the head's own retained line are replayed.
   assign replay_line =
        FETCH_LINES
      & predict_redirect
      & line_valid
      & (buffer_addr[0][31:4] == line_addr)
      & (prediction_held ? held_same_line : same_line);
   assign bus_redirect =
        restart
      | (predict_redirect && !replay_line && (!reuse_response || redirect_seed));
   assign redirect_seed = !flush && predict_redirect && (replay_line || redirect_hit);
   assign redirect_line_data = replay_line ? line_data : redirect_data;
   assign redirect_word = redirect_line_data[fetch_target[3:2]*32+:32];
   assign consumed = ifu_vld && ifu_ready ? (compressed || buffer_fault[0] ? 1 : 2) : 0;
   // Buffer contents shift without waiting for flush or prediction; a redirect
   // only clears the count.
   assign lookup_wait = redirect_seeded && uses_lookup;
   assign ifu_present = count != 0 && (buffer_fault[0] || compressed || count >= 2) && !lookup_wait;
   assign popped = ifu_present && ifu_ready ? (compressed || buffer_fault[0] ? 1 : 2) : 0;

   // Word and cache-line feed
   assign line_pending = FETCH_LINES && line_valid && !line_word[2];
   assign lookahead_active = LOOKAHEAD && !mmu.translate && !lookahead_paused;
   assign ahead_request = lookahead_active && line_pending && cacheable(line_addr)
      && ahead_left != 0 && cacheable(ahead_pc[31:4]);
   assign request_addr = ahead_request ? ahead_pc : pc;
   assign req_vld = !reset && !flush
      && (ahead_request ? !ahead_hit : !(lookahead_active && (saved_hit
         || (line_pending && cacheable(line_addr)))));
   // A redirected head may reuse an in-flight lookahead read of its target.
   assign reuse_response = lookahead_active && request_ahead
      && rsp_addr[31:4] == fetch_target[31:4];
   // pc advances at request acceptance, but the accepted word still comes first.
   assign use_saved = lookahead_active && saved_hit && !line_pending && !demand_pending;
   assign ahead_demand = !line_pending && rsp_addr[31:4] == pc[31:4]
      && (response_line || rsp_addr == pc);
   assign take_line = FETCH_LINES && rsp_vld && response_line && !rsp_err && !rsp_page_fault
      && (!request_ahead || (!line_pending && rsp_addr[31:4] == pc[31:4]));
   assign save_response = request_ahead && rsp_vld && !ahead_demand;
   assign install_line = !flush && !fetch_redirect && !line_pending && (use_saved || take_line);
   assign install_addr = use_saved || request_ahead ? pc : rsp_addr;
   assign install_data = use_saved ? saved_data : response_line_data;
   assign feed_valid = line_pending || use_saved || (rsp_vld && !save_response);
   assign feed_skip = line_pending ? line_skip : skip_first_half;
   assign feed_addr =
        line_pending ? {line_addr, line_word[1:0], 2'b00}
      : (use_saved || (take_line && request_ahead)) ? pc
      : rsp_addr;
   assign feed_data =
        line_pending ? line_data[line_word[1:0]*32+:32]
      : (use_saved || take_line) ? install_data[feed_addr[3:2]*32+:32]
      : rsp_data;
   assign feed_fault = !line_pending && !use_saved && (rsp_err || rsp_page_fault);
   assign feed_page_fault = feed_fault && rsp_page_fault;
   assign feed_error = line_pending ? '0 : rsp_error;
   // Branch predictor
   // Predictor lookup address for the next head, independent of redirects: it is
   // exact whenever the next cycle's head is valid and not being discarded. It
   // assumes the head pops whenever it is present, keeping decode's ifu_ready off
   // the lookup path: if decode stalls instead, the head's prediction is held
   // (prediction_held), so the next lookup is unused. The fed address uses the
   // response before the bus_redirect gate. At a seeded target only a branch
   // that needs the tables waits one cycle for lookup, keeping redirect targets
   // off the combinational path into the predictor.
   assign lookup_pop = ifu_present ? (compressed || buffer_fault[0] ? 1 : 2) : 0;
   assign lookup_take_line =
        FETCH_LINES
      & rsp_live
      & response_line
      & ~rsp_err
      & ~rsp_page_fault
      & (  ~request_ahead
         | (  ~line_pending
            & (rsp_addr[31:4] == pc[31:4])
           )
        );
   assign lookup_feed_addr =
        line_pending ? {line_addr, line_word[1:0], 2'b00}
      : (use_saved || (lookup_take_line && request_ahead)) ? pc
      : rsp_addr;
   assign lookup_pc =
        lookup_pop < count ? buffer_addr[lookup_pop]
      : {lookup_feed_addr[31:2], feed_skip, 1'b0};

   generate
      if (PREDICT_BRANCHES) begin : g_br
         riscv_br_tage predictor (
            .clock(clock), .reset(reset), .invalidate(br_clear),
            .pc(buffer_addr[0]), .insn(insn), .next_pc(lookup_pc), .update(br_train),
            .prediction(prediction), .fallthrough(fallthrough), .same_line(same_line),
            .uses_lookup(uses_lookup)
         );
      end else begin : g_no_br
         assign prediction = '0;
         assign fallthrough = 1'b1;
         assign same_line = 1'b0;
         assign uses_lookup = 1'b0;
      end
   endgenerate

   // Instruction translation and bus access
   riscv_mmu_port #(
      .TIMEOUT(BUS_TIMEOUT),
      .UNIT(riscv_pkg::RAS_UNIT_IFU_BUS),
      .FETCH(1'b1)
   ) mmu_port (
      .clock(clock),
      .reset(reset),
      .bus_pause(bus_pause),
      .mmu(mmu),
      .tlb_flush(tlb_flush),
      .req_vld(req_vld),
      .req_store(1'b0),
      .req_rnw(1'b1),
      .req_addr(request_addr),
      .req_data(32'b0),
      .req_sel(4'b1111),
      .req_cbo_mgmt(1'b0),
      .flush(bus_redirect),
      .req_ack(req_ack),
      .req_take(req_take),
      .rsp_vld(rsp_vld),
      .rsp_live(rsp_live),
      .rsp_err(rsp_err),
      .rsp_page_fault(rsp_page_fault),
      .rsp_error(rsp_error),
      .rsp_addr(rsp_addr),
      .rsp_data(rsp_data),
      .rsp_ack(rsp_ack),
      .idle(),
      .fault(bus_fault),
      .ras_error(driver_ras),
      .walk_req(walk_req),
      .walk_ready(walk_ready),
      .walk_rsp(walk_rsp),
      .bus_req(bus_req),
      .bus_rsp(bus_rsp)
   );

   // ------------------
   // Delivery to decode
   // ------------------
   assign ifu_vld = !flush && !restart && ifu_present;
   always_comb begin
      ifu = '0;
      ifu.addr = buffer_addr[0];
      ifu.data = insn;
      // A faulting first halfword cannot be decoded, so report it alone. The data
      // is left as fetched (off the decode path); the IDU discards it.
      if (buffer_fault[0] || (!compressed && buffer_fault[1])) begin
         logic fault_half;
         fault_half = !buffer_fault[0];
         ifu.fault = 1'b1;
         ifu.fault_page = buffer_page_fault[fault_half];
         ifu.fault_error = buffer_error[fault_half];
         ifu.fault_addr = buffer_addr[fault_half];
      end else if (ifu_present) ifu.br = prediction_held ? held_prediction : prediction;
   end

   // Halfword buffer updates
   assign ras_error = riscv_pkg::ras_merge(driver_ras, riscv_pkg::ras_merge(flushed_ras, ahead_ras));
   always_comb begin
      buffer_data_next = buffer_data;
      buffer_addr_next = buffer_addr;
      buffer_fault_next = buffer_fault;
      buffer_page_fault_next = buffer_page_fault;
      buffer_error_next = buffer_error;
      count_next = count;
      feed_accept = 1'b0;
      if (popped != 0) begin
         // Pop the consumed halfwords and shift the remainder to the front.
         for (int i = 0; i < 3; i++) begin
            if (i + popped < 3) begin
               buffer_data_next[i] = buffer_data[i+popped];
               buffer_addr_next[i] = buffer_addr[i+popped];
               buffer_fault_next[i] = buffer_fault[i+popped];
               buffer_page_fault_next[i] = buffer_page_fault[i+popped];
               buffer_error_next[i] = buffer_error[i+popped];
            end
         end
         count_next = count - popped;
      end

      if (feed_valid && (FETCH_LINES || ifu_ready) && count_next + (feed_skip ? 1 : 2) <= 3) begin
         feed_accept = !flush && !fetch_redirect;
         if (!feed_skip) begin
            buffer_data_next[count_next] = feed_data[15:0];
            buffer_addr_next[count_next] = feed_addr;
            buffer_fault_next[count_next] = feed_fault;
            buffer_page_fault_next[count_next] = feed_page_fault;
            buffer_error_next[count_next] = feed_error;
            count_next = count_next + 1'b1;
         end
         buffer_data_next[count_next] = feed_data[31:16];
         buffer_addr_next[count_next] = feed_addr + 32'd2;
         buffer_fault_next[count_next] = feed_fault;
         buffer_page_fault_next[count_next] = feed_page_fault;
         buffer_error_next[count_next] = feed_error;
         count_next = count_next + 1'b1;
      end

      flushed_ras_next = '0;
      if (fetch_redirect) count_next = '0;
      if (redirect_seed) begin
         count_next = fetch_target[1] ? 2'd1 : 2'd2;
         buffer_data_next[0] = fetch_target[1] ? redirect_word[31:16] : redirect_word[15:0];
         buffer_data_next[1] = redirect_word[31:16];
         buffer_addr_next[0] = fetch_target;
         buffer_addr_next[1] = {fetch_target[31:2], 2'b10};
         buffer_fault_next = '0;
         buffer_page_fault_next = '0;
         buffer_error_next = '0;
      end
      // Buffered faults are logged when the flush is seen; the restart cycle
      // then discards whatever the flush cycle left behind.
      if ((flush || predict_redirect) && !restart) begin
         for (int i = 2; i >= 0; i--) begin
            if (i < count && i >= consumed && buffer_fault[i]) begin
               flushed_ras_next =
                  riscv_pkg::bus_ras(buffer_error[i], riscv_pkg::RAS_UNIT_IFU_BUS,
                     1'b0, 1'b0, buffer_addr[i]);
            end
         end
      end
   end

   assign rsp_ack = !flush && !fetch_redirect
      && (save_response || (!use_saved && !line_pending && (take_line || feed_accept)));

   generate
      if (LOOKAHEAD) begin : g_lookahead
         // Raw lines are address-tagged; reusing one never keeps younger decode
         // state. Only the untranslated, cacheable instruction path uses them.
         logic [1:0] valid;
         logic [31:4] tag[2];
         logic [127:0] data[2];
         logic [15:0] btb_valid;
         logic [31:8] btb_tag[16];
         logic [31:1] btb_target[16];
         logic [3:1] btb_offset[16];
         logic [3:0] install_index, train_index;
         logic [31:4] start_line;
         logic [3:1] start_offset, seeded_offset;
         logic seeded_install;
         logic btb_hit;

         assign saved_hit = valid[pc[4]] && tag[pc[4]] == pc[31:4];
         assign saved_data = data[pc[4]];
         assign ahead_hit = valid[ahead_pc[4]] && tag[ahead_pc[4]] == ahead_pc[31:4];
         assign redirect_hit =
              lookahead_active
            & valid[fetch_target[4]]
            & (tag[fetch_target[4]] == fetch_target[31:4]);
         assign redirect_data = data[fetch_target[4]];
         assign start_line = seeded_install ? line_addr : install_addr[31:4];
         assign start_offset = seeded_install ? seeded_offset : {install_addr[3:2], feed_skip};
         assign install_index = start_line[7:4];
         assign train_index = br_train.pc[7:4];
         assign btb_hit = btb_valid[install_index]
            && btb_tag[install_index] == start_line[31:8]
            && btb_offset[install_index] >= start_offset
            && btb_target[install_index][31:4] != start_line;

         always_ff @(posedge clock) begin
            ahead_ras <= '0;
            seeded_install <= !reset && redirect_seed && !replay_line;
            if (redirect_seed && !replay_line) seeded_offset <= fetch_target[3:1];
            if (reset || br_clear || br_invalidate || bus_pause || !lookahead_active) begin
               valid <= '0;
               ahead_left <= '0;
            end else begin
               if (rsp_ack && save_response) begin
                  if (rsp_err) ahead_ras <= riscv_pkg::bus_ras(rsp_error,
                     riscv_pkg::RAS_UNIT_IFU_BUS, 1'b0, 1'b0, rsp_addr);
                  else if (response_line && !rsp_page_fault) begin
                     valid[rsp_addr[4]] <= 1'b1;
                     tag[rsp_addr[4]] <= rsp_addr[31:4];
                     data[rsp_addr[4]] <= response_line_data;
                  end
               end
               if (install_line && cacheable(install_addr[31:4])) begin
                  valid[install_addr[4]] <= 1'b1;
                  tag[install_addr[4]] <= install_addr[31:4];
                  data[install_addr[4]] <= install_data;
               end
               if (redirect_seed && !replay_line) ahead_left <= '0;
               else if ((seeded_install || install_line) && cacheable(start_line)) begin
                  ahead_pc <= btb_hit ? {btb_target[install_index][31:4], 4'b0}
                     : {start_line, 4'b0} + 32'd16;
                  ahead_left <= 2;
               end else if (ahead_request && (ahead_hit || req_take)) begin
                  ahead_pc <= ahead_pc + 32'd16;
                  ahead_left <= ahead_left - 1'b1;
               end
            end
            if (reset || br_clear) btb_valid <= '0;
            else if (PREDICT_BRANCHES && br_train.valid) begin
               if (br_train.taken && br_train.target[31:4] != br_train.pc[31:4]) begin
                  btb_valid[train_index] <= 1'b1;
                  btb_tag[train_index] <= br_train.pc[31:8];
                  btb_offset[train_index] <= br_train.pc[3:1];
                  btb_target[train_index] <= br_train.target[31:1];
               end else if (btb_tag[train_index] == br_train.pc[31:8]
                  && btb_offset[train_index] == br_train.pc[3:1]) begin
                  btb_valid[train_index] <= 1'b0;
               end
            end
         end
      end else begin : g_no_lookahead
         assign saved_hit = 1'b0;
         assign saved_data = '0;
         assign ahead_hit = 1'b0;
         assign redirect_hit = 1'b0;
         assign redirect_data = '0;
         assign ahead_pc = '0;
         assign ahead_left = '0;
         assign ahead_ras = '0;
      end
   endgenerate

   // Registered redirects and predictor feedback
   // Retirement training and invalidation reach the predictor one cycle later,
   // off the ROB head timing path; each prediction still carries its own lookup
   // history. Invalidating retirements flush, so the restart cycle that follows
   // uses no prediction from the stale state.
   always_ff @(posedge clock) begin
      if (reset || br_invalidate) br_train <= '0;
      else br_train <= br_update;
      br_clear <= !reset && br_invalidate;
      // Invalidate saved lines on the pause edge; only the request-address
      // steering sees the registered pause, not the cache's busy tree.
      lookahead_paused <= reset || bus_pause;
      redirect_seeded <= !reset && redirect_seed;
      restart <= !reset && flush;
      restart_addr <= flush_addr;
   end

   // Fetch and retained-line state
   always_ff @(posedge clock) begin
      if (reset) begin
         pc <= riscv_pkg::RESET_PC;
         skip_first_half <= 1'b0;
         count <= '0;
         buffer_data <= '0;
         buffer_addr <= '0;
         buffer_fault <= '0;
         buffer_page_fault <= '0;
         buffer_error <= '0;
         flushed_ras <= '0;
         prediction_held <= 1'b0;
         response_line <= 1'b0;
         line_valid <= 1'b0;
         line_word <= '0;
         line_skip <= 1'b0;
         request_ahead <= 1'b0;
         demand_pending <= 1'b0;
      end else begin
         if (!ifu_vld || ifu_ready) prediction_held <= 1'b0;
         else if (!prediction_held) begin
            prediction_held <= 1'b1;
            held_prediction <= prediction;
            held_fallthrough <= fallthrough;
            held_same_line <= same_line;
         end
         // req_take ignores the redirect, which overrides pc below; with the
         // driver idle there is no pending response whose line sideband matters.
         if (req_take && !ahead_request) pc <= pc + 32'd4;
         if (bus_redirect || rsp_ack) request_ahead <= 1'b0;
         else if (req_take) request_ahead <= ahead_request;
         if (bus_redirect || rsp_ack) demand_pending <= 1'b0;
         else if (req_take) demand_pending <= !ahead_request;
         // The line sideband belongs to the same bus termination as Data.
         if (req_take) response_line <= 1'b0;
         if (FETCH_LINES && bus_req.Cyc && bus_rsp.Ack) begin
            response_line <= bus_line_valid;
            response_line_data <= bus_line_data;
         end
         // Fetch restarts at the aligned word; an odd-halfword target drops its low half.
         if (redirect_seed && !replay_line) begin
            pc <= {fetch_target[31:4], 4'b0} + 32'd16;
            skip_first_half <= 1'b0;
            line_addr <= fetch_target[31:4];
            line_data <= redirect_line_data;
            line_valid <= 1'b1;
            line_word <= {1'b0, fetch_target[3:2]} + 1'b1;
            line_skip <= 1'b0;
         end else if (fetch_redirect && !replay_line) begin
            pc <= {fetch_target[31:2], 2'b00};
            skip_first_half <= fetch_target[1];
            line_valid <= 1'b0;
         end else if (install_line) begin
            skip_first_half <= 1'b0;
            pc <= {install_addr[31:4], 4'b0} + 32'd16;
            line_addr <= install_addr[31:4];
            line_data <= install_data;
            line_valid <= 1'b1;
            line_word <= {1'b0, install_addr[3:2]} + {2'b0, feed_accept};
            line_skip <= skip_first_half && !feed_accept;
         end else if (rsp_vld && rsp_ack && !save_response) begin
            skip_first_half <= 1'b0;
            if (request_ahead) pc <= pc + 32'd4;
            line_valid <= 1'b0;
         end
         if (replay_line) begin
            line_word <= {1'b0, fetch_target[3:2]} + {2'b0, redirect_seed};
            line_skip <= fetch_target[1] && !redirect_seed;
         end else if (line_pending && feed_accept) begin
            line_word <= line_word + 1'b1;
            line_skip <= 1'b0;
         end
         count <= count_next;
         buffer_data <= buffer_data_next;
         buffer_addr <= buffer_addr_next;
         buffer_fault <= buffer_fault_next;
         buffer_page_fault <= buffer_page_fault_next;
         buffer_error <= buffer_error_next;
         flushed_ras <= flushed_ras_next;
      end
   end
endmodule
