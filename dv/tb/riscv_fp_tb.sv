`timescale 1ns / 1ps
module riscv_fp_tb;
   logic clock = 0, reset = 1;
   logic irq_software = 0, irq_timer = 0, irq_external = 0, irq_supervisor_external = 0;
   logic [63:0] mtime = '0;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   logic bus_inst_fault, bus_data_fault, unsupported_instruction;
   riscv_pkg::ras_error_t ras_error;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;
   logic [31:0] memory[16];
   int expected_traps = 0;

   riscv_top #(.FPU(1)) dut (
      .bus_inst_line_valid(1'b0), .bus_inst_line_data('0),
      .line_inst_req(), .line_inst_rsp('0), .line_data_req(), .line_data_rsp('0),
      .cache_flush_start(1'b0), .cache_flush_done(), .cache_clean_start(1'b0),
      .cache_clean_first('0), .cache_clean_last('0), .cache_clean_done(), .l1_events(), .*
   );
   always #5 clock = ~clock;

   function automatic logic [31:0] instruction(input logic [31:0] address);
      case (address)
         'h000: return 'h34102ff3; // csrr x31,mepc
         'h004: return 'h004f8f93; // addi x31,x31,4
         'h008: return 'h341f9073; // csrw mepc,x31
         'h00c: return 'h30200073; // mret
         'h200: return 'h301022f3; // csrr x5,misa
         'h204: return 'h003022f3; // csrr x5,fcsr (FS off)
         'h208: return 'hf0000053; // fmv.w.x f0,x0 (FS off)
         'h20c: return 'h000020b7; // lui x1,0x2
         'h210: return 'h3000a073; // csrs mstatus,x1 (FS initial)
         'h214: return 'h10000113; // addi sp,x0,0x100
         'h218: return 'ha4022002; // c.fldsp f0,0(sp); c.fsdsp f0,8(sp)
         'h21c: return 'he8066092; // c.flwsp f1,4(sp); c.fswsp f1,16(sp)
         'h220: return 'h00812283; // lw x5,8(sp)
         'h224: return 'h00c12283; // lw x5,12(sp)
         'h228: return 'h01012283; // lw x5,16(sp)
         'h22c: return 'h0021d073; // csrwi frm,3
         'h230: return 'h0010e2f3; // csrrsi x5,fflags,1
         'h234: return 'h003022f3; // csrr x5,fcsr
         'h238: return 'h100022f3; // csrr x5,sstatus
         'h23c: return 'h01813007; // fld f0,24(sp), bus error on high word
         'h240: return 'h02013027; // fsd f0,32(sp)
         'h244: return 'h02012283; // lw x5,32(sp)
         'h248: return 'h02412283; // lw x5,36(sp)
         'h24c: return 'h00413007; // fld f0,4(sp), misaligned
         default: return 'h00000013;
      endcase
   endfunction

   always @(posedge clock) begin
      bus_inst_rsp <= '0;
      bus_data_rsp <= '0;
      if (!reset && bus_inst_req.Cyc && bus_inst_req.Stb) begin
         bus_inst_rsp.Ack <= 1'b1;
         bus_inst_rsp.Data <= instruction(bus_inst_req.Adr);
      end
      if (!reset && bus_data_req.Cyc && bus_data_req.Stb) begin
         if (bus_data_req.Adr == 'h11c) bus_data_rsp.Err <= 1'b1;
         else begin
            bus_data_rsp.Ack <= 1'b1;
            bus_data_rsp.Data <= memory[bus_data_req.Adr[5:2]];
            if (bus_data_req.We) memory[bus_data_req.Adr[5:2]] <= bus_data_req.Data;
         end
      end
   end

   task automatic check_trap(input logic [31:0] cause, value);
      if (!rvfi[0].trap || !dut.trap.valid || dut.trap.cause != cause || dut.trap.value != value)
         $fatal(1, "incorrect FP trap at %h: cause=%h value=%h", rvfi[0].pc_rdata, dut.trap.cause, dut.trap.value);
      expected_traps++;
   endtask

   initial begin
      foreach (memory[i]) memory[i] = '0;
      memory[0] = 'h12345678;
      memory[1] = 'h3ff00000;
      repeat (2) @(negedge clock);
      reset = 1'b0;
      forever begin
         @(negedge clock);
         if (!rvfi_valid[0]) continue;
         if (rvfi[0].trap && !(rvfi[0].pc_rdata inside {'h204, 'h208, 'h23c, 'h24c}))
            $fatal(1, "unexpected trap at %h: %h", rvfi[0].pc_rdata, dut.trap.cause);
         case (rvfi[0].pc_rdata)
            'h200: if ((rvfi[0].rd_wdata & 'h28) != 'h28) $fatal(1, "misa lacks F or D");
            'h204: check_trap(2, 'h003022f3);
            'h208: check_trap(2, 'hf0000053);
            'h220, 'h244: if (rvfi[0].rd_wdata != 'h12345678) $fatal(1, "FP low word was corrupted");
            'h224, 'h228, 'h248: if (rvfi[0].rd_wdata != 'h3ff00000) $fatal(1, "FP data was corrupted");
            'h234: if (rvfi[0].rd_wdata != 'h61) $fatal(1, "inconsistent frm/fflags/fcsr");
            'h238: if ((rvfi[0].rd_wdata & 'h80006000) != 'h80006000) $fatal(1, "sstatus.FS/SD not dirty");
            'h23c: check_trap(5, 'h11c);
            'h24c: begin
               check_trap(4, 'h104);
               if (expected_traps != 4) $fatal(1, "missing expected FP traps");
               $display("riscv_fp_tb passed");
               $finish;
            end
            default: ;
         endcase
      end
   end
   initial #15000 $fatal(1, "FP integration test timed out");
endmodule
