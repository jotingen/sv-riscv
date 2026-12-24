// Directed tests for Wishbone handshakes, flushing, responses, and faults.
`timescale 1ns / 1ps
module wishbone_driver_tb;
   logic clock = 0;
   logic reset, flush;
   logic req_vld, req_rnw, req_ack;
   logic [31:0] req_addr, req_data;
   logic [3:0] req_sel;
   logic rsp_vld, rsp_err, rsp_ack, fault;
   logic [31:0] rsp_addr, rsp_data;
   wishbone_pkg::bus_req_t bus_req;
   wishbone_pkg::bus_rsp_t bus_rsp;
   wishbone_pkg::bus_req_t held_req;

   riscv_wishbone_driver dut (.*);
   always #5 clock = ~clock;

   task automatic check(input logic condition, input string message);
      if (condition !== 1'b1) $fatal(1, "%s", message);
   endtask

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

   initial begin
      #10000;
      $fatal(1, "test timeout");
   end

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
         && !bus_req.Stb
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

      // ERR wins over ACK and is returned with the response; fault is a sticky
      // diagnostic, but the driver keeps servicing requests.
      start_request(1, 32'h00000400, 0, 4'b1111);
      bus_rsp.Ack = 1;
      bus_rsp.Err = 1;
      step();
      bus_rsp = '0;
      check(fault && rsp_vld && rsp_err && rsp_addr == 32'h00000400 && !bus_req.Cyc,
            "ERR was not returned with the response");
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
      reset_driver();
      start_request(1, 32'h00000600, 0, 4'b1111);
      bus_rsp.Ack = 1;
      step();
      check(rsp_vld && !fault, "driver did not recover after reset");
      $display("wishbone_driver_tb passed");
      $finish;
   end
endmodule
