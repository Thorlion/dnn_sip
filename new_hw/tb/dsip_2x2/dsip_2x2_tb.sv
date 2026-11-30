`timescale 1ns/1ps

module dsip_2x2_tb;
    localparam int INPUT_BASE = 'h10000;
    localparam int OM0_DEPTH = 'h200000;
    localparam int OM1_DEPTH = 'h800000;
    localparam int READ_BASE [1:5] = '{0, 'h100000, 0, 'h200000, 'h400000};
    localparam int OUT_BASE [1:5] = '{'h40000, 'h90000, 'h110000, 'h110000, 'h110000};
    // Stored side lengths after on-chip pooling in CONV1, CONV2 and CONV5.
    localparam int SIDE [1:5] = '{27, 13, 13, 13, 6};
    localparam int FILTERS [1:5] = '{96, 256, 384, 384, 256};
    localparam int WEIGHT_BASE [1:5] = '{'h36000, 'h35000, 'h35000, 'h35000, 'h35000};
    localparam int WEIGHT_WORDS [1:5] = '{34848, 307200, 884736, 663552, 442368};
    localparam int BIAS_BASE [1:5] = '{'h3E820, 'h80000, 'h10D000, 'h10D000, 'h10D000};
    localparam int MAX_OUTPUT = 27*27*96;
    localparam time CLOCK_HALF_PERIOD = 2ns;

    logic r_clk = 1'b0;
    logic r_master_clk = 1'b0;
    logic r_rst_n = 1'b0;
    logic [1:0] r_run = '0;
    logic [1:0] r_bank [0:1];
    logic [31:0] r_read_offset [0:1], r_write_offset [0:1];
    logic r_write_handoff = 1'b0;
    logic [1:0] w_done, w_ren, w_wen;
    logic [31:0] w_raddr [0:1], w_waddr [0:1];
    logic [15:0] w_rdata [0:1], w_wdata [0:1];
    logic [3:0] w_read_wait, w_write_wait;
    logic [15:0] r_om0 [0:OM0_DEPTH-1];
    logic [15:0] r_om1 [0:OM1_DEPTH-1];
    logic [15:0] r_expected [0:5*MAX_OUTPUT-1];
    int r_wait_read [0:3], r_wait_write [0:3], r_words_read [0:3], r_words_write [0:3];
    int r_slot_frame [0:1] = '{-1, -1};
    int r_frames = 4;
    time r_stage_begin [0:1], r_stage_sum [0:1];
    time r_frame_begin [0:3], r_frame_end [0:3];
    string r_reference_dir;
    bit r_check_reference;

    always #CLOCK_HALF_PERIOD r_clk = ~r_clk;
    always #CLOCK_HALF_PERIOD r_master_clk = ~r_master_clk;

    dsip_2x2_top dut (
        .i_clk(r_clk), .i_master_clk(r_master_clk), .i_rst_n(r_rst_n),
        .i_stage_run(r_run), .i_layer_bank(r_bank),
        .i_read_offset(r_read_offset), .i_write_offset(r_write_offset),
        .i_stage0_write_om1(r_write_handoff), .o_stage_done(w_done),
        .o_om_ren(w_ren), .o_om_raddr(w_raddr), .i_om_rdata(w_rdata),
        .o_om_wen(w_wen), .o_om_waddr(w_waddr), .o_om_wdata(w_wdata),
        .o_read_wait(w_read_wait), .o_write_wait(w_write_wait)
    );

    assign w_rdata[0] = w_ren[0] ? r_om0[w_raddr[0]] : '0;
    assign w_rdata[1] = w_ren[1] ? r_om1[w_raddr[1]] : '0;

    always @(posedge r_clk) begin
        if (r_rst_n) begin
            if (w_ren[0] && (w_raddr[0] >= OM0_DEPTH || $isunknown(w_rdata[0])))
                $fatal(1, "OM0 invalid read %08x", w_raddr[0]);
            if (w_ren[1] && (w_raddr[1] >= OM1_DEPTH || $isunknown(w_rdata[1])))
                $fatal(1, "OM1 invalid read %08x", w_raddr[1]);
            if (w_wen[0]) begin
                if (w_waddr[0] >= OM0_DEPTH || $isunknown(w_wdata[0]))
                    $fatal(1, "OM0 invalid write %08x", w_waddr[0]);
                r_om0[w_waddr[0]] <= w_wdata[0];
            end
            if (w_wen[1]) begin
                if (w_waddr[1] >= OM1_DEPTH || $isunknown(w_wdata[1]))
                    $fatal(1, "OM1 invalid write %08x", w_waddr[1]);
                r_om1[w_waddr[1]] <= w_wdata[1];
            end
            for (int core = 0; core < 4; core++) begin
                if (w_read_wait[core])
                    r_wait_read[core] <= r_wait_read[core] + 1;
                if (w_write_wait[core])
                    r_wait_write[core] <= r_wait_write[core] + 1;
                if (dut.w_read_req[core] && dut.w_read_grant[core])
                    r_words_read[core] <= r_words_read[core] + 1;
                if (dut.w_write_req[core] && dut.w_write_grant[core])
                    r_words_write[core] <= r_words_write[core] + 1;
            end
        end
    end

    for (genvar core = 0; core < 4; core++) begin : g_checks
        always @(posedge r_clk) begin
            if (r_rst_n && r_run[core/2]) begin
                if (dut.g_core[core].u_dsip.w_ib_we &&
                    dut.g_core[core].u_dsip.u_slave.w_load_ib &&
                    dut.g_core[core].u_dsip.w_ib_wbuf_sel == dut.g_core[core].u_dsip.u_slave.w_ib_rbuf_sel)
                    $fatal(1, "DSIP %0d DMA0 wrote the active IB buffer", core);
                if ((|dut.g_core[core].u_dsip.w_ksp_we) &&
                    dut.g_core[core].u_dsip.u_slave.w_load_ksp &&
                    dut.g_core[core].u_dsip.w_ksp_wbuf_sel == dut.g_core[core].u_dsip.u_slave.w_ksp_rbuf_sel)
                    $fatal(1, "DSIP %0d DMA0 wrote the active KSP buffer", core);
                if (dut.g_core[core].u_dsip.w_ob_ren &&
                    dut.g_core[core].u_dsip.u_slave.w_store_ob &&
                    dut.g_core[core].u_dsip.w_ob_rbuf_sel == dut.g_core[core].u_dsip.u_slave.w_ms_ob_wbuf_sel)
                    $fatal(1, "DSIP %0d DMA1 read the active OB write buffer", core);
            end
        end
    end

    function automatic int handoff_base(input int frame);
        return 'h600000 + (frame % 2) * 'h100000;
    endfunction

    function automatic logic [15:0] om_word(input bit second_om, input int address);
        return second_om ? r_om1[address] : r_om0[address];
    endfunction

    // Model the pixel-major to CHW layout conversion at zero hardware time.
    // DMA1 has already written the completed, optionally pooled activations.
    task automatic prepare_input(input int layer, input int frame);
        int pixels, channels, source, dest;
        logic [15:0] value;
        pixels = SIDE[layer]*SIDE[layer];
        channels = FILTERS[layer];
        source = OUT_BASE[layer] + (layer == 2 ? handoff_base(frame) : READ_BASE[layer]);
        dest = READ_BASE[layer+1] + INPUT_BASE;
        for (int ch = 0; ch < channels; ch++) begin
            for (int p = 0; p < pixels; p++) begin
                value = om_word(layer != 1, source + p*channels + ch);
                if (layer == 1)
                    r_om0[dest + ch*pixels + p] = value;
                else
                    r_om1[dest + ch*pixels + p] = value;
            end
        end
    endtask

    task automatic run_layer(input int stage, input int layer, input int frame);
        int words, reads, writes, read_wait, write_wait, core, base;
        time start_time;

        @(negedge r_master_clk);
        r_run[stage] = 1'b0;
        r_bank[stage] = 2'(stage == 0 ? layer-1 : layer-3);
        r_read_offset[stage] = READ_BASE[layer];
        r_write_offset[stage] = layer == 2 ? handoff_base(frame) : READ_BASE[layer];
        if (stage == 0)
            r_write_handoff = layer == 2;
        repeat (3) @(negedge r_master_clk);
        core = 2*stage;
        reads = r_words_read[core] + r_words_read[core+1];
        writes = r_words_write[core] + r_words_write[core+1];
        read_wait = r_wait_read[core] + r_wait_read[core+1];
        write_wait = r_wait_write[core] + r_wait_write[core+1];
        start_time = $time;
        r_run[stage] = 1'b1;
        do @(negedge r_master_clk); while (!w_done[stage]);
        words = SIDE[layer]*SIDE[layer]*FILTERS[layer];
        if (r_words_write[core] + r_words_write[core+1] - writes != words)
            $fatal(1, "CONV%0d output size mismatch", layer);
        if (r_check_reference) begin
            base = int'(r_write_offset[stage]) + OUT_BASE[layer];
            for (int word_index = 0; word_index < words; word_index++)
                if (om_word(layer != 1, base+word_index) !== r_expected[(layer-1)*MAX_OUTPUT+word_index])
                    $fatal(1, "CONV%0d frame %0d mismatch word %0d expected %04x got %04x",
                           layer, frame+1, word_index, r_expected[(layer-1)*MAX_OUTPUT+word_index],
                           om_word(layer != 1, base+word_index));
        end
        $display("LAYER frame=%0d conv=%0d ns=%0d load_words=%0d store_words=%0d read_wait_cycles=%0d write_wait_cycles=%0d",
                 frame+1, layer, $time-start_time,
                 r_words_read[core] + r_words_read[core+1] - reads, words,
                 r_wait_read[core] + r_wait_read[core+1] - read_wait,
                 r_wait_write[core] + r_wait_write[core+1] - write_wait);
        r_run[stage] = 1'b0;
    endtask

    initial begin : Run
        int base;
        string stem;
        if ($value$plusargs("FRAMES=%d", r_frames) && (r_frames < 1 || r_frames > 4))
            $fatal(1, "FRAMES must be in 1..4");
        r_check_reference = $value$plusargs("REFERENCE_DIR=%s", r_reference_dir);
        foreach (r_bank[stage]) begin
            r_bank[stage] = '0;
            r_read_offset[stage] = '0;
            r_write_offset[stage] = '0;
            r_stage_sum[stage] = '0;
        end
        foreach (r_wait_read[core]) begin
            r_wait_read[core] = 0;
            r_wait_write[core] = 0;
            r_words_read[core] = 0;
            r_words_write[core] = 0;
        end
        $readmemh("input_img.mem", r_om0, INPUT_BASE, INPUT_BASE+227*227*3-1);
        for (int layer = 1; layer <= 5; layer++) begin
            stem = $sformatf("conv%0d", layer);
            base = READ_BASE[layer];
            if (layer <= 2) begin
                $readmemh({stem, "_weight.mem"}, r_om0, base+WEIGHT_BASE[layer],
                          base+WEIGHT_BASE[layer]+WEIGHT_WORDS[layer]-1);
                $readmemh({stem, "_bias.mem"}, r_om0, base+BIAS_BASE[layer],
                          base+BIAS_BASE[layer]+FILTERS[layer]-1);
            end else begin
                $readmemh({stem, "_weight.mem"}, r_om1, base+WEIGHT_BASE[layer],
                          base+WEIGHT_BASE[layer]+WEIGHT_WORDS[layer]-1);
                $readmemh({stem, "_bias.mem"}, r_om1, base+BIAS_BASE[layer],
                          base+BIAS_BASE[layer]+FILTERS[layer]-1);
            end
            if (r_check_reference)
                $readmemh({r_reference_dir, "/", stem, "/", stem, "_feature_map.mem"},
                          r_expected, (layer-1)*MAX_OUTPUT,
                          (layer-1)*MAX_OUTPUT+SIDE[layer]*SIDE[layer]*FILTERS[layer]-1);
        end
        repeat (4) @(negedge r_master_clk);
        r_rst_n = 1'b1;
        fork
            begin : Producer
                for (int frame = 0; frame < r_frames; frame++) begin
                    r_frame_begin[frame] = $time;
                    r_stage_begin[0] = $time;
                    run_layer(0, 1, frame);
                    prepare_input(1, frame);
                    while (r_slot_frame[frame%2] != -1) @(negedge r_master_clk);
                    run_layer(0, 2, frame);
                    r_stage_sum[0] += $time-r_stage_begin[0];
                    r_slot_frame[frame%2] = frame;
                end
            end
            begin : Consumer
                for (int frame = 0; frame < r_frames; frame++) begin
                    while (r_slot_frame[frame%2] != frame) @(negedge r_master_clk);
                    r_stage_begin[1] = $time;
                    prepare_input(2, frame);
                    r_slot_frame[frame%2] = -1;
                    run_layer(1, 3, frame);
                    prepare_input(3, frame);
                    run_layer(1, 4, frame);
                    prepare_input(4, frame);
                    run_layer(1, 5, frame);
                    r_stage_sum[1] += $time-r_stage_begin[1];
                    r_frame_end[frame] = $time;
                    $display("FRAME frame=%0d latency_ns=%0d finish_ns=%0d",
                             frame+1, r_frame_end[frame]-r_frame_begin[frame],
                             r_frame_end[frame]-r_frame_begin[0]);
                end
            end
        join
        $display("CHAIN_PASS frames=%0d stage0_ns=%0d stage1_ns=%0d e2e_ns=%0d reference=%0d",
                 r_frames, r_stage_sum[0], r_stage_sum[1],
                 r_frame_end[r_frames-1]-r_frame_begin[0], r_check_reference);
        $finish;
    end

    initial begin
        #250ms;
        $fatal(1, "2-2 timeout run=%b done=%b bank0=%0d bank1=%0d",
               r_run, w_done, r_bank[0], r_bank[1]);
    end
endmodule
