// Execute stage. ALU lane u drives ALU unit u. The ordered lane drives the
// control unit, the prepared memory queue, or the selected mul/div instance.
// Plain aligned, untranslated stores to the STORE_BUFFER window complete into a
// post-commit store buffer without waiting for the ROB head. Entries become
// committed when their store retires, a flush drops the rest, and committed
// entries drain in order on their own bus master. Loads forward from the
// buffer; other serial accesses and control operations wait for it to empty.
module riscv_exu_execute #(
   parameter int BUS_TIMEOUT = 1024,
   parameter int DTLB_ENTRIES = 8,
   parameter logic [31:0] RAM_BASE = 0, RAM_BYTES = 0,
   parameter logic [31:0] STORE_BUFFER_BASE = 0, STORE_BUFFER_BYTES = 0,
   parameter int STORE_BUFFER_DEPTH = 4,
   parameter bit PIPELINED_STORES = 0,
   parameter bit ZICBOZ = 0, ZICBOM = 0,
   parameter bit FPU = 0,
   parameter int TAG_BITS = 4,
   parameter int PD_BITS = 6,
   parameter int ALU_UNITS = 1,
   parameter int MD_UNITS = 1,
   parameter int CTL_UNIT = 1, LSU_UNIT = 2, MD_UNIT = 3
) (
   input logic clock, reset, flush,
   // Pauses the bus watchdog (cache maintenance walks may stall requests).
   input logic bus_pause,
   input logic [ALU_UNITS-1:0] alu_valid,
   input riscv_pkg::idu_t alu_idu[ALU_UNITS],
   input logic [31:0] alu_rs1[ALU_UNITS], alu_rs2[ALU_UNITS],
   input logic ordered_valid,
   input riscv_pkg::idu_t ordered_idu,
   input logic [31:0] ordered_rs1, ordered_rs2,
   input logic [1:0] ordered_unit,
   input logic serial_ctl,
   input logic [TAG_BITS-1:0] ordered_tag, rob_head,
   // The ROB head retires this cycle without a trap.
   input logic retire,
   input logic [PD_BITS-1:0] ordered_pd,
   input logic mem_read_inflight, mem_fault_pending,
   input logic [(MD_UNITS > 1 ? $clog2(MD_UNITS) : 1)-1:0] md_sel,
   input riscv_pkg::csr_t csr,
   input logic [1:0] priv,
   input logic irq_supervisor_external,
   input logic reservation_clear, tlb_flush,
   input riscv_pkg::mmu_ctx_t lsu_mmu,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   output logic bus_fault,
   output riscv_pkg::walk_req_t lsu_walk_req,
   input logic lsu_walk_ready,
   input riscv_pkg::walk_rsp_t lsu_walk_rsp,
   // ALU results, one port per ALU unit.
   output logic [ALU_UNITS-1:0] alu_vld,
   output logic [31:0] alu_data[ALU_UNITS],
   output riscv_pkg::rvfi_t alu_rvfi[ALU_UNITS],
   output logic [ALU_UNITS-1:0] alu_branch_valid,
   output logic [ALU_UNITS-1:0] alu_branch_taken,
   output logic [ALU_UNITS-1:0] alu_branch_mispred,
   // Control result.
   output logic ctl_vld,
   // ctl_vld without the flush gate, for writebacks that a flush makes harmless.
   output logic ctl_wb_valid,
   output logic [31:0] ctl_data,
   output riscv_pkg::rvfi_t ctl_rvfi,
   output logic [TAG_BITS-1:0] ctl_tag,
   output logic [PD_BITS-1:0] ctl_pd,
   output logic fp_busy, fp_commit,
   output logic [4:0] fp_flags,
   output logic ctl_special, ctl_flush, ctl_mret, ctl_sret, ctl_sfence, ctl_csr_write_en,
   output logic [11:0] ctl_csr_write_addr,
   output logic [31:0] ctl_csr_write_data,
   output logic [31:0] ctl_flush_addr,
   output logic [63:0] ctl_flush_seq,
   output riscv_pkg::trap_t ctl_trap,
   output riscv_pkg::ras_error_t ctl_ras,
   // RVFI launch record for mul/div.
   output riscv_pkg::rvfi_t launch_rvfi,
   output logic mem_ready, mem_pending, mem_valid, mem_lost,
   output logic [TAG_BITS-1:0] mem_tag,
   // Physical destination carried with the memory operation, so writeback does
   // not index the ROB after selecting which response finished.
   output logic [PD_BITS-1:0] mem_pd,
   output riscv_pkg::rvfi_t mem_rvfi,
   output riscv_pkg::trap_t mem_trap,
   output riscv_pkg::ras_error_t mem_ras,
   output riscv_pkg::ras_error_t lsu_bus_ras,
   // Mul/div instances.
   output logic [MD_UNITS-1:0] md_start, md_done, md_busy,
   output logic [31:0] md_result[MD_UNITS]
);
   logic ordered_go;
   logic ctl_done, ctl_rvfi_valid, ctl_write_en;
   logic ctl_issue, int_ctl_valid, fp_start, fp_done, fp_mem_start;
   logic int_ctl_flush;
   logic [TAG_BITS-1:0] fp_tag;
   logic [PD_BITS-1:0] fp_pd;
   logic [31:0] int_ctl_data, int_ctl_flush_addr, fp_mem_addr, fp_mem_rs1, fp_mem_wdata;
   logic [63:0] int_ctl_flush_seq;
   riscv_pkg::idu_t fp_mem_idu;
   riscv_pkg::rvfi_t int_ctl_rvfi, fp_rvfi;
   riscv_pkg::trap_t int_ctl_trap, fp_trap;
   riscv_pkg::ras_error_t int_ctl_ras, fp_ras;
   logic [4:0] ctl_write;
   localparam int MEM_DEPTH = 4;
   typedef logic [$clog2(MEM_DEPTH)-1:0] mem_index_t;
   typedef logic [$clog2(MEM_DEPTH+1)-1:0] mem_count_t;
   typedef struct packed {
      logic [TAG_BITS-1:0] tag;
      logic [PD_BITS-1:0] pd;
      riscv_pkg::idu_t idu;
      logic [31:0] rs1, rs2, addr;
      logic [3:0] sel;
      logic ram_load, ram_store;
      // Plain load/store inside the store-buffer window.
      logic sb_load, sb_store;
   } memory_t;
   memory_t mem_queue[MEM_DEPTH], mem_queue_next[MEM_DEPTH];
   memory_t incoming, serial_entry, ram_result, forward_result;
   mem_count_t mem_count, push_index;
   logic mem_push, mem_pop, serial_waiting, serial_clear, serial_want, serial_start, serial_active;
   logic ram_pick, skip_stores, ram_ready, ram_want, ram_start, ram_busy, ram_valid, ram_fault;
   logic ram_forwardable, head_overlap, head_forwardable, head_forward, forward_start, forward_valid;
   logic [31:0] ram_forward_data, head_forward_data, forward_data;
   mem_index_t ram_index, forward_index, pop_index;
   logic [31:0] ram_data;
   riscv_pkg::bus_error_t ram_error;
   riscv_pkg::ras_error_t ram_bus_ras;
   wishbone_pkg::bus_req_t ram_bus_req;
   wishbone_pkg::bus_rsp_t ram_bus_rsp;

   // Store buffer. Entries are in program order; the first sb_committed have retired.
   localparam bit SB_ENABLED = STORE_BUFFER_BYTES >= 4;
   localparam int SB_DEPTH = STORE_BUFFER_DEPTH;
   typedef logic [$clog2(SB_DEPTH+1)-1:0] sb_count_t;
   typedef struct packed {
      logic [TAG_BITS-1:0] tag;
      logic [31:0] addr;
      logic [31:0] data;
      logic [3:0] sel;
   } store_t;
   store_t sb[SB_DEPTH], sb_next[SB_DEPTH], sb_incoming;
   sb_count_t sb_count, sb_committed, sb_committed_next, sb_push_index;
   memory_t sb_done_entry;
   logic sb_accept, sb_commit, sb_pop, sb_done_valid, sb_fire;
   logic drain_claim, drain_idle, drain_done, drain_err, drain_fault;
   logic [31:0] drain_addr;
   riscv_pkg::bus_error_t drain_error;
   riscv_pkg::ras_error_t drain_driver_ras, drain_ras;
   wishbone_pkg::bus_req_t drain_bus_req;
   wishbone_pkg::bus_rsp_t drain_bus_rsp;

   logic lsu_busy, lsu_done, lsu_rvfi_valid, lsu_bus_fault;
   wishbone_pkg::bus_req_t lsu_bus_req;
   wishbone_pkg::bus_rsp_t lsu_bus_rsp;
   riscv_pkg::ras_error_t lsu_serial_bus_ras, lsu_ras;
   riscv_pkg::rvfi_t lsu_rvfi;
   riscv_pkg::trap_t lsu_trap;

   // Ordered issue and control result
   assign ordered_go = ordered_valid && !flush;
   assign ctl_issue = ordered_valid && int'(ordered_unit) == CTL_UNIT;
   assign fp_start = FPU && ctl_issue && ordered_idu.op.FP && !flush;
   assign int_ctl_valid = ctl_issue && !(FPU && ordered_idu.op.FP);
   assign ctl_wb_valid = int_ctl_valid || fp_done;
   assign ctl_vld = ctl_wb_valid && !flush;
   assign ctl_tag = fp_done ? fp_tag : ordered_tag;
   assign ctl_pd = fp_done ? fp_pd : ordered_pd;
   assign ctl_data = fp_done ? fp_rvfi.rd_wdata : int_ctl_data;
   assign ctl_rvfi = fp_done ? fp_rvfi : int_ctl_rvfi;
   assign ctl_trap = fp_done ? fp_trap : int_ctl_trap;
   assign ctl_ras = fp_done ? fp_ras : int_ctl_ras;
   assign ctl_flush = fp_done ? fp_trap.valid : int_ctl_flush;
   assign ctl_flush_addr = fp_done ? fp_rvfi.pc_wdata : int_ctl_flush_addr;
   assign ctl_flush_seq = fp_done ? fp_rvfi.order + 1'b1 : int_ctl_flush_seq;
   assign ctl_special =
        serial_ctl
      | fp_done
      | ctl_flush
      | ctl_trap.valid
      | ctl_mret
      | ctl_sret
      | ctl_sfence
      | ctl_csr_write_en;

   // Shared RVFI record for launch and memory completion
   function automatic riscv_pkg::rvfi_t launch_record(
      input riscv_pkg::idu_t idu, input logic [31:0] rs1, rs2
   );
      riscv_pkg::rvfi_t record;
      record = '0;
      record.order = idu.seq;
      record.insn = idu.data;
      record.rs1_addr = idu.rs1;
      record.rs2_addr = idu.rs2;
      record.rs1_rdata = rs1;
      record.rs2_rdata = rs2;
      record.rd_addr = idu.rd;
      record.pc_rdata = idu.addr;
      record.pc_wdata = idu.addr_next;
      return record;
   endfunction
   assign launch_rvfi = launch_record(ordered_idu, ordered_rs1, ordered_rs2);

   // ------------------------------
   // Memory queue intake and issue
   // ------------------------------
   logic [31:0] byte_addr, word_addr;
   logic in_ram, in_store_buffer, plain_load, plain_store, misaligned;

   // Reserve queue space for operations already in read and execute.
   assign mem_ready =
      (  mem_count
         + mem_count_t'(mem_read_inflight)
         + mem_count_t'(ordered_valid && int'(ordered_unit) == LSU_UNIT)
      ) < mem_count_t'(MEM_DEPTH);
   assign mem_push = ordered_go && int'(ordered_unit) == LSU_UNIT;
   assign mem_pending =
        mem_count != 0
      || serial_active
      || ram_busy
      || forward_valid
      || sb_done_valid
      || sb_count != 0;

   assign incoming.tag = ordered_tag;
   assign incoming.pd = ordered_pd;
   assign incoming.idu = ordered_idu;
   assign incoming.rs1 = ordered_rs1;
   assign incoming.rs2 = ordered_rs2;
   assign byte_addr = ordered_rs1 + ordered_idu.immed;
   assign incoming.addr = byte_addr;
   assign incoming.sel = riscv_pkg::mem_byte_select(byte_addr[1:0], ordered_idu.op);
   assign word_addr = {byte_addr[31:2], 2'b00};
   assign misaligned = riscv_pkg::mem_misaligned(byte_addr[1:0], ordered_idu.op);
   assign plain_load =
        ordered_idu.op.LB || ordered_idu.op.LBU
      || ordered_idu.op.LH || ordered_idu.op.LHU || ordered_idu.op.LW;
   assign plain_store = ordered_idu.op.SB || ordered_idu.op.SH || ordered_idu.op.SW;
   assign in_ram =
        (RAM_BYTES >= 4)
      & ~lsu_mmu.translate
      & (word_addr >= RAM_BASE)
      & (word_addr - RAM_BASE <= RAM_BYTES - 4)
      & ~misaligned;
   assign in_store_buffer =
        SB_ENABLED
      & ~lsu_mmu.translate
      & (word_addr >= STORE_BUFFER_BASE)
      & (word_addr - STORE_BUFFER_BASE <= STORE_BUFFER_BYTES - 4)
      & ~misaligned;
   assign incoming.ram_load = in_ram && plain_load;
   assign incoming.ram_store = in_ram && plain_store;
   assign incoming.sb_load = in_store_buffer && plain_load;
   assign incoming.sb_store = in_store_buffer && plain_store;

   // Load overlap and forwarding against the store buffer, then older queued stores.
   always_comb begin
      ram_pick = 1'b0;
      ram_index = 0;
      ram_forwardable = 1'b0;
      ram_forward_data = '0;
      head_overlap = 1'b0;
      head_forwardable = 1'b0;
      head_forward_data = '0;
      skip_stores = 1'b1;
      for (int i = 0; i < MEM_DEPTH; i++) begin
         logic overlap;
         logic [3:0] forwarded_mask;
         logic [31:0] forwarded_word;
         logic candidate_forwardable;
         overlap = 1'b0;
         forwarded_mask = '0;
         forwarded_word = '0;
         for (int s = 0; s < SB_DEPTH; s++) begin
            if (s < int'(sb_count) && sb[s].addr[31:2] == mem_queue[i].addr[31:2]) begin
               overlap |= |(sb[s].sel & mem_queue[i].sel);
               forwarded_mask |= sb[s].sel;
               for (int b = 0; b < 4; b++) begin
                  if (sb[s].sel[b]) forwarded_word[8*b+:8] = sb[s].data[8*b+:8];
               end
            end
         end
         for (int j = 0; j < i; j++) begin
            overlap |=
                 mem_queue[j].addr[31:2] == mem_queue[i].addr[31:2]
               && (|(mem_queue[j].sel & mem_queue[i].sel));
            if ((mem_queue[j].ram_store || mem_queue[j].sb_store)
               && mem_queue[j].addr[31:2] == mem_queue[i].addr[31:2]) begin
               logic [31:0] shifted_store_data;
               shifted_store_data = mem_queue[j].rs2 << (8 * mem_queue[j].addr[1:0]);
               forwarded_mask |= mem_queue[j].sel;
               for (int b = 0; b < 4; b++) begin
                  if (mem_queue[j].sel[b])
                     forwarded_word[8*b+:8] = shifted_store_data[8*b+:8];
               end
            end
         end
         candidate_forwardable =
            (forwarded_mask & mem_queue[i].sel) == mem_queue[i].sel;
         if (i == 0) begin
            head_overlap = overlap;
            head_forwardable = candidate_forwardable;
            head_forward_data = forwarded_word;
         end
         if (i < mem_count) begin
            if (skip_stores && mem_queue[i].ram_load && (!overlap || candidate_forwardable)) begin
               ram_pick = 1'b1;
               ram_index = mem_index_t'(i);
               ram_forwardable = overlap && candidate_forwardable;
               ram_forward_data = forwarded_word;
            end
            // Only known RAM or buffered stores may be passed. Stop at the first
            // load, even if it conflicts, and at any atomic, translated or MMIO access.
            skip_stores &= mem_queue[i].ram_store || mem_queue[i].sb_store;
         end
      end
   end

   // Memory issue arbitration
   // A buffered store at the queue head enters the store buffer. A head load in
   // the window that the buffer fully covers is forwarded without the bus.
   assign sb_accept =
        SB_ENABLED
      && mem_count != 0
      && mem_queue[0].sb_store
      && sb_count < sb_count_t'(SB_DEPTH)
      && (!sb_done_valid || sb_fire)
      && !flush;
   assign head_forward =
        mem_count != 0
      && mem_queue[0].sb_load
      && !mem_queue[0].ram_load
      && head_overlap
      && head_forwardable;
   assign serial_waiting =
        mem_count != 0
      && !mem_queue[0].ram_load
      && !mem_queue[0].sb_store
      && mem_queue[0].tag == rob_head;
   // Profiler probes: the ROB head's memory op is still queued, or its early read
   // or forward is in flight (oldest RAM read or pending forward result).
   logic head_mem_queued, head_ram_inflight;
   assign head_mem_queued =
        mem_count != 0
      && mem_queue[0].tag == rob_head;
   assign head_ram_inflight =
        (  ram_busy
         & ram_result.tag == rob_head
        )
      | (  forward_valid
         & forward_result.tag == rob_head
        );
   // Buffered stores are bypassed only by plain loads in the window that miss them.
   assign serial_clear = mem_queue[0].sb_load ? !head_overlap : sb_count == 0;
   assign forward_start =
        ((ram_pick && ram_forwardable) || head_forward)
      && !sb_accept
      && !serial_active
      && !ram_busy
      && !forward_valid
      && !mem_fault_pending
      && !flush;
   assign serial_want =
        serial_waiting
      && serial_clear
      && !serial_active
      && !ram_busy
      && !forward_start
      && drain_idle
      && !flush;
   assign ram_want =
        ram_pick
      && !ram_forwardable
      && !sb_accept
      && !serial_waiting
      && !serial_active
      && !forward_valid
      && drain_idle
      && !mem_fault_pending;
   // Committed stores drain when the bus is free and no load wants it, or when full.
   assign drain_claim =
        sb_committed != 0
      && drain_idle
      && !ram_busy
      && !serial_active
      && (  sb_count == sb_count_t'(SB_DEPTH)
         || !(ram_want || serial_want)
         );
   assign serial_start = serial_want && !drain_claim;
   assign ram_start = ram_want && !drain_claim;
   assign forward_index = ram_pick && ram_forwardable ? ram_index : '0;

   assign mem_pop = sb_accept || serial_start || forward_start || (ram_start && ram_ready);
   assign pop_index =
        sb_accept || serial_start ? '0
      : forward_start ? forward_index
      : ram_index;
   assign push_index = mem_count - mem_count_t'(mem_pop);
   always_comb begin
      for (int i = 0; i < MEM_DEPTH; i++) begin
         mem_queue_next[i] = mem_queue[i];
         if (i < MEM_DEPTH - 1 && mem_pop && i >= int'(pop_index)) mem_queue_next[i] = mem_queue[i+1];
         if (mem_push && i == int'(push_index)) mem_queue_next[i] = incoming;
      end
   end

   // Memory queue and serial LSU state
   always_ff @(posedge clock) begin
      if (reset || flush) mem_count <= '0;
      else mem_count <= mem_count + mem_count_t'(mem_push) - mem_count_t'(mem_pop);
      for (int i = 0; i < MEM_DEPTH; i++) mem_queue[i] <= mem_queue_next[i];
      if (reset) serial_active <= 1'b0;
      else if (serial_start) begin
         serial_active <= 1'b1;
         serial_entry <= mem_queue[0];
      end else if (mem_valid || mem_lost) serial_active <= 1'b0;
   end

   always_ff @(posedge clock) begin
      if (reset || flush) begin
         forward_valid <= 1'b0;
         forward_result <= '0;
         forward_data <= '0;
      end else begin
         forward_valid <= forward_start;
         if (forward_start) begin
            forward_result <= mem_queue[forward_index];
            forward_data <= ram_pick && ram_forwardable ? ram_forward_data : head_forward_data;
         end
      end
   end

   // ------------
   // Store buffer
   // ------------
   assign sb_incoming.tag = mem_queue[0].tag;
   assign sb_incoming.addr = {mem_queue[0].addr[31:2], 2'b00};
   assign sb_incoming.data = mem_queue[0].rs2 << (8 * mem_queue[0].addr[1:0]);
   assign sb_incoming.sel = mem_queue[0].sel;
   // The completion waits for a cycle with no other memory response.
   assign sb_fire = sb_done_valid && !ram_busy && !forward_valid && !serial_active;
   assign sb_pop = drain_done;
   assign sb_push_index = sb_count - sb_count_t'(sb_pop);
   assign sb_committed_next = sb_committed + sb_count_t'(sb_commit) - sb_count_t'(sb_pop);

   // Tags are unique while in flight, so the oldest uncommitted entry retires by tag.
   always_comb begin
      sb_commit = 1'b0;
      for (int s = 0; s < SB_DEPTH; s++) begin
         if (s == int'(sb_committed) && s < int'(sb_count) && sb[s].tag == rob_head) sb_commit = retire;
      end
      for (int s = 0; s < SB_DEPTH; s++) begin
         sb_next[s] = sb[s];
         if (s < SB_DEPTH - 1 && sb_pop) sb_next[s] = sb[s+1];
         if (sb_accept && s == int'(sb_push_index)) sb_next[s] = sb_incoming;
      end
   end

   always_ff @(posedge clock) begin
      if (reset) begin
         sb_count <= '0;
         sb_committed <= '0;
         sb_done_valid <= 1'b0;
      end else begin
         sb_committed <= sb_committed_next;
         // A flush drops the speculative entries.
         if (flush) sb_count <= sb_committed_next;
         else sb_count <= sb_count + sb_count_t'(sb_accept) - sb_count_t'(sb_pop);
         if (flush) sb_done_valid <= 1'b0;
         else if (sb_accept) sb_done_valid <= 1'b1;
         else if (sb_fire) sb_done_valid <= 1'b0;
      end
      if (sb_accept) sb_done_entry <= mem_queue[0];
      for (int s = 0; s < SB_DEPTH; s++) sb[s] <= sb_next[s];
   end

   // A drain failure is imprecise: the store already retired, so it is reported
   // as an uncontained error and through bus_fault.
   always_comb begin
      drain_ras = riscv_pkg::bus_ras(drain_error, riscv_pkg::RAS_UNIT_LSU_BUS, 1'b0, 1'b1, drain_addr);
      drain_ras.valid = drain_done && drain_err;
      drain_ras.sev = riscv_pkg::RAS_UEC;
   end

   generate
      if (SB_ENABLED && PIPELINED_STORES) begin : g_pipelined_store_buffer
         logic active, held, accept, stalled_term;
         logic [1:0] sent, sent_next;
         logic [2:0] terms;
         store_t next_store;

         // Accepted stores remain visible to load forwarding until they respond.
         // Yield to reads at a burst boundary, but never withdraw a stalled beat.
         assign drain_idle = !active;
         always_comb begin
            next_store = '0;
            for (int s = 0; s < SB_DEPTH && s < 3; s++)
               if (int'(sent) == s) next_store = sb[s];
            drain_bus_req = '0;
            drain_bus_req.Cyc = active;
            drain_bus_req.Stb =
                 drain_bus_req.Cyc
               && int'(sent) < int'(sb_committed)
               && sent != 3
               && (held || sent == 0 || !ram_pick);
            drain_bus_req.We = 1'b1;
            drain_bus_req.Adr = next_store.addr;
            drain_bus_req.Data = next_store.data;
            drain_bus_req.Sel = next_store.sel;
         end
         assign accept = drain_bus_req.Stb && !drain_bus_rsp.Stall;
         assign terms = {drain_bus_rsp.Rty, drain_bus_rsp.Err, drain_bus_rsp.Ack};
         // With nothing outstanding, Stb does not depend on ram_pick, and a
         // termination answers that beat (see riscv_ram_reads), so completion does
         // not wait on this cycle's Stall.
         assign drain_done = active && (sent != 0 || drain_bus_req.Stb) && terms != 0;
         assign stalled_term = drain_done && sent == 0 && !accept;
         assign drain_err = drain_done && terms != 3'b001;
         assign drain_addr = sb[0].addr;
         assign sent_next = sent + 2'(accept) - 2'(drain_done && !stalled_term);
         always_comb begin
            drain_error.detail = {12'b0, drain_bus_rsp.Stall, terms};
            case (terms)
               3'b001: drain_error.status = riscv_pkg::BUS_OK;
               3'b010: drain_error.status = riscv_pkg::BUS_ERR;
               3'b100: drain_error.status = riscv_pkg::BUS_RTY;
               default: drain_error.status = riscv_pkg::BUS_MULTI;
            endcase
            drain_driver_ras = '0;
            // A termination of a still-stalled beat completes that store without
            // waiting on Stall (timing); the write may be lost, so it is critical.
            if (stalled_term)
               drain_driver_ras = riscv_pkg::bus_stalled_ras(
                  riscv_pkg::RAS_UNIT_LSU_BUS, 1'b1, 1'b1, drain_addr, drain_error.detail
               );
            else if (active && terms != 0 && !drain_done) begin
               drain_driver_ras.valid = 1'b1;
               drain_driver_ras.sev = riscv_pkg::RAS_UED;
               drain_driver_ras.ec = riscv_pkg::RAS_EC_PROTOCOL_STATE;
               drain_driver_ras.unit = riscv_pkg::RAS_UNIT_LSU_BUS;
               drain_driver_ras.site = riscv_pkg::RAS_SITE_BUS_SPURIOUS;
               drain_driver_ras.addr = drain_addr;
               drain_driver_ras.detail = drain_error.detail;
            end
         end
         always_ff @(posedge clock) begin
            if (reset) begin
               active <= 1'b0;
               held <= 1'b0;
               sent <= '0;
               drain_fault <= 1'b0;
            end else begin
               held <= drain_bus_req.Stb && drain_bus_rsp.Stall;
               sent <= sent_next;
               if (drain_claim) active <= 1'b1;
               else if (sent_next == 0 && !(drain_bus_req.Stb && drain_bus_rsp.Stall))
                  active <= 1'b0;
               if (drain_err || stalled_term) drain_fault <= 1'b1;
            end
         end
      end else if (SB_ENABLED) begin : g_store_buffer
         riscv_wishbone_driver #(
            .TIMEOUT(BUS_TIMEOUT), .UNIT(riscv_pkg::RAS_UNIT_LSU_BUS), .FAST_WRITE_ACK(1'b1)
         ) drain (
            .clock(clock), .reset(reset), .flush(1'b0), .bus_pause(bus_pause),
            .req_vld(drain_claim), .req_rnw(1'b0), .req_addr(sb[0].addr), .req_data(sb[0].data),
            .req_sel(sb[0].sel), .req_ack(),
            .rsp_vld(drain_done), .rsp_err(drain_err), .rsp_error(drain_error), .rsp_addr(drain_addr),
            .rsp_data(), .rsp_ack(1'b1), .idle(drain_idle), .fault(drain_fault),
            .ras_error(drain_driver_ras), .bus_req(drain_bus_req), .bus_rsp(drain_bus_rsp)
         );
      end else begin : g_no_store_buffer
         assign drain_idle = 1'b1;
         assign drain_done = 1'b0;
         assign drain_err = 1'b0;
         assign drain_error = '0;
         assign drain_addr = '0;
         assign drain_fault = 1'b0;
         assign drain_driver_ras = '0;
         assign drain_bus_req = '0;
      end
   endgenerate

   // -----------------
   // Memory completion
   // -----------------
   assign mem_lost = serial_active && !lsu_busy && !lsu_done;
   // The RAM read pipeline, the serial LSU and the store-buffer completion never
   // overlap, so the owner is selected from registered state rather than the
   // (flush-gated) response.
   assign mem_tag =
        ram_busy ? ram_result.tag
      : forward_valid ? forward_result.tag
      : serial_active ? serial_entry.tag
      : sb_done_entry.tag;
   assign mem_pd =
        ram_busy ? ram_result.pd
      : forward_valid ? forward_result.pd
      : serial_active ? serial_entry.pd
      : sb_done_entry.pd;
   always_comb begin
      mem_valid = serial_active && lsu_done && lsu_rvfi_valid;
      mem_rvfi =
           mem_lost
         ? launch_record(serial_entry.idu, serial_entry.rs1, serial_entry.rs2)
         : lsu_rvfi;
      mem_trap = lsu_trap;
      mem_ras = lsu_ras;
      if (ram_valid) begin
         mem_valid = 1'b1;
         mem_rvfi = launch_record(ram_result.idu, ram_result.rs1, ram_result.rs2);
         mem_trap = '0;
         mem_ras = '0;
         mem_rvfi.mem_addr = {ram_result.addr[31:2], 2'b00};
         if (ram_error.status == riscv_pkg::BUS_OK) begin
            mem_rvfi.mem_rmask = ram_result.sel;
            mem_rvfi.mem_rdata = ram_data;
            if (mem_rvfi.rd_addr != 0)
               mem_rvfi.rd_wdata = riscv_pkg::mem_load_value(ram_data, ram_result.addr[1:0], ram_result.idu.op);
         end else begin
            mem_rvfi.trap = 1'b1;
            mem_rvfi.rd_addr = '0;
            mem_trap.valid = 1'b1;
            mem_trap.pc = ram_result.idu.addr;
            mem_trap.cause = 32'd5;
            mem_trap.value = ram_result.addr;
            mem_ras = riscv_pkg::bus_ras(ram_error, riscv_pkg::RAS_UNIT_LSU_BUS, 1'b1, 1'b0, ram_result.addr);
            mem_ras.pc = ram_result.idu.addr;
            mem_ras.insn = ram_result.idu.data;
            mem_ras.seq = ram_result.idu.seq[31:0];
         end
      end else if (forward_valid) begin
         mem_valid = 1'b1;
         mem_rvfi = launch_record(forward_result.idu, forward_result.rs1, forward_result.rs2);
         mem_trap = '0;
         mem_ras = '0;
         mem_rvfi.mem_addr = {forward_result.addr[31:2], 2'b00};
         mem_rvfi.mem_rmask = forward_result.sel;
         mem_rvfi.mem_rdata = forward_data;
         if (mem_rvfi.rd_addr != 0)
            mem_rvfi.rd_wdata =
               riscv_pkg::mem_load_value(forward_data, forward_result.addr[1:0], forward_result.idu.op);
      end else if (sb_fire) begin
         mem_valid = 1'b1;
         mem_rvfi = launch_record(sb_done_entry.idu, sb_done_entry.rs1, sb_done_entry.rs2);
         mem_trap = '0;
         mem_ras = '0;
         mem_rvfi.rd_addr = '0;
         mem_rvfi.mem_addr = {sb_done_entry.addr[31:2], 2'b00};
         mem_rvfi.mem_wmask = sb_done_entry.sel;
         mem_rvfi.mem_wdata = sb_done_entry.rs2 << (8 * sb_done_entry.addr[1:0]);
      end
   end

   // RAM read pipeline
   generate
      if (RAM_BYTES >= 4) begin : g_ram
         riscv_ram_reads #(.TOKEN_BITS($bits(memory_t)), .TIMEOUT(BUS_TIMEOUT)) reads (
            .clock(clock), .reset(reset), .flush(flush), .bus_pause(bus_pause),
            .req_valid(ram_start), .req_ready(ram_ready),
            .req_addr({mem_queue[ram_index].addr[31:2], 2'b00}), .req_sel(mem_queue[ram_index].sel),
            .req_token(mem_queue[ram_index]), .busy(ram_busy),
            .rsp_valid(ram_valid), .rsp_token(ram_result), .rsp_data(ram_data), .rsp_error(ram_error),
            .bus_req(ram_bus_req), .bus_rsp(ram_bus_rsp), .bus_fault(ram_fault), .ras_error(ram_bus_ras)
         );
      end else begin : g_no_ram
         assign ram_ready = 1'b0;
         assign ram_busy = 1'b0;
         assign ram_valid = 1'b0;
         assign ram_result = '0;
         assign ram_data = '0;
         assign ram_error = '0;
         assign ram_bus_req = '0;
         assign ram_fault = 1'b0;
         assign ram_bus_ras = '0;
      end
   endgenerate

   // Arithmetic units
   genvar u;
   generate
      for (u = 0; u < ALU_UNITS; u = u + 1) begin : g_alu
         logic done, rvfi_valid, write_en;
         logic [4:0] write;
         assign alu_vld[u] = alu_valid[u] && !flush;
         riscv_exu_alu alu (
            .clock(clock),
            .reset(reset),
            // Stateless: results for squashed work are discarded downstream.
            .vld(alu_valid[u]),
            .idu(alu_idu[u]),
            .rs1_data(alu_rs1[u]),
            .rs2_data(alu_rs2[u]),
            .register_write_en(write_en),
            .register_write(write),
            .register_write_data(alu_data[u]),
            .done(done),
            .branch_valid(alu_branch_valid[u]),
            .branch_taken(alu_branch_taken[u]),
            .branch_mispred(alu_branch_mispred[u]),
            .rvfi_valid(rvfi_valid),
            .rvfi(alu_rvfi[u])
         );
         // Results use the renamed destination, not the architectural write port.
         logic unused;
         assign unused = done ^ rvfi_valid ^ write_en ^ (|write);
      end

      for (u = 0; u < MD_UNITS; u = u + 1) begin : g_md
         assign md_start[u] =
              ordered_go
            & (int'(ordered_unit) == MD_UNIT)
            & (int'(md_sel) == u);
         riscv_exu_muldiv muldiv (
            .clock(clock),
            .reset(reset),
            .start(md_start[u]),
            .op(ordered_idu.op),
            .rs1_data(ordered_rs1),
            .rs2_data(ordered_rs2),
            .busy(md_busy[u]),
            .done(md_done[u]),
            .result(md_result[u])
         );
      end
   endgenerate

   // Serial LSU and bus selection
   // Atomics must share the same reservation and translated/MMIO accesses stay
   // on the serial LSU. Only the read pipeline can have concurrent bus requests;
   // the store-buffer drain owns the bus until its driver is idle again.
   assign ram_bus_rsp = ram_busy ? bus_rsp : '0;
   assign drain_bus_rsp = !ram_busy && !drain_idle ? bus_rsp : '0;
   assign lsu_bus_rsp = ram_busy || !drain_idle ? '0 : bus_rsp;
   assign bus_req =
        ram_busy ? ram_bus_req
      : !drain_idle ? drain_bus_req
      : lsu_bus_req;
   assign bus_fault = ram_fault || drain_fault || lsu_bus_fault;
   assign lsu_bus_ras =
      riscv_pkg::ras_merge(
         riscv_pkg::ras_merge(lsu_serial_bus_ras, ram_bus_ras),
         riscv_pkg::ras_merge(drain_ras, drain_driver_ras)
      );
   riscv_pkg::cbo_cmd_t serial_cbo;
   always_comb begin
      serial_cbo = riscv_pkg::CBO_NONE;
      if (mem_queue[0].idu.op.CBO) begin
         case (mem_queue[0].idu.data[22:20])
            3'd0:
               if (ZICBOM) begin
                  if (priv == riscv_pkg::PRIV_M) serial_cbo = riscv_pkg::CBO_INVAL;
                  else if (csr.menvcfg.CBIE != 0 && (priv != riscv_pkg::PRIV_U || csr.senvcfg.CBIE != 0))
                     serial_cbo =
                          csr.menvcfg.CBIE == 1 || (priv == riscv_pkg::PRIV_U && csr.senvcfg.CBIE == 1)
                        ? riscv_pkg::CBO_FLUSH : riscv_pkg::CBO_INVAL;
               end
            3'd1, 3'd2:
               if (ZICBOM && (priv == riscv_pkg::PRIV_M
                  || (csr.menvcfg.CBCFE && (priv != riscv_pkg::PRIV_U || csr.senvcfg.CBCFE))))
                  serial_cbo = mem_queue[0].idu.data[20] ? riscv_pkg::CBO_CLEAN : riscv_pkg::CBO_FLUSH;
            3'd4:
               if (ZICBOZ && (priv == riscv_pkg::PRIV_M
                  || (csr.menvcfg.CBZE && (priv != riscv_pkg::PRIV_U || csr.senvcfg.CBZE))))
                  serial_cbo = riscv_pkg::CBO_ZERO;
            default: ;
         endcase
      end
   end
   riscv_exu_lsu #(.BUS_TIMEOUT(BUS_TIMEOUT), .DTLB_ENTRIES(DTLB_ENTRIES)) serial_lsu (
      .clock(clock), .reset(reset), .bus_pause(bus_pause), .idu_vld(serial_start || fp_mem_start),
      .idu(fp_mem_start ? fp_mem_idu : mem_queue[0].idu),
      .idu_addr(fp_mem_start ? fp_mem_addr : mem_queue[0].addr),
      .rs1_data(fp_mem_start ? fp_mem_rs1 : mem_queue[0].rs1),
      .rs2_data(fp_mem_start ? fp_mem_wdata : mem_queue[0].rs2),
      .idu_cbo(fp_mem_start ? riscv_pkg::CBO_NONE : serial_cbo),
      .mmu(lsu_mmu), .tlb_flush(tlb_flush), .reservation_clear(reservation_clear),
      .walk_req(lsu_walk_req), .walk_ready(lsu_walk_ready), .walk_rsp(lsu_walk_rsp),
      .bus_rsp(lsu_bus_rsp), .bus_req(lsu_bus_req), .bus_fault(lsu_bus_fault),
      .register_write_en(), .register_write(), .register_write_data(),
      .busy(lsu_busy), .done(lsu_done), .rvfi_valid(lsu_rvfi_valid), .rvfi(lsu_rvfi),
      .trap(lsu_trap), .ras_error(lsu_ras), .bus_ras_error(lsu_serial_bus_ras)
   );

   generate
      if (FPU) begin : g_fp
         always_ff @(posedge clock) begin
            if (fp_start) begin
               fp_tag <= ordered_tag;
               fp_pd <= ordered_pd;
            end
         end
         riscv_exu_fp fp (
            .clock(clock), .reset(reset), .start(fp_start), .retire(retire),
            .idu(ordered_idu), .rs1_data(ordered_rs1), .csr(csr), .priv(priv),
            .busy(fp_busy), .done(fp_done), .commit(fp_commit), .commit_flags(fp_flags),
            .rvfi(fp_rvfi), .trap(fp_trap), .ras(fp_ras),
            .mem_start(fp_mem_start), .mem_idu(fp_mem_idu), .mem_addr(fp_mem_addr),
            .mem_rs1(fp_mem_rs1), .mem_wdata(fp_mem_wdata),
            .mem_busy(lsu_busy), .mem_done(lsu_done && lsu_rvfi_valid),
            .mem_rvfi(lsu_rvfi), .mem_trap(lsu_trap), .mem_ras(lsu_ras)
         );
      end else begin : g_no_fp
         assign fp_busy = 1'b0;
         assign fp_done = 1'b0;
         assign fp_commit = 1'b0;
         assign fp_flags = '0;
         assign fp_tag = '0;
         assign fp_pd = '0;
         assign fp_rvfi = '0;
         assign fp_trap = '0;
         assign fp_ras = '0;
         assign fp_mem_start = 1'b0;
         assign fp_mem_idu = '0;
         assign fp_mem_addr = '0;
         assign fp_mem_rs1 = '0;
         assign fp_mem_wdata = '0;
      end
   endgenerate

   // Control unit
   riscv_exu_ctl #(.FPU(FPU)) ctl (
      .clock(clock),
      .reset(reset),
      .csr(csr),
      .priv(priv),
      .seip_external(irq_supervisor_external),
      // Stateless: every side effect is consumed under ctl_vld or at retirement.
      .vld(int_ctl_valid),
      .idu(ordered_idu),
      .rs1_data(ordered_rs1),
      .rs2_data(ordered_rs2),
      .register_write_en(ctl_write_en),
      .register_write(ctl_write),
      .register_write_data(int_ctl_data),
      .done(ctl_done),
      .flush(int_ctl_flush),
      .flush_addr(int_ctl_flush_addr),
      .flush_seq(int_ctl_flush_seq),
      .rvfi_valid(ctl_rvfi_valid),
      .rvfi(int_ctl_rvfi),
      .trap(int_ctl_trap),
      .ras_error(int_ctl_ras),
      .mret(ctl_mret),
      .sret(ctl_sret),
      .sfence(ctl_sfence),
      .csr_write_en(ctl_csr_write_en),
      .csr_write_addr(ctl_csr_write_addr),
      .csr_write_data(ctl_csr_write_data)
   );

   logic unused;
   assign unused = ctl_done ^ ctl_rvfi_valid ^ ctl_write_en ^ (|ctl_write);
endmodule
