module riscv_exu_rename #(
   parameter int PHYS_REGS = 48
) (
   input logic clock, reset, flush,
   input logic dispatch, commit,
   input logic [4:0] rd, rs1, rs2,
   input logic [4:0] commit_rd,
   input logic [$clog2(PHYS_REGS)-1:0] commit_pd, commit_old_pd,
   output logic alloc_valid,
   output logic [$clog2(PHYS_REGS)-1:0] pd, old_pd, ps1, ps2
);
   localparam int PTAG_BITS = $clog2(PHYS_REGS);
   typedef logic [PTAG_BITS-1:0] ptag_t;
   ptag_t map[32], cmap[32];
   logic [PHYS_REGS-1:0] free, cused;
   logic [PHYS_REGS-1:0] alloc_onehot;
   ptag_t alloc_tag;
   genvar i;

   // Free-list priority encoder and map lookup
   assign old_pd = map[rd];
   assign pd = rd != 0 ? alloc_tag : '0;
   assign ps1 = map[rs1];
   assign ps2 = map[rs2];
   assign alloc_valid = |alloc_onehot;
   assign alloc_onehot[0] = 1'b0;
   generate
   for (i = 1; i < PHYS_REGS; i = i + 1) begin : g_alloc_onehot
      if (i == PHYS_REGS - 1) begin : g_highest
         assign alloc_onehot[i] = free[i];
      end else begin : g_lower
         assign alloc_onehot[i] = free[i] & ~(|free[PHYS_REGS-1:i+1]);
      end
   end
   endgenerate
   always_comb begin
      alloc_tag = '0;
      for (int i = 1; i < PHYS_REGS; i++) begin
         alloc_tag |= ptag_t'(i) & {PTAG_BITS{alloc_onehot[i]}};
      end
   end

   // Speculative and committed map updates
   always_ff @(posedge clock) begin
      if (reset) begin
         for (int i = 0; i < PHYS_REGS; i++) begin
            free[i] <= i >= 32;
            cused[i] <= i < 32;
         end
         for (int i = 0; i < 32; i++) begin
            map[i] <= ptag_t'(i);
            cmap[i] <= ptag_t'(i);
         end
      end else begin
         if (commit) begin
            cmap[commit_rd] <= commit_pd;
            cused[commit_pd] <= 1'b1;
            cused[commit_old_pd] <= 1'b0;
            free[commit_old_pd] <= 1'b1;
         end
         if (dispatch && rd != 0) begin
            map[rd] <= alloc_tag;
            free[alloc_tag] <= 1'b0;
         end
         if (flush) begin
            for (int i = 0; i < 32; i++) map[i] <= cmap[i];
            free <= ~cused;
            if (commit) begin
               map[commit_rd] <= commit_pd;
               free[commit_pd] <= 1'b0;
               free[commit_old_pd] <= 1'b1;
            end
         end
      end
   end
endmodule
