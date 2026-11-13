// Execute - Multiply decoder for the low instruction bits.
module dec_em (
    input  logic [8:0] i_instruction,

    output logic       o_mult_sel_1,
    output logic       o_mult_sel_2,
    output logic [4:0] o_ea_instruction
);
    assign o_mult_sel_1      = i_instruction[6];
    assign o_mult_sel_2      = i_instruction[5];
    assign o_ea_instruction = i_instruction[4:0];
endmodule
