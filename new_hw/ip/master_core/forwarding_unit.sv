module ForwardingUnit (
    input  logic [4:0] id_ex_rs1,
    input  logic [4:0] id_ex_rs2,
    input  logic [4:0] ex_wb_rd,
    input  logic       ex_wb_reg_write,
    output logic       forward_a,
    output logic       forward_b
);
    logic w_can_forward;

    assign w_can_forward = ex_wb_reg_write && ex_wb_rd != 5'd0;
    assign forward_a = w_can_forward && ex_wb_rd == id_ex_rs1;
    assign forward_b = w_can_forward && ex_wb_rd == id_ex_rs2;
endmodule
