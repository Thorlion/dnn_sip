// Execute - Accumulation decoder. The store controls continue to NL.
// In MAX mode, ACC[1] selects EOA and ACC[0] selects EOO (delayed MLO).
module dec_ea (
    input  logic [4:0] i_instruction,

    output logic [1:0] o_acc_sel,
    output logic       o_max_or_mac,
    output logic       o_max_sel_1,
    output logic       o_max_sel_2,
    output logic [1:0] o_nl_instruction
);
    assign o_acc_sel        = i_instruction[4:3];
    assign o_max_or_mac     = i_instruction[2];
    assign o_max_sel_1      = i_instruction[4];
    assign o_max_sel_2      = i_instruction[3];
    assign o_nl_instruction = i_instruction[1:0];
endmodule
