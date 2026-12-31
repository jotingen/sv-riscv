// Harness for riscv-tests p-environment programs: loads a byte hex image into a shared
// memory behind both Wishbone ports and finishes when the program writes tohost.
// Plusargs: +hex=<file> +tohost=<hex address> [+entry=<hex address>] [+name=<test>]
// [+timeout=<cycles>] [+trace] [+profile]. An entry point away from RESET_PC gets a JAL trampoline.
// Bare-metal programs can use +console=<hex address> and +strict-traps. A read of
// MMIO_TIMER returns the cycle count through the uncached data path.
`timescale 1ns / 1ps

module riscv_tests_tb
`ifdef EXTERNAL_CLOCK
   (input logic clock)
`endif
   ;
   localparam int MEMORY_BYTES = 1 << 18;
   localparam logic [31:0] MMIO_TIMER = 32'h0010_0000;
`ifdef STORE_PIPELINE
   localparam bit USE_STORE_PIPELINE = `STORE_PIPELINE;
   localparam int USE_BUS_TIMEOUT = 0;
`else
   localparam bit USE_STORE_PIPELINE = 1;
   localparam int USE_BUS_TIMEOUT = 1024;
`endif
`ifdef FETCH_LINES
   localparam bit USE_FETCH_LINES = 1;
`else
   localparam bit USE_FETCH_LINES = 0;
`endif
// STORE_BUFFER buffers stores to the test memory; NO_RAM_READS disables the
// pipelined RAM read window (as on a cache-backed SoC).
`ifdef STORE_BUFFER
   localparam logic [31:0] USE_STORE_BUFFER_BYTES = MEMORY_BYTES;
`else
   localparam logic [31:0] USE_STORE_BUFFER_BYTES = 0;
`endif
`ifdef NO_RAM_READS
   localparam logic [31:0] USE_RAM_BYTES = 0;
`else
   localparam logic [31:0] USE_RAM_BYTES = MEMORY_BYTES;
`endif
// L1_LINES=<n> caches the whole test memory in n-line L1I and L1D caches that
// refill from a zero-wait line memory.
`ifdef L1_LINES
   localparam int USE_L1_LINES = `L1_LINES;
   localparam logic [31:0] USE_CACHE_BYTES = MEMORY_BYTES;
`else
   localparam int USE_L1_LINES = 0;
   localparam logic [31:0] USE_CACHE_BYTES = 0;
`endif
`ifdef EXU_ALU_UNITS
   localparam int USE_ALU_UNITS = `EXU_ALU_UNITS;
`else
   localparam int USE_ALU_UNITS = 1;
`endif

`ifndef EXTERNAL_CLOCK
   logic clock = 0;
   always #5 clock = ~clock;
`endif
   logic reset = 1;
   bit reset_edge_seen = 0;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   logic bus_inst_line_valid = 0;
   logic [127:0] bus_inst_line_data;
   wishbone_pkg::bus_req_t bus_req [2];
   wishbone_pkg::bus_rsp_t bus_rsp [2];
   wishbone_pkg::dst_req_t line_inst_req, line_data_req;
   wishbone_pkg::dst_rsp_t line_inst_rsp, line_data_rsp;
   wishbone_pkg::dst_req_t line_req [2];
   wishbone_pkg::dst_rsp_t line_rsp [2];
   logic cache_flush_start = 0;
   logic cache_clean_start = 0;
   logic [31:4] cache_clean_first = '0;
   logic [31:4] cache_clean_last = '0;
   logic cache_flush_done, cache_clean_done;
   riscv_pkg::l1_events_t l1_events;
   logic bus_inst_fault, bus_data_fault;
   logic unsupported_instruction;
   logic irq_software = 0;
   logic irq_timer = 0;
   logic irq_external = 0;
   logic irq_supervisor_external = 0;
   logic [63:0] mtime = '0;
   riscv_pkg::ras_error_t ras_error;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;

   logic [7:0] memory [0:MEMORY_BYTES-1];
   logic [31:0] tohost;
   logic [31:0] console;
   bit console_enabled;
   logic [31:0] entry = riscv_pkg::RESET_PC;
   logic [31:0] offset, jump;
   string hex, name;
   longint unsigned timeout = 200000;
   longint unsigned cycles = 0;
   longint unsigned retired = 0;
   logic trace = 0;
   logic profile = 0;
   int unsigned line_delay = 0, line_wait[2];
   wishbone_pkg::dst_req_t line_pending[2];
   logic measure = 0, measure_started = 0;
   logic [31:0] measure_start_pc, measure_end_pc;
   longint unsigned measure_start_cycle, measure_start_retired, measure_data_walks;

   riscv_top #(
      .BUS_TIMEOUT(USE_BUS_TIMEOUT), .PIPELINED_STORES(USE_STORE_PIPELINE),
      .RAM_BYTES(USE_RAM_BYTES), .STORE_BUFFER_BYTES(USE_STORE_BUFFER_BYTES),
      .CACHE_BYTES(USE_CACHE_BYTES), .L1I_LINES(USE_L1_LINES), .L1D_LINES(USE_L1_LINES),
`ifdef DTLB_ENTRIES
      .DTLB_ENTRIES(`DTLB_ENTRIES),
`endif
      .FETCH_LINES(USE_FETCH_LINES), .ALU_UNITS(USE_ALU_UNITS)
   ) dut (.*);
   bind riscv_top riscv_assert riscv_assert_inst (.*);
   // The programs check their own traps, so traps are only recorded; RERI events and
   // hangs still fail.
   riscv_event_checker #(.HANG_CYCLES(20000)) events (
      .clock(clock), .reset(reset), .trap(dut.trap), .ras_error(ras_error),
      .retire_valid(rvfi_valid[0]), .retire_pc(rvfi[0].pc_rdata)
   );
   // ------------------------
   // Test memory and host I/O
   // ------------------------
   assign bus_req[0] = bus_data_req;
   assign bus_req[1] = bus_inst_req;
   assign bus_data_rsp = bus_rsp[0];
   assign bus_inst_rsp = bus_rsp[1];
   assign line_req[0] = line_data_req;
   assign line_req[1] = line_inst_req;
   assign line_data_rsp = line_rsp[0];
   assign line_inst_rsp = line_rsp[1];

   always @(negedge clock) begin
      if (reset_edge_seen)
         reset <= 0;
      else
         reset_edge_seen <= 1;
   end

   function automatic logic mapped(input logic [31:0] addr);
      return addr < MEMORY_BYTES;
   endfunction

   // riscv-tests tohost protocol: 1 means pass; any other nonzero value is
   // (failing test number << 1) | 1.
   task automatic finish_test(input logic [31:0] value);
      if (value == 1) begin
         events.check(name);
         $display("riscv_tests_tb %s passed (%0d retirements, %0d cycles)", name, retired, cycles);
         if (profile) print_profile();
         $finish;
      end else
         $fatal(1, "%s failed: test %0d (tohost=%h)", name, value >> 1, value);
   endtask

   always @(posedge clock) begin
      bus_inst_line_valid <= 1'b0;
      if (reset) begin
         bus_rsp[0] <= '0;
         bus_rsp[1] <= '0;
         line_rsp[0] <= '0;
         line_rsp[1] <= '0;
         line_wait <= '{default:0};
      end else begin
         // Zero-wait-state memory shared by both ports; unmapped addresses return ERR.
         // Writes are blocking so a same-cycle fetch on port 1 sees a port 0 store.
         for (int port = 0; port < 2; port++) begin
            logic [31:0] base;
            base = {bus_req[port].Adr[31:2], 2'b00};
            bus_rsp[port].Ack <= 1'b0;
            bus_rsp[port].Err <= 1'b0;
            if (bus_req[port].Cyc && bus_req[port].Stb && base == MMIO_TIMER) begin
               // Uncached cycle counter for MMIO polling benchmarks; writes are ignored.
               bus_rsp[port].Ack <= 1'b1;
               bus_rsp[port].Data <= cycles[31:0];
            end else if (bus_req[port].Cyc && bus_req[port].Stb) begin
               if (!mapped(base)) begin
                  bus_rsp[port].Err <= 1'b1;
               end else begin
                  bus_rsp[port].Ack <= 1'b1;
                  if (USE_FETCH_LINES && port == 1) begin
                     bus_inst_line_valid <= 1'b1;
                     for (int byte_idx = 0; byte_idx < 16; byte_idx++)
                        bus_inst_line_data[8*byte_idx+:8] <= memory[{base[31:4], 4'b0} + byte_idx];
                  end
                  for (int lane = 0; lane < 4; lane++) begin
                     bus_rsp[port].Data[8*lane+:8] <= memory[base + lane];
                     if (bus_req[port].We && bus_req[port].Sel[lane])
                        memory[base + lane] = bus_req[port].Data[8*lane+:8];
                  end
               end
            end
         end
         // Line memory (port 0 data, port 1 instruction), optionally delayed.
         for (int port = 0; port < 2; port++) begin
            logic [31:0] line_base;
            wishbone_pkg::dst_req_t req;
            req = line_delay == 0 ? line_req[port] : line_pending[port];
            line_base = {req.Adr[31:4], 4'b0};
            line_rsp[port].Ack <= 1'b0;
            line_rsp[port].Err <= 1'b0;
            if (line_wait[port] != 0) line_wait[port] <= line_wait[port] - 1;
            else if (line_delay != 0 && line_req[port].Cyc && line_req[port].Stb) begin
               line_pending[port] <= line_req[port];
               line_wait[port] <= line_delay;
            end
            if (line_req[port].Cyc
                && (line_delay == 0 ? line_req[port].Stb : line_wait[port] == 1)) begin
               if (!mapped(line_base)) begin
                  line_rsp[port].Err <= 1'b1;
               end else begin
                  line_rsp[port].Ack <= 1'b1;
                  for (int byte_idx = 0; byte_idx < 16; byte_idx++) begin
                     line_rsp[port].Data[8*byte_idx+:8] <= memory[line_base + byte_idx];
                     if (req.We)
                        memory[line_base + byte_idx] = req.Data[8*byte_idx+:8];
                  end
               end
            end
         end
         // Host I/O is observed where the core issues data writes, ahead of any L1D.
         if (dut.core_data_req.Cyc && dut.core_data_req.Stb && !dut.core_data_rsp.Stall
            && dut.core_data_req.We) begin
            logic [31:0] base;
            base = {dut.core_data_req.Adr[31:2], 2'b00};
            if (base == tohost && dut.core_data_req.Data != 0) finish_test(dut.core_data_req.Data);
            if (console_enabled && base == console && dut.core_data_req.Sel[0])
               $write("%c", dut.core_data_req.Data[7:0]);
         end
         mtime <= mtime + 1;
         cycles++;
         if (rvfi_valid[0]) begin
            retired++;
            if (measure && rvfi[0].pc_rdata == measure_start_pc) begin
               measure_start_cycle = cycles;
               measure_start_retired = retired;
               measure_data_walks = 0;
               measure_started = 1;
            end
            if (measure && rvfi[0].pc_rdata == measure_end_pc) begin
               if (!measure_started) $fatal(1, "benchmark end before start");
               $display("Benchmark window: %0d cycles, %0d instructions, %0d data page walks",
                        cycles - measure_start_cycle, retired - measure_start_retired, measure_data_walks);
               measure_started = 0;
            end
            if (trace)
               $display("%0d pc=%h insn=%h rd=x%0d=%h trap=%b next=%h", retired, rvfi[0].pc_rdata,
                        rvfi[0].insn, rvfi[0].rd_addr, rvfi[0].rd_wdata, rvfi[0].trap, rvfi[0].pc_wdata);
         end
         if (measure_started && dut.lsu_walk_req.valid && dut.lsu_walk_ready) measure_data_walks++;
         if (cycles > timeout)
            events.hang($sformatf("%s: timeout after %0d cycles, %0d retirements", name, cycles, retired));
      end
   end

   // +profile: per-cycle EXU accounting. Each cycle without a dispatch is charged
   // to the first blocking reason; ALU readiness counts queued operations whose
   // operands are available, and ordered-lane stalls are charged to their cause.
   typedef enum int {
      D_ALU, D_BRANCH, D_SYSTEM, D_LSU, D_MD,
      S_FRONTEND, S_HW_IRQ, S_ROB_FULL, S_CONTROL, S_SPEC_BLOCK, S_FREE_LIST, S_IQ_FULL,
      S_ORDERED_SLOT, S_SYSTEM_DRAIN, S_OTHER,
      O_LANE, O_SPEC, O_UNIT_BUSY, O_MEM_QUEUE, O_OPERANDS,
      U_LSU_BUSY, U_MD_BUSY, U_ALU_ISSUE,
      F_FLUSH, F_REFILL, F_STEADY, F_FETCH_REQ, F_FETCH_ACK, F_BRANCH, F_BRANCH_MISS,
      P_COUNT
   } profile_t;
   longint unsigned prof[P_COUNT];
   longint unsigned ready_hist[4];
   longint unsigned iq_backlog = 0;
   int unsigned drain_outstanding = 0, drain_overlapped = 0;
   logic refilling = 0;

   // ROB-head memory waits (inside the measurement window when one is given)
   typedef enum int {
      H_SB_FULL, H_SB_DONE, H_START_DRAIN, H_START_RAM, H_START_ORDER, H_START_OTHER,
      H_LSU_BUS, H_LSU_OTHER, H_EARLY, H_QUEUED, H_COMPLETE, H_OTHER, H_COUNT
   } head_wait_t;
   longint unsigned head_wait[H_COUNT];
   longint unsigned head_cycles = 0;

   function automatic head_wait_t head_wait_cause();
      if (dut.riscv_exu.exec_stage.serial_active
         && dut.riscv_exu.exec_stage.serial_entry.tag == dut.riscv_exu.head)
         return dut.riscv_exu.exec_stage.lsu_bus_req.Cyc ? H_LSU_BUS : H_LSU_OTHER;
      if (dut.riscv_exu.exec_stage.head_ram_inflight) return H_EARLY;
      if (dut.riscv_exu.exec_stage.sb_done_valid
         && dut.riscv_exu.exec_stage.sb_done_entry.tag == dut.riscv_exu.head) return H_COMPLETE;
      if (dut.riscv_exu.exec_stage.head_mem_queued) begin
         if (dut.riscv_exu.exec_stage.mem_queue[0].sb_store)
            return dut.riscv_exu.exec_stage.sb_done_valid ? H_SB_DONE : H_SB_FULL;
         if (dut.riscv_exu.exec_stage.serial_waiting) begin
            if (!dut.riscv_exu.exec_stage.serial_clear) return H_START_ORDER;
            if (!dut.riscv_exu.exec_stage.drain_idle || dut.riscv_exu.exec_stage.drain_claim)
               return H_START_DRAIN;
            if (dut.riscv_exu.exec_stage.ram_busy || dut.riscv_exu.exec_stage.forward_valid)
               return H_START_RAM;
            return H_START_OTHER;
         end
         return H_QUEUED;
      end
      return H_OTHER;
   endfunction

   typedef enum int {
      FE_RESTART, FE_DECODE, FE_LINE_INSTALL, FE_WORD_FEED, FE_L1I_MISS, FE_DISCARD,
      FE_BUS_ACK, FE_BUS_WAIT, FE_LAUNCH, FE_TRANSLATION, FE_OTHER, FE_COUNT
   } frontend_cause_t;
   typedef enum int {FE_STREAM, FE_REPLAY, FE_REDIRECT, FE_FLUSH, FE_CONTEXT_COUNT} frontend_context_t;
   frontend_context_t frontend_context = FE_STREAM;
   longint unsigned empty_idu[FE_COUNT][FE_CONTEXT_COUNT];
   longint unsigned empty_rob[FE_COUNT];

   function automatic frontend_cause_t frontend_cause();
      if (dut.frontend_flush || dut.riscv_ifu.restart) return FE_RESTART;
      if (dut.ifu_vld) return FE_DECODE;
      if (dut.riscv_ifu.take_line && dut.riscv_ifu.rsp_ack) return FE_LINE_INSTALL;
      if (dut.riscv_ifu.feed_accept) return FE_WORD_FEED;
      if (l1_events.i.rd_miss || l1_events.i.fill_busy) return FE_L1I_MISS;
      if (dut.riscv_ifu.mmu_port.bus_driver.discarded && dut.core_inst_req.Cyc) return FE_DISCARD;
      if (dut.core_inst_req.Cyc) return dut.core_inst_rsp.Ack ? FE_BUS_ACK : FE_BUS_WAIT;
      if (dut.riscv_ifu.req_ack) return FE_LAUNCH;
      if (dut.riscv_ifu.mmu_port.walk_now || dut.ifu_walk_req.valid || !dut.riscv_ifu.mmu_port.forward)
         return FE_TRANSLATION;
      return FE_OTHER;
   endfunction

   // Performance counters and report
   function automatic logic prof_available(input int src);
      logic available;
      available = dut.riscv_exu.prf_ready[src];
      for (int u = 0; u < dut.riscv_exu.ALU_UNITS; u++)
         available |=
              dut.riscv_exu.issue_stage.early_valid[u]
            && int'(dut.riscv_exu.issue_stage.early_pd[u]) == src;
      return available;
   endfunction

   always @(posedge clock) begin
      if (profile && !reset) begin
         int ready;
         logic drain_accept;
         drain_accept =
              dut.riscv_exu.exec_stage.drain_bus_req.Cyc
            & dut.riscv_exu.exec_stage.drain_bus_req.Stb
            & ~dut.riscv_exu.exec_stage.drain_bus_rsp.Stall;
         if (drain_accept && drain_outstanding != 0) drain_overlapped++;
         drain_outstanding += int'(drain_accept) - int'(dut.riscv_exu.exec_stage.drain_done);
         if ((!measure || measure_started) && !dut.riscv_exu.rob_empty
            && !dut.riscv_exu.rob_done[dut.riscv_exu.head]) begin
            head_cycles++;
            head_wait[head_wait_cause()]++;
         end
         if (dut.riscv_exu.dispatch) begin
            if (dut.riscv_exu.is_branch) prof[D_BRANCH]++;
            else if (dut.riscv_exu.alu_supported) prof[D_ALU]++;
            else if (dut.riscv_exu.ctl_supported) prof[D_SYSTEM]++;
            else if (dut.riscv_exu.lsu_supported) prof[D_LSU]++;
            else prof[D_MD]++;
         end else if (!dut.riscv_exu.idu_vld) prof[S_FRONTEND]++;
         else if (dut.riscv_exu.int_pending || dut.riscv_exu.irq_block
            || (dut.riscv_exu.rob_empty && dut.riscv_exu.hw_ras.valid))
            prof[S_HW_IRQ]++;
         else if (dut.riscv_exu.rob_full) prof[S_ROB_FULL]++;
         else if (dut.riscv_exu.control_pending) prof[S_CONTROL]++;
         else if (dut.riscv_exu.spec_block || dut.riscv_exu.lost_block
            || dut.riscv_exu.branch_mispred_pending) prof[S_SPEC_BLOCK]++;
         else if (dut.riscv_exu.idu.rd != 0 && !dut.riscv_exu.alloc_valid) prof[S_FREE_LIST]++;
         else if (dut.riscv_exu.alu_supported) prof[S_IQ_FULL]++;
         else if (!dut.riscv_exu.ordered_ready) prof[S_ORDERED_SLOT]++;
         else if (dut.riscv_exu.is_system) prof[S_SYSTEM_DRAIN]++;
         else prof[S_OTHER]++;

         if (dut.riscv_exu.ordered_pending
            &&!dut.riscv_exu.issue_stage.select_valid[dut.riscv_exu.ORDERED_LANE]) begin
            if (dut.riscv_exu.read_valid[dut.riscv_exu.ORDERED_LANE]
               || dut.riscv_exu.exec_valid[dut.riscv_exu.ORDERED_LANE]) begin
               if (dut.riscv_exu.ordered.unit_sel != 2) prof[O_LANE]++;
               else if (!dut.riscv_exu.mem_ready) prof[O_MEM_QUEUE]++;
               else prof[O_OPERANDS]++;
            end else if (dut.riscv_exu.ordered.unit_sel == 2 && !dut.riscv_exu.mem_ready)
               prof[O_MEM_QUEUE]++;
            else if (dut.riscv_exu.ordered.unit_sel == 3 && dut.riscv_exu.md_free == 0)
               prof[O_UNIT_BUSY]++;
            else if (dut.riscv_exu.spec_valid || dut.riscv_exu.spec_block || dut.riscv_exu.mem_fault_valid
               || (dut.riscv_exu.ordered.unit_sel == 1 && dut.riscv_exu.mem_pending)) prof[O_SPEC]++;
            else prof[O_OPERANDS]++;
         end
         if (dut.riscv_exu.mem_pending) prof[U_LSU_BUSY]++;
         if (dut.riscv_exu.md_busy != 0) prof[U_MD_BUSY]++;
         if (dut.riscv_exu.alu_vld != 0) prof[U_ALU_ISSUE]++;
         if (dut.riscv_exu.flush) begin
            prof[F_FLUSH]++;
            refilling = 1;
         end else if (dut.riscv_exu.dispatch) refilling = 0;
         if (!dut.riscv_exu.dispatch && !dut.riscv_exu.idu_vld && !dut.riscv_exu.flush) begin
            if (refilling) prof[F_REFILL]++; else prof[F_STEADY]++;
         end
         if (!dut.riscv_exu.dispatch && !dut.idu_vld) begin
            frontend_cause_t cause;
            cause = frontend_cause();
            empty_idu[cause][frontend_context]++;
            if (dut.riscv_exu.rob_empty) empty_rob[cause]++;
         end
         // Redirect context lasts until the IFU delivers the first new instruction.
         if (dut.frontend_flush) frontend_context = FE_FLUSH;
         else if (dut.riscv_ifu.predict_redirect)
            frontend_context = dut.riscv_ifu.replay_line ? FE_REPLAY : FE_REDIRECT;
         else if (dut.ifu_vld && dut.ifu_ready) frontend_context = FE_STREAM;
         if (dut.core_inst_req.Cyc && dut.core_inst_req.Stb) prof[F_FETCH_REQ]++;
         if (dut.core_inst_rsp.Ack) prof[F_FETCH_ACK]++;
         for (int u = 0; u < dut.riscv_exu.ALU_UNITS; u++) begin
            if (dut.riscv_exu.alu_branch_valid[u]) begin
               prof[F_BRANCH]++;
               if (dut.riscv_exu.alu_branch_mispred[u]) prof[F_BRANCH_MISS]++;
            end
         end

         ready = 0;
         for (int i = 0; i < dut.riscv_exu.IQ_DEPTH; i++)
            if (dut.riscv_exu.issue_stage.iq_valid[i]
               && prof_available(int'(dut.riscv_exu.issue_stage.iq[i].ps1))
               && prof_available(int'(dut.riscv_exu.issue_stage.iq[i].ps2))) ready++;
         ready_hist[ready > 3 ? 3 : ready]++;
         if (ready > dut.riscv_exu.ALU_UNITS) iq_backlog += ready - dut.riscv_exu.ALU_UNITS;
      end
   end

   task automatic print_profile();
      string names[P_COUNT] =
         '{
            "dispatch ALU", "dispatch branch/jump", "dispatch system/CSR", "dispatch load/store",
            "dispatch mul/div", "stall: frontend empty", "stall: interrupt/hw error",
            "stall: ROB full", "stall: control op in issue/read/execute",
            "stall: control/LSU effect until retire", "stall: free list", "stall: ALU queue full",
            "stall: shared issue queue full", "stall: system op waits for empty ROB", "stall: other",
            "ordered wait: lane busy", "ordered wait: older memory/control in flight",
            "ordered wait: unit busy", "ordered wait: memory queue full", "ordered wait: operands",
            "memory work pending cycles", "mul/div busy cycles", "ALU result cycles",
            "flushes (redirects/traps at retirement)", "frontend empty: refilling after flush",
            "frontend empty: steady state", "fetch request cycles (Cyc&Stb)", "fetch beats acknowledged",
            "branches/jumps resolved", "branch/jump prediction misses"
         };
      string frontend_names[FE_COUNT] =
         '{
            "flush/restart", "IFU instruction ready (IDU handoff)", "fetch line install",
            "word to halfword buffer", "L1I miss/refill", "discarded bus request",
            "instruction bus Ack", "instruction bus wait", "IFU request launch",
            "instruction translation/fault", "other"
         };
      string head_names[H_COUNT] =
         '{
            "store: store buffer full", "store: previous completion pending",
            "serial: wait for store drain", "serial: wait for RAM read/forward",
            "serial: wait for older buffered stores", "serial: start other",
            "serial LSU: bus cycle", "serial LSU: handshake/translation",
            "early read or forward in flight", "queued RAM read not started",
            "store completion pending", "not memory or not yet queued"
         };
      $display("EXU profile (%0d cycles, ALU_UNITS=%0d MD_UNITS=%0d):", cycles,
               dut.riscv_exu.ALU_UNITS, dut.riscv_exu.MD_UNITS);
      for (int p = 0; p < P_COUNT; p++)
         $display("  %-44s %10d  %5.1f%%", names[p], prof[p], 100.0 * prof[p] / cycles);
      $display("Frontend empty breakdown (cycles; ROB empty is a subset of IDU empty):");
      $display("  %-40s %10s %10s %10s %10s %10s",
               "Immediate cause", "stream", "replay", "redirect", "flush", "ROB empty");
      for (int f = 0; f < FE_COUNT; f++)
         $display("  %-40s %10d %10d %10d %10d %10d", frontend_names[f],
                  empty_idu[f][FE_STREAM], empty_idu[f][FE_REPLAY],
                  empty_idu[f][FE_REDIRECT], empty_idu[f][FE_FLUSH], empty_rob[f]);
      $display("  ready queued ALU ops per cycle: 0=%0d 1=%0d 2=%0d 3+=%0d",
               ready_hist[0], ready_hist[1], ready_hist[2], ready_hist[3]);
      $display("  ready ALU ops left waiting for an ALU lane (op-cycles): %0d", iq_backlog);
      $display("  store drain accepts with a previous response pending: %0d", drain_overlapped);
      $display("ROB head not done (%0d cycles%s):", head_cycles, measure ? ", benchmark window" : "");
      for (int h = 0; h < H_COUNT; h++)
         $display("  %-44s %10d", head_names[h], head_wait[h]);
   endtask

   // Test image loading and run control
   initial begin
      events.allow_traps = !$test$plusargs("strict-traps");
      foreach (memory[n]) memory[n] = 0;
      if (!$value$plusargs("hex=%s", hex)) $fatal(1, "missing +hex=<file>");
      if (!$value$plusargs("tohost=%h", tohost)) $fatal(1, "missing +tohost=<address>");
      console_enabled = $value$plusargs("console=%h", console);
      if (!$value$plusargs("name=%s", name)) name = hex;
      void'($value$plusargs("timeout=%d", timeout));
      trace = $test$plusargs("trace");
      profile = $test$plusargs("profile");
      void'($value$plusargs("line-delay=%d", line_delay));
      measure = $value$plusargs("measure-start=%h", measure_start_pc);
      if (measure != $value$plusargs("measure-end=%h", measure_end_pc))
         $fatal(1, "benchmark needs both measurement PCs");
      $readmemh(hex, memory);
      void'($value$plusargs("entry=%h", entry));
      if (entry != riscv_pkg::RESET_PC) begin
         // Place "jal x0, entry" at the reset vector; J-type immediate is scrambled as
         // imm[20|10:1|11|19:12].
         offset = entry - riscv_pkg::RESET_PC;
         jump = {offset[20], offset[10:1], offset[11], offset[19:12], 5'd0, 7'h6f};
         for (int lane = 0; lane < 4; lane++) memory[riscv_pkg::RESET_PC + lane] = jump[8*lane+:8];
      end
   end
endmodule
