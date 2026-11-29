`timescale 1ns/1ps

module single_conv_double_img_tb # (
    parameter int    LAYER_ID     = 3,
    parameter string IMAGE_A_FILE = LAYER_ID == 3 ? "conv3_input.mem" :
                                    LAYER_ID == 4 ? "conv4_input.mem" : "conv5_input.mem",
    parameter string IMAGE_B_FILE = ""
);
    localparam string LAYER              = LAYER_ID == 3 ? "conv3" : LAYER_ID == 4 ? "conv4" : "conv5";
    localparam int    SIDE               = 13;
    localparam int    PIXELS             = SIDE * SIDE;
    localparam int    LANES              = 64;
    localparam int    CHANNELS           = LAYER_ID == 3 ? 256 : 384;
    localparam int    GROUPS             = LAYER_ID == 3 ? 1 : 2;
    localparam int    CHANNELS_PER_GROUP = CHANNELS / GROUPS;
    localparam int    FILTERS            = LAYER_ID == 5 ? 256 : 384;
    localparam int    FILTERS_PER_GROUP  = FILTERS / GROUPS;
    localparam int    BATCHES            = FILTERS / LANES;
    localparam int    INPUT_WORDS        = PIXELS * CHANNELS;
    localparam int    WEIGHT_WORDS       = FILTERS * CHANNELS_PER_GROUP * 9;
    localparam int    OUTPUT_WORDS       = PIXELS * FILTERS;
    localparam int    OUTPUT_BURSTS      = 2 * PIXELS * BATCHES;
    localparam int    INPUT_LOADS        = INPUT_WORDS * (BATCHES / GROUPS);
    localparam int    TIMEOUT            = 12000000;
    localparam int    INPUT_A            = 'h10000;
    localparam int    INPUT_B            = 'h20000;
    localparam int    WEIGHT_BASE        = 'h35000;
    localparam int    OUTPUT_A           = 'h110000;
    localparam int    OUTPUT_B           = 'h120000;
    localparam int    ACC_W              = 24;
    localparam int    PRODUCT_SHIFT      = 6;
    localparam int    OB_SHIFT           = 2;

    int unsigned r_cycles         = 0;
    int unsigned r_slave_issues   = 0;
    int unsigned r_macs           = 0;
    int unsigned r_weight_loads   = 0;
    int unsigned r_input_a_loads  = 0;
    int unsigned r_input_b_loads  = 0;
    int unsigned r_bias_loads     = 0;
    int unsigned r_ob_stores      = 0;
    int unsigned r_ob_reads       = 0;
    int unsigned r_om_writes      = 0;
    int unsigned r_bursts         = 0;

    single_system_tb # (
        .MASTER_IMEM_FILE ({LAYER, "_double_img_master_imem.mem"}),
        .SLAVE_IMEM_FILE  ({LAYER, "_double_img_slave_imem.mem"}),
        .OM_DEPTH         (2097152),
        .MAX_CYCLES       (TIMEOUT + 1),
        .CONV1_BIAS_FILE  (""),
        .CONV1_BIAS_BASE  ('h10D000),
        .WEIGHT_BASE      ('h35000),
        .LOG_OM_WRITES    (1'b0),
        .IMAGE_FILE       (IMAGE_A_FILE),
        .WEIGHT_FILE      ({LAYER, "_weight.mem"}),
        .IMAGE_WORDS      (INPUT_WORDS),
        .WEIGHT_WORDS     (WEIGHT_WORDS),
        .BIAS_WORDS       (1)
    ) u_system ();

    initial begin : LoadImageB
        if (LAYER_ID < 3 || LAYER_ID > 5)
            $fatal(1, "Paired-image programs are available for CONV3 through CONV5");

        // The shared harness initializes OM at time zero and holds reset for four clocks.
        @(posedge u_system.r_clk);
        if (IMAGE_B_FILE != "")
            $readmemh(IMAGE_B_FILE, u_system.r_om, INPUT_B, INPUT_B + INPUT_WORDS - 1);
        else begin
            // Mirror each CHW row so the default fixture exercises distinct frame data.
            for (int row = 0; row < CHANNELS * SIDE; row++)
                for (int x = 0; x < SIDE; x++)
                    u_system.r_om[INPUT_B + row*SIDE + x] =
                        u_system.r_om[INPUT_A + row*SIDE + SIDE - 1 - x];
        end
    end

    function automatic logic [15:0] expected_word(input int i_input_base, input int i_index);
        int filter, first_channel, oy, ox, y, x, image_addr, weight_addr;
        int signed pixel, weight, total, scaled;
        filter = i_index % FILTERS;
        first_channel = (filter / FILTERS_PER_GROUP) * CHANNELS_PER_GROUP;
        ox = i_index / FILTERS % SIDE;
        oy = i_index / FILTERS / SIDE;
        total = 0;
        for (int channel = 0; channel < CHANNELS_PER_GROUP; channel++) begin
            for (int ky = 0; ky < 3; ky++) begin
                for (int kx = 0; kx < 3; kx++) begin
                    y = oy - 1 + ky;
                    x = ox - 1 + kx;
                    if (y >= 0 && y < SIDE && x >= 0 && x < SIDE) begin
                        image_addr = i_input_base + ((first_channel + channel)*SIDE + y)*SIDE + x;
                        weight_addr = WEIGHT_BASE + ((filter*CHANNELS_PER_GROUP + channel)*3 + ky)*3 + kx;
                        pixel = int'($signed(u_system.r_om[image_addr]));
                        weight = int'($signed(u_system.r_om[weight_addr]));
                        total += (pixel * weight) >>> PRODUCT_SHIFT;
                    end
                end
            end
        end
        // Bias is zero in this fixture. Match OSP wrap before OB saturation.
        scaled = $signed(total[ACC_W-1:0]) >>> OB_SHIFT;
        if (scaled < 0)
            return 16'd0;
        if (scaled > 32767)
            return 16'h7FFF;
        return scaled[15:0];
    endfunction

    always @(posedge u_system.r_clk) begin : CheckTransfers
        if (u_system.r_rst_n) begin
            r_cycles <= r_cycles + 1;
            if (u_system.dut.u_slave.w_issue)
                r_slave_issues <= r_slave_issues + 1;
            if (u_system.dut.u_slave.w_load_ib && u_system.dut.u_slave.w_load_ksp)
                r_macs <= r_macs + 1;

            if (u_system.dut.w_wen_dma0 && u_system.w_om_ren)
                $fatal(1, "DMA0 CSR written during a transfer");
            if (u_system.dut.w_wen_dma1 && (u_system.w_om_wen || u_system.dut.w_ob_ren))
                $fatal(1, "DMA1 CSR written during a transfer");
            if (u_system.dut.w_ib_we && u_system.dut.u_slave.w_load_ib &&
                u_system.dut.w_ib_wbuf_sel == u_system.dut.u_slave.w_ib_rbuf_sel)
                $fatal(1, "DMA0 writes the active IB bank");
            if ((|u_system.dut.w_ksp_we) && u_system.dut.u_slave.w_load_ksp &&
                u_system.dut.w_ksp_wbuf_sel == u_system.dut.u_slave.w_ksp_rbuf_sel)
                $fatal(1, "DMA0 writes the active KSP bank");

            if (u_system.w_om_ren) begin
                if (u_system.dut.w_ib_we && u_system.w_om_raddr >= INPUT_A &&
                    u_system.w_om_raddr < INPUT_A + INPUT_WORDS)
                    r_input_a_loads <= r_input_a_loads + 1;
                else if (u_system.dut.w_ib_we && u_system.w_om_raddr >= INPUT_B &&
                         u_system.w_om_raddr < INPUT_B + INPUT_WORDS)
                    r_input_b_loads <= r_input_b_loads + 1;
                else if ((|u_system.dut.w_ksp_we) && u_system.w_om_raddr >= WEIGHT_BASE &&
                         u_system.w_om_raddr < WEIGHT_BASE + WEIGHT_WORDS)
                    r_weight_loads <= r_weight_loads + 1;
                else if (u_system.dut.w_bsp_we && u_system.w_om_raddr == 'h10D000)
                    r_bias_loads <= r_bias_loads + 1;
                else
                    $fatal(1, "Unexpected DMA0 source %08h", u_system.w_om_raddr);
            end

            if (u_system.dut.u_slave.w_store_ob)
                r_ob_stores <= r_ob_stores + 1;
            if (u_system.dut.w_ob_ren) begin
                if (u_system.dut.u_slave.w_store_ob &&
                    u_system.dut.u_slave.w_nl_ob_wbuf_sel == u_system.dut.w_ob_rbuf_sel)
                    $fatal(1, "DMA1 reads the active OB write bank");
                if (r_ob_reads >= (r_bursts + 1)*LANES ||
                    u_system.dut.w_ob_raddr != 10'(r_ob_reads) || u_system.dut.w_ob_rbuf_sel != 1'(r_bursts))
                    $fatal(1, "Unexpected OB read for word %0d", r_ob_reads);
                if (r_ob_reads % LANES == 0 && r_ob_stores < r_ob_reads + LANES)
                    $fatal(1, "DMA1 started before the OB burst was ready");
                r_ob_reads <= r_ob_reads + 1;
            end

            if (u_system.w_om_wen) begin
                int unsigned w_index;
                bit w_second;
                logic [15:0] w_expected;
                w_second = 1'(r_bursts / PIXELS);
                w_index = (r_bursts % PIXELS)*FILTERS + (r_bursts / (2*PIXELS))*LANES + r_om_writes % LANES;
                if (r_bursts >= OUTPUT_BURSTS || r_om_writes >= (r_bursts + 1)*LANES ||
                    u_system.w_om_waddr != (w_second ? OUTPUT_B : OUTPUT_A) + w_index)
                    $fatal(1, "Unexpected OM address %08h in burst %0d", u_system.w_om_waddr, r_bursts);
                w_expected = expected_word(w_second ? INPUT_B : INPUT_A, w_index);
                if (u_system.w_om_wdata !== w_expected)
                    $fatal(1, "%s image %0d index %0d expected=%04h actual=%04h",
                           LAYER, int'(w_second) + 1, w_index, w_expected, u_system.w_om_wdata);
                r_om_writes <= r_om_writes + 1;
            end

            if (u_system.w_dma1_done) begin
                if (r_om_writes != (r_bursts + 1)*LANES || r_ob_reads != r_om_writes)
                    $fatal(1, "Unexpected DMA1 burst length");
                r_bursts <= r_bursts + 1;
            end
        end
    end

    task automatic write_feature_map(input string i_name, input int i_base);
        integer file_handle;
        file_handle = $fopen(i_name, "w");
        if (file_handle == 0)
            $fatal(1, "Cannot open %s", i_name);
        for (int index = 0; index < OUTPUT_WORDS; index++)
            $fdisplay(file_handle, "%04h", u_system.r_om[i_base + index]);
        $fclose(file_handle);
    endtask

    initial begin : ReportResults
        wait (r_bursts == OUTPUT_BURSTS);
        @(negedge u_system.r_clk);
        if (r_weight_loads != WEIGHT_WORDS || r_input_a_loads != INPUT_LOADS ||
            r_input_b_loads != INPUT_LOADS || r_bias_loads != 1 ||
            r_om_writes != 2*OUTPUT_WORDS || r_ob_stores != r_om_writes ||
            r_macs != 2*BATCHES*CHANNELS_PER_GROUP*37*37)
            $fatal(1, "Unexpected transfer or MAC totals");

        write_feature_map({LAYER, "_image_a_feature_map.mem"}, OUTPUT_A);
        write_feature_map({LAYER, "_image_b_feature_map.mem"}, OUTPUT_B);
        $fdisplay(u_system.r_result_file, "DMA words: input A=%0d input B=%0d weights=%0d bias=%0d output=%0d",
                  r_input_a_loads, r_input_b_loads, r_weight_loads, r_bias_loads, r_om_writes);
        $fdisplay(u_system.r_result_file, "Cycles: MAC=%0d active slave=%0d full=%0d",
                  r_macs, r_slave_issues, r_cycles);
        $fdisplay(u_system.r_result_file, "%s_DOUBLE_IMG_PASS", LAYER);
        $fclose(u_system.r_result_file);
        $display("%s_DOUBLE_IMG_PASS", LAYER);
        $finish;
    end

    initial begin : CheckTimeout
        wait (u_system.r_rst_n);
        repeat (TIMEOUT) @(negedge u_system.r_clk);
        $fatal(1, "%s paired-image timeout: OM words=%0d bursts=%0d", LAYER, r_om_writes, r_bursts);
    end
endmodule
