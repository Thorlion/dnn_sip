// Signed fixed-point multiply in Execute - Multiply.
// DECIMAL_BIT fractional bits are discarded and the result wraps to DATA_W.
// 0 <= DECIMAL_BIT <= DATA_W-2 so fixed-point unity fits in a signed word.
module multiplier #(
    parameter int unsigned DATA_W = 16,
    parameter int unsigned DECIMAL_BIT = 8
)(
    input  logic                    i_mult_sel_1,
    input  logic                    i_mult_sel_2,
    input  logic signed [DATA_W-1:0] i_mli,
    input  logic signed [DATA_W-1:0] i_mlk,

    output logic signed [DATA_W-1:0] o_product
);
    localparam logic signed [DATA_W-1:0] FIXED_ONE = DATA_W'(1) << DECIMAL_BIT;

    logic signed [DATA_W-1:0]   w_mult_operand_1;
    logic signed [DATA_W-1:0]   w_mult_operand_2;
    logic signed [2*DATA_W-1:0] w_product;

    assign w_mult_operand_1 = i_mult_sel_1 ? i_mli : '0;
    assign w_mult_operand_2 = i_mult_sel_2 ? i_mlk : FIXED_ONE;
    assign w_product = w_mult_operand_1 * w_mult_operand_2;
    assign o_product = w_product[DECIMAL_BIT +: DATA_W];
endmodule
