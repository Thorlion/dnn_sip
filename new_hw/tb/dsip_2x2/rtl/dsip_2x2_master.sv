// The shared CPU sees the same instruction encodings as a single DSIP.
// Chain programs use VSYNC/HSYNC as local DMA waits and store 1 to the
// completion register after both DMAs drain.
module dsip_2x2_master #(
    parameter IMEM_FILE = ""
) (
    input  logic        i_clk,
    input  logic        i_rst_n,
    input  logic [1:0]  i_imem_bank,
    input  logic        i_row_done,
    input  logic        i_slave_done,
    input  logic        i_dma0_busy,
    input  logic        i_dma1_busy,
    output logic        o_wen_dma0,
    output logic        o_wen_dma1,
    output logic [31:0] o_csr_offset,
    output logic [31:0] o_csr_data,
    output logic        o_slave_start,
    output logic [31:0] o_slave_pc,
    output logic        o_layer_done
);
    logic [31:0] w_imem_addr, w_instruction;
    logic [31:0] w_dmem_addr, w_dmem_data;
    logic w_dmem_we;
    logic [31:0] r_rom [0:3*8192-1];

    initial $readmemh(IMEM_FILE, r_rom);

    assign w_instruction = (w_imem_addr[31:15] == 0 && i_imem_bank < 3)
                         ? r_rom[{i_imem_bank, w_imem_addr[14:2]}] : 32'h00000013;

    always_ff @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n)
            o_layer_done <= 1'b0;
        else if (w_dmem_we && w_dmem_addr == 0 && w_dmem_data[0])
            o_layer_done <= 1'b1;
    end

    PipelinedCPU u_cpu (
        .clk(i_clk),
        .rst(!i_rst_n),
        .i_slave_row_done(i_row_done),
        .i_slave_done(i_slave_done),
        .imem_addr(w_imem_addr),
        .imem_data(w_instruction),
        .imem_en(),
        .dmem_addr(w_dmem_addr),
        .dmem_rdata(32'b0),
        .dmem_wdata(w_dmem_data),
        .dmem_we(w_dmem_we),
        .dmem_be(),
        .dmem_funct3(),
        .o_dma_csr_offset(o_csr_offset),
        .o_dma_csr_data(o_csr_data),
        .o_wen_dma0(o_wen_dma0),
        .o_wen_dma1(o_wen_dma1),
        .o_slave_start(o_slave_start),
        .o_slave_pc(o_slave_pc),
        .i_vsync(!i_dma0_busy),
        .i_hsync(!i_dma1_busy),
        .o_vsync(),
        .o_hsync()
    );
endmodule
