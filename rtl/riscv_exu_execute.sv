// Execute stage. ALU lane u drives ALU unit u. The ordered lane drives the
// control unit or starts the LSU or mul/div instance chosen by lsu_sel/md_sel.
// Each unit instance reports on its own result port; the EXU tags those
// results with the ROB entry and physical destination it recorded at start.
module riscv_exu_execute #(
   parameter int BUS_TIMEOUT = 1024,
   parameter int ALU_UNITS = 1,
   parameter int LSU_UNITS = 1,
   parameter int MD_UNITS = 1,
   parameter int CTL_UNIT = 1, LSU_UNIT = 2, MD_UNIT = 3
) (
   input logic clock, reset, flush,
   input logic [ALU_UNITS-1:0] alu_valid,
   input riscv_pkg::idu_t alu_idu[ALU_UNITS],
   input logic [31:0] alu_rs1[ALU_UNITS], alu_rs2[ALU_UNITS],
   input logic ordered_valid,
   input riscv_pkg::idu_t ordered_idu,
   input logic [31:0] ordered_rs1, ordered_rs2,
   input logic [1:0] ordered_unit,
   input logic serial_ctl,
   input logic [(LSU_UNITS > 1 ? $clog2(LSU_UNITS) : 1)-1:0] lsu_sel,
   input logic [(MD_UNITS > 1 ? $clog2(MD_UNITS) : 1)-1:0] md_sel,
   input riscv_pkg::csr_t csr,
   input logic [1:0] priv,
   input logic irq_supervisor_external,
   input logic reservation_clear, tlb_flush,
   input riscv_pkg::mmu_ctx_t lsu_mmu,
   input wishbone_pkg::bus_rsp_t bus_rsp,
   output wishbone_pkg::bus_req_t bus_req,
   output logic bus_fault,
   output riscv_pkg::walk_req_t lsu_walk_req,
   input logic lsu_walk_ready,
   input riscv_pkg::walk_rsp_t lsu_walk_rsp,
   // ALU results, one port per ALU unit.
   output logic [ALU_UNITS-1:0] alu_vld,
   output logic [31:0] alu_data[ALU_UNITS],
   output riscv_pkg::rvfi_t alu_rvfi[ALU_UNITS],
   // Control result.
   output logic ctl_vld,
   output logic [31:0] ctl_data,
   output riscv_pkg::rvfi_t ctl_rvfi,
   output logic ctl_special, ctl_flush, ctl_mret, ctl_sret, ctl_sfence, ctl_csr_write_en,
   output logic [11:0] ctl_csr_write_addr,
   output logic [31:0] ctl_csr_write_data,
   output logic [31:0] ctl_flush_addr,
   output logic [63:0] ctl_flush_seq,
   output riscv_pkg::trap_t ctl_trap,
   output riscv_pkg::ras_error_t ctl_ras,
   // RVFI launch record of the operation started on the ordered lane.
   output riscv_pkg::rvfi_t launch_rvfi,
   // LSU instances.
   output logic [LSU_UNITS-1:0] lsu_start, lsu_done, lsu_busy, lsu_rvfi_valid,
   output logic [31:0] lsu_data[LSU_UNITS],
   output riscv_pkg::rvfi_t lsu_rvfi[LSU_UNITS],
   output riscv_pkg::trap_t lsu_trap[LSU_UNITS],
   output riscv_pkg::ras_error_t lsu_ras[LSU_UNITS],
   output riscv_pkg::ras_error_t lsu_bus_ras,
   // Mul/div instances.
   output logic [MD_UNITS-1:0] md_start, md_done, md_busy,
   output logic [31:0] md_result[MD_UNITS]
);
   localparam int LSU_SEL_BITS = LSU_UNITS > 1 ? $clog2(LSU_UNITS) : 1;
   logic ordered_go;
   logic ctl_done, ctl_rvfi_valid, ctl_write_en;
   logic [4:0] ctl_write;
   // The data bus and page-table walker belong to the LSU started last; the EXU
   // starts one memory operation at a time.
   logic [LSU_SEL_BITS-1:0] lsu_owner;
   wishbone_pkg::bus_req_t lsu_bus_req[LSU_UNITS];
   riscv_pkg::walk_req_t lsu_unit_walk_req[LSU_UNITS];
   riscv_pkg::ras_error_t lsu_unit_bus_ras[LSU_UNITS];
   logic [LSU_UNITS-1:0] lsu_bus_fault;

   assign ordered_go = ordered_valid && !flush;
   assign ctl_vld = ordered_go && int'(ordered_unit) == CTL_UNIT;
   assign ctl_special =
        serial_ctl
      | ctl_flush
      | ctl_trap.valid
      | ctl_mret
      | ctl_sret
      | ctl_sfence
      | ctl_csr_write_en;

   always_comb begin
      // The LSU replaces this launch record on completion; mul/div adds rd_wdata.
      launch_rvfi = '0;
      launch_rvfi.order = ordered_idu.seq;
      launch_rvfi.insn = ordered_idu.data;
      launch_rvfi.rs1_addr = ordered_idu.rs1;
      launch_rvfi.rs2_addr = ordered_idu.rs2;
      launch_rvfi.rs1_rdata = ordered_rs1;
      launch_rvfi.rs2_rdata = ordered_rs2;
      launch_rvfi.rd_addr = ordered_idu.rd;
      launch_rvfi.pc_rdata = ordered_idu.addr;
      launch_rvfi.pc_wdata = ordered_idu.addr_next;
   end

   genvar u;
   generate
      for (u = 0; u < ALU_UNITS; u = u + 1) begin : g_alu
         logic done, rvfi_valid, write_en;
         logic [4:0] write;
         assign alu_vld[u] = alu_valid[u] && !flush;
         riscv_exu_alu alu (
            .clock(clock),
            .reset(reset),
            .vld(alu_vld[u]),
            .idu(alu_idu[u]),
            .rs1_data(alu_rs1[u]),
            .rs2_data(alu_rs2[u]),
            .register_write_en(write_en),
            .register_write(write),
            .register_write_data(alu_data[u]),
            .done(done),
            .rvfi_valid(rvfi_valid),
            .rvfi(alu_rvfi[u])
         );
         // Results use the renamed destination, not the architectural write port.
         logic unused;
         assign unused = done ^ rvfi_valid ^ write_en ^ (|write);
      end

      for (u = 0; u < LSU_UNITS; u = u + 1) begin : g_lsu
         logic write_en;
         logic [4:0] write;
         wishbone_pkg::bus_rsp_t unit_bus_rsp;
         riscv_pkg::walk_rsp_t unit_walk_rsp;
         logic owner;
         assign owner = int'(lsu_owner) == u;
         assign lsu_start[u] =
              ordered_go
            & (int'(ordered_unit) == LSU_UNIT)
            & (int'(lsu_sel) == u);
         assign unit_bus_rsp = owner ? bus_rsp : '0;
         assign unit_walk_rsp = owner ? lsu_walk_rsp : '0;
         riscv_exu_lsu #(
            .BUS_TIMEOUT(BUS_TIMEOUT)
         ) lsu (
            .clock(clock),
            .reset(reset),
            .bus_rsp(unit_bus_rsp),
            .bus_req(lsu_bus_req[u]),
            .bus_fault(lsu_bus_fault[u]),
            .mmu(lsu_mmu),
            .tlb_flush(tlb_flush),
            .walk_req(lsu_unit_walk_req[u]),
            .walk_ready(lsu_walk_ready && owner),
            .walk_rsp(unit_walk_rsp),
            .idu_vld(lsu_start[u]),
            .idu(ordered_idu),
            .rs1_data(ordered_rs1),
            .rs2_data(ordered_rs2),
            .reservation_clear(reservation_clear),
            .register_write_en(write_en),
            .register_write(write),
            .register_write_data(lsu_data[u]),
            .busy(lsu_busy[u]),
            .done(lsu_done[u]),
            .rvfi_valid(lsu_rvfi_valid[u]),
            .rvfi(lsu_rvfi[u]),
            .trap(lsu_trap[u]),
            .ras_error(lsu_ras[u]),
            .bus_ras_error(lsu_unit_bus_ras[u])
         );
         logic unused;
         assign unused = write_en ^ (|write);
      end

      for (u = 0; u < MD_UNITS; u = u + 1) begin : g_md
         assign md_start[u] =
              ordered_go
            & (int'(ordered_unit) == MD_UNIT)
            & (int'(md_sel) == u);
         riscv_exu_muldiv muldiv (
            .clock(clock),
            .reset(reset),
            .start(md_start[u]),
            .op(ordered_idu.op),
            .rs1_data(ordered_rs1),
            .rs2_data(ordered_rs2),
            .busy(md_busy[u]),
            .done(md_done[u]),
            .result(md_result[u])
         );
      end
   endgenerate

   always_ff @(posedge clock) begin
      if (reset) begin
         lsu_owner <= '0;
      end else if (|lsu_start) begin
         lsu_owner <= lsu_sel;
      end
   end

   always_comb begin
      bus_req = lsu_bus_req[0];
      lsu_walk_req = lsu_unit_walk_req[0];
      for (int i = 1; i < LSU_UNITS; i++) begin
         if (int'(lsu_owner) == i) begin
            bus_req = lsu_bus_req[i];
            lsu_walk_req = lsu_unit_walk_req[i];
         end
      end
      bus_fault = |lsu_bus_fault;
      lsu_bus_ras = lsu_unit_bus_ras[0];
      for (int i = 1; i < LSU_UNITS; i++) begin
         lsu_bus_ras = riscv_pkg::ras_merge(lsu_bus_ras, lsu_unit_bus_ras[i]);
      end
   end

   riscv_exu_ctl ctl (
      .clock(clock),
      .reset(reset),
      .csr(csr),
      .priv(priv),
      .seip_external(irq_supervisor_external),
      .vld(ctl_vld),
      .idu(ordered_idu),
      .rs1_data(ordered_rs1),
      .rs2_data(ordered_rs2),
      .register_write_en(ctl_write_en),
      .register_write(ctl_write),
      .register_write_data(ctl_data),
      .done(ctl_done),
      .flush(ctl_flush),
      .flush_addr(ctl_flush_addr),
      .flush_seq(ctl_flush_seq),
      .rvfi_valid(ctl_rvfi_valid),
      .rvfi(ctl_rvfi),
      .trap(ctl_trap),
      .ras_error(ctl_ras),
      .mret(ctl_mret),
      .sret(ctl_sret),
      .sfence(ctl_sfence),
      .csr_write_en(ctl_csr_write_en),
      .csr_write_addr(ctl_csr_write_addr),
      .csr_write_data(ctl_csr_write_data)
   );

   logic unused;
   assign unused = ctl_done ^ ctl_rvfi_valid ^ ctl_write_en ^ (|ctl_write);
endmodule
