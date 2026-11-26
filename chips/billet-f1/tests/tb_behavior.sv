`timescale 1ns/1ps

module billet_behavior_cell #(parameter int T = 32) (
    input logic clk,
    output logic done
);
    localparam int AW = T > 1 ? $clog2(T) : 1;
    logic rst_n = 1, s_valid = 0, m_ready = 0, cfg_valid = 0, commit_valid = 0;
    logic s_ready, m_valid, cfg_ready, commit_ready;
    logic signed [15:0] s_data = '0, m_data, cfg_data = '0;
    logic [AW-1:0] cfg_addr = '0;
    int line, observed, cell_start;
    logic [15:0] pending;
    bit pending_valid;

    if (T == 32) begin : g_default
        billet_f1_top dut (.*);
    end else begin : g_parameter
        billet_f1_top #(.TAP_COUNT(T)) dut (.*);
    end

    task automatic require(input bit ok, input string what);
        if (!ok) $fatal(1, "BILLET_PROTOCOL T=%0d row=%0d: %s", T, line, what);
    endtask

    task automatic compare(input logic [15:0] expected);
        if (m_data !== expected)
            $fatal(1, "BILLET_MISMATCH T=%0d row=%0d expected=%04x observed=%04x",
                   T, line, expected, m_data);
    endtask

    task automatic drain;
        if (pending_valid) begin
            @(negedge clk);
            m_ready = 1;
            #1;
            require(m_valid, "pending output disappeared before handshake");
            compare(pending);
            @(posedge clk); #1;
            require(!m_valid && m_data == 0, "output did not retire on handshake");
            pending_valid = 0;
        end
    endtask

    task automatic reset_core;
        @(negedge clk); #2;
        rst_n = 0;
        #1;
        require(!m_valid && !s_ready && !cfg_ready && !commit_ready && m_data == 0,
                "asynchronous reset did not clear the visible interface");
        s_valid = 0;
        cfg_valid = 0;
        commit_valid = 0;
        m_ready = 0;
        pending_valid = 0;
        @(posedge clk);
        @(negedge clk);
        rst_n = 1;
        #1;
        require(s_ready && cfg_ready && !m_valid && !commit_ready && m_data == 0,
                "incorrect interface after reset");
    endtask

    task automatic write_coefficient(input int idx, value);
        @(negedge clk);
        m_ready = 0;
        cfg_valid = 1;
        cfg_addr = AW'(idx);
        cfg_data = 16'(value);
        #1;
        require(cfg_ready, "inactive bank refused a legal write");
        @(posedge clk); #1;
        cfg_valid = 0;
    endtask

    task automatic commit_bank(input bit complete);
        drain();
        @(negedge clk);
        commit_valid = 1;
        cfg_valid = 1;
        cfg_addr = '0;
        cfg_data = 16'h9137;
        s_valid = 1;
        s_data = 16'h6969;
        #1;
        require(commit_ready == complete && !cfg_ready && !s_ready,
                "commit completeness or competing-handshake exclusion");
        @(posedge clk); #1;
        require(!commit_ready && !m_valid, "accepted a duplicate commit or a sample");
        commit_valid = 0;
        cfg_valid = 0;
        s_valid = 0;
    endtask

    task automatic block_commit_with_output;
        @(negedge clk);
        require(pending_valid, "fixture did not leave output pending");
        commit_valid = 1;
        s_valid = 1;
        cfg_valid = 1;
        cfg_data = 16'h7878;
        m_ready = 0;
        #1;
        require(m_valid && !commit_ready && !cfg_ready && !s_ready,
                "commit bypassed pending output");
        compare(pending);
        @(posedge clk); #1;
        require(m_valid && !commit_ready, "pending output changed during commit");
        compare(pending);
        commit_valid = 0;
        s_valid = 0;
        cfg_valid = 0;
    endtask

    task automatic accept_sample(input int value);
        @(negedge clk);
        m_ready = 1;
        s_valid = 1;
        s_data = 16'(value);
        #1;
        require(s_ready, "new sample cannot enter at the earliest available edge");
        require(m_valid == pending_valid, "incorrect output before the input handshake");
        if (pending_valid) compare(pending);
        @(posedge clk); #1;
        require(!m_valid && !s_ready, "new sample completed early or accepted a second input");
        pending_valid = 0;
    endtask

    task automatic sample_and_check(input int value, expected, stall);
        accept_sample(value);
        for (int i = 1; i <= T; i++) begin
            @(negedge clk);
            m_ready = 0;
            s_data = ~16'(value);
            commit_valid = i == 1;
            #1;
            require(!m_valid && !s_ready && !commit_ready &&
                    (i != 1 || !cfg_ready), "compute latency or busy acceptance");
            @(posedge clk); #1;
            require(m_valid == (i == T) && !s_ready, "output valid not at E_T");
        end
        s_valid = 0;
        commit_valid = 0;
        pending = 16'(expected);
        pending_valid = 1;
        compare(pending);
        repeat (stall) begin
            @(posedge clk); #1;
            require(m_valid && !s_ready, "backpressure did not hold output");
            compare(pending);
        end
        observed++;
    endtask

    initial begin : run
        string prefix, path, op;
        int f, a, b, c, fields;
        done = 0;
        if (!$value$plusargs("vectors=%s", prefix)) $fatal(1, "Missing vectors plusarg");
        path = $sformatf("%s_%0d.mem", prefix, T);
        f = $fopen(path, "r");
        if (!f) $fatal(1, "Cannot open %s", path);
        while (!$feof(f)) begin
            fields = $fscanf(f, "%s %d %d %d\n", op, a, b, c);
            if (fields != 4) $fatal(1, "Malformed fixture %s at row %0d", path, line + 1);
            line++;
            case (op)
                "R": reset_core();
                "I": commit_bank(0);
                "W": write_coefficient(a, b);
                "C": commit_bank(1);
                "P": block_commit_with_output();
                "S": sample_and_check(a, b, c);
                "A": begin
                    accept_sample(a);
                    reset_core();
                end
                "F": $display("BILLET_FREQUENCY taps=%0d harmonic=%0d rms=%0d", T, a, b);
                "B": cell_start = observed;
                "K": begin
                    require(observed - cell_start == b, "seeded cell sample count mismatch");
                    $display("BILLET_CELL taps=%0d seed=%0d samples=%0d random=%0d", T, a, b, c);
                    cell_start = observed;
                end
                default: $fatal(1, "Unknown fixture operation %s", op);
            endcase
        end
        drain();
        $fclose(f);
        $display("BILLET_BEHAVIOR taps=%0d samples=%0d", T, observed);
        done = 1;
    end
endmodule

module tb_behavior;
    logic clk = 0;
    wire [4:0] done;
    always #5 clk = ~clk;
    billet_behavior_cell #(1) t1 (clk, done[0]);
    billet_behavior_cell #(8) t8 (clk, done[1]);
    billet_behavior_cell #(16) t16 (clk, done[2]);
    billet_behavior_cell #(32) t32 (clk, done[3]);
    billet_behavior_cell #(64) t64 (clk, done[4]);
    initial begin
        wait (&done);
        $finish;
    end
    initial begin
        #15ms;
        $fatal(1, "Behavior cycle watchdog");
    end
endmodule

module tb_unsupported;
    logic clk = 0;
    always #5 clk = ~clk;
    billet_f1_top #(.TAP_COUNT(3)) illegal_dut (
        .clk, .rst_n(1'b1), .s_data('0), .s_valid(1'b0), .s_ready(),
        .m_data(), .m_valid(), .m_ready(1'b0), .cfg_valid(1'b0), .cfg_ready(),
        .cfg_addr('0), .cfg_data('0), .commit_valid(1'b0), .commit_ready()
    );
    initial #20 $finish;
endmodule
