// Top-level core connecting the pipeline, register file, and Wishbone ports.
import wishbone_pkg::*;
import riscv_pkg::*;

module riscv_top (
    input logic clock,
    input logic reset,
    input wishbone_pkg::bus_rsp_t bus_inst_rsp,
    output wishbone_pkg::bus_req_t bus_inst_req,
    input wishbone_pkg::bus_rsp_t bus_data_rsp,
    output wishbone_pkg::bus_req_t bus_data_req,
    output logic bus_inst_fault,
    output logic bus_data_fault,

    output logic [riscv_pkg::REGISTER_PORTS-1:0] rvfi_valid,
    output riscv_pkg::rvfi_t [riscv_pkg::REGISTER_PORTS-1:0] rvfi
);

   riscv_pkg::csr_t                                       csr;

   logic            [riscv_pkg::REGISTER_PORTS-1:0]       register_lock_en;
   logic            [riscv_pkg::REGISTER_PORTS-1:0][ 4:0] register_lock;

   logic            [riscv_pkg::REGISTER_PORTS-1:0]       register_write_en;
   logic            [riscv_pkg::REGISTER_PORTS-1:0][ 4:0] register_write;
   logic            [riscv_pkg::REGISTER_PORTS-1:0][31:0] register_write_data;

   logic            [                         31:0][31:0] register;
   logic            [                         31:0]       register_locked;

   logic                                                  ifu_vld;
   riscv_pkg::ifu_t                                       ifu;

   logic                                                  idu_vld;
   riscv_pkg::idu_t                                       idu;

   logic                                                  hold;

   logic                                                  flush;
   logic            [                         31:0]       flush_addr;
   logic            [                         63:0]       flush_seq;

   riscv_csr riscv_csr (
       .clock(clock),
       .reset(reset),

       .csr(csr)
   );

   riscv_reg riscv_reg (
       .clock              (clock),
       .reset              (reset),
       .register_lock_en   (register_lock_en[riscv_pkg::REGISTER_PORTS-1:0]),
       .register_lock      (register_lock[riscv_pkg::REGISTER_PORTS-1:0]),
       .register_write_en  (register_write_en[riscv_pkg::REGISTER_PORTS-1:0]),
       .register_write     (register_write[riscv_pkg::REGISTER_PORTS-1:0]),
       .register_write_data(register_write_data[riscv_pkg::REGISTER_PORTS-1:0]),
       .register           (register[31:0]),
       .register_locked    (register_locked[31:0])
   );

   riscv_ifu riscv_ifu (
       .clock   (clock),
       .reset   (reset),
       .bus_rsp(bus_inst_rsp),
       .bus_req(bus_inst_req),
       .bus_fault(bus_inst_fault),
       .hold(hold),
       .flush (flush),
       .flush_addr ( flush_addr[31:0]),
       .ifu_vld (ifu_vld),
       .ifu(ifu)
   );

   riscv_idu riscv_idu (
       .clock   (clock),
       .reset   (reset),
       .hold(hold),
       .flush (flush),
       .flush_seq(flush_seq[63:0]),
       .ifu_vld (ifu_vld),
       .ifu(ifu),
       .idu_vld (idu_vld),
       .idu(idu)
   );

   riscv_exu riscv_exu (
       .clock(clock),
       .reset(reset),

       .bus_rsp(bus_data_rsp),
       .bus_req(bus_data_req),
       .bus_fault(bus_data_fault),

       .csr(csr),

       .idu_vld(idu_vld),
       .idu(idu),

       .register_lock_en(register_lock_en[riscv_pkg::REGISTER_PORTS-1:0]),
       .register_lock   (register_lock[riscv_pkg::REGISTER_PORTS-1:0]),

       .register(register[31:0]),
       .register_locked(register_locked),

       .register_write_en  (register_write_en[riscv_pkg::REGISTER_PORTS-1:0]),
       .register_write     (register_write[riscv_pkg::REGISTER_PORTS-1:0]),
       .register_write_data(register_write_data[riscv_pkg::REGISTER_PORTS-1:0]),

       .hold(hold),

       .flush(flush),
       .flush_addr(flush_addr[31:0]),
       .flush_seq(flush_seq[63:0]),

       .rvfi_valid(rvfi_valid[riscv_pkg::REGISTER_PORTS-1:0]),
       .rvfi      (rvfi[riscv_pkg::REGISTER_PORTS-1:0])
   );

endmodule : riscv_top
