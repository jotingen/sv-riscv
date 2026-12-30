module riscv_fp_arithmetic (
   input logic clock, reset, start,
   input riscv_pkg::fp_op_t op,
   input logic wide,
   input logic [2:0] rm, mode,
   input logic [63:0] a, b, c,
   input logic [31:0] int_value,
   output logic done,
   output logic [63:0] value,
   output logic [4:0] flags
);
   import riscv_pkg::*;

   logic [31:0] a_s, b_s, c_s, narrow_value, single_value;
   logic [63:0] widen_value, double_value, direct_value;
   logic [32:0] a_s_rec, narrowed;
   logic [64:0] a_d_rec, widened;
   logic [4:0] widen_flags, narrow_flags, single_flags, double_flags, direct_flags;
   logic direct, direct_done, single_done, double_done;

   function automatic logic [31:0] unbox(input logic [63:0] fp);
      return (&fp[63:32]) ? fp[31:0] : 32'h7fc00000;
   endfunction

   assign a_s = unbox(a);
   assign b_s = unbox(b);
   assign c_s = unbox(c);
   assign direct = op == FP_TO_FP || op == FP_MOVE_X || op == FP_MOVE_F;

   fNToRecFN #(8, 24) recode_s (.in(a_s), .out(a_s_rec));
   fNToRecFN #(11, 53) recode_d (.in(a), .out(a_d_rec));
   recFNToRecFN #(8, 24, 11, 53) widen_fp (
      .control(1'b1), .in(a_s_rec), .roundingMode(rm), .out(widened), .exceptionFlags(widen_flags)
   );
   recFNToRecFN #(11, 53, 8, 24) narrow_fp (
      .control(1'b1), .in(a_d_rec), .roundingMode(rm), .out(narrowed), .exceptionFlags(narrow_flags)
   );
   recFNToFN #(8, 24) narrow_out (.in(narrowed), .out(narrow_value));
   recFNToFN #(11, 53) widen_out (.in(widened), .out(widen_value));

   riscv_fp_lane #(.EXP(8), .SIG(24)) single_lane (
      .clock(clock), .reset(reset), .start(start && !wide && !direct), .op(op), .rm(rm), .mode(mode),
      .a(a_s), .b(b_s), .c(c_s), .int_value(int_value),
      .done(single_done), .value(single_value), .flags(single_flags)
   );
   riscv_fp_lane #(.EXP(11), .SIG(53)) double_lane (
      .clock(clock), .reset(reset), .start(start && wide && !direct), .op(op), .rm(rm), .mode(mode),
      .a(a), .b(b), .c(c), .int_value(int_value),
      .done(double_done), .value(double_value), .flags(double_flags)
   );

   always_ff @(posedge clock) begin
      direct_done <= !reset && start && direct;
      if (start && direct) begin
         direct_flags <= '0;
         case (op)
            FP_MOVE_X: direct_value <= {32'b0, a[31:0]};
            FP_MOVE_F: direct_value <= {32'hffffffff, int_value};
            default: begin
               direct_value <= wide ? widen_value : {32'hffffffff, narrow_value};
               direct_flags <= wide ? widen_flags : narrow_flags;
            end
         endcase
      end
   end

   assign done = direct ? direct_done : wide ? double_done : single_done;
   assign value = direct ? direct_value : wide ? double_value : {32'hffffffff, single_value};
   assign flags = direct ? direct_flags : wide ? double_flags : single_flags;
endmodule

module riscv_fp_lane #(
   parameter int EXP = 8, SIG = 24
) (
   input logic clock, reset, start,
   input riscv_pkg::fp_op_t op,
   input logic [2:0] rm, mode,
   input logic [EXP+SIG-1:0] a, b, c,
   input logic [31:0] int_value,
   output logic done,
   output logic [EXP+SIG-1:0] value,
   output logic [4:0] flags
);
   import riscv_pkg::*;
   localparam int WIDTH = EXP + SIG;
   localparam logic [WIDTH-1:0] QUIET_NAN = {1'b0, {EXP{1'b1}}, 1'b1, {(SIG-2){1'b0}}};
   localparam logic [WIDTH:0] REC_ONE = {1'b0, 1'b1, {EXP{1'b0}}, {(SIG-1){1'b0}}};

   typedef struct packed {
      logic [5:0] state;
      logic signed [EXP+1:0] exponent;
      logic [$clog2(SIG+1)-1:0] align_dist;
      logic [SIG+1:0] sig_c;
   } pre_t;

   typedef struct packed {
      logic invalid, nan, inf, zero, sign;
      logic signed [EXP+1:0] exponent;
      logic [SIG+2:0] significand;
   } raw_t;

   logic [WIDTH:0] rec_a, rec_b, rec_c, fma_b, fma_c, fma_rec, div_rec, int_rec;
   logic [WIDTH:0] a_q, b_q, c_q;
   logic [WIDTH-1:0] fma_value, div_value, from_int, quick_value, quick_q;
   logic [4:0] fma_flags, div_flags, from_int_flags, cmp_flags, quick_flags, quick_flags_q;
   logic [2:0] to_int_flags;
   logic [31:0] to_int;
   logic fused, divides, quick_done, div_done, less, equal, nan_a, nan_b, sign;
   logic [1:0] fma_op;
   logic [4:0] fma_stage;
   logic [SIG-1:0] mul_a, mul_b, mul_a_q, mul_b_q;
   logic [2*SIG-1:0] add_c, add_c_q, add_c_p, product_q;
   logic [2*SIG:0] sum_q;
   pre_t pre, pre_q, product_pre, sum_pre;
   raw_t raw_result, raw_q;

   fNToRecFN #(EXP, SIG) recode_a (.in(a), .out(rec_a));
   fNToRecFN #(EXP, SIG) recode_b (.in(b), .out(rec_b));
   fNToRecFN #(EXP, SIG) recode_c (.in(c), .out(rec_c));

   assign fused = op == FP_ADD || op == FP_SUB || op == FP_MUL || op == FP_FMA;
   assign divides = op == FP_DIV || op == FP_SQRT;
   assign fma_b = op == FP_ADD || op == FP_SUB ? REC_ONE : b_q;
   assign fma_c =
        op == FP_ADD || op == FP_SUB ? b_q
      : op == FP_MUL ? {a_q[WIDTH] ^ b_q[WIDTH], {WIDTH{1'b0}}}
      : c_q;
   assign fma_op = op == FP_FMA ? mode[1:0] : {1'b0, op == FP_SUB};

   mulAddRecFNToRaw_preMul #(EXP, SIG) pre_mul (
      .control(1'b1), .op(fma_op), .a(a_q), .b(fma_b), .c(fma_c), .roundingMode(rm),
      .mulAddA(mul_a), .mulAddB(mul_b), .mulAddC(add_c),
      .intermed_compactState(pre.state), .intermed_sExp(pre.exponent),
      .intermed_CDom_CAlignDist(pre.align_dist), .intermed_highAlignedSigC(pre.sig_c)
   );
   mulAddRecFNToRaw_postMul #(EXP, SIG) post_mul (
      .intermed_compactState(sum_pre.state), .intermed_sExp(sum_pre.exponent),
      .intermed_CDom_CAlignDist(sum_pre.align_dist), .intermed_highAlignedSigC(sum_pre.sig_c),
      .mulAddResult(sum_q), .roundingMode(rm), .invalidExc(raw_result.invalid),
      .out_isNaN(raw_result.nan), .out_isInf(raw_result.inf), .out_isZero(raw_result.zero),
      .out_sign(raw_result.sign), .out_sExp(raw_result.exponent), .out_sig(raw_result.significand)
   );
   roundRawFNToRecFN #(EXP, SIG, 0) round_fma (
      .control(1'b1), .invalidExc(raw_q.invalid), .infiniteExc(1'b0), .in_isNaN(raw_q.nan),
      .in_isInf(raw_q.inf), .in_isZero(raw_q.zero), .in_sign(raw_q.sign),
      .in_sExp(raw_q.exponent), .in_sig(raw_q.significand), .roundingMode(rm),
      .out(fma_rec), .exceptionFlags(fma_flags)
   );
   recFNToFN #(EXP, SIG) pack_fma (.in(fma_rec), .out(fma_value));

   divSqrtRecFN_small #(EXP, SIG) div_sqrt (
      .nReset(!reset), .clock(clock), .control(1'b1), .inReady(),
      .inValid(start && divides), .sqrtOp(op == FP_SQRT), .a(rec_a), .b(rec_b), .roundingMode(rm),
      .outValid(div_done), .sqrtOpOut(), .out(div_rec), .exceptionFlags(div_flags)
   );
   recFNToFN #(EXP, SIG) pack_div (.in(div_rec), .out(div_value));

   iNToRecFN #(32, EXP, SIG) conv_from_int (
      .control(1'b1), .signedIn(!mode[0]), .in(int_value), .roundingMode(rm),
      .out(int_rec), .exceptionFlags(from_int_flags)
   );
   recFNToFN #(EXP, SIG) pack_int (.in(int_rec), .out(from_int));
   recFNToIN #(EXP, SIG, 32) conv_to_int (
      .control(1'b1), .in(rec_a), .roundingMode(rm), .signedOut(!mode[0]),
      .out(to_int), .intExceptionFlags(to_int_flags)
   );
   compareRecFN #(EXP, SIG) compare (
      .a(rec_a), .b(rec_b), .signaling(op == FP_COMPARE && mode != 2),
      .lt(less), .eq(equal), .gt(), .unordered(), .exceptionFlags(cmp_flags)
   );

   function automatic logic [9:0] classify(input logic [WIDTH-1:0] x);
      logic [9:0] result;
      logic neg, exp_zero, exp_ones, frac_zero;
      neg = x[WIDTH-1];
      exp_zero = !(|x[WIDTH-2:SIG-1]);
      exp_ones = &x[WIDTH-2:SIG-1];
      frac_zero = !(|x[SIG-2:0]);
      result = '0;
      if (exp_ones && !frac_zero) result[x[SIG-2] ? 9 : 8] = 1'b1;
      else if (exp_ones) result[neg ? 0 : 7] = 1'b1;
      else if (exp_zero && frac_zero) result[neg ? 3 : 4] = 1'b1;
      else if (exp_zero) result[neg ? 2 : 5] = 1'b1;
      else result[neg ? 1 : 6] = 1'b1;
      return result;
   endfunction

   assign nan_a = (&a[WIDTH-2:SIG-1]) && (|a[SIG-2:0]);
   assign nan_b = (&b[WIDTH-2:SIG-1]) && (|b[SIG-2:0]);
   always_comb begin
      quick_value = '0;
      quick_flags = '0;
      sign = mode[1] ? a[WIDTH-1] ^ b[WIDTH-1] : b[WIDTH-1] ^ mode[0];
      case (op)
         FP_SIGN: quick_value = {sign, a[WIDTH-2:0]};
         FP_MINMAX: begin
            quick_flags = cmp_flags;
            if (nan_a && nan_b) quick_value = QUIET_NAN;
            else if (nan_a) quick_value = b;
            else if (nan_b) quick_value = a;
            else if (equal && a[WIDTH-1] != b[WIDTH-1])
               quick_value = a[WIDTH-1] != mode[0] ? a : b;
            else quick_value = less != mode[0] ? a : b;
         end
         FP_COMPARE: begin
            quick_flags = cmp_flags;
            quick_value[0] = (mode != 2 && less) || (mode != 1 && equal);
         end
         FP_CLASS: quick_value = WIDTH'(classify(a));
         FP_TO_INT: begin
            quick_value = WIDTH'(to_int);
            quick_flags = {|to_int_flags[2:1], 3'b000, to_int_flags[0]};
         end
         INT_TO_FP: begin
            quick_value = from_int;
            quick_flags = from_int_flags;
         end
         default: ;
      endcase
   end

   // Register the recode, alignment, multiply, carry propagation and
   // normalize stages separately before the final IEEE rounding.
   always_ff @(posedge clock) begin
      fma_stage <= reset ? '0 : {fma_stage[3:0], start && fused};
      quick_done <= !reset && start && !fused && !divides;
      if (start && fused) begin
         a_q <= rec_a;
         b_q <= rec_b;
         c_q <= rec_c;
      end
      if (fma_stage[0]) begin
         mul_a_q <= mul_a;
         mul_b_q <= mul_b;
         add_c_q <= add_c;
         pre_q <= pre;
      end
      if (fma_stage[1]) begin
         product_q <= mul_a_q * mul_b_q;
         add_c_p <= add_c_q;
         product_pre <= pre_q;
      end
      if (fma_stage[2]) begin
         sum_q <= {1'b0, product_q} + {1'b0, add_c_p};
         sum_pre <= product_pre;
      end
      if (fma_stage[3]) raw_q <= raw_result;
      if (start && !fused && !divides) begin
         quick_q <= quick_value;
         quick_flags_q <= quick_flags;
      end
   end

   assign done = fused ? fma_stage[4] : divides ? div_done : quick_done;
   assign value = fused ? fma_value : divides ? div_value : quick_q;
   assign flags = fused ? fma_flags : divides ? div_flags : quick_flags_q;
endmodule
