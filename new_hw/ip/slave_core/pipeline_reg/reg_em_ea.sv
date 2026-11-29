// Execute - Multiply to Execute - Accumulation pipeline registers.
// Each lane carries a multiply result (EOM) and its MLO operand (EOO).
// LI captures the wide EM bias sum for saturation in EA.
module reg_em_ea #(
    parameter int unsigned DATA_W = 16,
    parameter int unsigned LANES = 64,
    parameter int unsigned INSTR_W = 5,
    parameter int unsigned OSP_ADDR_W = 9,
    parameter int unsigned LI_W = DATA_W
)(
    input  logic                         i_clk,
    input  logic                         i_rst_n,
    input  logic                         i_instruction_valid,
    input  logic [INSTR_W-1:0]            i_instruction,
    input  logic [OSP_ADDR_W-1:0]         i_osp_addr,
    input  logic                         i_ob_wbuf_sel,
    output logic                         o_instruction_valid,
    output logic [INSTR_W-1:0]            o_instruction,
    output logic [OSP_ADDR_W-1:0]         o_osp_addr,
    output logic                         o_ob_wbuf_sel,
    input  logic signed [DATA_W-1:0]      i_product [0:LANES-1],
    input  logic signed [DATA_W-1:0]      i_mlo [0:LANES-1],
    input  logic signed [LI_W-1:0]        i_li,
    output logic signed [DATA_W-1:0]      o_eom [0:LANES-1],
    output logic signed [DATA_W-1:0]      o_eoo [0:LANES-1],
    output logic signed [LI_W-1:0]        o_li
);
    logic [INSTR_W-1:0] w_instruction;
    logic [OSP_ADDR_W-1:0] w_osp_addr;
    logic w_ob_wbuf_sel;

    assign w_instruction = i_instruction_valid ? i_instruction : '0;
    assign w_osp_addr = i_instruction_valid ? i_osp_addr : '0;
    assign w_ob_wbuf_sel = i_instruction_valid && i_ob_wbuf_sel;

    register #(.DATA_W(1), .DEFAULT_VALUE(1'b0)) u_ob_wbuf_sel (
        .i_clk(i_clk),
        .i_rst_n(i_rst_n),
        .i_en(1'b1),
        .i_data(w_ob_wbuf_sel),
        .o_data(o_ob_wbuf_sel)
    );

    register #(.DATA_W(INSTR_W), .DEFAULT_VALUE('0)) u_instruction (
        .i_clk(i_clk),
        .i_rst_n(i_rst_n),
        .i_en(1'b1),
        .i_data(w_instruction),
        .o_data(o_instruction)
    );

    register #(.DATA_W(OSP_ADDR_W), .DEFAULT_VALUE('0)) u_osp_addr (
        .i_clk(i_clk),
        .i_rst_n(i_rst_n),
        .i_en(1'b1),
        .i_data(w_osp_addr),
        .o_data(o_osp_addr)
    );

    register #(.DATA_W(1), .DEFAULT_VALUE(1'b0)) u_instruction_valid (
        .i_clk(i_clk),
        .i_rst_n(i_rst_n),
        .i_en(1'b1),
        .i_data(i_instruction_valid),
        .o_data(o_instruction_valid)
    );

    register #(.DATA_W(LI_W), .DEFAULT_VALUE('0)) u_li (
        .i_clk(i_clk),
        .i_rst_n(i_rst_n),
        .i_en(i_instruction_valid),
        .i_data(i_li),
        .o_data(o_li)
    );

    generate
        for (genvar w_lane = 0; w_lane < LANES; w_lane++) begin : g_lane
            register #(.DATA_W(DATA_W), .DEFAULT_VALUE('0)) u_eom (
                .i_clk(i_clk),
                .i_rst_n(i_rst_n),
                .i_en(i_instruction_valid),
                .i_data(i_product[w_lane]),
                .o_data(o_eom[w_lane])
            );

            register #(.DATA_W(DATA_W), .DEFAULT_VALUE('0)) u_eoo (
                .i_clk(i_clk),
                .i_rst_n(i_rst_n),
                .i_en(i_instruction_valid),
                .i_data(i_mlo[w_lane]),
                .o_data(o_eoo[w_lane])
            );
        end
    endgenerate
endmodule
