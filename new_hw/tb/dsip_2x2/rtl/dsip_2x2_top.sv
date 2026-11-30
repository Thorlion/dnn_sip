// Two vertical pairs, each with one shared OM read port. The host starts
// each layer by releasing that pair's reset with its ROM bank and OM offsets
// selected. It holds those settings through o_stage_done.
module dsip_2x2_top #(
    parameter MASTER0 = "dsip0_master.mem",
    parameter MASTER1 = "dsip1_master.mem",
    parameter MASTER2 = "dsip2_master.mem",
    parameter MASTER3 = "dsip3_master.mem",
    parameter SLAVE0 = "stage0_slave.mem",
    parameter SLAVE1 = "stage1_slave.mem"
) (
    input  logic         i_clk,
    input  logic         i_master_clk,
    input  logic         i_rst_n,
    input  logic [1:0]  i_stage_run,
    input  logic [1:0]  i_layer_bank [0:1],
    input  logic [31:0] i_read_offset [0:1],
    input  logic [31:0] i_write_offset [0:1],
    input  logic         i_stage0_write_om1,
    output logic [1:0]  o_stage_done,

    output logic [1:0]  o_om_ren,
    output logic [31:0] o_om_raddr [0:1],
    input  logic [15:0] i_om_rdata [0:1],
    output logic [1:0]  o_om_wen,
    output logic [31:0] o_om_waddr [0:1],
    output logic [15:0] o_om_wdata [0:1],
    output logic [3:0]  o_read_wait,
    output logic [3:0]  o_write_wait
);
    logic [3:0] w_read_req, w_read_grant, w_read_done;
    logic [3:0] w_write_req, w_write_grant, w_write_done;
    logic [3:0] w_layer_done;
    logic [31:0] w_read_addr [0:3], w_write_addr [0:3];
    logic [15:0] w_write_data [0:3];
    logic [3:0] w_write_port_grant [0:1];
    logic [3:0] w_to_om1;

    assign w_to_om1 = {2'b11, {2{i_stage0_write_om1}}};
    assign w_write_grant = w_write_port_grant[0] | w_write_port_grant[1];
    assign o_read_wait = w_read_req & ~w_read_grant;
    assign o_write_wait = w_write_req & ~w_write_grant;

    for (genvar w_core = 0; w_core < 4; w_core++) begin : g_core
        localparam int STAGE = w_core / 2;
        localparam MASTER = w_core == 0 ? MASTER0 : w_core == 1 ? MASTER1 :
                            w_core == 2 ? MASTER2 : MASTER3;
        dsip_2x2_node #(
            .MASTER_IMEM_FILE(MASTER),
            .SLAVE_IMEM_FILE(STAGE == 0 ? SLAVE0 : SLAVE1)
        ) u_dsip (
            .i_clk(i_clk),
            .i_master_clk(i_master_clk),
            .i_rst_n(i_rst_n && i_stage_run[STAGE]),
            .i_layer_bank(i_layer_bank[STAGE]),
            .i_om_read_accept(w_read_grant[w_core]),
            .i_om_write_accept(w_write_grant[w_core]),
            .i_om_rdata(i_om_rdata[STAGE]),
            .o_om_raddr(w_read_addr[w_core]),
            .o_om_ren(w_read_req[w_core]),
            .o_om_wdata(w_write_data[w_core]),
            .o_om_waddr(w_write_addr[w_core]),
            .o_om_wen(w_write_req[w_core]),
            .o_dma0_done(w_read_done[w_core]),
            .o_dma1_done(w_write_done[w_core]),
            .o_slave_done(),
            .o_slave_row_done(),
            .o_layer_done(w_layer_done[w_core])
        );
    end

    for (genvar w_om = 0; w_om < 2; w_om++) begin : g_om
        logic [3:0] w_request;
        assign w_request = w_write_req & (w_om == 1 ? w_to_om1 : ~w_to_om1);
        assign o_stage_done[w_om] = &w_layer_done[w_om*2 +: 2];

        dsip_burst_arbiter u_read (
            .i_clk(i_clk),
            .i_rst_n(i_rst_n),
            .i_request(w_read_req[w_om*2 +: 2]),
            .i_done(w_read_done[w_om*2 +: 2]),
            .o_grant(w_read_grant[w_om*2 +: 2])
        );
        dsip_burst_arbiter #(.REQUESTERS(4)) u_write (
            .i_clk(i_clk),
            .i_rst_n(i_rst_n),
            .i_request(w_request),
            .i_done(w_write_done),
            .o_grant(w_write_port_grant[w_om])
        );

        always_comb begin
            o_om_ren[w_om] = 1'b0;
            o_om_raddr[w_om] = '0;
            for (int lane = 0; lane < 2; lane++) begin
                if (w_read_grant[w_om*2 + lane] && w_read_req[w_om*2 + lane]) begin
                    o_om_ren[w_om] = 1'b1;
                    o_om_raddr[w_om] = i_read_offset[w_om] + w_read_addr[w_om*2 + lane];
                end
            end
            o_om_wen[w_om] = 1'b0;
            o_om_waddr[w_om] = '0;
            o_om_wdata[w_om] = '0;
            for (int core = 0; core < 4; core++) begin
                if (w_write_port_grant[w_om][core] && w_request[core]) begin
                    o_om_wen[w_om] = 1'b1;
                    o_om_waddr[w_om] = i_write_offset[core/2] + w_write_addr[core];
                    o_om_wdata[w_om] = w_write_data[core];
                end
            end
        end
    end
endmodule
