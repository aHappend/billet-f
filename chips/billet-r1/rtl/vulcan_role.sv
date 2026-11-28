`timescale 1ns/1ps

module vulcan_role (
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
    localparam logic [63:0] MAGIC = 64'h42494c4c45545231;
    localparam logic [63:0] DDR_LIMIT = 64'h76000000;
    localparam logic [32:0] DDR_BEATS = 33'h01d80000;
    localparam logic [7:0] ERR_BUSY = 8'd1, ERR_REQUEST = 8'd2, ERR_INCOMPLETE = 8'd3,
                           ERR_COUNT = 8'd5, ERR_ALIGN = 8'd6, ERR_RANGE = 8'd7,
                           ERR_OVERLAP = 8'd8, ERR_OFFLINE = 8'd11, ERR_TRANSPORT = 8'd12,
                           ERR_RECOVERY = 8'd13, ERR_CANCELLED = 8'd14;

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] control_release;
    always @(posedge clk or posedge reset) begin
        if (reset) control_release <= '0;
        else control_release <= {control_release[0], 1'b1};
    end
    wire ctrl_reset = !control_release[1];

    typedef enum logic [3:0] {
        IDLE, PUSH_SEND, PUSH_WAIT, SCAN_START, SCAN_RUN, SCAN_SORT, DMA_START, DMA_RUN, RETIRE
    } role_state_t;
    role_state_t state;
    logic done, result_valid, exporting;
    logic [7:0] error_code;
    wire busy = state != IDLE;
    wire scan_phase = state == SCAN_START || state == SCAN_RUN || state == SCAN_SORT;
    wire dma_phase = state == DMA_START || state == DMA_RUN;

    logic [63:0] config_word [0:7];
    logic [7:0] cfg_set, staged_set, sig_set;
    logic [31:0] int4_set;
    logic [511:0] staged_beat, query_signature;
    logic [2047:0] query_int4;
    wire [63:0] sig_base = config_word[0];
    wire [63:0] desc_base = config_word[1];
    wire [63:0] n_word = config_word[2];
    wire [63:0] mode_word = config_word[3];
    wire [63:0] mask_word = cfg_set[4] ? config_word[4] : 64'b0;
    wire [63:0] load_base = config_word[5];
    wire [63:0] host_base = config_word[6];
    wire [63:0] length_word = config_word[7];
    wire [31:0] count = n_word[31:0];
    wire mode512 = mode_word[0];
    wire [31:0] mask = mask_word[31:0];
    wire [31:0] length = length_word[31:0];
    wire [32:0] count_wide = {1'b0, count};
    wire [32:0] sig_count = mode512 ? count_wide : (count_wide + 33'd1) >> 1;
    wire [32:0] desc_count = (count_wide + 33'd3) >> 2;
    wire [32:0] sig_end = {7'b0, sig_base[31:6]} + sig_count;
    wire [32:0] desc_end = {7'b0, desc_base[31:6]} + desc_count;
    wire [32:0] load_end = {7'b0, load_base[31:6]} + {7'b0, length[31:6]};
    wire [31:0] host_span = reg_wdata == 64'd6 ? 32'd143 : length - 32'd1;
    wire query_set = mode512 ? (&sig_set && &int4_set) : (&sig_set[3:0] && &int4_set[15:0]);

    wire ddr_online, ddr_fault, scanning, candidate_valid, write_ready, write_pending, write_done;
    wire dma_online, dma_busy, dma_done, dma_failed, dma_lost, dma_write_valid;
    wire [25:0] dma_write_addr;
    wire [511:0] dma_write_data;
    wire [3:0] dma_result_index;
    wire [31:0] candidate_ordinal, returned_beats, accepted_bursts;
    wire [511:0] signature;
    wire [79:0] descriptor;
    wire [31:0] metadata = descriptor[63:32];
    wire eligible = mask == 0 || |(metadata & mask);

    wire command = reg_write && !reg_read && reg_addr == 18'd3;
    wire abort_command = command && reg_wdata == 64'd3;
    wire cfg_address = reg_addr >= 18'd4 && reg_addr <= 18'd11;
    wire stage_address = reg_addr >= 18'd16 && reg_addr <= 18'd23;
    wire sig_address = reg_addr >= 18'd32 && reg_addr <= 18'd39;
    wire int4_address = reg_addr >= 18'd64 && reg_addr <= 18'd95;
    wire [2:0] cfg_index = reg_addr[2:0] - 3'd4;
    logic [7:0] request_error;

    always_comb begin
        request_error = '0;
        if (reg_write) begin
            if (reg_read)
                request_error = ERR_REQUEST;
            else if (busy) begin
                if (!abort_command)
                    request_error = ERR_BUSY;
            end else if (command) begin
                case (reg_wdata)
                    64'd1: begin
                        if (!cfg_set[5] || !(&staged_set))       request_error = ERR_INCOMPLETE;
                        else if (load_base[5:0] != 0)           request_error = ERR_ALIGN;
                        else if (load_base >= DDR_LIMIT)        request_error = ERR_RANGE;
                        else if (ddr_fault)                     request_error = ERR_TRANSPORT;
                        else if (!ddr_online)                   request_error = ERR_OFFLINE;
                    end
                    64'd2: begin
                        if (n_word[63:32] != 0)                 request_error = ERR_COUNT;
                        else if (!cfg_set[2] || (count != 0 && (!(&cfg_set[3:0]) || !query_set)))
                            request_error = ERR_INCOMPLETE;
                        else if (mode_word[63:32] != 0 || mode_word[15:1] != 0 || mask_word[63:32] != 0)
                            request_error = ERR_REQUEST;
                        else if (sig_base[5:0] != 0 || desc_base[5:0] != 0)
                            request_error = ERR_ALIGN;
                        else if (sig_base >= DDR_LIMIT || desc_base >= DDR_LIMIT ||
                                 sig_end > DDR_BEATS || desc_end > DDR_BEATS)
                            request_error = ERR_RANGE;
                        else if (count != 0 && {7'b0, sig_base[31:6]} < desc_end &&
                                 {7'b0, desc_base[31:6]} < sig_end)
                            request_error = ERR_OVERLAP;
                        else if (count != 0 && ddr_fault)       request_error = ERR_TRANSPORT;
                        else if (count != 0 && !ddr_online)     request_error = ERR_OFFLINE;
                    end
                    64'd3, 64'd4: ;
                    64'd5: begin
                        if (!(&cfg_set[7:5]))                    request_error = ERR_INCOMPLETE;
                        else if (length_word[63:32] != 0 || length == 0)
                            request_error = ERR_COUNT;
                        else if (host_base[5:0] != 0 || load_base[5:0] != 0 || length[5:0] != 0)
                            request_error = ERR_ALIGN;
                        else if (load_base >= DDR_LIMIT || load_end > DDR_BEATS ||
                                 ~host_base < {32'b0, host_span})
                            request_error = ERR_RANGE;
                        else if (ddr_fault)                     request_error = ERR_TRANSPORT;
                        else if (!ddr_online || !dma_online)    request_error = ERR_OFFLINE;
                    end
                    64'd6: begin
                        if (!cfg_set[6] || !result_valid)        request_error = ERR_INCOMPLETE;
                        else if (host_base[5:0] != 0)           request_error = ERR_ALIGN;
                        else if (~host_base < {32'b0, host_span}) request_error = ERR_RANGE;
                        else if (!dma_online)                   request_error = ERR_OFFLINE;
                    end
                    default: request_error = ERR_REQUEST;
                endcase
            end else if (!(cfg_address || stage_address || sig_address || int4_address))
                request_error = ERR_REQUEST;
        end
    end

    wire active_ddr = state == PUSH_SEND || state == PUSH_WAIT ||
                      (scan_phase && count != 0) || (dma_phase && !exporting);
    wire link_lost = (active_ddr && !ddr_online) || (dma_phase && (dma_abort || dma_lost));
    wire transport_error = (active_ddr && ddr_fault) || (dma_phase && dma_failed);
    wire stop_now = busy && state != RETIRE &&
                    (abort_command || request_error != 0 || link_lost || transport_error);
    wire cancel = state == RETIRE || stop_now;
    wire config_write = !ctrl_reset && !busy && reg_write && request_error == 0 && !command;

    assign role_id = MAGIC[63:32];
    assign role_version = 32'd1;
    assign role_status = {16'b0, error_code, 3'b0, result_valid, dma_online,
                          (ddr_online && !ddr_fault), done, busy};

    billet_r1_scan scanner (
        .clk, .reset, .ddr_clk, .ddr_reset, .online(ddr_online), .fault(ddr_fault),
        .start(state == SCAN_START && !cancel), .cancel, .mode512, .count,
        .sig_base(sig_base[31:6]), .desc_base(desc_base[31:6]),
        .scanning, .candidate_valid, .ordinal(candidate_ordinal), .signature, .descriptor,
        .returned_beats, .accepted_bursts,
        .write_valid((state == PUSH_SEND && !cancel) || dma_write_valid),
        .write_addr(state == PUSH_SEND ? load_base[31:6] : dma_write_addr),
        .write_data(state == PUSH_SEND ? staged_beat : dma_write_data),
        .write_ready, .write_pending, .write_done,
        .amm_ready, .amm_readdatavalid, .amm_readdata, .amm_read, .amm_write,
        .amm_address, .amm_writedata, .amm_burstcount, .amm_byteenable
    );

    wire score_valid, score_eligible;
    wire [31:0] score_id, score_ordinal;
    wire [9:0] score_hamming;
    wire signed [44:0] score;
    billet_r1_score scoring (
        .clk, .clear(state != SCAN_RUN || cancel), .in_valid(candidate_valid),
        .mode512, .eligible, .signature, .query_signature, .query_int4,
        .query_scale(mode_word[31:16]), .doc_scale(descriptor[79:64]),
        .doc_id(descriptor[31:0]), .ordinal(candidate_ordinal),
        .out_valid(score_valid), .out_eligible(score_eligible), .out_id(score_id),
        .out_ordinal(score_ordinal), .out_hamming(score_hamming), .out_score(score)
    );

    wire [127:0] worst_row;
    billet_r1_topk topk (
        .clk, .clear(ctrl_reset || state == SCAN_START),
        .offer(state == SCAN_RUN && !cancel && score_valid && score_eligible),
        .drain(state == SCAN_SORT && !cancel),
        .score, .doc_id(score_id), .ordinal(score_ordinal), .hamming(score_hamming), .worst_row
    );

    logic [127:0] result_words [0:8];
    billet_r1_dma dma (
        .clk, .reset(ctrl_reset), .start(state == DMA_START && !cancel), .cancel,
        .export_result(exporting), .host_base, .load_bytes(length), .load_addr(load_base[31:6]),
        .online(dma_online), .busy(dma_busy), .done(dma_done), .failed(dma_failed), .lost(dma_lost),
        .result_index(dma_result_index), .result_word(result_words[dma_result_index]),
        .write_valid(dma_write_valid), .write_addr(dma_write_addr), .write_data(dma_write_data),
        .write_ready, .write_done, .ddr_online,
        .dma_cmd_valid, .dma_cmd_write, .dma_cmd_ready, .dma_cmd_addr, .dma_cmd_bytes,
        .dma_cpl_valid, .dma_cpl_error, .dma_abort, .dma_cpl_ready,
        .dma_tx_valid, .dma_tx_last, .dma_tx_ready, .dma_tx_data, .dma_tx_keep,
        .dma_rx_valid, .dma_rx_last, .dma_rx_ready, .dma_rx_data, .dma_rx_keep
    );

    genvar i;
    generate
        for (i = 0; i < 8; i = i + 1) begin : g_config
            always @(posedge clk) begin
                if (ctrl_reset)
                    config_word[i] <= '0;
                else if (config_write && cfg_address && cfg_index == 3'(i))
                    config_word[i] <= reg_wdata;
            end
        end
    endgenerate
    always @(posedge clk) begin
        if (config_write && stage_address)
            staged_beat[{reg_addr[2:0], 6'b0} +: 64] <= reg_wdata;
        if (config_write && sig_address)
            query_signature[{reg_addr[2:0], 6'b0} +: 64] <= reg_wdata;
        if (config_write && int4_address)
            query_int4[{reg_addr[4:0], 6'b0} +: 64] <= reg_wdata;
    end

    logic [63:0] scan_cycles;
    logic [31:0] scored, eligible_count, streak, longest;
    wire [31:0] kept = eligible_count > 8 ? 32'd8 : eligible_count;
    logic [3:0] sort_index;
    // For N > 0, cycles minus N, the 8-cycle fetch-to-heap latency and the
    // 9-cycle result drain measures DDR prefetch startup plus starvation.
    wire pipeline_empty = !scanning && scored == count;
    always @(posedge clk) begin
        if (ctrl_reset || state == SCAN_START) begin
            scan_cycles <= '0;
            scored <= '0;
            eligible_count <= '0;
            streak <= '0;
            longest <= '0;
        end else if (scan_phase && !cancel) begin
            scan_cycles <= scan_cycles + 1'b1;
            if (state == SCAN_RUN && score_valid) begin
                scored <= scored + 1'b1;
                if (score_eligible)
                    eligible_count <= eligible_count + 1'b1;
                streak <= streak + 1'b1;
                if (streak == longest)
                    longest <= longest + 1'b1;
            end else
                streak <= '0;
        end
    end

    // Hide the working result words until every row and the header commit.
    always @(posedge clk) begin
        if (state == SCAN_RUN && pipeline_empty && !cancel)
            result_words[0] <= {32'b0, eligible_count, scored, kept};
        if (state == SCAN_SORT && !cancel)
            result_words[sort_index] <= worst_row;
    end

    wire [127:0] result_rword = result_words[reg_addr[4:1]];
    always @(posedge clk) begin
        if (ctrl_reset) begin
            reg_rvalid <= 1'b0;
            reg_rdata <= '0;
        end else begin
            reg_rvalid <= reg_read;
            if (reg_read) begin
                case (reg_addr)
                    18'd0:  reg_rdata <= MAGIC;
                    18'd1:  reg_rdata <= 64'd1;
                    18'd2:  reg_rdata <= {32'b0, role_status};
                    18'd12: reg_rdata <= scan_cycles;
                    18'd13: reg_rdata <= {32'b0, returned_beats};
                    18'd14: reg_rdata <= {32'b0, accepted_bursts};
                    18'd15: reg_rdata <= {32'b0, longest};
                    default: begin
                        if (cfg_address)
                            reg_rdata <= config_word[cfg_index];
                        else if (stage_address && staged_set[reg_addr[2:0]])
                            reg_rdata <= staged_beat[{reg_addr[2:0], 6'b0} +: 64];
                        else if (sig_address && sig_set[reg_addr[2:0]])
                            reg_rdata <= query_signature[{reg_addr[2:0], 6'b0} +: 64];
                        else if (int4_address && int4_set[reg_addr[4:0]])
                            reg_rdata <= query_int4[{reg_addr[4:0], 6'b0} +: 64];
                        else if (result_valid && reg_addr >= 18'd128 && reg_addr <= 18'd145)
                            reg_rdata <= reg_addr[0] ? result_rword[127:64] : result_rword[63:0];
                        else
                            reg_rdata <= '0;
                    end
                endcase
            end
        end
    end

    always @(posedge clk) begin
        if (ctrl_reset) begin
            state <= IDLE;
            done <= 1'b0;
            result_valid <= 1'b0;
            error_code <= '0;
            exporting <= 1'b0;
            cfg_set <= '0;
            staged_set <= '0;
            sig_set <= '0;
            int4_set <= '0;
            sort_index <= '0;
        end else if (stop_now) begin
            state <= RETIRE;
            error_code <= abort_command ? ERR_CANCELLED :
                          request_error != 0 ? request_error :
                          link_lost ? ERR_RECOVERY : ERR_TRANSPORT;
            done <= 1'b0;
            result_valid <= 1'b0;
        end else case (state)
            IDLE: begin
                if (request_error != 0 || abort_command) begin
                    error_code <= abort_command ? ERR_CANCELLED : request_error;
                    done <= 1'b1;
                    result_valid <= 1'b0;
                end else if (command) begin
                    error_code <= '0;
                    done <= 1'b0;
                    if (reg_wdata != 64'd6)
                        result_valid <= 1'b0;
                    case (reg_wdata)
                        64'd1: state <= PUSH_SEND;
                        64'd2: state <= SCAN_START;
                        64'd5, 64'd6: begin
                            exporting <= reg_wdata == 64'd6;
                            state <= DMA_START;
                        end
                        default: ;
                    endcase
                end else if (config_write) begin
                    if (cfg_address)  cfg_set[cfg_index] <= 1'b1;
                    if (stage_address) staged_set[reg_addr[2:0]] <= 1'b1;
                    if (sig_address)  sig_set[reg_addr[2:0]] <= 1'b1;
                    if (int4_address) int4_set[reg_addr[4:0]] <= 1'b1;
                end
            end
            PUSH_SEND: if (write_ready) state <= PUSH_WAIT;
            PUSH_WAIT: if (write_done) begin
                state <= IDLE;
                done <= 1'b1;
            end
            SCAN_START: state <= SCAN_RUN;
            SCAN_RUN: if (pipeline_empty) begin
                sort_index <= 4'd8;
                state <= SCAN_SORT;
            end
            SCAN_SORT: begin
                sort_index <= sort_index - 1'b1;
                if (sort_index == 1) begin
                    result_valid <= 1'b1;
                    done <= 1'b1;
                    state <= IDLE;
                end
            end
            DMA_START: state <= DMA_RUN;
            DMA_RUN: if (dma_done) begin
                done <= 1'b1;
                state <= IDLE;
            end
            RETIRE: if (!write_pending && !scanning && !dma_busy) begin
                done <= 1'b1;
                state <= IDLE;
            end
            default: state <= IDLE;
        endcase
    end
endmodule
