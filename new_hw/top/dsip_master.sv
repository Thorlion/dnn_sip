import riscv_pkg::*;

// DSIP master with instruction ROM. DMA engines handle data transfers.
module dsip_master #(
    parameter IMEM_INIT_FILE = "led_blink.mem"
)(
    input  logic        i_clk,
    input  logic        i_rst_n,
    input  logic        i_slave_row_done,
    input  logic        i_slave_done,
    output logic [31:0] o_dma_csr_data,
    output logic [31:0] o_dma_csr_offset,
    output logic        o_wen_dma0,
    output logic        o_wen_dma1,

    // SCR outputs: the full forwarded rs1 value is valid during the EX strobe.
    output logic        o_slave_start,
    output logic [31:0] o_slave_pc,

    // Same-clock barriers. Inputs release the group; outputs report arrival.
    input  logic        i_vsync,
    input  logic        i_hsync,
    output logic        o_vsync,
    output logic        o_hsync
);
  

    // --- CPU Signals ---
    // The wrapper reset is active low; the imported CPU and memories use
    // active-high reset inputs.
    logic           w_rst;
    assign w_rst = ~i_rst_n;

    logic [ALEN-1:0] imem_addr;
    logic [31:0]     imem_data;
    logic            imem_en;
    
    // CPU Instance
    PipelinedCPU cpu_inst (
        .clk(i_clk),
        .rst(w_rst),
        .i_slave_row_done(i_slave_row_done),
        .i_slave_done(i_slave_done),
        .imem_addr(imem_addr),
        .imem_data(imem_data),
        .imem_en(imem_en),

        .o_dma_csr_offset(o_dma_csr_offset),
        .o_dma_csr_data(o_dma_csr_data),
        .o_wen_dma0(o_wen_dma0),
        .o_wen_dma1(o_wen_dma1),
        .o_slave_start(o_slave_start),
        .o_slave_pc(o_slave_pc),
        .o_program_done(),
        .i_vsync(i_vsync),
        .i_hsync(i_hsync),
        .o_vsync(o_vsync),
        .o_hsync(o_hsync)
    );

    // Instruction Memory
    InstructionMemory #(
        .MEM_INIT_FILE(IMEM_INIT_FILE)
    ) imem (
        .clk(i_clk),
        .rst(w_rst),
        .en(imem_en),
        .Address(imem_addr),
        .Instruction(imem_data)
    );
endmodule
