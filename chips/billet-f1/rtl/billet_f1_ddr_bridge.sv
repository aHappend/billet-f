`timescale 1ns/1ps

module billet_f1_ddr_bridge (
    input  wire         clk, rst_n,
    input  wire         cmd_valid, cmd_write,
    output wire         cmd_ready,
    input  wire [25:0]  cmd_address,
    input  wire [511:0] cmd_data,
    input  wire [63:0]  cmd_mask,
    output logic        rsp_valid,
    input  wire         rsp_ready,
    output wire [511:0] rsp_data,
    output wire         online, fault,

    input  wire         ddr_clk, ddr_reset, amm_ready,
    output wire         amm_read, amm_write,
    output wire [25:0]  amm_address,
    input  wire [511:0] amm_readdata,
    output wire [511:0] amm_writedata,
    output wire [6:0]   amm_burstcount,
    output wire [63:0]  amm_byteenable,
    input  wire         amm_readdatavalid
);
    wire link_reset = !rst_n || ddr_reset;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] role_release, ddr_release, native_release;
    always @(posedge clk or posedge link_reset)
        if (link_reset) role_release <= '0;
        else role_release <= {role_release[0], 1'b1};
    always @(posedge ddr_clk or posedge link_reset)
        if (link_reset) ddr_release <= '0;
        else ddr_release <= {ddr_release[0], 1'b1};
    always @(posedge ddr_clk or posedge ddr_reset)
        if (ddr_reset) native_release <= '0;
        else native_release <= {native_release[0], 1'b1};

    wire role_link_n = role_release[1];
    wire ddr_link_n = ddr_release[1];
    wire ddr_run_n = native_release[1];
    logic link_up_ddr, fault_ddr, req_toggle, ack_toggle /* synthesis preserve dont_replicate */;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] up_sync, fault_sync, req_sync, ack_sync /* synthesis preserve dont_replicate */;

    // The toggle selects one of two RAM slots, not a second outstanding credit.
    // The producer writes before the synchronized toggle permits the read, and
    // cannot reuse the slot until the transaction retires. No mixed-port collision.
    localparam int REQ_WIDTH = 1 + 26 + 512 + 64;
    (* ramstyle = "M20K, no_rw_check" *) logic [REQ_WIDTH-1:0] req_mailbox [0:1];
    (* ramstyle = "M20K, no_rw_check" *) logic [511:0] rsp_mailbox [0:1];
    logic [511:0] rsp_payload;
    logic pending, pending_read;

    assign online = role_link_n && up_sync[1];
    assign fault = role_link_n && fault_sync[1];
    assign cmd_ready = online && !fault && !pending && !rsp_valid;
    wire post_request = cmd_valid && cmd_ready;
    wire capture_response = online && pending && ack_sync[1] == req_toggle;
    assign rsp_data = rsp_payload;

    always @(posedge clk) begin
        if (post_request)
            req_mailbox[!req_toggle] <= {cmd_write, cmd_address, cmd_data, cmd_mask};
        if (capture_response && pending_read)
            rsp_payload <= rsp_mailbox[req_toggle];
    end
    always @(posedge clk or negedge role_link_n) begin
        if (!role_link_n) begin
            up_sync <= '0;
            fault_sync <= '0;
            ack_sync <= '0;
            req_toggle <= 1'b0;
            pending <= 1'b0;
            pending_read <= 1'b0;
            rsp_valid <= 1'b0;
        end else begin
            up_sync <= {up_sync[0], link_up_ddr};
            fault_sync <= {fault_sync[0], fault_ddr};
            ack_sync <= {ack_sync[0], ack_toggle};
            if (post_request) begin
                req_toggle <= !req_toggle;
                pending <= 1'b1;
                pending_read <= !cmd_write;
            end
            if (capture_response) begin
                pending <= 1'b0;
                rsp_valid <= 1'b1;
            end else if (rsp_ready)
                rsp_valid <= 1'b0;
        end
    end

    typedef enum logic [2:0] {DDR_IDLE, DDR_FETCH, DDR_ISSUE, DDR_WAIT_READ, DDR_STORE_READ} ddr_state_t;
    ddr_state_t state;
    logic [REQ_WIDTH-1:0] fetched_request, native_request;
    logic [511:0] native_read_data;
    wire op_write;
    assign {op_write, amm_address, amm_writedata, amm_byteenable} = native_request;
    wire take_request = link_up_ddr && !fault_ddr && state == DDR_IDLE &&
                        req_sync[1] != ack_toggle;
    wire accept_request = state == DDR_ISSUE && amm_ready;
    wire receive_data = amm_readdatavalid &&
                        (state == DDR_WAIT_READ || (accept_request && !op_write));
    wire store_read = state == DDR_STORE_READ;
    wire native_done = (accept_request && op_write) || store_read;

    assign amm_read = ddr_run_n && state == DDR_ISSUE && !op_write;
    assign amm_write = ddr_run_n && state == DDR_ISSUE && op_write;
    assign amm_burstcount = (amm_read || amm_write) ? 7'd1 : 7'd0;

    // Reset the link epoch, not the live Avalon request. Once Avalon sees a
    // request it must retire normally unless the Avalon domain itself resets.
    always @(posedge ddr_clk or negedge ddr_link_n) begin
        if (!ddr_link_n) begin
            link_up_ddr <= 1'b0;
            fault_ddr <= 1'b0;
            req_sync <= '0;
            ack_toggle <= 1'b0;
        end else begin
            req_sync <= {req_sync[0], req_toggle};
            if (state == DDR_IDLE && !amm_readdatavalid)
                link_up_ddr <= 1'b1;
            if (link_up_ddr && amm_readdatavalid && !receive_data)
                fault_ddr <= 1'b1;
            if (link_up_ddr && native_done)
                ack_toggle <= req_sync[1];
        end
    end

    always @(posedge ddr_clk) begin
        if (take_request)
            fetched_request <= req_mailbox[req_sync[1]];
        if (state == DDR_FETCH)
            native_request <= fetched_request;
        // Stage at the Avalon boundary so the RAM ports are not on the native I/O paths.
        native_read_data <= amm_readdata;
        if (link_up_ddr && store_read)
            rsp_mailbox[req_sync[1]] <= native_read_data;
    end

    always @(posedge ddr_clk or negedge ddr_run_n) begin
        if (!ddr_run_n)
            state <= DDR_IDLE;
        else case (state)
            DDR_IDLE: if (take_request) state <= DDR_FETCH;
            DDR_FETCH: state <= DDR_ISSUE;
            DDR_ISSUE: if (accept_request) begin
                if (op_write) state <= DDR_IDLE;
                else state <= receive_data ? DDR_STORE_READ : DDR_WAIT_READ;
            end
            DDR_WAIT_READ: if (receive_data) state <= DDR_STORE_READ;
            DDR_STORE_READ: state <= DDR_IDLE;
            default: state <= DDR_IDLE;
        endcase
    end
endmodule
