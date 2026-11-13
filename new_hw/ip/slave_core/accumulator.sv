// Signed fixed-point addition in Execute - Accumulation. The sum wraps to DATA_W.
module accumulator #(
    parameter int unsigned DATA_W = 16
)(
    input  logic [1:0]               i_acc_sel,
    input  logic signed [DATA_W-1:0] i_eom,
    input  logic signed [DATA_W-1:0] i_eoo,
    input  logic signed [DATA_W-1:0] i_eoa,
    input  logic signed [DATA_W-1:0] i_seoa,

    output logic signed [DATA_W-1:0] o_acc_result
);
    logic signed [DATA_W-1:0] w_acc_operand;

    always_comb begin
        case (i_acc_sel)
            2'b00: w_acc_operand = '0;
            2'b01: w_acc_operand = i_eoo;
            2'b10: w_acc_operand = i_eoa;
            2'b11: w_acc_operand = i_seoa;
            default: w_acc_operand = '0;
        endcase
    end

    assign o_acc_result = i_eom + w_acc_operand;
endmodule
