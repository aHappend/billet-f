`timescale 1ns/1ps

module billet_fixture (
    input wire clk, reset, ddr_clk, ddr_reset,
    output logic reg_read = 0, reg_write = 0,
    output logic [17:0] reg_addr = 0,
    output logic [63:0] reg_wdata = 0,
    input wire [63:0] reg_rdata,
    input wire reg_rvalid,
    output wire amm_ready, amm_readdatavalid,
    output wire [511:0] amm_readdata,
    input wire amm_read, amm_write,
    input wire [25:0] amm_address,
    input wire [6:0] amm_burstcount,
    input wire [63:0] amm_byteenable,
    input wire [511:0] amm_writedata,
    input wire candidate, scored, published
);
    localparam int RAM_BEATS = 24576;
    localparam int CASE_WORDS = 64;
    logic [511:0] memory [0:RAM_BEATS-1];
    logic [63:0] test_cases [0:CASE_WORDS*11-1];
    int case_count;
    bit loaded;

    initial begin
        if (!$value$plusargs("cases=%d", case_count) || case_count < 1 || case_count > 11)
            $fatal(1, "Missing or invalid case count");
        $readmemh("inputs/ddr.hex", memory);
        $readmemh("inputs/cases.hex", test_cases, 0, CASE_WORDS*case_count-1);
        loaded = 1;
    end

    bit random_stalls, pause_requests, pause_returns;
    int addresses [0:511];
    int enqueued, returned;
    int starts, beats, writes, largest_burst, command_stalls, response_bubbles;
    logic [31:0] rng = 32'h487dbc65;
    bit blocked;
    logic [98:0] blocked_cmd;
    logic [511:0] blocked_data;
    wire [98:0] request = {amm_read, amm_write, amm_address, amm_burstcount, amm_byteenable};
    wire [31:0] addr = {6'b0, amm_address};
    wire [31:0] burst = {25'b0, amm_burstcount};
    assign amm_ready = !ddr_reset && !pause_requests && enqueued - returned <= 480 &&
                       (!random_stalls || rng[1:0] != 0);
    assign amm_readdatavalid = !ddr_reset && !pause_returns && enqueued != returned &&
                               (!random_stalls || rng[6:4] != 0);
    assign amm_readdata = amm_readdatavalid ? memory[addresses[returned % 512]] : '0;

    bit check_planes;
    int signature_first, descriptor_first, signature_beats, descriptor_beats;
    int issued_sig, issued_desc;
    always @(posedge ddr_clk) begin
        if (ddr_reset) begin
            enqueued <= 0;
            returned <= 0;
            blocked <= 0;
        end else begin
            rng <= {rng[30:0], rng[31] ^ rng[21] ^ rng[1] ^ rng[0]};
            if (blocked && (request !== blocked_cmd || (amm_write && amm_writedata !== blocked_data)))
                $fatal(1, "Avalon request changed under waitrequest: prev=%h now=%h", blocked_cmd, request);
            blocked <= (amm_read || amm_write) && !amm_ready;
            if ((amm_read || amm_write) && !amm_ready) begin
                blocked_cmd <= request;
                blocked_data <= amm_writedata;
                command_stalls++;
            end
            if (amm_read && amm_write)
                $fatal(1, "Simultaneous Avalon reads and writes");
            if (amm_readdatavalid) begin
                returned <= returned + 1;
                beats++;
            end else if (enqueued != returned)
                response_bubbles++;
            if (amm_read && amm_ready) begin
                if (burst < 1 || burst > 32 || addr + burst > RAM_BEATS)
                    $fatal(1, "Avalon burst out of bounds: address=%h count=%d", addr, burst);
                if (check_planes) begin
                    if (addr == signature_first + issued_sig && issued_sig + burst <= signature_beats)
                        issued_sig += burst;
                    else if (addr == descriptor_first + issued_desc && issued_desc + burst <= descriptor_beats)
                        issued_desc += burst;
                    else
                        $fatal(1, "Unexpected read burst: address=%h count=%d next signature=%h, next descriptor=%h",
                               addr, burst, signature_first + issued_sig, descriptor_first + issued_desc);
                end
                for (int i = 0; i < burst; i++)
                    addresses[(enqueued+i) % 512] = int'(addr) + i;
                enqueued <= enqueued + int'(burst);
                starts++;
                if (burst > largest_burst)
                    largest_burst = int'(burst);
            end
            if (amm_write && amm_ready) begin
                if (addr >= RAM_BEATS || burst != 1 || amm_byteenable !== '1)
                    $fatal(1, "Expected an in-bounds full 64-byte Avalon write: address=%h count=%d enable=%h",
                           addr, burst, amm_byteenable);
                if (check_planes)
                    $fatal(1, "Unexpected DDR write during a scan");
                memory[addr] <= amm_writedata;
                writes++;
            end
        end
    end

    bit measure;
    int ticks, request_tick, publish_tick, feeds, retires, first_feed, first_retire, last_retire, streak, longest;
    always @(posedge clk) begin
        ticks++;
        if (measure) begin
            if (reg_write && reg_addr == 3 && reg_wdata == 2)
                request_tick = ticks;
            else if (request_tick != 0 && published && publish_tick == 0)
                publish_tick = ticks - 1;
            if (candidate) begin
                if (feeds == 0)
                    first_feed = ticks;
                feeds++;
            end
            if (scored) begin
                if (retires == 0)
                    first_retire = ticks;
                retires++;
                last_retire = ticks;
                streak++;
                if (streak > longest)
                    longest = streak;
            end else
                streak = 0;
        end
    end

    function automatic logic [63:0] field(input int i, input int slot);
        return test_cases[CASE_WORDS*i + slot];
    endfunction

    task automatic write_reg(input int index, input logic [63:0] data);
        @(negedge clk); #1ps;
        reg_addr = 18'(index);
        reg_wdata = data;
        reg_write = 1;
        @(negedge clk); #1ps;
        reg_write = 0;
    endtask

    task automatic read_reg(input int index, output logic [63:0] data);
        @(negedge clk); #1ps;
        if (reg_rvalid !== 0)
            $fatal(1, "Unsolicited SoftReg read-valid");
        reg_addr = 18'(index);
        reg_read = 1;
        #1ps;
        if (reg_rvalid !== 0)
            $fatal(1, "SoftReg read response was not registered");
        @(posedge clk); #1ps;
        if (reg_rvalid !== 1)
            $fatal(1, "Missing SoftReg read-valid for word %0d", index);
        data = reg_rdata;
        @(negedge clk); #1ps;
        reg_read = 0;
    endtask

    task automatic wait_links(input bit need_dma);
        logic [63:0] status;
        logic [63:0] identity;
        for (int attempt = 0; attempt < 512; attempt++) begin
            read_reg(2, status);
            if (status[2] && (!need_dma || status[3]))
                break;
        end
        if (!status[2] || (need_dma && !status[3]))
            $fatal(1, "SoftReg link never recovered: need_dma=%b status=%h", need_dma, status);
        read_reg(0, identity);
        if (identity !== 64'h42494c4c45545231)
            $fatal(1, "Wrong Role magic: %h", identity);
        read_reg(1, identity);
        if (identity !== 1)
            $fatal(1, "Wrong Role ABI: %h", identity);
    endtask

    task automatic finish_command(input bit needs_result, input bit must_fail);
        logic [63:0] status;
        for (int attempt = 0; attempt < 20000; attempt++) begin
            read_reg(2, status);
            if (!status[0] && status[1])
                break;
        end
        if (status[0] || !status[1])
            $fatal(1, "SoftReg command did not retire: status=%h DDR pending=%0d", status, enqueued-returned);
        if ((status[15:8] != 0) != must_fail || status[4] != needs_result)
            $fatal(1, "Wrong terminal status: %h, want result=%b error=%b", status, needs_result, must_fail);
    endtask

    task automatic no_result;
        logic [63:0] value;
        for (int word_index = 128; word_index < 146; word_index++) begin
            read_reg(word_index, value);
            if (value !== 0)
                $fatal(1, "Unpublished/stale result visible at SoftReg word %0d: %h", word_index, value);
        end
    endtask

    task automatic configure(input int i);
        write_reg(4, field(i, 0) << 6);
        write_reg(5, field(i, 1) << 6);
        for (int k = 2; k <= 4; k++)
            write_reg(4+k, field(i, k));
        for (int k = 0; k < 8; k++)
            write_reg(32+k, field(i, 6+k));
        for (int k = 0; k < 32; k++)
            write_reg(64+k, field(i, 14+k));
    endtask

    task automatic run_scan(input int i);
        int n, start_bursts, start_beats, start_stalls, start_bubbles, gaps, startup, drain;
        logic [63:0] flags, mode, value, cycles, role_beats, role_bursts, role_streak;
        logic [63:0] result [0:17];
        $display("BILLET-CASE %0d", i);
        configure(i);
        n = int'(field(i, 2));
        mode = field(i, 3);
        flags = field(i, 5);
        random_stalls = flags[1];
        signature_first = int'(field(i, 0));
        descriptor_first = int'(field(i, 1));
        signature_beats = mode[0] ? n : (n+1)/2;
        descriptor_beats = (n+3)/4;
        issued_sig = 0;
        issued_desc = 0;
        largest_burst = 0;
        start_bursts = starts;
        start_beats = beats;
        start_stalls = command_stalls;
        start_bubbles = response_bubbles;
        request_tick = 0;
        publish_tick = 0;
        feeds = 0;
        retires = 0;
        first_feed = 0;
        first_retire = 0;
        last_retire = 0;
        streak = 0;
        longest = 0;
        check_planes = 1;
        measure = 1;
        write_reg(3, 2);
        if (n != 0) begin
            read_reg(2, value);
            if (!value[0] || value[1] || value[4])
                $fatal(1, "Case %0d: early status published before drain: %h", i, value);
            read_reg(128, value);
            if (value !== 0)
                $fatal(1, "Case %0d: stale or partial header while busy", i);
        end
        finish_command(1, 0);
        @(posedge clk); #1ps;
        measure = 0;
        for (int k = 0; k < 18; k++) begin
            read_reg(128+k, result[k]);
            if (result[k] !== field(i, 46+k))
                $fatal(1, "Case %0d result bytes %0d..%0d: got %016h expected %016h",
                       i, 8*k, 8*k+7, result[k], field(i, 46+k));
        end
        read_reg(12, cycles);
        read_reg(13, role_beats);
        read_reg(14, role_bursts);
        read_reg(15, role_streak);
        check_planes = 0;
        if (issued_sig != signature_beats || issued_desc != descriptor_beats ||
            beats-start_beats != signature_beats+descriptor_beats || enqueued != returned ||
            role_beats != 64'(beats-start_beats) || role_bursts != 64'(starts-start_bursts))
            $fatal(1, "Case %0d: wrong native read footprint or Role counters", i);
        if (feeds != n || retires != n || role_streak != 64'(longest) || publish_tick <= request_tick ||
            (n != 0 && (longest == 0 || request_tick >= first_feed || first_feed >= first_retire ||
                        publish_tick <= last_retire || cycles < 64'(n))))
            $fatal(1, "Case %0d: wrong feed/retire counts or streak: feeds=%d retires=%d streak=%d role=%d",
                   i, feeds, retires, longest, role_streak);
        if (flags[0] && (longest != n || largest_burst != 32))
            $fatal(1, "Case %0d: expected uninterrupted II=1 with native bursts, got %d/%d and max burst %d",
                   i, longest, n, largest_burst);
        if (flags[1] && (command_stalls == start_stalls || response_bubbles == start_bubbles))
            $fatal(1, "Case %0d: seeded backpressure did not cover both stall paths", i);
        $write("BILLET-RESULT %0d", i);
        foreach (result[k]) $write(" %016h", result[k]);
        $write("\n");
        gaps = n == 0 ? 0 : last_retire-first_retire+1-n;
        startup = n == 0 ? 0 : first_feed-request_tick;
        drain = n == 0 ? publish_tick-request_tick : publish_tick-last_retire;
        $display("BILLET-METRICS %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d", i, cycles, role_beats,
                 role_bursts, largest_burst, role_streak, startup, first_retire-first_feed, gaps, drain,
                 command_stalls-start_stalls, response_bubbles-start_bubbles);
    endtask

    initial begin
        #2ms;
        $fatal(1, "BILLET-R1 testbench watchdog expired (reg=%h DDR pending=%0d)", reg_addr, enqueued-returned);
    end
endmodule
