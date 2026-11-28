`timescale 1ns/1ps

module softshell_tb;
    bit clk, ddr_clk, pcie_clk;
    always #5ns clk = !clk;
    always #2ns ddr_clk = !ddr_clk;
    always #3ns pcie_clk = !pcie_clk;
    bit reset = 1, ddr_reset = 1, pcie_reset = 1;
    wire reg_read, reg_write, reg_rvalid;
    wire [17:0] reg_addr;
    wire [63:0] reg_wdata, reg_rdata;
    wire [31:0] role_status;
    wire amm_ready, amm_readdatavalid, amm_read, amm_write;
    wire [25:0] amm_address;
    wire [6:0] amm_burstcount;
    wire [63:0] amm_byteenable;
    wire [511:0] amm_readdata, amm_writedata;
    wire rdreq, wrreq, afull;
    wire [63:0] rdaddr, wraddr;
    wire [25:0] rdbytes, wrbytes;
    wire [255:0] wrdata;
    bit rdack, wrack, rx_push, tx_pop, wrdone;
    logic [255:0] rx_data = '0;
    logic [511:0] dma_source [0:8191];

    SoftShell shell (
        .pcie_refclk(pcie_clk), .pcie_pinrst_n(!pcie_reset), .nic_refclk(1'b0), .tor_refclk(1'b0),
        .clk_100(clk), .rst_100(reset),
        .asl_id_out(), .asl_version_out(), .asl_status_out(), .role_id_out(), .role_version_out(),
        .role_status_out(role_status),
        .aslregA_read_in(reg_read), .aslregA_write_in(reg_write), .aslregA_addr_in(reg_addr),
        .aslregA_wrdata_in(reg_wdata), .aslregA_rddata_out(reg_rdata), .aslregA_rdvalid_out(reg_rvalid),
        .aslregB_read_in(1'b0), .aslregB_write_in(1'b0), .aslregB_addr_in(18'b0),
        .aslregB_wrdata_in(64'b0), .aslregB_rddata_out(), .aslregB_rdvalid_out(),
        .shellreg_read_out(), .shellreg_write_out(), .shellreg_addr_out(), .shellreg_wrdata_out(),
        .shellreg_rddata_in(64'b0), .shellreg_rdvalid_in(1'b0), .use_asl_network_out(),
        .asl_network_active_in(1'b0), .nic_clk(1'b0), .nic_rst(1'b1), .tor_clk(1'b0), .tor_rst(1'b1),
        .nic_rx_in('0), .tor_rx_in('0), .nic_rx_valid_in(1'b0), .nic_rx_error_in(1'b0),
        .nic_rx_fcs_error_in(1'b0), .nic_rx_fcs_valid_in(1'b0), .tor_rx_valid_in(1'b0),
        .tor_rx_error_in(1'b0), .tor_rx_fcs_error_in(1'b0), .tor_rx_fcs_valid_in(1'b0),
        .nic_tx_out(), .tor_tx_out(), .nic_tx_valid_out(), .tor_tx_valid_out(),
        .nic_tx_ready_in(1'b0), .tor_tx_ready_in(1'b0),
        .ammA_clk(ddr_clk), .ammA_rst(ddr_reset), .ammA_ready_in(amm_ready),
        .ammA_read_out(amm_read), .ammA_write_out(amm_write), .ammA_address_out(amm_address),
        .ammA_readdata_in(amm_readdata), .ammA_writedata_out(amm_writedata),
        .ammA_burstcount_out(amm_burstcount), .ammA_byteenable_out(amm_byteenable),
        .ammA_readdatavalid_in(amm_readdatavalid),
        .ammB_clk(ddr_clk), .ammB_rst(ddr_reset), .ammB_ready_in(1'b0),
        .ammB_read_out(), .ammB_write_out(), .ammB_address_out(), .ammB_readdata_in('0),
        .ammB_writedata_out(), .ammB_burstcount_out(), .ammB_byteenable_out(), .ammB_readdatavalid_in(1'b0),
        .pcieA_clk(pcie_clk), .pcieA_rst(pcie_reset), .pcieB_clk(pcie_clk), .pcieB_rst(1'b1),
        .pcieA_intreq_out(), .pcieB_intreq_out(), .pcieA_intmsi_out(), .pcieB_intmsi_out(),
        .pcieA_intack_in(1'b0), .pcieB_intack_in(1'b0), .pcieA_intmax_in('0), .pcieB_intmax_in('0),
        .pcieA_intaux_out(), .pcieB_intaux_out(), .pcieA_intaux_read_in(1'b0), .pcieB_intaux_read_in(1'b0),
        .pcieA_wrreq_out(wrreq), .pcieB_wrreq_out(), .pcieA_wrack_in(wrack), .pcieB_wrack_in(1'b0),
        .pcieA_wrbytes_out(wrbytes), .pcieB_wrbytes_out(), .pcieA_wraddr_out(wraddr), .pcieB_wraddr_out(),
        .pcieA_wrdata_out(wrdata), .pcieB_wrdata_out(), .pcieA_wrdata_rden_in(tx_pop), .pcieA_wrdone_in(wrdone),
        .pcieB_wrdata_rden_in(1'b0), .pcieB_wrdone_in(1'b0),
        .pcieA_rdreq_out(rdreq), .pcieB_rdreq_out(), .pcieA_rdack_in(rdack), .pcieB_rdack_in(1'b0),
        .pcieA_rdbytes_out(rdbytes), .pcieB_rdbytes_out(), .pcieA_rdaddr_out(rdaddr), .pcieB_rdaddr_out(),
        .pcieA_rddata_in(rx_data), .pcieB_rddata_in('0), .pcieA_rddata_wren_in(rx_push),
        .pcieB_rddata_wren_in(1'b0), .pcieA_rddata_afull_out(afull), .pcieB_rddata_afull_out()
    );
    billet_fixture tb (
        .clk, .reset, .ddr_clk, .ddr_reset, .reg_read, .reg_write, .reg_addr, .reg_wdata, .reg_rdata, .reg_rvalid,
        .amm_ready, .amm_readdatavalid, .amm_readdata, .amm_read, .amm_write, .amm_address, .amm_burstcount,
        .amm_byteenable, .amm_writedata, .candidate(shell.role.candidate_valid), .scored(shell.role.score_valid),
        .published(role_status[4])
    );

    int role_rx_beats;
    bit trace_cancelled_rx;
    always @(posedge clk) begin
        if (!reset && shell.rx_valid && shell.rx_ready) begin
            role_rx_beats++;
            if (trace_cancelled_rx)
                $display("BILLET-TRACE post-reset Role RX data=%032h keep=%04h last=%b",
                         shell.rx_data, shell.rx_keep, shell.rx_last);
        end
        if (!reset && shell.cpl_ready !== 1)
            $fatal(1, "Role deasserted DMA completion readiness");
    end

    function automatic int transaction_bytes(input logic [63:0] addr, input int remaining);
        int page_left, max_bytes;
        page_left = 4096 - int'(addr[11:0]);
        max_bytes = page_left < 128 ? page_left : 128;
        return remaining < max_bytes ? remaining : max_bytes;
    endfunction

    task automatic native_ack(input bit write, input logic [63:0] address, input int count);
        do begin @(negedge pcie_clk); #1ps; end while (!(write ? wrreq : rdreq));
        repeat (5) begin
            if (write ? (!wrreq || wraddr !== address || wrbytes !== 26'(count)) :
                        (!rdreq || rdaddr !== address || rdbytes !== 26'(count)))
                $fatal(1, "Native request changed under delayed ack: write=%b expected addr=%h bytes=%d, got addr=%h bytes=%d",
                       write, address, count, write ? wraddr : rdaddr, write ? wrbytes : rdbytes);
            @(negedge pcie_clk); #1ps;
        end
        {wrack, rdack} = write ? 2'b10 : 2'b01;
        @(negedge pcie_clk); #1ps;
        {wrack, rdack} = '0;
    endtask

    task automatic native_rx(input logic [255:0] beat, input bit active);
        @(negedge pcie_clk); #1ps;
        rx_data = beat;
        do begin @(negedge pcie_clk); #1ps; end while (active && afull);
        rx_push = 1;
        @(negedge pcie_clk); #1ps;
        rx_push = 0;
    endtask

    task automatic start_load(input logic [63:0] dest, host_addr, input int length);
        tb.write_reg(9, dest);
        tb.write_reg(10, host_addr);
        tb.write_reg(11, 64'(length));
        tb.write_reg(3, 5);
    endtask

    task automatic reset_partial_load(input logic [63:0] dest, host_addr, input int length, input bit crossed);
        int writes_before, rx_before, prefix_beats;
        logic [63:0] status;
        writes_before = tb.writes;
        rx_before = role_rx_beats;
        prefix_beats = crossed ? 2 : 0;
        start_load(dest, host_addr, length);
        native_ack(0, host_addr, 64);
        native_rx(256'hf123_dead_beef, 1);
        if (crossed)
            wait (role_rx_beats == rx_before + prefix_beats);
        @(negedge pcie_clk); #1ps;
        if (role_rx_beats != rx_before + prefix_beats)
            $fatal(1, "Reset missed the intended partial-RX phase");
        pcie_reset = 1;
        trace_cancelled_rx = 1;
        repeat (12) @(negedge clk);
        @(negedge pcie_clk);
        #1ps;
        rx_data = '1;
        pcie_reset = 0;
        @(negedge pcie_clk); #1ps;
        if (!afull)
            $fatal(1, "Native link accepted traffic before synchronous reset release");
        rx_push = 1;
        @(negedge pcie_clk); #1ps;
        rx_push = 0;
        tb.finish_command(0, 1);
        repeat (12) @(negedge clk);
        tb.read_reg(2, status);
        trace_cancelled_rx = 0;
        if (tb.writes != writes_before)
            $fatal(1, "Cancelled DMA prefix or post-reset residue committed to DDR");
        if (role_rx_beats != rx_before + prefix_beats)
            $display("BILLET-TRACE cancelled RX crossed=%b extra_beats=%0d role_abort=%b native_fault=%b status=%h",
                     crossed, role_rx_beats-rx_before-prefix_beats, shell.role_abort,
                     shell.pcie_a_dma.native_fault, status);
        tb.wait_links(1);
        tb.no_result();
    endtask

    task automatic transfer_corpus(input int i);
        localparam logic [63:0] HOST_BASE = 64'h1fc0;
        int n, length, chunk, writes_before, beat_index, transactions;
        logic [63:0] dest, host_addr;
        n = int'(tb.field(i, 2));
        length = 64 * (((tb.field(i, 3) & 1) != 0 ? n : (n+1)/2) + (n+3)/4);
        dest = tb.field(i, 0) << 6;
        if (length <= 64 || length > 512*1024)
            $fatal(1, "Expected a split DMA corpus within the admitted slice limit");
        $readmemh("inputs/dma.hex", dma_source, 0, length/64-1);
        for (int crossing = 0; crossing < 2; crossing++)
            reset_partial_load(dest, HOST_BASE, length, crossing != 0);
        $display("BILLET-PROBE dma_reset_partial_rx_and_residue");

        writes_before = tb.writes;
        tb.pause_requests = 1;
        start_load(dest, HOST_BASE, length);
        for (int offset = 0; offset < length; offset += chunk) begin
            host_addr = HOST_BASE + 64'(offset);
            chunk = transaction_bytes(host_addr, length-offset);
            native_ack(0, host_addr, chunk);
            transactions++;
            for (int j = 0; j < chunk; j += 32) begin
                beat_index = (offset+j)/32;
                native_rx(dma_source[beat_index/2][(beat_index%2)*256+:256], 1);
            end
            if (offset == 0) begin
                wait (amm_write && !amm_ready);
                repeat (10) @(negedge clk);
                #1ps;
                if (tb.writes != writes_before)
                    $fatal(1, "DMA write bypassed DDR backpressure");
                tb.pause_requests = 0;
            end
        end
        tb.finish_command(0, 0);
        if (tb.writes != writes_before + length/64 || transactions < 2)
            $fatal(1, "Wrong DMA ingress DDR write count or missing page split");
        for (int j = 0; j < length/64; j++)
            if (tb.memory[int'(dest >> 6)+j] !== dma_source[j])
                $fatal(1, "DMA ingress differed at DDR byte offset %d", 64*j);
        $display("BILLET-TRANSFER ingress %0d %0d", length, transactions);
    endtask

    task automatic export_result(input int i);
        localparam logic [63:0] HOST_BASE = 64'h7fc0;
        int chunk, transactions;
        logic [63:0] value;
        logic [1151:0] result;
        logic [255:0] expected;
        for (int j = 0; j < 18; j++) begin
            tb.read_reg(128+j, value);
            if (value !== tb.field(i, 46+j))
                $fatal(1, "Wrong snapshot before DMA export");
            result[j*64+:64] = value;
        end
        tb.write_reg(10, HOST_BASE);
        tb.write_reg(3, 6);
        for (int offset = 0; offset < 144; offset += chunk) begin
            chunk = transaction_bytes(HOST_BASE + 64'(offset), 144-offset);
            native_ack(1, HOST_BASE + 64'(offset), chunk);
            transactions++;
            for (int j = 0; j < chunk; j += 32) begin
                expected = '0;
                for (int k = 0; k < 32 && j+k < chunk; k++)
                    expected[k*8+:8] = result[(offset+j+k)*8+:8];
                repeat (3) begin
                    @(negedge pcie_clk); #1ps;
                    if (wrdata !== expected)
                        $fatal(1, "DMA egress mismatch or unstable output at byte %0d: got=%h expected=%h",
                               offset+j, wrdata, expected);
                end
                $display("BILLET-EGRESS %0d %064h", offset+j, wrdata);
                tx_pop = 1;
                @(negedge pcie_clk); #1ps;
                tx_pop = 0;
            end
            repeat (4) @(negedge pcie_clk);
            #1ps;
            wrdone = 1;
            @(negedge pcie_clk); #1ps;
            wrdone = 0;
        end
        tb.finish_command(1, 0);
        if (transactions != 2)
            $fatal(1, "DMA egress did not split at the 4 KiB boundary");
        $display("BILLET-TRANSFER egress 144 %0d", transactions);
    endtask

    task automatic sticky_fault;
        logic [63:0] status;
        int writes_before;
        writes_before = tb.writes;
        native_rx(256'habad_1dea, 0);
        do tb.read_reg(2, status); while (status[3]);
        tb.write_reg(3, 5);
        tb.finish_command(0, 1);
        if (rdreq || wrreq || tb.writes != writes_before)
            $fatal(1, "Sticky native PCIe fault did not prevent new work");
        @(negedge pcie_clk); #1ps;
        pcie_reset = 1;
        repeat (8) @(negedge pcie_clk);
        #1ps;
        pcie_reset = 0;
        tb.wait_links(1);
        $display("BILLET-PROBE dma_sticky_fault_recovery");
    endtask

    initial begin
        bit transferred;
        wait (tb.loaded);
        repeat (8) @(negedge clk);
        #1ps;
        reset = 0;
        ddr_reset = 0;
        pcie_reset = 0;
        repeat (4) @(negedge clk);
        tb.wait_links(1);
        for (int i = 0; i < tb.case_count; i++) begin
            if ((tb.field(i, 5) & 4) != 0) begin
                transfer_corpus(i);
                tb.run_scan(i);
                export_result(i);
                sticky_fault();
                transferred = 1;
            end else
                tb.run_scan(i);
        end
        if (!transferred)
            $fatal(1, "Fixture omitted the physical-interface DMA model slice");
        $finish;
    end
endmodule
