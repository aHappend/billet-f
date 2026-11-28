`timescale 1ns/1ps

module role_tb;
    bit clk, ddr_clk;
    always #5ns clk = !clk;
    always #2ns ddr_clk = !ddr_clk;
    bit reset = 1, ddr_reset = 1;
    wire reg_read, reg_write, reg_rvalid;
    wire [17:0] reg_addr;
    wire [63:0] reg_wdata, reg_rdata;
    wire [31:0] role_status;
    wire amm_ready, amm_readdatavalid, amm_read, amm_write;
    wire [25:0] amm_address;
    wire [6:0] amm_burstcount;
    wire [63:0] amm_byteenable;
    wire [511:0] amm_readdata, amm_writedata;

    vulcan_role dut (
        .clk, .reset, .reg_read, .reg_write, .reg_addr, .reg_wdata, .reg_rdata, .reg_rvalid,
        .role_id(), .role_version(), .role_status,
        .ddr_clk, .ddr_reset, .amm_ready, .amm_read, .amm_write, .amm_address, .amm_readdata,
        .amm_writedata, .amm_burstcount, .amm_byteenable, .amm_readdatavalid,
        .dma_cmd_ready(1'b1), .dma_cmd_valid(), .dma_cmd_write(), .dma_cmd_addr(), .dma_cmd_bytes(),
        .dma_cpl_valid(1'b0), .dma_cpl_error(1'b0), .dma_abort(1'b0), .dma_cpl_ready(),
        .dma_tx_valid(), .dma_tx_last(), .dma_tx_ready(1'b0), .dma_tx_data(), .dma_tx_keep(),
        .dma_rx_valid(1'b0), .dma_rx_last(1'b0), .dma_rx_ready(), .dma_rx_data(128'b0), .dma_rx_keep(16'b0)
    );
    billet_fixture tb (
        .clk, .reset, .ddr_clk, .ddr_reset, .reg_read, .reg_write, .reg_addr, .reg_wdata, .reg_rdata, .reg_rvalid,
        .amm_ready, .amm_readdatavalid, .amm_readdata, .amm_read, .amm_write, .amm_address, .amm_burstcount,
        .amm_byteenable, .amm_writedata, .candidate(dut.candidate_valid), .scored(dut.score_valid),
        .published(role_status[4])
    );

    task automatic rejected_config;
        int starts_before, writes_before;
        starts_before = tb.starts;
        writes_before = tb.writes;
        tb.write_reg(3, 2);
        tb.finish_command(0, 1);
        tb.no_result();
        if (tb.starts != starts_before || tb.writes != writes_before)
            $fatal(1, "Rejected scan issued DDR traffic");
    endtask

    task automatic staged_write;
        logic [511:0] payload;
        int writes_before;
        payload = 512'h00590ed271db85024098765431fedc7e8d0b5968723decafb750a1c436e95287_d34a2b152690358744529876b3cfa2d10f3758ade7acbe519c7d0e19432c5b61;
        writes_before = tb.writes;
        tb.write_reg(9, 64'd128);
        for (int i = 0; i < 8; i++)
            tb.write_reg(16+i, payload[i*64+:64]);
        tb.pause_requests = 1;
        tb.write_reg(3, 1);
        wait (amm_write);
        repeat (8) @(negedge clk);
        #1ps;
        if (tb.writes != writes_before)
            $fatal(1, "DDR write completed while waitrequest was asserted");
        tb.pause_requests = 0;
        tb.finish_command(0, 0);
        if (tb.writes != writes_before+1 || tb.memory[2] !== payload)
            $fatal(1, "SoftReg staged word failed to commit all 64 bytes");
        $display("BILLET-PROBE softreg_full_write");
    endtask

    task automatic faults(input int i);
        logic [63:0] status;
        int started;
        tb.configure(i);
        for (int k = 0; k < 5; k++) begin
            case (k)
                0: tb.write_reg(4, (tb.field(i, 0) << 6) + 32);
                1: tb.write_reg(4, tb.field(i, 1) << 6);
                2: tb.write_reg(4, 64'h75ff_ffc0);
                3: tb.write_reg(4, (64'h1 << 32) | (tb.field(i, 0) << 6));
                4: tb.write_reg(6, 64'h1_0000_0000 | tb.field(i, 2));
            endcase
            rejected_config();
            tb.write_reg(4, tb.field(i, 0) << 6);
        end
        $display("BILLET-PROBE invalid_geometry");

        tb.configure(i);
        for (int k = 0; k < 3; k++) begin
            tb.pause_returns = 1;
            started = tb.starts;
            tb.write_reg(3, 2);
            wait (tb.starts > started);
            @(negedge clk); #1ps;
            if (k == 2) begin
                ddr_reset = 1;
                repeat (8) @(negedge clk);
                #1ps;
                ddr_reset = 0;
            end else begin
                if (k == 0)
                    tb.write_reg(3, 3);
                else
                    tb.write_reg(8, 64'hffff_ffff);
                tb.read_reg(2, status);
                if (!status[0] || status[1] || status[4] || status[15:8] == 0 ||
                    tb.enqueued <= tb.returned)
                    $fatal(1, "Role did not stay busy while draining a cancelled read: %h", status);
                tb.no_result();
            end
            tb.pause_returns = 0;
            tb.finish_command(0, 1);
            tb.no_result();
            if (tb.enqueued != tb.returned)
                $fatal(1, "Role retired a scan with outstanding native reads");
            tb.wait_links(0);
        end
        $display("BILLET-PROBE abort_busy_write_and_ddr_reset");

        tb.pause_requests = 1;
        tb.pause_returns = 1;
        started = tb.starts;
        tb.write_reg(3, 2);
        wait (amm_read && !amm_ready);
        @(negedge clk); #1ps;
        reset = 1;
        repeat (8) @(negedge clk);
        #1ps;
        reset = 0;
        repeat (5) @(negedge clk);
        #1ps;
        tb.pause_requests = 0;
        wait (tb.starts > started);
        tb.read_reg(2, status);
        if (status[4] || status[2] || tb.enqueued <= tb.returned)
            $fatal(1, "Role reopened DDR before the previous ownership epoch drained: %h", status);
        tb.pause_returns = 0;
        tb.wait_links(0);
        tb.no_result();
        $display("BILLET-PROBE role_reset_with_stalled_avalon");
    endtask

    initial begin
        bit exercised;
        wait (tb.loaded);
        repeat (8) @(negedge clk);
        #1ps;
        reset = 0;
        ddr_reset = 0;
        repeat (4) @(negedge clk);
        tb.wait_links(0);
        rejected_config();
        $display("BILLET-PROBE incomplete_query");
        staged_write();
        for (int i = 0; i < tb.case_count; i++) begin
            if (!exercised && tb.field(i, 2) > 4) begin
                faults(i);
                exercised = 1;
            end
            tb.run_scan(i);
        end
        if (!exercised)
            $fatal(1, "Fixture omitted the nonempty recovery scan");
        $finish;
    end
endmodule
