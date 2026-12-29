// Shared 32-bit Wishbone request and response types.
package wishbone_pkg;
   // Master request
   typedef struct packed {
      logic        Cyc;
      logic        Stb;
      logic        We;
      logic [31:0] Adr;
      logic [3:0]  Sel;
      logic [31:0] Data;
      logic        Tga;
      logic        Tgd;
      logic [3:0]  Tgc;
   } bus_req_t;

   // Slave response
   typedef struct packed {
      logic        Stall;
      logic        Ack;
      logic        Err;
      logic        Rty;
      logic [31:0] Data;
      logic        Tga;
      logic        Tgd;
      logic [3:0]  Tgc;
   } bus_rsp_t;

   // 128-bit line request and response (L1 fills and writebacks). Word w of a
   // line is Data[w*32 +: 32]; Adr is the line's physical byte address.
   typedef struct packed {
      logic         Cyc;
      logic         Stb;
      logic         We;
      logic [31:0]  Adr;
      logic [3:0]   Sel;
      logic [127:0] Data;
      logic         Tga;
      logic         Tgd;
      logic [3:0]   Tgc;
   } dst_req_t;

   typedef struct packed {
      logic         Stall;
      logic         Ack;
      logic         Err;
      logic         Rty;
      logic [127:0] Data;
      logic         Tga;
      logic         Tgd;
      logic [3:0]   Tgc;
   } dst_rsp_t;
endpackage
