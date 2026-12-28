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
endpackage
