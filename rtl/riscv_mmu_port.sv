// Sv32 translation stage in front of a riscv_wishbone_driver, with the driver's
// request/response interface. With translation off, requests pass straight
// through. Otherwise a fully associative TLB maps the virtual address:
//  - a hit with permission forwards the physical address in the same cycle;
//  - a miss holds the request (no ack) while the shared walker fetches the leaf
//    PTE, inserts it, and the still-presented request then hits;
//  - a permission fault or walk fault acks the request (once earlier responses
//    have drained) and answers it with rsp_page_fault, or with rsp_err for an
//    access fault. Fault responses carry status BUS_OK: no bus error occurred.
// Walk faults are held in a one-shot negative entry consumed by the retry, so a
// fixed PTE is always re-walked. Leaves with A clear are never cached (Svade).
// The whole TLB is flushed by tlb_flush (SFENCE.VMA or a satp write); a walk in
// flight when it is flushed is discarded. rsp_addr is the virtual address.
module riscv_mmu_port #(
   parameter int TIMEOUT = 1024,
   parameter logic [7:0] UNIT = riscv_pkg::RAS_UNIT_LSU_BUS,
   parameter bit FETCH = 1'b0,
   parameter int TLB_ENTRIES = 8,
   // See riscv_wishbone_driver.
   parameter bit FAST_READ_ACK = 1'b0
) (
   input logic clock,
   input logic reset,
   // Pauses the bus watchdog (cache maintenance walks may stall requests).
   input logic bus_pause,
   input logic flush,
   input riscv_pkg::mmu_ctx_t mmu,
   input logic tlb_flush,
   input logic req_vld,
   input logic req_rnw,
   // Check store permission (stores, SC, and both beats of an AMO).
   input logic req_store,
   // Clean/invalidate/flush may access readable pages without a dirty PTE.
   input logic req_cbo_mgmt,
   input logic [31:0] req_addr,
   input logic [31:0] req_data,
   input logic [3:0] req_sel,
   output logic req_ack,
   // req_ack before the flush gate, for callers whose flush overrides the
   // acknowledged state anyway; keeps flush off their request-side paths.
   output logic req_take,
   output logic rsp_vld,
   // rsp_vld before the flush gate, for paths that are unused when flushing.
   output logic rsp_live,
   output logic rsp_err,
   output logic rsp_page_fault,
   output riscv_pkg::bus_error_t rsp_error,
   output logic [31:0] rsp_addr,
   output logic [31:0] rsp_data,
   input logic rsp_ack,
   output logic idle,
   output logic fault,
   output riscv_pkg::ras_error_t ras_error,
   output riscv_pkg::walk_req_t walk_req,
   input logic walk_ready,
   input riscv_pkg::walk_rsp_t walk_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   input wishbone_pkg::bus_rsp_t bus_rsp
);
   typedef enum logic [1:0] {IDLE, WALK, FAULT} state_t;
   state_t state;

   logic [TLB_ENTRIES-1:0] tlb_valid;
   logic [TLB_ENTRIES-1:0][19:0] tlb_vpn;
   logic [TLB_ENTRIES-1:0] tlb_megapage;
   logic [TLB_ENTRIES-1:0][31:0] tlb_pte;
   localparam int TLB_INDEX_WIDTH = TLB_ENTRIES > 1 ? $clog2(TLB_ENTRIES) : 1;
   logic [TLB_INDEX_WIDTH-1:0] tlb_next;

   logic negative_valid, negative_access;
   logic [19:0] negative_vpn;
   logic walk_issued, walk_stale;
   logic [31:0] walk_va, request_va;
   logic fault_access;

   logic hit, hit_megapage, permitted, too_high, negative_hit;
   logic [31:0] hit_pte, physical_addr;
   logic forward, driver_req_ack, driver_rsp_vld, driver_rsp_live, driver_rsp_err, driver_idle;
   logic fault_now, fault_take, walk_now;
   riscv_pkg::bus_error_t driver_rsp_error;

   // -----------------
   // TLB lookup
   // -----------------
   always_comb begin
      hit = 1'b0;
      hit_megapage = 1'b0;
      hit_pte = '0;
      for (int i = 0; i < TLB_ENTRIES; i++) begin
         if (tlb_valid[i] && tlb_vpn[i][19:10] == req_addr[31:22]
            && (tlb_megapage[i] || tlb_vpn[i][9:0] == req_addr[21:12])) begin
            hit = 1'b1;
            hit_megapage = tlb_megapage[i];
            hit_pte = tlb_pte[i];
         end
      end
   end
   assign permitted =
      riscv_pkg::sv32_permitted(hit_pte[7:0], mmu.user, mmu.sum, mmu.mxr, FETCH, req_store && !req_cbo_mgmt);
   // A leaf above 4 GiB is outside the 32-bit bus: an access fault.
   assign too_high = |hit_pte[31:30];
   assign physical_addr =
      hit_megapage ? {hit_pte[29:20], req_addr[21:0]} : {hit_pte[29:10], req_addr[11:0]};
   assign negative_hit = negative_valid && negative_vpn == req_addr[31:12];

   // Request routing and response selection
   assign forward = state == IDLE && (!mmu.translate || (hit && permitted && !too_high));
   // Faults wait for the driver to drain so responses stay in order.
   assign fault_take =
        state == IDLE && mmu.translate && req_vld && driver_idle
      && ((hit && (!permitted || too_high)) || (!hit && negative_hit));
   assign fault_now = fault_take && !flush;
   assign walk_now = state == IDLE && mmu.translate && req_vld && !flush && !hit && !negative_hit;

   assign req_ack = forward ? driver_req_ack : fault_now;
   // Matches the driver's req_ack without its flush term.
   assign req_take =
        forward
      ? (  driver_idle
         & req_vld
        )
      : fault_take;
   assign idle = state == IDLE && driver_idle;
   assign rsp_vld = (state == FAULT && !flush) || driver_rsp_vld;
   assign rsp_live = state == FAULT || driver_rsp_live;
   assign rsp_err = state == FAULT ? fault_access : driver_rsp_err;
   assign rsp_page_fault = state == FAULT && !fault_access;
   assign rsp_error = state == FAULT ? '0 : driver_rsp_error;
   assign rsp_addr = request_va;

   assign walk_req.valid = state == WALK && !walk_issued;
   assign walk_req.va = walk_va;
   assign walk_req.root_ppn = mmu.root_ppn;

   riscv_wishbone_driver #(
      .TIMEOUT(TIMEOUT),
      .UNIT(UNIT),
      .FAST_READ_ACK(FAST_READ_ACK)
   ) bus_driver (
      .clock(clock),
      .reset(reset),
      .bus_pause(bus_pause),
      .flush(flush),
      .req_vld(req_vld && forward),
      .req_rnw(req_rnw),
      .req_addr(mmu.translate ? physical_addr : req_addr),
      .req_data(req_data),
      .req_sel(req_sel),
      .req_ack(driver_req_ack),
      .rsp_vld(driver_rsp_vld),
      .rsp_live(driver_rsp_live),
      .rsp_err(driver_rsp_err),
      .rsp_error(driver_rsp_error),
      .rsp_addr(),
      .rsp_data(rsp_data),
      .rsp_ack(rsp_ack),
      .idle(driver_idle),
      .fault(fault),
      .ras_error(ras_error),
      .bus_req(bus_req),
      .bus_rsp(bus_rsp)
   );

   // Request sequencing and TLB refill
   always_ff @(posedge clock) begin
      if (reset) begin
         state <= IDLE;
         tlb_valid <= '0;
         tlb_vpn <= '0;
         tlb_megapage <= '0;
         tlb_pte <= '0;
         tlb_next <= '0;
         negative_valid <= 1'b0;
         negative_access <= 1'b0;
         negative_vpn <= '0;
         walk_issued <= 1'b0;
         walk_stale <= 1'b0;
         walk_va <= '0;
         request_va <= '0;
         fault_access <= 1'b0;
      end else begin
         if (req_ack) request_va <= req_addr;
         if (forward && driver_req_ack) negative_valid <= 1'b0;
         case (state)
            IDLE:
            if (fault_now) begin
               fault_access <= hit ? too_high && permitted : negative_access;
               negative_valid <= 1'b0;
               state <= FAULT;
            end else if (walk_now) begin
               walk_va <= req_addr;
               walk_issued <= 1'b0;
               walk_stale <= 1'b0;
               negative_valid <= 1'b0;
               state <= WALK;
            end
            WALK: begin
               if (walk_req.valid && walk_ready) walk_issued <= 1'b1;
               if (tlb_flush) walk_stale <= 1'b1;
               if (walk_rsp.valid) begin
                  state <= IDLE;
                  if (!walk_stale && !tlb_flush) begin
                     if (walk_rsp.page_fault || walk_rsp.access_fault || !walk_rsp.pte[6]) begin
                        negative_valid <= 1'b1;
                        negative_access <= walk_rsp.access_fault;
                        negative_vpn <= walk_va[31:12];
                     end else begin
                        tlb_valid[tlb_next] <= 1'b1;
                        tlb_vpn[tlb_next] <= walk_va[31:12];
                        tlb_megapage[tlb_next] <= walk_rsp.megapage;
                        tlb_pte[tlb_next] <= walk_rsp.pte;
                        tlb_next <=
                             tlb_next == TLB_INDEX_WIDTH'(TLB_ENTRIES - 1)
                           ? '0 : tlb_next + 1'b1;
                     end
                  end
               end
            end
            FAULT: if (flush || rsp_ack) state <= IDLE;
            default: state <= IDLE;
         endcase
         if (tlb_flush) begin
            tlb_valid <= '0;
            negative_valid <= 1'b0;
         end
      end
   end
endmodule