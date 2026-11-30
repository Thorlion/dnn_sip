// Burst DMA with a shared-port accept signal. With READ_OB, an initial
// synchronous OB read primes the first write. A stalled write holds that
// OB word and its address until the arbiter accepts it.
module dsip_2x2_dma #(
    parameter bit READ_OB = 1'b0
) (
    input  logic        i_clk,
    input  logic        i_rst_n,
    input  logic        i_start,
    input  logic [31:0] i_source,
    input  logic [31:0] i_dest,
    input  logic [31:0] i_size,
    input  logic        i_accept,
    input  logic [15:0] i_rdata,
    output logic [31:0] o_raddr,
    output logic        o_ren,
    output logic [31:0] o_waddr,
    output logic [15:0] o_wdata,
    output logic        o_wen,
    output logic        o_done
);
    typedef enum logic [1:0] {IDLE, READ_FIRST, TRANSFER} dma_state_t;
    dma_state_t r_state;
    logic [31:0] r_word;
    logic w_last;

    assign w_last = r_word == i_size - 1'b1;
    assign o_raddr = i_source + r_word + 32'(READ_OB && r_state == TRANSFER);
    assign o_ren = READ_OB ? r_state == READ_FIRST ||
                            (r_state == TRANSFER && i_accept && !w_last)
                          : r_state == TRANSFER;
    assign o_waddr = i_dest + r_word;
    assign o_wdata = i_rdata;
    assign o_wen = r_state == TRANSFER && (READ_OB || i_accept);

    always_ff @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            r_state <= IDLE;
            r_word <= '0;
            o_done <= 1'b0;
        end else begin
            o_done <= 1'b0;
            case (r_state)
                IDLE: if (i_start) begin
                    r_word <= '0;
                    if (i_size == 0)
                        o_done <= 1'b1;
                    else
                        r_state <= READ_OB ? READ_FIRST : TRANSFER;
                end
                READ_FIRST: r_state <= TRANSFER;
                TRANSFER: if (i_accept) begin
                    if (w_last) begin
                        r_state <= IDLE;
                        o_done <= 1'b1;
                    end else begin
                        r_word <= r_word + 1'b1;
                    end
                end
                default: r_state <= IDLE;
            endcase
        end
    end
endmodule
