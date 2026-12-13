// SPDX-License-Identifier: BSD-2-Clause
// In-order merge of the two per-lane packet rings (bonding clock).
//
// Each lane presents a first-word-fall-through descriptor stream
// {packet_sequence[31:0], payload_length[12:0]} and the read side of its ring:
// ring_rd_en reads the word at the ring's own read pointer, and ring_rd_data
// is registered, valid in the cycle after ring_rd_en. A descriptor covers
// ceil(length/4) ring words, all written before the descriptor is visible,
// and the lane's words are in descriptor order. The merge reads exactly the
// words of the descriptors it has taken.
//
// Drain: at most one descriptor is taken per cycle, the lanes alternating,
// into a per-lane queue. packet_accept_valid pulses in the cycle after each
// one, so the credit manager never sees two accepts in a cycle and an accept
// beyond the grant still raises its credit_error.
//
// Delivery: the queue head whose sequence equals expected_packet_sequence is
// read out as 32-bit beats, byte i of the payload in bits 8*(i mod 4). A
// sender must use increasing packet sequences on each lane, so two heads that
// are both ahead of the expected sequence are a gap that cannot be filled.
//
// packet_error is sticky. From the cycle in which an error is detected, no
// descriptor is queued and no packet is started; a packet already started is
// completed, because its words were validated before its descriptor. Only
// reset clears the error.
module bonded_packet_rx_merge #(
    parameter integer MAX_PACKET_BYTES = 4096,
    // Packet grant advertised to the sender: a head this far ahead of the
    // expected sequence was sent without credit.
    parameter integer RX_CREDIT_PACKETS = 8,
    // Per-lane descriptor queue, power of two >= 2 x RX_CREDIT_PACKETS.
    parameter integer RX_DESC_QUEUE_DEPTH = 16,
    // Longest wait for the expected sequence while the other lane already
    // holds a later one. 0 disables the timer.
    parameter integer RX_GAP_TIMEOUT_CYCLES = 1000000
) (
    input wire clk, input wire rst,

    input wire lane0_desc_valid, output wire lane0_desc_ready,
    input wire [44:0] lane0_desc_data,
    output wire lane0_ring_rd_en, input wire [31:0] lane0_ring_rd_data,

    input wire lane1_desc_valid, output wire lane1_desc_ready,
    input wire [44:0] lane1_desc_data,
    output wire lane1_ring_rd_en, input wire [31:0] lane1_ring_rd_data,

    output wire out_valid, input wire out_ready,
    output wire [31:0] out_data,
    output wire [3:0] out_keep,
    output wire out_sop, output wire out_eop,
    output wire [31:0] out_packet_sequence,
    output wire [12:0] out_packet_bytes,

    output reg [31:0] expected_packet_sequence,
    output reg packet_error,
    // One-cycle event when a descriptor has entered a queue.
    output reg packet_accept_valid,
    output reg [15:0] packet_accept_bytes,
    // Sticky reasons of packet_error, one bit each (see CAUSE_*).
    output reg [7:0] packet_error_cause
);
    localparam integer CAUSE_LANE_ORDER  = 0; // Sequence not increasing on a lane.
    localparam integer CAUSE_LENGTH      = 1; // Length 0 or above MAX_PACKET_BYTES.
    localparam integer CAUSE_QUEUE_FULL  = 2; // Descriptor offered to a full queue.
    localparam integer CAUSE_STALE       = 3; // Head below the expected sequence.
    localparam integer CAUSE_WINDOW      = 4; // Head beyond the packet grant.
    localparam integer CAUSE_GAP         = 5; // Both heads ahead of the expected one.
    localparam integer CAUSE_GAP_TIMEOUT = 6; // One head ahead for too long.
    localparam integer CAUSE_WRAP        = 7; // Sequence 32'hffffffff delivered.

    localparam [1:0] M_IDLE = 2'd0, M_SELECT = 2'd1, M_READ = 2'd2;
    localparam [31:0] WINDOW = RX_CREDIT_PACKETS;
    localparam [12:0] MAX_LENGTH = MAX_PACKET_BYTES;
    localparam integer GAP_BITS =
        (RX_GAP_TIMEOUT_CYCLES < 2) ? 1 : $clog2(RX_GAP_TIMEOUT_CYCLES);
    localparam [GAP_BITS-1:0] GAP_LAST =
        (RX_GAP_TIMEOUT_CYCLES < 1) ? 0 : RX_GAP_TIMEOUT_CYCLES - 1;

    initial begin
        if (MAX_PACKET_BYTES < 1 || MAX_PACKET_BYTES > 4096)
            $error("MAX_PACKET_BYTES must be in range 1..4096");
        if (RX_CREDIT_PACKETS < 1)
            $error("RX_CREDIT_PACKETS must be positive");
        if (RX_DESC_QUEUE_DEPTH < 2 ||
            (RX_DESC_QUEUE_DEPTH & (RX_DESC_QUEUE_DEPTH-1)) != 0 ||
            RX_DESC_QUEUE_DEPTH < 2*RX_CREDIT_PACKETS)
            $error("RX_DESC_QUEUE_DEPTH must be a power of two >= 2 x RX_CREDIT_PACKETS");
        if (RX_GAP_TIMEOUT_CYCLES < 0)
            $error("RX_GAP_TIMEOUT_CYCLES must not be negative");
    end

    // ------------------------------------------------------------------
    // Drain: lane descriptor FIFOs into the per-lane queues.
    // ------------------------------------------------------------------
    wire [31:0] d0_sequence = lane0_desc_data[44:13];
    wire [12:0] d0_length = lane0_desc_data[12:0];
    wire [31:0] d1_sequence = lane1_desc_data[44:13];
    wire [12:0] d1_length = lane1_desc_data[12:0];

    wire q0_full, q0_valid, q1_full, q1_valid;
    wire [44:0] q0_head, q1_head;

    reg rr;                       // Lane served first when both have a descriptor.
    reg [1:0] last_valid;
    reg [31:0] last_sequence0, last_sequence1;

    // The ready outputs depend on the valid inputs and on registers only, not
    // on the descriptor contents: a refused descriptor is taken and dropped.
    wire drain_enable = !rst && !packet_error;
    wire drain0 = drain_enable && lane0_desc_valid && !q0_full &&
        (!rr || !lane1_desc_valid);
    wire drain1 = drain_enable && lane1_desc_valid && !q1_full &&
        (rr || !lane0_desc_valid);
    assign lane0_desc_ready = drain0;
    assign lane1_desc_ready = drain1;

    wire d0_order_bad = last_valid[0] && (d0_sequence <= last_sequence0);
    wire d1_order_bad = last_valid[1] && (d1_sequence <= last_sequence1);
    wire d0_length_bad = (d0_length == 13'd0) || (d0_length > MAX_LENGTH);
    wire d1_length_bad = (d1_length == 13'd0) || (d1_length > MAX_LENGTH);
    wire drain_order_bad = (drain0 && d0_order_bad) || (drain1 && d1_order_bad);
    wire drain_length_bad = (drain0 && d0_length_bad) || (drain1 && d1_length_bad);
    // The queue holds the packets accepted and not yet delivered, at most the
    // packet grant: a descriptor that meets a full queue was sent without credit.
    wire queue_overrun = drain_enable &&
        ((lane0_desc_valid && q0_full) || (lane1_desc_valid && q1_full));
    wire drain_error = drain_order_bad || drain_length_bad || queue_overrun;
    wire push0 = drain0 && !d0_order_bad && !d0_length_bad;
    wire push1 = drain1 && !d1_order_bad && !d1_length_bad;

    // ------------------------------------------------------------------
    // Delivery.
    // ------------------------------------------------------------------
    reg [1:0] state;
    reg sel_lane;
    reg [12:0] sel_length;
    reg [11:0] rd_words_left;     // Words of the packet not yet requested.
    reg [11:0] out_words_left;    // Words of the packet not yet handed over.
    reg [3:0] last_keep;
    reg first_beat;
    reg rd_pending;               // ring_rd_data carries a new word this cycle.
    reg [1:0] skid_count;
    reg [31:0] skid0, skid1;      // skid0 is the older word.
    reg [GAP_BITS-1:0] gap_count;

    wire [31:0] h0_sequence = q0_head[44:13];
    wire [12:0] h0_length = q0_head[12:0];
    wire [31:0] h1_sequence = q1_head[44:13];
    wire [12:0] h1_length = q1_head[12:0];

    wire hit0 = q0_valid && (h0_sequence == expected_packet_sequence);
    wire hit1 = q1_valid && (h1_sequence == expected_packet_sequence);
    wire stale0 = q0_valid && (h0_sequence < expected_packet_sequence);
    wire stale1 = q1_valid && (h1_sequence < expected_packet_sequence);
    wire [31:0] ahead0 = h0_sequence - expected_packet_sequence;
    wire [31:0] ahead1 = h1_sequence - expected_packet_sequence;
    wire far0 = q0_valid && !stale0 && (ahead0 >= WINDOW);
    wire far1 = q1_valid && !stale1 && (ahead1 >= WINDOW);
    wire gap_both = q0_valid && q1_valid && !hit0 && !hit1;
    wire gap_one = (q0_valid != q1_valid) && !hit0 && !hit1;
    wire gap_expired = (RX_GAP_TIMEOUT_CYCLES != 0) && gap_one &&
        (gap_count == GAP_LAST);
    wire idle_error = stale0 || stale1 || far0 || far1 || gap_both || gap_expired;

    wire [12:0] hit_length = hit0 ? h0_length : h1_length;
    wire [13:0] hit_length_up = {1'b0, hit_length} + 14'd3;

    // Read-out. A word requested in cycle t is on ring_rd_data in cycle t+1;
    // it goes straight to the output when the skid is empty and is stored
    // otherwise. A read is issued only when the skid has room for it without
    // counting on out_ready, so ring_rd_en depends on registers only and two
    // entries sustain one word per cycle: with S words in the skid and P
    // (0 or 1) on ring_rd_data, a read needs S + P <= 1, which leaves at most
    // S + P + 1 <= 2 words to hold in the next cycle.
    wire [31:0] ring_word = sel_lane ? lane1_ring_rd_data : lane0_ring_rd_data;
    wire rd_room = (skid_count == 2'd0) || (skid_count == 2'd1 && !rd_pending);
    wire rd_fire = !rst && (state == M_SELECT || state == M_READ) &&
        (rd_words_left != 12'd0) && rd_room;
    assign lane0_ring_rd_en = rd_fire && !sel_lane;
    assign lane1_ring_rd_en = rd_fire && sel_lane;

    assign out_valid = !rst && ((skid_count != 2'd0) || rd_pending);
    assign out_data = (skid_count != 2'd0) ? skid0 : ring_word;
    assign out_sop = out_valid && first_beat;
    assign out_eop = out_valid && (out_words_left == 12'd1);
    assign out_keep = out_eop ? last_keep : 4'b1111;
    assign out_packet_sequence = expected_packet_sequence;
    assign out_packet_bytes = sel_length;
    wire out_fire = out_valid && out_ready;
    wire packet_done = out_fire && out_eop;

    bonded_packet_rx_merge_queue #(
        .WIDTH(45), .DEPTH(RX_DESC_QUEUE_DEPTH)
    ) lane0_queue (
        .clk(clk), .rst(rst),
        .push(push0), .push_data(lane0_desc_data), .full(q0_full),
        .valid(q0_valid), .head(q0_head), .pop(packet_done && !sel_lane)
    );

    bonded_packet_rx_merge_queue #(
        .WIDTH(45), .DEPTH(RX_DESC_QUEUE_DEPTH)
    ) lane1_queue (
        .clk(clk), .rst(rst),
        .push(push1), .push_data(lane1_desc_data), .full(q1_full),
        .valid(q1_valid), .head(q1_head), .pop(packet_done && sel_lane)
    );

    always @(posedge clk) begin
        if (rst) begin
            rr <= 1'b0;
            last_valid <= 2'b00;
            last_sequence0 <= 32'd0;
            last_sequence1 <= 32'd0;
            packet_accept_valid <= 1'b0;
            packet_accept_bytes <= 16'd0;
            state <= M_IDLE;
            sel_lane <= 1'b0;
            sel_length <= 13'd0;
            rd_words_left <= 12'd0;
            out_words_left <= 12'd0;
            last_keep <= 4'b0000;
            first_beat <= 1'b0;
            rd_pending <= 1'b0;
            skid_count <= 2'd0;
            skid0 <= 32'd0;
            skid1 <= 32'd0;
            gap_count <= {GAP_BITS{1'b0}};
            expected_packet_sequence <= 32'd0;
            packet_error <= 1'b0;
            packet_error_cause <= 8'd0;
        end else begin
            // Drain.
            packet_accept_valid <= 1'b0;
            if (drain0 || drain1)
                rr <= drain0;
            if (push0) begin
                packet_accept_valid <= 1'b1;
                packet_accept_bytes <= {3'b000, d0_length};
                last_valid[0] <= 1'b1;
                last_sequence0 <= d0_sequence;
            end
            if (push1) begin
                packet_accept_valid <= 1'b1;
                packet_accept_bytes <= {3'b000, d1_length};
                last_valid[1] <= 1'b1;
                last_sequence1 <= d1_sequence;
            end
            if (drain_order_bad) packet_error_cause[CAUSE_LANE_ORDER] <= 1'b1;
            if (drain_length_bad) packet_error_cause[CAUSE_LENGTH] <= 1'b1;
            if (queue_overrun) packet_error_cause[CAUSE_QUEUE_FULL] <= 1'b1;
            if (drain_error) packet_error <= 1'b1;

            // Read-out.
            rd_pending <= rd_fire;
            if (rd_fire) rd_words_left <= rd_words_left - 1'b1;
            if (out_fire) begin
                out_words_left <= out_words_left - 1'b1;
                first_beat <= 1'b0;
            end
            case ({rd_pending, out_fire})
                2'b10: begin
                    if (skid_count == 2'd0) skid0 <= ring_word;
                    else skid1 <= ring_word;
                    skid_count <= skid_count + 1'b1;
                end
                2'b01: begin
                    skid0 <= skid1;
                    skid_count <= skid_count - 1'b1;
                end
                2'b11: begin
                    // The older word leaves; with an empty skid that is the
                    // arriving word itself.
                    if (skid_count == 2'd1) skid0 <= ring_word;
                    else if (skid_count == 2'd2) begin
                        skid0 <= skid1;
                        skid1 <= ring_word;
                    end
                end
                default: ;
            endcase

            // Packet selection.
            gap_count <= {GAP_BITS{1'b0}};
            case (state)
                M_IDLE: begin
                    if (!packet_error && !drain_error) begin
                        if (idle_error) begin
                            packet_error <= 1'b1;
                            if (stale0 || stale1) packet_error_cause[CAUSE_STALE] <= 1'b1;
                            if (far0 || far1) packet_error_cause[CAUSE_WINDOW] <= 1'b1;
                            if (gap_both) packet_error_cause[CAUSE_GAP] <= 1'b1;
                            if (gap_expired) packet_error_cause[CAUSE_GAP_TIMEOUT] <= 1'b1;
                        end else if (hit0 || hit1) begin
                            sel_lane <= !hit0;
                            sel_length <= hit_length;
                            rd_words_left <= hit_length_up[13:2];
                            out_words_left <= hit_length_up[13:2];
                            case (hit_length[1:0])
                                2'd1: last_keep <= 4'b0001;
                                2'd2: last_keep <= 4'b0011;
                                2'd3: last_keep <= 4'b0111;
                                default: last_keep <= 4'b1111;
                            endcase
                            first_beat <= 1'b1;
                            state <= M_SELECT;
                        end else if (gap_one) begin
                            gap_count <= gap_count + 1'b1;
                        end
                    end
                end
                // The selection is registered: the first word is requested
                // here, so the first beat follows the previous packet's last
                // one after two cycles without a beat.
                M_SELECT: state <= M_READ;
                default: begin
                    if (packet_done) begin
                        state <= M_IDLE;
                        if (expected_packet_sequence != 32'hffffffff)
                            expected_packet_sequence <= expected_packet_sequence + 1'b1;
                        else begin
                            packet_error <= 1'b1;
                            packet_error_cause[CAUSE_WRAP] <= 1'b1;
                        end
                    end
                end
            endcase
        end
    end

    `ifndef SYNTHESIS
    // synthesis translate_off
    always @(posedge clk) begin
        if (!rst) begin
            if (rd_pending && !out_fire && skid_count == 2'd2)
                $error("bonded_packet_rx_merge: skid overflow");
            // The last beat is the only word left, in the skid or arriving.
            if (packet_done && (rd_words_left != 12'd0 ||
                                (skid_count + rd_pending) != 2'd1))
                $error("bonded_packet_rx_merge: words left after the last beat");
            if (state == M_IDLE && (rd_pending || skid_count != 2'd0))
                $error("bonded_packet_rx_merge: word outside a packet");
        end
    end
    // synthesis translate_on
    `endif
endmodule

// Synchronous first-word-fall-through descriptor queue of the merge. The
// array is read asynchronously and has no reset, so that it maps to
// distributed RAM.
module bonded_packet_rx_merge_queue #(
    parameter integer WIDTH = 45,
    parameter integer DEPTH = 16,
    parameter integer PTR_WIDTH = (DEPTH <= 2) ? 1 : $clog2(DEPTH)
) (
    input wire clk, input wire rst,
    input wire push,
    input wire [WIDTH-1:0] push_data,
    output wire full,
    output wire valid,
    output wire [WIDTH-1:0] head,
    input wire pop
);
    reg [WIDTH-1:0] mem [0:DEPTH-1];
    reg [PTR_WIDTH:0] wr_ptr, rd_ptr;     // One extra bit tells full from empty.

    assign valid = !rst && (wr_ptr != rd_ptr);
    assign full = (wr_ptr[PTR_WIDTH-1:0] == rd_ptr[PTR_WIDTH-1:0]) &&
        (wr_ptr[PTR_WIDTH] != rd_ptr[PTR_WIDTH]);
    assign head = mem[rd_ptr[PTR_WIDTH-1:0]];

    initial begin
        if (DEPTH < 2 || (DEPTH & (DEPTH-1)) != 0)
            $error("DEPTH must be a power of two >= 2");
    end

    always @(posedge clk) begin
        if (push && !full)
            mem[wr_ptr[PTR_WIDTH-1:0]] <= push_data;
    end

    always @(posedge clk) begin
        if (rst) begin
            wr_ptr <= {(PTR_WIDTH+1){1'b0}};
            rd_ptr <= {(PTR_WIDTH+1){1'b0}};
        end else begin
            if (push && !full) wr_ptr <= wr_ptr + 1'b1;
            if (pop && valid) rd_ptr <= rd_ptr + 1'b1;
        end
    end
endmodule
