import riscv_pkg::*;

/**
 * @brief Execute Stage (EX)
 * @details Performs ALU operations and resolves branches.
 *          Responsibilities:
 *          - ALU operand MUXing (Forwarding logic + Source selection)
 *          - ALU calculation
 *          - Branch target calculation (PC + Immediate)
 *          - Branch resolution (Comparator)
 * 
 * @param pc                 Program Counter
 * @param imm                Immediate value
 * @param rs1_data           Data from Register File (rs1)
 * @param rs2_data           Data from Register File (rs2)
 * @param forward_a          Forward rs1 from EX/WB when asserted
 * @param forward_b          Forward rs2 from EX/WB when asserted
 * @param wb_write_data      Forwarded write data from WB stage
 * @param alu_control        ALU Operation Control
 * @param op_a_sel           ALU Source A Select (0=Reg, 1=PC, 2=Zero)
 * @param op_b_sel           ALU Source B Select (00=rs2, 01=immediate, 10=4)
 * @param branch_en          Branch Enable
 * @param funct3             Branch Type (BEQ, BNE, etc.)
 * @param alu_result         ALU Calculation Result
 * @param branch_taken       Branch Taken Flag
 * @param branch_target      Calculated Branch Target Address
 * @param o_dma_csr_data     Forwarded rs1 data for a DMA CSR write
 * @param o_slave_pc         Forwarded rs1 value for an SCR slave PC
 */
module EX_Stage (
    input  logic [XLEN-1:0] pc,
    input  logic [XLEN-1:0] imm,
    input  logic [XLEN-1:0] rs1_data,
    input  logic [XLEN-1:0] rs2_data,
    input  logic            forward_a,
    input  logic            forward_b,
    input  logic [XLEN-1:0] wb_write_data,
    input  alu_op_t         alu_control,
    input  logic [1:0]      op_a_sel,
    input  logic [1:0]      op_b_sel,
    input  logic            branch_en,
    input  logic            jalr,
    input  logic [2:0]      funct3,
    output logic [XLEN-1:0] alu_result,
    output logic            branch_taken,
    output logic [XLEN-1:0] branch_target,
    output logic [XLEN-1:0] o_dma_csr_data,
    output logic [XLEN-1:0] o_slave_pc
);
    // --- ALU Operand MUXing with Forwarding (A and B) ---
    logic [XLEN-1:0] ex_alu_in_a_fwd;
    logic [XLEN-1:0] ex_alu_in_a;
    logic [XLEN-1:0] ex_alu_in_b;

    logic [XLEN-1:0] rs2_data_forwarded;
    logic alu_zero;

    assign ex_alu_in_a_fwd = forward_a ? wb_write_data : rs1_data;
    assign rs2_data_forwarded = forward_b ? wb_write_data : rs2_data;

    // DMA_CONFIG and SCR consume forwarded rs1 before ALU source selection.
    assign o_dma_csr_data = ex_alu_in_a_fwd;
    assign o_slave_pc = ex_alu_in_a_fwd;

    always_comb begin : ALUInputA_MUX
        case (op_a_sel)
            2'b00:   ex_alu_in_a = ex_alu_in_a_fwd;          // Regular register op
            2'b01:   ex_alu_in_a = pc;                       // AUIPC
            2'b10:   ex_alu_in_a = {XLEN{1'b0}};             // LUI
            default: ex_alu_in_a = ex_alu_in_a_fwd;          // Fallback: regular register op
        endcase
    end

    always_comb begin : ALUInputB_MUX
        case (op_b_sel)
            2'b01:   ex_alu_in_b = imm;
            2'b10:   ex_alu_in_b = XLEN'(4);
            default: ex_alu_in_b = rs2_data_forwarded;
        endcase
    end

    // -- Branch Resolution ---
    ALU alu_inst (
        .A(ex_alu_in_a),
        .B(ex_alu_in_b),
        .ALUControl(alu_control),
        .Result(alu_result),
        .Zero(alu_zero)
    );

    always_comb begin : BranchResolution
        if (branch_en) begin : BranchEnabled
            case (funct3)
                F3_BEQ:  branch_taken = alu_zero;            // A == B
                F3_BNE:  branch_taken = ~alu_zero;           // A != B 
                F3_BLT:  branch_taken = alu_result[0];       // A < B (signed) 
                F3_BGE:  branch_taken = ~alu_result[0];      // A >= B (signed) 
                F3_BLTU: branch_taken = alu_result[0];       // A < B (unsigned) 
                F3_BGEU: branch_taken = ~alu_result[0];      // A >= B (unsigned)
                default: branch_taken = 1'b0;                // Branch not taken
            endcase
        end else begin : BranchDisabled
            branch_taken = 1'b0;
        end
    end
    
    assign branch_target = (jalr ? ex_alu_in_a_fwd : pc) + imm;

endmodule
