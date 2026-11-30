// Round robin at burst boundaries. A grant remains asserted until DONE.
module dsip_burst_arbiter #(
    parameter int REQUESTERS = 2
) (
    input  logic                  i_clk,
    input  logic                  i_rst_n,
    input  logic [REQUESTERS-1:0] i_request,
    input  logic [REQUESTERS-1:0] i_done,
    output logic [REQUESTERS-1:0] o_grant
);
    localparam int INDEX_W = $clog2(REQUESTERS);
    logic [INDEX_W-1:0] r_owner, r_priority, w_selected;
    logic r_locked, w_new_grant;

    always_comb begin
        o_grant = '0;
        w_selected = r_owner;
        w_new_grant = 1'b0;
        if (r_locked && !i_done[r_owner]) begin
            o_grant[r_owner] = 1'b1;
        end else begin
            for (int offset = 0; offset < REQUESTERS; offset++) begin
                int candidate;
                candidate = (int'(r_priority) + offset) % REQUESTERS;
                if (!w_new_grant && i_request[candidate]) begin
                    w_selected = INDEX_W'(candidate);
                    o_grant[candidate] = 1'b1;
                    w_new_grant = 1'b1;
                end
            end
        end
    end

    always_ff @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            r_owner <= '0;
            r_priority <= '0;
            r_locked <= 1'b0;
        end else begin
            r_locked <= |o_grant;
            if (w_new_grant) begin
                r_owner <= w_selected;
                r_priority <= w_selected == INDEX_W'(REQUESTERS - 1)
                            ? '0 : w_selected + 1'b1;
            end
        end
    end
endmodule
