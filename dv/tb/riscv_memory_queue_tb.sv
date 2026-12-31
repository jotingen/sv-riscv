`timescale 1ns / 1ps
module riscv_memory_queue_tb;
   localparam int TIMEOUT = 48;
   logic clock = 0, reset = 1;
   logic irq_software = 0, irq_timer = 0, irq_external = 0, irq_supervisor_external = 0;
   logic [63:0] mtime = 0;
   logic bus_inst_fault, bus_data_fault, unsupported_instruction;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   riscv_pkg::ras_error_t ras_error;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;

   localparam logic [31:0] FAULT_STORE = 'h230;
   localparam logic [31:0] FAULT_LOAD = 'h234;
   localparam logic [31:0] TIMEOUT_PC = 'h004;
   localparam logic [31:0] ADDRS[11] = '{36, 0, 4, 0, 0, 20, 16, 4, 28, 32, 4};
   localparam logic [3:0] SELECTS[11] =
      '{
         4'b1111, 4'b0010, 4'b1111, 4'b0001, 4'b1111, 4'b1111,
         4'b1111, 4'b1111, 4'b1111, 4'b1111, 4'b1111
      };
   wishbone_pkg::bus_req_t pending[2], stalled_req;
   int deadline[2], cycles = 0, requests = 0, traps = 0, queued = 0;
   logic [31:0] word0 = 'h12345678;
   logic accept, respond, saw_overlap = 0, saw_younger_fault = 0;
   logic stalled = 0;
   logic load_passed_div = 0;

   riscv_top #(.BUS_TIMEOUT(TIMEOUT), .RAM_BYTES(64)) dut (
      .bus_inst_line_valid(1'b0), .bus_inst_line_data('0), .line_inst_req(), .line_inst_rsp('0), .line_data_req(), .line_data_rsp('0),
      .cache_flush_start(1'b0), .cache_flush_done(), .cache_clean_start(1'b0),
      .cache_clean_first('0), .cache_clean_last('0), .cache_clean_done(), .l1_events(), .*
   );
   bind riscv_top riscv_assert riscv_assert_inst (.*);
   always #5 clock = ~clock;

   // Memory ordering test program
   function automatic logic [31:0] load(input logic [4:0] rd, input logic [2:0] size,
                                        input logic [11:0] addr);
      return {addr, 5'd0, size, rd, 7'h03};
   endfunction

   function automatic logic [31:0] store(input logic [2:0] size, input logic [4:0] addr);
      return {7'd0, 5'd1, 5'd0, size, addr, 7'h23};
   endfunction

   function automatic logic [31:0] instruction(input logic [31:0] addr);
      case (addr)
         'h200: return 32'h06400093;  // addi x1,x0,100
         'h204: return 32'h00700113;  // addi x2,x0,7
         'h208: return 32'h0220c1b3;  // div x3,x1,x2
         'h20c: return 32'h0221c5b3;  // div x11,x3,x2, waits on the first divide.
         'h210: return load(12, 2, 36);
         'h214: return store(0, 0);
         'h218: return load(4, 4, 1); // Disjoint byte in the store's word.
         'h21c: return load(5, 2, 4); // A second pipelined RAM read.
         'h220: return load(6, 0, 0); // Forward the older byte store.
         'h224: return load(7, 2, 0); // A partial overlap must wait for the store.
         'h228: return 32'h0ff0000f;  // fence
         'h22c: return 32'h0220c1b3;
         FAULT_STORE: return store(2, 16);
         FAULT_LOAD: return load(7, 2, 20);
         'h238, 'h00c: return store(2, 24);
         'h000: return load(8, 2, 4);
         default: begin
            if (traps < 2 && addr == TIMEOUT_PC) return load(9, 2, 28);
            if (traps < 2 && addr == 'h008) return load(10, 2, 32);
            return 32'h00000013;
         end
      endcase
   endfunction

   // Bus model and memory queue scoreboard
   assign accept = bus_data_req.Cyc && bus_data_req.Stb && !bus_data_rsp.Stall;
   assign respond = bus_data_rsp.Ack || bus_data_rsp.Err;
   always_comb begin
      bus_data_rsp = '0;
      bus_data_rsp.Stall = queued == 2 || cycles % 4 == 0;
      if (bus_data_req.Cyc && queued != 0 && cycles >= deadline[0] && pending[0].Adr != 28) begin
         bus_data_rsp.Err = pending[0].Adr == 16 || pending[0].Adr == 20;
         bus_data_rsp.Ack = !bus_data_rsp.Err;
         bus_data_rsp.Data = pending[0].Adr == 0 ? word0 : 'hfeedbeef;
      end
   end

   always_ff @(posedge clock) begin
      if (reset) bus_inst_rsp <= '0;
      else begin
         cycles <= cycles + 1;
         bus_inst_rsp.Ack <= bus_inst_req.Cyc && bus_inst_req.Stb;
         if (bus_inst_req.Cyc && bus_inst_req.Stb) bus_inst_rsp.Data <= instruction(bus_inst_req.Adr);
         if (stalled && bus_data_req.Cyc && bus_data_req != stalled_req)
            $fatal(1, "request changed while stalled");
         stalled <= bus_data_req.Cyc && bus_data_req.Stb && bus_data_rsp.Stall;
         stalled_req <= bus_data_req;

         if (!bus_data_req.Cyc) queued <= 0;
         else queued <= queued + int'(accept) - int'(respond);
         if (respond) begin
            pending[0] <= pending[1];
            deadline[0] <= deadline[1];
            if (pending[0].We && bus_data_rsp.Ack) word0[7:0] <= pending[0].Data[7:0];
         end
         if (accept) begin
            if (requests >= $size(ADDRS) || bus_data_req.Adr != ADDRS[requests]
               || bus_data_req.Sel != SELECTS[requests] || bus_data_req.We != (requests inside {3, 6}))
               $fatal(1, "out-of-order or unexpected request %0d: %h", requests, bus_data_req.Adr);
            pending[queued - int'(respond)] <= bus_data_req;
            deadline[queued - int'(respond)] <= cycles + 12;
            requests <= requests + 1;
            if (requests == 2 && queued == 1 && !respond) saw_overlap <= 1;
         end
         if (dut.riscv_exu.exec_valid[dut.riscv_exu.ORDERED_LANE]
            && dut.riscv_exu.ordered_exec.uop.idu.addr == 'h210
            && dut.riscv_exu.ordered_pending && dut.riscv_exu.ordered.idu.addr == 'h20c)
            load_passed_div <= 1;
         if (dut.riscv_exu.mem_valid && dut.riscv_exu.mem_trap.valid
            && dut.riscv_exu.mem_rvfi.pc_rdata == FAULT_LOAD) saw_younger_fault <= 1;

         if (rvfi_valid[0]) begin
            if (rvfi[0].trap) begin
               if (traps == 0) begin
                  if (!saw_younger_fault || rvfi[0].pc_rdata != FAULT_STORE || dut.trap.cause != 7
                     || dut.trap.value != 16 || ras_error.site != riscv_pkg::BUS_ERR)
                     $fatal(1, "older store fault must win over the completed younger load fault");
               end else if (traps == 1) begin
                  if (requests != 10 || rvfi[0].pc_rdata != TIMEOUT_PC || dut.trap.cause != 5
                     || dut.trap.value != 28 || ras_error.site != riscv_pkg::BUS_TIMEOUT)
                     $fatal(1, "timeout must abort the second outstanding read and report the oldest");
               end else $fatal(1, "unexpected extra trap");
               traps <= traps + 1;
            end else begin
               case (rvfi[0].pc_rdata)
                  'h20c: if (rvfi[0].rd_wdata != 2) $fatal(1, "dependent divide result");
                  'h210: if (!load_passed_div || rvfi[0].rd_wdata != 'hfeedbeef)
                     $fatal(1, "independent load did not pass the blocked divide");
                  'h218: if (rvfi[0].rd_wdata != 'h56) $fatal(1, "disjoint byte read");
                  'h21c: if (rvfi[0].rd_wdata != 'hfeedbeef) $fatal(1, "overlapped second read");
                  'h220: if (rvfi[0].rd_wdata != 'h64) $fatal(1, "forwarded byte from older store");
                  'h224: if (rvfi[0].rd_wdata != 'h12345664)
                     $fatal(1, "partially covered load must wait for the older store");
                  FAULT_LOAD, 'h008, 'h238, 'h00c: $fatal(1, "younger wrong-path retirement");
                  'h000: begin
                     if (rvfi[0].rd_addr != 8 || rvfi[0].rd_wdata != 'hfeedbeef)
                        $fatal(1, "handler's load was corrupted");
                     if (traps == 2) begin
                        if (!saw_overlap || requests != 11 || !bus_data_fault)
                           $fatal(1, "missing bus overlap, forwarding, recovery request, or sticky fault");
                        $display("riscv_memory_queue_tb passed");
                        $finish;
                     end
                  end
               endcase
            end
         end
      end
   end

   // Reset and watchdog
   initial begin
      #20 reset = 0;
      #10000 $fatal(1, "memory queue timeout");
   end
endmodule
