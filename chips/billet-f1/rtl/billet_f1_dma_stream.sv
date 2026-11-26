`timescale 1ns/1ps

module billet_f1_dma_stream (
    input  wire         clk, rst_n, flush,
    input  wire         cmd_valid, cmd_write,
    output wire         cmd_ready,
    input  wire [63:0]  cmd_addr,
    input  wire [255:0] cmd_data,
    output wire         rsp_valid,
    input  wire         rsp_ready,
    output logic [255:0] rsp_data,
    output logic [7:0]  rsp_error,
    output wire         online, in_flight, beat, frame_fault,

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
    typedef enum logic [1:0] {DMA_IDLE, DMA_FRAME, DMA_LOST, DMA_RSP} dma_state_t;
    dma_state_t state;
    logic discard, writing, upper, frame_done, completion_seen, bad_frame;
    logic [255:0] write_data;
    logic [4:0] loss_timer;
    wire command = dma_cmd_valid && dma_cmd_ready;
    wire tx_take = dma_tx_valid && dma_tx_ready;
    wire rx_take = dma_rx_valid && dma_rx_ready;
    wire cpl_error = dma_cpl_valid && dma_cpl_error;
    wire bad_rx = rx_take && (dma_rx_keep != 16'hffff || dma_rx_last != upper);

    assign in_flight = state != DMA_IDLE;
    assign online = rst_n && !dma_abort && !discard;
    assign cmd_ready = online && !flush && state == DMA_IDLE && dma_cmd_ready;
    assign dma_cmd_valid = online && !flush && state == DMA_IDLE && cmd_valid;
    assign dma_cmd_write = cmd_write;
    assign dma_cmd_addr = cmd_addr;
    assign dma_cmd_bytes = 26'd32;
    assign dma_cpl_ready = 1'b1;
    assign dma_tx_valid = rst_n && !dma_abort && state == DMA_FRAME && writing && !frame_done;
    assign dma_rx_ready = rst_n && !dma_abort && state == DMA_FRAME && !writing && !frame_done;
    assign dma_tx_data = upper ? write_data[255:128] : write_data[127:0];
    assign dma_tx_last = upper;
    assign dma_tx_keep = 16'hffff;
    assign beat = tx_take || rx_take;
    assign frame_fault = bad_frame && in_flight && !discard;
    assign rsp_valid = state == DMA_RSP;

    always @(posedge clk) begin
        if (command && cmd_write)
            write_data <= cmd_data;
        if (rx_take) begin
            if (upper) rsp_data[255:128] <= dma_rx_data;
            else       rsp_data[127:0] <= dma_rx_data;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= DMA_IDLE;
            discard <= 1'b0;
            writing <= 1'b0;
            upper <= 1'b0;
            frame_done <= 1'b0;
            completion_seen <= 1'b0;
            bad_frame <= 1'b0;
            loss_timer <= '0;
            rsp_error <= '0;
        end else case (state)
            DMA_IDLE: if (command) begin
                state <= DMA_FRAME;
                writing <= cmd_write;
                upper <= 1'b0;
                frame_done <= 1'b0;
                completion_seen <= 1'b0;
                bad_frame <= 1'b0;
                rsp_error <= '0;
            end
            DMA_FRAME: begin
                // Software abort drops only the role result. A posted write
                // still owes both TX halves; a posted read still owes RX drain.
                if (flush)
                    discard <= 1'b1;
                if (beat) begin
                    upper <= 1'b1;
                    if ((writing && upper) || (rx_take && dma_rx_last))
                        frame_done <= 1'b1;
                end
                if (bad_rx)
                    bad_frame <= 1'b1;
                if (dma_cpl_valid)
                    completion_seen <= 1'b1;

                if (cpl_error || (writing && dma_cpl_valid && !(frame_done || (tx_take && upper)))) begin
                    rsp_error <= 8'd12;
                    state <= DMA_RSP;
                end else if (dma_abort) begin
                    // The shell combines reset and native fault on dma_abort.
                    // A fault completion can lag that flag through its FIFO.
                    if (discard || flush)
                        state <= DMA_RSP;
                    else begin
                        loss_timer <= '1;
                        state <= DMA_LOST;
                    end
                end else if (completion_seen && frame_done) begin
                    rsp_error <= bad_frame ? 8'd12 : 8'd0;
                    state <= DMA_RSP;
                end
            end
            DMA_LOST: begin
                if (cpl_error || bad_frame || !dma_abort || loss_timer == 0 || flush) begin
                    rsp_error <= (cpl_error || bad_frame) ? 8'd12 : 8'd13;
                    discard <= flush;
                    state <= DMA_RSP;
                end else
                    loss_timer <= loss_timer - 1'b1;
            end
            DMA_RSP: if (rsp_ready || discard || flush) begin
                discard <= 1'b0;
                state <= DMA_IDLE;
            end
            default: state <= DMA_IDLE;
        endcase
    end
endmodule
