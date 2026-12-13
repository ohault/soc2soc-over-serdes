// SPDX-License-Identifier: BSD-2-Clause
// Self-checking bench of bonded_packet_rx_merge with bonded_word_to_byte_out
// behind it and the real bonded_credit_manager on the accept and consume
// events. Each lane's ring read side and descriptor FIFO are behavioural
// models of bonded_packet_ring (tb_bonded_packet_rx_merge_lane below).
//
// Checked on every cycle, in every test:
// - 32-bit port: packets in sequence order, sop, eop, exact keep, byte count,
//   every kept byte, beat stable while stalled, no idle cycle inside a packet;
// - 8-bit port: the same, byte for byte;
// - an accept pulse in the cycle after each queued descriptor and in no other
//   cycle, with its length; never two descriptors taken in one cycle; a
//   visible descriptor waits at most one cycle; none taken after packet_error;
// - a ring word is read only when a descriptor taken earlier covers it;
// - no packet starts once packet_error is set.
//
// Parameters (-P tb_bonded_packet_rx_merge.NAME=value):
//   GAP_TIMEOUT  RX_GAP_TIMEOUT_CYCLES of the merge; 0 runs the test of the
//                disabled gap timer instead of the timer tests.
//   POISON       1: ring rd_data is X except in the cycle after rd_en (the
//                ring holds it; the merge must not depend on that).
//   NPKT         Packets of each random phase.
//   SEED         Random seed.
//   FAULT        Negative controls of the bench: each value must end in
//                $fatal. 1: one ring word differs from what was sent.
//                2: ring read data one cycle late. 3: a descriptor announces
//                one byte more than was sent. 4: a duplicate of a delivered
//                sequence is expected to raise no error. 5: the sender of the
//                random traffic ignores the packet and byte grant.
module tb_bonded_packet_rx_merge #(
    parameter integer GAP_TIMEOUT = 200,
    parameter integer POISON = 0,
    parameter integer NPKT = 150,
    parameter integer SEED = 1,
    parameter integer FAULT = 0
);
    localparam integer MAXB = 4096;
    localparam integer CREDIT = 8;
    localparam integer QDEPTH = 16;

    localparam [7:0] C_LANE_ORDER = 8'h01, C_LENGTH = 8'h02, C_QUEUE_FULL = 8'h04,
        C_STALE = 8'h08, C_WINDOW = 8'h10, C_GAP = 8'h20, C_GAP_TIMEOUT = 8'h40,
        C_WRAP = 8'h80;

    reg clk = 0; always #5 clk = ~clk;
    reg rst = 1;
    integer cycle = 0;
    always @(posedge clk) cycle <= cycle + 1;

    // ------------------------------------------------------------------
    // Lane models, device under test, serializer, credit accounting.
    // ------------------------------------------------------------------
    wire [1:0] desc_valid, desc_ready, ring_rd_en;
    wire [44:0] desc_data0, desc_data1;
    wire [31:0] ring_rd_data0, ring_rd_data1;

    tb_bonded_packet_rx_merge_lane #(.POISON(POISON), .LATE(FAULT == 2)) lane0 (
        .clk(clk), .rst(rst),
        .desc_valid(desc_valid[0]), .desc_ready(desc_ready[0]), .desc_data(desc_data0),
        .rd_en(ring_rd_en[0]), .rd_data(ring_rd_data0)
    );
    tb_bonded_packet_rx_merge_lane #(.POISON(POISON), .LATE(FAULT == 2)) lane1 (
        .clk(clk), .rst(rst),
        .desc_valid(desc_valid[1]), .desc_ready(desc_ready[1]), .desc_data(desc_data1),
        .rd_en(ring_rd_en[1]), .rd_data(ring_rd_data1)
    );

    wire w_valid, w_ready, w_sop, w_eop;
    wire [31:0] w_data, w_sequence, expected_packet_sequence;
    wire [3:0] w_keep;
    wire [12:0] w_bytes;
    wire packet_error, packet_accept_valid;
    wire [15:0] packet_accept_bytes;
    wire [7:0] packet_error_cause;

    bonded_packet_rx_merge #(
        .MAX_PACKET_BYTES(MAXB), .RX_CREDIT_PACKETS(CREDIT),
        .RX_DESC_QUEUE_DEPTH(QDEPTH), .RX_GAP_TIMEOUT_CYCLES(GAP_TIMEOUT)
    ) dut (
        .clk(clk), .rst(rst),
        .lane0_desc_valid(desc_valid[0]), .lane0_desc_ready(desc_ready[0]),
        .lane0_desc_data(desc_data0),
        .lane0_ring_rd_en(ring_rd_en[0]), .lane0_ring_rd_data(ring_rd_data0),
        .lane1_desc_valid(desc_valid[1]), .lane1_desc_ready(desc_ready[1]),
        .lane1_desc_data(desc_data1),
        .lane1_ring_rd_en(ring_rd_en[1]), .lane1_ring_rd_data(ring_rd_data1),
        .out_valid(w_valid), .out_ready(w_ready), .out_data(w_data), .out_keep(w_keep),
        .out_sop(w_sop), .out_eop(w_eop),
        .out_packet_sequence(w_sequence), .out_packet_bytes(w_bytes),
        .expected_packet_sequence(expected_packet_sequence),
        .packet_error(packet_error),
        .packet_accept_valid(packet_accept_valid),
        .packet_accept_bytes(packet_accept_bytes),
        .packet_error_cause(packet_error_cause)
    );

    // bypass = 1 takes the 32-bit beats directly, so that the merge sees any
    // ready pattern; otherwise the serializer takes them.
    reg bypass = 0;
    wire ready_tb;
    wire s_in_ready;
    wire b_valid, b_sop, b_eop;
    wire [7:0] b_data;
    wire [31:0] b_sequence;
    wire [12:0] b_bytes;
    assign w_ready = bypass ? ready_tb : s_in_ready;
    wire b_ready = ready_tb;

    bonded_word_to_byte_out ser (
        .clk(clk), .rst(rst),
        .in_valid(w_valid && !bypass), .in_ready(s_in_ready),
        .in_data(w_data), .in_keep(w_keep), .in_sop(w_sop), .in_eop(w_eop),
        .in_packet_sequence(w_sequence), .in_packet_bytes(w_bytes),
        .out_valid(b_valid), .out_ready(b_ready), .out_data(b_data),
        .out_sop(b_sop), .out_eop(b_eop),
        .out_packet_sequence(b_sequence), .out_packet_bytes(b_bytes)
    );

    wire w_fire = w_valid && w_ready;
    wire b_fire = b_valid && b_ready;
    // As bonded_two_lane_rx wires it: consumed at the last byte of the final port.
    wire consume_valid = bypass ? (w_fire && w_eop) : (b_fire && b_eop);
    wire [15:0] consume_bytes = bypass ? {3'b000, w_bytes} : {3'b000, b_bytes};
    wire [63:0] local_byte_limit, rx_accepted_bytes, rx_consumed_bytes;
    wire [31:0] local_packet_limit, rx_accepted_packets, rx_consumed_packets;
    wire credit_error;

    bonded_credit_manager #(
        .INITIAL_RX_BYTES(CREDIT * MAXB), .INITIAL_RX_PACKETS(CREDIT)
    ) credit (
        .clk(clk), .rst(rst),
        .tx_reserve_valid(1'b0), .tx_reserve_bytes(16'd0), .tx_reserve_ready(),
        .remote_byte_limit(64'hffff_ffff_ffff_ffff), .remote_packet_limit(32'hffff_ffff),
        .tx_reserved_bytes(), .tx_reserved_packets(),
        .rx_accept_valid(packet_accept_valid), .rx_accept_bytes(packet_accept_bytes),
        .rx_accept_ready(),
        .rx_consume_valid(consume_valid), .rx_consume_bytes(consume_bytes),
        .rx_accepted_bytes(rx_accepted_bytes), .rx_accepted_packets(rx_accepted_packets),
        .rx_consumed_bytes(rx_consumed_bytes), .rx_consumed_packets(rx_consumed_packets),
        .local_byte_limit(local_byte_limit), .local_packet_limit(local_packet_limit),
        .credit_error(credit_error)
    );

    // ------------------------------------------------------------------
    // Ready generator.
    // ------------------------------------------------------------------
    integer ready_mode = 0;       // 0: always, 1: ready_pct %, 2: never, 3: bursts.
    integer ready_pct = 50;
    integer ready_seed;
    reg ready_rand = 0;
    integer burst_left = 0;
    always @(negedge clk) begin
        if (ready_mode == 3) begin
            if (burst_left == 0) begin
                ready_rand = !ready_rand;
                burst_left = 1 + ({$random(ready_seed)} % (ready_rand ? 40 : 70));
            end
            burst_left = burst_left - 1;
        end else begin
            ready_rand = ({$random(ready_seed)} % 100) < ready_pct;
        end
    end
    assign ready_tb = (ready_mode == 0) ? 1'b1 : (ready_mode == 2) ? 1'b0 : ready_rand;

    // ------------------------------------------------------------------
    // Reference: what was sent, by sequence number.
    // ------------------------------------------------------------------
    reg [12:0] exp_length [0:4095];
    reg exp_sent [0:4095];
    integer seed;
    integer tx_packets;           // Sender-side reservations of the session.
    integer tx_bytes;
    reg [31:0] max_sent;          // Highest sequence made visible so far.
    reg any_sent;
    reg in_random = 0;
    // Random-traffic packets that became visible after a later sequence, and
    // cycles the merge then spent waiting with only the later one queued.
    integer cov_overtaken, cov_wait_random;
    integer i;

    function [7:0] pkt_byte(input [31:0] seq, input integer index);
        reg [31:0] h;
        begin
            h = (seq + 32'd1) * 32'h9E3779B1 + index * 32'h85EBCA6B;
            pkt_byte = h[31:24] ^ h[15:8] ^ index[7:0];
        end
    endfunction

    function integer rnd(input integer n);
        rnd = {$random(seed)} % n;
    endfunction

    // Writes the words of a packet into the lane's ring, then makes its
    // descriptor visible; no time passes. refused = 1 marks a descriptor the
    // merge must not queue. words < 0 means ceil(length/4).
    task send_raw(input integer lane, input [31:0] seq, input integer length,
                  input integer words, input integer refused);
        integer w, b, n;
        reg [31:0] word;
        begin
            n = (words < 0) ? (length + 3) / 4 : words;
            for (w = 0; w < n; w = w + 1) begin
                for (b = 0; b < 4; b = b + 1)
                    word[b*8 +: 8] = (w*4 + b < length) ? pkt_byte(seq, w*4 + b) : 8'h00;
                if (FAULT == 1 && seq == 32'd5 && w == n - 1)
                    word[0] = !word[0];
                if (lane != 0) lane1.write_word(word);
                else lane0.write_word(word);
            end
            if (lane != 0) lane1.push_desc({seq, length[12:0]}, n, refused);
            else lane0.push_desc({seq, length[12:0]}, n, refused);
        end
    endtask

    task send_packet(input integer lane, input [31:0] seq, input integer length);
        begin
            exp_length[seq[11:0]] = length[12:0];
            exp_sent[seq[11:0]] = 1'b1;
            if (any_sent && seq < max_sent) begin
                if (in_random) cov_overtaken = cov_overtaken + 1;
            end else max_sent = seq;
            any_sent = 1'b1;
            tx_packets = tx_packets + 1;
            tx_bytes = tx_bytes + length;
            if (FAULT == 3 && seq == 32'd5 && length < MAXB)
                send_raw(lane, seq, length + 1, (length + 3) / 4, 0);
            else
                send_raw(lane, seq, length, -1, 0);
        end
    endtask

    // ------------------------------------------------------------------
    // Monitors.
    // ------------------------------------------------------------------
    reg [31:0] base_sequence = 0; // First sequence of the session under test.
    reg [31:0] mon32_sequence, mon8_sequence;
    integer mon32_index, mon8_index;
    integer delivered32, delivered8;
    integer bytes8;
    integer accept_count, last_accept_cycle;
    reg [1:0] waited;
    reg p_w_valid, p_w_fire, p_w_sop, p_w_eop;
    reg [31:0] p_w_data, p_w_sequence;
    reg [3:0] p_w_keep;
    reg [12:0] p_w_bytes;
    reg p_b_valid, p_b_fire, p_b_sop, p_b_eop;
    reg [7:0] p_b_data;
    reg [31:0] p_b_sequence;
    reg [12:0] p_b_bytes;
    reg p_packet_error;
    integer dead_run;             // Cycles without a beat since the last EOP beat.
    reg dead_counting;
    integer max_dead;
    reg check_dead = 0;           // Every packet is queued before its turn.
    reg expect_credit_error = 0;
    // Coverage of the situations the tests are meant to reach.
    integer cov_skid_full, cov_bypass, cov_wait, cov_both_visible, cov_consecutive_accept;
    integer cov_queue_max, cov_stall32, cov_stall8;
    integer q0_used, q1_used;

    integer m_left, m_b;
    reg [12:0] m_length;
    reg m_eop;
    reg [3:0] m_keep;

    always @(posedge clk) begin
        if (rst) begin
            mon32_sequence = base_sequence; mon8_sequence = base_sequence;
            mon32_index = 0; mon8_index = 0;
            delivered32 = 0; delivered8 = 0; bytes8 = 0;
            accept_count = 0; last_accept_cycle = -10;
            waited = 2'b00;
            p_w_valid = 0; p_w_fire = 0; p_w_sop = 0; p_w_eop = 0;
            p_b_valid = 0; p_b_fire = 0; p_b_sop = 0; p_b_eop = 0;
            p_packet_error = 0;
            dead_counting = 0; dead_run = 0;
        end else begin
            // ---- 32-bit port ----
            if (p_w_valid && !p_w_fire) begin
                if (!w_valid || w_data !== p_w_data || w_keep !== p_w_keep ||
                    w_sop !== p_w_sop || w_eop !== p_w_eop ||
                    w_sequence !== p_w_sequence || w_bytes !== p_w_bytes)
                    $fatal(1, "32-bit beat changed while stalled (cycle %0d)", cycle);
                cov_stall32 = cov_stall32 + 1;
            end
            if (p_w_fire && !p_w_eop && !w_valid)
                $fatal(1, "idle cycle inside a packet at the 32-bit port (cycle %0d)", cycle);
            if (w_valid && w_sop && !(p_w_valid && p_w_sop && !p_w_fire) && p_packet_error)
                $fatal(1, "a packet started after packet_error (cycle %0d)", cycle);
            if (w_valid && dead_counting) begin
                if (dead_run > max_dead) max_dead = dead_run;
                if (check_dead && dead_run > 2)
                    $fatal(1, "%0d cycles without a beat between two queued packets", dead_run);
                dead_counting = 0;
            end else if (dead_counting) dead_run = dead_run + 1;
            if (w_fire) begin
                if (!exp_sent[mon32_sequence[11:0]])
                    $fatal(1, "32-bit port delivers sequence %0d, which was not sent", mon32_sequence);
                m_length = exp_length[mon32_sequence[11:0]];
                m_left = m_length - mon32_index;
                m_eop = (m_left <= 4);
                m_keep = m_eop ? ((4'd1 << m_left) - 4'd1) : 4'b1111;
                if (w_sequence !== mon32_sequence)
                    $fatal(1, "32-bit port: sequence %0d, expected %0d", w_sequence, mon32_sequence);
                if (w_bytes !== m_length)
                    $fatal(1, "32-bit port: packet %0d announces %0d bytes, sent %0d",
                           mon32_sequence, w_bytes, m_length);
                if (w_sop !== (mon32_index == 0))
                    $fatal(1, "32-bit port: sop %b at byte %0d of packet %0d",
                           w_sop, mon32_index, mon32_sequence);
                if (w_eop !== m_eop)
                    $fatal(1, "32-bit port: eop %b at byte %0d of %0d, packet %0d",
                           w_eop, mon32_index, m_length, mon32_sequence);
                if (w_keep !== m_keep)
                    $fatal(1, "32-bit port: keep %b, expected %b (packet %0d, %0d bytes)",
                           w_keep, m_keep, mon32_sequence, m_length);
                for (m_b = 0; m_b < 4; m_b = m_b + 1)
                    if (m_keep[m_b] &&
                        w_data[m_b*8 +: 8] !== pkt_byte(mon32_sequence, mon32_index + m_b))
                        $fatal(1, "32-bit port: packet %0d byte %0d is %02x, expected %02x",
                               mon32_sequence, mon32_index + m_b, w_data[m_b*8 +: 8],
                               pkt_byte(mon32_sequence, mon32_index + m_b));
                if (dut.skid_count == 0) cov_bypass = cov_bypass + 1;
                if (m_eop) begin
                    mon32_sequence = mon32_sequence + 1;
                    mon32_index = 0;
                    delivered32 = delivered32 + 1;
                    dead_counting = 1; dead_run = 0;
                end else mon32_index = mon32_index + 4;
            end
            p_w_valid = w_valid; p_w_fire = w_fire; p_w_sop = w_sop; p_w_eop = w_eop;
            p_w_data = w_data; p_w_keep = w_keep;
            p_w_sequence = w_sequence; p_w_bytes = w_bytes;

            // ---- 8-bit port ----
            if (p_b_valid && !p_b_fire) begin
                if (!b_valid || b_data !== p_b_data || b_sop !== p_b_sop ||
                    b_eop !== p_b_eop || b_sequence !== p_b_sequence ||
                    b_bytes !== p_b_bytes)
                    $fatal(1, "byte changed while stalled (cycle %0d)", cycle);
                cov_stall8 = cov_stall8 + 1;
            end
            if (p_b_fire && !p_b_eop && !b_valid)
                $fatal(1, "idle cycle inside a packet at the 8-bit port (cycle %0d)", cycle);
            if (b_valid && bypass)
                $fatal(1, "serializer output without input");
            if (b_fire) begin
                if (!exp_sent[mon8_sequence[11:0]])
                    $fatal(1, "8-bit port delivers sequence %0d, which was not sent", mon8_sequence);
                m_length = exp_length[mon8_sequence[11:0]];
                if (b_sequence !== mon8_sequence)
                    $fatal(1, "8-bit port: sequence %0d, expected %0d", b_sequence, mon8_sequence);
                if (b_bytes !== m_length)
                    $fatal(1, "8-bit port: packet %0d announces %0d bytes, sent %0d",
                           mon8_sequence, b_bytes, m_length);
                if (b_data !== pkt_byte(mon8_sequence, mon8_index))
                    $fatal(1, "8-bit port: packet %0d byte %0d is %02x, expected %02x",
                           mon8_sequence, mon8_index, b_data, pkt_byte(mon8_sequence, mon8_index));
                if (b_sop !== (mon8_index == 0))
                    $fatal(1, "8-bit port: sop %b at byte %0d of packet %0d",
                           b_sop, mon8_index, mon8_sequence);
                if (b_eop !== (mon8_index == m_length - 1))
                    $fatal(1, "8-bit port: eop %b at byte %0d of %0d, packet %0d",
                           b_eop, mon8_index, m_length, mon8_sequence);
                bytes8 = bytes8 + 1;
                if (mon8_index == m_length - 1) begin
                    mon8_sequence = mon8_sequence + 1;
                    mon8_index = 0;
                    delivered8 = delivered8 + 1;
                end else mon8_index = mon8_index + 1;
            end
            p_b_valid = b_valid; p_b_fire = b_fire; p_b_sop = b_sop; p_b_eop = b_eop;
            p_b_data = b_data; p_b_sequence = b_sequence; p_b_bytes = b_bytes;

            // ---- drain and accept ----
            if (lane0.took_good && lane1.took_good)
                $fatal(1, "two descriptors queued in one cycle");
            if (desc_valid[0] && desc_ready[0] && desc_valid[1] && desc_ready[1])
                $fatal(1, "two descriptors taken in one cycle");
            if (packet_accept_valid !== (lane0.took_good || lane1.took_good))
                $fatal(1, "accept pulse %b does not follow a queued descriptor (cycle %0d)",
                       packet_accept_valid, cycle);
            if (packet_accept_valid) begin
                if (packet_accept_bytes !==
                    {3'b000, lane0.took_good ? lane0.took_length : lane1.took_length})
                    $fatal(1, "accept of %0d bytes for another length", packet_accept_bytes);
                if (last_accept_cycle == cycle - 1)
                    cov_consecutive_accept = cov_consecutive_accept + 1;
                last_accept_cycle = cycle;
                accept_count = accept_count + 1;
            end
            if ((lane0.took_refused || lane1.took_refused) && !packet_error)
                $fatal(1, "a refused descriptor did not raise packet_error");
            if (packet_error && desc_ready != 2'b00)
                $fatal(1, "descriptor taken after packet_error");
            for (m_b = 0; m_b < 2; m_b = m_b + 1) begin
                if (desc_valid[m_b] && !desc_ready[m_b]) begin
                    if (waited[m_b] && !packet_error)
                        $fatal(1, "lane %0d descriptor waited more than one cycle", m_b);
                    waited[m_b] = 1'b1;
                end else waited[m_b] = 1'b0;
            end
            if (credit_error && !expect_credit_error)
                $fatal(1, "credit_error (cycle %0d)", cycle);
            p_packet_error = packet_error;

            // ---- coverage ----
            if (dut.skid_count > 2)
                $fatal(1, "skid overflow");
            if (dut.skid_count == 2) cov_skid_full = cov_skid_full + 1;
            if (dut.state == 2'd0 && dut.gap_one && !packet_error) begin
                cov_wait = cov_wait + 1;
                if (in_random) cov_wait_random = cov_wait_random + 1;
            end
            if (desc_valid == 2'b11) cov_both_visible = cov_both_visible + 1;
            q0_used = dut.lane0_queue.wr_ptr - dut.lane0_queue.rd_ptr;
            q1_used = dut.lane1_queue.wr_ptr - dut.lane1_queue.rd_ptr;
            if (q0_used < 0) q0_used = q0_used + 2*QDEPTH;
            if (q1_used < 0) q1_used = q1_used + 2*QDEPTH;
            if (q0_used > cov_queue_max) cov_queue_max = q0_used;
            if (q1_used > cov_queue_max) cov_queue_max = q1_used;
        end
    end

    // ------------------------------------------------------------------
    // Test helpers. Stimulus changes on the falling clock edge.
    // ------------------------------------------------------------------
    task start_session(input integer use_bypass, input [31:0] first_sequence);
        begin
            @(negedge clk);
            rst = 1;
            bypass = (use_bypass != 0);
            base_sequence = first_sequence;
            ready_mode = 0;
            check_dead = 0;
            expect_credit_error = 0;
            tx_packets = 0; tx_bytes = 0;
            any_sent = 1'b0; max_sent = 32'd0; in_random = 1'b0;
            lane0.clear; lane1.clear;
            for (i = 0; i < 4096; i = i + 1) exp_sent[i] = 1'b0;
            repeat (3) @(negedge clk);
            // Session sequences start at 0 in the design; a session that
            // starts elsewhere exists only to reach the end of the counter.
            if (first_sequence != 32'd0) dut.expected_packet_sequence = first_sequence;
            rst = 0;
        end
    endtask

    task wait_cycles(input integer n);
        begin repeat (n) @(negedge clk); end
    endtask

    task wait_delivered(input integer packets, input integer timeout);
        integer t;
        begin
            t = 0;
            while ((bypass ? delivered32 : delivered8) < packets) begin
                @(negedge clk);
                t = t + 1;
                if (t > timeout)
                    $fatal(1, "timeout: %0d of %0d packets delivered", bypass ? delivered32 : delivered8, packets);
            end
        end
    endtask

    // End of a test without error: everything sent was accepted, delivered
    // once and consumed, and each ring was read up to its last word.
    task check_clean(input integer packets);
        begin
            wait_cycles(4);
            if (packet_error) $fatal(1, "unexpected packet_error, cause %b", packet_error_cause);
            if (credit_error) $fatal(1, "unexpected credit_error");
            if (delivered32 != packets || (!bypass && delivered8 != packets))
                $fatal(1, "delivered %0d/%0d packets, expected %0d", delivered32, delivered8, packets);
            if (expected_packet_sequence !== base_sequence + packets)
                $fatal(1, "expected_packet_sequence is %0d", expected_packet_sequence);
            if (accept_count != packets || rx_accepted_packets != packets ||
                rx_consumed_packets != packets || rx_accepted_bytes != tx_bytes ||
                rx_consumed_bytes != tx_bytes)
                $fatal(1, "credit counters: accepted %0d (%0d B), consumed %0d (%0d B), sent %0d (%0d B)",
                       rx_accepted_packets, rx_accepted_bytes, rx_consumed_packets,
                       rx_consumed_bytes, packets, tx_bytes);
            if (!bypass && bytes8 != tx_bytes)
                $fatal(1, "%0d bytes at the 8-bit port, sent %0d", bytes8, tx_bytes);
            if (lane0.rd_ptr != lane0.wr_ptr || lane1.rd_ptr != lane1.wr_ptr)
                $fatal(1, "ring words left unread: %0d/%0d and %0d/%0d",
                       lane0.rd_ptr, lane0.wr_ptr, lane1.rd_ptr, lane1.wr_ptr);
            if (w_valid || b_valid) $fatal(1, "output valid with nothing left to deliver");
        end
    endtask

    // packet_error must rise within `limit` cycles with exactly this cause,
    // and from then on nothing more may be delivered or taken, even a valid
    // descriptor of the expected sequence.
    task expect_error(input [7:0] cause, input integer limit, input integer packets);
        integer t, d32, d8, r0, r1;
        begin
            t = 0;
            while (!packet_error) begin
                @(negedge clk);
                t = t + 1;
                if (t > limit) $fatal(1, "packet_error not raised (expected cause %b)", cause);
            end
            // A packet already started is completed: wait until both ports
            // have been idle for longer than the pause between two packets.
            ready_mode = 0;
            t = 0; d32 = 0;
            while (d32 < 16) begin
                @(negedge clk);
                d32 = (w_valid || b_valid) ? 0 : d32 + 1;
                t = t + 1;
                if (t > MAXB + 200) $fatal(1, "output still busy after packet_error");
            end
            if (packet_error_cause !== cause)
                $fatal(1, "packet_error cause %b, expected %b", packet_error_cause, cause);
            if (delivered32 != packets || (!bypass && delivered8 != packets))
                $fatal(1, "delivered %0d/%0d packets before the error, expected %0d",
                       delivered32, delivered8, packets);
            d32 = delivered32; d8 = delivered8; r0 = lane0.rd_ptr; r1 = lane1.rd_ptr;
            send_raw(0, expected_packet_sequence, 8, -1, 0);
            send_raw(1, expected_packet_sequence + 1, 8, -1, 0);
            wait_cycles(GAP_TIMEOUT + 300);
            if (!packet_error || packet_error_cause !== cause)
                $fatal(1, "packet_error is not sticky: %b cause %b", packet_error, packet_error_cause);
            if (delivered32 != d32 || delivered8 != d8 || w_valid || b_valid ||
                lane0.rd_ptr != r0 || lane1.rd_ptr != r1)
                $fatal(1, "delivery continued after packet_error");
            if (!desc_valid[0] || !desc_valid[1])
                $fatal(1, "descriptor taken after packet_error");
        end
    endtask

    // Sends `length` bytes as the next sequence on `lane` once the grant of
    // the credit manager allows it, as a sender with fresh CREDIT would.
    integer next_sequence;
    task send_next(input integer lane, input integer length);
        integer t;
        begin
            t = 0;
            while (!(tx_packets < local_packet_limit && tx_bytes + length <= local_byte_limit)) begin
                @(negedge clk);
                t = t + 1;
                if (t > 200000) $fatal(1, "timeout waiting for credit");
            end
            send_packet(lane, next_sequence, length);
            next_sequence = next_sequence + 1;
        end
    endtask

    // ------------------------------------------------------------------
    // Random traffic: packets are reserved in sequence order under the
    // credit grant, then travel on a lane with its own delay, so the two
    // lanes deliver out of order while each lane keeps its order.
    // ------------------------------------------------------------------
    integer tr_sequence [0:127];
    integer tr_length [0:127];
    integer tr_time [0:127];
    integer tr_wr [0:1];
    integer tr_rd [0:1];
    integer tr_last [0:1];

    function integer pick_length(input integer mode);
        integer r;
        begin
            r = rnd(100);
            if (mode == 1) pick_length = 1 + rnd(9);
            else if (mode == 2) pick_length = MAXB - rnd(8);
            else if (r < 50) pick_length = 1 + rnd(16);
            else if (r < 80) pick_length = 17 + rnd(284);
            else if (r < 95) pick_length = 301 + rnd(1200);
            else pick_length = MAXB - rnd(7);
        end
    endfunction

    task run_random(input integer packets, input integer use_bypass, input integer rmode,
                    input integer rpct, input integer lane_policy, input integer length_mode,
                    input integer max_delay);
        integer launched, length, lane, run_left, t, when, l, slot, grant;
        begin
            start_session(use_bypass, 0);
            ready_mode = rmode; ready_pct = rpct;
            in_random = 1'b1;
            for (l = 0; l < 2; l = l + 1) begin
                tr_wr[l] = 0; tr_rd[l] = 0; tr_last[l] = 0;
            end
            launched = 0; lane = 0; run_left = 0; t = 0;
            length = pick_length(length_mode);
            while ((use_bypass != 0 ? delivered32 : delivered8) < packets) begin
                @(negedge clk);
                grant = (tx_packets < local_packet_limit) &&
                        (tx_bytes + length <= local_byte_limit);
                if (FAULT == 5) grant = 1;
                if (launched < packets && grant && tr_wr[0] - tr_rd[0] < 60 &&
                    tr_wr[1] - tr_rd[1] < 60) begin
                    case (lane_policy)
                        0: lane = launched % 2;
                        1: lane = rnd(2);
                        default: begin
                            if (run_left == 0) begin
                                lane = 1 - lane;
                                run_left = 1 + rnd(12);
                            end
                            run_left = run_left - 1;
                        end
                    endcase
                    when = cycle + rnd(max_delay + 1);
                    if (when <= tr_last[lane]) when = tr_last[lane] + 1 + rnd(2);
                    tr_last[lane] = when;
                    slot = lane*64 + (tr_wr[lane] % 64);
                    tr_sequence[slot] = launched; tr_length[slot] = length; tr_time[slot] = when;
                    tr_wr[lane] = tr_wr[lane] + 1;
                    // The reservation is counted here; send_packet counts
                    // again at arrival, so undo that one there.
                    tx_packets = tx_packets + 1; tx_bytes = tx_bytes + length;
                    launched = launched + 1;
                    length = pick_length(length_mode);
                end
                for (l = 0; l < 2; l = l + 1) begin
                    slot = l*64 + (tr_rd[l] % 64);
                    if (tr_wr[l] != tr_rd[l] && tr_time[slot] <= cycle) begin
                        tx_packets = tx_packets - 1; tx_bytes = tx_bytes - tr_length[slot];
                        send_packet(l, tr_sequence[slot], tr_length[slot]);
                        tr_rd[l] = tr_rd[l] + 1;
                    end
                end
                t = t + 1;
                if (t > packets * 60000) $fatal(1, "random phase timeout at %0d packets", delivered32);
            end
            check_clean(packets);
        end
    endtask

    // ------------------------------------------------------------------
    // Directed tests.
    // ------------------------------------------------------------------
    integer k, n, c0, c1, total;

    // The cross-lane reorder case of tb_bonded_packet_rx: packet 1 arrives
    // first, on lane 1; it must not escape before packet 0; the first byte of
    // packet 0 must be stable under backpressure.
    task test_reorder;
        begin
            start_session(0, 0);
            send_packet(1, 1, 2);
            wait_cycles(30);
            if (w_valid || b_valid || lane1.rd_ptr != 0)
                $fatal(1, "later packet escaped before sequence 0");
            if (packet_error) $fatal(1, "waiting for sequence 0 raised packet_error");
            ready_mode = 2;
            send_packet(0, 0, 2);
            k = 0;
            while (!b_valid && k < 20) begin @(negedge clk); k = k + 1; end
            if (!b_valid || !b_sop || b_data !== pkt_byte(0, 0) || b_sequence !== 32'd0)
                $fatal(1, "expected packet did not become visible under backpressure");
            repeat (4) begin
                @(negedge clk);
                if (!b_valid || !b_sop || b_data !== pkt_byte(0, 0))
                    $fatal(1, "output changed while the application was stalled");
            end
            ready_mode = 0;
            wait_delivered(2, 100);
            check_clean(2);
            $display("ok: reorder across lanes, backpressure on the first byte");
        end
    endtask

    // Descriptors visible on both lanes in the same cycle: accept pulses on
    // two consecutive cycles, the lane with the turn first, no credit_error.
    task test_same_cycle;
        begin
            start_session(0, 0);
            // First pair: lane 0 has the turn after reset.
            send_packet(0, 0, 5);
            send_packet(1, 1, 7);
            @(negedge clk);
            if (!(lane0.took_good && !lane1.took_good && desc_ready === 2'b10))
                $fatal(1, "lane 0 was not drained first, lane 1 next");
            if (!(packet_accept_valid && packet_accept_bytes == 16'd5))
                $fatal(1, "first accept pulse missing");
            c0 = cycle;
            @(negedge clk);
            if (!(packet_accept_valid && packet_accept_bytes == 16'd7 && lane1.took_good) ||
                cycle != c0 + 1)
                $fatal(1, "second accept pulse not in the next cycle");
            @(negedge clk);
            if (packet_accept_valid) $fatal(1, "third accept pulse");
            wait_delivered(2, 100);
            // A single descriptor on lane 0 gives the turn to lane 1.
            send_packet(0, 2, 3);
            wait_delivered(3, 100);
            send_packet(0, 4, 9);
            send_packet(1, 3, 6);
            @(negedge clk);
            if (!(lane1.took_good && !lane0.took_good && desc_ready === 2'b01))
                $fatal(1, "lane 1 did not get its turn");
            if (!(packet_accept_valid && packet_accept_bytes == 16'd6))
                $fatal(1, "accept of lane 1 missing");
            @(negedge clk);
            if (!(packet_accept_valid && packet_accept_bytes == 16'd9 && lane0.took_good))
                $fatal(1, "accept of lane 0 not in the next cycle");
            wait_delivered(5, 100);
            check_clean(5);
            if (cov_consecutive_accept < 2) $fatal(1, "consecutive accepts not observed");
            $display("ok: descriptors on both lanes in one cycle, accepts on consecutive cycles");
        end
    endtask

    // Every length class, through the serializer and directly.
    task test_lengths(input integer use_bypass, input integer rmode);
        begin
            start_session(use_bypass, 0);
            ready_mode = rmode; ready_pct = 60;
            next_sequence = 0;
            for (k = 1; k <= 21; k = k + 1) send_next(k % 2, k);
            send_next(0, 63); send_next(0, 64); send_next(1, 65);
            send_next(1, 255); send_next(0, 256); send_next(1, 257);
            send_next(0, 1499); send_next(0, 1500);
            send_next(1, 4093); send_next(0, 4094); send_next(1, 4095); send_next(0, 4096);
            send_next(1, 1); send_next(1, 4096); send_next(1, 1);
            wait_delivered(next_sequence, 400000);
            check_clean(next_sequence);
        end
    endtask

    // Eight queued packets with a ready sink: no idle cycle in a packet (the
    // monitor), at most two between packets, and one word per cycle.
    task test_rate;
        begin
            start_session(1, 0);
            ready_mode = 2;
            total = 0;
            for (k = 0; k < 8; k = k + 1) begin
                n = (k == 3) ? 1 : (k == 5) ? 4 : 37 + 100*k;
                send_packet(k % 2, k, n);
                total = total + (n + 3) / 4;
            end
            wait_cycles(20);
            if (accept_count != 8) $fatal(1, "eight packets not queued");
            check_dead = 1; max_dead = 0;
            ready_mode = 0;
            c0 = cycle;
            wait_delivered(8, 2000);
            c1 = cycle;
            // The first packet was selected and read while the sink was
            // stalled: total beats, plus two idle cycles per later packet.
            if (c1 - c0 != total + 2*7)
                $fatal(1, "8 packets of %0d words took %0d cycles, expected %0d",
                       total, c1 - c0, total + 14);
            if (max_dead != 2) $fatal(1, "idle cycles between packets: %0d", max_dead);
            check_clean(8);
            $display("ok: %0d words of 8 queued packets in %0d cycles, %0d idle cycles between packets",
                     total, c1 - c0, max_dead);
        end
    endtask

    // A head 7 ahead is inside the grant of 8 and waits; 8 ahead is not.
    task test_window;
        begin
            start_session(0, 0);
            send_packet(1, 7, 10);
            wait_cycles(50);
            if (packet_error || w_valid) $fatal(1, "head 7 ahead of the expected sequence refused");
            for (k = 0; k < 7; k = k + 1) send_packet(0, k, 4 + k);
            wait_delivered(8, 1000);
            check_clean(8);
            // Later in a session: expected 3.
            start_session(0, 0);
            for (k = 0; k < 3; k = k + 1) send_packet(k % 2, k, 12);
            wait_delivered(3, 200);
            send_packet(1, 10, 10);
            wait_cycles(50);
            if (packet_error) $fatal(1, "head 7 ahead of expected 3 refused");
            for (k = 3; k < 10; k = k + 1) send_packet(0, k, 12);
            wait_delivered(11, 1000);
            check_clean(11);

            start_session(0, 0);
            for (k = 0; k < 3; k = k + 1) send_packet(k % 2, k, 12);
            wait_delivered(3, 200);
            send_packet(1, 11, 10);
            expect_error(C_WINDOW, 10, 3);
            // Beyond the grant on one lane, within it on the other: both
            // reasons are recorded.
            start_session(0, 0);
            send_packet(1, 7, 10);
            wait_cycles(10);
            send_packet(0, 8, 10);
            expect_error(C_WINDOW | C_GAP, 10, 0);

            start_session(0, 0);
            send_packet(0, 8, 10);
            expect_error(C_WINDOW, 10, 0);
            $display("ok: window of %0d packets, both sides of the limit", CREDIT);
        end
    endtask

    task test_gap_both;
        begin
            start_session(0, 0);
            send_packet(0, 1, 10);
            send_packet(1, 2, 10);
            expect_error(C_GAP, 10, 0);
            if (lane0.rd_ptr != 0 || lane1.rd_ptr != 0) $fatal(1, "ring read across a gap");
            // After two deliveries, with the heads arriving at different times.
            start_session(0, 0);
            send_packet(0, 0, 3); send_packet(1, 1, 3);
            wait_delivered(2, 100);
            send_packet(1, 3, 10);
            wait_cycles(GAP_TIMEOUT / 2);
            if (packet_error) $fatal(1, "single head ahead raised an error early");
            send_packet(0, 4, 10);
            expect_error(C_GAP, 10, 2);
            $display("ok: gap with both heads present");
        end
    endtask

    // The timer counts consecutive cycles with one head, not the expected
    // one. With the missing packet arriving k cycles after the other, the
    // head waits k cycles: GAP_TIMEOUT - 1 is tolerated, GAP_TIMEOUT is not.
    task test_gap_timer;
        begin
            start_session(0, 0);
            send_packet(0, 1, 10);
            wait_cycles(GAP_TIMEOUT - 1);
            send_packet(1, 0, 10);
            wait_delivered(2, 200);
            // The timer restarts for the next wait.
            send_packet(0, 3, 10);
            wait_cycles(GAP_TIMEOUT - 1);
            send_packet(1, 2, 10);
            wait_delivered(4, 200);
            check_clean(4);

            start_session(0, 0);
            send_packet(0, 1, 10);
            wait_cycles(GAP_TIMEOUT);
            send_packet(1, 0, 10);
            expect_error(C_GAP_TIMEOUT, 10, 0);

            // Exact time: descriptor visible in cycle c0, queued at its end,
            // head waiting from c0+1 to c0+GAP_TIMEOUT, error from the next.
            start_session(0, 0);
            send_packet(1, 5, 10);
            c0 = cycle;
            wait_cycles(GAP_TIMEOUT);
            if (packet_error) $fatal(1, "gap timer fired early");
            @(negedge clk);
            if (!packet_error || cycle != c0 + GAP_TIMEOUT + 1)
                $fatal(1, "gap timer did not fire after %0d cycles", GAP_TIMEOUT);
            expect_error(C_GAP_TIMEOUT, 10, 0);
            $display("ok: gap timer of %0d cycles, both sides of the limit", GAP_TIMEOUT);
        end
    endtask

    task test_gap_timer_disabled;
        begin
            start_session(0, 0);
            send_packet(0, 1, 10);
            wait_cycles(20000);
            if (packet_error) $fatal(1, "gap timer fired although disabled");
            send_packet(1, 0, 10);
            wait_delivered(2, 200);
            check_clean(2);
            $display("ok: gap timer disabled, a head waited 20000 cycles");
        end
    endtask

    task test_stale_duplicate;
        begin
            // A sequence already delivered comes again on the other lane.
            start_session(0, 0);
            send_packet(0, 0, 6); send_packet(1, 1, 6);
            wait_delivered(2, 100);
            send_raw(0, 1, 6, -1, 0);
            expect_error(C_STALE, 10, 2);
            // The same sequence on both lanes at once: delivered once.
            start_session(0, 0);
            send_packet(0, 0, 9);
            send_raw(1, 0, 9, -1, 0);
            expect_error(C_STALE, 30, 1);
            // Both copies queued while packet 0 is read out, so both heads
            // are the expected sequence in the same cycle: lane 0 is read
            // (200 + 9 bytes, 53 words), the copy on lane 1 is then stale.
            start_session(0, 0);
            ready_mode = 2;
            send_packet(0, 0, 200);
            wait_cycles(10);
            send_packet(0, 1, 9);
            send_raw(1, 1, 9, -1, 0);
            wait_cycles(10);
            ready_mode = 0;
            expect_error(C_STALE, 400, 2);
            if (lane0.rd_ptr != 53 || lane1.rd_ptr != 0)
                $fatal(1, "duplicate heads: %0d words read on lane 0, %0d on lane 1",
                       lane0.rd_ptr, lane1.rd_ptr);
            // First descriptor of a lane below the expected sequence.
            start_session(0, 0);
            for (k = 0; k < 4; k = k + 1) send_packet(0, k, 5);
            wait_delivered(4, 200);
            send_raw(1, 2, 5, -1, 0);
            expect_error(C_STALE, 10, 4);
            $display("ok: stale and duplicate sequences");
        end
    endtask

    task test_lane_order;
        begin
            // Equal sequence on the same lane.
            start_session(0, 0);
            send_packet(0, 0, 6);
            wait_delivered(1, 100);
            send_packet(0, 2, 6);
            wait_cycles(5);
            send_raw(0, 2, 6, -1, 1);
            expect_error(C_LANE_ORDER, 10, 1);
            // Lower sequence on the same lane, both queued behind a gap.
            start_session(0, 0);
            send_packet(1, 5, 6);
            send_raw(1, 4, 6, -1, 1);
            expect_error(C_LANE_ORDER, 10, 0);
            // The other lane is not concerned: 0 on lane 1 after 1 on lane 0.
            start_session(0, 0);
            send_packet(0, 1, 6);
            wait_cycles(5);
            send_packet(1, 0, 6);
            wait_delivered(2, 100);
            check_clean(2);
            $display("ok: sequence not increasing on a lane");
        end
    endtask

    task test_length_error;
        begin
            start_session(0, 0);
            send_raw(0, 0, 0, 0, 1);
            expect_error(C_LENGTH, 10, 0);
            // Refused while a full-size packet is read out: that one completes.
            start_session(0, 0);
            send_packet(0, 0, MAXB);
            wait_cycles(3);
            send_raw(1, 1, MAXB + 1, MAXB/4 + 1, 1);
            expect_error(C_LENGTH, 10, 1);
            // Refused in the cycle in which packet 0 would be selected: no
            // packet starts in or after the cycle of the error.
            start_session(0, 0);
            send_packet(0, 0, MAXB);
            send_raw(1, 1, MAXB + 1, MAXB/4 + 1, 1);
            expect_error(C_LENGTH, 10, 0);
            $display("ok: length 0 and length %0d refused", MAXB + 1);
        end
    endtask

    // A sender that ignores its grant: the 9th accept raises credit_error,
    // the 17th descriptor meets a full queue and raises packet_error.
    task test_queue_full;
        begin
            start_session(0, 0);
            expect_credit_error = 1;
            for (k = 1; k <= QDEPTH + 1; k = k + 1) begin
                send_raw(0, k, 4, -1, 0);
                @(negedge clk);
                // Descriptor k was taken on the last rising edge; its accept
                // is counted by the credit manager on the next one.
                if (k <= CREDIT + 1 && credit_error)
                    $fatal(1, "credit_error before the accept beyond the grant");
                if (k <= QDEPTH && packet_error)
                    $fatal(1, "packet_error before the queue was full");
            end
            @(negedge clk);
            if (!credit_error) $fatal(1, "accept beyond the grant did not raise credit_error");
            if (accept_count != QDEPTH) $fatal(1, "%0d accepts, expected %0d", accept_count, QDEPTH);
            if (!packet_error || packet_error_cause !== C_QUEUE_FULL)
                $fatal(1, "full queue: packet_error %b cause %b", packet_error, packet_error_cause);
            if (!desc_valid[0]) $fatal(1, "descriptor taken with a full queue");
            wait_cycles(GAP_TIMEOUT + 50);
            if (packet_error_cause !== C_QUEUE_FULL || delivered32 != 0)
                $fatal(1, "full queue: cause %b after waiting", packet_error_cause);
            $display("ok: credit_error at accept %0d, packet_error at descriptor %0d", CREDIT + 1, QDEPTH + 1);
        end
    endtask

    // Sequence 32'hffffffff is delivered, then the session must end.
    task test_wrap;
        begin
            start_session(0, 32'hffff_fffe);
            send_packet(0, 32'hffff_fffe, 11);
            send_packet(1, 32'hffff_ffff, 13);
            wait_delivered(2, 200);
            wait_cycles(4);
            if (!packet_error || packet_error_cause !== C_WRAP ||
                expected_packet_sequence !== 32'hffff_ffff)
                $fatal(1, "end of the sequence space: packet_error %b cause %b expected %h",
                       packet_error, packet_error_cause, expected_packet_sequence);
            if (bytes8 != 24) $fatal(1, "last two packets not delivered in full");
            $display("ok: sequence ffffffff delivered, then packet_error");
        end
    endtask

    // An error while a packet is being read out: that packet is completed,
    // the next one, although valid and queued, is not started.
    task test_error_in_flight(input integer use_bypass);
        begin
            start_session(use_bypass, 0);
            ready_mode = 1; ready_pct = 30;
            send_packet(0, 0, 400);
            send_packet(1, 1, 8);
            k = 0;
            while (mon32_index < 100) begin
                @(negedge clk);
                k = k + 1;
                if (k > 5000) $fatal(1, "packet 0 did not start");
            end
            send_raw(1, 1, 8, -1, 1);
            expect_error(C_LANE_ORDER, 10, 1);
            if (expected_packet_sequence !== 32'd1) $fatal(1, "expected sequence after the error");
        end
    endtask

    // Reset in the middle of a packet, with words in the skid and a word in
    // the serializer; the next session starts clean at sequence 0.
    task test_reset_in_flight;
        begin
            start_session(0, 0);
            ready_mode = 1; ready_pct = 20;
            send_packet(0, 0, 300); send_packet(1, 1, 300);
            k = 0;
            while (mon8_index < 50) begin
                @(negedge clk);
                k = k + 1;
                if (k > 5000) $fatal(1, "packet 0 did not start");
            end
            start_session(0, 0);
            wait_cycles(10);
            if (w_valid || b_valid || packet_error || expected_packet_sequence !== 32'd0)
                $fatal(1, "state left over after reset");
            send_packet(1, 0, 7); send_packet(0, 1, 5);
            wait_delivered(2, 200);
            check_clean(2);
            $display("ok: reset in the middle of a packet");
        end
    endtask

    initial begin
        seed = SEED;
        ready_seed = SEED + 12345;
        cov_skid_full = 0; cov_bypass = 0; cov_wait = 0; cov_both_visible = 0;
        cov_consecutive_accept = 0; cov_queue_max = 0; cov_stall32 = 0; cov_stall8 = 0;
        cov_overtaken = 0; cov_wait_random = 0;
        max_dead = 0;
        for (i = 0; i < 4096; i = i + 1) begin
            exp_sent[i] = 1'b0;
            exp_length[i] = 13'd0;
        end

        if (FAULT == 4) begin
            // The duplicate must be refused; this control expects the
            // opposite of test_stale_duplicate and must therefore fail.
            start_session(0, 0);
            send_packet(0, 0, 6); send_packet(1, 1, 6);
            wait_delivered(2, 100);
            send_raw(0, 1, 6, -1, 0);
            wait_cycles(50);
            check_clean(2);
        end

        test_reorder;
        test_same_cycle;
        test_lengths(0, 0);
        test_lengths(0, 1);
        test_lengths(1, 0);
        test_lengths(1, 1);
        $display("ok: lengths 1 to %0d, serialized and direct, with and without backpressure", MAXB);
        test_rate;
        test_window;
        test_gap_both;
        if (GAP_TIMEOUT != 0) test_gap_timer;
        else test_gap_timer_disabled;
        test_stale_duplicate;
        test_lane_order;
        test_length_error;
        test_queue_full;
        test_wrap;
        test_error_in_flight(0);
        test_error_in_flight(1);
        $display("ok: error while a packet is read out, packet completed, next one not started");
        test_reset_in_flight;

        //         packets bypass ready pct lanes lengths delay
        run_random(NPKT,   0,     0,    0,  0,    0,      40);
        run_random(NPKT,   0,     1,    50, 1,    0,      40);
        run_random(NPKT,   0,     1,    10, 2,    1,      40);
        run_random(NPKT,   0,     3,    0,  1,    0,      60);
        run_random(NPKT,   1,     0,    0,  1,    1,      3);
        // Short packets, a fast sink and long lane delays: the merge mostly
        // waits for the lane that is late.
        run_random(NPKT,   1,     0,    0,  1,    1,      60);
        run_random(NPKT,   0,     0,    0,  1,    1,      60);
        run_random(NPKT,   1,     1,    50, 1,    0,      40);
        run_random(NPKT,   1,     1,    20, 2,    0,      20);
        run_random(NPKT,   1,     3,    0,  0,    0,      60);
        // Full-size packets in runs on one lane: up to eight of them, a
        // whole ring, wait behind one late packet of the other lane.
        run_random(32,     0,     1,    80, 2,    2,      10);
        $display("ok: random traffic, %0d packets per phase, serialized and direct", NPKT);

        $display("coverage: skid full %0d, direct beats %0d, both lanes visible %0d, consecutive accepts %0d, queue high-water %0d, stalled cycles %0d/%0d",
                 cov_skid_full, cov_bypass, cov_both_visible, cov_consecutive_accept,
                 cov_queue_max, cov_stall32, cov_stall8);
        $display("coverage: random packets overtaken by a later sequence %0d, cycles waiting for the late lane %0d (all tests %0d)",
                 cov_overtaken, cov_wait_random, cov_wait);
        if (cov_skid_full == 0 || cov_bypass == 0 || cov_both_visible == 0 ||
            cov_consecutive_accept == 0 || cov_queue_max < 4 || cov_stall32 == 0 || cov_stall8 == 0 ||
            cov_overtaken < NPKT/2 || cov_wait_random < NPKT/2)
            $fatal(1, "a situation the bench must reach was not reached");
        if (FAULT != 0)
            $fatal(1, "negative control %0d was not detected", FAULT);
        $display("PASS: in-order merge of two lane rings and 32-to-8 serializer (gap timeout %0d, poison %0d, seed %0d)",
                 GAP_TIMEOUT, POISON, SEED);
        $finish;
    end
endmodule

// One lane as bonded_packet_ring presents it in the bonding clock: rd_en
// reads the word at the read pointer and advances it; rd_data is registered,
// valid in the cycle after rd_en and held otherwise; the descriptor port is
// first-word-fall-through. The stimulus side (write_word, push_desc, clear)
// is called on the falling clock edge.
module tb_bonded_packet_rx_merge_lane #(
    parameter integer POISON = 0,
    parameter integer LATE = 0
) (
    input wire clk, input wire rst,
    output wire desc_valid, input wire desc_ready, output wire [44:0] desc_data,
    input wire rd_en, output wire [31:0] rd_data
);
    localparam integer RING_WORDS = 8192;
    reg [31:0] mem [0:RING_WORDS-1];
    reg [44:0] dq_data [0:255];
    reg [12:0] dq_words [0:255];
    reg dq_refused [0:255];
    integer wr_ptr = 0, dq_wr = 0;        // Stimulus side.
    integer rd_ptr = 0, dq_rd = 0;        // Model side.
    integer covered = 0;                  // Ring words of the descriptors taken.
    reg took_good = 0, took_refused = 0;  // A descriptor was taken in the last cycle.
    reg [12:0] took_length = 0;
    reg [31:0] q, q_late;

    wire [7:0] dq_head = dq_rd % 256;
    assign desc_valid = !rst && (dq_wr != dq_rd);
    // Unknown when nothing is offered: the merge must qualify it with valid.
    assign desc_data = desc_valid ? dq_data[dq_head] : 45'hx;
    assign rd_data = (LATE != 0) ? q_late : q;

    task clear;
        begin wr_ptr = 0; dq_wr = 0; end
    endtask

    task write_word(input [31:0] word);
        begin
            if (wr_ptr - rd_ptr >= RING_WORDS)
                $fatal(1, "bench: more than %0d ring words in use", RING_WORDS);
            mem[wr_ptr % RING_WORDS] = word;
            wr_ptr = wr_ptr + 1;
        end
    endtask

    task push_desc(input [44:0] data, input integer words, input integer refused);
        begin
            if (dq_wr - dq_rd >= 256) $fatal(1, "bench: descriptor model full");
            dq_data[dq_wr % 256] = data;
            dq_words[dq_wr % 256] = words[12:0];
            dq_refused[dq_wr % 256] = (refused != 0);
            dq_wr = dq_wr + 1;
        end
    endtask

    always @(posedge clk) begin
        if (rst) begin
            rd_ptr <= 0; dq_rd <= 0; covered <= 0;
            took_good <= 1'b0; took_refused <= 1'b0;
        end else begin
            took_good <= 1'b0; took_refused <= 1'b0;
            if (desc_valid && desc_ready) begin
                dq_rd <= dq_rd + 1;
                took_length <= dq_data[dq_head][12:0];
                if (dq_refused[dq_head]) took_refused <= 1'b1;
                else begin
                    took_good <= 1'b1;
                    covered <= covered + dq_words[dq_head];
                end
            end
            if (rd_en) begin
                if (rd_ptr >= covered)
                    $fatal(1, "ring word %0d read before a descriptor covering it was taken", rd_ptr);
                q <= mem[rd_ptr % RING_WORDS];
                rd_ptr <= rd_ptr + 1;
            end else if (POISON != 0) q <= 32'hxxxxxxxx;
            q_late <= q;
        end
    end
endmodule
