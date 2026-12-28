// Sv32 page-table walker. Finds the leaf PTE for a virtual address so the TLBs
// can cache it and check permissions per access. Faults detected while walking:
//  - page fault: invalid PTE (V clear, or W without R), a misaligned 4 MiB leaf,
//    no leaf after two levels, or a pointer PTE with D, A, or U set;
//  - access fault: an error reading a PTE, or a PTE address above 4 GiB.
// A 34-bit leaf physical address is returned unchanged; the TLB faults on it.
module riscv_sv32_walk (
   input logic clock,
   input logic reset,

   input riscv_pkg::walk_req_t req,
   output logic req_ready,

   // Physical, little-endian PTE read. The response must follow acceptance by
   // at least one cycle.
   output logic pte_req_valid,
   input logic pte_req_ready,
   output logic [31:0] pte_addr,
   input logic pte_rsp_valid,
   input logic pte_rsp_error,
   input logic [31:0] pte,

   // Valid for one cycle; the requester always takes it.
   output riscv_pkg::walk_rsp_t rsp
);
   typedef enum logic [1:0] {IDLE, ISSUE, WAIT_PTE, RESULT} state_t;
   state_t state;
   logic [19:0] vpn;
   logic upper_level;
   logic leaf, invalid;

   // Handshakes and PTE classification
   assign req_ready = state == IDLE && !reset;
   assign pte_req_valid = state == ISSUE && !reset;
   assign leaf = pte[1] || pte[3]; // R or X
   assign invalid = !pte[0] || (!pte[1] && pte[2]); // !V or W without R

   // Walk sequencing and fault priority
   always_ff @(posedge clock) begin
      if (reset) begin
         state <= IDLE;
         vpn <= '0;
         pte_addr <= '0;
         upper_level <= 1'b0;
         rsp <= '0;
      end else begin
         rsp.valid <= 1'b0;
         case (state)
            IDLE: if (req.valid) begin
               vpn <= req.va[31:12];
               pte_addr <= {req.root_ppn[19:0], req.va[31:22], 2'b00};
               upper_level <= 1'b1;
               rsp <= '0;
               rsp.access_fault <= |req.root_ppn[21:20];
               state <= (|req.root_ppn[21:20]) ? RESULT : ISSUE;
            end
            ISSUE: if (pte_req_ready) state <= WAIT_PTE;
            WAIT_PTE: if (pte_rsp_valid) begin
               state <= RESULT;
               if (pte_rsp_error) rsp.access_fault <= 1'b1;
               else if (invalid) rsp.page_fault <= 1'b1;
               else if (leaf) begin
                  if (upper_level && pte[19:10] != 0) rsp.page_fault <= 1'b1;
                  rsp.pte <= pte;
                  rsp.megapage <= upper_level;
               end else if (!upper_level || pte[7:6] != 0 || pte[4]) rsp.page_fault <= 1'b1;
               else if (|pte[31:30]) rsp.access_fault <= 1'b1;
               else begin
                  upper_level <= 1'b0;
                  pte_addr <= {pte[29:10], vpn[9:0], 2'b00};
                  state <= ISSUE;
               end
            end
            RESULT: begin
               rsp.valid <= 1'b1;
               state <= IDLE;
            end
            default: state <= IDLE;
         endcase
      end
   end
endmodule