`timescale 1ns/1ps

module softregs_startup_tb;
    localparam logic [63:0] BAR_A = 64'h800000, MAGIC = 64'h42494c4c45545231;
    localparam logic [31:0] DMA_READY = 32'h8, LINKS_READY = 32'hc, REJECTED = 32'h202;

    bit clk, pcie_clk, ddr_clk;
    always #5ns clk = !clk;
    always #2ns pcie_clk = !pcie_clk;
    always #1.875ns ddr_clk = !ddr_clk;
    bit reset = 1, pcie_reset = 1, ddr_reset = 1;
    bit host_read, host_write;
    logic [63:0] host_addr, host_wdata;
    wire [63:0] host_rdata;
    wire host_rvalid;

    wire pcie_read, pcie_write, pcie_rvalid;
    wire gpr_read, other_read, rsu_read;
    wire [17:0] pcie_addr;
    wire [63:0] pcie_wdata, pcie_rdata;
    PCIe_Reg_Access decoder (
        .clk(pcie_clk), .reset(pcie_reset),
        .reg_write_data_in(host_wdata), .reg_write_addr_in(host_addr),
        .reg_write_valid_in(host_write), .reg_read_valid_in(host_read), .reg_read_addr_in(host_addr),
        .reg_read_data_out(host_rdata), .reg_read_valid_out(host_rvalid),
        .gpr_number_out(), .gpr_wrvalid_out(), .gpr_wrdata_out(), .gpr_rdvalid_out(gpr_read),
        .gpr_rdvalid_in(1'b0), .gpr_rddata_in(64'b0),
        .sft_number_out(pcie_addr), .sft_wrvalid_out(pcie_write), .sft_wrdata_out(pcie_wdata),
        .sft_rdvalid_out(pcie_read), .sft_rdvalid_in(pcie_rvalid), .sft_rddata_in(pcie_rdata),
        .asmi_rsu_wr_valid_out(), .asmi_rsu_wr_addr_out(), .asmi_rsu_wr_data_out(),
        .asmi_rsu_rd_req_out(rsu_read), .asmi_rsu_rd_addr_out(), .asmi_rsu_rd_data_in(32'b0),
        .asmi_rsu_rd_valid_in(1'b0), .isr_rd_ack_out(), .isr_rd_data_in(64'b0),
        .pcie_reg_wr_valid_out(), .pcie_reg_wr_addr_out(), .pcie_reg_wr_data_out(),
        .pcie_reg_rd_req_out(other_read), .pcie_reg_rd_addr_out(), .pcie_reg_rd_data_in(64'b0),
        .pcie_reg_rd_valid_in(1'b0)
    );

    // Native request/return crossings from PCIe_Gen3, with the hard PCIe IP outside the fixture.
    wire req_empty, req_full, req_read, req_write, rsp_empty, rsp_full;
    wire [17:0] req_addr;
    wire [63:0] req_data, rsp_data;
    wire rsp_valid;
    bit after_write;
    wire pop = !req_empty && !after_write;
    always @(posedge clk) after_write <= !reset && pop && req_write;
    shell_async_fifo #(.LOG_DEPTH(5), .WIDTH(84), .USE_LUTRAM(1)) request_cdc (
        .aclr(1'b0), .wrclk(pcie_clk), .wrreq(!req_full && (pcie_read || pcie_write)),
        .wrfull(req_full), .data({pcie_write, pcie_read, pcie_addr, pcie_wdata}),
        .rdclk(clk), .rdempty(req_empty), .rdreq(pop), .q({req_write, req_read, req_addr, req_data}),
        .wrempty(), .wralmostfull(), .wrusedw(), .rdfull(), .rdalmostfull(), .rdusedw(),
        .dbg_overflow(), .dbg_underflow()
    );
    shell_async_fifo #(.LOG_DEPTH(5), .WIDTH(64), .USE_LUTRAM(1)) response_cdc (
        .aclr(1'b0), .wrclk(clk), .wrreq(!rsp_full && rsp_valid), .wrfull(rsp_full), .data(rsp_data),
        .rdclk(pcie_clk), .rdempty(rsp_empty), .rdreq(pcie_rvalid), .q(pcie_rdata),
        .wrempty(), .wralmostfull(), .wrusedw(), .rdfull(), .rdalmostfull(), .rdusedw(),
        .dbg_overflow(), .dbg_underflow()
    );
    assign pcie_rvalid = !rsp_empty;

    wire role_read, role_write, role_rvalid;
    wire [31:0] role_addr, status;
    wire [63:0] role_wdata, role_rdata;
    SoftRegs asl_regs_a (
        .clk(clk), .rst(reset),
        .shell_write_in(1'b0), .shell_read_in(1'b0), .shell_number_in(8'b0), .shell_wrdata_in(32'b0),
        .shell_rddata0_out(), .shell_rddata1_out(), .shell_rddata2_out(),
        .shell_softreglock_out(), .shell_rdvalid_out(), .shell_number_out(),
        .shell64_write_in(pop && req_write), .shell64_read_in(pop && req_read),
        .shell64_number_in(req_addr), .shell64_wrdata_in(req_data),
        .shell64_rddata_out(rsp_data), .shell64_rdvalid_out(rsp_valid),
        .softreg_read_out(role_read), .softreg_write_out(role_write),
        .softreg_addr_out(role_addr), .softreg_wrdata_out(role_wdata),
        .softreg_rddata_in(role_rdata), .softreg_rdvalid_in(role_rvalid)
    );

    wire amm_read, amm_write, dma_read, dma_write;
    SoftShell shell (
        .pcie_refclk(pcie_clk), .pcie_pinrst_n(!pcie_reset), .nic_refclk(1'b0), .tor_refclk(1'b0),
        .clk_100(clk), .rst_100(reset),
        .asl_id_out(), .asl_version_out(), .asl_status_out(), .role_id_out(), .role_version_out(),
        .role_status_out(status),
        .aslregA_read_in(role_read), .aslregA_write_in(role_write), .aslregA_addr_in(role_addr[17:0]),
        .aslregA_wrdata_in(role_wdata), .aslregA_rddata_out(role_rdata), .aslregA_rdvalid_out(role_rvalid),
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
        .ammA_clk(ddr_clk), .ammA_rst(ddr_reset), .ammA_ready_in(!ddr_reset),
        .ammA_read_out(amm_read), .ammA_write_out(amm_write), .ammA_address_out(),
        .ammA_readdata_in('0), .ammA_writedata_out(), .ammA_burstcount_out(),
        .ammA_byteenable_out(), .ammA_readdatavalid_in(1'b0),
        .ammB_clk(ddr_clk), .ammB_rst(ddr_reset), .ammB_ready_in(1'b0),
        .ammB_read_out(), .ammB_write_out(), .ammB_address_out(), .ammB_readdata_in('0),
        .ammB_writedata_out(), .ammB_burstcount_out(), .ammB_byteenable_out(), .ammB_readdatavalid_in(1'b0),
        .pcieA_clk(pcie_clk), .pcieA_rst(pcie_reset), .pcieB_clk(pcie_clk), .pcieB_rst(1'b1),
        .pcieA_intreq_out(), .pcieB_intreq_out(), .pcieA_intmsi_out(), .pcieB_intmsi_out(),
        .pcieA_intack_in(1'b0), .pcieB_intack_in(1'b0), .pcieA_intmax_in('0), .pcieB_intmax_in('0),
        .pcieA_intaux_out(), .pcieB_intaux_out(), .pcieA_intaux_read_in(1'b0), .pcieB_intaux_read_in(1'b0),
        .pcieA_wrreq_out(dma_write), .pcieB_wrreq_out(), .pcieA_wrack_in(1'b0), .pcieB_wrack_in(1'b0),
        .pcieA_wrbytes_out(), .pcieB_wrbytes_out(), .pcieA_wraddr_out(), .pcieB_wraddr_out(),
        .pcieA_wrdata_out(), .pcieB_wrdata_out(), .pcieA_wrdata_rden_in(1'b0), .pcieA_wrdone_in(1'b0),
        .pcieB_wrdata_rden_in(1'b0), .pcieB_wrdone_in(1'b0),
        .pcieA_rdreq_out(dma_read), .pcieB_rdreq_out(), .pcieA_rdack_in(1'b0), .pcieB_rdack_in(1'b0),
        .pcieA_rdbytes_out(), .pcieB_rdbytes_out(), .pcieA_rdaddr_out(), .pcieB_rdaddr_out(),
        .pcieA_rddata_in('0), .pcieB_rddata_in('0), .pcieA_rddata_wren_in(1'b0), .pcieB_rddata_wren_in(1'b0),
        .pcieA_rddata_afull_out(), .pcieB_rddata_afull_out()
    );

    string trial;
    int role_cycle, role_reads, role_writes, host_responses;
    bit read_pending, write_pending;
    int read_index, write_index;
    logic [63:0] write_data;

    always @(posedge pcie_clk) begin
        if (!pcie_reset) begin
            if (host_read || host_write)
                $display("STARTUP %s bar_request ps=%0t addr=%06h data=%016h rd=%b wr=%b",
                         trial, $time, host_addr[23:0], host_wdata, host_read, host_write);
            if (pcie_read || pcie_write)
                $display("STARTUP %s decoded_request ps=%0t addr=%05h data=%016h rd=%b wr=%b",
                         trial, $time, pcie_addr, pcie_wdata, pcie_read, pcie_write);
            if (pcie_write && !write_pending)
                $fatal(1, "%s: PCIe decode emitted a write without an injected write", trial);
            if (gpr_read || other_read || rsu_read)
                $fatal(1, "%s: BAR address %06h dispatched outside SoftRegs A: queued=%06h gpr=%b other=%b rsu=%b",
                       trial, host_addr[23:0], decoder.reg_read_req_fifo_q_out[23:0],
                       gpr_read, other_read, rsu_read);
            if (host_rvalid) begin
                host_responses++;
                if (!read_pending)
                    $fatal(1, "%s: unsolicited BAR completion data=%016h", trial, host_rdata);
            end
            if (dma_read || dma_write || (req_full && (pcie_read || pcie_write)))
                $fatal(1, "%s: unexpected DMA request or dropped SoftReg request", trial);
        end
    end
    always @(posedge ddr_clk)
        if (!ddr_reset && (amm_read || amm_write))
            $fatal(1, "%s: startup/rejected write issued Avalon traffic", trial);

    always @(posedge clk) begin
        logic [31:0] before_status, addr;
        logic [63:0] data;
        logic rd, wr;
        role_cycle++;
        if (!reset) begin
            before_status = status;
            addr = role_addr;
            data = role_wdata;
            rd = role_read;
            wr = role_write;
            if (pop)
                $display("STARTUP %s native_request ps=%0t addr=%05h data=%016h rd=%b wr=%b",
                         trial, $time, req_addr, req_data, req_read, req_write);
            if (pop && req_write && !write_pending)
                $fatal(1, "%s: native crossing emitted a write without an injected write", trial);
            if (rd || wr)
                $display("STARTUP %s role_request ps=%0t cycle=%0d addr=%08h data=%016h rd=%b wr=%b",
                         trial, $time, role_cycle, addr, data, rd, wr);
            #1ps;
            if (status !== before_status)
                $display("STARTUP %s status ps=%0t cycle=%0d before=%08h after=%08h addr=%08h data=%016h rd=%b wr=%b ddr_reset=%b",
                         trial, $time, role_cycle, before_status, status, addr, data, rd, wr, ddr_reset);
            if (rd) begin
                role_reads++;
                if (!read_pending || addr !== 32'(read_index) || wr)
                    $fatal(1, "%s: unexpected Role read or simultaneous write", trial);
            end
            if (wr) begin
                role_writes++;
                if (!write_pending || addr !== 32'(write_index) || data !== write_data ||
                    status !== (before_status | REJECTED))
                    $fatal(1, "%s: wrong rejected-write witness", trial);
            end
            if (!wr && ((status ^ before_status) & ~LINKS_READY) != 0)
                $fatal(1, "%s: completion, error, or busy state changed without a Role write", trial);
            if (rsp_valid && rsp_full)
                $fatal(1, "%s: dropped SoftReg response", trial);
        end
    end

    task automatic wait_status(input logic [31:0] expected);
        for (int i = 0; i < 128; i++) begin
            @(negedge clk);
            if (status === expected)
                return;
        end
        $fatal(1, "%s: status=%08h expected=%08h", trial, status, expected);
    endtask

    task automatic read_reg(input int index, input logic [63:0] expected);
        int reads_before = role_reads, responses_before = host_responses;
        @(negedge pcie_clk); #1ps;
        read_index = index;
        read_pending = 1;
        host_addr = BAR_A + 8*64'(index);
        @(negedge pcie_clk); #1ps;
        host_read = 1;
        @(negedge pcie_clk); #1ps;
        host_read = 0;
        for (int i = 0; i < 256; i++) begin
            if (host_rvalid) begin
                logic [63:0] observed;
                observed = host_rdata;
                $display("STARTUP %s bar_response ps=%0t addr=%06h data=%016h",
                         trial, $time, host_addr[23:0], observed);
                @(negedge pcie_clk);
                if (observed !== expected || role_reads != reads_before + 1 ||
                    host_responses != responses_before + 1)
                    $fatal(1, "%s: register %0d got=%016h expected=%016h or wrong request/response count",
                           trial, index, observed, expected);
                read_pending = 0;
                return;
            end
            @(negedge pcie_clk);
        end
        $fatal(1, "%s: no BAR completion for register %0d (PCIe queue empty=%b q=%h outstanding=%b)",
               trial, index, decoder.reg_read_fifo_empty, decoder.reg_read_req_fifo_q_out,
               decoder.outstanding_reg_read_ff);
    endtask

    task automatic reject_write(input int index, input logic [63:0] data, input logic [31:0] ready);
        @(negedge pcie_clk); #1ps;
        write_index = index;
        write_data = data;
        write_pending = 1;
        host_addr = BAR_A + 8*64'(index);
        host_wdata = data;
        @(negedge pcie_clk); #1ps;
        host_write = 1;
        @(negedge pcie_clk); #1ps;
        host_write = 0;
        wait_status(ready | REJECTED);
        if (role_writes != 1)
            $fatal(1, "%s: rejected status without exactly one Role write", trial);
        write_pending = 0;
    endtask

    task automatic triplet(input logic [31:0] expected);
        read_reg(0, MAGIC);
        read_reg(1, 64'd1);
        read_reg(2, 64'(expected));
    endtask

    task automatic startup(input string name, input int inject_index, input logic [63:0] data, input bit early);
        logic [31:0] terminal;
        @(negedge clk);
        reset = 1;
        @(negedge pcie_clk);
        pcie_reset = 1;
        host_addr = 0;
        host_wdata = 0;
        @(negedge ddr_clk);
        ddr_reset = 1;
        trial = name;
        role_reads = 0;
        role_writes = 0;
        host_responses = 0;
        repeat (12) @(negedge clk);
        if (status !== 0 || !req_empty || !rsp_empty)
            $fatal(1, "%s: reset did not start with empty crossings and zero status", trial);
        $display("STARTUP %s reset ps=%0t status=%08h", trial, $time, status);
        @(negedge pcie_clk);
        pcie_reset = 0;
        repeat (5) @(negedge clk);
        reset = 0;
        wait_status(DMA_READY);
        if (inject_index < 0)
            triplet(DMA_READY);
        else if (early)
            reject_write(inject_index, data, DMA_READY);

        @(negedge ddr_clk);
        ddr_reset = 0;
        wait_status(LINKS_READY | (early ? REJECTED : 32'b0));
        if (inject_index >= 0 && !early)
            reject_write(inject_index, data, LINKS_READY);
        terminal = LINKS_READY | (inject_index >= 0 ? REJECTED : 32'b0);
        triplet(terminal);
        repeat (16) @(negedge clk);
        read_reg(2, 64'(terminal));
        repeat (16) @(negedge clk);
        if (status !== terminal || role_reads != (inject_index < 0 ? 7 : 4) ||
            host_responses != role_reads || role_writes != (inject_index < 0 ? 0 : 1))
            $fatal(1, "%s: terminal status or traffic count changed", trial);
        $display("STARTUP %s pass status=%08h reads=%0d writes=%0d", trial, status, role_reads, role_writes);
    endtask

    initial begin
        $timeformat(-12, 0, "", 0);
        for (int i = 0; i < 5; i++) begin
            string name;
            logic [63:0] data;
            case (i)
                0: begin name = "read_only"; data = 64'b0; end
                1: begin name = "write_magic"; data = 64'hfeed_0123_4567_89ab; end
                2: begin name = "write_abi"; data = 64'hbad0_0123_4567_89ab; end
                3: begin name = "write_status_early"; data = 64'hface_0123_4567_89ab; end
                4: begin name = "write_bad_command"; data = 64'b0; end
                default: $fatal(1, "Unspecified startup trial");
            endcase
            startup(name, i-1, data, i == 3);
        end
        $finish;
    end
endmodule

// The registered show-ahead vendor scfifo leaves empty asserted on the first
// enqueue in two-state Verilator. Model that primitive only; Bedrock's wrapper,
// request arbitration, and the vendor dual-clock FIFOs stay in the path.
module scfifo #(
    parameter int lpm_width = 1, lpm_widthu = 1, lpm_numwords = 2,
    parameter lpm_showahead = "OFF", add_ram_output_register = "OFF",
    parameter intended_device_family = "", lpm_hint = "", lpm_type = "scfifo",
    parameter overflow_checking = "ON", underflow_checking = "ON", use_eab = "ON",
    parameter int almost_full_value = 0, almost_empty_value = 0
) (
    input wire clock, sclr, aclr, wrreq, rdreq,
    input wire [lpm_width-1:0] data,
    output wire [lpm_width-1:0] q,
    output wire [1:0] eccstatus,
    output wire [lpm_widthu-1:0] usedw,
    output wire full, empty, almost_full, almost_empty
);
    logic [lpm_width-1:0] entries [lpm_numwords];
    logic [lpm_widthu-1:0] head, tail;
    logic [lpm_widthu:0] occupied, visible;
    logic [1:0] publishing;

    initial begin
        if (lpm_showahead != "ON" || add_ram_output_register != "ON" ||
            overflow_checking != "OFF" || underflow_checking != "OFF" || lpm_numwords != 2**lpm_widthu)
            $fatal(1, "Unsupported scfifo configuration in startup fixture");
    end
    assign q = entries[head];
    assign empty = visible == 0;
    assign full = occupied == (lpm_widthu+1)'(lpm_numwords);
    assign usedw = occupied[lpm_widthu-1:0];
    assign almost_empty = occupied <= (lpm_widthu+1)'(almost_empty_value);
    assign almost_full = occupied >= (lpm_widthu+1)'(almost_full_value);
    assign eccstatus = 0;

    always @(posedge clock or posedge aclr) begin
        if (sclr || aclr) begin
            head <= 0;
            tail <= 0;
            occupied <= 0;
            visible <= 0;
            publishing <= 0;
        end else begin
            if ((wrreq && full) || (rdreq && empty))
                $fatal(1, "%m synchronous FIFO overflow or underflow");
            publishing <= {publishing[0], wrreq};
            occupied <= occupied + (lpm_widthu+1)'(wrreq) - (lpm_widthu+1)'(rdreq);
            visible <= visible + (lpm_widthu+1)'(publishing[1]) - (lpm_widthu+1)'(rdreq);
            if (wrreq) begin
                entries[tail] <= data;
                tail <= tail + 1'b1;
            end
            if (rdreq)
                head <= head + 1'b1;
        end
    end
endmodule
