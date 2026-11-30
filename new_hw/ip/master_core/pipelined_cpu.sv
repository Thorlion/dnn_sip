import riscv_pkg::*;

// Four-stage DSIP master: IF, ID, EX, WB. DMA engines move tensor data.
module PipelinedCPU (
    input  logic            clk,
    input  logic            rst,
    input  logic            i_slave_row_done,
    input  logic            i_slave_done,
    output logic [ALEN-1:0] imem_addr,
    input  logic [31:0]     imem_data,
    output logic            imem_en,
    output logic [XLEN-1:0] o_dma_csr_offset,
    output logic [XLEN-1:0] o_dma_csr_data,
    output logic            o_wen_dma0,
    output logic            o_wen_dma1,
    output logic            o_slave_start,
    output logic [XLEN-1:0] o_slave_pc,
    output logic            o_program_done,
    input  logic            i_vsync,
    input  logic            i_hsync,
    output logic            o_vsync,
    output logic            o_hsync
);
    localparam IF_ID_WIDTH = XLEN + 32;
    localparam ID_EX_WIDTH = (4 * XLEN) + 18 + 15;
    localparam EX_WB_WIDTH = XLEN + 5 + 1;
    localparam logic [31:0] EBREAK = 32'h00100073;

    logic [XLEN-1:0] if_pc, if_instruction, if_id_pc;
    logic [31:0] if_id_instruction;
    logic [XLEN-1:0] id_read_data1, id_read_data2, id_imm_out;
    logic [4:0] id_rs1, id_rs2, id_rd;
    logic [2:0] id_funct3;
    alu_op_t id_alu_control;
    logic [1:0] id_op_a_sel, id_op_b_sel;
    logic id_reg_write, id_branch, id_jump, id_jalr;
    logic w_id_wen_dma0, w_id_wen_dma1, w_id_slave_start;
    logic w_id_wait_row, w_id_wait_done, w_id_vsync, w_id_hsync;

    logic [XLEN-1:0] id_ex_pc, id_ex_read_data1, id_ex_read_data2, id_ex_imm;
    logic [4:0] id_ex_rs1, id_ex_rs2, id_ex_rd;
    logic [2:0] id_ex_funct3;
    alu_op_t id_ex_alu_control;
    logic [1:0] id_ex_op_a_sel, id_ex_op_b_sel;
    logic id_ex_reg_write, id_ex_branch, id_ex_jalr;
    logic r_id_ex_wen_dma0, r_id_ex_wen_dma1, r_id_ex_slave_start, r_id_ex_program_done;

    logic [XLEN-1:0] ex_alu_result, ex_branch_target, jump_target_id, jalr_masked_pc;
    logic branch_taken, branch_taken_ex;
    logic [XLEN-1:0] wb_write_data;
    logic [4:0] ex_wb_rd;
    logic ex_wb_reg_write;
    logic forward_a, forward_b;
    logic stall_if, stall_id, flush_ex, flush_id;
    logic w_hazard_stall_if, w_hazard_stall_id, w_hazard_flush_ex;
    logic r_row_done_pending, w_row_done_available, w_consume_row_done;
    logic w_wait_row_stall, w_wait_done_stall, w_wait_stall;

    assign branch_taken_ex = branch_taken | id_ex_jalr;
    assign jump_target_id = if_id_pc + id_imm_out;
    assign jalr_masked_pc = {ex_branch_target[XLEN-1:1], 1'b0};

    // Waits stay in ID while the older instructions drain. Flush EX to
    // prevent a wait from repeating a DMA_CONFIG, SCR, or completion strobe.
    assign w_row_done_available = (r_row_done_pending || i_slave_row_done) && !o_slave_start;
    assign w_wait_row_stall = w_id_wait_row && !w_row_done_available && !branch_taken_ex && !rst;
    assign w_wait_done_stall = w_id_wait_done && (!i_slave_done || o_slave_start) &&
                               !branch_taken_ex && !rst;
    assign w_consume_row_done = w_id_wait_row && w_row_done_available &&
                                !w_hazard_stall_id && !branch_taken_ex && !rst;
    assign o_vsync = w_id_vsync && !branch_taken_ex && !rst;
    assign o_hsync = w_id_hsync && !branch_taken_ex && !rst;
    assign w_wait_stall = w_wait_row_stall || w_wait_done_stall ||
                          (o_vsync && !i_vsync) || (o_hsync && !i_hsync);
    assign stall_if = w_hazard_stall_if || w_wait_stall;
    assign stall_id = w_hazard_stall_id || w_wait_stall;
    assign flush_ex = w_hazard_flush_ex || w_wait_stall;

    always_ff @(posedge clk) begin
        if (rst || o_slave_start)
            r_row_done_pending <= 1'b0;
        else if (w_consume_row_done)
            r_row_done_pending <= r_row_done_pending && i_slave_row_done;
        else if (i_slave_row_done)
            r_row_done_pending <= 1'b1;
    end

    IF_Stage if_stage_inst (
        .clk(clk),
        .rst(rst),
        .stall(stall_if),
        .branch_taken(branch_taken),
        .jalr_taken(id_ex_jalr),
        .jal_taken(id_jump),
        .branch_target(ex_branch_target),
        .jalr_target(jalr_masked_pc),
        .jal_target(jump_target_id),
        .instruction_in(imem_data),
        .pc_out(if_pc),
        .pc_plus_4(),
        .instruction_out(if_instruction)
    );

    assign imem_addr = if_pc;
    assign imem_en = !stall_id;

    PipelineRegister #(IF_ID_WIDTH) if_id_reg (
        .clk(clk),
        .rst(rst),
        .en(!stall_id),
        .clear(flush_id),
        .in({if_pc, if_instruction}),
        .out({if_id_pc, if_id_instruction})
    );

    ID_Stage id_stage_inst (
        .clk(clk),
        .rst(rst),
        .instruction(if_id_instruction),
        .pc(if_id_pc),
        .reg_write_wb(ex_wb_reg_write),
        .write_data_wb(wb_write_data),
        .rd_wb(ex_wb_rd),
        .read_data1(id_read_data1),
        .read_data2(id_read_data2),
        .imm_out(id_imm_out),
        .rs1(id_rs1),
        .rs2(id_rs2),
        .rd(id_rd),
        .opcode(),
        .funct3(id_funct3),
        .funct7(),
        .reg_write(id_reg_write),
        .alu_control(id_alu_control),
        .op_a_sel(id_op_a_sel),
        .op_b_sel(id_op_b_sel),
        .branch(id_branch),
        .jump(id_jump),
        .jalr(id_jalr),
        .o_wen_dma0(w_id_wen_dma0),
        .o_wen_dma1(w_id_wen_dma1),
        .o_slave_start(w_id_slave_start),
        .o_wait_row(w_id_wait_row),
        .o_wait_done(w_id_wait_done),
        .o_vsync(w_id_vsync),
        .o_hsync(w_id_hsync)
    );

    HazardUnit hazard_unit_inst (
        .id_rs1(id_rs1),
        .id_rs2(id_rs2),
        .id_branch(id_branch),
        .id_ex_rd(id_ex_rd),
        .branch_taken_ex(branch_taken_ex),
        .jump_id_stage(id_jump),
        .stall_if(w_hazard_stall_if),
        .stall_id(w_hazard_stall_id),
        .flush_ex(w_hazard_flush_ex),
        .flush_id(flush_id)
    );

    PipelineRegister #(ID_EX_WIDTH) id_ex_reg (
        .clk(clk),
        .rst(rst),
        .en(1'b1),
        .clear(flush_ex),
        .in({
            if_id_pc, id_read_data1, id_read_data2, id_imm_out,
            id_rs1, id_rs2, id_rd, id_funct3,
            id_reg_write, id_alu_control, id_op_a_sel, id_op_b_sel,
            id_branch, id_jalr, w_id_wen_dma0, w_id_wen_dma1,
            w_id_slave_start, (if_id_instruction == EBREAK)
        }),
        .out({
            id_ex_pc, id_ex_read_data1, id_ex_read_data2, id_ex_imm,
            id_ex_rs1, id_ex_rs2, id_ex_rd, id_ex_funct3,
            id_ex_reg_write, id_ex_alu_control, id_ex_op_a_sel, id_ex_op_b_sel,
            id_ex_branch, id_ex_jalr, r_id_ex_wen_dma0, r_id_ex_wen_dma1,
            r_id_ex_slave_start, r_id_ex_program_done
        })
    );

    ForwardingUnit forwarding_unit_inst (
        .id_ex_rs1(id_ex_rs1),
        .id_ex_rs2(id_ex_rs2),
        .ex_wb_rd(ex_wb_rd),
        .ex_wb_reg_write(ex_wb_reg_write),
        .forward_a(forward_a),
        .forward_b(forward_b)
    );

    EX_Stage ex_stage_inst (
        .pc(id_ex_pc),
        .imm(id_ex_imm),
        .rs1_data(id_ex_read_data1),
        .rs2_data(id_ex_read_data2),
        .forward_a(forward_a),
        .forward_b(forward_b),
        .wb_write_data(wb_write_data),
        .alu_control(id_ex_alu_control),
        .op_a_sel(id_ex_op_a_sel),
        .op_b_sel(id_ex_op_b_sel),
        .branch_en(id_ex_branch),
        .jalr(id_ex_jalr),
        .funct3(id_ex_funct3),
        .alu_result(ex_alu_result),
        .branch_taken(branch_taken),
        .branch_target(ex_branch_target),
        .o_dma_csr_data(o_dma_csr_data),
        .o_slave_pc(o_slave_pc)
    );

    assign o_dma_csr_offset = id_ex_imm;
    assign o_wen_dma0 = r_id_ex_wen_dma0 && !rst;
    assign o_wen_dma1 = r_id_ex_wen_dma1 && !rst;
    assign o_slave_start = r_id_ex_slave_start && !rst;
    assign o_program_done = r_id_ex_program_done && !rst;

    // The ALU produces the architectural result, including PC+4 for links.
    // The registered result drives both the register file and EX forwarding.
    PipelineRegister #(EX_WB_WIDTH) ex_wb_reg (
        .clk(clk),
        .rst(rst),
        .en(1'b1),
        .clear(1'b0),
        .in({ex_alu_result, id_ex_rd, id_ex_reg_write}),
        .out({wb_write_data, ex_wb_rd, ex_wb_reg_write})
    );
endmodule
