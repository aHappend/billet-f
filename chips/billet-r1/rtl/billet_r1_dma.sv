`timescale 1ns/1ps

module billet_r1_dma (
    input  wire         clk, reset, start, cancel, export_result,
    input  wire [63:0]  host_base,
    input  wire [31:0]  load_bytes,
    input  wire [25:0]  load_addr,
    output wire         online, busy,
    output logic        done, failed, lost,
    output logic [3:0]  result_index,
    input  wire [127:0] result_word,

    output wire         write_valid,
    output logic [25:0] write_addr,
    output wire [511:0] write_data,
    input  wire         write_ready, write_done, ddr_online,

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
    typedef enum logic [2:0] {D_IDLE, D_PREP, D_POST, D_STREAM, D_STORE, D_WAIT} dma_state_t;
    dma_state_t state;
    logic writing, discard, frame_done, cpl_seen, bad_frame;
    logic rx_quarantine, tx_quarantine;
    localparam logic [3:0] RX_SETTLE_CYCLES = 4'd8;
    logic [3:0] rx_settle;
    logic [63:0] host_addr;
    logic [31:0] bytes_left;
    logic [7:0] frame_bytes;
    logic [3:0] stream_index;
    logic [1:0] stores_left;
    logic second_store;
    logic [1023:0] rx_buffer;

    // Every non-final chunk is a multiple of 64. Only the final export
    // chunk may be shorter, so testing the last 64B slot covers 4KiB splits.
    wire [7:0] frame_limit = host_addr[11:6] == 6'd63 ? 8'd64 : 8'd128;
    wire [7:0] chunk = bytes_left < {24'b0, frame_limit} ? bytes_left[7:0] : frame_limit;
    wire recovering_rx = rx_settle != 0;
    wire expect_rx = state == D_STREAM && !writing && !frame_done;
    wire expect_tx = state == D_STREAM && writing && !frame_done;
    wire rx_take = expect_rx && dma_rx_ready && dma_rx_valid;
    wire tx_take = dma_tx_ready && dma_tx_valid;
    wire extra_rx = !expect_rx && dma_rx_ready && dma_rx_valid;
    wire expected_last = stream_index + 4'd1 == frame_bytes[7:4];
    wire bad_rx = rx_take && (dma_rx_keep != 16'hffff || dma_rx_last != expected_last);
    wire terminal = frame_done || (tx_take && expected_last) ||
                    (rx_take && (expected_last || dma_rx_last));
    wire stop = discard || cancel;

    assign busy = state != D_IDLE;
    assign online = !reset && !dma_abort && !recovering_rx && !rx_quarantine && !tx_quarantine &&
                    (busy || !dma_rx_valid);
    assign dma_cmd_valid = state == D_POST && online && !stop && !dma_rx_valid;
    assign dma_cmd_addr = host_addr;
    assign dma_cmd_write = writing;
    assign dma_cmd_bytes = {18'b0, frame_bytes};
    assign dma_cpl_ready = 1'b1;
    assign dma_tx_valid = expect_tx && !dma_abort && !reset;
    assign dma_tx_last = expected_last;
    assign dma_tx_data = result_word;
    assign dma_tx_keep = '1;
    assign dma_rx_ready = !dma_abort && !reset;
    assign write_valid = state == D_STORE && !stop && !dma_abort;
    assign write_data = second_store ? rx_buffer[1023:512] : rx_buffer[511:0];

    // A reset prefix can replay without LAST. Drain it and require quiet
    // across the shell RX FIFO's four-stage pointer sync and show-ahead settling.
    always @(posedge clk) begin
        if (reset || dma_abort || (recovering_rx && dma_rx_valid))
            rx_settle <= RX_SETTLE_CYCLES;
        else if (recovering_rx)
            rx_settle <= rx_settle - 1'b1;
    end

    always @(posedge clk)
        if (rx_take)
            rx_buffer[{stream_index[2:0], 7'b0} +: 128] <= dma_rx_data;

    always @(posedge clk) begin
        if (reset) begin
            state <= D_IDLE;
            writing <= 1'b0;
            discard <= 1'b0;
            frame_done <= 1'b0;
            cpl_seen <= 1'b0;
            bad_frame <= 1'b0;
            rx_quarantine <= 1'b0;
            tx_quarantine <= 1'b0;
            host_addr <= '0;
            bytes_left <= '0;
            frame_bytes <= '0;
            stream_index <= '0;
            stores_left <= '0;
            second_store <= 1'b0;
            result_index <= '0;
            write_addr <= '0;
            done <= 1'b0;
            failed <= 1'b0;
            lost <= 1'b0;
        end else begin
            done <= 1'b0;
            failed <= 1'b0;
            lost <= 1'b0;
            if (busy && cancel)
                discard <= 1'b1;
            if (extra_rx && !recovering_rx)
                rx_quarantine <= !dma_rx_last;
            if (rx_take && expected_last && !dma_rx_last)
                rx_quarantine <= 1'b1;
            if (dma_abort) begin
                rx_quarantine <= 1'b0;
                tx_quarantine <= 1'b0;
            end

            case (state)
                D_IDLE: if (start) begin
                    writing <= export_result;
                    host_addr <= host_base;
                    bytes_left <= export_result ? 32'd144 : load_bytes;
                    write_addr <= load_addr;
                    result_index <= '0;
                    discard <= 1'b0;
                    state <= D_PREP;
                end
                D_PREP, D_POST: begin
                    if (stop || dma_abort) begin
                        lost <= dma_abort;
                        state <= D_IDLE;
                    end else if (state == D_PREP) begin
                        frame_bytes <= chunk;
                        state <= D_POST;
                    end else if (dma_cmd_valid && dma_cmd_ready) begin
                        frame_done <= 1'b0;
                        cpl_seen <= 1'b0;
                        bad_frame <= 1'b0;
                        stream_index <= '0;
                        state <= D_STREAM;
                    end
                end
                D_STREAM: begin
                    // Cancellation discards the frame, not the native
                    // obligations. Finish TX or drain RX and its completion.
                    if (tx_take)
                        result_index <= result_index + 1'b1;
                    if (tx_take || rx_take)
                        stream_index <= stream_index + 1'b1;
                    if (terminal)
                        frame_done <= 1'b1;
                    if (bad_rx || extra_rx)
                        bad_frame <= 1'b1;
                    if (dma_cpl_valid)
                        cpl_seen <= 1'b1;

                    if (dma_abort) begin
                        lost <= 1'b1;
                        state <= D_IDLE;
                    end else if (dma_cpl_valid && (dma_cpl_error || cpl_seen || (writing && !terminal))) begin
                        failed <= 1'b1;
                        state <= D_IDLE;
                        if (writing)
                            tx_quarantine <= 1'b1;
                        else if (!(frame_done || (rx_take && dma_rx_last)))
                            rx_quarantine <= 1'b1;
                    end else if (terminal && (cpl_seen || dma_cpl_valid)) begin
                        if (stop || bad_frame || bad_rx || extra_rx) begin
                            failed <= bad_frame || bad_rx || extra_rx;
                            state <= D_IDLE;
                        end else begin
                            host_addr <= host_addr + {56'b0, frame_bytes};
                            bytes_left <= bytes_left - {24'b0, frame_bytes};
                            if (!writing) begin
                                stores_left <= frame_bytes[7:6];
                                second_store <= 1'b0;
                                state <= D_STORE;
                            end else if (bytes_left == {24'b0, frame_bytes}) begin
                                done <= 1'b1;
                                state <= D_IDLE;
                            end else
                                state <= D_PREP;
                        end
                    end
                end
                D_STORE: begin
                    if (stop || dma_abort || !ddr_online) begin
                        lost <= dma_abort || !ddr_online;
                        state <= D_IDLE;
                    end else if (write_valid && write_ready)
                        state <= D_WAIT;
                end
                D_WAIT: begin
                    if (!ddr_online) begin
                        lost <= 1'b1;
                        state <= D_IDLE;
                    end else if (write_done) begin
                        write_addr <= write_addr + 1'b1;
                        if (stop || dma_abort) begin
                            lost <= dma_abort;
                            state <= D_IDLE;
                        end else if (stores_left == 2) begin
                            stores_left <= 1;
                            second_store <= 1'b1;
                            state <= D_STORE;
                        end else if (bytes_left != 0)
                            state <= D_PREP;
                        else begin
                            done <= 1'b1;
                            state <= D_IDLE;
                        end
                    end
                end
                default: state <= D_IDLE;
            endcase
        end
    end
endmodule
