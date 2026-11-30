// One outstanding command. The payload stays fixed from launch through
// acknowledgment. Both sides must be reset together between jobs.
module dsip_command_cdc #(
    parameter int WIDTH = 32
) (
    input  logic             i_master_clk,
    input  logic             i_device_clk,
    input  logic             i_rst_n,
    input  logic             i_send,
    input  logic [WIDTH-1:0] i_payload,
    output logic             o_busy,
    output logic             o_start,
    output logic [WIDTH-1:0] o_payload,
    input  logic             i_done
);
    logic r_request, r_seen, r_reply;
    logic [WIDTH-1:0] r_payload;
    (* ASYNC_REG = "TRUE" *) logic r_req_meta, r_req_sync;
    (* ASYNC_REG = "TRUE" *) logic r_ack_meta, r_ack_sync;

    assign o_busy = r_request != r_ack_sync;

    always_ff @(posedge i_master_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            r_request <= 1'b0;
            r_payload <= '0;
            r_ack_meta <= 1'b0;
            r_ack_sync <= 1'b0;
        end else begin
            r_ack_meta <= r_reply;
            r_ack_sync <= r_ack_meta;
            if (i_send && !o_busy) begin
                r_payload <= i_payload;
                r_request <= ~r_request;
            end
        end
    end

    always_ff @(posedge i_device_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            r_req_meta <= 1'b0;
            r_req_sync <= 1'b0;
            r_seen <= 1'b0;
            r_reply <= 1'b0;
            o_start <= 1'b0;
            o_payload <= '0;
        end else begin
            r_req_meta <= r_request;
            r_req_sync <= r_req_meta;
            o_start <= r_req_sync != r_seen;
            if (r_req_sync != r_seen) begin
                r_seen <= r_req_sync;
                o_payload <= r_payload;
            end
            // The device may hold stale DONE until it samples START.
            if (r_seen != r_reply && !o_start && i_done)
                r_reply <= r_seen;
        end
    end
endmodule
