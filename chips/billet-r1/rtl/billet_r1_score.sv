`timescale 1ns/1ps

module billet_r1_score (
    input  wire               clk, clear, in_valid, mode512, eligible,
    input  wire [511:0]       signature, query_signature,
    input  wire [2047:0]      query_int4,
    input  wire [15:0]        query_scale, doc_scale,
    input  wire [31:0]        doc_id, ordinal,
    output wire               out_valid, out_eligible,
    output wire [31:0]        out_id, out_ordinal,
    output logic [9:0]        out_hamming,
    output logic signed [44:0] out_score
);
    function automatic logic signed [4:0] contribution(input logic [3:0] nibble, input logic bit_set);
        logic signed [4:0] value;
        value = $signed({nibble[3], nibble});
        return bit_set ? value : -value;
    endfunction

    logic signed [5:0] dot_pair [0:255];
    logic        [1:0] ham_pair [0:255];
    logic signed [7:0] dot_group [0:63];
    logic        [3:0] ham_group [0:63];
    logic signed [9:0] dot_32 [0:15];
    logic        [5:0] ham_32 [0:15];
    logic signed [11:0] dot_128 [0:3];
    logic        [7:0] ham_128 [0:3];
    logic signed [13:0] dot_full;
    logic [9:0] ham_full, ham_mul;
    logic mode_q;
    always @(posedge clk) begin
        mode_q <= mode512;
    end

    genvar pair, group_idx, block_32_idx, block_128_idx;
    generate
        for (pair = 0; pair < 256; pair = pair + 1) begin : g_pair
            localparam int I = 2 * pair;
            wire signed [4:0] a = contribution(query_int4[4*I +: 4], signature[I]);
            wire signed [4:0] b = contribution(query_int4[4*(I+1) +: 4], signature[I+1]);
            wire da = signature[I] ^ query_signature[I];
            wire db = signature[I+1] ^ query_signature[I+1];
            always @(posedge clk) begin
                dot_pair[pair] <= $signed({a[4], a}) + $signed({b[4], b});
                ham_pair[pair] <= {1'b0, da} + {1'b0, db};
            end
        end
        for (group_idx = 0; group_idx < 64; group_idx = group_idx + 1) begin : g_group
            localparam int I = 4 * group_idx;
            always @(posedge clk) begin
                dot_group[group_idx] <= (group_idx < 32 || mode_q) ?
                    (8'(dot_pair[I]) + 8'(dot_pair[I+1])) +
                    (8'(dot_pair[I+2]) + 8'(dot_pair[I+3])) : '0;
                ham_group[group_idx] <= (group_idx < 32 || mode_q) ?
                    ({2'b0, ham_pair[I]} + {2'b0, ham_pair[I+1]}) +
                    ({2'b0, ham_pair[I+2]} + {2'b0, ham_pair[I+3]}) : '0;
            end
        end
        for (block_32_idx = 0; block_32_idx < 16; block_32_idx = block_32_idx + 1) begin : g_32
            localparam int I = 4 * block_32_idx;
            always @(posedge clk) begin
                dot_32[block_32_idx] <= (10'(dot_group[I]) + 10'(dot_group[I+1])) +
                                       (10'(dot_group[I+2]) + 10'(dot_group[I+3]));
                ham_32[block_32_idx] <= ({2'b0, ham_group[I]} + {2'b0, ham_group[I+1]}) +
                                       ({2'b0, ham_group[I+2]} + {2'b0, ham_group[I+3]});
            end
        end
        for (block_128_idx = 0; block_128_idx < 4; block_128_idx = block_128_idx + 1) begin : g_128
            localparam int I = 4 * block_128_idx;
            always @(posedge clk) begin
                dot_128[block_128_idx] <= (12'(dot_32[I]) + 12'(dot_32[I+1])) +
                                         (12'(dot_32[I+2]) + 12'(dot_32[I+3]));
                ham_128[block_128_idx] <= ({2'b0, ham_32[I]} + {2'b0, ham_32[I+1]}) +
                                         ({2'b0, ham_32[I+2]} + {2'b0, ham_32[I+3]});
            end
        end
    endgenerate

    logic [15:0] qscale_q, dscale_q;
    logic [31:0] scales_1, scales_2, scales_3, scales_4;
    logic signed [30:0] score_lo, score_hi;
    logic [6:0] valid_pipe;
    logic [64:0] tags [0:6];
    assign out_valid = valid_pipe[6];
    assign {out_eligible, out_id, out_ordinal} = tags[6];

    always @(posedge clk) begin
        valid_pipe <= clear ? '0 : {valid_pipe[5:0], in_valid};
        tags[0] <= {eligible, doc_id, ordinal};
        for (int i = 1; i < 7; i++)
            tags[i] <= tags[i-1];

        dot_full <= (14'(dot_128[0]) + 14'(dot_128[1])) +
                    (14'(dot_128[2]) + 14'(dot_128[3]));
        ham_full <= ({2'b0, ham_128[0]} + {2'b0, ham_128[1]}) +
                    ({2'b0, ham_128[2]} + {2'b0, ham_128[3]});
        qscale_q <= query_scale;
        dscale_q <= doc_scale;
        scales_1 <= qscale_q * dscale_q;
        scales_2 <= scales_1;
        scales_3 <= scales_2;
        scales_4 <= scales_3;

        // Keep both unsigned scale halves positive at the signed DSP inputs.
        score_lo <= dot_full * $signed({1'b0, scales_4[15:0]});
        score_hi <= dot_full * $signed({1'b0, scales_4[31:16]});
        ham_mul <= ham_full;
        out_score <= 45'(score_lo) + (45'(score_hi) <<< 16);
        out_hamming <= ham_mul;
    end
endmodule
