// Convolution MAC and pairwise MAX for signed fixed-point operands.
// All operands/results are signed fixed point with DECIMAL_BIT fractional bits.
// Defaults match the existing MAC: 16-bit data, 8 fractional bits.
// Parameter range: DATA_W >= 2, 0 <= DECIMAL_BIT <= DATA_W-2 (unity must fit).
//
// Multiplier input 1: i_mult_sel_1 = 0: zero, 1: MLI.
// Multiplier input 2: i_mult_sel_2 = 0: fixed-point unity, 1: MLK.
// Accumulator input: i_acc_sel = 00: zero, 01: MLO, 10: EOA, 11: SEOA.
// i_dalu_op = 0 selects MAC, 1 selects MAX.
// MAX input 1: i_max_sel_1 = 00 selects the signed minimum, nonzero selects EOA.
// MAX input 2: i_max_sel_2 = 00 selects the signed minimum, nonzero selects MLO.
//
// Product scaling discards fractional low bits and overflowing high bits.
// The addition wraps to DATA_W bits, matching the existing MAC arithmetic.
// This is combinational; EOA/SEOA registers and their enables are external.
module dalu #(
    parameter int unsigned DATA_W = 16,
    parameter int unsigned DECIMAL_BIT = 8
)(
    input  logic                         i_mult_sel_1,
    input  logic                         i_mult_sel_2,
    input  logic [1:0]                   i_acc_sel,
    input  logic                         i_dalu_op,
    input  logic                         i_max_sel_1,
    input  logic                         i_max_sel_2,

    input  logic signed [DATA_W-1:0]     i_mli_out,
    input  logic signed [DATA_W-1:0]     i_mlk_out,
    input  logic signed [DATA_W-1:0]     i_mlo_out,
    input  logic signed [DATA_W-1:0]     i_eoa_out,
    input  logic signed [DATA_W-1:0]     i_seoa, // unused in this design?

    output logic signed [DATA_W-1:0]     o_dalu_result
);
    // Encode real-number 1.0 in the same format as the kernel operand.
    localparam logic signed [DATA_W-1:0] FIXED_ONE = 1 << DECIMAL_BIT;
    localparam logic signed [DATA_W-1:0] MIN_VALUE = {1'b1, {(DATA_W-1){1'b0}}};

    logic signed [DATA_W-1:0] w_mult_operand_1;
    logic signed [DATA_W-1:0] w_mult_operand_2;
    logic signed [DATA_W-1:0] w_acc_operand;
    logic signed [2*DATA_W-1:0] w_product;
    logic signed [DATA_W-1:0] w_scaled_product;
    logic signed [DATA_W-1:0] w_acc_result;
    logic signed [DATA_W-1:0] w_max_operand_1;
    logic signed [DATA_W-1:0] w_max_operand_2;
    logic signed [DATA_W-1:0] w_max_result;

    assign w_mult_operand_1 = i_mult_sel_1 ? i_mli_out : '0;
    assign w_mult_operand_2 = i_mult_sel_2 ? i_mlk_out : FIXED_ONE;

    always_comb begin
        case (i_acc_sel)
            2'b00: w_acc_operand = '0;
            2'b01: w_acc_operand = i_mlo_out;
            2'b10: w_acc_operand = i_eoa_out;
            2'b11: w_acc_operand = i_seoa;
            default: w_acc_operand = '0;
        endcase
    end

    assign w_max_operand_1 = i_max_sel_1 ? i_eoa_out : MIN_VALUE;
    assign w_max_operand_2 = i_max_sel_2 ? i_mlo_out : MIN_VALUE;

    assign w_product = w_mult_operand_1 * w_mult_operand_2;
    assign w_scaled_product = w_product[DECIMAL_BIT +: DATA_W];
    assign w_acc_result = w_scaled_product + w_acc_operand;
    assign w_max_result = (w_max_operand_1 > w_max_operand_2) ? w_max_operand_1 : w_max_operand_2;
    assign o_dalu_result = i_dalu_op ? w_max_result : w_acc_result;
endmodule
