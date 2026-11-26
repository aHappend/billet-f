`timescale 1ns/1ps
import ShellTypes::*;

module tb_shell;
    logic clk = 0, dclk = 0, pclk = 0;
    always #5 clk = ~clk;
    always #7 dclk = ~dclk;
    always #11 pclk = ~pclk;
    logic reset = 1, dreset = 1, preset = 1;
    logic sr_read = 0, sr_write = 0, b_read = 0;
    logic [17:0] sr_address = 0;
    logic [63:0] sr_wdata = 0;
    wire [63:0] sr_rdata, b_rdata;
    wire sr_rvalid, b_rvalid;
    wire [31:0] role_id, role_version, role_status, asl_id, asl_version, asl_status;
    logic dready = 0, dvalid = 0;
    logic [511:0] drdata = 0;
    wire dread, dwrite, b_dread, b_dwrite;
    wire [25:0] daddress;
    wire [511:0] dwdata;
    wire [63:0] dmask;
    wire [6:0] dburst;
    wire pread, pwrite, pfull, b_pread, b_pwrite, b_pfull, p_int, b_p_int;
    wire [63:0] praddress, pwaddress;
    wire [25:0] prbytes, pwbytes;
    wire [255:0] pwdata;
    logic prack = 0, pwack = 0, prvalid = 0, pwtake = 0, pwdone = 0;
    logic [255:0] prdata = 0;
    wire shell_read, shell_write, network, nt, tt;

    SoftShell shell (
        .pcie_refclk(pclk), .pcie_pinrst_n(!preset), .nic_refclk(clk), .tor_refclk(clk),
        .clk_100(clk), .rst_100(reset), .asl_id_out(asl_id), .asl_version_out(asl_version),
        .asl_status_out(asl_status), .role_id_out(role_id), .role_version_out(role_version),
        .role_status_out(role_status),
        .aslregA_read_in(sr_read), .aslregA_write_in(sr_write), .aslregA_addr_in(sr_address),
        .aslregA_wrdata_in(sr_wdata), .aslregA_rddata_out(sr_rdata), .aslregA_rdvalid_out(sr_rvalid),
        .aslregB_read_in(b_read), .aslregB_write_in(1'b1), .aslregB_addr_in(sr_address),
        .aslregB_wrdata_in(sr_wdata), .aslregB_rddata_out(b_rdata), .aslregB_rdvalid_out(b_rvalid),
        .shellreg_read_out(shell_read), .shellreg_write_out(shell_write),
        .shellreg_rddata_in('1), .shellreg_rdvalid_in(1'b1), .use_asl_network_out(network),
        .asl_network_active_in(1'b1), .nic_clk(clk), .nic_rst(reset), .tor_clk(clk), .tor_rst(reset),
        .nic_rx_in('0), .tor_rx_in('0), .nic_rx_valid_in(1'b1), .nic_rx_error_in(1'b0),
        .nic_rx_fcs_error_in(1'b0), .nic_rx_fcs_valid_in(1'b1),
        .tor_rx_valid_in(1'b1), .tor_rx_error_in(1'b0), .tor_rx_fcs_error_in(1'b0),
        .tor_rx_fcs_valid_in(1'b1), .nic_tx_valid_out(nt), .tor_tx_valid_out(tt),
        .nic_tx_ready_in(1'b1), .tor_tx_ready_in(1'b1),
        .ammA_clk(dclk), .ammA_rst(dreset), .ammA_ready_in(dready), .ammA_read_out(dread),
        .ammA_write_out(dwrite), .ammA_address_out(daddress), .ammA_readdata_in(drdata),
        .ammA_writedata_out(dwdata), .ammA_burstcount_out(dburst), .ammA_byteenable_out(dmask),
        .ammA_readdatavalid_in(dvalid),
        .ammB_clk(dclk), .ammB_rst(dreset), .ammB_ready_in(1'b1), .ammB_readdata_in('1),
        .ammB_readdatavalid_in(1'b1), .ammB_read_out(b_dread), .ammB_write_out(b_dwrite),
        .pcieA_clk(pclk), .pcieA_rst(preset), .pcieB_clk(pclk), .pcieB_rst(preset),
        .pcieA_intreq_out(p_int), .pcieB_intreq_out(b_p_int),
        .pcieA_intack_in(1'b0), .pcieB_intack_in(1'b0), .pcieA_intmax_in('0),
        .pcieB_intmax_in('0), .pcieA_intaux_read_in(1'b0), .pcieB_intaux_read_in(1'b0),
        .pcieA_wrreq_out(pwrite), .pcieA_wrack_in(pwack), .pcieA_wraddr_out(pwaddress),
        .pcieA_wrbytes_out(pwbytes), .pcieA_wrdata_out(pwdata), .pcieA_wrdata_rden_in(pwtake),
        .pcieA_wrdone_in(pwdone), .pcieA_rdreq_out(pread), .pcieA_rdack_in(prack),
        .pcieA_rdbytes_out(prbytes), .pcieA_rdaddr_out(praddress), .pcieA_rddata_in(prdata),
        .pcieA_rddata_wren_in(prvalid), .pcieA_rddata_afull_out(pfull),
        .pcieB_wrreq_out(b_pwrite), .pcieB_rdreq_out(b_pread), .pcieB_rddata_afull_out(b_pfull),
        .pcieB_wrack_in(1'b1), .pcieB_wrdata_rden_in(1'b1), .pcieB_wrdone_in(1'b1),
        .pcieB_rdack_in(1'b1), .pcieB_rddata_in('1), .pcieB_rddata_wren_in(1'b1)
    );

    localparam logic [63:0] DDR_IN = 64'h1000, DDR_OUT = 64'h8000;
    localparam logic [63:0] DMA_IN = 64'h1234_5678_0000, DMA_OUT = 64'hfedc_abcd_0000;
    localparam logic [15:0] GUARD = 16'h5aa7;
    int observed_reads, observed_writes, observed_pr, observed_pw, rx_frames, tx_frames;
    int rx_half = 0, tx_half = 0;
    logic [15:0] coefficients[32], samples[256], expected[256];
    int count, activity_fd;
    string vector_id = "initial";

    task automatic require(input bit ok, input string what);
        if (!ok) $fatal(1, "BILLET_PROTOCOL shell case=%s: %s", vector_id, what);
    endtask

    task automatic compare(input logic [15:0] want, got, input string path, input int i);
        if (got !== want)
            $fatal(1, "BILLET_MISMATCH path=%s case=%s sample=%0d expected=%04x observed=%04x",
                   path, vector_id, i, want, got);
    endtask

    always @(posedge dclk) begin
        if (!dreset && dready && dread) observed_reads++;
        if (!dreset && dready && dwrite) observed_writes++;
    end
    always @(posedge pclk) begin
        if (!preset && pread && prack) observed_pr++;
        if (!preset && pwrite && pwack) observed_pw++;
    end
    always @(posedge clk) begin
        if (!reset) begin
            require(!b_dread && !b_dwrite && !b_pread && !b_pwrite && b_pfull &&
                    !p_int && !b_p_int && !shell_read && !shell_write && !network && !nt && !tt,
                    "unused channel active");
            require(shell.cpl_ready, "completion ready depended on reset/fault signal");
        end
        if (reset || shell.role_abort) begin
            rx_half = 0;
            tx_half = 0;
        end else begin
            if (shell.rx_valid && shell.rx_ready) begin
                require(shell.rx_keep == '1 && shell.rx_last == (rx_half == 1), "RX half/keep/last");
                if (rx_half == 1) rx_frames++;
                rx_half = 1 - rx_half;
            end
            if (shell.tx_valid && shell.tx_ready) begin
                require(shell.tx_keep == '1 && shell.tx_last == (tx_half == 1), "TX half/keep/last");
                if (tx_half == 1) tx_frames++;
                tx_half = 1 - tx_half;
            end
        end
    end

    task automatic read_reg(input int address, output logic [63:0] value);
        @(negedge clk);
        sr_address = 18'(address);
        sr_read = 1;
        sr_write = 0;
        #1;
        require(!sr_rvalid, "read valid asserted before the registered edge");
        @(posedge clk); #1;
        require(sr_rvalid, $sformatf("missing registered read at index %0h", address));
        value = sr_rdata;
        @(negedge clk);
        sr_read = 0;
        @(posedge clk); #1;
        require(!sr_rvalid && sr_rdata == 0, "registered read did not end");
    endtask

    task automatic write_reg(input int address, input logic [63:0] value);
        @(negedge clk);
        sr_address = 18'(address);
        sr_wdata = value;
        sr_write = 1;
        sr_read = 0;
        @(posedge clk); #1;
        require(!sr_rvalid, "write produced a read response");
        @(negedge clk);
        sr_write = 0;
    endtask

    task automatic reg_is(input int address, input logic [63:0] want);
        logic [63:0] got;
        read_reg(address, got);
        require(got == want, $sformatf("reg[%0h] expected=%016h observed=%016h", address, want, got));
    endtask

    task automatic status_is(input logic [63:0] mask, want);
        logic [63:0] got;
        read_reg(2, got);
        require((got & mask) == want,
                $sformatf("status mask=%016h expected=%016h observed=%016h", mask, want, got));
    endtask

    task automatic poll(input logic [63:0] mask, want);
        logic [63:0] got;
        for (int i = 0; i < 250; i++) begin
            read_reg(2, got);
            if ((got & mask) == want) return;
        end
        $fatal(1, "BILLET_PROTOCOL shell case=%s: timed out mask=%016h expected=%016h observed=%016h",
               vector_id, mask, want, got);
    endtask

    task automatic abort_role;
        write_reg(3, 64'd3); // Start and abort together: abort wins.
        repeat (12) @(negedge clk);
        status_is(64'hffff_ffff_0000_00df, 0);
        reg_is(15, 0);
    endtask

    task automatic program_bank;
        for (int i = 31; i >= 0; i--) begin
            poll(64'h24, 64'h20);
            write_reg(9, (64'(i) << 16) | {48'b0, coefficients[i]});
        end
        poll(64'hc4, 64'hc0);
        write_reg(3, 8);
        poll(64'h44, 0);
    endtask

    task automatic start_job(input int path, length, input logic [63:0] src, dst);
        write_reg(4, (64'(path) << 32) | 64'(length));
        if (path != 0) begin
            write_reg(path == 1 ? 5 : 7, src);
            write_reg(path == 1 ? 6 : 8, dst);
        end
        write_reg(3, 1);
    endtask

    task automatic job_done(input string path, input int length, dbeats, pbeats);
        logic [63:0] cycles;
        poll(7, 2);
        status_is(64'hffff_ffff_0000_0007, (64'(length) << 32) | 64'd2);
        read_reg(12, cycles);
        require(cycles >= 64'(length) * 33, "job cycle count shorter than computation");
        reg_is(13, 64'(dbeats));
        reg_is(14, 64'(pbeats));
        reg_is(15, 0);
        $display("BILLET_JOB path=%s case=%s cycles=%0d", path, vector_id, cycles);
    endtask

    task automatic soft_payload;
        logic [63:0] got;
        start_job(0, count, 0, 0);
        for (int i = 0; i < count; i++) begin
            poll(64'h15, 64'h11);
            write_reg(10, {48'd0, samples[i]});
            poll(64'h0d, 64'h09);
            if (i == count - 1) begin
                status_is(64'hffff_ffff_0000_000b, (64'(i) << 32) | 64'h09);
                repeat (6) @(negedge clk);
                status_is(64'hffff_ffff_0000_000b, (64'(i) << 32) | 64'h09);
            end
            read_reg(11, got);
            compare(expected[i], got[15:0], "softreg", i);
            require(got[63:16] == {48{got[15]}}, "SoftReg output not sign extended");
        end
        job_done("softreg", count, 0, 0);
    endtask

    task automatic wait_ddr(input bit writing, input logic [25:0] address, input logic [63:0] mask);
        // A 32-lane write can follow more than 1,000 role cycles of serial FIR.
        for (int retry = 0; retry < 1200; retry++) begin
            @(negedge dclk); #1;
            if (dread || dwrite) begin
                require(dwrite == writing && dread != writing, "DDR operation order");
                repeat (4) begin
                    require(!dready && daddress == address && dburst == 1 && dmask == mask &&
                            dwrite == writing && dread != writing, "DDR stalled descriptor unstable");
                    @(negedge dclk); #1;
                end
                return;
            end
        end
        $fatal(1, "BILLET_PROTOCOL shell case=%s: DDR request watchdog", vector_id);
    endtask

    task automatic ddr_payload(input logic [63:0] src, dst);
        int n, lanes;
        logic [511:0] read_beat, captured, stored;
        logic [63:0] mask;
        start_job(1, count, src, dst);
        for (int i = 0; i < count; i += 32) begin
            n = i / 32;
            lanes = count - i < 32 ? count - i : 32;
            mask = '1 >> (64 - 2*lanes);
            wait_ddr(0, 26'((src >> 6) + 64'(n)), '1);
            for (int lane = 0; lane < 32; lane++)
                read_beat[16*lane +: 16] = lane < lanes ? samples[i+lane] : GUARD;
            dready = 1;
            dvalid = (count + n) % 2 == 0;
            // Avalon guarantees the read payload only on the valid edge.
            drdata = dvalid ? read_beat : ~read_beat;
            @(negedge dclk);
            dready = 0;
            if (!dvalid) begin
                repeat (5) begin
                    @(negedge dclk); #1;
                    require(!dread && !dwrite, "DDR output issued before delayed read-valid");
                end
                drdata = read_beat;
                dvalid = 1;
                @(negedge dclk);
            end
            dvalid = 0;
            drdata = ~read_beat;
            wait_ddr(1, 26'((dst >> 6) + 64'(n)), mask);
            captured = dwdata;
            repeat (3) begin
                @(negedge dclk); #1;
                require(dwrite && daddress == 26'((dst >> 6) + 64'(n)) &&
                        dmask == mask && dwdata == captured, "DDR write payload unstable under stall");
            end
            status_is(3, 1);
            @(negedge dclk);
            dready = 1;
            @(posedge dclk);
            stored = {32{GUARD}};
            for (int byte_index = 0; byte_index < 64; byte_index++)
                if (dmask[byte_index]) stored[8*byte_index +: 8] = dwdata[8*byte_index +: 8];
            @(negedge dclk);
            dready = 0;
            for (int lane = 0; lane < 32; lane++)
                compare(lane < lanes ? expected[i+lane] : GUARD, stored[16*lane +: 16], "ddr", i+lane);
        end
        job_done("ddr", count, 2*((count+31)/32), 0);
    endtask

    task automatic wait_dma(input bit writing, input logic [63:0] address);
        for (int retry = 0; retry < 600; retry++) begin
            @(negedge pclk); #1;
            if (pread || pwrite) begin
                repeat (4) begin
                    require(pwrite == writing && pread != writing &&
                            (writing ? pwaddress : praddress) == address &&
                            (writing ? pwbytes : prbytes) == 32, "PCIe stalled descriptor/order/size");
                    @(negedge pclk); #1;
                end
                return;
            end
        end
        $fatal(1, "BILLET_PROTOCOL shell case=%s: PCIe request watchdog", vector_id);
    endtask

    task automatic dma_payload;
        int n, lanes;
        logic [255:0] captured;
        start_job(2, count, DMA_IN, DMA_OUT);
        for (int i = 0; i < count; i += 16) begin
            n = i / 16;
            lanes = count - i < 16 ? count - i : 16;
            wait_dma(0, DMA_IN + 64'(32*n));
            for (int lane = 0; lane < 16; lane++)
                prdata[16*lane +: 16] = lane < lanes ? samples[i+lane] : GUARD;
            require(!pfull, "PCIe read buffer not usable");
            prack = 1;
            prvalid = (count + n) % 2 == 0;
            @(negedge pclk);
            prack = 0;
            if (!prvalid) begin
                repeat (5) begin
                    @(negedge pclk); #1;
                    require(!pwrite && !pfull, "PCIe write before delayed read data");
                end
                prvalid = 1;
                @(negedge pclk);
            end
            prvalid = 0;
            wait_dma(1, DMA_OUT + 64'(32*n));
            captured = pwdata;
            pwack = 1;
            @(negedge pclk);
            pwack = 0;
            repeat (3) begin
                @(negedge pclk); #1;
                require(pwdata == captured, "PCIe write payload changed before rden");
            end
            pwtake = 1;
            @(posedge pclk);
            captured = pwdata;
            @(negedge pclk);
            pwtake = 0;
            for (int lane = 0; lane < 16; lane++)
                compare(lane < lanes ? expected[i+lane] : 16'd0, captured[16*lane +: 16], "pcie", i+lane);
            status_is(3, 1);
            repeat (5) @(negedge pclk);
            status_is(3, 1);
            @(negedge pclk);
            pwdone = 1;
            @(negedge pclk);
            pwdone = 0;
        end
        job_done("pcie", count, 0, 4*((count+15)/16));
    endtask

    task automatic rejected(input int path, length, input logic [63:0] src, dst, error_code);
        int r, w, pr, pw;
        r = observed_reads;
        w = observed_writes;
        pr = observed_pr;
        pw = observed_pw;
        start_job(path, length, src, dst);
        status_is(7, 4);
        reg_is(15, error_code);
        repeat (20) begin
            @(negedge clk);
            require(!dread && !dwrite && !pread && !pwrite &&
                    {r,w,pr,pw} == {observed_reads,observed_writes,observed_pr,observed_pw},
                    "rejected descriptor emitted traffic");
        end
        write_reg(3, 4);
        status_is(7, 0);
    endtask

    task automatic descriptor_checks;
        vector_id = "descriptor";
        rejected(0, 0, 0, 0, 5);
        rejected(3, 1, 0, 0, 4);
        rejected(1, 1, DDR_IN + 32, DDR_OUT, 6);
        rejected(1, 33, 64'h7fff_ffc0, DDR_OUT, 7);
        rejected(1, 33, DDR_IN, DDR_IN + 64, 8);
        rejected(2, 1, DMA_IN + 16, DMA_OUT, 6);
        rejected(2, 1, 64'hffff_ffff_ffff_ffe0, DMA_OUT, 7);
        rejected(2, 17, DMA_IN, DMA_IN + 32, 8);
        write_reg(9, 64'h20_0000);
        write_reg(3, 8);
        status_is(7, 4);
        reg_is(15, 2);
        write_reg(3, 4);
        reg_is(15, 0);
        // A transport job holds its descriptor while a busy write and start are rejected.
        start_job(1, 1, DDR_IN, DDR_OUT);
        wait_ddr(0, 26'(DDR_IN >> 6), '1);
        write_reg(5, DDR_IN + 64);
        write_reg(3, 1);
        reg_is(5, DDR_IN);
        reg_is(15, 1);
        abort_role();
        require(dread && daddress == 26'(DDR_IN >> 6), "abort dropped an outstanding Avalon request");
        @(negedge dclk);
        dready = 1;
        @(negedge dclk);
        dready = 0;
        rejected(1, 1, DDR_IN + 64, DDR_OUT, 11);
        @(negedge dclk);
        drdata = '1;
        dvalid = 1;
        @(negedge dclk);
        dvalid = 0;
        drdata = '0;
        poll(64'h200, 64'h200);
        status_is(7, 0);
        require(!dwrite, "aborted DDR read escaped as an output");
    endtask

    task automatic abort_and_reset_checks;
        vector_id = "reset_and_abort";
        start_job(2, 16, DMA_IN, DMA_OUT);
        wait_dma(0, DMA_IN);
        prack = 1;
        @(negedge pclk);
        prack = 0;
        abort_role();
        require(!pfull, "native read was not kept alive to drain");
        rejected(2, 1, DMA_IN, DMA_OUT, 11);
        @(negedge pclk);
        prdata = '1;
        prvalid = 1;
        @(negedge pclk);
        prvalid = 0;
        poll(64'h400, 64'h400);
        status_is(7, 0);
        require(!pwrite, "aborted PCIe read escaped as an output");

        start_job(2, 1, DMA_IN, DMA_OUT);
        wait_dma(0, DMA_IN);
        @(negedge pclk);
        preset = 1;
        poll(4, 4);
        reg_is(15, 13);
        abort_role();
        rejected(2, 1, DMA_IN, DMA_OUT, 11);
        @(negedge dclk);
        dreset = 1;
        rejected(1, 1, DDR_IN, DDR_OUT, 11);
        program_bank();
        soft_payload(); // Both *unrelated* transport domains still in reset.
        @(negedge dclk);
        dreset = 0;
        @(negedge pclk);
        preset = 0;
        poll(64'h600, 64'h600);

        abort_role();
        start_job(1, 1, DDR_IN, DDR_OUT);
        wait_ddr(0, 26'(DDR_IN >> 6), '1);
        @(negedge dclk);
        dready = 1;
        @(negedge dclk);
        dready = 0;
        dreset = 1;
        poll(4, 4);
        reg_is(15, 13);
        abort_role();
        @(negedge dclk);
        dreset = 0;
        poll(64'h200, 64'h200);

        start_job(2, 1, DMA_IN, DMA_OUT);
        wait_dma(0, DMA_IN);
        @(negedge pclk);
        pwdone = 1; // Early write completion during a read is a native protocol fault.
        @(negedge pclk);
        pwdone = 0;
        poll(4, 4);
        reg_is(15, 12);
        abort_role();
        rejected(2, 1, DMA_IN, DMA_OUT, 11);
        @(negedge pclk);
        preset = 1;
        repeat (10) @(negedge pclk);
        preset = 0;
        poll(64'h400, 64'h400);

        @(negedge dclk);
        dvalid = 1; // Unsolicited Avalon payload.
        @(negedge dclk);
        dvalid = 0;
        repeat (10) @(negedge clk);
        rejected(1, 1, DDR_IN, DDR_OUT, 12);
        @(negedge clk);
        reset = 1;
        sr_address = 0;
        sr_read = 1;
        repeat (10) @(negedge clk);
        require(!sr_rvalid && sr_rdata == 0, "core reset exposed a stale SoftReg response");
        sr_read = 0;
        reset = 0;
        repeat (3) @(negedge clk); // Allow synchronized release before the first transaction.
        poll(64'h600, 64'h600);
        reg_is(0, 64'h42494c4c45544631);
        status_is(64'hffff_ffff_0000_0007, 0);
        $display("BILLET_SHELL_FAULTS descriptor_abort_resets_native_faults=passed");
    endtask

    // The pinned runner has no --trace flag. Write a selected, transition-only
    // VCD from actual signals, relative to the beginning of the checked stream.
    logic activity_on = 0;
    time activity_zero;
    logic [511:0] previous[19];
    bit activity_first = 1;
    task automatic open_activity(input string path);
        activity_fd = $fopen(path, "w");
        if (!activity_fd) $fatal(1, "Cannot open activity output");
        $fdisplay(activity_fd, "$timescale 1 ps $end\n$scope module SoftShell $end");
        $fdisplay(activity_fd, "$var wire 1 a clk_100 $end\n$var wire 1 b ammA_clk $end\n$var wire 1 c pcieA_clk $end");
        $fdisplay(activity_fd, "$var wire 512 d ammA_writedata_out [511:0] $end\n$var wire 256 e pcieA_wrdata_out [255:0] $end");
        $fdisplay(activity_fd, "$var wire 64 f aslregA_wrdata_in [63:0] $end\n$var wire 64 g aslregA_rddata_out [63:0] $end");
        $fdisplay(activity_fd, "$scope module role $end\n$var wire 4 h state [3:0] $end");
        $fdisplay(activity_fd, "$var wire 512 i input_beat [511:0] $end\n$var wire 512 j output_beat [511:0] $end");
        $fdisplay(activity_fd, "$var wire 1 k core_s_valid $end\n$var wire 1 l core_m_valid $end");
        $fdisplay(activity_fd, "$scope module u_billet_f1_top $end\n$var wire 16 m s_data [15:0] $end\n$var wire 16 n m_data [15:0] $end");
        $fdisplay(activity_fd, "$scope module g_supported $end\n$scope module u_mac $end");
        $fdisplay(activity_fd, "$var wire 37 o accumulator [36:0] $end\n$var wire 16 p tap_sample [15:0] $end");
        $fdisplay(activity_fd, "$var wire 16 q tap_coeff [15:0] $end\n$var wire 5 r tap_index [4:0] $end\n$var wire 32 s product [31:0] $end");
        repeat (5) $fdisplay(activity_fd, "$upscope $end");
        $fdisplay(activity_fd, "$enddefinitions $end");
    endtask

`define LOG_ACTIVITY(INDEX, CODE, WIDTH, VALUE) \
    if (activity_first || previous[INDEX] !== 512'(VALUE)) begin \
        previous[INDEX] = 512'(VALUE); \
        $fwrite(activity_fd, "b%b %s\n", WIDTH'(VALUE), CODE); \
    end
    always @(clk or dclk or pclk) begin
        if (activity_on) begin
            #2ps;
            $fdisplay(activity_fd, "#%0d", time'($realtime * 1000) - activity_zero);
            `LOG_ACTIVITY(0, "a", 1, clk)
            `LOG_ACTIVITY(1, "b", 1, dclk)
            `LOG_ACTIVITY(2, "c", 1, pclk)
            `LOG_ACTIVITY(3, "d", 512, dwdata)
            `LOG_ACTIVITY(4, "e", 256, pwdata)
            `LOG_ACTIVITY(5, "f", 64, sr_wdata)
            `LOG_ACTIVITY(6, "g", 64, sr_rdata)
            `LOG_ACTIVITY(7, "h", 4, shell.role.state)
            `LOG_ACTIVITY(8, "i", 512, shell.role.input_beat)
            `LOG_ACTIVITY(9, "j", 512, shell.role.output_beat)
            `LOG_ACTIVITY(10, "k", 1, shell.role.core_s_valid)
            `LOG_ACTIVITY(11, "l", 1, shell.role.core_m_valid)
            `LOG_ACTIVITY(12, "m", 16, shell.role.u_billet_f1_top.s_data)
            `LOG_ACTIVITY(13, "n", 16, shell.role.u_billet_f1_top.m_data)
            `LOG_ACTIVITY(14, "o", 37, shell.role.u_billet_f1_top.g_supported.u_mac.accumulator)
            `LOG_ACTIVITY(15, "p", 16, shell.role.u_billet_f1_top.g_supported.u_mac.tap_sample)
            `LOG_ACTIVITY(16, "q", 16, shell.role.u_billet_f1_top.g_supported.u_mac.tap_coeff)
            `LOG_ACTIVITY(17, "r", 5, shell.role.u_billet_f1_top.g_supported.u_mac.tap_index)
            `LOG_ACTIVITY(18, "s", 32, shell.role.u_billet_f1_top.g_supported.u_mac.product)
            activity_first = 0;
        end
    end
`undef LOG_ACTIVITY

    initial begin : run
        string path, activity_path;
        int f, value, placed, r, w, pr, pw, rx, tx;
        bit focused;
        focused = $test$plusargs("focused");
        if (!$value$plusargs("vectors=%s", path)) $fatal(1, "Missing vectors plusarg");
        if ($value$plusargs("activity=%s", activity_path)) open_activity(activity_path);
        f = $fopen(path, "r");
        if (!f) $fatal(1, "Cannot open %s", path);
        #137;
        reset = 0;
        #38;
        dreset = 0;
        #54;
        preset = 0;
        poll(64'h600, 64'h600);
        reg_is(0, 64'h42494c4c45544631);
        reg_is(1, 64'h0002000000024246);
        require({role_id, role_version, asl_id, asl_version} == {32'h24246,32'h20000,32'h24246,32'h20000},
                "role and ASL metadata differ");
        reg_is(63, 64'h8926fc9c4e6256d9);
        reg_is('h20000, 64'h8926fc9c4e6256d9);
        reg_is('h20001, 65536);
        reg_is('h20002, 64);
        reg_is('h20003, 128);
        reg_is('h10000, 0);
        reg_is('h2003f, 0);
        reg_is('h3ffff, 0);
        @(negedge clk);
        b_read = 1;
        @(posedge clk); #1;
        require(b_rvalid && b_rdata == 0 && !sr_rvalid, "SoftReg B responded with payload or aliased A");
        @(negedge clk);
        b_read = 0;
        if (!focused) descriptor_checks();

        while (!$feof(f)) begin
            placed = $fscanf(f, "%s %d", vector_id, count);
            if (placed != 2 || count < 1 || count > 256) $fatal(1, "Invalid shell fixture header");
            for (int i = 0; i < 32; i++) begin
                if ($fscanf(f, "%h", value) != 1) $fatal(1, "Invalid coefficient");
                coefficients[i] = 16'(value);
            end
            for (int i = 0; i < count; i++) begin
                if ($fscanf(f, "%h", value) != 1) $fatal(1, "Invalid sample");
                samples[i] = 16'(value);
                if ($fscanf(f, "%h\n", value) != 1) $fatal(1, "Invalid expected sample");
                expected[i] = 16'(value);
            end
            if (activity_fd && vector_id == "stream_256") begin
                activity_zero = time'($realtime * 1000);
                activity_on = 1;
            end
            r = observed_reads;
            w = observed_writes;
            pr = observed_pr;
            pw = observed_pw;
            rx = rx_frames;
            tx = tx_frames;
            abort_role();
            program_bank();
            soft_payload();
            abort_role();
            poll(64'h200, 64'h200);
            program_bank();
            ddr_payload(DDR_IN, count == 33 ? 64'h7fff_ff80 : count == 17 ? DDR_IN + 64 : DDR_OUT);
            abort_role();
            program_bank();
            dma_payload();
            require(observed_reads-r == (count+31)/32 && observed_writes-w == (count+31)/32 &&
                    observed_pr-pr == (count+15)/16 && observed_pw-pw == (count+15)/16 &&
                    rx_frames-rx == (count+15)/16 && tx_frames-tx == (count+15)/16,
                    "external handshakes or complete role frames differ from transfer geometry");
            $display("BILLET_SHELL case=%s samples=%0d ddr_reads=%0d ddr_writes=%0d pcie_reads=%0d pcie_writes=%0d",
                     vector_id, count, observed_reads-r, observed_writes-w, observed_pr-pr, observed_pw-pw);
            if (activity_on) begin
                activity_on = 0;
                $fclose(activity_fd);
                activity_fd = 0;
            end
        end
        if (activity_fd) $fatal(1, "Activity stimulus never executed");
        if (!focused) abort_and_reset_checks();
        $fclose(f);
        $finish;
    end
    initial begin
        #5ms;
        $fatal(1, "Shell cycle watchdog");
    end
endmodule
