// SPDX-License-Identifier: BSD-2-Clause
// Differential test of bonded_wire_rx_lane_store (with its payload packer and
// packet ring) against bonded_wire_rx_lane.
//
// Both decoders get the same script of bytes, each from its own driver,
// because the reference stalls its input while it outputs a frame and the
// new decoder does not. Nothing is compared cycle by cycle:
// - at every accepted byte each side records frame_error, the number of
//   frame_valid_pulse seen, expected_frame_sequence and out_lane_id; the two
//   records must be equal byte for byte of the script;
// - the bytes read back from the ring through its descriptors (125 MHz lane
//   clock, 100 MHz reader with a ppm offset; one delay unit is a
//   picosecond) must equal the reference out_data stream, with packet
//   sequence, start and end;
// - at the end of each script both sides must agree with the expectation
//   the script was built with (number of accepted frames, frame_error).
// The ring-full and descriptor-FIFO-full cases have no reference behaviour:
// there the refused frame is hidden from the reference and the new decoder
// is checked against explicit expectations.
//
// On the lane clock the bench also asserts, at the ring pins: at least five
// cycles between the last write of a packet and its commit, a commit never
// refused by the ring, as many words written as the descriptor covers, at
// most ceil(MAX_PAYLOAD/4) words written for any frame, and
// frame_valid_pulse equal to ring_commit.
//
// A second, small test drives a packer with one and two bytes per cycle.
//
// NEG selects a deliberate fault that the bench must report (0 = none):
//   1  one bit of a word is flipped between packer and ring
//   2  the ring never sees ring_abort
//   3  packer output delayed by one cycle on its way to the ring
//   4  the new decoder's relaxed input is stuck low
//   5  the new decoder's ring_commit_ready input is stuck high
//   6  every abort is turned into a commit at the ring
//   7  the reference never sees its frame-sequence counter advance
module tb_bonded_wire_rx_lane_store_driver #(
    parameter integer IS_GOLDEN = 0
) (
    input wire clk,
    input wire in_ready,
    output reg in_valid, output reg [7:0] in_data,
    output reg in_sop, output reg in_eop,
    output reg relaxed, output reg [1:0] session_sel, output reg [1:0] lane_sel,
    output reg [31:0] pos,
    output reg done
);
    reg [28:0] cur;
    integer seen_go;
    integer gap;

    // Script item, see add_item in the bench: the controls are applied
    // first, then `gap` idle cycles, then the byte is held until accepted.
    initial begin
        in_valid = 0; in_data = 0; in_sop = 0; in_eop = 0;
        relaxed = 0; session_sel = 0; lane_sel = 0;
        pos = 0; done = 1; seen_go = 0;
        @(negedge clk);
        forever begin
            if (tb_bonded_wire_rx_lane_store.go != seen_go) begin
                seen_go = tb_bonded_wire_rx_lane_store.go;
                pos = 0; done = 0;
            end
            if (done || pos >= tb_bonded_wire_rx_lane_store.script_len) begin
                done = 1;
                in_valid = 0; in_sop = 0; in_eop = 0;
                @(negedge clk);
            end else begin
                cur = tb_bonded_wire_rx_lane_store.script[pos];
                if (IS_GOLDEN != 0 && cur[16]) begin
                    // A frame the store must refuse: not shown to the reference.
                    in_valid = 0; in_sop = 0; in_eop = 0;
                    pos = pos + 1;
                end else begin
                    relaxed = cur[11];
                    session_sel = cur[13:12];
                    lane_sel = cur[15:14];
                    gap = cur[28:17];
                    if (!cur[10] || gap > 0) begin
                        in_valid = 0; in_sop = 0; in_eop = 0;
                        repeat (gap) @(negedge clk);
                    end
                    if (cur[10]) begin
                        in_valid = 1; in_data = cur[7:0];
                        in_sop = cur[8]; in_eop = cur[9];
                        @(posedge clk);
                        while (!in_ready) @(posedge clk);
                        @(negedge clk);
                    end
                    pos = pos + 1;
                end
            end
        end
    end
endmodule

// Packer driven with one or two bytes per cycle, idle cycles, empty-packet
// markers and clears, against a word model.
module tb_bonded_wire_rx_lane_store_packer16 #(
    parameter integer PACKETS = 4000,
    parameter integer SEED = 1
) (
    input wire clk,
    output reg done
);
    reg rst = 1, clear = 0, in_valid = 0, in_last = 0, in_empty = 0;
    reg [15:0] in_data = 0;
    reg [1:0] in_keep = 0;
    wire wr_en;
    wire [31:0] wr_data;
    bonded_rx_payload_packer dut (
        .clk(clk),.rst(rst),.clear(clear),
        .in_valid(in_valid),.in_data(in_data),.in_keep(in_keep),
        .in_last(in_last),.in_empty(in_empty),
        .wr_en(wr_en),.wr_data(wr_data)
    );

    integer seed;
    function integer rnd(input integer n);
        begin rnd = {$random(seed)} % n; end
    endfunction

    reg [31:0] exp_q [0:4095];
    integer exp_wr = 0, exp_rd = 0;
    integer words = 0, two_byte_beats = 0, clears = 0, empties = 0;
    always @(posedge clk) begin
        if (!rst && wr_en) begin
            if (exp_rd == exp_wr)
                $fatal(1, "packer16: unexpected word %08x", wr_data);
            if (wr_data !== exp_q[exp_rd % 4096])
                $fatal(1, "packer16: word %0d is %08x, expected %08x",
                       exp_rd, wr_data, exp_q[exp_rd % 4096]);
            exp_rd = exp_rd + 1;
            words = words + 1;
        end
    end

    integer p, len, idx, kind, clear_at, mfill, count;
    reg [31:0] mword;
    reg [7:0] b0, b1;
    reg two, abandon;
    initial begin
        done = 0;
        seed = SEED + 77;
        repeat (3) @(negedge clk);
        rst = 0;
        for (p = 0; p < PACKETS; p = p + 1) begin
            len = 1 + rnd(23);
            idx = 0; mfill = 0; mword = 0; abandon = 0;
            kind = rnd(10);
            clear_at = (kind == 1) ? rnd(len) : -1;
            if (kind == 0) begin
                @(negedge clk);
                in_valid = 0; in_last = 0; clear = 0; in_empty = 1;
                exp_q[exp_wr % 4096] = 32'h00000000; exp_wr = exp_wr + 1;
                empties = empties + 1;
                @(negedge clk);
                in_empty = 0;
            end else begin
                while (idx < len && !abandon) begin
                    @(negedge clk);
                    in_valid = 0; in_last = 0; clear = 0;
                    if (clear_at >= 0 && idx >= clear_at) begin
                        // Alone, or over a byte that must then be ignored.
                        clear = 1;
                        in_valid = rnd(2);
                        in_keep = 2'b01; in_data = rnd(65536); in_last = rnd(2);
                        abandon = 1;
                        clears = clears + 1;
                    end else if (rnd(4) != 0) begin
                        two = (mfill % 2 == 0) && (len - idx >= 2) && (rnd(2) == 1);
                        count = two ? 2 : 1;
                        b0 = rnd(256); b1 = rnd(256);
                        in_valid = 1;
                        in_keep = two ? 2'b11 : 2'b01;
                        // The upper byte is not payload when in_keep is 01.
                        in_data = {b1, b0};
                        in_last = (idx + count == len);
                        mword = mword | ({24'h000000, b0} << (8 * mfill));
                        if (two) begin
                            mword = mword | ({24'h000000, b1} << (8 * (mfill + 1)));
                            two_byte_beats = two_byte_beats + 1;
                        end
                        mfill = mfill + count; idx = idx + count;
                        if (mfill == 4 || in_last) begin
                            exp_q[exp_wr % 4096] = mword; exp_wr = exp_wr + 1;
                            mword = 0; mfill = 0;
                        end
                    end
                end
                @(negedge clk);
                in_valid = 0; in_last = 0; clear = 0;
            end
            if (exp_wr - exp_rd > 4000) $fatal(1, "packer16: model queue overflow");
        end
        repeat (4) @(negedge clk);
        if (exp_rd != exp_wr)
            $fatal(1, "packer16: %0d expected words were not written", exp_wr - exp_rd);
        if (two_byte_beats < PACKETS || clears < PACKETS / 20 || empties < PACKETS / 20)
            $fatal(1, "packer16: coverage too low");
        $display("packer16 ok: %0d words, %0d two-byte beats, %0d clears, %0d empty markers",
                 words, two_byte_beats, clears, empties);
        done = 1;
    end
endmodule

module tb_bonded_wire_rx_lane_store;
    parameter integer DYNAMIC = 1;
    parameter integer MAX_PAYLOAD = 4096;
    parameter integer RING_WORDS = 2048;
    // Random frames after the directed cases.
    parameter integer FRAMES = 800;
    parameter integer SEED = 1;
    parameter integer NEG = 0;

    localparam integer LANE = 1;
    localparam integer MAX_FRAME = 24 + 4 + MAX_PAYLOAD + 4;
    localparam integer FB_MAX = MAX_FRAME + 64;
    localparam integer WORDS_PER_MAX = (MAX_PAYLOAD + 3) / 4;
    localparam integer DESC_DEPTH = 16;
    localparam integer SCRIPT_MAX = 1 << 19;
    localparam integer QN = 1 << 16;
    localparam [63:0] SESSION_A = 64'h0102030405060708;
    localparam [63:0] SESSION_B = 64'h1112131415161718;
    localparam [63:0] SESSION_C = 64'hf1f2f3f4f5f6f7f8;

    // 125 MHz lane clock, 100 MHz reader about 200 ppm slow.
    reg lane_clk = 1'b0;
    reg bond_clk = 1'b0;
    always #4000 lane_clk = ~lane_clk;
    initial begin
        #1234;
        forever #5001 bond_clk = ~bond_clk;
    end

    reg rst = 1'b1;

    // ---------------------------------------------------------------
    // Script shared by the two drivers.
    // Item: [7:0] data, [8] sop, [9] eop, [10] has_byte, [11] relaxed,
    // [13:12] session select, [15:14] lane select, [16] hidden from the
    // reference, [28:17] idle cycles before the byte.
    // ---------------------------------------------------------------
    reg [28:0] script [0:SCRIPT_MAX-1];
    integer script_len = 0;
    integer go = 0;

    function [63:0] session_of(input [1:0] sel);
        begin
            case (sel)
                2'd0: session_of = SESSION_A;
                2'd1: session_of = SESSION_B;
                2'd2: session_of = 64'd0;
                default: session_of = SESSION_C;
            endcase
        end
    endfunction
    function [7:0] lane_of(input [1:0] sel);
        begin
            case (sel)
                2'd0: lane_of = LANE;
                2'd1: lane_of = 8'h07;
                2'd2: lane_of = 8'hff;
                default: lane_of = 8'h00;
            endcase
        end
    endfunction

    // ---------------------------------------------------------------
    // Reference decoder.
    // ---------------------------------------------------------------
    wire g_in_valid, g_in_ready, g_in_sop, g_in_eop, g_relaxed, g_done;
    wire [7:0] g_in_data;
    wire [1:0] g_session_sel, g_lane_sel;
    wire [31:0] g_pos;
    wire g_out_valid, g_out_sop, g_out_eop;
    reg g_out_ready = 1'b1;
    wire [7:0] g_out_data, g_lane_id;
    wire [31:0] g_out_pseq, g_out_fseq, g_efs;
    wire g_frame_error, g_pulse;
    reg [31:0] g_ovr = 0, n_ovr = 0;

    tb_bonded_wire_rx_lane_store_driver #(.IS_GOLDEN(1)) g_driver (
        .clk(lane_clk),.in_ready(g_in_ready),
        .in_valid(g_in_valid),.in_data(g_in_data),.in_sop(g_in_sop),.in_eop(g_in_eop),
        .relaxed(g_relaxed),.session_sel(g_session_sel),.lane_sel(g_lane_sel),
        .pos(g_pos),.done(g_done)
    );
    wire [63:0] g_session = session_of(g_session_sel);
    wire [7:0] g_expected_lane = lane_of(g_lane_sel);
    bonded_wire_rx_lane #(
        .LANE_ID(LANE),.MAX_PAYLOAD(MAX_PAYLOAD),.DYNAMIC_LANE_ID(DYNAMIC)
    ) golden (
        .clk(lane_clk),.rst(rst),.relaxed(g_relaxed),
        .expected_session_id(g_session),
        .expected_frame_sequence_override(g_ovr),
        .expected_lane_id(g_expected_lane),
        .in_valid(g_in_valid),.in_ready(g_in_ready),.in_data(g_in_data),
        .in_sop(g_in_sop),.in_eop(g_in_eop),
        .out_valid(g_out_valid),.out_ready(g_out_ready),.out_data(g_out_data),
        .out_sop(g_out_sop),.out_eop(g_out_eop),
        .out_packet_sequence(g_out_pseq),.out_frame_sequence(g_out_fseq),
        .out_lane_id(g_lane_id),
        .expected_frame_sequence(g_efs),
        .frame_error(g_frame_error),.frame_valid_pulse(g_pulse)
    );

    // ---------------------------------------------------------------
    // New decoder, packer and ring.
    // ---------------------------------------------------------------
    wire n_in_valid, n_in_ready, n_in_sop, n_in_eop, n_relaxed, n_done;
    wire [7:0] n_in_data;
    wire [1:0] n_session_sel, n_lane_sel;
    wire [31:0] n_pos;
    wire [7:0] n_lane_id;
    wire [31:0] n_efs;
    wire n_frame_error, n_pulse;
    wire pl_clear, pl_valid, pl_last, pl_empty;
    wire [7:0] pl_data;
    wire n_ring_abort, n_ring_commit;
    wire [44:0] n_ring_desc;
    wire ring_commit_ready, ring_overflowed;
    wire pk_wr_en;
    wire [31:0] pk_wr_data;

    tb_bonded_wire_rx_lane_store_driver #(.IS_GOLDEN(0)) n_driver (
        .clk(lane_clk),.in_ready(n_in_ready),
        .in_valid(n_in_valid),.in_data(n_in_data),.in_sop(n_in_sop),.in_eop(n_in_eop),
        .relaxed(n_relaxed),.session_sel(n_session_sel),.lane_sel(n_lane_sel),
        .pos(n_pos),.done(n_done)
    );
    wire [63:0] n_session = session_of(n_session_sel);
    wire [7:0] n_expected_lane = lane_of(n_lane_sel);
    wire n_relaxed_pin = (NEG == 4) ? 1'b0 : n_relaxed;
    wire n_commit_ready_pin = (NEG == 5) ? 1'b1 : ring_commit_ready;
    bonded_wire_rx_lane_store #(
        .LANE_ID(LANE),.MAX_PAYLOAD(MAX_PAYLOAD),.DYNAMIC_LANE_ID(DYNAMIC)
    ) dut (
        .clk(lane_clk),.rst(rst),.relaxed(n_relaxed_pin),
        .expected_session_id(n_session),
        .expected_frame_sequence_override(n_ovr),
        .expected_lane_id(n_expected_lane),
        .in_valid(n_in_valid),.in_ready(n_in_ready),.in_data(n_in_data),
        .in_sop(n_in_sop),.in_eop(n_in_eop),
        .out_lane_id(n_lane_id),
        .expected_frame_sequence(n_efs),
        .frame_error(n_frame_error),.frame_valid_pulse(n_pulse),
        .pl_clear(pl_clear),.pl_valid(pl_valid),.pl_data(pl_data),
        .pl_last(pl_last),.pl_empty(pl_empty),
        .ring_abort(n_ring_abort),.ring_commit(n_ring_commit),
        .ring_desc(n_ring_desc),.ring_commit_ready(n_commit_ready_pin)
    );
    bonded_rx_payload_packer packer (
        .clk(lane_clk),.rst(rst),.clear(pl_clear),
        .in_valid(pl_valid),.in_data({8'h00, pl_data}),.in_keep(2'b01),
        .in_last(pl_last),.in_empty(pl_empty),
        .wr_en(pk_wr_en),.wr_data(pk_wr_data)
    );

    // Fault injection between the decoder, the packer and the ring.
    reg pk_wr_en_q = 1'b0;
    reg [31:0] pk_wr_data_q = 32'd0;
    integer neg_word_count = 0;
    always @(posedge lane_clk) begin
        pk_wr_en_q <= pk_wr_en && !rst;
        pk_wr_data_q <= pk_wr_data;
        if (pk_wr_en) neg_word_count <= neg_word_count + 1;
    end
    wire neg_flip = (NEG == 1) && (neg_word_count % 97 == 96);
    wire ring_wr_en = (NEG == 3) ? pk_wr_en_q : pk_wr_en;
    wire [31:0] ring_wr_data = (NEG == 3) ? pk_wr_data_q
                                          : (pk_wr_data ^ {31'd0, neg_flip});
    wire ring_abort_pin = (NEG == 2 || NEG == 6) ? 1'b0 : n_ring_abort;
    wire ring_commit_pin = (NEG == 6) ? (n_ring_commit || n_ring_abort) : n_ring_commit;

    wire ring_rd_en;
    wire [31:0] ring_rd_data;
    wire desc_valid, desc_ready;
    wire [44:0] desc_data;
    bonded_packet_ring #(
        .DATA_WIDTH(32),.RING_WORDS(RING_WORDS),.DESC_WIDTH(45),.DESC_FIFO_DEPTH(DESC_DEPTH)
    ) ring (
        .wr_clk(lane_clk),.wr_rst_n(!rst),
        .wr_en(ring_wr_en),.wr_data(ring_wr_data),
        .wr_abort(ring_abort_pin),.wr_commit(ring_commit_pin),.wr_desc(n_ring_desc),
        .wr_commit_ready(ring_commit_ready),.wr_overflowed(ring_overflowed),
        .rd_clk(bond_clk),.rd_rst_n(!rst),
        .rd_en(ring_rd_en),.rd_data(ring_rd_data),
        .desc_valid(desc_valid),.desc_ready(desc_ready),.desc_data(desc_data)
    );

    // The lane's frame-sequence counter, as bonded_two_lane_rx keeps it.
    reg ovr_load = 1'b0;
    reg [31:0] ovr_value = 32'd0;
    reg [15:0] g_pulses = 0, n_pulses = 0;
    always @(posedge lane_clk) begin
        if (ovr_load) begin
            g_ovr <= ovr_value; n_ovr <= ovr_value;
        end else begin
            if (g_pulse && NEG != 7) g_ovr <= g_ovr + 1'b1;
            if (n_pulse) n_ovr <= n_ovr + 1'b1;
        end
        if (rst) begin
            g_pulses <= 0; n_pulses <= 0;
        end else begin
            if (g_pulse) g_pulses <= g_pulses + 1'b1;
            if (n_pulse) n_pulses <= n_pulses + 1'b1;
        end
    end

    // ---------------------------------------------------------------
    // Comparison queues: payload bytes and per-byte decoder state.
    // ---------------------------------------------------------------
    reg [41:0] qa [0:QN-1];
    reg [41:0] qb [0:QN-1];
    integer qa_wr = 0, qa_rd = 0, qb_wr = 0, qb_rd = 0;
    reg [80:0] ta [0:QN-1];
    reg [80:0] tb [0:QN-1];
    integer ta_wr = 0, ta_rd = 0, tb_wr = 0, tb_rd = 0;
    reg trace_on = 1'b1;
    integer g_packets = 0;
    integer bytes_compared = 0, packets_compared = 0, states_compared = 0;
    reg [41:0] ea, eb;
    reg [80:0] sa, sb;

    reg [1:0] g_ready_mode = 0;
    integer mseed;
    always @(posedge lane_clk)
        g_out_ready <= (g_ready_mode == 0) ? 1'b1 : (({$random(mseed)} % 4) != 0);

    always @(posedge lane_clk) begin
        if (rst) begin
            g_packets = 0;
        end else begin
            if (g_out_valid && g_out_ready) begin
                qa[qa_wr % QN] = {g_out_pseq, g_out_sop, g_out_eop, g_out_data};
                qa_wr = qa_wr + 1;
                if (g_out_eop) g_packets = g_packets + 1;
            end
            if (trace_on && g_in_valid && g_in_ready) begin
                ta[ta_wr % QN] = {g_pos[23:0], g_frame_error,
                                  g_pulses + {15'd0, g_pulse}, g_efs, g_lane_id};
                ta_wr = ta_wr + 1;
            end
            if (trace_on && n_in_valid && n_in_ready) begin
                tb[tb_wr % QN] = {n_pos[23:0], n_frame_error,
                                  n_pulses + {15'd0, n_pulse}, n_efs, n_lane_id};
                tb_wr = tb_wr + 1;
            end
        end
        if (qa_wr - qa_rd >= QN || qb_wr - qb_rd >= QN ||
            ta_wr - ta_rd >= QN || tb_wr - tb_rd >= QN)
            $fatal(1, "comparison queue overflow");
        while (qa_rd != qa_wr && qb_rd != qb_wr) begin
            ea = qa[qa_rd % QN]; eb = qb[qb_rd % QN];
            if (ea !== eb)
                $fatal(1, "payload mismatch at byte %0d: reference seq=%08x sop=%b eop=%b data=%02x, ring seq=%08x sop=%b eop=%b data=%02x",
                       bytes_compared, ea[41:10], ea[9], ea[8], ea[7:0],
                       eb[41:10], eb[9], eb[8], eb[7:0]);
            if (ea[8]) packets_compared = packets_compared + 1;
            bytes_compared = bytes_compared + 1;
            qa_rd = qa_rd + 1; qb_rd = qb_rd + 1;
        end
        while (ta_rd != ta_wr && tb_rd != tb_wr) begin
            sa = ta[ta_rd % QN]; sb = tb[tb_rd % QN];
            if (sa !== sb)
                $fatal(1, "decoder state differs at script item %0d/%0d: reference error=%b pulses=%0d expected_seq=%08x lane=%02x, new error=%b pulses=%0d expected_seq=%08x lane=%02x",
                       sa[80:57], sb[80:57], sa[56], sa[55:40], sa[39:8], sa[7:0],
                       sb[56], sb[55:40], sb[39:8], sb[7:0]);
            states_compared = states_compared + 1;
            ta_rd = ta_rd + 1; tb_rd = tb_rd + 1;
        end
    end

    // ---------------------------------------------------------------
    // Ring reader (bonding clock). Like the merge it serves, it takes every
    // descriptor at once into a queue of its own, so that the descriptor
    // FIFO only fills when the reader is disabled. It then reads exactly
    // the words each descriptor covers, the first one in the cycle after
    // the descriptor handshake when it is idle.
    // ---------------------------------------------------------------
    localparam R_IDLE = 1'b0, R_READ = 1'b1;
    localparam integer DQN = 1024;
    reg reader_enable = 1'b1;
    reg [1:0] reader_stall_mode = 0;
    reg r_state = R_IDLE;
    reg [44:0] dq [0:DQN-1];
    integer dq_wr = 0, dq_rd = 0;
    reg [44:0] r_desc;
    reg [31:0] r_seq;
    reg [12:0] r_len;
    integer r_words = 0, r_issued = 0, r_got = 0;
    reg r_pending = 1'b0, r_stall = 1'b0;
    integer descriptors = 0;
    integer rseed, rb, ridx;
    assign desc_ready = reader_enable && !rst;
    assign ring_rd_en = (r_state == R_READ) && (r_issued < r_words) && !r_stall;
    always @(posedge bond_clk or posedge rst) begin
        if (rst) begin
            r_state <= R_IDLE; r_pending <= 1'b0; r_stall <= 1'b0;
            r_issued <= 0; r_got <= 0; r_words <= 0;
            descriptors = 0; dq_wr = 0; dq_rd = 0;
        end else begin
            r_stall <= (reader_stall_mode == 0) ? 1'b0 : (({$random(rseed)} % 2) != 0);
            r_pending <= ring_rd_en;
            if (desc_valid && desc_ready) begin
                if (desc_data[12:0] == 0 || desc_data[12:0] > MAX_PAYLOAD)
                    $fatal(1, "descriptor with length %0d", desc_data[12:0]);
                if (dq_wr - dq_rd >= DQN) $fatal(1, "bench descriptor queue overflow");
                dq[dq_wr % DQN] = desc_data;
                dq_wr = dq_wr + 1;
                descriptors = descriptors + 1;
            end
            if (r_state == R_IDLE) begin
                if (dq_rd != dq_wr) begin
                    r_desc = dq[dq_rd % DQN];
                    dq_rd = dq_rd + 1;
                    r_seq <= r_desc[44:13];
                    r_len <= r_desc[12:0];
                    r_words <= (r_desc[12:0] + 3) / 4;
                    r_issued <= 0; r_got <= 0;
                    r_state <= R_READ;
                end
            end else begin
                if (ring_rd_en) r_issued <= r_issued + 1;
                if (r_pending) begin
                    for (rb = 0; rb < 4; rb = rb + 1) begin
                        ridx = 4 * r_got + rb;
                        if (ridx < r_len) begin
                            qb[qb_wr % QN] = {r_seq, ridx == 0, ridx == r_len - 1,
                                              ring_rd_data[8*rb +: 8]};
                            qb_wr = qb_wr + 1;
                        end else if (ring_rd_data[8*rb +: 8] !== 8'h00) begin
                            $fatal(1, "unused byte %0d of the last word of a %0d-byte packet is %02x",
                                   rb, r_len, ring_rd_data[8*rb +: 8]);
                        end
                    end
                    r_got <= r_got + 1;
                    if (r_got + 1 == r_words) r_state <= R_IDLE;
                end
            end
        end
    end

    // ---------------------------------------------------------------
    // Lane-clock assertions at the ring pins.
    // ---------------------------------------------------------------
    integer cyc = 0, last_wr_cyc = -1000, words_since = 0;
    integer min_gap = 1000000, commits = 0, aborts = 0, refused_seen = 0;
    integer pin_len;
    reg overflow_expected = 1'b0;
    wire pin_checks = (NEG != 6);
    always @(posedge lane_clk) begin
        cyc = cyc + 1;
        if (rst) begin
            words_since = 0; last_wr_cyc = -1000;
        end else begin
            if (n_pulse !== n_ring_commit)
                $fatal(1, "frame_valid_pulse=%b but ring_commit=%b", n_pulse, n_ring_commit);
            if (n_ring_commit && n_ring_abort)
                $fatal(1, "ring_commit together with ring_abort");
            if (ring_commit_pin && pin_checks) begin
                if (ring_wr_en)
                    $fatal(1, "ring write in the cycle of the commit");
                if (!ring_commit_ready)
                    $fatal(1, "the ring refused a commit the decoder had announced");
                if (cyc - last_wr_cyc < 5)
                    $fatal(1, "last ring write only %0d lane cycles before the commit", cyc - last_wr_cyc);
                if (cyc - last_wr_cyc < min_gap) min_gap = cyc - last_wr_cyc;
                pin_len = n_ring_desc[12:0];
                if (pin_len < 1 || pin_len > MAX_PAYLOAD)
                    $fatal(1, "commit with length %0d", pin_len);
                if (words_since != (pin_len + 3) / 4)
                    $fatal(1, "commit of %0d bytes covers %0d ring words", pin_len, words_since);
                commits = commits + 1;
                words_since = 0;
            end
            if (ring_abort_pin) begin
                aborts = aborts + 1;
                words_since = 0;
            end else if (ring_wr_en && !ring_commit_pin) begin
                words_since = words_since + 1;
                last_wr_cyc = cyc;
                if (words_since > WORDS_PER_MAX && pin_checks && NEG != 2)
                    $fatal(1, "%0d ring words written for one frame", words_since);
            end
            if (ring_overflowed && !overflow_expected)
                $fatal(1, "ring overflow where every packet fits");
            if (ring_overflowed) refused_seen = refused_seen + 1;
        end
    end

    // ---------------------------------------------------------------
    // Script construction, with the expected outcome of each frame.
    // ---------------------------------------------------------------
    integer seed;
    function integer rnd(input integer n);
        begin rnd = {$random(seed)} % n; end
    endfunction
    function [15:0] crc16_byte(input [15:0] crc_in, input [7:0] data);
        integer k; reg [15:0] c;
        begin
            c = crc_in ^ {data, 8'h00};
            for (k = 0; k < 8; k = k + 1)
                c = c[15] ? ((c << 1) ^ 16'h1021) : (c << 1);
            crc16_byte = c;
        end
    endfunction
    function [31:0] crc32c_byte(input [31:0] crc_in, input [7:0] data);
        integer k; reg [31:0] c;
        begin
            c = crc_in ^ {24'h000000, data};
            for (k = 0; k < 8; k = k + 1)
                c = c[0] ? ((c >> 1) ^ 32'h82f63b78) : (c >> 1);
            crc32c_byte = c;
        end
    endfunction

    // Controls given to the items appended next.
    reg c_relaxed = 0, c_skip = 0;
    reg [1:0] c_sess = 0, c_lane = 0;
    reg last_relaxed = 0;
    integer frame_gap = 0;
    reg byte_gaps = 0;
    // Expected state: frames accepted since reset, the lane's frame
    // sequence, frame_error. A frame rejected in the check cycle is judged
    // with the relaxed value of the item that follows it, which is on the
    // decoder input during that cycle.
    integer m_pulses = 0;
    reg [31:0] m_seq = 0;
    reg m_error = 0;
    reg pend_check_err = 0;
    reg phase_reset = 0;
    reg [31:0] phase_ovr = 0;
    integer frames_good = 0, frames_bad = 0, frames_stale = 0, phases = 0;

    task add_item(input [7:0] data, input sop, input eop, input has_byte, input integer gap);
        begin
            if (pend_check_err) begin
                if (!c_relaxed) m_error = 1;
                pend_check_err = 0;
            end
            if (script_len >= SCRIPT_MAX) $fatal(1, "script too long");
            script[script_len] = {gap[11:0], c_skip, c_lane, c_sess, c_relaxed,
                                  has_byte, eop, sop, data};
            script_len = script_len + 1;
            last_relaxed = c_relaxed;
        end
    endtask
    task idle(input integer cycles);
        begin add_item(8'h00, 1'b0, 1'b0, 1'b0, cycles); end
    endtask

    reg [7:0] fb [0:FB_MAX-1];
    reg [7:0] pay [0:MAX_PAYLOAD+15];
    integer pay_len = 0, fb_len = 0;
    reg [7:0] f_lane;
    reg [63:0] f_session;
    reg [31:0] f_seq, f_pseq;
    integer f_lenfield, f_patch_idx;
    reg [7:0] f_patch_val;
    reg [15:0] f_hcrc_xor;

    // Fields and payload of a frame that the decoder must accept now.
    task frame_defaults(input integer len);
        integer i;
        begin
            pay_len = len;
            for (i = 0; i < len; i = i + 1) pay[i] = rnd(256);
            f_lane = LANE; f_session = SESSION_A; f_seq = m_seq;
            f_pseq = $random(seed);
            f_lenfield = -1; f_patch_idx = -1; f_patch_val = 0; f_hcrc_xor = 0;
        end
    endtask
    // Same layout and CRCs as bonded_wire_tx_lane. f_patch_idx replaces one
    // header byte before the CRCs are computed, so that only the field check
    // can reject the frame; f_hcrc_xor damages the header CRC alone.
    task build_frame;
        integer i;
        reg [15:0] hc, lf;
        reg [31:0] fc;
        begin
            lf = (f_lenfield < 0) ? pay_len + 4 : f_lenfield;
            fb[0] = 8'h53; fb[1] = 8'h42; fb[2] = 8'h01; fb[3] = 8'h01;
            fb[4] = 8'h00; fb[5] = f_lane; fb[6] = 8'h00; fb[7] = 8'h18;
            for (i = 0; i < 8; i = i + 1) fb[8 + i] = f_session[8*(7-i) +: 8];
            for (i = 0; i < 4; i = i + 1) fb[16 + i] = f_seq[8*(3-i) +: 8];
            fb[20] = lf[15:8]; fb[21] = lf[7:0];
            if (f_patch_idx >= 0) fb[f_patch_idx] = f_patch_val;
            hc = 16'hffff;
            for (i = 0; i < 22; i = i + 1) hc = crc16_byte(hc, fb[i]);
            hc = hc ^ f_hcrc_xor;
            fb[22] = hc[15:8]; fb[23] = hc[7:0];
            for (i = 0; i < 4; i = i + 1) fb[24 + i] = f_pseq[8*(3-i) +: 8];
            for (i = 0; i < pay_len; i = i + 1) fb[28 + i] = pay[i];
            fc = 32'hffffffff;
            for (i = 0; i < 28 + pay_len; i = i + 1) fc = crc32c_byte(fc, fb[i]);
            fc = ~fc;
            for (i = 0; i < 4; i = i + 1) fb[28 + pay_len + i] = fc[8*(3-i) +: 8];
            fb_len = 32 + pay_len;
        end
    endtask
    // Appends fb[0..n-1]; the first byte carries in_sop.
    task add_frame(input integer n, input integer with_eop);
        integer i, gap;
        begin
            for (i = 0; i < n; i = i + 1) begin
                gap = (i == 0) ? frame_gap :
                      (byte_gaps && rnd(8) == 0) ? 1 + rnd(3) : 0;
                add_item(fb[i], i == 0, (i == n - 1) && (with_eop != 0), 1'b1, gap);
            end
        end
    endtask

    task good(input integer len);
        begin
            frame_defaults(len); build_frame; add_frame(fb_len, 1);
            if (!c_skip) begin
                m_pulses = m_pulses + 1; m_seq = m_seq + 1;
            end
            frames_good = frames_good + 1;
        end
    endtask
    // A complete frame, built by the caller, that the check cycle rejects.
    task bad_checked(input integer n);
        begin
            add_frame(n, 1); pend_check_err = 1;
            frames_bad = frames_bad + 1;
        end
    endtask
    // A frame cut without in_eop. The next item must be the first byte of
    // another frame: its in_sop restarts the decoder, which is an error.
    task bad_cut(input integer n);
        begin
            add_frame(n, 0); pend_check_err = 1;
            frames_bad = frames_bad + 1;
        end
    endtask
    // Bytes without in_sop while the decoder is idle: each is an error.
    task garbage(input integer n);
        integer i;
        begin
            for (i = 0; i < n; i = i + 1) begin
                add_item(rnd(256), 1'b0, (rnd(4) == 0), 1'b1, (i == 0) ? frame_gap : 0);
                if (!c_relaxed) m_error = 1;
            end
            frames_bad = frames_bad + 1;
        end
    endtask

    // ---------------------------------------------------------------
    // Running a script.
    // ---------------------------------------------------------------
    task begin_phase(input integer do_reset, input [31:0] ovr_start);
        begin
            script_len = 0;
            phase_reset = (do_reset != 0);
            phase_ovr = ovr_start;
            c_relaxed = 0; c_skip = 0; c_sess = 0; c_lane = 0;
            frame_gap = 0; byte_gaps = 0;
            if (do_reset != 0) begin
                m_pulses = 0; m_seq = ovr_start; m_error = 0; pend_check_err = 0;
            end
        end
    endtask
    // The first byte is already offered when the reset is released.
    task run_phase;
        begin
            if (pend_check_err) begin
                if (!last_relaxed) m_error = 1;
                pend_check_err = 0;
            end
            phases = phases + 1;
            @(negedge lane_clk);
            if (phase_reset) begin
                rst = 1'b1; ovr_load = 1'b1; ovr_value = phase_ovr;
                repeat (4) @(negedge lane_clk);
                ovr_load = 1'b0;
            end
            go = go + 1;
            repeat (3) @(negedge lane_clk);
            rst = 1'b0;
        end
    endtask
    task wait_drivers;
        integer quiet, guard;
        begin
            quiet = 0; guard = 0;
            while (quiet < 64) begin
                @(negedge lane_clk);
                guard = guard + 1;
                if (guard > 4000000) $fatal(1, "timeout waiting for the drivers");
                if (g_done && n_done && !g_out_valid && g_in_ready && n_in_ready)
                    quiet = quiet + 1;
                else quiet = 0;
            end
        end
    endtask
    task wait_quiet;
        integer quiet, guard;
        begin
            quiet = 0; guard = 0;
            while (quiet < 64) begin
                @(negedge lane_clk);
                guard = guard + 1;
                if (guard > 4000000)
                    $fatal(1, "timeout: drivers done %b %b, reference bytes without ring data %0d, ring bytes without reference %0d, unmatched states %0d %0d, descriptor pending %b",
                           g_done, n_done, qa_wr - qa_rd, qb_wr - qb_rd,
                           ta_wr - ta_rd, tb_wr - tb_rd, desc_valid);
                if (g_done && n_done && !g_out_valid && g_in_ready && n_in_ready &&
                    r_state == R_IDLE && !desc_valid && dq_rd == dq_wr &&
                    qa_rd == qa_wr && qb_rd == qb_wr && ta_rd == ta_wr && tb_rd == tb_wr)
                    quiet = quiet + 1;
                else quiet = 0;
            end
        end
    endtask
    // n_error_extra: the store refused a frame the reference never saw.
    task check_sync(input n_error_extra);
        begin
            if (g_frame_error !== m_error)
                $fatal(1, "reference frame_error=%b, expected %b", g_frame_error, m_error);
            if (n_frame_error !== (m_error || n_error_extra))
                $fatal(1, "new frame_error=%b, expected %b", n_frame_error, m_error || n_error_extra);
            if (g_pulses != m_pulses || n_pulses != m_pulses)
                $fatal(1, "accepted frames: reference %0d, new %0d, expected %0d",
                       g_pulses, n_pulses, m_pulses);
            if (g_efs !== n_efs)
                $fatal(1, "expected_frame_sequence: reference %08x, new %08x", g_efs, n_efs);
            if (g_ovr !== m_seq || n_ovr !== m_seq)
                $fatal(1, "lane frame sequence: reference %08x, new %08x, expected %08x",
                       g_ovr, n_ovr, m_seq);
            if (g_lane_id !== n_lane_id)
                $fatal(1, "out_lane_id: reference %02x, new %02x", g_lane_id, n_lane_id);
            if (g_packets != m_pulses)
                $fatal(1, "reference delivered %0d packets for %0d accepted frames", g_packets, m_pulses);
            if (ring.wr_spec_ptr !== ring.wr_commit_ptr)
                $fatal(1, "uncommitted words left in the ring between frames");
            if (ring_overflowed)
                $fatal(1, "wr_overflowed left set between frames");
        end
    endtask
    task check_descriptors;
        begin
            if (descriptors != m_pulses)
                $fatal(1, "%0d descriptors for %0d accepted frames", descriptors, m_pulses);
        end
    endtask
    task run_and_check;
        begin
            run_phase; wait_quiet; check_sync(1'b0); check_descriptors;
        end
    endtask

    // good frame, <bad part built by the caller>, good frame
    task case_begin(input relaxed);
        begin
            begin_phase(1, rnd(1000));
            c_relaxed = relaxed;
            good(1 + rnd(20));
        end
    endtask
    task case_end;
        begin
            good(1 + rnd(20));
            idle(3);
            run_and_check;
        end
    endtask

    // ---------------------------------------------------------------
    // Directed cases.
    // ---------------------------------------------------------------
    integer i, j, r, len, n, kind, batch;
    integer lengths [0:16];
    reg [7:0] vector [0:34];
    reg [31:0] tcrc;

    task test_vector;
        begin
            // Frame produced by the Python codec (tb_bonded_wire_rx_lane).
            vector[0]=8'h53; vector[1]=8'h42; vector[2]=8'h01; vector[3]=8'h01;
            vector[4]=8'h00; vector[5]=8'h01; vector[6]=8'h00; vector[7]=8'h18;
            vector[8]=8'h01; vector[9]=8'h02; vector[10]=8'h03; vector[11]=8'h04;
            vector[12]=8'h05; vector[13]=8'h06; vector[14]=8'h07; vector[15]=8'h08;
            vector[16]=8'h00; vector[17]=8'h00; vector[18]=8'h00; vector[19]=8'h00;
            vector[20]=8'h00; vector[21]=8'h07; vector[22]=8'h6a; vector[23]=8'h2f;
            vector[24]=8'h11; vector[25]=8'h22; vector[26]=8'h33; vector[27]=8'h44;
            vector[28]=8'haa; vector[29]=8'hbb; vector[30]=8'hcc;
            vector[31]=8'hcc; vector[32]=8'h37; vector[33]=8'hd6; vector[34]=8'h56;
            begin_phase(1, 0);
            frame_defaults(3);
            pay[0] = 8'haa; pay[1] = 8'hbb; pay[2] = 8'hcc;
            f_pseq = 32'h11223344;
            build_frame;
            for (i = 0; i < 35; i = i + 1)
                if (fb_len != 35 || fb[i] !== vector[i])
                    $fatal(1, "bench frame builder disagrees with the Python vector at byte %0d", i);
            add_frame(fb_len, 1);
            m_pulses = m_pulses + 1; m_seq = m_seq + 1;
            run_and_check;
        end
    endtask

    task test_lengths(input integer gaps);
        begin
            begin_phase(1, 0);
            byte_gaps = (gaps != 0);
            g_ready_mode = (gaps != 0) ? 1 : 0;
            reader_stall_mode = (gaps != 0) ? 1 : 0;
            for (i = 0; i < 17; i = i + 1)
                if (lengths[i] <= MAX_PAYLOAD) good(lengths[i]);
            // The longest frame once more, then the shortest ones.
            good(MAX_PAYLOAD); good(0); good(1); good(0);
            run_and_check;
            g_ready_mode = 0; reader_stall_mode = 0;
        end
    endtask

    task test_errors(input relaxed);
        begin
            // Frame CRC-32C: last CRC byte, then one payload bit.
            case_begin(relaxed);
            frame_defaults(9); build_frame; fb[fb_len-1] = fb[fb_len-1] ^ 8'h01;
            bad_checked(fb_len); case_end;
            case_begin(relaxed);
            frame_defaults(9); build_frame; fb[28+4] = fb[28+4] ^ 8'h40;
            bad_checked(fb_len); case_end;
            // Header CRC-16 alone (the CRC-32C covers the damaged value).
            case_begin(relaxed);
            frame_defaults(9); f_hcrc_xor = 16'h0100; build_frame;
            bad_checked(fb_len); case_end;
            // Every constant header field, with both CRCs valid.
            for (j = 0; j < 8; j = j + 1) if (j != 5) begin
                case_begin(relaxed);
                frame_defaults(6); build_frame;
                f_patch_idx = j; f_patch_val = fb[j] ^ (8'h01 << rnd(8));
                build_frame;
                bad_checked(fb_len); case_end;
            end
            // Lane identifier, with both CRCs valid.
            case_begin(relaxed);
            frame_defaults(6); f_lane = 8'h07; build_frame;
            bad_checked(fb_len); case_end;
            // Session, sequence and length fields damaged after the CRCs.
            for (j = 8; j < 22; j = j + 1) begin
                case_begin(relaxed);
                frame_defaults(6); build_frame; fb[j] = fb[j] ^ (8'h01 << rnd(8));
                bad_checked(fb_len); case_end;
            end
            // Body length below 4 and above MAX_PAYLOAD + 4, CRCs valid.
            case_begin(relaxed);
            frame_defaults(0); f_lenfield = 3; build_frame;
            bad_checked(fb_len); case_end;
            case_begin(relaxed);
            frame_defaults(0); f_lenfield = 0; build_frame;
            bad_checked(fb_len); case_end;
            // Body length below 4 on a frame whose size agrees with it, the
            // CRC-32C following the short body: only the length check
            // rejects it.
            for (j = 0; j < 4; j = j + 1) begin
                case_begin(relaxed);
                frame_defaults(0); f_lenfield = j; build_frame;
                for (n = 0; n < j; n = n + 1) fb[24 + n] = rnd(256);
                tcrc = 32'hffffffff;
                for (n = 0; n < 24 + j; n = n + 1) tcrc = crc32c_byte(tcrc, fb[n]);
                tcrc = ~tcrc;
                for (n = 0; n < 4; n = n + 1) fb[24 + j + n] = tcrc[8*(3-n) +: 8];
                bad_checked(28 + j); case_end;
            end
            case_begin(relaxed);
            frame_defaults(8); f_lenfield = MAX_PAYLOAD + 5; build_frame;
            bad_checked(fb_len); case_end;
            // A length field above the limit on a frame of the largest size:
            // the payload window must stop at MAX_PAYLOAD.
            case_begin(relaxed);
            frame_defaults(MAX_PAYLOAD); f_lenfield = MAX_PAYLOAD + 8; build_frame;
            bad_checked(fb_len); case_end;
            case_begin(relaxed);
            frame_defaults(MAX_PAYLOAD); f_lenfield = 60000; build_frame;
            bad_checked(fb_len); case_end;
            // Length field one more and one less than the bytes present.
            case_begin(relaxed);
            frame_defaults(8); f_lenfield = 13; build_frame;
            bad_checked(fb_len); case_end;
            case_begin(relaxed);
            frame_defaults(8); f_lenfield = 11; build_frame;
            bad_checked(fb_len); case_end;
            // Three bytes too many before in_eop.
            case_begin(relaxed);
            frame_defaults(8); build_frame;
            fb[fb_len] = 8'h11; fb[fb_len+1] = 8'h22; fb[fb_len+2] = 8'h33;
            bad_checked(fb_len + 3); case_end;
            // Wrong session with valid CRCs: dropped without an error.
            case_begin(relaxed);
            frame_defaults(7); f_session = SESSION_B; build_frame;
            add_frame(fb_len, 1); frames_stale = frames_stale + 1; case_end;
            // Wrong session and wrong frame sequence together: the session is
            // checked first, so the frame is stale and dropped silently.
            case_begin(relaxed);
            frame_defaults(7); f_session = SESSION_B; f_seq = m_seq + 1; build_frame;
            add_frame(fb_len, 1); frames_stale = frames_stale + 1; case_end;
            case_begin(relaxed);
            frame_defaults(7); f_session = SESSION_C; f_seq = m_seq - 1; build_frame;
            add_frame(fb_len, 1); frames_stale = frames_stale + 1; case_end;
            // No session, and a frame that itself carries session 0: the
            // frame start is still refused, whatever relaxed is.
            case_begin(relaxed);
            c_sess = 2;
            frame_defaults(5); f_session = 64'd0; build_frame; add_frame(fb_len, 1);
            if (!relaxed) m_error = 1;
            idle(2);
            c_sess = 0;
            case_end;
            // The expected lane is read in the check cycle, not at in_sop:
            // changed to another lane after the last byte (rejected when
            // DYNAMIC), and wrong at in_sop but right in the check cycle.
            case_begin(relaxed);
            idle(2);
            frame_defaults(5); build_frame; add_frame(fb_len, 1);
            if (DYNAMIC != 0) pend_check_err = 1;
            else begin m_pulses = m_pulses + 1; m_seq = m_seq + 1; end
            c_lane = 1; idle(2); c_lane = 0;
            case_end;
            case_begin(relaxed);
            idle(2);
            c_lane = 1;
            frame_defaults(5); build_frame; add_frame(fb_len, 1);
            m_pulses = m_pulses + 1; m_seq = m_seq + 1;
            c_lane = 0; idle(2);
            case_end;
            // Wrong frame sequence, one ahead and one behind.
            case_begin(relaxed);
            frame_defaults(7); f_seq = m_seq + 1; build_frame;
            bad_checked(fb_len); case_end;
            case_begin(relaxed);
            frame_defaults(7); f_seq = m_seq - 1; build_frame;
            bad_checked(fb_len); case_end;
            // Frames ended early by in_eop.
            for (j = 0; j < 9; j = j + 1) begin
                case_begin(relaxed);
                frame_defaults(13); build_frame;
                n = (j == 0) ? 2 : (j == 1) ? 5 : (j == 2) ? 24 : (j == 3) ? 27 :
                    (j == 4) ? 28 : (j == 5) ? 29 : (j == 6) ? 34 : (j == 7) ? 41 : 44;
                bad_checked(n); case_end;
            end
            // Frames cut without in_eop, restarted by the next in_sop: in
            // the header, in the payload at each word phase, at the end of
            // the payload and inside the CRC.
            for (j = 0; j < 12; j = j + 1) begin
                case_begin(relaxed);
                frame_defaults(13); build_frame;
                n = (j == 0) ? 1 : (j == 1) ? 10 : (j == 2) ? 24 : (j == 3) ? 28 :
                    (j == 4) ? 29 : (j == 5) ? 30 : (j == 6) ? 31 : (j == 7) ? 32 :
                    (j == 8) ? 40 : (j == 9) ? 41 : (j == 10) ? 43 : 44;
                bad_cut(n); case_end;
            end
            // A frame of the largest size cut one byte before its end.
            case_begin(relaxed);
            frame_defaults(MAX_PAYLOAD); build_frame;
            bad_cut(fb_len - 1); case_end;
            // Bytes outside a frame, and a one-byte frame.
            case_begin(relaxed);
            garbage(3); case_end;
            case_begin(relaxed);
            add_item(8'h53, 1'b1, 1'b1, 1'b1, 0);
            if (!relaxed) m_error = 1;
            case_end;
            // Over-length: no in_eop within MAX_FRAME bytes. The decoder
            // leaves the frame at the next byte; the rest is outside a frame.
            case_begin(relaxed);
            frame_defaults(MAX_PAYLOAD); build_frame;
            for (j = 0; j < 7; j = j + 1) fb[fb_len + j] = rnd(256);
            add_frame(fb_len + 7, 0);
            if (!relaxed) m_error = 1;
            frames_bad = frames_bad + 1;
            case_end;
            // No session: the frame start is refused, the rest is outside
            // a frame.
            case_begin(relaxed);
            c_sess = 2;
            frame_defaults(5); build_frame; add_frame(fb_len, 1);
            if (!relaxed) m_error = 1;
            idle(2);
            c_sess = 0;
            case_end;
            // The session is sampled at in_sop. Changed afterwards: the
            // frame of the first session still passes.
            case_begin(relaxed);
            frame_defaults(5); build_frame;
            add_item(fb[0], 1'b1, 1'b0, 1'b1, 0);
            c_sess = 1;
            for (j = 1; j < fb_len; j = j + 1)
                add_item(fb[j], 1'b0, j == fb_len - 1, 1'b1, 0);
            m_pulses = m_pulses + 1; m_seq = m_seq + 1;
            idle(2);
            c_sess = 0;
            case_end;
            // Sampled as the other session: stale, no error.
            case_begin(relaxed);
            frame_defaults(5); build_frame;
            c_sess = 1;
            add_item(fb[0], 1'b1, 1'b0, 1'b1, 0);
            c_sess = 0;
            for (j = 1; j < fb_len; j = j + 1)
                add_item(fb[j], 1'b0, j == fb_len - 1, 1'b1, 0);
            frames_stale = frames_stale + 1;
            case_end;
            // The session is sampled again by the in_sop that restarts a cut
            // frame.
            case_begin(relaxed);
            idle(2);
            c_sess = 1;
            frame_defaults(13); build_frame; bad_cut(33);
            c_sess = 0;
            good(6);
            idle(2);
            case_end;
            // Expected lane identifier of another lane, then the wildcard.
            // The expectation must be held through the check cycle.
            case_begin(relaxed);
            idle(2);
            c_lane = 1;
            frame_defaults(5); build_frame; add_frame(fb_len, 1);
            if (DYNAMIC != 0) pend_check_err = 1;
            else begin m_pulses = m_pulses + 1; m_seq = m_seq + 1; end
            idle(2);
            frame_defaults(5); f_lane = 8'h07; build_frame; add_frame(fb_len, 1);
            if (DYNAMIC == 0) pend_check_err = 1;
            else begin m_pulses = m_pulses + 1; m_seq = m_seq + 1; end
            idle(2);
            c_lane = 2;
            frame_defaults(5); f_lane = 8'h07; build_frame; add_frame(fb_len, 1);
            if (DYNAMIC == 0) pend_check_err = 1;
            else begin m_pulses = m_pulses + 1; m_seq = m_seq + 1; end
            idle(2);
            c_lane = 0;
            case_end;
        end
    endtask

    task test_sequence_end;
        begin
            // The last frame sequence of a session cannot be used.
            begin_phase(1, 32'hfffffffe);
            good(4);
            frame_defaults(4); build_frame; bad_checked(fb_len);
            idle(3);
            run_and_check;
            if (!g_frame_error) $fatal(1, "frame sequence ffffffff was accepted");
        end
    endtask

    // Reset while a frame is open: in the header, with bytes waiting in the
    // packer, and with uncommitted words in the ring.
    task test_reset_mid_frame(input integer cut);
        begin
            begin_phase(1, 3);
            good(6);
            frame_defaults(13); build_frame; add_frame(cut, 0);
            run_phase; wait_quiet;
            if (g_pulses != 1 || n_pulses != 1)
                $fatal(1, "reset case: the frame before the open one was not accepted");
            if (cut > 32 && ring.wr_spec_ptr === ring.wr_commit_ptr)
                $fatal(1, "reset case: no uncommitted word in the ring before the reset");
            if (cut > 28 && cut < 41 && (cut % 4) != 0 && packer.fill == 0)
                $fatal(1, "reset case: no byte waiting in the packer before the reset");
            begin_phase(1, 9);
            good(13); good(2); good(0);
            idle(3);
            run_and_check;
        end
    endtask

    task test_relaxed_live;
        begin
            // relaxed is read in the check cycle, not at the frame start.
            begin_phase(1, 7);
            c_relaxed = 0;
            good(5);
            frame_defaults(9); build_frame; fb[30] = fb[30] ^ 8'h08; bad_checked(fb_len);
            c_relaxed = 1; idle(2);
            good(5);
            idle(3);
            run_and_check;
            if (g_frame_error) $fatal(1, "relaxed in the check cycle did not hide the error");
            begin_phase(1, 7);
            c_relaxed = 1;
            good(5);
            frame_defaults(9); build_frame; fb[30] = fb[30] ^ 8'h08; bad_checked(fb_len);
            c_relaxed = 0; idle(2);
            c_relaxed = 1;
            good(5);
            idle(3);
            run_and_check;
            if (!g_frame_error) $fatal(1, "an error in a strict check cycle was hidden");
        end
    endtask

    // relaxed is read live for every verdict, not only the CRC one: the frame
    // is sent under one value and decided under the other, both ways.
    task test_relaxed_live_more;
        integer v;
        begin
            for (v = 0; v < 2; v = v + 1) begin
                // Wrong frame sequence: frame under !v, check cycle under v.
                begin_phase(1, 7);
                c_relaxed = (v == 0); good(5);
                frame_defaults(9); f_seq = m_seq + 2; build_frame; bad_checked(fb_len);
                c_relaxed = (v != 0); idle(2);
                c_relaxed = 1; good(5); idle(3);
                run_and_check;
                if (g_frame_error !== (v == 0)) $fatal(1, "wrong-sequence verdict did not read relaxed live (v=%0d)", v);
                // Cut frame: started under !v, restarting in_sop under v.
                begin_phase(1, 7);
                c_relaxed = (v == 0); good(5);
                frame_defaults(13); build_frame; bad_cut(33);
                c_relaxed = (v != 0); good(5);
                c_relaxed = 1; idle(3);
                run_and_check;
                if (g_frame_error !== (v == 0)) $fatal(1, "restart verdict did not read relaxed live (v=%0d)", v);
                // Over-length: frame under !v, the byte that leaves the frame and
                // the bytes outside a frame under v.
                begin_phase(1, 7);
                c_relaxed = (v == 0); good(5);
                frame_defaults(MAX_PAYLOAD); build_frame;
                for (j = 0; j < 3; j = j + 1) fb[fb_len + j] = rnd(256);
                add_frame(fb_len, 0);
                c_relaxed = (v != 0);
                for (j = 0; j < 3; j = j + 1) add_item(fb[fb_len + j], 1'b0, 1'b0, 1'b1, 0);
                if (v == 0) m_error = 1;
                frames_bad = frames_bad + 1;
                c_relaxed = 1; good(5); idle(3);
                run_and_check;
                if (g_frame_error !== (v == 0)) $fatal(1, "over-length verdict did not read relaxed live (v=%0d)", v);
            end
            $display("relaxed read live for the sequence, restart and over-length verdicts: ok");
        end
    endtask

    // ---------------------------------------------------------------
    // Cases without a reference: the ring refuses the commit.
    //   kind 0  ring exactly full, the next frame needs one more word
    //   kind 1  ring fills in the middle of a large frame
    //   kind 2  descriptor FIFO full
    //   kind 3  ring exactly full, then a frame of another session: it is
    //           stale, so it is dropped silently (session checked before the
    //           commit), and the reference sees it too
    // flip: in kind 1, the refused frame is sent under !relaxed and decided
    // under relaxed (relaxed is read in the check cycle).
    // ---------------------------------------------------------------
    integer nfit, stored;
    reg refuse_err;
    task test_refused(input integer which, input relaxed, input flip);
        begin
            refuse_err = (which == 3) ? 1'b0 : !relaxed;
            nfit = RING_WORDS / WORDS_PER_MAX;
            if (RING_WORDS % WORDS_PER_MAX != 0 || nfit < 2 || nfit >= DESC_DEPTH ||
                RING_WORDS < DESC_DEPTH + 2)
                $fatal(1, "RING_WORDS does not suit the refusal cases");
            begin_phase(1, 0);
            c_relaxed = relaxed;
            reader_enable = 1'b0; trace_on = 1'b0;
            overflow_expected = (which != 2);
            if (which == 0) begin
                for (i = 0; i < nfit; i = i + 1) good(MAX_PAYLOAD);
                c_skip = 1; good(1); c_skip = 0;
            end else if (which == 1) begin
                for (i = 0; i < nfit - 1; i = i + 1) good(MAX_PAYLOAD);
                good(5);
                if (flip) c_relaxed = !relaxed;
                c_skip = 1; good(MAX_PAYLOAD); c_skip = 0;
                c_relaxed = relaxed;
            end else if (which == 3) begin
                // Shown to the reference too: it drops a stale frame silently.
                for (i = 0; i < nfit; i = i + 1) good(MAX_PAYLOAD);
                frame_defaults(9); f_session = SESSION_B; build_frame;
                add_frame(fb_len, 1); frames_stale = frames_stale + 1;
            end else begin
                for (i = 0; i < DESC_DEPTH; i = i + 1) good(3);
                c_skip = 1; good(3); c_skip = 0;
            end
            stored = m_pulses;
            idle(4);
            run_phase; wait_drivers;
            if (n_pulses != stored || g_pulses != stored)
                $fatal(1, "refusal case %0d: %0d frames accepted, reference %0d, expected %0d",
                       which, n_pulses, g_pulses, stored);
            if (n_frame_error !== refuse_err)
                $fatal(1, "refusal case %0d: frame_error=%b with relaxed=%b flip=%b", which, n_frame_error, relaxed, flip);
            if (g_frame_error !== 1'b0)
                $fatal(1, "refusal case %0d: the reference reports an error", which);
            if (n_efs !== stored || n_ovr !== stored)
                $fatal(1, "refusal case %0d: the refused frame advanced the frame sequence", which);
            if (ring.wr_spec_ptr !== ring.wr_commit_ptr || ring_overflowed)
                $fatal(1, "refusal case %0d: the refused frame left words or the overflow flag", which);
            if (which == 0 && (ring.wr_commit_ptr - ring.rd_ptr) != RING_WORDS)
                $fatal(1, "refusal case 0: the ring was not exactly full");
            if (which != 2 && refused_seen == 0)
                $fatal(1, "refusal case %0d: the ring never overflowed", which);
            if (which == 2 && ring.desc_fifo.wr_ready)
                $fatal(1, "refusal case 2: the descriptor FIFO is not full");
            // Read everything back: only the accepted frames are there.
            reader_enable = 1'b1;
            wait_quiet;
            if (descriptors != stored)
                $fatal(1, "refusal case %0d: %0d descriptors for %0d accepted frames",
                       which, descriptors, stored);
            overflow_expected = 1'b0; refused_seen = 0;
            // The frame the peer may send next lands on the same addresses.
            begin_phase(0, 0);
            c_relaxed = relaxed;
            good(MAX_PAYLOAD); good(5);
            idle(3);
            run_phase; wait_quiet; check_sync(refuse_err); check_descriptors;
            trace_on = 1'b1;
        end
    endtask

    // ---------------------------------------------------------------
    // Random frames.
    // ---------------------------------------------------------------
    task random_frame;
        begin
            if (rnd(4) == 0) c_relaxed = rnd(2);
            frame_gap = (rnd(3) == 0) ? rnd(6) : 0;
            r = rnd(10);
            len = (r < 7) ? rnd(81) : (r < 9) ? 81 + rnd(520) : rnd(MAX_PAYLOAD + 1);
            if (len > MAX_PAYLOAD) len = MAX_PAYLOAD;
            kind = rnd(100);
            if (kind < 60) begin
                good(len);
            end else if (kind < 67) begin
                // Any single bit of the frame.
                frame_defaults(len); build_frame;
                n = rnd(fb_len); fb[n] = fb[n] ^ (8'h01 << rnd(8));
                bad_checked(fb_len);
            end else if (kind < 71) begin
                frame_defaults(len); build_frame;
                n = rnd(7); if (n >= 5) n = n + 1;
                f_patch_idx = n; f_patch_val = fb[n] ^ (8'h01 << rnd(8));
                build_frame;
                bad_checked(fb_len);
            end else if (kind < 74) begin
                frame_defaults(len); f_hcrc_xor = 16'h0001 << rnd(16); build_frame;
                bad_checked(fb_len);
            end else if (kind < 79) begin
                frame_defaults(len); f_session = rnd(2) ? SESSION_B : SESSION_C;
                // A stale frame is silent whatever its frame sequence.
                r = rnd(3);
                if (r == 1) f_seq = m_seq + 1 + rnd(3);
                else if (r == 2) f_seq = m_seq - 1 - rnd(3);
                build_frame;
                add_frame(fb_len, 1); frames_stale = frames_stale + 1;
            end else if (kind < 83) begin
                frame_defaults(len); f_seq = m_seq + 1 + rnd(3); build_frame;
                bad_checked(fb_len);
            end else if (kind < 88) begin
                frame_defaults(len); build_frame;
                n = 2 + rnd(fb_len - 2);
                bad_checked(n);
            end else if (kind < 93) begin
                frame_defaults(len); build_frame;
                bad_cut(1 + rnd(fb_len - 1));
                good(rnd(40));
            end else if (kind < 96) begin
                garbage(1 + rnd(3));
            end else begin
                frame_defaults(len);
                f_lenfield = len + 4 + 1 + rnd(3);
                if (rnd(2) && len >= 3) f_lenfield = len + 4 - 1 - rnd(3);
                build_frame;
                bad_checked(fb_len);
            end
            // Sometimes an idle time after the frame, which may change
            // relaxed for its check cycle.
            if (rnd(3) == 0) begin
                if (rnd(2)) c_relaxed = rnd(2);
                idle(1 + rnd(3));
            end
        end
    endtask

    wire packer16_done;
    tb_bonded_wire_rx_lane_store_packer16 #(.SEED(SEED)) packer16 (
        .clk(lane_clk),.done(packer16_done)
    );

    initial begin
        seed = SEED; mseed = SEED + 1000; rseed = SEED + 2000;
        lengths[0]=0; lengths[1]=1; lengths[2]=2; lengths[3]=3; lengths[4]=4;
        lengths[5]=5; lengths[6]=7; lengths[7]=8; lengths[8]=63; lengths[9]=64;
        lengths[10]=65; lengths[11]=255; lengths[12]=256; lengths[13]=1499;
        lengths[14]=1500; lengths[15]=4095; lengths[16]=4096;
        repeat (4) @(negedge lane_clk);

        test_vector;
        test_lengths(0);
        test_lengths(1);
        test_errors(1'b0);
        test_errors(1'b1);
        test_sequence_end;
        test_relaxed_live;
        test_reset_mid_frame(10);
        test_reset_mid_frame(30);
        test_reset_mid_frame(33);
        test_reset_mid_frame(36);
        test_reset_mid_frame(43);
        for (i = 0; i < 3; i = i + 1) begin
            test_refused(i, 1'b0, 1'b0);
            test_refused(i, 1'b1, 1'b0);
        end
        test_refused(1, 1'b0, 1'b1);
        test_refused(1, 1'b1, 1'b1);
        test_refused(3, 1'b0, 1'b0);
        test_refused(3, 1'b1, 1'b0);
        test_relaxed_live_more;
        $display("refusal with relaxed changed during the frame, stale frame on a full ring: ok");

        batch = 0;
        while (batch * 40 < FRAMES) begin
            begin_phase(1, (rnd(8) == 0) ? 32'hffffffff - rnd(60) : $random(seed));
            byte_gaps = rnd(2);
            g_ready_mode = rnd(2);
            reader_stall_mode = rnd(2);
            for (j = 0; j < 40; j = j + 1)
                // The frame sequence stops at ffffffff: nothing passes then.
                if (m_seq != 32'hffffffff) random_frame;
            idle(3);
            run_and_check;
            batch = batch + 1;
        end
        g_ready_mode = 0; reader_stall_mode = 0;

        wait (packer16_done);
        if (commits < 300 || aborts < 100 || frames_stale < 10 || packets_compared != commits)
            $fatal(1, "coverage too low: commits=%0d aborts=%0d stale=%0d packets compared=%0d",
                   commits, aborts, frames_stale, packets_compared);
        $display("frames: %0d good, %0d rejected, %0d stale, in %0d scripts; %0d commits, %0d aborts",
                 frames_good, frames_bad, frames_stale, phases, commits, aborts);
        $display("compared: %0d payload bytes in %0d packets, %0d decoder states",
                 bytes_compared, packets_compared, states_compared);
        $display("last ring write to commit: at least %0d lane cycles", min_gap);
        $display("PASS: lane store decoder equals bonded_wire_rx_lane on verdicts and payload (DYNAMIC=%0d MAX_PAYLOAD=%0d RING_WORDS=%0d)",
                 DYNAMIC, MAX_PAYLOAD, RING_WORDS);
        $finish;
    end
endmodule
