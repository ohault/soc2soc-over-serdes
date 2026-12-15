// SPDX-License-Identifier: BSD-2-Clause
// bonded_wire_tx_lane with PREFETCH=1 against PREFETCH=0 (golden).
//
// Both encoders get the same random packets (1..MAXLEN bytes, a short last
// beat) through their own source and sink, each with random stalls (STALL),
// and must send the same frame bytes with the same SOP and EOP marks. With
// STALL=0 the bench also checks the rate of the prefetch encoder: inside a
// frame, out_valid never drops (no dead cycle), and a frame of L payload
// bytes takes L + 32 cycles plus one idle cycle before the next frame.
`timescale 1ns/1ps
module tb_bonded_wire_tx_lane_prefetch #(
    parameter integer SEED = 1,
    parameter integer PACKETS = 400,
    parameter integer MAXLEN = 4096,
    parameter integer STALL = 1
);
    reg clk = 0;
    always #4 clk = ~clk;
    reg rst = 1;
    integer seed = SEED;

    // ---- Packet list ----
    reg [15:0] plen [0:PACKETS-1];
    function [7:0] pbyte(input integer p, input integer k);
        pbyte = (p * 37 + k * 11 + (k >> 8) * 5) & 8'hff;
    endfunction
    function integer rnd(input integer m);
        rnd = ($random(seed) & 32'h7fffffff) % m;
    endfunction

    // ---- Two lanes: 0 = golden, 1 = prefetch ----
    reg in_valid [0:1];
    wire in_ready [0:1];
    reg [31:0] in_data [0:1];
    reg [3:0] in_keep [0:1];
    reg in_sop [0:1], in_eop [0:1];
    reg [31:0] in_pseq [0:1];
    reg [15:0] in_plen [0:1];
    reg out_ready [0:1];
    wire out_valid [0:1];
    wire [7:0] out_data [0:1];
    wire out_sop [0:1], out_eop [0:1];
    wire frame_error [0:1];
    reg [31:0] fseq [0:1];

    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : lane
        bonded_wire_tx_lane #(.DATA_WIDTH(32), .KEEP_WIDTH(4), .LANE_ID(1), .PREFETCH(g)) dut (
            .clk(clk), .rst(rst), .session_id(64'h0102030405060708), .frame_start_enable(1'b1),
            .frame_sequence_override(fseq[g]),
            .in_valid(in_valid[g]), .in_ready(in_ready[g]), .in_data(in_data[g]), .in_keep(in_keep[g]),
            .in_sop(in_sop[g]), .in_eop(in_eop[g]),
            .in_packet_sequence(in_pseq[g]), .in_packet_length(in_plen[g]),
            .out_valid(out_valid[g]), .out_ready(out_ready[g]), .out_data(out_data[g]),
            .out_sop(out_sop[g]), .out_eop(out_eop[g]),
            .next_frame_sequence(), .frame_error(frame_error[g])
        );

        // Source: beats of the packet list, driven on the falling edge and
        // held until taken (accepted: handshake at the last rising edge).
        reg accepted = 0;
        always @(posedge clk) accepted <= in_valid[g] && in_ready[g];
        integer p, k, n;
        initial begin
            in_valid[g] = 0; in_sop[g] = 0; in_eop[g] = 0; in_data[g] = 0; in_keep[g] = 0;
            in_pseq[g] = 0; in_plen[g] = 0;
            @(negedge rst); @(negedge clk);
            for (p = 0; p < PACKETS; p = p + 1) begin
                for (k = 0; k < plen[p]; k = k + 4) begin
                    while (STALL != 0 && ($random(seed) & 3) == 0) begin
                        in_valid[g] = 1'b0; @(negedge clk);
                    end
                    n = (plen[p] - k >= 4) ? 4 : plen[p] - k;
                    in_valid[g] = 1'b1;
                    in_sop[g] = (k == 0);
                    in_eop[g] = (k + 4 >= plen[p]);
                    in_keep[g] = (4'b1111 >> (4 - n));
                    in_data[g] = {pbyte(p, k + 3), pbyte(p, k + 2), pbyte(p, k + 1), pbyte(p, k)};
                    in_pseq[g] = 1000 + p;
                    in_plen[g] = plen[p];
                    @(negedge clk);
                    while (!accepted) @(negedge clk);
                end
            end
            in_valid[g] = 1'b0;
        end
        // Sink stalls.
        always @(posedge clk) out_ready[g] <= (STALL == 0) ? 1'b1 : (($random(seed) & 3) != 0);
        // Frame sequence: one per frame sent.
        always @(posedge clk) if (rst) fseq[g] <= 32'd50; else if (out_valid[g] && out_ready[g] && out_eop[g]) fseq[g] <= fseq[g] + 1;
    end endgenerate

    // ---- Collected streams ----
    reg [9:0] stream0 [0:2000000];
    reg [9:0] stream1 [0:2000000];
    integer n0 = 0, n1 = 0;
    integer frames1 = 0, errors = 0;
    integer in_frame1 = 0, gaps = 0, frame_cycles = 0, cyc = 0, sop_cycle = 0, frame_len = 0;
    integer extra_cycles = 0, prev_eop_cycle = -1, between = 0;
    always @(posedge clk) if (!rst) begin
        cyc = cyc + 1;
        if (out_valid[0] && out_ready[0]) begin stream0[n0] = {out_sop[0], out_eop[0], out_data[0]}; n0 = n0 + 1; end
        if (out_valid[1] && out_ready[1]) begin stream1[n1] = {out_sop[1], out_eop[1], out_data[1]}; n1 = n1 + 1; end
        if (frame_error[0] || frame_error[1]) begin
            if (errors < 3) $display("ERROR %0t: frame_error %b %b", $time, frame_error[0], frame_error[1]);
            errors = errors + 1;
        end
        // Rate of the prefetch encoder (STALL=0).
        if (STALL == 0) begin
            if (in_frame1 && !(out_valid[1])) gaps = gaps + 1;
            if (out_valid[1] && out_sop[1]) begin
                in_frame1 = 1; sop_cycle = cyc;
                if (prev_eop_cycle >= 0 && cyc - prev_eop_cycle > 2) between = between + 1;
            end
            if (out_valid[1] && out_eop[1]) begin
                in_frame1 = 0; frames1 = frames1 + 1; prev_eop_cycle = cyc;
                if (cyc - sop_cycle + 1 != plen[frames1 - 1] + 32) begin
                    if (extra_cycles < 3)
                        $display("ERROR %0t: frame %0d of %0d bytes took %0d cycles, expected %0d",
                                 $time, frames1 - 1, plen[frames1 - 1], cyc - sop_cycle + 1, plen[frames1 - 1] + 32);
                    extra_cycles = extra_cycles + 1;
                end
            end
        end
    end

    integer i, total;
    initial begin
        total = 0;
        for (i = 0; i < PACKETS; i = i + 1) begin
            case (rnd(6))
                0: plen[i] = 1 + rnd(8);
                1: plen[i] = 1 + rnd(130);
                2: plen[i] = MAXLEN - rnd(4);
                default: plen[i] = 1 + rnd(MAXLEN);
            endcase
            total = total + plen[i] + 32;
        end
        repeat (5) @(posedge clk);
        rst <= 0;
        // Wait for both encoders to send every frame.
        i = 0;
        while (((n0 < total) || (n1 < total)) && i < total * 8 + 10000) begin @(posedge clk); i = i + 1; end
        repeat (10) @(posedge clk);
        if (n0 != total || n1 != total) begin
            errors = errors + 1; $display("ERROR: %0d and %0d bytes sent, expected %0d", n0, n1, total);
        end
        for (i = 0; i < total && i < n0 && i < n1; i = i + 1)
            if (stream0[i] !== stream1[i]) begin
                if (errors < 10) $display("ERROR: byte %0d: golden %h, prefetch %h", i, stream0[i], stream1[i]);
                errors = errors + 1;
            end
        if (STALL == 0) begin
            if (gaps != 0) begin errors = errors + 1; $display("ERROR: %0d dead cycles inside frames", gaps); end
            if (between != 0) begin errors = errors + 1; $display("ERROR: %0d frame gaps above one idle cycle", between); end
            errors = errors + extra_cycles;
        end
        $display("prefetch: %0d packets, %0d frame bytes each, %0d cycles", PACKETS, total, cyc);
        if (errors == 0) $display("PASS: tb_bonded_wire_tx_lane_prefetch STALL=%0d SEED=%0d", STALL, SEED);
        else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
