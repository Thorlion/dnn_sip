// Signed pairwise maximum in Execute - Accumulation.
module max #(
    parameter int unsigned DATA_W = 16
)(
    input  logic                    i_max_sel_1,
    input  logic                    i_max_sel_2,
    input  logic signed [DATA_W-1:0] i_eoa,
    input  logic signed [DATA_W-1:0] i_mlo,

    output logic signed [DATA_W-1:0] o_max_result
);
    localparam logic signed [DATA_W-1:0] MIN_VALUE = {1'b1, {(DATA_W-1){1'b0}}};

    logic signed [DATA_W-1:0] w_max_operand_1;
    logic signed [DATA_W-1:0] w_max_operand_2;

    assign w_max_operand_1 = i_max_sel_1 ? i_eoa : MIN_VALUE;
    assign w_max_operand_2 = i_max_sel_2 ? i_mlo : MIN_VALUE;
    assign o_max_result = (w_max_operand_1 > w_max_operand_2) ? w_max_operand_1 : w_max_operand_2;
endmodule
