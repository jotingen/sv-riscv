// All byte lanes, extension, stores, backpressure, recoverable data traps, and RV32A.
`timescale 1ns / 1ps
module riscv_exu_lsu_tb;
   logic clock = 0;
   logic reset = 1;
   wishbone_pkg::bus_rsp_t bus_rsp;
   wishbone_pkg::bus_req_t bus_req;
   logic bus_fault, idu_vld, reservation_clear;
   riscv_pkg::idu_t idu;
   riscv_pkg::cbo_cmd_t idu_cbo = riscv_pkg::CBO_NONE;
   logic [31:0] rs1_data, rs2_data, idu_addr;
   assign idu_addr = rs1_data + idu.immed;
   logic register_write_en;
   logic [4:0] register_write;
   logic [31:0] register_write_data;
   logic busy, done, rvfi_valid;
   riscv_pkg::rvfi_t rvfi;
   riscv_pkg::trap_t trap;
   riscv_pkg::ras_error_t ras_error, bus_ras_error;
   // Translation is off (bare): the stage passes requests straight through.
   riscv_pkg::mmu_ctx_t mmu = '0;
   logic tlb_flush = 0, walk_ready = 0;
   riscv_pkg::walk_req_t walk_req;
   riscv_pkg::walk_rsp_t walk_rsp = '0;
   integer sequence_number = 0;
   logic auto_mem = 0;
   logic auto_err = 0;
   logic [31:0] mem_word;
   integer bus_beats;

   logic bus_pause = 1'b0;
   riscv_exu_lsu dut (.*);
   always #5 clock = ~clock;
   // Every bus error here is consumed by its access, so the driver reports none itself.
   always @(posedge clock) if (!reset && bus_ras_error.valid) $fatal(1, "imprecise bus event %p", bus_ras_error);
   task automatic step();
      @(posedge clock);
      #1;
   endtask

   // Issues one load/store and checks the bus request, retirement, and any trap.
   // kind: 0 LB, 1 LBU, 2 LH, 3 LHU, 4 LW, 5 SB, 6 SH, 7 SW. error: 0 ACK, 1 ERR, 2 RTY.
   // The effective address is rs1 (addr + 4) plus immed (-4). Non-misaligned accesses are
   // stalled for three cycles, then answered with 0x80ff7f01 so each byte lane exercises a
   // different sign/zero extension; result is the expected rd value.
   // Load and store transactions
   task automatic access(
      input integer kind,
      input logic [31:0] addr,
      input logic [31:0] result,
      input logic [3:0] sel,
      input integer error = 0,
      input logic misaligned = 0,
      input logic zero_rd = 0
   );
      logic store;
      logic [31:0] expected_cause;
      wishbone_pkg::bus_req_t stalled_request;
      store = kind >= 5;
      // Misaligned load/store causes 4/6; access faults 5/7.
      expected_cause = misaligned ? (store ? 6 : 4) : (store ? 7 : 5);
      idu = '0;
      case (kind)
         0: idu.op.LB = 1;
         1: idu.op.LBU = 1;
         2: idu.op.LH = 1;
         3: idu.op.LHU = 1;
         4: idu.op.LW = 1;
         5: idu.op.SB = 1;
         6: idu.op.SH = 1;
         7: idu.op.SW = 1;
         default: $fatal(1, "bad access kind");
      endcase
      idu.seq = sequence_number;
      idu.addr = 'h200;
      idu.addr_next = 'h204;
      idu.rs1 = 1;
      idu.rs2 = store ? 2 : 0;
      idu.rd = zero_rd || store ? 0 : 3;
      idu.immed = -4;
      rs1_data = addr + 4;
      rs2_data = store ? 32'ha5bcdeef : 0;
      idu_vld = 1;
      bus_rsp = '0;
      step();
      idu_vld = 0;
      idu = '0;
      rs1_data = 0;
      rs2_data = 0;
      if (!misaligned) begin
         // The beat is presented in the cycle after issue.
         bus_rsp.Stall = 1;
         if (!bus_req.Cyc || !bus_req.Stb || bus_req.We != store
            || bus_req.Adr != (addr & ~32'd3) || bus_req.Sel != sel)
            $fatal(1, "request kind=%0d addr=%h req=%h", kind, addr, bus_req);
         if (store && bus_req.Data != (32'ha5bcdeef << (8 * addr[1:0])))
            $fatal(1, "incorrect shifted store data");
         stalled_request = bus_req;
         repeat (3) begin
            step();
            if (bus_req !== stalled_request) $fatal(1, "request changed under stall");
         end
         bus_rsp.Stall = 0;
         step();
         if (!bus_req.Cyc || bus_req.Stb) $fatal(1, "request acceptance");
         repeat (2) step();
         if (error == 1) bus_rsp.Err = 1;
         else if (error == 2) bus_rsp.Rty = 1;
         else bus_rsp.Ack = 1;
         bus_rsp.Data = 32'h80ff7f01;
         step();
         bus_rsp = '0;
      end
      while (!done) begin
         if (misaligned && bus_req.Cyc) $fatal(1, "misaligned request reached bus");
         step();
      end
      if (!rvfi_valid || rvfi.order != sequence_number
         || rvfi.rs1_rdata != addr + 4 || rvfi.pc_rdata != 'h200)
         $fatal(1, "retirement metadata");
      if (misaligned || error != 0) begin
         if (!trap.valid || trap.cause != expected_cause || trap.value != addr
            || trap.pc != 'h200 || !rvfi.trap || register_write_en
            || rvfi.mem_rmask != 0 || rvfi.mem_wmask != 0)
            $fatal(1, "incorrect access trap kind=%0d cause=%0d", kind, trap.cause);
      end else begin
         if (trap.valid || rvfi.trap || rvfi.mem_addr != (addr & ~32'd3)
            || rvfi.mem_rmask != (store ? 0 : sel)
            || rvfi.mem_wmask != (store ? sel : 0))
            $fatal(1, "incorrect memory retirement");
         if (store) begin
            if (register_write_en || rvfi.rd_addr != 0
               || rvfi.mem_wdata != (32'ha5bcdeef << (8 * addr[1:0])))
               $fatal(1, "store writeback");
         end else if (zero_rd) begin
            if (register_write_en || rvfi.rd_addr != 0 || rvfi.rd_wdata != 0)
               $fatal(1, "load into x0");
         end else if (!register_write_en || register_write != 3
                     || register_write_data != result || rvfi.rd_wdata != result)
            $fatal(1, "load kind=%0d addr=%h got=%h expected=%h",
                   kind, addr, register_write_data, result);
      end
      step();
      if (busy || done || rvfi_valid || trap.valid) $fatal(1, "completion did not clear");
      sequence_number++;
   endtask

   // Single-word memory that acknowledges each beat one cycle after the strobe. It is an
   // always block because nonblocking writes to bus_rsp from a task did not drive the bus
   // in Questa; access() drives bus_rsp directly only while auto_mem is clear.
   always @(posedge clock) begin
      wishbone_pkg::bus_rsp_t rsp;
      if (auto_mem) begin
         rsp = '0;
         if (bus_req.Cyc && bus_req.Stb) begin
            bus_beats++;
            rsp.Ack = !auto_err;
            rsp.Err = auto_err;
            rsp.Data = mem_word;
            if (bus_req.We && !auto_err) begin
               for (int i = 0; i < 4; i++)
                  if (bus_req.Sel[i]) mem_word[8*i+:8] <= bus_req.Data[8*i+:8];
            end
         end
         bus_rsp <= rsp;
      end
   end
   // op: 0 LR, 1 SC, 2 SWAP, 3 ADD, 4 XOR, 5 AND, 6 OR, 7 MIN, 8 MAX, 9 MINU, 10 MAXU.
   // expected_beats counts bus strobes: LR 1, successful SC 1, failed SC 0, AMO 2 (read
   // then write). expected_cause >= 0 expects a trap with mtval = addr.
   // Atomic transactions and reservation checks
   task automatic atomic(
      input integer op,
      input logic [31:0] addr,
      input logic [31:0] rs2,
      input logic [31:0] expected_rd,
      input logic [31:0] expected_mem,
      input integer expected_beats,
      input integer expected_cause = -1
   );
      idu = '0;
      case (op)
         0: idu.op.LR_W = 1;
         1: idu.op.SC_W = 1;
         2: idu.op.AMOSWAP_W = 1;
         3: idu.op.AMOADD_W = 1;
         4: idu.op.AMOXOR_W = 1;
         5: idu.op.AMOAND_W = 1;
         6: idu.op.AMOOR_W = 1;
         7: idu.op.AMOMIN_W = 1;
         8: idu.op.AMOMAX_W = 1;
         9: idu.op.AMOMINU_W = 1;
         10: idu.op.AMOMAXU_W = 1;
         default: $fatal(1, "bad atomic op");
      endcase
      idu.seq = sequence_number;
      idu.addr = 'h300;
      idu.addr_next = 'h304;
      idu.rs1 = 1;
      idu.rs2 = op == 0 ? 0 : 2;
      idu.rd = 3;
      rs1_data = addr;
      rs2_data = rs2;
      bus_beats = 0;
      idu_vld = 1;
      step();
      idu_vld = 0;
      idu = '0;
      while (!done) step();
      if (expected_cause >= 0) begin
         if (!trap.valid || trap.cause != expected_cause || trap.value != addr || register_write_en)
            $fatal(1, "atomic op=%0d trap cause=%0d", op, trap.cause);
      end else begin
         if (trap.valid || !register_write_en || register_write != 3
            || register_write_data != expected_rd || rvfi.rd_wdata != expected_rd)
            $fatal(1, "atomic op=%0d rd=%h expected=%h", op, register_write_data, expected_rd);
         if (op >= 2 && (rvfi.mem_rmask != 15 || rvfi.mem_wmask != 15))
            $fatal(1, "AMO rvfi masks");
      end
      step();
      if (mem_word != expected_mem) $fatal(1, "atomic op=%0d mem=%h expected=%h", op, mem_word, expected_mem);
      if (bus_beats != expected_beats)
         $fatal(1, "atomic op=%0d beats=%0d expected=%0d", op, bus_beats, expected_beats);
      if (busy || done) $fatal(1, "atomic completion did not clear");
      sequence_number++;
   endtask

   task automatic atomics();
      auto_mem = 1;
      mem_word = 32'h0000_0010;
      // Reservation rules: SC fails (rd = 1, no bus write) without a reservation, at a
      // different address, after any SC, or after reservation_clear.
      atomic(1, 'h100, 32'h55, 1, 32'h10, 0);
      atomic(0, 'h100, 0, 32'h10, 32'h10, 1);
      atomic(1, 'h104, 32'h55, 1, 32'h10, 0);
      atomic(1, 'h100, 32'h55, 1, 32'h10, 0);
      atomic(0, 'h100, 0, 32'h10, 32'h10, 1);
      atomic(1, 'h100, 32'h55, 0, 32'h55, 1);
      atomic(1, 'h100, 32'h66, 1, 32'h55, 0);
      atomic(0, 'h100, 0, 32'h55, 32'h55, 1);
      reservation_clear = 1;
      step();
      reservation_clear = 0;
      atomic(1, 'h100, 32'h66, 1, 32'h55, 0);
      // AMOs return the old word in rd; each row's expected_mem is the next row's rd.
      atomic(2, 'h100, 32'h12345678, 32'h55, 32'h12345678, 2);
      atomic(3, 'h100, 32'h00000008, 32'h12345678, 32'h12345680, 2);
      atomic(4, 'h100, 32'hffff0000, 32'h12345680, 32'hedcb5680, 2);
      atomic(5, 'h100, 32'h0f0f0f0f, 32'hedcb5680, 32'h0d0b0600, 2);
      atomic(6, 'h100, 32'h80000001, 32'h0d0b0600, 32'h8d0b0601, 2);
      atomic(7, 'h100, 32'h00000005, 32'h8d0b0601, 32'h8d0b0601, 2);
      atomic(8, 'h100, 32'h00000005, 32'h8d0b0601, 32'h00000005, 2);
      atomic(9, 'h100, 32'hffffffff, 32'h00000005, 32'h00000005, 2);
      atomic(10, 'h100, 32'hffffffff, 32'h00000005, 32'hffffffff, 2);
      atomic(7, 'h100, 32'h00000001, 32'hffffffff, 32'hffffffff, 2);
      // Misaligned LR (4) and AMO/SC (6) trap before reaching the bus.
      atomic(0, 'h102, 0, 0, 32'hffffffff, 0, 4);
      atomic(3, 'h101, 1, 0, 32'hffffffff, 0, 6);
      atomic(1, 'h103, 1, 0, 32'hffffffff, 0, 6);
      // Bus errors: the AMO stops after its read beat (7); LR reports a load fault (5),
      // and the following SC still fails.
      auto_err = 1;
      atomic(3, 'h100, 1, 0, 32'hffffffff, 1, 7);
      atomic(0, 'h100, 0, 0, 32'hffffffff, 1, 5);
      auto_err = 0;
      atomic(1, 'h100, 32'h1, 1, 32'hffffffff, 0);
      auto_mem = 0;
      bus_rsp = '0;
   endtask

   // Directed access sequence
   initial begin
      bus_rsp = '0;
      idu = '0;
      idu_vld = 0;
      reservation_clear = 0;      rs1_data = 0;
      rs2_data = 0;
      step();
      reset = 0;
      access(0, 'h100, 1, 1);
      access(0, 'h101, 127, 2);
      access(0, 'h102, 32'hffffffff, 4);
      access(0, 'h103, 32'hffffff80, 8);
      access(1, 'h100, 1, 1);
      access(1, 'h101, 127, 2);
      access(1, 'h102, 255, 4);
      access(1, 'h103, 128, 8);
      access(2, 'h100, 'h7f01, 3);
      access(2, 'h102, 32'hffff80ff, 12);
      access(3, 'h100, 'h7f01, 3);
      access(3, 'h102, 'h80ff, 12);
      access(4, 'h100, 32'h80ff7f01, 15);
      access(4, 'h100, 0, 15, 0, 0, 1);
      for (int lane = 0; lane < 4; lane++) access(5, 'h100 + lane, 0, 4'b1 << lane);
      access(6, 'h100, 0, 3);
      access(6, 'h102, 0, 12);
      access(7, 'h100, 0, 15);
      access(2, 'h101, 0, 0, 0, 1);
      access(4, 'h102, 0, 0, 0, 1);
      access(6, 'h103, 0, 0, 0, 1);
      access(7, 'h101, 0, 0, 0, 1);
      access(4, 'h100, 0, 15, 1);
      if (!bus_fault) $fatal(1, "bus error diagnostic was not retained");
      access(7, 'h100, 0, 15, 2);
      access(4, 'h100, 32'h80ff7f01, 15);
      atomics();
      reset = 1;
      step();
      if (bus_fault) $fatal(1, "reset did not clear fault diagnostic");
      $display("riscv_exu_lsu_tb passed");
      $finish;
   end
   initial begin
      #40000 $fatal(1, "LSU test timeout");
   end
endmodule
