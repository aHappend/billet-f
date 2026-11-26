`timescale 1ns/1ps

module billet_f1_mac #(
    parameter integer TAP_COUNT = 32
) (
    input  logic                     clk,
    input  logic                     rst_n,
    input  logic                     start,
    input  logic signed [15:0]       sample_data,
    output logic [((TAP_COUNT > 1) ? $clog2(TAP_COUNT) : 1)-1:0] coeff_addr,
    input  logic signed [15:0]       coeff_data,
    output logic                     busy,
    output logic                     final_valid,
    output logic signed [(32 + $clog2(TAP_COUNT))-1:0] final_sum
);
    localparam integer ADDR_W = TAP_COUNT > 1 ? $clog2(TAP_COUNT) : 1;
    localparam integer ACC_W = 32 + $clog2(TAP_COUNT);
    localparam logic [ADDR_W-1:0] LAST_TAP = ADDR_W'(TAP_COUNT - 1);
    logic signed [15:0] history [0:TAP_COUNT-1];
    logic [ADDR_W-1:0] tap_index, next_tap;
    logic signed [15:0] tap_sample, tap_coeff;
    logic signed [ACC_W-1:0] accumulator;
    wire signed [31:0] product = tap_sample * tap_coeff;
    wire signed [ACC_W-1:0] extended_product = {{(ACC_W-32){product[31]}}, product};

    // Prefetch tap zero on E0 and the next operands alongside each MAC.
    // The tap-selection muxes therefore stay off the multiply/add path.
    assign coeff_addr = busy ? next_tap : '0;
    assign final_sum = accumulator + extended_product;
    assign final_valid = busy && tap_index == LAST_TAP;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < TAP_COUNT; i++)
                history[i] <= 16'sd0;
            busy <= 1'b0;
            tap_index <= '0;
            next_tap <= '0;
            tap_sample <= 16'sd0;
            tap_coeff <= 16'sd0;
            accumulator <= '0;
        end else if (start) begin
            for (int i = TAP_COUNT-1; i > 0; i--)
                history[i] <= history[i-1];
            history[0] <= sample_data;
            busy <= 1'b1;
            tap_index <= '0;
            next_tap <= ADDR_W'(TAP_COUNT > 1);
            tap_sample <= sample_data;
            tap_coeff <= coeff_data;
            accumulator <= '0;
        end else if (final_valid) begin
            busy <= 1'b0;
        end else if (busy) begin
            tap_index <= next_tap;
            next_tap <= next_tap + 1'b1;
            tap_sample <= history[next_tap];
            tap_coeff <= coeff_data;
            accumulator <= final_sum;
        end
    end
endmodule
