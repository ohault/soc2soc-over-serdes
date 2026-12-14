// SPDX-License-Identifier: BSD-2-Clause
// Self-checking bench of bonded_lane_rx_parser (word lane receiver).
//
// Random v0 frames go to the parser as PHY words of one or two bytes
// (KEEP: 0 one byte per word, 1 random, 2 two bytes per word), with random
// idle cycles (GAPS). Valid DATA and CONTROL frames are sent back to back;
// the bench checks every DATA commit (descriptor and payload bytes written
// to the packer, the one-zero-word marker of an empty packet) and every
// CONTROL message (body, length, sequence, lane, session) in order.
//
// Faulty frames are sent alone, and the bench checks the flag they raise,
// then clears it with one relaxed cycle:
//   magic, type, body length, header CRC  framing_error
//   truncated frame (next SOP inside it)  framing_error, the next frame valid
//   bytes after a frame                   framing_error
//   CRC-32C, lane id, frame sequence      DATA or CONTROL frame error
//   CONTROL opcode/length mismatch        CONTROL frame error
//   stale DATA session                    nothing (dropped silently)
//   data_rst or rst inside a frame        nothing
`timescale 1ns/1ps
module tb_bonded_lane_rx_parser #(
    parameter integer SEED = 1,
    parameter integer FRAMES = 3000,
    parameter integer KEEP = 1,
    parameter integer GAPS = 1,
    parameter integer MAX_PAYLOAD = 4096
);
    reg clk = 0;
    always #5 clk = ~clk;

    integer seed = SEED;
    localparam [63:0] SESSION = 64'h0123_4567_89ab_cdef;

    reg rst = 1, data_rst = 1, relaxed = 0, data_enable = 1;
    reg [31:0] exp_seq = 32'd100;
    reg in_valid = 0, in_sop = 0;
    reg [1:0] in_keep = 2'b01;
    reg [15:0] in_data = 0;

    wire framing_error, data_frame_error, data_frame_pulse;
    wire [7:0] data_lane_id;
    wire pl_clear, pl_valid, pl_last, pl_empty, ring_abort, ring_commit;
    wire [15:0] pl_data;
    wire [1:0] pl_keep;
    wire [44:0] ring_desc;
    wire ctrl_valid;
    wire [207:0] ctrl_body;
    wire [5:0] ctrl_body_length;
    wire [31:0] received_frame_sequence;
    wire [7:0] received_lane_id;
    wire [63:0] received_session_id;
    wire new_session_hello_pulse, ctrl_frame_pulse, ctrl_frame_error;

    bonded_lane_rx_parser #(.LANE_ID(0), .MAX_PAYLOAD(MAX_PAYLOAD), .DYNAMIC_LANE_ID(1)) dut (
        .clk(clk), .rst(rst), .data_rst(data_rst), .relaxed(relaxed), .data_enable(data_enable),
        .expected_session_id(SESSION), .expected_frame_sequence_override(exp_seq),
        .expected_lane_id(8'd0),
        .in_valid(in_valid), .in_sop(in_sop), .in_keep(in_keep), .in_data(in_data),
        .framing_error(framing_error),
        .data_frame_error(data_frame_error), .data_frame_pulse(data_frame_pulse),
        .data_lane_id(data_lane_id),
        .pl_clear(pl_clear), .pl_valid(pl_valid), .pl_data(pl_data), .pl_keep(pl_keep),
        .pl_last(pl_last), .pl_empty(pl_empty),
        .ring_abort(ring_abort), .ring_commit(ring_commit), .ring_desc(ring_desc),
        .ring_commit_ready(1'b1),
        .ctrl_valid(ctrl_valid), .ctrl_ready(1'b1), .ctrl_body(ctrl_body),
        .ctrl_body_length(ctrl_body_length), .received_frame_sequence(received_frame_sequence),
        .received_lane_id(received_lane_id), .received_session_id(received_session_id),
        .new_session_hello_pulse(new_session_hello_pulse), .ctrl_frame_pulse(ctrl_frame_pulse),
        .ctrl_frame_error(ctrl_frame_error)
    );

    // ---- Reference CRCs ----
    function [15:0] crc16_byte(input [15:0] ci, input [7:0] d);
        integer k; reg [15:0] c;
        begin c = ci ^ {d, 8'h00}; for (k = 0; k < 8; k = k + 1) c = c[15] ? ((c << 1) ^ 16'h1021) : (c << 1); crc16_byte = c; end
    endfunction
    function [31:0] crc32c_byte(input [31:0] ci, input [7:0] d);
        integer k; reg [31:0] c;
        begin c = ci ^ d; for (k = 0; k < 8; k = k + 1) c = c[0] ? ((c >> 1) ^ 32'h82f63b78) : (c >> 1); crc32c_byte = c; end
    endfunction

    // ---- Frame under construction ----
    reg [7:0] fr [0:8191];
    integer flen;

    // Builds a frame: type 1 or 2, body length bl, frame sequence seq,
    // session sess; the DATA body is the packet sequence then random bytes,
    // the CONTROL body an opcode then random bytes. Header and frame CRCs
    // are computed.
    task build(input integer typ, input integer bl, input [31:0] seq, input [63:0] sess,
               input [31:0] pseq, input [7:0] opcode);
        integer k; reg [15:0] h; reg [31:0] c;
        begin
            flen = 28 + bl;
            fr[0] = 8'h53; fr[1] = 8'h42; fr[2] = 8'h01; fr[3] = typ[7:0];
            fr[4] = 8'h00; fr[5] = 8'h00; fr[6] = 8'h00; fr[7] = 8'h18;
            for (k = 0; k < 8; k = k + 1) fr[8 + k] = sess[63 - 8*k -: 8];
            for (k = 0; k < 4; k = k + 1) fr[16 + k] = seq[31 - 8*k -: 8];
            fr[20] = bl[15:8]; fr[21] = bl[7:0];
            h = 16'hffff;
            for (k = 0; k < 22; k = k + 1) h = crc16_byte(h, fr[k]);
            fr[22] = h[15:8]; fr[23] = h[7:0];
            for (k = 24; k < 24 + bl; k = k + 1) fr[k] = $random(seed);
            if (typ == 1) begin
                if (bl >= 4) for (k = 0; k < 4; k = k + 1) fr[24 + k] = pseq[31 - 8*k -: 8];
            end else if (bl >= 1) fr[24] = opcode;
            seal;
        end
    endtask
    // Recomputes the frame CRC-32C (after a change to the body).
    task seal;
        integer k; reg [31:0] c;
        begin
            c = 32'hffffffff;
            for (k = 0; k < flen - 4; k = k + 1) c = crc32c_byte(c, fr[k]);
            c = ~c;
            for (k = 0; k < 4; k = k + 1) fr[flen - 4 + k] = c[31 - 8*k -: 8];
        end
    endtask
    // Recomputes the header CRC-16 (after a change to the header).
    task reheader;
        integer k; reg [15:0] h;
        begin
            h = 16'hffff;
            for (k = 0; k < 22; k = k + 1) h = crc16_byte(h, fr[k]);
            fr[22] = h[15:8]; fr[23] = h[7:0];
        end
    endtask

    // ---- Driver ----
    task idle_gap;
        begin
            if (GAPS != 0 && ($random(seed) & 7) == 0) begin
                in_valid <= 1'b0;
                repeat (1 + (($random(seed) & 32'h7fffffff) % 3)) @(posedge clk);
            end
        end
    endtask
    // Sends bytes [from, to) of the frame; sop marks the first word.
    task send_range(input integer from, input integer to, input sop);
        integer p; reg two;
        begin
            p = from;
            while (p < to) begin
                idle_gap;
                two = (KEEP == 2) ? 1'b1 : (KEEP == 0) ? 1'b0 : $random(seed);
                if (p + 1 >= to) two = 1'b0;
                in_valid <= 1'b1;
                in_sop <= sop && p == from;
                in_keep <= two ? 2'b11 : 2'b01;
                in_data <= two ? {fr[p + 1], fr[p]} : {8'h00, fr[p]};
                p = p + (two ? 2 : 1);
                @(posedge clk);
            end
            in_valid <= 1'b0; in_sop <= 1'b0;
        end
    endtask
    task send_frame; send_range(0, flen, 1'b1); endtask

    // ---- Expected accepted frames ----
    // Per entry: type, then for DATA the descriptor and the payload, for
    // CONTROL the body and its length.
    reg [1:0]  q_type [0:15];
    reg [44:0] q_desc [0:15];
    reg [31:0] q_seq [0:15];
    reg [12:0] q_off [0:15];     // Offset in q_bytes of the payload or body.
    reg [12:0] q_len [0:15];
    reg [7:0]  q_bytes [0:15][0:4127];
    integer q_wr = 0, q_rd = 0;
    reg [31:0] next_seq;           // Frame sequence of the next accepted frame.
    reg [31:0] next_pseq = 32'd7;

    task expect_current(input integer typ);
        integer k, bl;
        begin
            bl = {fr[20], fr[21]};
            q_type[q_wr % 16] = typ;
            q_seq[q_wr % 16] = {fr[16], fr[17], fr[18], fr[19]};
            if (typ == 1) begin
                q_desc[q_wr % 16] = {fr[24], fr[25], fr[26], fr[27], (bl == 4) ? 13'd1 : bl[12:0] - 13'd4};
                q_len[q_wr % 16] = bl - 4;
                for (k = 0; k < bl - 4; k = k + 1) q_bytes[q_wr % 16][k] = fr[28 + k];
            end else begin
                q_len[q_wr % 16] = bl;
                for (k = 0; k < bl; k = k + 1) q_bytes[q_wr % 16][k] = fr[24 + k];
            end
            q_wr = q_wr + 1;
        end
    endtask

    // ---- Monitor ----
    reg [7:0] got [0:8191];
    integer got_n = 0, got_empty = 0;
    integer errors = 0, data_ok = 0, ctrl_ok = 0, empties = 0;
    integer k2;
    always @(posedge clk) begin
        // Frame sequence of the lane: the next frame after each accepted one.
        if (!rst && (data_frame_pulse || ctrl_frame_pulse)) exp_seq <= exp_seq + 1;
        if (data_frame_pulse) begin
            if (q_rd == q_wr || q_type[q_rd % 16] != 1) begin
                errors = errors + 1; $display("ERROR %0t: unexpected DATA commit %h", $time, ring_desc);
            end else begin
                if (ring_desc !== q_desc[q_rd % 16] || !ring_commit) begin
                    errors = errors + 1;
                    $display("ERROR %0t: DATA descriptor %h, expected %h", $time, ring_desc, q_desc[q_rd % 16]);
                end
                if (q_len[q_rd % 16] == 0) begin
                    if (got_empty != 1 || got_n != 0) begin
                        errors = errors + 1; $display("ERROR %0t: empty packet: %0d markers, %0d bytes", $time, got_empty, got_n);
                    end
                    empties = empties + 1;
                end else begin
                    if (got_n != q_len[q_rd % 16] || got_empty != 0) begin
                        errors = errors + 1;
                        $display("ERROR %0t: DATA payload of %0d bytes, expected %0d", $time, got_n, q_len[q_rd % 16]);
                    end else
                        for (k2 = 0; k2 < got_n; k2 = k2 + 1)
                            if (got[k2] !== q_bytes[q_rd % 16][k2]) begin
                                if (errors < 10) $display("ERROR %0t: payload byte %0d %h, expected %h", $time, k2, got[k2], q_bytes[q_rd % 16][k2]);
                                errors = errors + 1;
                            end
                end
                data_ok = data_ok + 1;
            end
            q_rd = q_rd + 1;
        end
        if (ctrl_frame_pulse) begin
            if (q_rd == q_wr || q_type[q_rd % 16] != 2) begin
                errors = errors + 1; $display("ERROR %0t: unexpected CONTROL message", $time);
            end else begin
                if (ctrl_body_length != q_len[q_rd % 16] || received_frame_sequence != q_seq[q_rd % 16] ||
                    received_session_id != SESSION || received_lane_id != 0 || !ctrl_valid) begin
                    errors = errors + 1; $display("ERROR %0t: CONTROL fields", $time);
                end
                for (k2 = 0; k2 < 26; k2 = k2 + 1)
                    if (ctrl_body[207 - 8*k2 -: 8] !== ((k2 < q_len[q_rd % 16]) ? q_bytes[q_rd % 16][k2] : 8'h00)) begin
                        if (errors < 10) $display("ERROR %0t: CONTROL body byte %0d", $time, k2);
                        errors = errors + 1;
                    end
                ctrl_ok = ctrl_ok + 1;
            end
            q_rd = q_rd + 1;
        end
        // Payload bytes written to the packer since the last clear.
        if (pl_clear) begin got_n = 0; got_empty = 0; end
        if (pl_empty) got_empty = got_empty + 1;
        if (pl_valid) begin
            got[got_n] = pl_data[7:0]; got_n = got_n + 1;
            if (pl_keep == 2'b11) begin got[got_n] = pl_data[15:8]; got_n = got_n + 1; end
        end
    end

    // ---- Stimulus ----
    integer bl, kind, n, i, cut, pulses0;
    integer cnt [0:15];
    reg [7:0] opc;
    reg exp_fe, exp_de, exp_ce;

    function integer rnd(input integer m);
        rnd = ($random(seed) & 32'h7fffffff) % m;
    endfunction
    function integer data_len;
        integer r;
        begin
            r = rnd(10);
            if (r < 4) data_len = rnd((MAX_PAYLOAD < 7 ? MAX_PAYLOAD : 7) + 1);
            else if (r < 7) data_len = rnd((MAX_PAYLOAD < 129 ? MAX_PAYLOAD : 129) + 1);
            else if (r < 9) data_len = rnd(MAX_PAYLOAD + 1);
            else data_len = MAX_PAYLOAD - rnd(4);
        end
    endfunction
    task pick_ctrl(output [7:0] op, output integer len);
        begin
            case (rnd(7))
                0: begin op = 8'h01; len = 26; end
                1: begin op = 8'h02; len = 12; end
                2: begin op = 8'h03; len = 13; end
                3: begin op = 8'h04; len = 5; end
                4: begin op = 8'h05; len = 5; end
                5: begin op = 8'h06; len = 3; end
                default: begin op = 8'h07; len = 5; end
            endcase
        end
    endtask
    task build_valid(input integer typ);
        integer l;
        begin
            if (typ == 1) begin
                build(1, data_len() + 4, exp_seq + (q_wr - q_rd), SESSION, next_pseq, 8'h00);
                next_pseq = next_pseq + 1;
            end else begin
                pick_ctrl(opc, l);
                build(2, l, exp_seq + (q_wr - q_rd), SESSION, 32'd0, opc);
            end
        end
    endtask
    task settle;   // Lets the pipeline finish the frames in flight.
        begin in_valid <= 1'b0; repeat (6) @(posedge clk); end
    endtask
    task check_flags(input fe, input de, input ce, input integer what);
        begin
            if (framing_error !== fe || data_frame_error !== de || ctrl_frame_error !== ce) begin
                errors = errors + 1;
                $display("ERROR %0t: case %0d: flags framing %b data %b control %b, expected %b %b %b",
                         $time, what, framing_error, data_frame_error, ctrl_frame_error, fe, de, ce);
            end
            if (q_rd != q_wr) begin
                errors = errors + 1; $display("ERROR %0t: case %0d: %0d frames not delivered", $time, what, q_wr - q_rd);
                q_rd = q_wr;
            end
            relaxed <= 1'b1; @(posedge clk); relaxed <= 1'b0; @(posedge clk);
        end
    endtask

    initial begin
        for (i = 0; i < 16; i = i + 1) cnt[i] = 0;
        repeat (4) @(posedge clk);
        rst <= 0; data_rst <= 0;
        // The first CONTROL frame syncs the CONTROL side.
        build_valid(2); expect_current(2); send_frame; settle;
        for (n = 0; n < FRAMES; n = n + 1) begin
            kind = rnd(32);
            if (kind >= 16) kind = rnd(2);          // Mostly valid frames.
            cnt[kind] = cnt[kind] + 1;
            case (kind)
                0, 1: begin   // Valid DATA / CONTROL, back to back.
                    build_valid(kind + 1); expect_current(kind + 1); send_frame;
                end
                2: begin      // Bad magic.
                    build_valid(1 + rnd(2)); fr[rnd(3)] ^= 8'h01 << rnd(8); reheader; seal;
                    settle; send_frame; settle; check_flags(1, 0, 0, kind);
                end
                3: begin      // Bad type.
                    build_valid(1 + rnd(2)); fr[3] = (rnd(2) == 0) ? 8'h00 : 8'h03 + rnd(200); reheader; seal;
                    settle; send_frame; settle; check_flags(1, 0, 0, kind);
                end
                4: begin      // Body length out of range (the frame keeps it).
                    if (rnd(2) == 0) build(1, (rnd(2) == 0) ? rnd(4) : MAX_PAYLOAD + 5 + rnd(20), exp_seq, SESSION, 0, 0);
                    else build(2, (rnd(2) == 0) ? 0 : 27 + rnd(30), exp_seq, SESSION, 0, 8'h01);
                    settle; send_frame; settle; check_flags(1, 0, 0, kind);
                end
                5: begin      // Header CRC.
                    build_valid(1 + rnd(2)); fr[rnd(24)] ^= 8'h01 << rnd(8);
                    if (fr[0] == 8'h53 && fr[1] == 8'h42 && fr[2] == 8'h01 && (fr[3] == 1 || fr[3] == 2)) begin
                        settle; send_frame; settle; check_flags(1, 0, 0, kind);
                    end
                end
                6: begin      // Frame CRC-32C.
                    build_valid(1 + rnd(2)); i = 24 + rnd(flen - 24); fr[i] ^= 8'h01 << rnd(8);
                    settle; send_frame; settle; check_flags(0, fr[3] == 1, fr[3] == 2, kind);
                end
                7: begin      // Lane id 1 (expected 0) or 2.
                    build_valid(1 + rnd(2)); fr[5] = 1 + rnd(2); reheader; seal;
                    settle; send_frame; settle; check_flags(0, fr[3] == 1, fr[3] == 2, kind);
                end
                8: begin      // Frame sequence (CONTROL: not a HELLO, which may restart it).
                    build_valid(1 + rnd(2));
                    if (fr[3] == 2 && fr[24] == 8'h01) begin fr[24] = 8'h02; fr[21] = 12; flen = 40; end
                    {fr[16], fr[17], fr[18], fr[19]} = exp_seq + (q_wr - q_rd) + 1 + rnd(5);
                    reheader; seal;
                    settle; send_frame; settle; check_flags(0, fr[3] == 1, fr[3] == 2, kind);
                end
                9: begin      // Stale DATA session: dropped silently.
                    build(1, data_len() + 4, exp_seq, SESSION - 1 - rnd(3), 0, 0);
                    settle; send_frame; settle; check_flags(0, 0, 0, kind);
                end
                10: begin     // Truncated frame, then a valid one.
                    build_valid(1 + rnd(2)); cut = 1 + rnd(flen - 1);
                    settle; send_range(0, cut, 1'b1);
                    build_valid(1 + rnd(2)); expect_current(fr[3]); send_frame;
                    settle; check_flags(1, 0, 0, kind);
                end
                11: begin     // Bytes after a valid frame.
                    build_valid(1 + rnd(2)); expect_current(fr[3]);
                    settle; send_frame; flen = 4100;
                    for (i = 0; i < 6; i = i + 1) fr[i] = $random(seed);
                    send_range(0, 1 + rnd(5), 1'b0);
                    settle; check_flags(1, 0, 0, kind);
                end
                12: begin     // CONTROL body that does not match its opcode.
                    pick_ctrl(opc, bl);
                    build(2, (bl == 26) ? 5 : 26, exp_seq, SESSION, 0, opc);
                    settle; send_frame; settle; check_flags(0, 0, 1, kind);
                end
                13: begin     // data_rst inside a DATA frame: dropped silently.
                    build(1, data_len() + 4, exp_seq, SESSION, next_pseq, 0);
                    settle; cut = 1 + rnd(flen - 1);
                    send_range(0, cut, 1'b1); data_rst <= 1'b1; @(posedge clk); data_rst <= 1'b0;
                    send_range(cut, flen, 1'b0);
                    settle; check_flags(0, 0, 0, kind);
                end
                14: begin     // rst inside a frame: the rest is discarded silently.
                    build_valid(1 + rnd(2)); settle; cut = 1 + rnd(flen - 1);
                    send_range(0, cut, 1'b1); rst <= 1'b1; @(posedge clk); rst <= 1'b0;
                    send_range(cut, flen, 1'b0);
                    settle; check_flags(0, 0, 0, kind);
                    // The CONTROL side must sync again.
                    build_valid(2); expect_current(2); send_frame; settle;
                end
                default: begin   // DATA disabled: dropped silently.
                    settle; build_valid(1); data_enable <= 1'b0; @(posedge clk); send_frame; settle;
                    data_enable <= 1'b1; check_flags(0, 0, 0, kind);
                end
            endcase
        end
        settle;
        if (q_rd != q_wr) begin errors = errors + 1; $display("ERROR: %0d frames not delivered", q_wr - q_rd); end
        if (framing_error || data_frame_error || ctrl_frame_error) begin
            errors = errors + 1; $display("ERROR: error flag set at the end");
        end
        $display("parser: %0d DATA (%0d empty) and %0d CONTROL frames checked; cases %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d %0d",
                 data_ok, empties, ctrl_ok, cnt[0], cnt[1], cnt[2], cnt[3], cnt[4], cnt[5], cnt[6], cnt[7],
                 cnt[8], cnt[9], cnt[10], cnt[11], cnt[12], cnt[13], cnt[14], cnt[15]);
        if (errors == 0 && empties > 0) $display("PASS: tb_bonded_lane_rx_parser KEEP=%0d GAPS=%0d SEED=%0d", KEEP, GAPS, SEED);
        else $display("FAIL: %0d errors", errors);
        $finish;
    end
endmodule
