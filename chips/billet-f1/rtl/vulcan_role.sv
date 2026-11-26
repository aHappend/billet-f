`timescale 1ns/1ps

module vulcan_role #(
    parameter integer TAP_COUNT = 32
) (
    input  wire         clk, reset,
    input  wire         reg_read, reg_write,
    input  wire [17:0]  reg_addr,
    input  wire [63:0]  reg_wdata,
    output logic [63:0] reg_rdata,
    output logic        reg_rvalid,
    output wire [31:0]  role_id, role_version, role_status,

    input  wire         ddr_clk, ddr_reset, amm_ready,
    output wire         amm_read, amm_write,
    output wire [25:0]  amm_address,
    input  wire [511:0] amm_readdata,
    output wire [511:0] amm_writedata,
    output wire [6:0]   amm_burstcount,
    output wire [63:0]  amm_byteenable,
    input  wire         amm_readdatavalid,

    output wire         dma_cmd_valid, dma_cmd_write,
    input  wire         dma_cmd_ready,
    output wire [63:0]  dma_cmd_addr,
    output wire [25:0]  dma_cmd_bytes,
    input  wire         dma_cpl_valid, dma_cpl_error, dma_abort,
    output wire         dma_cpl_ready,
    output wire         dma_tx_valid, dma_tx_last,
    input  wire         dma_tx_ready,
    output wire [127:0] dma_tx_data,
    output wire [15:0]  dma_tx_keep,
    input  wire         dma_rx_valid, dma_rx_last,
    output wire         dma_rx_ready,
    input  wire [127:0] dma_rx_data,
    input  wire [15:0]  dma_rx_keep
);
    localparam logic [63:0] MAGIC = 64'h4249_4C4C_4554_4631;
    localparam logic [31:0] ROLE_ID = 32'h0002_4246, ROLE_VERSION = 32'h0002_0000;
    localparam logic [1:0] PATH_SOFT = 2'd0, PATH_DDR = 2'd1, PATH_DMA = 2'd2;
    localparam integer ADDR_W = TAP_COUNT > 1 ? $clog2(TAP_COUNT) : 1;
    localparam logic [7:0] ERR_BUSY = 8'd1, ERR_INDEX = 8'd2, ERR_COMMIT = 8'd3,
                           ERR_PATH = 8'd4, ERR_COUNT = 8'd5, ERR_ALIGN = 8'd6,
                           ERR_RANGE = 8'd7, ERR_OVERLAP = 8'd8, ERR_SAMPLE = 8'd9,
                           ERR_REQUEST = 8'd10, ERR_OFFLINE = 8'd11,
                           ERR_TRANSPORT = 8'd12, ERR_RECOVERY = 8'd13;

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] control_release;
    always @(posedge clk or posedge reset) begin
        if (reset) control_release <= '0;
        else control_release <= {control_release[0], 1'b1};
    end
    wire control_rst_n = control_release[1];

    wire write_only = reg_write && !reg_read;
    wire abort_command = write_only && reg_addr == 18'd3 && reg_wdata[1];
    logic [3:0] abort_hold;
    always @(posedge clk or negedge control_rst_n) begin
        if (!control_rst_n) abort_hold <= '0;
        else if (abort_command) abort_hold <= '1;
        else abort_hold <= {abort_hold[2:0], 1'b0};
    end
    wire core_rst_n = control_rst_n && !abort_hold[3];
    wire operating = core_rst_n && !abort_command;

    typedef enum logic [3:0] {IDLE, SOFT, READ_REQ, READ_WAIT, FEED, COLLECT,
                              WRITE_REQ, WRITE_WAIT, FAULT} job_state_t;
    job_state_t state;
    wire busy = state != IDLE;
    wire running = busy && state != FAULT;
    logic done_sticky, error_sticky;
    logic [7:0] error_code;
    logic [31:0] sample_count, completed, submitted, remaining;
    logic [1:0] path, active_path;
    logic [63:0] ddr_in_base, ddr_out_base, host_in_base, host_out_base;
    logic [63:0] read_address, write_address;
    logic [5:0] beat_samples;
    logic [4:0] lane;
    logic [511:0] input_beat, output_beat;
    logic [63:0] job_cycles, ddr_beats, pcie_beats;
    logic cfg_pending, sample_pending, commit_pending;
    logic [ADDR_W-1:0] cfg_index;
    logic signed [15:0] cfg_value, sample_value;
    logic [TAP_COUNT-1:0] written;

    wire ddr_online, ddr_fault, ddr_cmd_ready, ddr_rsp_valid;
    wire dma_online, dma_in_flight, dma_beat, dma_frame_fault, mem_dma_ready, dma_rsp_valid;
    wire [511:0] ddr_rsp_data;
    wire [255:0] dma_rsp_data;
    wire [7:0] dma_rsp_error;
    wire waiting = state == READ_WAIT || state == WRITE_WAIT;
    wire active_ddr = active_path == PATH_DDR;
    wire active_dma = active_path == PATH_DMA;
    wire ddr_lost = running && active_ddr && !ddr_online;
    wire dma_lost = running && active_dma && !dma_online && !(waiting && dma_in_flight);
    wire path_failed = ddr_lost || dma_lost ||
                       (running && ((active_ddr && ddr_fault) || (active_dma && dma_frame_fault)));

    wire core_s_ready, core_m_valid, core_cfg_ready, core_commit_ready;
    wire signed [15:0] core_m_data;
    wire core_s_valid = operating && !path_failed &&
                        ((state == SOFT && sample_pending) || state == FEED);
    wire signed [15:0] core_s_data = state == SOFT ? sample_value : $signed(input_beat[15:0]);
    wire consume_soft = operating && reg_read && !reg_write &&
                        reg_addr == 18'd11 && state == SOFT && core_m_valid;
    wire core_m_ready = operating && !path_failed && (state == COLLECT || consume_soft);
    wire sample_take = core_s_ready && core_s_valid;
    wire result_take = core_m_ready && core_m_valid;
    wire cfg_take = cfg_pending && core_cfg_ready && operating;
    wire commit_take = commit_pending && core_commit_ready && operating;
    billet_f1_top #(.TAP_COUNT(TAP_COUNT)) u_billet_f1_top (
        .clk(clk), .rst_n(core_rst_n),
        .s_data(core_s_data), .s_valid(core_s_valid), .s_ready(core_s_ready),
        .m_data(core_m_data), .m_valid(core_m_valid), .m_ready(core_m_ready),
        .cfg_valid(cfg_pending && operating), .cfg_ready(core_cfg_ready),
        .cfg_addr(cfg_index), .cfg_data(cfg_value),
        .commit_valid(commit_pending && operating), .commit_ready(core_commit_ready)
    );

    wire mem_command = operating && !path_failed && (state == READ_REQ || state == WRITE_REQ);
    wire mem_write = state == WRITE_REQ;
    wire [63:0] mem_address = mem_write ? write_address : read_address;
    wire [6:0] valid_bytes = {beat_samples, 1'b0};
    wire [63:0] mem_mask = mem_write ? (64'hffff_ffff_ffff_ffff >> (7'd64 - valid_bytes)) : '1;
    wire mem_rsp_ready = operating && waiting;
    billet_f1_ddr_bridge u_ddr_bridge (
        .clk(clk), .rst_n(core_rst_n),
        .cmd_valid(mem_command && active_ddr), .cmd_ready(ddr_cmd_ready),
        .cmd_write(mem_write), .cmd_address(mem_address[31:6]),
        .cmd_data(output_beat), .cmd_mask(mem_mask),
        .rsp_valid(ddr_rsp_valid), .rsp_ready(mem_rsp_ready && active_ddr), .rsp_data(ddr_rsp_data),
        .online(ddr_online), .fault(ddr_fault),
        .ddr_clk(ddr_clk), .ddr_reset(ddr_reset), .amm_ready(amm_ready),
        .amm_read(amm_read), .amm_write(amm_write), .amm_address(amm_address),
        .amm_readdata(amm_readdata), .amm_writedata(amm_writedata),
        .amm_burstcount(amm_burstcount), .amm_byteenable(amm_byteenable),
        .amm_readdatavalid(amm_readdatavalid)
    );
    billet_f1_dma_stream u_dma_stream (
        .clk(clk), .rst_n(control_rst_n), .flush(!operating),
        .cmd_valid(mem_command && active_dma), .cmd_ready(mem_dma_ready),
        .cmd_write(mem_write), .cmd_addr(mem_address), .cmd_data(output_beat[255:0]),
        .rsp_valid(dma_rsp_valid), .rsp_ready(mem_rsp_ready && active_dma), .rsp_data(dma_rsp_data),
        .rsp_error(dma_rsp_error), .online(dma_online), .in_flight(dma_in_flight),
        .beat(dma_beat), .frame_fault(dma_frame_fault),
        .dma_cmd_valid(dma_cmd_valid), .dma_cmd_write(dma_cmd_write), .dma_cmd_ready(dma_cmd_ready),
        .dma_cmd_addr(dma_cmd_addr), .dma_cmd_bytes(dma_cmd_bytes),
        .dma_cpl_valid(dma_cpl_valid), .dma_cpl_error(dma_cpl_error),
        .dma_cpl_ready(dma_cpl_ready), .dma_abort(dma_abort),
        .dma_tx_valid(dma_tx_valid), .dma_tx_last(dma_tx_last), .dma_tx_ready(dma_tx_ready),
        .dma_tx_data(dma_tx_data), .dma_tx_keep(dma_tx_keep),
        .dma_rx_valid(dma_rx_valid), .dma_rx_last(dma_rx_last), .dma_rx_ready(dma_rx_ready),
        .dma_rx_data(dma_rx_data), .dma_rx_keep(dma_rx_keep)
    );
    wire mem_cmd_take = mem_command && (active_ddr ? ddr_cmd_ready : mem_dma_ready);
    wire mem_rsp_take = mem_rsp_ready && (active_ddr ? ddr_rsp_valid : dma_rsp_valid);
    wire [7:0] transport_error = (active_dma && mem_rsp_take && dma_rsp_error != 0) ? dma_rsp_error :
                    (ddr_lost || dma_lost || (active_dma && mem_rsp_take && dma_abort)) ? ERR_RECOVERY :
                    path_failed ? ERR_TRANSPORT : 8'd0;
    wire mem_rsp_ok = mem_rsp_take && transport_error == 0;
    wire done_now = (consume_soft && completed + 32'd1 == sample_count) ||
                    (state == WRITE_WAIT && mem_rsp_ok && remaining == {26'd0, beat_samples});

    wire sample_slot_ready = operating && state == SOFT && !sample_pending &&
                             !commit_pending && submitted < sample_count;
    wire cfg_slot_ready = operating && !cfg_pending && !commit_pending;
    wire commit_slot_ready = operating && core_commit_ready && !busy && !cfg_pending && !commit_pending;
    wire domains_ready = operating &&
                         (path == PATH_SOFT || (path == PATH_DDR && ddr_online) ||
                          (path == PATH_DMA && dma_online));
    assign role_id = ROLE_ID;
    assign role_version = ROLE_VERSION;
    assign role_status[0] = busy;
    assign role_status[1] = done_sticky;
    assign role_status[2] = error_sticky;
    assign role_status[3] = state == SOFT && core_m_valid;
    assign role_status[4] = sample_slot_ready;
    assign role_status[5] = cfg_slot_ready;
    assign role_status[6] = &written;
    assign role_status[7] = commit_slot_ready;
    assign role_status[8] = domains_ready;
    assign role_status[9] = ddr_online;
    assign role_status[10] = dma_online;
    assign role_status[31:11] = '0;

    // Validate the padded byte ranges before dropping high and alignment bits.
    wire [64:0] logical_bytes = {32'd0, sample_count, 1'b0};
    wire [64:0] padded_bytes = path == PATH_DDR ? ((logical_bytes + 65'd63) & ~65'd63) :
                                                 ((logical_bytes + 65'd31) & ~65'd31);
    wire [63:0] next_input = path == PATH_DDR ? ddr_in_base : host_in_base;
    wire [63:0] next_output = path == PATH_DDR ? ddr_out_base : host_out_base;
    wire [64:0] input_end = {1'b0, next_input} + padded_bytes;
    wire [64:0] output_end = {1'b0, next_output} + padded_bytes;
    wire bad_alignment = (next_input[4:0] != 0 || next_output[4:0] != 0) ||
                         (path == PATH_DDR && (next_input[5] || next_output[5]));
    wire bad_range = input_end[64] || output_end[64] ||
                     (path == PATH_DDR && (input_end > 65'h0_8000_0000 ||
                                          output_end > 65'h0_8000_0000));
    wire overlap = {1'b0, next_input} < output_end && {1'b0, next_output} < input_end;
    wire [5:0] requested_index = reg_wdata[21:16];
    wire clear_status = operating && write_only && reg_addr == 18'd3 && reg_wdata == 64'd4;
    logic [7:0] request_error;

    always @* begin
        request_error = 8'd0;
        if (reg_read && reg_write)
            request_error = ERR_REQUEST;
        else if (write_only && !abort_command) begin
            if (!operating)
                request_error = ERR_OFFLINE;
            else case (reg_addr)
                18'd3: case (reg_wdata)
                    64'd0, 64'd4: ;
                    64'd1: begin
                        if (busy || cfg_pending || sample_pending || commit_pending || core_m_valid)
                            request_error = ERR_BUSY;
                        else if (path == 2'd3)
                            request_error = ERR_PATH;
                        else if (sample_count == 0)
                            request_error = ERR_COUNT;
                        else if (!domains_ready || (path == PATH_DMA && dma_in_flight))
                            request_error = ERR_OFFLINE;
                        else if (path == PATH_DDR && ddr_fault)
                            request_error = ERR_TRANSPORT;
                        else if (path != PATH_SOFT && bad_alignment)
                            request_error = ERR_ALIGN;
                        else if (path != PATH_SOFT && bad_range)
                            request_error = ERR_RANGE;
                        else if (path != PATH_SOFT && overlap)
                            request_error = ERR_OVERLAP;
                    end
                    64'd8: if (!commit_slot_ready) request_error = ERR_COMMIT;
                    default: request_error = ERR_REQUEST;
                endcase
                18'd4: begin
                    if (busy || sample_pending || commit_pending)
                        request_error = ERR_BUSY;
                    else if (reg_wdata[63:34] != 0)
                        request_error = ERR_REQUEST;
                    else if (reg_wdata[33:32] == 2'd3)
                        request_error = ERR_PATH;
                    else if (reg_wdata[31:0] == 0)
                        request_error = ERR_COUNT;
                end
                18'd5, 18'd6, 18'd7, 18'd8:
                    if (busy || sample_pending || commit_pending)
                        request_error = ERR_BUSY;
                18'd9: begin
                    if (reg_wdata[63:22] != 0)
                        request_error = ERR_REQUEST;
                    else if ({1'b0, requested_index} >= 7'(TAP_COUNT))
                        request_error = ERR_INDEX;
                    else if (!cfg_slot_ready)
                        request_error = ERR_BUSY;
                end
                18'd10: begin
                    if (reg_wdata[63:16] != 0)
                        request_error = ERR_REQUEST;
                    else if (!sample_slot_ready)
                        request_error = ERR_SAMPLE;
                end
                default: request_error = ERR_REQUEST;
            endcase
        end else if (reg_read && reg_addr == 18'd11 && !consume_soft)
            request_error = ERR_SAMPLE;
    end

    always @(posedge clk or negedge control_rst_n) begin
        if (!control_rst_n) begin
            reg_rvalid <= 1'b0;
            reg_rdata <= '0;
        end else begin
            reg_rvalid <= reg_read;
            reg_rdata <= '0;
            if (reg_read && !reg_write) begin
                case (reg_addr)
                    18'd0: reg_rdata <= MAGIC;
                    18'd1: reg_rdata <= {ROLE_VERSION, ROLE_ID};
                    18'd2: reg_rdata <= {completed, role_status};
                    18'd4: reg_rdata <= {30'd0, path, sample_count};
                    18'd5: reg_rdata <= ddr_in_base;
                    18'd6: reg_rdata <= ddr_out_base;
                    18'd7: reg_rdata <= host_in_base;
                    18'd8: reg_rdata <= host_out_base;
                    18'd11: if (consume_soft) reg_rdata <= {{48{core_m_data[15]}}, core_m_data};
                    18'd12: reg_rdata <= job_cycles;
                    18'd13: reg_rdata <= ddr_beats;
                    18'd14: reg_rdata <= pcie_beats;
                    18'd15: reg_rdata <= {56'd0, error_code};
                    18'd63, 18'h20000: reg_rdata <= 64'h8926_fc9c_4e62_56d9;
                    18'h20001: reg_rdata <= 64'd65536;
                    18'h20002: reg_rdata <= 64'd64;
                    18'h20003: reg_rdata <= 64'd128;
                    default: ;
                endcase
            end
        end
    end

    wire load_beat = state == READ_WAIT && mem_rsp_ok;
    always @(posedge clk) begin
        if (load_beat)
            input_beat <= active_ddr ? ddr_rsp_data : {256'd0, dma_rsp_data};
        else if (state == FEED && sample_take)
            input_beat <= {16'd0, input_beat[511:16]};
    end
    genvar n;
    generate
        for (n = 0; n < 32; n = n + 1) begin : g_output_lane
            always @(posedge clk) begin
                if (load_beat)
                    output_beat[16*n +: 16] <= 16'd0;
                else if (state == COLLECT && result_take && lane == 5'(n))
                    output_beat[16*n +: 16] <= core_m_data;
            end
        end
    endgenerate

    always @(posedge clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            state <= IDLE;
            done_sticky <= 1'b0;
            error_sticky <= 1'b0;
            error_code <= '0;
            sample_count <= '0;
            completed <= '0;
            submitted <= '0;
            path <= PATH_SOFT;
            active_path <= PATH_SOFT;
            ddr_in_base <= '0;
            ddr_out_base <= '0;
            host_in_base <= '0;
            host_out_base <= '0;
            read_address <= '0;
            write_address <= '0;
            remaining <= '0;
            beat_samples <= '0;
            lane <= '0;
            job_cycles <= '0;
            ddr_beats <= '0;
            pcie_beats <= '0;
            cfg_pending <= 1'b0;
            sample_pending <= 1'b0;
            commit_pending <= 1'b0;
            cfg_index <= '0;
            cfg_value <= '0;
            sample_value <= '0;
            written <= '0;
        end else if (!abort_command) begin
            if (running) job_cycles <= job_cycles + 1'b1;
            if (cfg_take) begin
                cfg_pending <= 1'b0;
                written[cfg_index] <= 1'b1;
            end
            if (commit_take) begin
                commit_pending <= 1'b0;
                written <= '0;
            end
            if (sample_take) begin
                submitted <= submitted + 1'b1;
                if (state == SOFT) sample_pending <= 1'b0;
            end
            if (result_take) completed <= completed + 1'b1;
            if (mem_rsp_ok && active_ddr) ddr_beats <= ddr_beats + 1'b1;
            if (running && active_dma && dma_beat) pcie_beats <= pcie_beats + 1'b1;

            case (state)
                SOFT: if (done_now) state <= IDLE;
                READ_REQ: if (mem_cmd_take) state <= READ_WAIT;
                READ_WAIT: if (load_beat) begin
                    lane <= '0;
                    if (active_ddr && remaining >= 32)
                        beat_samples <= 6'd32;
                    else if (active_dma && remaining >= 16)
                        beat_samples <= 6'd16;
                    else
                        beat_samples <= remaining[5:0];
                    state <= FEED;
                end
                FEED: if (sample_take) state <= COLLECT;
                COLLECT: if (result_take) begin
                    if ({1'b0, lane} + 6'd1 == beat_samples)
                        state <= WRITE_REQ;
                    else begin
                        lane <= lane + 1'b1;
                        state <= FEED;
                    end
                end
                WRITE_REQ: if (mem_cmd_take) state <= WRITE_WAIT;
                WRITE_WAIT: if (mem_rsp_ok) begin
                    remaining <= remaining - {26'd0, beat_samples};
                    if (done_now)
                        state <= IDLE;
                    else begin
                        read_address <= read_address + (active_ddr ? 64'd64 : 64'd32);
                        write_address <= write_address + (active_ddr ? 64'd64 : 64'd32);
                        state <= READ_REQ;
                    end
                end
                IDLE, FAULT: ;
                default: state <= FAULT;
            endcase

            if (write_only && request_error == 0) begin
                case (reg_addr)
                    18'd3: if (reg_wdata == 64'd1) begin
                        state <= path == PATH_SOFT ? SOFT : READ_REQ;
                        active_path <= path;
                        remaining <= sample_count;
                        read_address <= next_input;
                        write_address <= next_output;
                        completed <= '0;
                        submitted <= '0;
                        job_cycles <= '0;
                        ddr_beats <= '0;
                        pcie_beats <= '0;
                        done_sticky <= 1'b0;
                    end else if (reg_wdata == 64'd8)
                        commit_pending <= 1'b1;
                    18'd4: {path, sample_count} <= reg_wdata[33:0];
                    18'd5: ddr_in_base <= reg_wdata;
                    18'd6: ddr_out_base <= reg_wdata;
                    18'd7: host_in_base <= reg_wdata;
                    18'd8: host_out_base <= reg_wdata;
                    18'd9: begin
                        cfg_pending <= 1'b1;
                        cfg_index <= ADDR_W'(requested_index);
                        cfg_value <= reg_wdata[15:0];
                    end
                    18'd10: begin
                        sample_pending <= 1'b1;
                        sample_value <= reg_wdata[15:0];
                    end
                    default: ;
                endcase
            end

            if (done_now)
                done_sticky <= 1'b1;
            else if (clear_status)
                done_sticky <= 1'b0;
            if (clear_status) begin
                error_sticky <= 1'b0;
                error_code <= '0;
            end
            if (request_error != 0 || transport_error != 0) begin
                error_sticky <= 1'b1;
                if (!error_sticky || clear_status)
                    error_code <= transport_error != 0 ? transport_error : request_error;
            end
            if (transport_error != 0) begin
                state <= FAULT;
                done_sticky <= 1'b0;
            end
        end
    end
endmodule
