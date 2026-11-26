`timescale 1ns/1ps

module billet_f1_round_sat #(
    parameter integer ACC_W = 37
) (
    input  logic signed [ACC_W-1:0] accumulator,
    output logic signed [15:0] result
);
    localparam integer Q_W = ACC_W - 15;
    localparam logic signed [Q_W-1:0] MIN_OUTPUT = -32768;
    localparam logic signed [Q_W-1:0] MAX_OUTPUT = 32767;
    wire signed [Q_W-1:0] floor_quotient = $signed(accumulator[ACC_W-1:15]);
    wire [14:0] remainder = accumulator[14:0];
    wire round_up = remainder > 15'd16384 || (remainder == 15'd16384 && floor_quotient[0]);

    always @* begin
        if (floor_quotient >= MAX_OUTPUT)
            result = 16'sh7fff;
        else if (floor_quotient < MIN_OUTPUT)
            result = 16'sh8000;
        else
            result = floor_quotient[15:0] + {15'd0, round_up};
    end
endmodule
