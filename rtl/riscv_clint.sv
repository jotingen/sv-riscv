// Core-local interruptor with the SiFive/OpenSBI register layout: msip at 0x0000,
// mtimecmp at 0x4000, and mtime at 0xBFF8. Single-cycle Wishbone slave decoding
// the low 16 address bits; unmapped addresses return Err.
module riscv_clint (
   input logic clock,
   input logic reset,
   input logic tick,
   input wishbone_pkg::bus_req_t bus_req,
   output wishbone_pkg::bus_rsp_t bus_rsp,
   output logic [63:0] mtime,
   output logic irq_software,
   output logic irq_timer
);
   localparam logic [15:0] MSIP = 16'h0000;
   localparam logic [15:0] MTIMECMP_LO = 16'h4000;
   localparam logic [15:0] MTIMECMP_HI = 16'h4004;
   localparam logic [15:0] MTIME_LO = 16'hBFF8;
   localparam logic [15:0] MTIME_HI = 16'hBFFC;

   logic msip;
   logic [63:0] mtimecmp;
   logic access;
   logic [15:0] offset;
   logic [31:0] read_data;
   logic mapped;

   // Register write helper
   // Byte-lane merge of a partial Wishbone write into an existing register word.
   function automatic logic [31:0] merge(
      input logic [31:0] old,
      input logic [31:0] value,
      input logic [3:0] sel
   );
      for (int i = 0; i < 4; i++) if (sel[i]) old[8*i+:8] = value[8*i+:8];
      return old;
   endfunction

   // Wishbone read decode
   assign access = bus_req.Cyc && bus_req.Stb;
   assign offset = {bus_req.Adr[15:2], 2'b00};
   always_comb begin
      mapped = 1'b1;
      case (offset)
         MSIP: read_data = {31'b0, msip};
         MTIMECMP_LO: read_data = mtimecmp[31:0];
         MTIMECMP_HI: read_data = mtimecmp[63:32];
         MTIME_LO: read_data = mtime[31:0];
         MTIME_HI: read_data = mtime[63:32];
         default: begin
            read_data = '0;
            mapped = 1'b0;
         end
      endcase
   end

   // Interrupts and timer state
   assign irq_software = msip;
   assign irq_timer = mtime >= mtimecmp;

   always_ff @(posedge clock) begin
      if (reset) begin
         msip <= 1'b0;
         // All-ones keeps the timer interrupt clear until software programs it.
         mtimecmp <= '1;
         mtime <= '0;
         bus_rsp <= '0;
      end else begin
         bus_rsp <= '0;
         if (tick) mtime <= mtime + 1'b1;
         // Every strobe is answered on the next cycle; a software mtime write
         // overrides the same-cycle tick.
         if (access) begin
            bus_rsp.Ack <= mapped;
            bus_rsp.Err <= !mapped;
            bus_rsp.Data <= read_data;
            if (bus_req.We && mapped) begin
               case (offset)
                  MSIP: if (bus_req.Sel[0]) msip <= bus_req.Data[0];
                  MTIMECMP_LO: mtimecmp[31:0] <= merge(mtimecmp[31:0], bus_req.Data, bus_req.Sel);
                  MTIMECMP_HI: mtimecmp[63:32] <= merge(mtimecmp[63:32], bus_req.Data, bus_req.Sel);
                  MTIME_LO: mtime[31:0] <= merge(mtime[31:0], bus_req.Data, bus_req.Sel);
                  MTIME_HI: mtime[63:32] <= merge(mtime[63:32], bus_req.Data, bus_req.Sel);
                  default: ;
               endcase
            end
         end
      end
   end
endmodule : riscv_clint
