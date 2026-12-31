// Directed tests for Wishbone handshakes, flushing, responses, and faults.
`timescale 1ns / 1ps
module wishbone_driver_tb;
   logic clock = 0;
   logic reset, flush;
   logic req_vld, req_rnw, req_ack;
   logic [31:0] req_addr, req_data;
   logic [3:0] req_sel;
   logic rsp_vld, rsp_live, rsp_err, rsp_ack, idle, fault;
   riscv_pkg::bus_error_t rsp_error;
   riscv_pkg::ras_error_t ras_error;
   // Every RERI event the driver reports, checked against the expected count.
   int ras_count = 0;
   riscv_pkg::ras_error_t last_ras;
   logic [31:0] rsp_addr, rsp_data;
   wishbone_pkg::bus_req_t bus_req;
   wishbone_pkg::bus_rsp_t bus_rsp;
   wishbone_pkg::bus_req_t held_req;

   logic bus_pause = 1'b0;
   riscv_wishbone_driver #(.TIMEOUT(16)) dut (.*);
   always #5 clock = ~clock;
   // RAS event capture
   always @(posedge clock) begin
      if (!reset && ras_error.valid) begin
         ras_count++;
         last_ras = ras_error;
      end
   end

   // The previous cycle's event must be the only new one and match these fields.
   task automatic check_ras(input int count, input logic [1:0] sev, input logic [7:0] ec,
                            input logic [7:0] site, input logic [31:0] addr, input string message);
      check(ras_count == count && last_ras.sev == sev && last_ras.ec == ec
            && last_ras.site == site && last_ras.addr == addr
            && last_ras.unit == riscv_pkg::RAS_UNIT_LSU_BUS,
            $sformatf("%s: count=%0d %p", message, ras_count, last_ras));
   endtask

   task automatic check(input logic condition, input string message);
      if (condition !== 1'b1) $fatal(1, "%s", message);
   endtask

   // Transaction stimulus helpers
   task automatic step();
      @(posedge clock);
      #1;
   endtask

   // Presents a request for one cycle; req_ack must be combinational in idle, and the
   // payload must appear on the bus the following cycle.
   task automatic start_request(input logic rnw, input logic [31:0] addr, input logic [31:0] data,
                                input logic [3:0] sel);
      req_vld = 1;
      req_rnw = rnw;
      req_addr = addr;
      req_data = data;
      req_sel = sel;
      #1;
      check(req_ack && !rsp_vld, "request not accepted in idle");
      step();
      req_vld = 0;
      #1;
      check(bus_req.Cyc && bus_req.Stb, "bus request not started");
      check(bus_req.We == !rnw && bus_req.Adr == addr && bus_req.Data == data && bus_req.Sel == sel,
            "incorrect bus request");
   endtask

   task automatic reset_driver();
      reset = 1;
      flush = 0;
      req_vld = 0;
      rsp_ack = 0;
      bus_rsp = '0;
      step();
      check(!bus_req.Cyc && !rsp_vld && !fault, "reset did not clear driver");
      reset = 0;
      #1;
   endtask

   // Watchdog
   initial begin
      #10000;
      $fatal(1, "test timeout");
   end

   // Directed bus and error cases
   initial begin
      reset = 1;
      flush = 0;
      req_vld = 0;
      req_rnw = 0;
      req_addr = 0;
      req_data = 0;
      req_sel = 0;
      rsp_ack = 0;
      bus_rsp = '0;
      reset_driver();

      // Stalled read: payload must not follow changing upstream inputs.
      bus_rsp.Stall = 1;
      start_request(1, 32'h00001234, 32'h12345678, 4'b0101);
      held_req = bus_req;
      req_vld = 1;
      req_rnw = 0;
      req_addr = 32'hffffffff;
      req_data = 32'hdeadbeef;
      req_sel = 4'b1111;
      repeat (3) begin
         step();
         check(bus_req === held_req && !req_ack && !rsp_vld, "stalled bus request changed");
      end
      req_vld = 0;
      bus_rsp.Stall = 0;
      step();
      check(
           bus_req.Cyc
         &&!bus_req.Stb
         && bus_req.Adr == held_req.Adr
         && bus_req.Data == held_req.Data
         && bus_req.Sel == held_req.Sel
         && bus_req.We == held_req.We,
         "accepted read not held while waiting");
      repeat (2) begin
         step();
         check(bus_req.Cyc && !bus_req.Stb && !rsp_vld, "delayed read completed early");
      end
      bus_rsp.Data = 32'hcafe1234;
      bus_rsp.Ack = 1;
      step();
      bus_rsp.Ack = 0;
      check(!bus_req.Cyc && rsp_vld && rsp_addr == 32'h00001234 && rsp_data == 32'hcafe1234,
            "incorrect read response");
      bus_rsp.Data = 32'hffffffff;
      repeat (3) begin
         step();
         check(rsp_vld && rsp_addr == 32'h00001234 && rsp_data == 32'hcafe1234 && !req_ack,
               "response changed under backpressure");
      end
      rsp_ack = 1;
      step();
      rsp_ack = 0;
      check(!rsp_vld && !bus_req.Cyc, "response was not consumed");

      // Write with ACK on the acceptance cycle.
      start_request(0, 32'h00005678, 32'h89abcdef, 4'b1010);
      bus_rsp.Data = 32'h5678abcd;
      bus_rsp.Ack = 1;
      step();
      bus_rsp.Ack = 0;
      check(!bus_req.Cyc && rsp_vld && rsp_addr == 32'h00005678 && rsp_data == 32'h5678abcd,
            "zero-latency write ACK lost");
      rsp_ack = 1;
      step();
      rsp_ack = 0;

      // A flushed but unaccepted transaction remains on the bus until drained.
      bus_rsp.Stall = 1;
      start_request(1, 32'h00000100, 32'h0, 4'b1111);
      held_req = bus_req;
      flush = 1;
      step();
      check(bus_req === held_req && !rsp_vld, "flush withdrew stalled request");
      flush = 0;
      step();
      check(bus_req === held_req, "flushed request changed before acceptance");
      bus_rsp.Stall = 0;
      step();
      check(bus_req.Cyc && !bus_req.Stb, "flushed request not accepted");
      bus_rsp.Ack = 1;
      step();
      bus_rsp.Ack = 0;
      check(!rsp_vld && !bus_req.Cyc && !fault, "flushed read produced response");

      // Flush after acceptance, including on the terminating ACK cycle.
      start_request(0, 32'h00000200, 32'h13579bdf, 4'b1111);
      step();
      check(bus_req.Cyc && !bus_req.Stb, "write not accepted");
      flush = 1;
      bus_rsp.Ack = 1;
      step();
      flush = 0;
      bus_rsp.Ack = 0;
      check(!rsp_vld && !bus_req.Cyc && !fault, "flush on ACK did not discard");

      // Flush also cancels a held response and blocks new request acceptance.
      start_request(1, 32'h00000300, 0, 4'b1111);
      bus_rsp.Ack = 1;
      step();
      bus_rsp.Ack = 0;
      check(rsp_vld, "response missing before flush");
      flush = 1;
      req_vld = 1;
      #1;
      check(!rsp_vld && !req_ack, "flush failed to mask response/request");
      step();
      req_vld = 0;
      flush = 0;
      #1;
      check(!rsp_vld && !bus_req.Cyc, "flushed response persisted");

      // ACK together with ERR violates the protocol and is returned as an error;
      // fault is a sticky diagnostic, but the driver keeps servicing requests.
      check(ras_count == 0, "unexpected RERI event before error tests");
      start_request(1, 32'h00000400, 0, 4'b1111);
      bus_rsp.Ack = 1;
      bus_rsp.Err = 1;
      step();
      bus_rsp = '0;
      check(fault && rsp_vld && rsp_err && rsp_error.status == riscv_pkg::BUS_MULTI
            && rsp_error.detail[2:0] == 3'b011 && rsp_addr == 32'h00000400 && !bus_req.Cyc,
            "ACK+ERR was not returned as a multiple-termination error");
      check(ras_count == 0, "consumed error must be reported by the requester");
      rsp_ack = 1;
      step();
      rsp_ack = 0;
      check(fault && !rsp_vld, "ERR response was not consumed");
      start_request(1, 32'h00000480, 0, 4'b1111);
      bus_rsp.Ack = 1;
      step();
      bus_rsp = '0;
      check(fault && rsp_vld && !rsp_err, "driver did not continue after ERR");
      rsp_ack = 1;
      step();
      rsp_ack = 0;
      reset_driver();

      // RTY after acceptance records the fault even when the request was flushed.
      start_request(0, 32'h00000500, 32'h01234567, 4'b0011);
      step();
      check(bus_req.Cyc && !bus_req.Stb, "RTY request not accepted");
      flush = 1;
      step();
      flush = 0;
      bus_rsp.Rty = 1;
      step();
      bus_rsp.Rty = 0;
      check(fault && !rsp_vld && !bus_req.Cyc, "flushed RTY did not latch fault");
      step();
      check_ras(1, riscv_pkg::RAS_UED, riscv_pkg::RAS_EC_BUS_RETRY, 8'd2, 32'h00000500,
                "flushed RTY was not logged as an uncorrected deferred error");
      check(last_ras.tt == riscv_pkg::RAS_TT_WRITE && !last_ras.c, "flushed RTY event fields");
      reset_driver();

      // An unflushed RTY is reported as an error and flagged as a retry so the
      // core can log a distinct RERI error code.
      start_request(1, 32'h00000580, 0, 4'b1111);
      bus_rsp.Rty = 1;
      step();
      bus_rsp = '0;
      check(fault && rsp_vld && rsp_err && rsp_error.status == riscv_pkg::BUS_RTY,
            "RTY was not returned as a retry error");
      rsp_ack = 1;
      step();
      rsp_ack = 0;
      check(ras_count == 1, "consumed RTY logged by the driver");

      // A cycle with no termination is aborted after TIMEOUT cycles and answered
      // with a timeout error carrying the wait count.
      start_request(1, 32'h00000700, 0, 4'b1111);
      repeat (15) begin
         check(bus_req.Cyc && !rsp_vld, "bus cycle ended before the timeout");
         step();
      end
      check(bus_req.Cyc && !rsp_vld, "bus cycle ended before the timeout");
      step();
      check(!bus_req.Cyc && rsp_vld && rsp_err && rsp_error.status == riscv_pkg::BUS_TIMEOUT
            && rsp_error.detail[15:4] == 12'd15 && rsp_data == 0, "timeout was not reported");
      rsp_ack = 1;
      step();
      rsp_ack = 0;

      // A flushed request that times out was never consumed: uncorrected deferred error.
      start_request(1, 32'h00000740, 0, 4'b1111);
      flush = 1;
      step();
      flush = 0;
      repeat (15) step();
      check(!bus_req.Cyc && !rsp_vld && idle, "flushed timeout did not abort the cycle");
      step();
      check_ras(2, riscv_pkg::RAS_UED, riscv_pkg::RAS_EC_PROTOCOL_TIMEOUT, 8'd3, 32'h00000740,
                "flushed timeout not logged");

      // A termination with no cycle outstanding is ignored and logged.
      bus_rsp.Ack = 1;
      step();
      bus_rsp.Ack = 0;
      check(!rsp_vld && idle, "spurious ACK produced a response");
      step();
      check_ras(3, riscv_pkg::RAS_UED, riscv_pkg::RAS_EC_PROTOCOL_STATE,
                riscv_pkg::RAS_SITE_BUS_SPURIOUS, 32'h00000740, "spurious ACK not logged");

      // An illegal FSM state is an uncontained critical error and recovers to idle.
      /* verilator lint_off ENUMVALUE */
      force dut.state = 2'd3;
      /* verilator lint_on ENUMVALUE */
      #1;
      release dut.state;
      step();
      check(idle, "illegal state did not recover");
      step();
      check_ras(4, riscv_pkg::RAS_UEC, riscv_pkg::RAS_EC_INTERNAL, riscv_pkg::RAS_SITE_BUS_STATE,
                32'h00000740, "illegal state not logged");
      check(!last_ras.c && last_ras.pri == 3 && last_ras.detail == 3, "illegal state fields");
      reset_driver();

      // A termination of a still-stalled beat violates the protocol: the read is
      // answered with a multiple-termination error for the requester to report.
      bus_rsp.Stall = 1;
      start_request(1, 32'h00000800, 0, 4'b1111);
      bus_rsp.Ack = 1;
      step();
      bus_rsp = '0;
      check(fault && rsp_vld && rsp_err && rsp_error.status == riscv_pkg::BUS_MULTI
            && rsp_error.detail[3:0] == 4'b1001 && !bus_req.Cyc,
            "stalled ACK was not returned as a multiple-termination error");
      rsp_ack = 1;
      step();
      rsp_ack = 0;
      check(ras_count == 4, "consumed stalled ACK logged by the driver");
      reset_driver();
      start_request(1, 32'h00000600, 0, 4'b1111);
      bus_rsp.Ack = 1;
      step();
      check(rsp_vld && !fault, "driver did not recover after reset");
      $display("wishbone_driver_tb passed");
      $finish;
   end
endmodule
