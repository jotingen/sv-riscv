`timescale 1ns / 1ps
module riscv_branch_tb;
   logic clock = 0, reset = 1;
   logic irq_software = 0, irq_timer = 0, irq_external = 0, irq_supervisor_external = 0;
   logic [63:0] mtime = 0;
   logic bus_inst_fault, bus_data_fault, unsupported_instruction;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp = '0;
   logic bus_inst_line_valid = 0;
   logic [127:0] bus_inst_line_data;
   riscv_pkg::ras_error_t ras_error;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;
   int branches = 0, hits = 0, indirects = 0, compressed_jumps = 0;
   int line_replays = 0, data_requests = 0;
   logic saw_speculative_alu = 0;
   logic saw_speculative_load = 0;
   logic saw_speculative_md = 0;
   logic saw_multiple_branches = 0;
   logic saw_early_redirect = 0, saw_squashed_redirect = 0, saw_older_trap = 0;
   int pending_branches;
   logic [31:0] expected_pc = 'h200;
   logic [63:0] expected_order = 0;

   riscv_top #(.FETCH_LINES(1), .RAM_BYTES(4)) dut (.line_inst_req(), .line_inst_rsp('0), .line_data_req(), .line_data_rsp('0),
      .cache_flush_start(1'b0), .cache_flush_done(), .cache_clean_start(1'b0),
      .cache_clean_first('0), .cache_clean_last('0), .cache_clean_done(), .l1_events(), .*);
   bind riscv_top riscv_assert riscv_assert_inst (.*);
   always #5 clock = ~clock;

   always_comb begin
      pending_branches = 0;
      for (int i = 0; i < dut.riscv_exu.ROB_DEPTH; i++)
         pending_branches += int'(dut.riscv_exu.rob_br_pending[i]);
   end

   // --------------------
   // Branch test program
   // --------------------
   function automatic logic [31:0] branch(input logic [12:0] offset);
      return {offset[12], offset[10:5], 5'd0, 5'd1, 3'b001, offset[4:1], offset[11], 7'h63};
   endfunction
   function automatic logic [31:0] jump(input logic [20:0] offset);
      return {offset[20], offset[10:1], offset[11], offset[19:12], 5'd0, 7'h6f};
   endfunction
   function automatic logic [15:0] c_jump(input logic [11:0] offset);
      return {3'b101, offset[11], offset[4], offset[9:8], offset[10], offset[6],
         offset[7], offset[3:1], offset[5], 2'b01};
   endfunction

   function automatic logic [31:0] instruction(input logic [31:0] addr);
      case (addr)
         'h200: return 32'h01000093; // addi x1,x0,16
         'h204: return 32'hfff08093; // addi x1,x1,-1
         'h208: return branch(-13'd4);
         'h20c: return 32'h00002183; // lw x3,0(x0)
         'h210: return 32'h02108233; // mul x4,x1,x1
         'h214: return 32'h22600113; // addi x2,x0,0x226
         'h218: return 32'h00010067; // jalr x0,x2,0
         'h21c: return 32'h00002023; // wrong-path store
         'h224: return {c_jump(12'd14), 16'h0001};
         'h234: return 32'h24800113; // addi x2,x0,0x248
         'h238: return jump(-21'd32);
         'h248: return 32'h0000100f; // fence.i
         'h24c: return jump(21'd22); // Target at the end of another line.
         'h260: return 32'h82930001; // c.nop + low half of addi x5,x1,42
         'h264: return 32'h000102a0; // high half + c.nop
         'h268, 'h290: return 32'h0252c333; // div x6,x5,x5
         'h26c: return 32'h26628067; // jalr x0,x5,0x266 -> 0x290
         'h270: return 32'h00002023; // wrong-path store
         'h294: return 32'h00102383; // misaligned lw x7,1(x0)
         'h298: return 32'h27628067; // younger jalr -> 0x2a0
         default: return 32'h00000013;
      endcase
   endfunction

   always_comb begin
      bus_data_rsp = '0;
      bus_data_rsp.Ack = bus_data_req.Cyc && bus_data_req.Stb;
      bus_data_rsp.Data = 32'h12345678;
   end

   // Bus model and retirement checks
   always_ff @(posedge clock) begin
      if (reset) bus_inst_rsp <= '0;
      else begin
         bus_inst_rsp.Ack <= bus_inst_req.Cyc && bus_inst_req.Stb;
         bus_inst_line_valid <= 1'b0;
         if (bus_inst_req.Cyc && bus_inst_req.Stb) begin
            bus_inst_rsp.Data <= instruction(bus_inst_req.Adr);
            // Leave one range on the scalar path to test mixed response sizes.
            bus_inst_line_valid <= bus_inst_req.Adr[31:4] != 'h23;
            for (int word_index = 0; word_index < 4; word_index++)
               bus_inst_line_data[word_index*32+:32]
                  <= instruction({bus_inst_req.Adr[31:4], 4'b0} + 32'(4 * word_index));
         end
         if (bus_data_req.Cyc && bus_data_req.Stb) begin
            if (bus_data_req.We || bus_data_req.Adr != 0 || bus_data_req.Sel != 4'hf)
                  $fatal(1, "unexpected data request");
            data_requests <= data_requests + 1;
         end
         if (dut.riscv_ifu.replay_line) line_replays <= line_replays + 1;
         if (dut.riscv_exu.dispatch && dut.riscv_exu.branch_pending
            && dut.riscv_exu.alu_supported && !dut.riscv_exu.is_branch)
            saw_speculative_alu <= 1;
         if (dut.riscv_exu.dispatch && dut.riscv_exu.branch_pending
            && dut.riscv_exu.lsu_supported)
            saw_speculative_load <= 1;
         if (dut.riscv_exu.dispatch && dut.riscv_exu.branch_pending
            && dut.riscv_exu.md_supported)
            saw_speculative_md <= 1;
         if (pending_branches > 1) saw_multiple_branches <= 1;
         if (dut.frontend_flush && !dut.flush) begin
            if (dut.frontend_flush_addr == 'h290) saw_early_redirect <= 1;
            if (dut.frontend_flush_addr == 'h2a0) saw_squashed_redirect <= 1;
         end
         if (unsupported_instruction || ras_error.valid || (dut.trap.valid && dut.trap.pc != 'h294))
            $fatal(1, "wrong-path effect or unexpected trap: pc=%h insn=%h cause=%h value=%h ras=%b unsupported=%b",
               dut.idu.addr, dut.idu.data, dut.trap.cause, dut.trap.value, ras_error.valid,
               unsupported_instruction);
         if (dut.riscv_exu.dispatch && dut.idu.addr == 'h218 && indirects == 1
            && (!dut.idu.br.taken || dut.idu.br.target != 'h226))
            $fatal(1, "second JALR did not use the trained (now stale) target");
         if (rvfi_valid[0]) begin
            if (rvfi[0].pc_rdata != expected_pc || rvfi[0].order != expected_order)
               $fatal(1, "prediction disturbed architectural PC or order");
            expected_pc <= rvfi[0].pc_wdata;
            expected_order <= expected_order + 1'b1;
            case (rvfi[0].pc_rdata)
               'h208: begin
                  branches <= branches + 1;
                  if (branches < 15 && !dut.flush) hits <= hits + 1;
                  if (branches == 15 && (!dut.flush || dut.flush_addr != 'h20c))
                     $fatal(1, "predicted-taken loop exit did not recover");
               end
               'h20c: if (rvfi[0].rd_addr != 3 || rvfi[0].rd_wdata != 'h12345678)
                  $fatal(1, "speculative load did not retire correctly");
               'h210: if (rvfi[0].rd_addr != 4 || rvfi[0].rd_wdata != 0)
                  $fatal(1, "speculative multiply did not retire correctly");
               'h218: begin
                  indirects <= indirects + 1;
                  if (!dut.flush || dut.flush_addr != (indirects == 0 ? 'h226 : 'h248))
                     $fatal(1, "cold or stale JALR target did not recover");
               end
               'h226: begin
                  compressed_jumps <= compressed_jumps + 1;
                  if (dut.flush || rvfi[0].pc_wdata != 'h234)
                     $fatal(1, "compressed direct jump should predict its target");
               end
               'h238: if (dut.flush || rvfi[0].pc_wdata != 'h218)
                  $fatal(1, "backward direct jump should predict its target");
               'h262: begin
                  if (rvfi[0].rd_wdata != 42 || branches != 16 || hits < 12
                     || indirects != 2 || compressed_jumps != 1 || line_replays == 0
                     || data_requests == 0 || !saw_speculative_alu || !saw_speculative_load
                     || !saw_speculative_md || !saw_multiple_branches)
                     $fatal(1, "missing prediction, speculation, or recovery: branches=%0d hits=%0d indirects=%0d compressed=%0d replays=%0d reads=%0d alu=%b load=%b md=%b multiple=%b",
                        branches, hits, indirects, compressed_jumps, line_replays, data_requests,
                        saw_speculative_alu, saw_speculative_load, saw_speculative_md,
                        saw_multiple_branches);
               end
               'h26c: if (!saw_early_redirect || !dut.flush || dut.frontend_flush)
                  $fatal(1, "misprediction did not redirect early exactly once");
               'h294: begin
                  if (!saw_squashed_redirect || !rvfi[0].trap || dut.trap.cause != 4
                     || !dut.frontend_flush || dut.frontend_flush_addr != 0)
                     $fatal(1, "older trap did not override the speculative redirect");
                  saw_older_trap <= 1;
               end
               'h000: begin
                  if (!saw_older_trap) $fatal(1, "unexpected trap handler entry");
                  $display("riscv_branch_tb passed (%0d of 15 taken branches correctly predicted)", hits);
                  $finish;
               end
               'h21c, 'h270, 'h298, 'h2a0: $fatal(1, "wrong-path instruction retired");
               default: ;
            endcase
         end
      end
   end

   // Reset and watchdog
   initial begin
      #20 reset = 0;
      #15000 $fatal(1, "branch test timeout");
   end
endmodule
