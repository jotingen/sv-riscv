`timescale 1ns / 1ps
// Post-commit store buffer with every load on the serial path (RAM_BYTES = 0), as
// on a cache-backed SoC: forwarding, bypass and partial-overlap waits, MMIO
// ordering, a dropped wrong-path store, FENCE drain, and an imprecise drain error.
module riscv_store_buffer_tb;
   localparam int LATENCY = 5;
   localparam logic [31:0] WINDOW = 'h100;
   localparam logic [31:0] ERROR_ADDR = 'hf0;
   localparam logic [31:0] DONE_PC = 'h248;
   logic clock = 0, reset = 1;
   logic irq_software = 0, irq_timer = 0, irq_external = 0, irq_supervisor_external = 0;
   logic [63:0] mtime = 0;
   logic bus_inst_fault, bus_data_fault, unsupported_instruction;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   riscv_pkg::ras_error_t ras_error;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;

   localparam logic [31:0] WRITES[6] = '{'h000, 'h004, 'h00c, 'h018, 'h100, ERROR_ADDR};
   localparam logic [3:0] WRITE_SELECTS[6] = '{4'b1111, 4'b0010, 4'b1111, 4'b1111, 4'b1111, 4'b1111};
   logic [7:0] memory[0:511];
   logic bus_inst_line_valid;
   logic [127:0] bus_inst_line_data;
   wishbone_pkg::bus_req_t pending;
   logic busy = 0;
   int deadline = 0, cycles = 0, writes = 0;
   logic saw_forward = 0, saw_bypass = 0, saw_drop = 0, saw_drain_ras = 0;

   riscv_top #(
      .BUS_TIMEOUT(64), .FETCH_LINES(1), .STORE_BUFFER_BASE(0), .STORE_BUFFER_BYTES(WINDOW)
   ) dut (.line_inst_req(), .line_inst_rsp('0), .line_data_req(), .line_data_rsp('0),
      .cache_flush_start(1'b0), .cache_flush_done(), .cache_clean_start(1'b0),
      .cache_clean_first('0), .cache_clean_last('0), .cache_clean_done(), .l1_events(), .*);
   bind riscv_top riscv_assert riscv_assert_inst (.*);
   always #5 clock = ~clock;

   // ------------
   // Test program
   // ------------
   function automatic logic [31:0] itype(
      input logic [11:0] imm, input logic [4:0] rs1, input logic [2:0] f3,
      input logic [4:0] rd, input logic [6:0] op
   );
      return {imm, rs1, f3, rd, op};
   endfunction

   function automatic logic [31:0] stype(
      input logic [11:0] imm, input logic [4:0] rs2, input logic [2:0] f3
   );
      return {imm[11:5], rs2, 5'd0, f3, imm[4:0], 7'h23};
   endfunction

   function automatic logic [31:0] lw(input logic [4:0] rd, input logic [11:0] imm);
      return itype(imm, 5'd0, 3'd2, rd, 7'h03);
   endfunction

   function automatic logic [31:0] instruction(input logic [31:0] addr);
      case (addr)
         'h200: return itype('h55, 5'd0, 3'd0, 5'd1, 7'h13); // addi x1,x0,0x55
         'h204: return stype(0, 5'd1, 3'd2);                 // sw x1,0(x0)
         'h208: return lw(2, 0);                             // Forwarded from the buffer.
         'h20c: return stype(5, 5'd1, 3'd0);                 // sb x1,5(x0)
         'h210: return stype(12, 5'd1, 3'd2);                // Builds a drain backlog.
         'h214: return stype(24, 5'd1, 3'd2);
         'h218: return lw(4, 8);                             // Bypasses the buffer.
         'h21c: return lw(3, 4);                             // Partial overlap waits.
         'h220: return stype('h100, 5'd1, 3'd2);             // MMIO store after a drain.
         'h224: return 32'h0231c2b3;                         // div x5,x3,x3
         'h228: return 32'h0252c2b3;                         // div x5,x5,x5
         'h22c: return 32'h00029663;                         // bne x5,x0,+12
         'h230: return stype(16, 5'd1, 3'd2);                // Wrong path.
         'h234: return stype(20, 5'd1, 3'd2);                // Wrong path.
         'h238: return 32'h0ff0000f;                         // fence
         'h23c: return stype(ERROR_ADDR, 5'd1, 3'd2);        // Drain error.
         'h240: return 32'h0ff0000f;                         // fence
         'h244: return lw(6, 16);
         DONE_PC: return 32'h0000006f;                       // j .
         default: return 32'h00000013;
      endcase
   endfunction

   // --------------------------
   // Single-outstanding data bus
   // --------------------------
   always_comb begin
      bus_data_rsp = '0;
      bus_data_rsp.Stall = busy;
      if (bus_data_req.Cyc && busy && cycles >= deadline) begin
         bus_data_rsp.Err = pending.Adr == ERROR_ADDR;
         bus_data_rsp.Ack = !bus_data_rsp.Err;
         for (int b = 0; b < 4; b++) bus_data_rsp.Data[8*b+:8] = memory[pending.Adr[8:0] + b];
      end
   end

   initial begin
      for (int i = 0; i < 512; i++) memory[i] = '0;
      {memory[7], memory[6], memory[5], memory[4]} = 'h11223344;
      {memory[11], memory[10], memory[9], memory[8]} = 'ha5a5a5a5;
   end

   always @(posedge clock) begin
      if (reset) begin
         bus_inst_rsp <= '0;
         bus_inst_line_valid <= 0;
      end else begin
         cycles <= cycles + 1;
         bus_inst_rsp.Ack <= bus_inst_req.Cyc && bus_inst_req.Stb;
         bus_inst_line_valid <= bus_inst_req.Cyc && bus_inst_req.Stb;
         if (bus_inst_req.Cyc && bus_inst_req.Stb) begin
            bus_inst_rsp.Data <= instruction(bus_inst_req.Adr);
            for (int i = 0; i < 4; i++)
               bus_inst_line_data[32*i+:32] <= instruction({bus_inst_req.Adr[31:4], 4'b0} + 4 * i);
         end

         if (bus_data_rsp.Ack || bus_data_rsp.Err) begin
            busy <= 0;
            if (bus_data_rsp.Ack && pending.We && pending.Adr < WINDOW
               && !dut.riscv_exu.exec_stage.sb_pop)
               $fatal(1, "store buffer did not free the entry on Ack");
            if (pending.We && bus_data_rsp.Ack)
               for (int b = 0; b < 4; b++)
                  if (pending.Sel[b]) memory[pending.Adr[8:0] + b] <= pending.Data[8*b+:8];
         end
         if (bus_data_req.Cyc && bus_data_req.Stb && !busy) begin
            busy <= 1;
            pending <= bus_data_req;
            deadline <= cycles + LATENCY;
            if (bus_data_req.We) begin
               if (writes >= $size(WRITES) || bus_data_req.Adr != WRITES[writes]
                  || bus_data_req.Sel != WRITE_SELECTS[writes])
                  $fatal(1, "unexpected or out-of-order write %0d: %h", writes, bus_data_req.Adr);
               writes <= writes + 1;
            end
            if (bus_data_req.Adr >= WINDOW && dut.riscv_exu.exec_stage.sb_count != 0)
               $fatal(1, "access outside the window passed buffered stores");
         end

         // Store-buffer events
         if (dut.riscv_exu.exec_stage.forward_start && dut.riscv_exu.exec_stage.head_forward)
            saw_forward <= 1;
         if (dut.riscv_exu.exec_stage.serial_start && dut.riscv_exu.exec_stage.sb_count != 0)
            saw_bypass <= 1;
         if (dut.riscv_exu.flush
            && dut.riscv_exu.exec_stage.sb_count != dut.riscv_exu.exec_stage.sb_committed_next)
            saw_drop <= 1;
         if (ras_error.valid) begin
            if (ras_error.unit != riscv_pkg::RAS_UNIT_LSU_BUS || ras_error.sev != riscv_pkg::RAS_UEC
               || ras_error.tt != riscv_pkg::RAS_TT_WRITE || ras_error.addr != ERROR_ADDR)
               $fatal(1, "unexpected RERI event");
            saw_drain_ras <= 1;
         end

         if (rvfi_valid[0]) begin
            if (rvfi[0].trap) $fatal(1, "unexpected trap at %h", rvfi[0].pc_rdata);
            case (rvfi[0].pc_rdata)
               'h208: if (rvfi[0].rd_wdata != 'h55) $fatal(1, "buffered word not forwarded");
               'h218: if (rvfi[0].rd_wdata != 'ha5a5a5a5) $fatal(1, "bypassing load");
               'h21c: if (rvfi[0].rd_wdata != 'h11225544) $fatal(1, "partial overlap read");
               'h230, 'h234: $fatal(1, "wrong-path store retired");
               'h244: if (rvfi[0].rd_wdata != 0) $fatal(1, "wrong-path store reached memory");
               DONE_PC: begin
                  if (!saw_forward || !saw_bypass || !saw_drop || !saw_drain_ras || !bus_data_fault
                     || writes != $size(WRITES))
                     $fatal(1, "missing forward %0b, bypass %0b, drop %0b, drain error %0b/%0b, writes %0d",
                            saw_forward, saw_bypass, saw_drop, saw_drain_ras, bus_data_fault, writes);
                  $display("riscv_store_buffer_tb passed");
                  $finish;
               end
               default: ;
            endcase
         end
      end
   end

   // Reset and watchdog
   initial begin
      #20 reset = 0;
      #20000 $fatal(1, "store buffer timeout");
   end
endmodule
