`timescale 1ns/1ps

module billet_r1_scan (
    input  wire         clk, reset, ddr_clk, ddr_reset,
    output wire         online, fault,
    input  wire         start, cancel, mode512,
    input  wire [31:0]  count,
    input  wire [25:0]  sig_base, desc_base,
    output logic        scanning,
    output logic        candidate_valid,
    output logic [31:0] ordinal,
    output wire [511:0] signature,
    output wire [79:0]  descriptor,
    output logic [31:0] returned_beats, accepted_bursts,

    input  wire         write_valid,
    input  wire [25:0]  write_addr,
    input  wire [511:0] write_data,
    output wire         write_ready,
    output logic        write_pending, write_done,

    input  wire         amm_ready, amm_readdatavalid,
    input  wire [511:0] amm_readdata,
    output wire         amm_read, amm_write,
    output wire [25:0]  amm_address,
    output wire [511:0] amm_writedata,
    output wire [6:0]   amm_burstcount,
    output wire [63:0]  amm_byteenable
);
    // Like the Billet-F1 bridge, reset the ownership epoch separately from
    // the native port: an exposed Avalon request survives a role-only reset.
    wire link_reset = reset || ddr_reset;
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
    wire native_run = native_release[1];
    logic link_up_ddr, fault_ddr, wr_req, wr_ack /* synthesis preserve dont_replicate */;
    logic [1:0] bank_req, bank_ack /* synthesis preserve dont_replicate */;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] up_sync, fault_sync, wr_req_sync, wr_ack_sync /* synthesis preserve dont_replicate */;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] bank_req_meta, bank_req_sync, bank_ack_meta, bank_ack_sync /* synthesis preserve dont_replicate */;

    // Each bank owns up to 128 consecutive vectors: up to 32 descriptor
    // beats plus four 32-beat signature bursts, with credit for every beat.
    (* ramstyle = "M20K, no_rw_check" *) logic [65:0] read_ticket [0:1];
    (* ramstyle = "M20K, no_rw_check" *) logic [537:0] write_ticket [0:1];
    (* ramstyle = "M20K, no_rw_check" *) logic [511:0] desc_ram [0:63];
    (* ramstyle = "M20K, no_rw_check" *) logic [511:0] sig_ram [0:255];
    (* ramstyle = "M20K, no_rw_check" *) logic [10:0] bank_stats [0:1];

    logic post_bank, consume_bank;
    logic [1:0] owned;
    logic [7:0] bank_count [0:1];
    logic [31:0] to_post, next_ordinal;
    logic [25:0] next_sig, next_desc;
    logic [6:0] lane;
    logic mode_q, discard;
    wire [7:0] chunk = to_post >= 32'd128 ? 8'd128 : to_post[7:0];
    wire [7:0] sig_beats = mode_q ? chunk : {1'b0, chunk[7:1]} + {7'b0, chunk[0]};
    wire [5:0] desc_beats = chunk[7:2] + {5'b0, |chunk[1:0]};
    wire post = scanning && online && !fault && !cancel && !discard &&
                to_post != 0 && !owned[post_bank];
    wire bank_full = owned[consume_bank] && bank_ack_sync[consume_bank] == bank_req[consume_bank];
    wire fetch = scanning && bank_full && !cancel && !discard && !fault;
    wire release_bank = scanning && bank_full &&
                        ((cancel || discard || fault) || ({1'b0, lane} + 8'd1 == bank_count[consume_bank]));
    wire [6:0] sig_lane = mode_q ? lane : {1'b0, lane[6:1]};
    logic [511:0] desc_word, sig_word;
    logic [1:0] desc_slot;
    logic sig_half;
    logic [10:0] stat_word;
    logic stat_valid;

    assign online = role_link_n && up_sync[1];
    assign fault = role_link_n && fault_sync[1];
    assign write_ready = online && !fault && !scanning && !write_pending;
    wire write_post = write_valid && write_ready;
    assign signature = {sig_word[511:256], sig_half ? sig_word[511:256] : sig_word[255:0]};
    assign descriptor = desc_word[{desc_slot, 7'b0} +: 80];

    always @(posedge clk) begin
        if (post)
            read_ticket[post_bank] <= {next_sig, next_desc, sig_beats, desc_beats};
        if (write_post)
            write_ticket[!wr_req] <= {write_addr, write_data};
        if (fetch) begin
            desc_word <= desc_ram[{consume_bank, lane[6:2]}];
            sig_word <= sig_ram[{consume_bank, sig_lane}];
            desc_slot <= lane[1:0];
            sig_half <= !mode_q && lane[0];
            ordinal <= next_ordinal;
        end
        if (release_bank)
            stat_word <= bank_stats[consume_bank];
    end

    always @(posedge clk or negedge role_link_n) begin
        if (!role_link_n) begin
            up_sync <= '0;
            fault_sync <= '0;
            wr_ack_sync <= '0;
            bank_ack_meta <= '0;
            bank_ack_sync <= '0;
            wr_req <= 1'b0;
            bank_req <= '0;
            scanning <= 1'b0;
            candidate_valid <= 1'b0;
            write_pending <= 1'b0;
            write_done <= 1'b0;
            post_bank <= 1'b0;
            consume_bank <= 1'b0;
            owned <= '0;
            to_post <= '0;
            next_sig <= '0;
            next_desc <= '0;
            lane <= '0;
            next_ordinal <= '0;
            mode_q <= 1'b0;
            discard <= 1'b0;
            stat_valid <= 1'b0;
        end else begin
            up_sync <= {up_sync[0], link_up_ddr};
            fault_sync <= {fault_sync[0], fault_ddr};
            wr_ack_sync <= {wr_ack_sync[0], wr_ack};
            bank_ack_meta <= bank_ack;
            bank_ack_sync <= bank_ack_meta;
            candidate_valid <= fetch;
            stat_valid <= release_bank;
            write_done <= write_pending && wr_ack_sync[1] == wr_req;
            if (write_post) begin
                wr_req <= !wr_req;
                write_pending <= 1'b1;
            end else if (write_pending && wr_ack_sync[1] == wr_req)
                write_pending <= 1'b0;

            if (start) begin
                scanning <= count != 0;
                consume_bank <= post_bank;
                to_post <= count;
                next_sig <= sig_base;
                next_desc <= desc_base;
                lane <= '0;
                next_ordinal <= '0;
                mode_q <= mode512;
                discard <= 1'b0;
            end else if (scanning) begin
                if (cancel || fault)
                    discard <= 1'b1;
                if (post) begin
                    bank_req[post_bank] <= !bank_req[post_bank];
                    owned[post_bank] <= 1'b1;
                    post_bank <= !post_bank;
                    to_post <= to_post - {24'b0, chunk};
                    next_sig <= next_sig + {18'b0, sig_beats};
                    next_desc <= next_desc + {20'b0, desc_beats};
                end
                if (fetch)
                    next_ordinal <= next_ordinal + 1'b1;
                if (release_bank) begin
                    owned[consume_bank] <= 1'b0;
                    consume_bank <= !consume_bank;
                    lane <= '0;
                end else if (fetch)
                    lane <= lane + 1'b1;
                if (owned == 0 && !stat_valid && (to_post == 0 || discard || cancel || fault))
                    scanning <= 1'b0;
            end
        end
    end

    genvar bank;
    generate
        for (bank = 0; bank < 2; bank = bank + 1) begin : g_bank_count
            always @(posedge clk)
                if (post && post_bank == (bank != 0))
                    bank_count[bank] <= chunk;
        end
    endgenerate

    always @(posedge clk or negedge role_link_n) begin
        if (!role_link_n) begin
            returned_beats <= '0;
            accepted_bursts <= '0;
        end else if (start) begin
            returned_beats <= '0;
            accepted_bursts <= '0;
        end else if (stat_valid) begin
            returned_beats <= returned_beats + {24'b0, stat_word[10:3]};
            accepted_bursts <= accepted_bursts + {29'b0, stat_word[2:0]};
        end
    end

    typedef enum logic [2:0] {N_IDLE, N_READ_SETUP, N_READ, N_RETIRE, N_WRITE_SETUP, N_WRITE} native_state_t;
    native_state_t state;
    logic native_bank, active_bank;
    logic [65:0] ticket;
    logic [537:0] fetched_write;
    logic [25:0] issue_addr, sig_addr;
    logic [511:0] write_payload, rx_data;
    logic [6:0] issue_burst;
    logic [7:0] unissued_sig, issued, received, last_beat;
    logic [6:0] native_slot, rx_index;
    logic [5:0] desc_left;
    logic [2:0] bursts;
    logic rx_desc, rx_put;

    wire take_bank = state == N_IDLE && link_up_ddr &&
                     bank_req_sync[native_bank] != bank_ack[native_bank];
    wire take_write = state == N_IDLE && link_up_ddr && !take_bank && wr_req_sync[1] != wr_ack;
    wire read_accept = amm_read && amm_ready;
    wire write_accept = amm_write && amm_ready;
    wire read_return = state == N_READ && amm_readdatavalid && (issued != received || read_accept);
    wire [6:0] sig_burst = unissued_sig >= 8'd32 ? 7'd32 : {1'b0, unissued_sig[5:0]};

    assign amm_read = native_run && state == N_READ && issue_burst != 0;
    assign amm_write = native_run && state == N_WRITE;
    assign amm_address = issue_addr;
    assign amm_writedata = write_payload;
    assign amm_burstcount = amm_write ? 7'd1 : amm_read ? issue_burst : 7'd0;
    assign amm_byteenable = '1;

    always @(posedge ddr_clk or negedge ddr_link_n) begin
        if (!ddr_link_n) begin
            link_up_ddr <= 1'b0;
            fault_ddr <= 1'b0;
            wr_req_sync <= '0;
            bank_req_meta <= '0;
            bank_req_sync <= '0;
            wr_ack <= 1'b0;
            bank_ack <= '0;
            native_bank <= 1'b0;
        end else begin
            wr_req_sync <= {wr_req_sync[0], wr_req};
            bank_req_meta <= bank_req;
            bank_req_sync <= bank_req_meta;
            if (state == N_IDLE && !amm_readdatavalid)
                link_up_ddr <= 1'b1;
            if (link_up_ddr && amm_readdatavalid && !read_return)
                fault_ddr <= 1'b1;
            if (link_up_ddr && state == N_RETIRE) begin
                bank_ack[active_bank] <= bank_req_sync[active_bank];
                native_bank <= !native_bank;
            end
            if (link_up_ddr && write_accept)
                wr_ack <= wr_req_sync[1];
        end
    end

    always @(posedge ddr_clk) begin
        if (take_bank) begin
            ticket <= read_ticket[native_bank];
            active_bank <= native_bank;
        end
        if (take_write)
            fetched_write <= write_ticket[wr_req_sync[1]];
        if (state == N_WRITE_SETUP)
            {issue_addr, write_payload} <= fetched_write;
        else if (state == N_READ_SETUP)
            issue_addr <= ticket[39:14];
        else if (read_accept)
            issue_addr <= sig_addr;

        rx_data <= amm_readdata;
        rx_put <= read_return && link_up_ddr;
        rx_desc <= desc_left != 0;
        rx_index <= native_slot;
        if (rx_put && rx_desc)
            desc_ram[{active_bank, rx_index[4:0]}] <= rx_data;
        if (rx_put && !rx_desc)
            sig_ram[{active_bank, rx_index[6:0]}] <= rx_data;
        if (state == N_RETIRE)
            bank_stats[active_bank] <= {received, bursts};
    end

    always @(posedge ddr_clk or negedge native_run) begin
        if (!native_run) begin
            state <= N_IDLE;
            sig_addr <= '0;
            issue_burst <= '0;
            unissued_sig <= '0;
            issued <= '0;
            received <= '0;
            last_beat <= '0;
            native_slot <= '0;
            desc_left <= '0;
            bursts <= '0;
        end else case (state)
            N_IDLE: begin
                if (take_bank)
                    state <= N_READ_SETUP;
                else if (take_write)
                    state <= N_WRITE_SETUP;
            end
            N_READ_SETUP: begin
                sig_addr <= ticket[65:40];
                issue_burst <= {1'b0, ticket[5:0]};
                unissued_sig <= ticket[13:6];
                issued <= '0;
                received <= '0;
                last_beat <= ticket[13:6] + {2'b0, ticket[5:0]} - 8'd1;
                native_slot <= '0;
                desc_left <= ticket[5:0];
                bursts <= '0;
                state <= N_READ;
            end
            N_READ: begin
                if (read_accept) begin
                    issued <= issued + {1'b0, issue_burst};
                    bursts <= bursts + 1'b1;
                    issue_burst <= sig_burst;
                    unissued_sig <= unissued_sig - {1'b0, sig_burst};
                    sig_addr <= sig_addr + 26'd32;
                end
                if (read_return) begin
                    received <= received + 1'b1;
                    native_slot <= desc_left == 1 ? '0 : native_slot + 1'b1;
                    if (desc_left != 0)
                        desc_left <= desc_left - 1'b1;
                    if (received == last_beat)
                        state <= N_RETIRE;
                end
            end
            N_RETIRE: state <= N_IDLE;
            N_WRITE_SETUP: state <= N_WRITE;
            N_WRITE: if (write_accept) state <= N_IDLE;
            default: state <= N_IDLE;
        endcase
    end
endmodule
