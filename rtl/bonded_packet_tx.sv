// SPDX-License-Identifier: BSD-2-Clause
// Packet-level round-robin TX distributor for the bonded transport.
// This is the payload scheduler boundary: the lane adapter/wire framer is
// responsible for adding the v0 DATA envelope, session/lane fields and CRCs.
module bonded_packet_tx #(
    parameter integer DATA_WIDTH = 32,
    parameter integer LANE_COUNT = 2,
    parameter integer MAX_PACKET_BYTES = 4096,
    parameter integer KEEP_WIDTH = DATA_WIDTH / 8,
    parameter integer MAX_PACKET_BEATS = (MAX_PACKET_BYTES + KEEP_WIDTH - 1) / KEEP_WIDTH,
    parameter integer BEAT_COUNT_WIDTH = $clog2(MAX_PACKET_BEATS + 1),
    parameter integer LANE_INDEX_WIDTH = (LANE_COUNT <= 1) ? 1 : $clog2(LANE_COUNT),
    // Packet buffers: with 2, the next packet is collected while the previous
    // one is sent (a paced lane sends a 4 KB packet in tens of microseconds).
    parameter integer PACKET_SLOTS = 2,
    // Lane choice for each packet. 0: strict alternation. 1 (two lanes only):
    // the lane with fewer bytes dispatched, each packet counted as its length
    // plus LANE_POLICY_OVERHEAD_BYTES (the frame envelope); ties alternate.
    // The difference is clamped to one maximum packet, so a lane that went
    // idle is not owed more than that. Packets still leave in sequence order,
    // so sequences increase on each lane whatever the choice.
    parameter integer LANE_POLICY = 0,
    parameter integer LANE_POLICY_OVERHEAD_BYTES = 32
) (
    input  wire clk,
    input  wire rst,

    input  wire                  tx_valid,
    output wire                  tx_ready,
    input  wire [DATA_WIDTH-1:0] tx_data,
    input  wire [KEEP_WIDTH-1:0] tx_keep,
    input  wire                  tx_sop,
    input  wire                  tx_eop,

    // Credit reservation handshake for the complete packet. The final input
    // beat is stalled until both byte and packet credits are available.
    input  wire                  credit_reserve_ready,
    output wire                  credit_reserve_valid,
    output wire [15:0]           credit_reserve_bytes,

    output reg  [LANE_COUNT-1:0] lane_valid,
    input  wire [LANE_COUNT-1:0] lane_ready,
    output reg  [LANE_COUNT*DATA_WIDTH-1:0] lane_data,
    output reg  [LANE_COUNT*KEEP_WIDTH-1:0] lane_keep,
    output reg  [LANE_COUNT-1:0] lane_sop,
    output reg  [LANE_COUNT-1:0] lane_eop,
    output reg  [LANE_COUNT*32-1:0] lane_packet_sequence,
    output reg  [LANE_COUNT*16-1:0] lane_packet_length,

    output reg packet_error
);
    localparam integer PTR_WIDTH = (MAX_PACKET_BEATS <= 2) ? 1 : $clog2(MAX_PACKET_BEATS);
    localparam integer SLOT_BITS = (PACKET_SLOTS <= 1) ? 1 : $clog2(PACKET_SLOTS);
    reg [DATA_WIDTH-1:0] packet_data [0:PACKET_SLOTS*MAX_PACKET_BEATS-1];
    reg [KEEP_WIDTH-1:0] packet_keep [0:PACKET_SLOTS*MAX_PACKET_BEATS-1];

    // Collector: fills slot wslot. Sender: sends slot rslot. Slots are filled
    // and sent in the same circular order, so packets leave in sequence order.
    reg [SLOT_BITS-1:0] wslot, rslot;
    reg [PACKET_SLOTS-1:0] slot_full;
    reg [BEAT_COUNT_WIDTH-1:0] slot_beats [0:PACKET_SLOTS-1];
    reg [31:0] slot_sequence [0:PACKET_SLOTS-1];
    reg [15:0] slot_length [0:PACKET_SLOTS-1];
    reg collecting;
    reg sending;
    reg [BEAT_COUNT_WIDTH-1:0] stored_beats;   // Beats collected in wslot.
    reg [PTR_WIDTH-1:0] send_index;
    reg [LANE_INDEX_WIDTH-1:0] selected_lane;
    reg [LANE_INDEX_WIDTH-1:0] next_lane;
    reg [31:0] next_packet_sequence;
    reg [15:0] collecting_packet_bytes;
    // Bytes dispatched on lane 0 minus bytes dispatched on lane 1.
    localparam integer DEFICIT_MAX = MAX_PACKET_BYTES + LANE_POLICY_OVERHEAD_BYTES;
    reg signed [17:0] lane_deficit;
    wire signed [17:0] dispatch_cost = $signed({2'b00, slot_length[rslot]}) + LANE_POLICY_OVERHEAD_BYTES;
    wire [LANE_INDEX_WIDTH-1:0] chosen_lane =
        (LANE_POLICY == 0 || LANE_COUNT != 2) ? next_lane :
        (lane_deficit < 0) ? 0 : (lane_deficit > 0) ? 1 : next_lane;
    wire signed [17:0] deficit_next =
        (chosen_lane == 0) ? lane_deficit + dispatch_cost : lane_deficit - dispatch_cost;
    localparam integer KEEP_COUNT_WIDTH = (KEEP_WIDTH < 1) ? 1 : $clog2(KEEP_WIDTH+1);
    function [KEEP_COUNT_WIDTH-1:0] keep_count(input [KEEP_WIDTH-1:0] keep);
        integer n;
        begin
            keep_count=0;
            for(n=0;n<KEEP_WIDTH;n=n+1)
                keep_count=keep_count+keep[n];
        end
    endfunction
    function [SLOT_BITS-1:0] slot_next(input [SLOT_BITS-1:0] slot);
        begin slot_next = (slot == PACKET_SLOTS-1) ? 0 : slot + 1'b1; end
    endfunction
    integer i;

    wire [BEAT_COUNT_WIDTH-1:0] send_beats = slot_beats[rslot];
    wire send_last = (send_index == send_beats-1);
    wire send_done = sending && lane_ready[selected_lane] && send_last;

    // Never accept a beat when the collecting slot is full or still being sent.
    wire [15:0] prospective_packet_bytes = collecting_packet_bytes + keep_count(tx_keep);
    wire packet_credit_ok = !tx_eop || credit_reserve_ready;
    assign tx_ready = !slot_full[wslot] && (stored_beats < MAX_PACKET_BEATS) && packet_credit_ok;
    assign credit_reserve_valid = tx_valid && tx_ready && tx_eop &&
        (!collecting ? tx_sop : !tx_sop) && tx_keep != 0 &&
        ((tx_keep & (tx_keep + 1'b1)) == 0) &&
        // A multi-beat packet may end with a partial final beat. Reserve
        // credits using the complete byte count regardless of final KEEP.
        prospective_packet_bytes <= MAX_PACKET_BYTES;
    assign credit_reserve_bytes = prospective_packet_bytes;

    initial begin
        if (DATA_WIDTH < 8 || (DATA_WIDTH % 8) != 0)
            $error("DATA_WIDTH must be a positive multiple of 8");
        if (LANE_COUNT < 1)
            $error("LANE_COUNT must be positive");
        if (MAX_PACKET_BYTES < 1 || MAX_PACKET_BYTES > 4096)
            $error("MAX_PACKET_BYTES must be in range 1..4096");
        if (PACKET_SLOTS < 1)
            $error("PACKET_SLOTS must be positive");
        if (LANE_POLICY < 0 || LANE_POLICY > 1 || (LANE_POLICY == 1 && LANE_COUNT != 2))
            $error("LANE_POLICY must be 0, or 1 with two lanes");
        if (LANE_POLICY_OVERHEAD_BYTES < 0 || LANE_POLICY_OVERHEAD_BYTES > 1024)
            $error("LANE_POLICY_OVERHEAD_BYTES must be in range 0..1024");
    end

    always @* begin
        lane_valid = {LANE_COUNT{1'b0}};
        lane_data = {(LANE_COUNT*DATA_WIDTH){1'b0}};
        lane_keep = {(LANE_COUNT*KEEP_WIDTH){1'b0}};
        lane_sop = {LANE_COUNT{1'b0}};
        lane_eop = {LANE_COUNT{1'b0}};
        lane_packet_sequence = {(LANE_COUNT*32){1'b0}};
        lane_packet_length = {(LANE_COUNT*16){1'b0}};
        if (sending) begin
            lane_valid[selected_lane] = 1'b1;
            lane_data[selected_lane*DATA_WIDTH +: DATA_WIDTH] = packet_data[rslot*MAX_PACKET_BEATS + send_index];
            lane_keep[selected_lane*KEEP_WIDTH +: KEEP_WIDTH] = packet_keep[rslot*MAX_PACKET_BEATS + send_index];
            lane_sop[selected_lane] = (send_index == 0);
            lane_eop[selected_lane] = send_last;
            lane_packet_sequence[selected_lane*32 +: 32] = slot_sequence[rslot];
            lane_packet_length[selected_lane*16 +: 16] = slot_length[rslot];
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            collecting <= 1'b0;
            sending <= 1'b0;
            stored_beats <= 0;
            send_index <= 0;
            selected_lane <= 0;
            next_lane <= 0;
            lane_deficit <= 0;
            next_packet_sequence <= 0;
            packet_error <= 1'b0;
            collecting_packet_bytes <= 0;
            wslot <= 0;
            rslot <= 0;
            slot_full <= 0;
            for (i = 0; i < PACKET_SLOTS; i = i + 1) begin
                slot_beats[i] <= 0;
                slot_sequence[i] <= 0;
                slot_length[i] <= 0;
            end
        end else begin
            if (tx_valid && tx_ready) begin
                if (stored_beats >= MAX_PACKET_BEATS ||
                    (!collecting && !tx_sop) || (collecting && tx_sop) ||
                    tx_keep == 0 ||
                    ((tx_keep & (tx_keep + 1'b1)) != 0) ||
                    (!tx_eop && tx_keep != {KEEP_WIDTH{1'b1}})) begin
                    collecting <= 1'b0;
                    stored_beats <= 0;
                    packet_error <= 1'b1;
                    collecting_packet_bytes <= 0;
                end else begin
                    packet_data[wslot*MAX_PACKET_BEATS + stored_beats] <= tx_data;
                    packet_keep[wslot*MAX_PACKET_BEATS + stored_beats] <= tx_keep;
                    stored_beats <= stored_beats + 1'b1;
                    collecting_packet_bytes <= collecting_packet_bytes + keep_count(tx_keep);
                    collecting <= !tx_eop;
                    if (tx_eop) begin
                        // A packet is queued for sending only once its final
                        // beat has been accepted and the slot is complete.
                        slot_full[wslot] <= 1'b1;
                        slot_beats[wslot] <= stored_beats + 1'b1;
                        slot_sequence[wslot] <= next_packet_sequence;
                        slot_length[wslot] <= collecting_packet_bytes + keep_count(tx_keep);
                        next_packet_sequence <= next_packet_sequence + 1'b1;
                        collecting_packet_bytes <= 0;
                        stored_beats <= 0;
                        wslot <= slot_next(wslot);
                    end
                end
            end

            if (!sending) begin
                if (slot_full[rslot]) begin
                    sending <= 1'b1;
                    send_index <= 0;
                    selected_lane <= chosen_lane;
                    if (chosen_lane == LANE_COUNT-1)
                        next_lane <= 0;
                    else
                        next_lane <= chosen_lane + 1'b1;
                    if (LANE_POLICY == 1)
                        lane_deficit <= (deficit_next > DEFICIT_MAX) ? DEFICIT_MAX :
                                        (deficit_next < -DEFICIT_MAX) ? -DEFICIT_MAX : deficit_next;
                end
            end else if (lane_ready[selected_lane]) begin
                if (send_last) begin
                    sending <= 1'b0;
                    send_index <= 0;
                    slot_full[rslot] <= 1'b0;
                    rslot <= slot_next(rslot);
                end else begin
                    send_index <= send_index + 1'b1;
                end
            end
        end
    end
endmodule
