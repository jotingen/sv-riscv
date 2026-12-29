// Simple dual-port RAM with a registered read, written to infer FPGA block RAM.
// Read-during-write to the same address returns don't-care data; the caches
// never use a read issued in the same cycle as a write to that address.
module riscv_cache_ram #(
   parameter int DEPTH = 512,
   parameter int WIDTH = 128,
   parameter bit BYTE_EN = 1'b0
) (
   input logic clock,
   input logic [$clog2(DEPTH)-1:0] raddr,
   output logic [WIDTH-1:0] rdata,
   input logic we,
   input logic [$clog2(DEPTH)-1:0] waddr,
   input logic [WIDTH-1:0] wdata,
   input logic [(BYTE_EN ? WIDTH/8 : 1)-1:0] be
);
   genvar i;
   generate
      if (BYTE_EN) begin : g_be
         // One RAM per byte lane; Quartus does not infer byte enables from a
         // packed-array loop.
         for (i = 0; i < WIDTH / 8; i = i + 1) begin : g_lane
            (* ramstyle = "M10K, no_rw_check" *) logic [7:0] mem [0:DEPTH-1];
            always_ff @(posedge clock) begin
               if (we && be[i]) mem[waddr] <= wdata[i*8+:8];
               rdata[i*8+:8] <= mem[raddr];
            end
         end
      end else begin : g_word
         (* ramstyle = "M10K, no_rw_check" *) logic [WIDTH-1:0] mem [0:DEPTH-1];
         always_ff @(posedge clock) begin
            if (we) mem[waddr] <= wdata;
            rdata <= mem[raddr];
         end
      end
   endgenerate
endmodule
