`timescale 1ns / 1ps
module riscv_sv32_tb;
   logic clock = 0, reset = 1;
   always #5 clock = ~clock;
   wishbone_pkg::bus_req_t bus_inst_req, bus_data_req;
   wishbone_pkg::bus_rsp_t bus_inst_rsp, bus_data_rsp;
   logic bus_inst_line_valid;
   logic [127:0] bus_inst_line_data;
   logic bus_inst_fault, bus_data_fault, unsupported_instruction;
   logic irq_software = 0, irq_timer = 0, irq_external = 0, irq_supervisor_external = 0;
   logic [63:0] mtime = '0;
   riscv_pkg::ras_error_t ras_error;
   logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid;
   riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi;
   logic [31:0] data_pte = 32'h1043;
   int loads = 0;
   bit entered_handler = 0;
   bit passed = 0;

   riscv_top #(.FETCH_LINES(1)) dut (.line_inst_req(), .line_inst_rsp('0), .line_data_req(), .line_data_rsp('0),
      .cache_flush_start(1'b0), .cache_flush_done(), .cache_clean_start(1'b0),
      .cache_clean_first('0), .cache_clean_last('0), .cache_clean_done(), .l1_events(), .*);

   // Translation test program
   function automatic logic [31:0] instruction(input logic [31:0] addr);
      case (addr)
         'h0200: return 'h800000b7; // lui x1,0x80000
         'h0204: return 'h00108093; // addi x1,x1,1
         'h0208: return 'h18009073; // csrw satp,x1
         'h020c: return 'h400000b7; // lui x1,0x40000
         'h0210: return 'h34109073; // csrw mepc,x1
         'h0214: return 'h04008093; // addi x1,x1,0x40
         'h0218: return 'h10509073; // csrw stvec,x1
         'h021c: return 'h000020b7; // lui x1,2
         'h0220: return 'h30209073; // delegate load page faults
         'h0224: return 'h000010b7; // lui x1,1
         'h0228: return 'h80008093; // addi x1,x1,-2048
         'h022c: return 'h30009073; // csrw mstatus,x1 (MPP=S)
         'h0230: return 'h30200073; // mret to 0x40000000
         'h3000: return 'h40001137; // lui x2,0x40001
         'h3004: return 'h00012183; // lw x3,0(x2) -> PA 0x4000
         'h3008: return 'h00002237; // lui x4,2
         'h300c: return 'h000012b7; // lui x5,1
         'h3010: return 'h44328293; // addi x5,x5,0x443
         'h3014: return 'h00522223; // sw x5,4(x4) through an identity megapage
         'h3018: return 'h12000073; // sfence.vma
         'h301c: return 'h00012203; // lw x4,0(x2) -> PA 0x5000
         'h3020: return 'h40002137; // lui x2,0x40002
         'h3024: return 'h00012283; // lw x5,0(x2) -> unmapped
         'h3040: return 'h400030b7; // supervisor trap handler: lui x1,0x40003
         'h3044: return 'h14109073; // csrw sepc,x1
         'h3048: return 'h10000093; // addi x1,x0,0x100
         'h304c: return 'h1000b073; // csrc sstatus,x1 (SPP=U)
         'h3050: return 'h10200073; // sret to user code
         'h6000: return 'h40004137; // lui x2,0x40004
         'h6004: return 'h00012183; // lw x3,0(x2) -> user data at PA 0x7000
         'h6008: return 'h40001137; // lui x2,0x40001
         'h600c: return 'h00012203; // lw x4,0(x2) -> forbidden supervisor page
         default: return 'h00000013;
      endcase
   endfunction

   // Physical memory responses and trap checks
   always_ff @(posedge clock) begin
      bus_inst_rsp <= '0;
      bus_data_rsp <= '0;
      bus_inst_line_valid <= 1'b0;
      if (!reset && bus_inst_req.Cyc && bus_inst_req.Stb) begin
         if (bus_inst_req.Adr >= 'h40000000) $fatal(1, "virtual fetch leaked onto bus");
         bus_inst_rsp.Ack <= 1'b1;
         bus_inst_rsp.Data <= instruction(bus_inst_req.Adr);
         if (bus_inst_req.Adr >= 'h3000) begin
            bus_inst_line_valid <= 1'b1;
            for (int w = 0; w < 4; w++)
               bus_inst_line_data[w*32+:32] <= instruction({bus_inst_req.Adr[31:4], 4'b0} + 32'(4*w));
         end
      end
      if (!reset && bus_data_req.Cyc && bus_data_req.Stb) begin
         bus_data_rsp.Ack <= 1'b1;
         if (bus_data_req.We) begin
            if (bus_data_req.Adr != 'h2004 || bus_data_req.Data != 'h1443)
               $fatal(1, "wrong PTE write");
            data_pte <= bus_data_req.Data;
         end else begin
            case (bus_data_req.Adr)
               'h1000: bus_data_rsp.Data <= 'hcf;  // PA 0 identity megapage
               'h1400: bus_data_rsp.Data <= 'h801; // next table at PA 0x2000
               'h2000: bus_data_rsp.Data <= 'hc4b; // executable page at PA 0x3000
               'h2004: bus_data_rsp.Data <= data_pte;
               'h2008: bus_data_rsp.Data <= 0;
               'h200c: bus_data_rsp.Data <= 'h185b; // user executable page
               'h2010: bus_data_rsp.Data <= 'h1c53; // user data page
               'h4000: bus_data_rsp.Data <= 32'h12345678;
               'h5000: bus_data_rsp.Data <= 32'h87654321;
               'h7000: bus_data_rsp.Data <= 32'habcdef01;
               default: $fatal(1, "unexpected data bus read at %h", bus_data_req.Adr);
            endcase
         end
      end
   end

   // Reset and watchdog
   initial begin
      repeat (2) @(negedge clock);
      reset = 0;
      repeat (1000) begin
         @(negedge clock);
         if (ras_error.valid || bus_inst_fault || bus_data_fault)
            $fatal(1, "unexpected hardware fault");
         if (rvfi_valid[0]) begin
            case (rvfi[0].pc_rdata)
               'h40000004: begin
                  if (rvfi[0].trap || rvfi[0].rd_wdata != 'h12345678)
                     $fatal(1, "initial translated load failed");
                  loads++;
               end
               'h4000001c: begin
                  if (rvfi[0].trap || rvfi[0].rd_wdata != 'h87654321)
                     $fatal(1, "SFENCE.VMA did not expose remapped page");
                  loads++;
               end
               'h40000040: begin
                  if (rvfi[0].mode != riscv_pkg::PRIV_S || dut.csr.scause != 13)
                     $fatal(1, "incorrect delegated load page fault");
                  if (!entered_handler) begin
                     if (loads != 2 || !dut.csr.mstatus.SPP
                        || dut.csr.sepc != 'h40000024 || dut.csr.stval != 'h40002000)
                        $fatal(1, "incorrect supervisor unmapped-page trap");
                     entered_handler = 1;
                  end else begin
                     if (loads != 3 || dut.csr.mstatus.SPP
                        || dut.csr.sepc != 'h4000300c || dut.csr.stval != 'h40001000)
                        $fatal(1, "incorrect user protection trap");
                     $display("riscv_sv32_tb passed");
                     passed = 1;
                     $finish;
                     break;
                  end
               end
               'h40003004: begin
                  if (rvfi[0].trap || rvfi[0].mode != riscv_pkg::PRIV_U
                     || rvfi[0].rd_wdata != 'habcdef01)
                     $fatal(1, "user translated load failed");
                  loads++;
               end
               'h40000024, 'h4000300c:
                  if (!rvfi[0].trap) $fatal(1, "expected trap at %h", rvfi[0].pc_rdata);
               default: if (rvfi[0].trap) $fatal(1, "unexpected trap at %h", rvfi[0].pc_rdata);
            endcase
         end
      end
      if (!passed) $fatal(1, "Sv32 integration test timed out");
   end
endmodule
