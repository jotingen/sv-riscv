// Execute stage. ALU lane u drives ALU unit u. The ordered lane drives the
// control unit, the prepared memory queue, or the selected mul/div instance.
module riscv_exu_execute #(
   parameter int BUS_TIMEOUT = 1024,
   parameter logic [31:0] RAM_BASE = 0, RAM_BYTES = 0,
   parameter int TAG_BITS = 4,
   parameter int PD_BITS = 6,
   parameter int ALU_UNITS = 1,
   parameter int MD_UNITS = 1,
   parameter int CTL_UNIT = 1, LSU_UNIT = 2, MD_UNIT = 3
) (
   input logic clock, reset, flush,
   input logic [ALU_UNITS-1:0] alu_valid,
   input riscv_pkg::idu_t alu_idu[ALU_UNITS],
   input logic [31:0] alu_rs1[ALU_UNITS], alu_rs2[ALU_UNITS],
   input logic ordered_valid,
   input riscv_pkg::idu_t ordered_idu,
   input logic [31:0] ordered_rs1, ordered_rs2,
   input logic [1:0] ordered_unit,
   input logic serial_ctl,
   input logic [TAG_BITS-1:0] ordered_tag, rob_head,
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
   } memory_t;
   memory_t mem_queue[MEM_DEPTH], mem_queue_next[MEM_DEPTH];
   memory_t incoming, serial_entry, ram_result, forward_result;
   mem_count_t mem_count, push_index;
   logic mem_push, mem_pop, serial_waiting, serial_start, serial_active;
   logic ram_pick, skip_stores, ram_ready, ram_start, ram_busy, ram_valid, ram_fault;
   logic ram_forwardable, forward_start, forward_valid;
   logic [31:0] ram_forward_data, forward_data;
   mem_index_t ram_index, pop_index;
   logic [31:0] ram_data;
   riscv_pkg::bus_error_t ram_error;
   riscv_pkg::ras_error_t ram_bus_ras;
   wishbone_pkg::bus_req_t ram_bus_req;
   wishbone_pkg::bus_rsp_t ram_bus_rsp;

   logic lsu_busy, lsu_done, lsu_rvfi_valid, lsu_bus_fault;
   wishbone_pkg::bus_req_t lsu_bus_req;
   wishbone_pkg::bus_rsp_t lsu_bus_rsp;
   riscv_pkg::ras_error_t lsu_serial_bus_ras, lsu_ras;
   riscv_pkg::rvfi_t lsu_rvfi;
   riscv_pkg::trap_t lsu_trap;

   // Ordered issue and control result
   assign ordered_go = ordered_valid && !flush;
   assign ctl_wb_valid = ordered_valid && int'(ordered_unit) == CTL_UNIT;
   assign ctl_vld = ctl_wb_valid && !flush;
   assign ctl_special =
        serial_ctl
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
   logic in_ram;

   // Reserve queue space for operations already in read and execute.
   assign mem_ready =
      (  mem_count
         + mem_count_t'(mem_read_inflight)
         + mem_count_t'(ordered_valid && int'(ordered_unit) == LSU_UNIT)
      ) < mem_count_t'(MEM_DEPTH);
   assign mem_push = ordered_go && int'(ordered_unit) == LSU_UNIT;
   assign mem_pending = mem_count != 0 || serial_active || ram_busy || forward_valid;

   assign incoming.tag = ordered_tag;
   assign incoming.pd = ordered_pd;
   assign incoming.idu = ordered_idu;
   assign incoming.rs1 = ordered_rs1;
   assign incoming.rs2 = ordered_rs2;
   assign byte_addr = ordered_rs1 + ordered_idu.immed;
   assign incoming.addr = byte_addr;
   assign incoming.sel = riscv_pkg::mem_byte_select(byte_addr[1:0], ordered_idu.op);
   assign word_addr = {byte_addr[31:2], 2'b00};
   assign in_ram =
        (RAM_BYTES >= 4)
      & ~lsu_mmu.translate
      & (word_addr >= RAM_BASE)
      & (word_addr - RAM_BASE <= RAM_BYTES - 4)
      & ~riscv_pkg::mem_misaligned(byte_addr[1:0], ordered_idu.op);
   assign incoming.ram_load =
        in_ram
      && (  ordered_idu.op.LB || ordered_idu.op.LBU
         || ordered_idu.op.LH || ordered_idu.op.LHU || ordered_idu.op.LW
         );
   assign incoming.ram_store = in_ram && (ordered_idu.op.SB || ordered_idu.op.SH || ordered_idu.op.SW);

   always_comb begin
      ram_pick = 1'b0;
      ram_index = 0;
      ram_forwardable = 1'b0;
      ram_forward_data = '0;
      skip_stores = 1'b1;
      for (int i = 0; i < MEM_DEPTH; i++) begin
         logic overlap;
         logic [3:0] forwarded_mask;
         logic [31:0] forwarded_word;
         logic candidate_forwardable;
         overlap = 1'b0;
         forwarded_mask = '0;
         forwarded_word = '0;
         for (int j = 0; j < i; j++) begin
            overlap |=
                 mem_queue[j].addr[31:2] == mem_queue[i].addr[31:2]
               && (|(mem_queue[j].sel & mem_queue[i].sel));
            if (mem_queue[j].ram_store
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
         if (i < mem_count) begin
            if (skip_stores && mem_queue[i].ram_load && (!overlap || candidate_forwardable)) begin
               ram_pick = 1'b1;
               ram_index = mem_index_t'(i);
               ram_forwardable = overlap && candidate_forwardable;
               ram_forward_data = forwarded_word;
            end
            // Only known RAM stores may be passed. Stop at the first load,
            // even if it conflicts, and at any atomic, translated or MMIO access.
            skip_stores &= mem_queue[i].ram_store;
         end
      end
   end

   assign serial_waiting = mem_count != 0 && !mem_queue[0].ram_load && mem_queue[0].tag == rob_head;
   assign serial_start =
        serial_waiting
      && !serial_active
      && !ram_busy
      && !forward_start
      && !flush;
   assign forward_start =
        ram_pick
      && ram_forwardable
      && !serial_active
      && !ram_busy
      && !forward_valid
      && !mem_fault_pending
      && !flush;
   assign ram_start =
        ram_pick
      && !ram_forwardable
      && !serial_waiting
      && !serial_active
      && !forward_valid
      && !mem_fault_pending;

   assign mem_pop = serial_start || forward_start || (ram_start && ram_ready);
   assign pop_index = serial_start ? 0 : ram_index;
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
            forward_result <= mem_queue[ram_index];
            forward_data <= ram_forward_data;
         end
      end
   end

   // -----------------
   // Memory completion
   // -----------------
   assign mem_lost = serial_active && !lsu_busy && !lsu_done;
   // The RAM read pipeline and the serial LSU never overlap, so the owner is
   // selected from registered state rather than the (flush-gated) response.
   assign mem_tag = ram_busy ? ram_result.tag : forward_valid ? forward_result.tag : serial_entry.tag;
   assign mem_pd = ram_busy ? ram_result.pd : forward_valid ? forward_result.pd : serial_entry.pd;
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
      end
   end

   // RAM read pipeline
   generate
      if (RAM_BYTES >= 4) begin : g_ram
         riscv_ram_reads #(.TOKEN_BITS($bits(memory_t)), .TIMEOUT(BUS_TIMEOUT)) reads (
            .clock(clock), .reset(reset), .flush(flush),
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
   // on the serial LSU. Only the read pipeline can have concurrent bus requests.
   assign ram_bus_rsp = ram_busy ? bus_rsp : '0;
   assign lsu_bus_rsp = ram_busy ? '0 : bus_rsp;
   assign bus_req = ram_busy ? ram_bus_req : lsu_bus_req;
   assign bus_fault = ram_fault || lsu_bus_fault;
   assign lsu_bus_ras = riscv_pkg::ras_merge(lsu_serial_bus_ras, ram_bus_ras);
   riscv_exu_lsu #(.BUS_TIMEOUT(BUS_TIMEOUT)) serial_lsu (
      .clock(clock), .reset(reset), .idu_vld(serial_start),
      .idu(mem_queue[0].idu), .rs1_data(mem_queue[0].rs1), .rs2_data(mem_queue[0].rs2),
      .mmu(lsu_mmu), .tlb_flush(tlb_flush), .reservation_clear(reservation_clear),
      .walk_req(lsu_walk_req), .walk_ready(lsu_walk_ready), .walk_rsp(lsu_walk_rsp),
      .bus_rsp(lsu_bus_rsp), .bus_req(lsu_bus_req), .bus_fault(lsu_bus_fault),
      .register_write_en(), .register_write(), .register_write_data(),
      .busy(lsu_busy), .done(lsu_done), .rvfi_valid(lsu_rvfi_valid), .rvfi(lsu_rvfi),
      .trap(lsu_trap), .ras_error(lsu_ras), .bus_ras_error(lsu_serial_bus_ras)
   );

   // Control unit
   riscv_exu_ctl ctl (
      .clock(clock),
      .reset(reset),
      .csr(csr),
      .priv(priv),
      .seip_external(irq_supervisor_external),
      // Stateless: every side effect is consumed under ctl_vld or at retirement.
      .vld(ctl_wb_valid),
      .idu(ordered_idu),
      .rs1_data(ordered_rs1),
      .rs2_data(ordered_rs2),
      .register_write_en(ctl_write_en),
      .register_write(ctl_write),
      .register_write_data(ctl_data),
      .done(ctl_done),
      .flush(ctl_flush),
      .flush_addr(ctl_flush_addr),
      .flush_seq(ctl_flush_seq),
      .rvfi_valid(ctl_rvfi_valid),
      .rvfi(ctl_rvfi),
      .trap(ctl_trap),
      .ras_error(ctl_ras),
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
