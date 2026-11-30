// One chain member, with a master clock and a separate slave/DMA clock.
module dsip_2x2_node #(
    parameter MASTER_IMEM_FILE = "",
    parameter SLAVE_IMEM_FILE = ""
)(
    input  logic        i_clk,
    input  logic        i_rst_n,
    input  logic        i_master_clk,
    input  logic [1:0]  i_layer_bank,
    input  logic        i_om_read_accept,
    input  logic        i_om_write_accept,

    input  logic [15:0] i_om_rdata,
    output logic [31:0] o_om_raddr,
    output logic        o_om_ren,
    output logic [15:0] o_om_wdata,
    output logic [31:0] o_om_waddr,
    output logic        o_om_wen,

    output logic        o_dma0_done,
    output logic        o_dma1_done,
    output logic        o_slave_done,
    output logic        o_slave_row_done,
    output logic        o_layer_done
);
    localparam int PC_W = 11;
    logic [31:0] w_dma_csr_data;
    logic [31:0] w_dma_csr_offset;
    logic w_wen_dma0;
    logic w_wen_dma1;
    logic w_slave_start;
    logic [31:0] w_slave_start_pc;
    logic [PC_W-1:0] w_slave_pc;

    logic [31:0] w_dma0_addr;
    logic [15:0] w_dma0_data;
    logic w_dma0_wen;
    logic w_ib_we;
    logic w_ib_wbuf_sel;
    logic [9:0] w_ib_waddr;
    logic [15:0] w_ib_wdata;
    logic [63:0] w_ksp_we;
    logic w_ksp_wbuf_sel;
    logic [6:0] w_ksp_waddr;
    logic [15:0] w_ksp_wdata [0:63];
    logic w_bsp_we;
    logic [5:0] w_bsp_waddr;
    logic [15:0] w_bsp_wdata;
    logic w_imem_we;
    logic [PC_W+1:0] w_imem_waddr;
    logic [15:0] w_imem_wdata;

    logic [31:0] w_dma1_addr;
    logic w_dma1_ren;
    logic w_ob_ren;
    logic [9:0] w_ob_raddr;
    logic w_ob_rbuf_sel;
    logic [15:0] w_ob_rdata;

    logic w_master_row_done, w_master_slave_done;
    logic w_dma0_busy, w_dma1_busy;
    logic w_dma0_start, w_dma1_start, w_device_slave_start;
    logic [31:0] w_dma0_src, w_dma0_dst, w_dma0_size, w_dma1_src, w_dma1_dst, w_dma1_size;
    logic [PC_W-1:0] w_device_slave_pc;
    logic [31:0] w_csr_src [0:1], w_csr_dst [0:1], w_csr_size [0:1];
    logic [1:0] w_csr_start, w_csr_wen, w_transfer_busy, w_dma_done;
    logic [1:0] w_cmd_start;
    logic [95:0] w_dma_command [0:1];
    logic w_scr_busy;
    logic r_row_toggle, r_row_seen;
    (* ASYNC_REG = "TRUE" *) logic r_row_meta, r_row_sync;

    assign w_csr_wen = {w_wen_dma1, w_wen_dma0};
    assign w_dma_done = {o_dma1_done, o_dma0_done};
    assign w_dma0_busy = w_transfer_busy[0] || w_csr_start[0] ||
          (w_wen_dma0 && w_dma_csr_offset == 32'hC && w_dma_csr_data[0]);
    assign w_dma1_busy = w_transfer_busy[1] || w_csr_start[1] ||
          (w_wen_dma1 && w_dma_csr_offset == 32'hC && w_dma_csr_data[0]);
    assign {w_dma0_src, w_dma0_dst, w_dma0_size} = w_dma_command[0];
    assign {w_dma1_src, w_dma1_dst, w_dma1_size} = w_dma_command[1];
    assign {w_dma1_start, w_dma0_start} = w_cmd_start;
    assign w_master_slave_done = !w_scr_busy;
    assign w_master_row_done = (r_row_seen != r_row_sync) && !w_scr_busy;

    for (genvar w_ch = 0; w_ch < 2; w_ch++) begin : g_dma_command
        dma_csr u_csr (
            .i_clk(i_master_clk),
            .i_rst_n(i_rst_n),
            .i_csr_offset(w_dma_csr_offset),
            .i_csr_data(w_dma_csr_data),
            .i_csr_wen(w_csr_wen[w_ch]),
            .o_source_addr(w_csr_src[w_ch]),
            .o_dest_addr(w_csr_dst[w_ch]),
            .o_transfer_size(w_csr_size[w_ch]),
            .o_dma_start(w_csr_start[w_ch])
        );
        dsip_command_cdc #(.WIDTH(96)) u_transfer (
            .i_master_clk(i_master_clk),
            .i_device_clk(i_clk),
            .i_rst_n(i_rst_n),
            .i_send(w_csr_start[w_ch]),
            .i_payload({w_csr_src[w_ch], w_csr_dst[w_ch], w_csr_size[w_ch]}),
            .o_busy(w_transfer_busy[w_ch]),
            .o_start(w_cmd_start[w_ch]),
            .o_payload(w_dma_command[w_ch]),
            .i_done(w_dma_done[w_ch])
        );
    end

    dsip_command_cdc #(.WIDTH(PC_W)) u_scr (
        .i_master_clk(i_master_clk),
        .i_device_clk(i_clk),
        .i_rst_n(i_rst_n),
        .i_send(w_slave_start),
        .i_payload({i_layer_bank, w_slave_start_pc[PC_W-3:0]}),
        .o_busy(w_scr_busy),
        .o_start(w_device_slave_start),
        .o_payload(w_device_slave_pc),
        .i_done(o_slave_done)
    );

    always_ff @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n)
            r_row_toggle <= 1'b0;
        else if (o_slave_row_done)
            r_row_toggle <= ~r_row_toggle;
    end

    always_ff @(posedge i_master_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            r_row_meta <= 1'b0;
            r_row_sync <= 1'b0;
            r_row_seen <= 1'b0;
        end else begin
            r_row_meta <= r_row_toggle;
            r_row_sync <= r_row_meta;
            if (w_master_row_done)
                r_row_seen <= r_row_sync;
        end
    end

    dsip_2x2_master #(.IMEM_FILE(MASTER_IMEM_FILE)) u_master (
        .i_clk(i_master_clk),
        .i_rst_n(i_rst_n),
        .i_row_done(w_master_row_done),
        .i_slave_done(w_master_slave_done),
        .i_dma0_busy(w_dma0_busy),
        .i_dma1_busy(w_dma1_busy),
        .i_imem_bank(i_layer_bank),
        .o_csr_data(w_dma_csr_data),
        .o_csr_offset(w_dma_csr_offset),
        .o_wen_dma0(w_wen_dma0),
        .o_wen_dma1(w_wen_dma1),
        .o_slave_start(w_slave_start),
        .o_slave_pc(w_slave_start_pc),
        .o_layer_done(o_layer_done)
    );

    dsip_2x2_dma u_dma0 (
        .i_clk(i_clk),
        .i_rst_n(i_rst_n),
        .i_start(w_dma0_start),
        .i_source(w_dma0_src),
        .i_dest(w_dma0_dst),
        .i_size(w_dma0_size),
        .i_accept(i_om_read_accept),
        .o_done(o_dma0_done),
        .i_rdata(i_om_rdata),
        .o_raddr(o_om_raddr),
        .o_ren(o_om_ren),
        .o_wdata(w_dma0_data),
        .o_waddr(w_dma0_addr),
        .o_wen(w_dma0_wen)
    );

    dma_write_decoder #(.PC_W(PC_W)) u_dma_write_decoder (
        .i_dma_addr(w_dma0_addr),
        .i_dma_data(w_dma0_data),
        .i_dma_wen(w_dma0_wen),
        // Runtime enables are always high, so they already cover programming.
        .o_ib_en(),
        .o_ib_we(w_ib_we),
        .o_ib_wbuf_sel(w_ib_wbuf_sel),
        .o_ib_addr(w_ib_waddr),
        .o_ib_wdata(w_ib_wdata),
        .o_ksp_en(),
        .o_ksp_we(w_ksp_we),
        .o_ksp_wbuf_sel(w_ksp_wbuf_sel),
        .o_ksp_addr(w_ksp_waddr),
        .o_ksp_wdata(w_ksp_wdata),
        .o_bsp_en(),
        .o_bsp_we(w_bsp_we),
        .o_bsp_addr(w_bsp_waddr),
        .o_bsp_wdata(w_bsp_wdata),
        .o_imem_we(w_imem_we),
        .o_imem_waddr(w_imem_waddr),
        .o_imem_wdata(w_imem_wdata)
    );

    dsip_2x2_dma #(.READ_OB(1'b1)) u_dma1 (
        .i_clk(i_clk),
        .i_rst_n(i_rst_n),
        .i_start(w_dma1_start),
        .i_source(w_dma1_src),
        .i_dest(w_dma1_dst),
        .i_size(w_dma1_size),
        .i_accept(i_om_write_accept),
        .o_done(o_dma1_done),
        .i_rdata(w_ob_rdata),
        .o_raddr(w_dma1_addr),
        .o_ren(w_dma1_ren),
        .o_wdata(o_om_wdata),
        .o_waddr(o_om_waddr),
        .o_wen(o_om_wen)
    );

    dma_read_decoder u_dma_read_decoder (
        .i_dma_addr(w_dma1_addr),
        .i_dma_ren(w_dma1_ren),
        .o_ob_ren(w_ob_ren),
        .o_ob_raddr(w_ob_raddr),
        .o_ob_rbuf_sel(w_ob_rbuf_sel)
    );

    dsip_slave #(
        .PC_W(PC_W), .IMEM_INIT_FILE(SLAVE_IMEM_FILE)
    ) u_slave (
        .i_clk(i_clk),
        .i_rst_n(i_rst_n),
        .i_start(w_device_slave_start),
        .i_start_pc(w_device_slave_pc),
        .i_pc_en(1'b1),
        .o_pc(w_slave_pc),
        .o_done(o_slave_done),
        .o_row_done(o_slave_row_done),
        .i_imem_we(w_imem_we),
        .i_imem_waddr(w_imem_waddr),
        .i_imem_wdata(w_imem_wdata),
        .o_exe_instruction(),
        .o_exe_valid(),
        .o_ms_instruction(),
        .o_ms_valid(),
        .o_pc_load(),
        .o_pc_target(),
        .o_ib_addr(),
        .o_ksp_addr(),
        .o_osp_addr(),
        .o_bsp_addr(),
        .o_ob_addr(),
        .i_ksp_en(64'hFFFF_FFFF_FFFF_FFFF),
        .i_ksp_we(w_ksp_we),
        .i_ksp_wbuf_sel(w_ksp_wbuf_sel),
        .i_ksp_waddr(w_ksp_waddr),
        .i_ksp_wdata(w_ksp_wdata),
        .o_ksp_rdata(),
        .i_osp_en(64'hFFFF_FFFF_FFFF_FFFF),
        .i_osp_we(64'hFFFF_FFFF_FFFF_FFFF),
        .o_osp_rdata(),
        .i_ob_ren(w_ob_ren),
        .i_ob_raddr(w_ob_raddr),
        .i_ob_rbuf_sel(w_ob_rbuf_sel),
        .o_ob_rdata(w_ob_rdata),
        .i_ib_en(1'b1),
        .i_ib_we(w_ib_we),
        .i_ib_wbuf_sel(w_ib_wbuf_sel),
        .i_ib_waddr(w_ib_waddr),
        .i_ib_wdata(w_ib_wdata),
        .o_ib_rdata(),
        .i_mli_en(64'hFFFF_FFFF_FFFF_FFFF),
        .i_mlk_en(64'hFFFF_FFFF_FFFF_FFFF),
        .i_mlo_en(64'hFFFF_FFFF_FFFF_FFFF),
        .o_mli_out(),
        .o_mlk_out(),
        .o_mlo_out(),
        .i_eoa_en(64'hFFFF_FFFF_FFFF_FFFF),
        .o_eoa_out(),
        .i_bsp_en(1'b1),
        .i_bsp_we(w_bsp_we),
        .i_bsp_waddr(w_bsp_waddr),
        .i_bsp_wdata(w_bsp_wdata),
        .o_bsp_rdata()
    );
endmodule
