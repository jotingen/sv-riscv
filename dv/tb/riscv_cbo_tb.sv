// Cache-block instructions through decode, the store buffer, Sv32 and L1D.
`timescale 1ns / 1ps
module riscv_cbo_tb;
   logic clock = 0, reset = 1;
   logic irq_software = 0, irq_timer = 0, irq_external = 0, irq_supervisor_external = 0;
   logic [63:0] mtime = 0;
   logic bus_inst_fault, bus_data_fault, unsupported_instruction;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   wishbone_pkg::dst_req_t line_data_req;
   wishbone_pkg::dst_rsp_t line_data_rsp;
   riscv_pkg::ras_error_t ras_error;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;
   logic [127:0] lines[16];
   int fills, writes, zero_loads, refill_loads;

   riscv_top #(
      .L1D_LINES(4), .CACHE_BYTES(256), .STORE_BUFFER_BYTES(256), .ZICBOM(1)
   ) dut (
      .bus_inst_line_valid(1'b0), .bus_inst_line_data('0),
      .line_inst_req(), .line_inst_rsp('0),
      .cache_flush_start(1'b0), .cache_flush_done(), .cache_clean_start(1'b0),
      .cache_clean_first('0), .cache_clean_last('0), .cache_clean_done(), .l1_events(), .*
   );
   always #5 clock = ~clock;

   function automatic logic [31:0] instruction(input logic [31:0] addr);
      case (addr)
         'h200: return 'h00f00093; // x1 = 0xf
         'h204: return 'h05500113; // x2 = 0x55
         'h208: return 'hfe20a8a3; // sw x2,-15(x1): dirty victim
         'h20c: return 'h04f00193; // x3 = 0x4f (unaligned within conflicting block)
         'h210: return 'h0041a00f; // cbo.zero (x3): allocate without a fill
         'h214: return 'hffd1a283; // lw x5,-3(x3)
         'h218: return 'hff11a303; // lw x6,-15(x3)
         'h21c: return 'h0011a00f; // cbo.clean (x3): write back, keep resident
         'h220: return 'hff51a383; // lw x7,-11(x3)
         'h224: return 'hfe21a8a3; // sw x2,-15(x3)
         'h228: return 'h0021a00f; // cbo.flush (x3): write back and invalidate
         'h22c: return 'hff11a403; // lw x8,-15(x3)
         'h230: return 'hfe01a8a3; // sw x0,-15(x3)
         'h234: return 'h0001a00f; // cbo.inval (x3): discard dirty line
         'h238: return 'hff11a483; // lw x9,-15(x3)
         'h23c: return 'h0041a00f; // cbo.zero (x3): hit
         'h240: return 'hff91a503; // lw x10,-7(x3)
         'h244: return 'h10000593; // x11 = 0x100, outside cache window
         'h248: return 'h0015a00f; // cbo.clean (x11): no external beat
         'h24c: return 'h0045a00f; // cbo.zero (x11): store access fault
         'h000: return 'h80000637; // trap handler: install Sv32 with root at 0x1000
         'h004: return 'h00160613;
         'h008: return 'h18061073; // csrw satp,x12
         'h00c: return 'h40000637;
         'h010: return 'h34161073; // csrw mepc,x12 (0x40000000)
         'h014: return 'h0c000613;
         'h018: return 'h30a61073; // csrw menvcfg,x12 (CBZE | CBCFE)
         'h01c: return 'h00001637;
         'h020: return 'h80060613;
         'h024: return 'h30061073; // csrw mstatus,x12 (MPP=S)
         'h028: return 'h30200073; // mret
         'h3000: return 'h40001637; // x12 = 0x40001000
         'h3004: return 'h04f60613; // x12 = 0x4000104f -> PA 0x4f
         'h3008: return 'h0016200f; // cbo.clean (x12): readable, D=0
         'h300c: return 'h0046200f; // cbo.zero (x12): store page fault
         default: return 'h00000013;
      endcase
   endfunction

   always_ff @(posedge clock) begin
      bus_inst_rsp <= '0;
      bus_data_rsp <= '0;
      line_data_rsp <= '0;
      if (!reset && bus_inst_req.Cyc && bus_inst_req.Stb) begin
         bus_inst_rsp.Ack <= 1;
         bus_inst_rsp.Data <= instruction(bus_inst_req.Adr);
      end
      if (!reset && bus_data_req.Cyc && bus_data_req.Stb) begin
         if (bus_data_req.We || bus_data_req.Tgc != 0) $fatal(1, "CBO leaked to uncached bus");
         bus_data_rsp.Ack <= 1;
         case (bus_data_req.Adr)
            'h1400: bus_data_rsp.Data <= 'h801; // branch -> 0x2000
            'h2000: bus_data_rsp.Data <= 'hc4b; // X/R/A -> 0x3000
            'h2004: bus_data_rsp.Data <= 'h043; // R/A, no W/D -> 0x0
            default: $fatal(1, "unexpected uncached read %h", bus_data_req.Adr);
         endcase
      end
      if (!reset && line_data_req.Cyc && line_data_req.Stb) begin
         line_data_rsp.Ack <= 1;
         line_data_rsp.Data <= lines[line_data_req.Adr[7:4]];
         if (line_data_req.We) begin
            if (writes != 0 && !line_data_req.Tga) $fatal(1, "missing clean writeback tag");
            lines[line_data_req.Adr[7:4]] <= line_data_req.Data;
            writes <= writes + 1;
         end else fills <= fills + 1;
      end
   end

   initial begin
      foreach (lines[i]) lines[i] = '1;
      repeat (2) @(negedge clock);
      reset = 0;
      forever begin
         @(negedge clock);
         if (!rvfi_valid[0]) continue;
         if (rvfi[0].trap != (rvfi[0].pc_rdata inside {'h24c, 'h4000000c}))
            $fatal(1, "unexpected trap state at %h", rvfi[0].pc_rdata);
         case (rvfi[0].pc_rdata)
            'h214, 'h218, 'h220, 'h240: begin
               if (rvfi[0].rd_wdata != 0) $fatal(1, "zero did not cover whole line");
               zero_loads++;
            end
            'h22c, 'h238: begin
               if (rvfi[0].rd_wdata != 'h55) $fatal(1, "incorrect post-invalidate refill");
               refill_loads++;
            end
            'h24c:
               if (!dut.trap.valid || dut.trap.cause != 7 || dut.trap.value != 'h100)
                  $fatal(1, "uncached zero must fault at its effective address");
            'h4000000c: begin
               if (!dut.trap.valid || dut.trap.cause != 15 || dut.trap.value != 'h4000104f
                  || zero_loads != 4 || refill_loads != 2 || fills != 3 || writes != 4
                  || lines[0][31:0] != 'h55 || lines[4] != '0)
                  $fatal(1, "CBO translation, allocation, or writeback failed: fills=%0d writes=%0d", fills, writes);
               $display("riscv_cbo_tb passed");
               $finish;
            end
            default: ;
         endcase
      end
   end

   initial begin
      #15000 $fatal(1, "cache-block instruction test timed out");
   end
endmodule
