`timescale 1ns/1ps

module retrieval_canary_tb;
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
    logic [63:0] patches [0:9*16-1];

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

    initial begin
        int reloads, writes_before;
        logic [63:0] address;
        logic [511:0] data;
        if (!$value$plusargs("reloads=%d", reloads) || reloads < 1 || reloads > 16)
            $fatal(1, "Invalid canary reload count");
        $readmemh("inputs/reload.hex", patches, 0, reloads*9-1);
        wait (tb.loaded);
        if (tb.case_count != 4)
            $fatal(1, "Canary requires four ordered scans");
        repeat (8) @(negedge clk);
        #1ps;
        reset = 0;
        ddr_reset = 0;
        repeat (4) @(negedge clk);
        #1ps;
        tb.wait_links(0);
        for (int i = 0; i < 3; i++)
            tb.run_scan(i);

        writes_before = tb.writes;
        for (int i = 0; i < reloads; i++) begin
            address = patches[i*9];
            tb.write_reg(9, address);
            for (int j = 0; j < 8; j++) begin
                data[j*64+:64] = patches[i*9+1+j];
                tb.write_reg(16+j, data[j*64+:64]);
            end
            tb.write_reg(3, 1);
            tb.finish_command(0, 0);
            if (tb.writes != writes_before+i+1 || tb.memory[int'(address >> 6)] !== data)
                $fatal(1, "Canary SoftReg reload failed at DDR byte address %h", address);
        end
        tb.no_result();
        $display("BILLET-RELOAD %0d", reloads);
        tb.run_scan(3);
        $finish;
    end
endmodule
