// RISC-V RERI v1.0 (RAS Error-record Register Interface) error bank with a single
// error record. A single-cycle Wishbone slave decoding a 4 KiB page; every access
// is acknowledged, and unimplemented registers read as zero and ignore writes.
//
//   0x000 vendor_n_imp_id   0x040 control_0   0x058 info_0
//   0x008 bank_info         0x048 status_0    0x060 suppl_info_0
//   0x010 valid_summary     0x050 addr_info_0 0x068 timestamp_0 (mtime)
//
// Each 64-bit register is accessed as two little-endian 32-bit words. The record
// identifies the exact detection point of the logged error:
//   addr_info_0  address of the failing access, or the value named by status.ait
//   info_0       [31:0] instruction PC, [39:32] unit, [47:40] site, [63:48] detail
//   suppl_info_0 [31:0] instruction bits, [63:32] retirement order (rvfi order)
// Corrected (CE), uncorrected deferred (UED), and uncorrected critical (UEC)
// errors are logged with the specification's record-writing rules (severity,
// then priority) and signaled on the RAS output that control_0 selects for the
// most severe class recorded, while the record stays valid.
module riscv_reri #(
   parameter logic [31:0] VENDOR_ID = '0,
   parameter logic [31:0] IMP_ID = '0,
   parameter logic [15:0] INST_ID = '0
) (
   input logic clock,
   input logic reset,
   input wishbone_pkg::bus_req_t bus_req,
   output wishbone_pkg::bus_rsp_t bus_rsp,
   input riscv_pkg::ras_error_t ras_error,
   input logic [63:0] mtime,
   output logic ras_signal_low,
   output logic ras_signal_high,
   output logic ras_signal_platform
);
   localparam logic [11:0] VENDOR = 12'h000;
   localparam logic [11:0] IMP = 12'h004;
   localparam logic [11:0] BANK_INFO_LO = 12'h008;
   localparam logic [11:0] BANK_INFO_HI = 12'h00C;
   localparam logic [11:0] VALID_SUMMARY = 12'h010;
   localparam logic [11:0] CONTROL_LO = 12'h040;
   localparam logic [11:0] CONTROL_HI = 12'h044;
   localparam logic [11:0] STATUS_LO = 12'h048;
   localparam logic [11:0] ADDR_INFO_LO = 12'h050;
   localparam logic [11:0] INFO_LO = 12'h058;
   localparam logic [11:0] INFO_HI = 12'h05C;
   localparam logic [11:0] SUPPL_LO = 12'h060;
   localparam logic [11:0] SUPPL_HI = 12'h064;
   localparam logic [11:0] TIMESTAMP_LO = 12'h068;
   localparam logic [11:0] TIMESTAMP_HI = 12'h06C;

   // status_0 low word fields.
   localparam int V = 0;
   localparam int CE = 1;
   localparam int UED = 2;
   localparam int UEC = 3;
   localparam int MO = 6;
   localparam int C = 7;
   localparam int RDIP = 23;
   // Implemented status bits: v, ce, ued, uec, pri, mo, c, tt, iv, ait, siv, tsv,
   // rdip, ec. scrub, ceco, and cec are hardwired to zero.
   localparam logic [31:0] STATUS_MASK = 32'hFF83_FFFF;

   logic else_en;
   logic [1:0] ces, ueds, uecs, signal_sel;
   logic [31:0] status, addr_info, new_status;
   logic [63:0] info, suppl_info, timestamp;
   logic access, write, log_error, overwrite;
   logic [1:0] old_sev;
   logic [11:0] offset;
   logic [31:0] read_data;

   // Register write helper
   function automatic logic [31:0] merge(
      input logic [31:0] old,
      input logic [31:0] value,
      input logic [3:0] sel
   );
      for (int i = 0; i < 4; i++) if (sel[i]) old[8*i+:8] = value[8*i+:8];
      return old;
   endfunction

   // Register read decode
   assign access = bus_req.Cyc && bus_req.Stb;
   assign write = access && bus_req.We;
   assign offset = {bus_req.Adr[11:2], 2'b00};
   always_comb begin
      case (offset)
         VENDOR: read_data = VENDOR_ID;
         IMP: read_data = IMP_ID;
         // n_err_recs = 1, layout = 0 (one 64-byte record per page slot).
         BANK_INFO_LO: read_data = {10'b0, 6'd1, INST_ID};
         BANK_INFO_HI: read_data = {8'h01, 24'b0};  // version 1
         // valid_summary: sv = 1 (bitmap valid), bit 1 mirrors status_0.v.
         VALID_SUMMARY: read_data = {30'b0, status[V], 1'b1};
         CONTROL_LO: read_data = {24'b0, uecs, ueds, ces, 1'b0, else_en};
         STATUS_LO: read_data = status;
         ADDR_INFO_LO: read_data = addr_info;
         INFO_LO: read_data = info[31:0];
         INFO_HI: read_data = info[63:32];
         SUPPL_LO: read_data = suppl_info[31:0];
         SUPPL_HI: read_data = suppl_info[63:32];
         TIMESTAMP_LO: read_data = timestamp[31:0];
         TIMESTAMP_HI: read_data = timestamp[63:32];
         default: read_data = '0;
      endcase
   end

   // Error record selection
   assign log_error = ras_error.valid && ras_error.sev != 0 && else_en;
   assign old_sev =
        status[UEC]
      ? riscv_pkg::RAS_UEC
      : status[UED] ? riscv_pkg::RAS_UED
      : status[CE] ? riscv_pkg::RAS_CE : 2'd0;
   always_comb begin
      // Record-writing rules: a valid record is overwritten by a more severe error,
      // or by one of equal severity and higher priority. Equal severity, a dropped
      // same-cycle event (lost), or a suppressed overwrite of an equal error sets
      // mo; a more severe overwrite clears it. The class bits are sticky history.
      new_status = status;
      if (status[V]) begin
         new_status[RDIP] = 1'b0;
         if (ras_error.sev > old_sev) begin
            overwrite = 1'b1;
            new_status[MO] = 1'b0;
         end else if (ras_error.sev == old_sev) begin
            overwrite = ras_error.pri > status[5:4];
            new_status[MO] = 1'b1;
         end else begin
            overwrite = 1'b0;
         end
      end else begin
         overwrite = 1'b1;
         new_status[RDIP] = 1'b1;
         new_status[MO] = 1'b0;
         new_status[CE] = 1'b0;
         new_status[UED] = 1'b0;
         new_status[UEC] = 1'b0;
      end
      new_status[ras_error.sev] = 1'b1;  // CE, UED, or UEC bit
      if (ras_error.lost) new_status[MO] = 1'b1;
      if (overwrite) begin
         new_status[5:4] = ras_error.pri;
         new_status[C] = ras_error.sev == riscv_pkg::RAS_UEC && ras_error.c;
         new_status[10:8] = ras_error.tt;
         new_status[11] = 1'b1;  // iv: info_0 holds pc/unit/site/detail
         new_status[15:12] = ras_error.ait;
         new_status[16] = 1'b1;  // siv: suppl_info_0 holds insn/order
         new_status[17] = 1'b1;  // tsv: timestamp_0 holds mtime
         new_status[31:24] = ras_error.ec;
         new_status[V] = 1'b1;
      end
      new_status &= STATUS_MASK;

   end

   // RAS signaling
   // The most severe recorded class selects the signal.
   assign signal_sel = status[UEC] ? uecs : status[UED] ? ueds : status[CE] ? ces : 2'd0;
   assign ras_signal_low = status[V] && signal_sel == 2'd1;
   assign ras_signal_high = status[V] && signal_sel == 2'd2;
   assign ras_signal_platform = status[V] && signal_sel == 2'd3;

   // Register state and write priority
   always_ff @(posedge clock) begin
      if (reset) begin
         else_en <= 1'b1;
         ces <= 2'd0;
         ueds <= 2'd0;
         uecs <= 2'd0;
         status <= '0;
         addr_info <= '0;
         info <= '0;
         suppl_info <= '0;
         timestamp <= '0;
         bus_rsp <= '0;
      end else begin
         bus_rsp <= '0;
         if (access) begin
            bus_rsp.Ack <= 1'b1;
            bus_rsp.Data <= read_data;
         end

         if (write) begin
            case (offset)
               CONTROL_LO: begin
                  if (bus_req.Sel[0]) begin
                     else_en <= bus_req.Data[0];
                     ces <= bus_req.Data[3:2];
                     ueds <= bus_req.Data[5:4];
                     uecs <= bus_req.Data[7:6];
                  end
               end
               // sinv (bit 48) and srdp (bit 49) are write-only actions that read
               // as zero. srdp is applied first, so writing both sets rdip and
               // then invalidates. A same-cycle hardware log takes priority.
               CONTROL_HI: begin
                  if (bus_req.Sel[2] && !log_error) begin
                     if (bus_req.Data[17]) status[RDIP] <= 1'b1;
                     if (bus_req.Data[16] && (status[RDIP] || bus_req.Data[17]))
                        status[V] <= 1'b0;
                  end
               end
               STATUS_LO: begin
                  if (!status[V] && !log_error)
                     status <= merge(status, bus_req.Data, bus_req.Sel) & STATUS_MASK;
               end
               ADDR_INFO_LO: addr_info <= merge(addr_info, bus_req.Data, bus_req.Sel);
               INFO_LO: info[31:0] <= merge(info[31:0], bus_req.Data, bus_req.Sel);
               INFO_HI: info[63:32] <= merge(info[63:32], bus_req.Data, bus_req.Sel);
               SUPPL_LO: suppl_info[31:0] <= merge(suppl_info[31:0], bus_req.Data, bus_req.Sel);
               SUPPL_HI: suppl_info[63:32] <= merge(suppl_info[63:32], bus_req.Data, bus_req.Sel);
               TIMESTAMP_LO: timestamp[31:0] <= merge(timestamp[31:0], bus_req.Data, bus_req.Sel);
               TIMESTAMP_HI: timestamp[63:32] <= merge(timestamp[63:32], bus_req.Data, bus_req.Sel);
               default: ;
            endcase
         end

         // Hardware logging overrides same-cycle software writes to the record.
         if (log_error) begin
            status <= new_status;
            if (overwrite) begin
               addr_info <= ras_error.addr;
               info <= {ras_error.detail, ras_error.site, ras_error.unit, ras_error.pc};
               suppl_info <= {ras_error.seq, ras_error.insn};
               timestamp <= mtime;
            end
         end
      end
   end
endmodule : riscv_reri