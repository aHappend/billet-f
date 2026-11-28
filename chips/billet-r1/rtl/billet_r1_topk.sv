`timescale 1ns/1ps

module billet_r1_topk (
    input  wire               clk, clear, offer, drain,
    input  wire signed [44:0] score,
    input  wire [31:0]        doc_id, ordinal,
    input  wire [9:0]         hamming,
    output wire [127:0]       worst_row
);
    typedef struct packed {
        logic removed;
        logic valid;
        logic signed [44:0] score;
        logic [31:0] doc_id;
        logic [31:0] ordinal;
    } rank_t;
    typedef struct packed {
        rank_t rank;
        logic [9:0] hamming;
    } entry_t;
    entry_t heap [0:7];
    entry_t replacement;
    assign replacement = drain ? {1'b1, 120'b0} : {2'b01, score, doc_id, ordinal, hamming};

    function automatic logic better(input rank_t a, b);
        logic better_rank;
        better_rank = ($signed(a.score) > $signed(b.score)) ||
                      (a.score == b.score &&
                       ((a.doc_id < b.doc_id) || (a.doc_id == b.doc_id && a.ordinal < b.ordinal)));
        return (a.removed && !b.removed) ||
               (a.removed == b.removed && a.valid && (!b.valid || better_rank));
    endfunction

    wire [7:0] beats_node;
    wire choose_1 = !better(heap[1].rank, heap[2].rank);
    wire choose_3 = !better(heap[3].rank, heap[4].rank);
    wire choose_5 = !better(heap[5].rank, heap[6].rank);
    wire visit_0 = drain || (offer && beats_node[0]);
    wire visit_1 = visit_0 &&  choose_1 && (drain || beats_node[1]);
    wire visit_2 = visit_0 && !choose_1 && (drain || beats_node[2]);
    wire visit_3 = visit_1 &&  choose_3 && (drain || beats_node[3]);
    wire visit_4 = visit_1 && !choose_3 && (drain || beats_node[4]);
    wire visit_5 = visit_2 &&  choose_5 && (drain || beats_node[5]);
    wire visit_6 = visit_2 && !choose_5 && (drain || beats_node[6]);
    wire visit_7 = visit_3 && (drain || beats_node[7]);
    wire [7:0] visit = {visit_7, visit_6, visit_5, visit_4, visit_3, visit_2, visit_1, visit_0};

    genvar node;
    generate
        for (node = 0; node < 8; node = node + 1) begin : g_node
            // A newly offered ordinal is later than every existing one. Only the
            // sibling comparisons need ordinal logic to preserve exact ties.
            assign beats_node[node] = !heap[node].rank.valid || ($signed(score) > $signed(heap[node].rank.score)) ||
                                      (score == heap[node].rank.score && doc_id < heap[node].rank.doc_id);
            if (node < 3) begin : g_two
                always @(posedge clk)
                    if (clear) heap[node] <= '0;
                    else if (visit[node])
                        heap[node] <= visit[2*node+1] ? heap[2*node+1] :
                                      visit[2*node+2] ? heap[2*node+2] : replacement;
            end else if (node == 3) begin : g_one
                always @(posedge clk)
                    if (clear) heap[node] <= '0;
                    else if (visit[node])
                        heap[node] <= visit[7] ? heap[7] : replacement;
            end else begin : g_leaf
                always @(posedge clk)
                    if (clear) heap[node] <= '0;
                    else if (visit[node]) heap[node] <= replacement;
            end
        end
    endgenerate

    wire [63:0] full_score = {{19{heap[0].rank.score[44]}}, heap[0].rank.score};
    assign worst_row = heap[0].rank.valid ? {full_score, 22'b0, heap[0].hamming, heap[0].rank.doc_id} : 128'b0;
endmodule
