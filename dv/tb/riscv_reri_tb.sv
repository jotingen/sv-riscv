// Directed test for the RERI error bank: header registers, the error record writing
// rules across CE/UED/UEC (severity, priority, multiple occurrence, lost events,
// sticky class history), the info/supplemental decode registers, status write
// protection, sinv/srdp invalidation, per-class signaling, logging disable, and
// unimplemented register behavior.
`timescale 1ns / 1ps

module riscv_reri_tb;
   localparam logic [31:0] BASE = 32'h0300_0000;

   logic clock = 0;
   logic reset = 1;
   wishbone_pkg::bus_req_t bus_req;
   wishbone_pkg::bus_rsp_t bus_rsp;
   riscv_pkg::ras_error_t ras_error = '0;
   logic [63:0] mtime = '0;
   logic ras_signal_low, ras_signal_high, ras_signal_platform;

   riscv_reri #(
      .VENDOR_ID(32'h0000_1234),
      .IMP_ID(32'h0000_5678),
      .INST_ID(16'h0042)
   ) dut (.*);
   always #5 clock = ~clock;

   // Single-beat Wishbone access; the bank acknowledges every access next cycle.
   // Wishbone access helpers
   task automatic access(
      input logic write,
      input logic [31:0] addr,
      input logic [31:0] data,
      input logic [3:0] sel,
      output logic [31:0] rdata
   );
      @(negedge clock);
      bus_req = '0;
      bus_req.Cyc = 1;
      bus_req.Stb = 1;
      bus_req.We = write;
      bus_req.Adr = BASE + addr;
      bus_req.Data = data;
      bus_req.Sel = sel;
      @(negedge clock);
      bus_req = '0;
      if (!bus_rsp.Ack || bus_rsp.Err || bus_rsp.Rty)
         $fatal(1, "response addr=%h ack=%b err=%b", addr, bus_rsp.Ack, bus_rsp.Err);
      rdata = bus_rsp.Data;
   endtask

   task automatic write(input logic [31:0] addr, input logic [31:0] data, input logic [3:0] sel = 4'hf);
      logic [31:0] unused;
      access(1, addr, data, sel, unused);
   endtask

   task automatic expect_read(input logic [31:0] addr, input logic [31:0] expected);
      logic [31:0] value;
      access(0, addr, 0, 4'hf, value);
      if (value !== expected) $fatal(1, "read %h = %h, expected %h", addr, value, expected);
   endtask

   // Presents one error event for a single cycle. The decode fields are derived
   // from pc so each logged record is distinguishable: insn = ~pc, seq = pc >> 2,
   // unit = 2, site = pc[7:0], detail = pc[15:0] ^ 16'h5a5a.
   // Error injection and record checking
   task automatic report(
      input logic [1:0] sev,
      input logic c,
      input logic [1:0] pri,
      input logic [7:0] ec,
      input logic [2:0] tt,
      input logic [3:0] ait,
      input logic [31:0] addr,
      input logic [31:0] pc,
      input logic lost = 0
   );
      @(negedge clock);
      ras_error = '0;
      ras_error.valid = 1;
      ras_error.lost = lost;
      ras_error.sev = sev;
      ras_error.c = c;
      ras_error.pri = pri;
      ras_error.ec = ec;
      ras_error.tt = tt;
      ras_error.ait = ait;
      ras_error.addr = addr;
      ras_error.pc = pc;
      ras_error.insn = ~pc;
      ras_error.seq = pc >> 2;
      ras_error.unit = 8'd2;
      ras_error.site = pc[7:0];
      ras_error.detail = pc[15:0] ^ 16'h5a5a;
      @(negedge clock);
      ras_error = '0;
   endtask

   // Checks addr_info_0, info_0, and suppl_info_0 against an event from report().
   task automatic expect_record(input logic [31:0] addr, input logic [31:0] pc);
      expect_read('h050, addr);
      expect_read('h054, 0);
      expect_read('h058, pc);
      expect_read('h05c, {pc[15:0] ^ 16'h5a5a, pc[7:0], 8'd2});
      expect_read('h060, ~pc);
      expect_read('h064, pc >> 2);
   endtask

   task automatic expect_signals(input logic low, input logic high, input logic platform);
      if ({ras_signal_low, ras_signal_high, ras_signal_platform} !== {low, high, platform})
         $fatal(1, "signals low=%b high=%b platform=%b", ras_signal_low, ras_signal_high,
                ras_signal_platform);
   endtask

   // Directed error-bank sequence
   initial begin
      bus_req = '0;
      repeat (2) @(negedge clock);
      reset = 0;

      // Bank header: IDs, n_err_recs = 1 with inst_id, version 1, and valid_summary
      // with sv set and no valid record. control_0 resets with logging enabled and
      // signaling disabled.
      expect_read('h000, 32'h0000_1234);
      expect_read('h004, 32'h0000_5678);
      expect_read('h008, 32'h0001_0042);
      expect_read('h00c, 32'h0100_0000);
      expect_read('h010, 32'h0000_0001);
      expect_read('h014, 0);
      expect_read('h040, 32'h0000_0001);
      expect_read('h048, 0);
      expect_signals(0, 0, 0);

      // First error: a containable UEC (bus Err on a load) with its full decode.
      // status_0 = ec 22, rdip, tsv, siv, ait SPA, iv, tt read, c, pri 1, uec, v.
      mtime = 64'h0000_0001_0000_0005;
      report(riscv_pkg::RAS_UEC, 1, 1, riscv_pkg::RAS_EC_PROTOCOL_IO, riscv_pkg::RAS_TT_READ,
             riscv_pkg::RAS_AIT_SPA, 32'h8000_0010, 32'h0000_0200);
      mtime = '0;
      expect_read('h048, 32'h1683_1c99);
      expect_read('h04c, 0);
      expect_record(32'h8000_0010, 32'h0000_0200);
      expect_read('h068, 32'h0000_0005);
      expect_read('h06c, 32'h0000_0001);
      expect_read('h010, 32'h0000_0003);
      expect_signals(0, 0, 0);

      // Each class has its own signal selection; a UEC record uses uecs.
      write('h040, 32'h0000_00e5);
      expect_read('h040, 32'h0000_00e5);
      expect_signals(0, 0, 1);
      write('h040, 32'h0000_0041);
      expect_signals(1, 0, 0);
      write('h040, 32'h0000_0081);
      expect_signals(0, 1, 0);

      // Software cannot write status_0 while the record is valid.
      write('h048, 0);
      expect_read('h048, 32'h1683_1c99);

      // A second UEC of equal priority sets mo and clears rdip without overwriting.
      report(riscv_pkg::RAS_UEC, 1, 1, riscv_pkg::RAS_EC_BUS_RETRY, riscv_pkg::RAS_TT_WRITE,
             riscv_pkg::RAS_AIT_SPA, 32'h8000_0020, 32'h0000_0300);
      expect_read('h048, 32'h1603_1cd9);
      expect_record(32'h8000_0010, 32'h0000_0200);

      // sinv is ignored while rdip is clear; srdp sets rdip and reads as zero.
      write('h044, 32'h0001_0000);
      expect_read('h048, 32'h1603_1cd9);
      write('h044, 32'h0002_0000);
      expect_read('h048, 32'h1683_1cd9);
      expect_read('h044, 0);

      // An equal-severity UEC with higher priority overwrites the record (mo stays
      // set, rdip clears).
      mtime = 64'd33;
      report(riscv_pkg::RAS_UEC, 1, 2, riscv_pkg::RAS_EC_PROTOCOL_TIMEOUT,
             riscv_pkg::RAS_TT_WRITE, riscv_pkg::RAS_AIT_SPA, 32'h8000_0030, 32'h0000_0340);
      expect_read('h048, 32'h1803_1de9);
      expect_record(32'h8000_0030, 32'h0000_0340);
      expect_read('h068, 33);

      // A less severe CE only adds sticky history: ce sets, nothing is overwritten.
      report(riscv_pkg::RAS_CE, 0, 3, riscv_pkg::RAS_EC_BUS_RETRY, riscv_pkg::RAS_TT_READ,
             riscv_pkg::RAS_AIT_SPA, 32'h8000_0038, 32'h0000_0380);
      expect_read('h048, 32'h1803_1deb);
      expect_record(32'h8000_0030, 32'h0000_0340);

      // srdp and sinv together set rdip and invalidate in one access.
      write('h044, 32'h0003_0000);
      expect_read('h048, 32'h1883_1dea);
      expect_read('h010, 32'h0000_0001);
      expect_signals(0, 0, 0);

      // A CE into an invalid record overwrites it, clears the old class history,
      // and uses the ces selection (c only applies to UECs).
      write('h040, 32'h0000_0085);
      mtime = 64'd77;
      report(riscv_pkg::RAS_CE, 1, 0, riscv_pkg::RAS_EC_BUS_RETRY, riscv_pkg::RAS_TT_READ,
             riscv_pkg::RAS_AIT_SPA, 32'h8000_0040, 32'h0000_0400);
      expect_read('h048, 32'h8083_1c03);
      expect_record(32'h8000_0040, 32'h0000_0400);
      expect_read('h068, 77);
      expect_read('h06c, 0);
      expect_signals(1, 0, 0);

      // A more severe UED overwrites, keeps ce history, and selects ueds (off).
      report(riscv_pkg::RAS_UED, 1, 1, riscv_pkg::RAS_EC_INTERNAL, riscv_pkg::RAS_TT_WRITE,
             riscv_pkg::RAS_AIT_SPA, 32'h8000_0050, 32'h0000_0500);
      expect_read('h048, 32'h1103_1d17);
      expect_record(32'h8000_0050, 32'h0000_0500);
      expect_signals(0, 0, 0);

      // A UEC with a dropped same-cycle event overwrites, and lost sets mo.
      report(riscv_pkg::RAS_UEC, 0, 3, riscv_pkg::RAS_EC_INTERNAL, riscv_pkg::RAS_TT_UNSPECIFIED,
             riscv_pkg::RAS_AIT_EXPECTED_PC, 32'h0000_0204, 32'h0000_0600, 1);
      expect_read('h048, 32'h1103_487f);
      expect_record(32'h0000_0204, 32'h0000_0600);
      expect_signals(0, 1, 0);

      // While invalid, status_0 is writable through its WARL mask, which lets
      // software inject a record to test its RAS handler.
      write('h044, 32'h0003_0000);
      write('h048, 32'hffff_ffff);
      expect_read('h048, 32'hff83_ffff);
      expect_signals(0, 1, 0);
      write('h044, 32'h0001_0000);
      write('h048, 0);
      expect_read('h048, 0);

      // The other record registers are writable and honor byte lanes.
      write('h050, 32'h1122_3344);
      write('h050, 32'h0000_aa00, 4'b0010);
      expect_read('h050, 32'h1122_aa44);
      write('h058, 32'hcafe_f00d);
      expect_read('h058, 32'hcafe_f00d);
      write('h05c, 32'h1357_9bdf);
      expect_read('h05c, 32'h1357_9bdf);
      write('h064, 32'h2468_ace0);
      expect_read('h064, 32'h2468_ace0);
      write('h06c, 32'h0000_0009);
      expect_read('h06c, 32'h0000_0009);

      // With else clear, errors are neither logged nor signaled.
      write('h040, 32'h0000_0080);
      report(riscv_pkg::RAS_UEC, 1, 1, riscv_pkg::RAS_EC_PROTOCOL_IO, riscv_pkg::RAS_TT_READ,
             riscv_pkg::RAS_AIT_SPA, 32'h8000_0100, 32'h0000_0700);
      expect_read('h048, 0);
      expect_read('h050, 32'h1122_aa44);
      expect_signals(0, 0, 0);

      // Unimplemented and read-only registers read as zero or their fixed value and
      // ignore writes; nothing in the page returns an error.
      write('h018, 32'hffff_ffff);
      expect_read('h018, 0);
      write('h008, 32'hffff_ffff);
      expect_read('h008, 32'h0001_0042);
      write('h070, 32'hffff_ffff);
      expect_read('h070, 0);
      expect_read('h080, 0);
      expect_read('hffc, 0);

      $display("riscv_reri_tb passed");
      $finish;
   end

   initial begin
      #30000 $fatal(1, "RERI test timeout");
   end
endmodule