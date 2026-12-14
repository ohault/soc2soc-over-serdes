// SPDX-License-Identifier: BSD-2-Clause
// Two-lane end-to-end receive integration:
// recovered-clock wire decoders -> per-lane async FIFOs -> common-clock
// global packet reordering -> logical byte stream.
//
// RX_STORE_IMPL selects how DATA payload is stored and crosses to the
// bonding clock:
//   0  Each lane decoder buffers a whole frame, validates it and replays it
//      byte by byte through an asynchronous FIFO into the slot store of
//      bonded_packet_rx. A lane accepts nothing while it replays a frame.
//   1  Each lane decoder writes the payload as 32-bit words into its own
//      dual-clock packet ring while the frame arrives, and commits it with a
//      descriptor only once the frame has passed every check. The bonding
//      side merges the two descriptor streams on the expected packet
//      sequence and serializes the words to the byte stream. A lane stalls
//      for one cycle per frame. This path requires the peer to use
//      increasing packet sequences on each lane.
// Both present the same ports, the same grants and the same credit timing.
module bonded_two_lane_rx #(
    parameter integer FIFO_DEPTH = 64,
    parameter integer REORDER_WINDOW = 4,
    parameter integer MAX_PACKET_BYTES = 4096,
    parameter integer LANE0_ID = 0,
    parameter integer LANE1_ID = 1,
    parameter integer DYNAMIC_LANE_MAP = 0,
    parameter integer RX_STORE_IMPL = 0,
    // Lane front end. 0: framed byte streams (lane*_valid/data/sop/eop) into
    // a demultiplexer and the DATA and CONTROL decoders. 1 (RX_STORE_IMPL = 1
    // only): PHY words (lane*_word_*) into one stall-free
    // bonded_lane_rx_parser per lane; the byte inputs are then unused.
    parameter integer RX_LANE_IMPL = 0,
    // Application RX port: 8 delivers bytes on out_*, 32 delivers 32-bit
    // words with a byte keep on out_word_* (RX_STORE_IMPL = 1 only). The
    // unused port never asserts valid.
    parameter integer APP_RX_WIDTH = 8,
    // The parameters below are used with RX_STORE_IMPL = 1 only.
    // 32-bit words per lane ring, a power of two. A ring must hold all that
    // the grants let the peer have in flight, as the peer chooses the lane.
    parameter integer RX_STORE_WORDS = REORDER_WINDOW * ((MAX_PACKET_BYTES + 3) / 4),
    // Packet and byte grants advertised to the peer.
    parameter integer RX_CREDIT_PACKETS = REORDER_WINDOW,
    parameter integer RX_CREDIT_BYTES = REORDER_WINDOW * MAX_PACKET_BYTES,
    // Bonding-clock descriptor queue per lane, a power of two of at least
    // 2 x RX_CREDIT_PACKETS.
    parameter integer RX_DESC_QUEUE_DEPTH = 16,
    // Longest wait, in bonding-clock cycles, for the expected packet while
    // the other lane already holds a later one; 0 disables the timer.
    parameter integer RX_GAP_TIMEOUT_CYCLES = 1000000
) (
    input wire bond_rst_n,
    input wire control_rst_n,
    input wire [63:0] expected_session_id,
    input wire session_rx_reset_toggle,
    input wire session_rx_flush_toggle,
    // Bonding-clock session state: while it is low, the lane receivers accept
    // and re-anchor on any intact frame and do not latch frame errors.
    input wire session_active,

    input wire lane0_clk, input wire lane0_rst_n,
    input wire lane0_valid, output wire lane0_ready,
    input wire [7:0] lane0_data, input wire lane0_sop, input wire lane0_eop,

    input wire lane1_clk, input wire lane1_rst_n,
    input wire lane1_valid, output wire lane1_ready,
    input wire [7:0] lane1_data, input wire lane1_sop, input wire lane1_eop,
    input wire lane0_word_valid, input wire lane0_word_sop,
    input wire [1:0] lane0_word_keep, input wire [15:0] lane0_word_data,
    input wire lane1_word_valid, input wire lane1_word_sop,
    input wire [1:0] lane1_word_keep, input wire [15:0] lane1_word_data,

    input wire bond_clk,
    output wire ctrl_rx_valid, input wire ctrl_rx_ready,
    output wire [207:0] ctrl_rx_body, output wire [5:0] ctrl_rx_body_length,
    output wire [63:0] ctrl_rx_session_id,
    output wire ctrl_rx_lane,
    output wire [63:0] local_byte_limit,
    output wire [31:0] local_packet_limit,
    output wire credit_error,
    output wire out_valid, input wire out_ready,
    output wire [7:0] out_data, output wire out_sop, output wire out_eop,
    output wire [31:0] out_packet_sequence,
    // 32-bit port (APP_RX_WIDTH = 32): byte i of the packet is in bits
    // 8 x (i mod 4); out_word_keep is full except on the EOP beat.
    output wire out_word_valid, input wire out_word_ready,
    output wire [31:0] out_word_data, output wire [3:0] out_word_keep,
    output wire out_word_sop, output wire out_word_eop,
    output wire [31:0] out_word_packet_sequence,

    output wire lane0_frame_error, output wire lane1_frame_error,
    output wire packet_error,
    // Diagnostics: the individual sources of lane{0,1}_frame_error, as levels
    // in mixed clock domains: {duplicate_remote_lane_id,
    // lane1 {map, control frame, control demux, data frame},
    // lane0 {map, control frame, control demux, data frame}}.
    output wire [8:0] debug_rx_error_sources
);
    localparam integer CDC_WIDTH = 42;
    initial begin
        if(APP_RX_WIDTH!=8 && APP_RX_WIDTH!=32)
            $error("APP_RX_WIDTH must be 8 or 32");
        if(APP_RX_WIDTH==32 && RX_STORE_IMPL!=1)
            $error("APP_RX_WIDTH = 32 needs RX_STORE_IMPL = 1");
    end
    // Grants. The slot store of RX_STORE_IMPL = 0 has one slot per packet of
    // the window, so its grants cannot be chosen separately.
    localparam integer CREDIT_PACKETS = (RX_STORE_IMPL != 0) ? RX_CREDIT_PACKETS : REORDER_WINDOW;
    localparam integer CREDIT_BYTES = (RX_STORE_IMPL != 0) ? RX_CREDIT_BYTES :
        REORDER_WINDOW * MAX_PACKET_BYTES;
    // Ring words that the grants can fill: every packet in flight takes
    // ceil(length/4) words, at most ceil(MAX_PACKET_BYTES/4) each and at most
    // (granted bytes + 3 per packet)/4 together; one word per packet is
    // reserved instead of 3/4, which also covers the one-word marker of an
    // empty packet.
    localparam integer STORE_WORDS_BY_PACKETS = RX_CREDIT_PACKETS * ((MAX_PACKET_BYTES + 3) / 4);
    localparam integer STORE_WORDS_BY_BYTES = (RX_CREDIT_BYTES + 4 * RX_CREDIT_PACKETS + 3) / 4;
    localparam integer STORE_WORDS_NEEDED =
        (STORE_WORDS_BY_PACKETS < STORE_WORDS_BY_BYTES) ? STORE_WORDS_BY_PACKETS : STORE_WORDS_BY_BYTES;
    initial begin
        if(!DYNAMIC_LANE_MAP && LANE0_ID==LANE1_ID)
            $error("LANE0_ID and LANE1_ID must be distinct");
        if(RX_STORE_IMPL!=0 && RX_STORE_IMPL!=1)
            $error("RX_STORE_IMPL must be 0 or 1");
        if(RX_LANE_IMPL!=0 && !(RX_LANE_IMPL==1 && RX_STORE_IMPL==1))
            $error("RX_LANE_IMPL must be 0, or 1 with RX_STORE_IMPL = 1");
        if(RX_STORE_IMPL!=0) begin
            if(RX_STORE_WORDS<4 || (RX_STORE_WORDS & (RX_STORE_WORDS-1))!=0)
                $error("RX_STORE_WORDS must be a power of two and at least four");
            if(RX_CREDIT_PACKETS<1 || RX_CREDIT_BYTES<MAX_PACKET_BYTES)
                $error("the RX grants must cover at least one packet of MAX_PACKET_BYTES");
            if(STORE_WORDS_NEEDED>RX_STORE_WORDS)
                $error("RX_STORE_WORDS (%0d) is below what the grants can fill (%0d words)",
                       RX_STORE_WORDS, STORE_WORDS_NEEDED);
        end
    end
    wire data0_valid,data0_ready,data0_sop,data0_eop;
    wire [7:0] data0_data;
    wire ctrl0_stream_valid,ctrl0_stream_ready,ctrl0_stream_sop,ctrl0_stream_eop;
    wire [7:0] ctrl0_stream_data;
    wire ctrl0_message_valid,ctrl0_message_ready;
    wire [207:0] ctrl0_message_body;
    wire [5:0] ctrl0_message_length;
    wire [31:0] ctrl0_frame_seq,ctrl0_expected_seq;
    wire [7:0] ctrl0_received_lane_id,rx0_lane_id;
    wire [63:0] ctrl0_received_session_id;
    wire ctrl0_new_session_hello;
    wire ctrl0_demux_error,ctrl0_frame_error,lane0_data_frame_error,ctrl0_frame_pulse;
    reg [31:0] lane0_expected_wire_sequence;
    reg [7:0] lane0_remote_lane_id,lane1_remote_lane_id;
    reg lane0_mapping_valid,lane1_mapping_valid;
    reg lane0_map_error,lane1_map_error;
    wire [7:0] lane0_expected_lane_id = DYNAMIC_LANE_MAP ?
        (lane0_mapping_valid ? lane0_remote_lane_id : 8'hff) : LANE0_ID[7:0];
    wire [7:0] lane1_expected_lane_id = DYNAMIC_LANE_MAP ?
        (lane1_mapping_valid ? lane1_remote_lane_id : 8'hff) : LANE1_ID[7:0];
    wire lane0_data_enable = bond_rst_n && lane0_rst_n &&
        (!DYNAMIC_LANE_MAP || lane0_mapping_valid);
    wire lane1_data_enable = bond_rst_n && lane1_rst_n &&
        (!DYNAMIC_LANE_MAP || lane1_mapping_valid);
    wire lane0_rx_reset_n = control_rst_n && lane0_rst_n;
    (* async_reg = "true" *) reg [1:0] lane0_active_sync;
    always @(posedge lane0_clk or negedge lane0_rx_reset_n)
        if(!lane0_rx_reset_n) lane0_active_sync<=0;
        else lane0_active_sync<={lane0_active_sync[0],session_active};
    wire lane0_relaxed = !lane0_active_sync[1];
    (* async_reg = "true" *) reg [1:0] lane0_epoch_sync;
    reg lane0_epoch_seen;
    wire lane0_epoch_pulse = lane0_epoch_sync[1] != lane0_epoch_seen;
    (* async_reg = "true" *) reg [1:0] lane0_flush_sync;
    reg lane0_flush_seen;
    wire lane0_flush_pulse = lane0_flush_sync[1] != lane0_flush_seen;
    wire lane0_control_reset = !control_rst_n || !lane0_rst_n || lane0_epoch_pulse || lane0_flush_pulse;
    wire [31:0] rx0_expected_frame;
    wire rx0_frame_pulse;
    wire data1_valid,data1_ready,data1_sop,data1_eop;
    wire [7:0] data1_data;
    wire ctrl1_stream_valid,ctrl1_stream_ready,ctrl1_stream_sop,ctrl1_stream_eop;
    wire [7:0] ctrl1_stream_data;
    wire ctrl1_message_valid,ctrl1_message_ready;
    wire [207:0] ctrl1_message_body;
    wire [5:0] ctrl1_message_length;
    wire [31:0] ctrl1_frame_seq,ctrl1_expected_seq;
    wire [7:0] ctrl1_received_lane_id,rx1_lane_id;
    wire [63:0] ctrl1_received_session_id;
    wire ctrl1_new_session_hello;
    wire ctrl1_demux_error,ctrl1_frame_error,lane1_data_frame_error,ctrl1_frame_pulse;
    reg [31:0] lane1_expected_wire_sequence;
    wire lane1_rx_reset_n = control_rst_n && lane1_rst_n;
    (* async_reg = "true" *) reg [1:0] lane1_active_sync;
    always @(posedge lane1_clk or negedge lane1_rx_reset_n)
        if(!lane1_rx_reset_n) lane1_active_sync<=0;
        else lane1_active_sync<={lane1_active_sync[0],session_active};
    wire lane1_relaxed = !lane1_active_sync[1];
    (* async_reg = "true" *) reg [1:0] lane1_epoch_sync;
    reg lane1_epoch_seen;
    wire lane1_epoch_pulse = lane1_epoch_sync[1] != lane1_epoch_seen;
    (* async_reg = "true" *) reg [1:0] lane1_flush_sync;
    reg lane1_flush_seen;
    wire lane1_flush_pulse = lane1_flush_sync[1] != lane1_flush_seen;
    wire lane1_control_reset = !control_rst_n || !lane1_rst_n || lane1_epoch_pulse || lane1_flush_pulse;
    wire [31:0] rx1_expected_frame;
    wire rx1_frame_pulse;

    generate
    if (RX_LANE_IMPL == 0) begin : byte_front
        bonded_wire_rx_demux demux0 (
            .clk(lane0_clk),.rst(lane0_control_reset),.relaxed(lane0_relaxed),.data_enable(lane0_data_enable),
            .in_valid(lane0_valid),.in_ready(lane0_ready),.in_data(lane0_data),
            .in_sop(lane0_sop),.in_eop(lane0_eop),
            .data_valid(data0_valid),.data_ready(data0_ready),.data_data(data0_data),
            .data_sop(data0_sop),.data_eop(data0_eop),
            .ctrl_valid(ctrl0_stream_valid),.ctrl_ready(ctrl0_stream_ready),.ctrl_data(ctrl0_stream_data),
            .ctrl_sop(ctrl0_stream_sop),.ctrl_eop(ctrl0_stream_eop),.frame_error(ctrl0_demux_error)
        );
        bonded_wire_rx_demux demux1 (
            .clk(lane1_clk),.rst(lane1_control_reset),.relaxed(lane1_relaxed),.data_enable(lane1_data_enable),
            .in_valid(lane1_valid),.in_ready(lane1_ready),.in_data(lane1_data),
            .in_sop(lane1_sop),.in_eop(lane1_eop),
            .data_valid(data1_valid),.data_ready(data1_ready),.data_data(data1_data),
            .data_sop(data1_sop),.data_eop(data1_eop),
            .ctrl_valid(ctrl1_stream_valid),.ctrl_ready(ctrl1_stream_ready),.ctrl_data(ctrl1_stream_data),
            .ctrl_sop(ctrl1_stream_sop),.ctrl_eop(ctrl1_stream_eop),.frame_error(ctrl1_demux_error)
        );

        // The DATA decoders lane0_decoder and lane1_decoder are instantiated with
        // the payload store, below.
        bonded_control_frame_rx #(.LANE_ID(LANE0_ID),.DYNAMIC_LANE_ID(1)) control_decoder0 (
            .clk(lane0_clk),.rst(lane0_control_reset),.relaxed(lane0_relaxed),.expected_session_id(expected_session_id),
            .expected_frame_sequence_override(lane0_expected_wire_sequence),
            .expected_lane_id(lane0_expected_lane_id),
            .in_valid(ctrl0_stream_valid),.in_ready(ctrl0_stream_ready),.in_data(ctrl0_stream_data),
            .in_sop(ctrl0_stream_sop),.in_eop(ctrl0_stream_eop),
            .ctrl_valid(ctrl0_message_valid),.ctrl_ready(ctrl0_message_ready),
            .ctrl_body(ctrl0_message_body),.ctrl_body_length(ctrl0_message_length),
            .received_frame_sequence(ctrl0_frame_seq),.received_lane_id(ctrl0_received_lane_id),
            .received_session_id(ctrl0_received_session_id),
            .new_session_hello_pulse(ctrl0_new_session_hello),
            .expected_frame_sequence(ctrl0_expected_seq),
            .frame_valid_pulse(ctrl0_frame_pulse),.frame_error(ctrl0_frame_error)
        );
        bonded_control_frame_rx #(.LANE_ID(LANE1_ID),.DYNAMIC_LANE_ID(1)) control_decoder1 (
            .clk(lane1_clk),.rst(lane1_control_reset),.relaxed(lane1_relaxed),.expected_session_id(expected_session_id),
            .expected_frame_sequence_override(lane1_expected_wire_sequence),
            .expected_lane_id(lane1_expected_lane_id),
            .in_valid(ctrl1_stream_valid),.in_ready(ctrl1_stream_ready),.in_data(ctrl1_stream_data),
            .in_sop(ctrl1_stream_sop),.in_eop(ctrl1_stream_eop),
            .ctrl_valid(ctrl1_message_valid),.ctrl_ready(ctrl1_message_ready),
            .ctrl_body(ctrl1_message_body),.ctrl_body_length(ctrl1_message_length),
            .received_frame_sequence(ctrl1_frame_seq),.received_lane_id(ctrl1_received_lane_id),
            .received_session_id(ctrl1_received_session_id),
            .new_session_hello_pulse(ctrl1_new_session_hello),
            .expected_frame_sequence(ctrl1_expected_seq),
            .frame_valid_pulse(ctrl1_frame_pulse),.frame_error(ctrl1_frame_error)
        );
    end else begin : word_front
        // The lane parsers (in the ring store, below) drive the CONTROL side.
        assign lane0_ready=1'b1; assign lane1_ready=1'b1;
    end
    endgenerate

    // Flush queued CONTROL messages on both sides of each asynchronous FIFO
    // when a new session epoch is observed. The lane-local reset pulses are
    // synchronized independently; the bonding-clock pulse clears the read side.
    reg bond_epoch_seen,bond_flush_seen;
    wire bond_epoch_pulse = session_rx_reset_toggle != bond_epoch_seen;
    wire bond_flush_pulse = session_rx_flush_toggle != bond_flush_seen;
    wire bond_control_reset = bond_epoch_pulse || bond_flush_pulse;
    // bonded_async_fifo must see both resets together. The lane-side pulses
    // come a few lane-clock cycles after the bonding-clock pulse (through
    // their synchronizers), and a CONTROL message written in between would
    // leave the write pointer behind the read pointer: the read side would
    // then deliver entries that were never written. Hold the read side in
    // reset well past the lane-side pulses.
    reg [3:0] bond_control_reset_hold;
    wire bond_control_rd_reset = bond_control_reset || bond_control_reset_hold!=0;    always @(posedge bond_clk or negedge control_rst_n) begin
        if(!control_rst_n) begin bond_epoch_seen<=1'b0;bond_flush_seen<=1'b0;bond_control_reset_hold<=0;end
        else begin
            if(bond_epoch_pulse) bond_epoch_seen<=session_rx_reset_toggle;
            if(bond_flush_pulse) bond_flush_seen<=session_rx_flush_toggle;
            if(bond_control_reset) bond_control_reset_hold<=4'hf;
            else if(bond_control_reset_hold!=0) bond_control_reset_hold<=bond_control_reset_hold-1'b1;
        end
    end

    wire [278:0] ctrl0_cdc_data,ctrl1_cdc_data;
    wire ctrl0_cdc_valid,ctrl1_cdc_valid,ctrl0_cdc_ready,ctrl1_cdc_ready;
    bonded_async_fifo #(.DATA_WIDTH(279),.DEPTH(FIFO_DEPTH)) control_cdc0 (
        .wr_clk(lane0_clk),.wr_rst_n(control_rst_n && lane0_rst_n && !lane0_epoch_pulse && !lane0_flush_pulse),
        .wr_valid(ctrl0_message_valid),.wr_ready(ctrl0_message_ready),
        .wr_data({1'b0,ctrl0_received_session_id,ctrl0_message_length,ctrl0_message_body}),
        .rd_clk(bond_clk),.rd_rst_n(control_rst_n && !bond_control_rd_reset),
        .rd_valid(ctrl0_cdc_valid),.rd_ready(ctrl0_cdc_ready),.rd_data(ctrl0_cdc_data)
    );
    bonded_async_fifo #(.DATA_WIDTH(279),.DEPTH(FIFO_DEPTH)) control_cdc1 (
        .wr_clk(lane1_clk),.wr_rst_n(control_rst_n && lane1_rst_n && !lane1_epoch_pulse && !lane1_flush_pulse),
        .wr_valid(ctrl1_message_valid),.wr_ready(ctrl1_message_ready),
        .wr_data({1'b1,ctrl1_received_session_id,ctrl1_message_length,ctrl1_message_body}),
        .rd_clk(bond_clk),.rd_rst_n(control_rst_n && !bond_control_rd_reset),
        .rd_valid(ctrl1_cdc_valid),.rd_ready(ctrl1_cdc_ready),.rd_data(ctrl1_cdc_data)
    );
    reg control_rr;
    wire select_ctrl1 = ctrl1_cdc_valid && (!ctrl0_cdc_valid || control_rr);
    assign ctrl_rx_valid = ctrl0_cdc_valid || ctrl1_cdc_valid;
    assign ctrl_rx_body = select_ctrl1 ? ctrl1_cdc_data[207:0] : ctrl0_cdc_data[207:0];
    assign ctrl_rx_body_length = select_ctrl1 ? ctrl1_cdc_data[213:208] : ctrl0_cdc_data[213:208];
    assign ctrl_rx_session_id = select_ctrl1 ? ctrl1_cdc_data[277:214] : ctrl0_cdc_data[277:214];
    assign ctrl_rx_lane = select_ctrl1 ? ctrl1_cdc_data[278] : ctrl0_cdc_data[278];
    assign ctrl0_cdc_ready = ctrl_rx_valid && !select_ctrl1 && ctrl_rx_ready;
    assign ctrl1_cdc_ready = ctrl_rx_valid && select_ctrl1 && ctrl_rx_ready;
    always @(posedge bond_clk) begin
        if(!control_rst_n) control_rr<=0;
        else if(ctrl_rx_valid && ctrl_rx_ready) control_rr<=~select_ctrl1;
    end

    always @(posedge lane0_clk or negedge lane0_rx_reset_n) begin
        if(!lane0_rx_reset_n) begin
            lane0_epoch_sync<=0;lane0_epoch_seen<=0;
            lane0_flush_sync<=0;lane0_flush_seen<=0;
            lane0_expected_wire_sequence<=0;
            lane0_remote_lane_id<=LANE0_ID[7:0];
            lane0_mapping_valid<=!DYNAMIC_LANE_MAP;
            lane0_map_error<=1'b0;
        end else begin
            lane0_epoch_sync<={lane0_epoch_sync[0],session_rx_reset_toggle};
            lane0_flush_sync<={lane0_flush_sync[0],session_rx_flush_toggle};
            if(lane0_epoch_pulse) lane0_epoch_seen<=lane0_epoch_sync[1];
            if(lane0_flush_pulse) lane0_flush_seen<=lane0_flush_sync[1];
            if(lane0_epoch_pulse) lane0_expected_wire_sequence<=0;
            else if(rx0_frame_pulse) lane0_expected_wire_sequence<=lane0_expected_wire_sequence+1'b1;
            else if(ctrl0_frame_pulse) begin
                if(ctrl0_new_session_hello)
                    lane0_expected_wire_sequence<=ctrl0_frame_seq+1'b1;
                else lane0_expected_wire_sequence<=lane0_expected_wire_sequence+1'b1;
            end
            if(DYNAMIC_LANE_MAP && ctrl0_message_valid && ctrl0_message_ready) begin
                if(!lane0_mapping_valid) begin
                    lane0_remote_lane_id<=ctrl0_received_lane_id;
                    lane0_mapping_valid<=1'b1;
                end else if(ctrl0_received_lane_id!=lane0_remote_lane_id)
                    lane0_map_error<=1'b1;
            end
        end
    end
    always @(posedge lane1_clk or negedge lane1_rx_reset_n) begin
        if(!lane1_rx_reset_n) begin
            lane1_epoch_sync<=0;lane1_epoch_seen<=0;
            lane1_flush_sync<=0;lane1_flush_seen<=0;
            lane1_expected_wire_sequence<=0;
            lane1_remote_lane_id<=LANE1_ID[7:0];
            lane1_mapping_valid<=!DYNAMIC_LANE_MAP;
            lane1_map_error<=1'b0;
        end else begin
            lane1_epoch_sync<={lane1_epoch_sync[0],session_rx_reset_toggle};
            lane1_flush_sync<={lane1_flush_sync[0],session_rx_flush_toggle};
            if(lane1_epoch_pulse) lane1_epoch_seen<=lane1_epoch_sync[1];
            if(lane1_flush_pulse) lane1_flush_seen<=lane1_flush_sync[1];
            if(lane1_epoch_pulse) lane1_expected_wire_sequence<=0;
            else if(rx1_frame_pulse) lane1_expected_wire_sequence<=lane1_expected_wire_sequence+1'b1;
            else if(ctrl1_frame_pulse) begin
                if(ctrl1_new_session_hello)
                    lane1_expected_wire_sequence<=ctrl1_frame_seq+1'b1;
                else lane1_expected_wire_sequence<=lane1_expected_wire_sequence+1'b1;
            end
            if(DYNAMIC_LANE_MAP && ctrl1_message_valid && ctrl1_message_ready) begin
                if(!lane1_mapping_valid) begin
                    lane1_remote_lane_id<=ctrl1_received_lane_id;
                    lane1_mapping_valid<=1'b1;
                end else if(ctrl1_received_lane_id!=lane1_remote_lane_id)
                    lane1_map_error<=1'b1;
            end
        end
    end

    // Mapping values are static once learned in their recovered-clock
    // domains. Synchronize them into the bonding clock to reject a peer that
    // advertises one TX lane ID on both physical paths. VALID and the ID bits
    // of a lane change together (learning, or a lane RX reset that restores
    // the defaults) but cross through independent synchronizers, so a sample
    // can mix old and new values: with crossed cables (lane 0 learns ID 1,
    // lane 1 learns ID 0), a lane reset seen as "still valid, ID back to its
    // default" looks like a duplicate. Compare only mappings that have been
    // stable for MAP_STABLE_SAMPLES bonding-clock samples, and clear the
    // verdict when a lane relearns its mapping, so that a transient never
    // latches an error that only a reset of the bonding domain would clear.
    localparam integer MAP_STABLE_SAMPLES = 3;
    (* async_reg = "true" *) reg [1:0] lane_map_valid_sync1,lane_map_valid_sync2;
    (* async_reg = "true" *) reg [7:0] lane0_remote_id_sync1,lane0_remote_id_sync2;
    (* async_reg = "true" *) reg [7:0] lane1_remote_id_sync1,lane1_remote_id_sync2;
    reg [1:0] lane_map_valid_prev;
    reg [7:0] lane0_remote_id_prev,lane1_remote_id_prev;
    reg [1:0] lane_map_stable_count;
    reg duplicate_remote_lane_id;
    wire lane_map_sample_unchanged = lane_map_valid_sync2==lane_map_valid_prev &&
        lane0_remote_id_sync2==lane0_remote_id_prev && lane1_remote_id_sync2==lane1_remote_id_prev;
    always @(posedge bond_clk or negedge control_rst_n) begin
        if(!control_rst_n) begin
            lane_map_valid_sync1<=0;lane_map_valid_sync2<=0;
            lane0_remote_id_sync1<=0;lane0_remote_id_sync2<=0;
            lane1_remote_id_sync1<=0;lane1_remote_id_sync2<=0;
            lane_map_valid_prev<=0;lane0_remote_id_prev<=0;lane1_remote_id_prev<=0;
            lane_map_stable_count<=0;
            duplicate_remote_lane_id<=1'b0;
        end else begin
            lane_map_valid_sync1<={lane1_mapping_valid,lane0_mapping_valid};
            lane_map_valid_sync2<=lane_map_valid_sync1;
            lane0_remote_id_sync1<=lane0_remote_lane_id;
            lane0_remote_id_sync2<=lane0_remote_id_sync1;
            lane1_remote_id_sync1<=lane1_remote_lane_id;
            lane1_remote_id_sync2<=lane1_remote_id_sync1;
            lane_map_valid_prev<=lane_map_valid_sync2;
            lane0_remote_id_prev<=lane0_remote_id_sync2;
            lane1_remote_id_prev<=lane1_remote_id_sync2;
            if(!lane_map_sample_unchanged) lane_map_stable_count<=0;
            else if(lane_map_stable_count!=MAP_STABLE_SAMPLES-1)
                lane_map_stable_count<=lane_map_stable_count+1'b1;
            if(lane_map_valid_sync2!=2'b11)
                duplicate_remote_lane_id<=1'b0;
            else if(DYNAMIC_LANE_MAP && lane_map_sample_unchanged &&
                    lane_map_stable_count==MAP_STABLE_SAMPLES-1 &&
                    lane0_remote_id_sync2==lane1_remote_id_sync2)
                duplicate_remote_lane_id<=1'b1;
        end
    end

    assign lane0_frame_error = lane0_data_frame_error | ctrl0_demux_error | ctrl0_frame_error |
                               lane0_map_error | duplicate_remote_lane_id;
    assign lane1_frame_error = lane1_data_frame_error | ctrl1_demux_error | ctrl1_frame_error |
                               lane1_map_error | duplicate_remote_lane_id;
    assign debug_rx_error_sources = {duplicate_remote_lane_id,
        lane1_map_error, ctrl1_frame_error, ctrl1_demux_error, lane1_data_frame_error,
        lane0_map_error, ctrl0_frame_error, ctrl0_demux_error, lane0_data_frame_error};

    wire packet_accept_valid, packet_consume_valid;
    wire [15:0] packet_accept_bytes, packet_consume_bytes;
    wire [63:0] tx_reserved_bytes, rx_accepted_bytes, rx_consumed_bytes;
    wire [31:0] tx_reserved_packets, rx_accepted_packets, rx_consumed_packets;
    wire rx_accept_ready;
    wire [31:0] expected_packet_sequence;

    bonded_credit_manager #(
        .INITIAL_RX_BYTES(CREDIT_BYTES),
        .INITIAL_RX_PACKETS(CREDIT_PACKETS)
    ) credit_accounting (
        .clk(bond_clk), .rst(!bond_rst_n),
        .tx_reserve_valid(1'b0), .tx_reserve_bytes(16'd0), .tx_reserve_ready(),
        .remote_byte_limit(64'hffff_ffff_ffff_ffff),
        .remote_packet_limit(32'hffff_ffff),
        .tx_reserved_bytes(tx_reserved_bytes), .tx_reserved_packets(tx_reserved_packets),
        .rx_accept_valid(packet_accept_valid), .rx_accept_bytes(packet_accept_bytes),
        .rx_accept_ready(rx_accept_ready),
        .rx_consume_valid(packet_consume_valid), .rx_consume_bytes(packet_consume_bytes),
        .rx_accepted_bytes(rx_accepted_bytes), .rx_accepted_packets(rx_accepted_packets),
        .rx_consumed_bytes(rx_consumed_bytes), .rx_consumed_packets(rx_consumed_packets),
        .local_byte_limit(local_byte_limit), .local_packet_limit(local_packet_limit),
        .credit_error(credit_error)
    );

    generate
    if (RX_STORE_IMPL == 0) begin : legacy_store
        assign out_word_valid = 1'b0;
        assign out_word_data = 32'd0;
        assign out_word_keep = 4'd0;
        assign out_word_sop = 1'b0;
        assign out_word_eop = 1'b0;
        assign out_word_packet_sequence = 32'd0;
        wire rx0_valid, rx0_ready, rx0_sop, rx0_eop;
        wire [7:0] rx0_data;
        wire [31:0] rx0_packet_seq, rx0_frame_seq;
        wire rx1_valid, rx1_ready, rx1_sop, rx1_eop;
        wire [7:0] rx1_data;
        wire [31:0] rx1_packet_seq, rx1_frame_seq;

        bonded_wire_rx_lane #(.LANE_ID(LANE0_ID),.MAX_PAYLOAD(MAX_PACKET_BYTES),.DYNAMIC_LANE_ID(1)) lane0_decoder (
            .clk(lane0_clk), .rst(!bond_rst_n || !lane0_rst_n), .relaxed(lane0_relaxed),
            .expected_session_id(expected_session_id),.expected_frame_sequence_override(lane0_expected_wire_sequence),
            .expected_lane_id(lane0_expected_lane_id),
            .in_valid(data0_valid), .in_ready(data0_ready), .in_data(data0_data),
            .in_sop(data0_sop), .in_eop(data0_eop),
            .out_valid(rx0_valid), .out_ready(rx0_ready), .out_data(rx0_data),
            .out_sop(rx0_sop), .out_eop(rx0_eop),
            .out_packet_sequence(rx0_packet_seq), .out_frame_sequence(rx0_frame_seq),.out_lane_id(rx0_lane_id),
            .expected_frame_sequence(rx0_expected_frame),
            .frame_error(lane0_data_frame_error), .frame_valid_pulse(rx0_frame_pulse)
        );
        bonded_wire_rx_lane #(.LANE_ID(LANE1_ID),.MAX_PAYLOAD(MAX_PACKET_BYTES),.DYNAMIC_LANE_ID(1)) lane1_decoder (
            .clk(lane1_clk), .rst(!bond_rst_n || !lane1_rst_n), .relaxed(lane1_relaxed),
            .expected_session_id(expected_session_id),.expected_frame_sequence_override(lane1_expected_wire_sequence),
            .expected_lane_id(lane1_expected_lane_id),
            .in_valid(data1_valid), .in_ready(data1_ready), .in_data(data1_data),
            .in_sop(data1_sop), .in_eop(data1_eop),
            .out_valid(rx1_valid), .out_ready(rx1_ready), .out_data(rx1_data),
            .out_sop(rx1_sop), .out_eop(rx1_eop),
            .out_packet_sequence(rx1_packet_seq), .out_frame_sequence(rx1_frame_seq),.out_lane_id(rx1_lane_id),
            .expected_frame_sequence(rx1_expected_frame),
            .frame_error(lane1_data_frame_error), .frame_valid_pulse(rx1_frame_pulse)
        );

        wire cdc0_valid, cdc0_ready, cdc1_valid, cdc1_ready;
        wire [CDC_WIDTH-1:0] cdc0_data, cdc1_data;
        bonded_two_lane_cdc #(.DATA_WIDTH(CDC_WIDTH),.FIFO_DEPTH(FIFO_DEPTH)) lane_cdc (
            .bond_rst_n(bond_rst_n),
            .lane0_clk(lane0_clk), .lane0_rst_n(lane0_rst_n),
            .lane0_valid(rx0_valid), .lane0_ready(rx0_ready),
            .lane0_data({rx0_packet_seq,rx0_eop,rx0_sop,rx0_data}),
            .lane1_clk(lane1_clk), .lane1_rst_n(lane1_rst_n),
            .lane1_valid(rx1_valid), .lane1_ready(rx1_ready),
            .lane1_data({rx1_packet_seq,rx1_eop,rx1_sop,rx1_data}),
            .bond_clk(bond_clk),
            .bond_lane0_valid(cdc0_valid), .bond_lane0_ready(cdc0_ready), .bond_lane0_data(cdc0_data),
            .bond_lane1_valid(cdc1_valid), .bond_lane1_ready(cdc1_ready), .bond_lane1_data(cdc1_data)
        );

        wire [1:0] reorder_valid = {cdc1_valid,cdc0_valid};
        wire [1:0] reorder_ready;
        wire [15:0] reorder_data = {cdc1_data[7:0],cdc0_data[7:0]};
        wire [1:0] reorder_sop = {cdc1_data[8],cdc0_data[8]};
        wire [1:0] reorder_eop = {cdc1_data[9],cdc0_data[9]};
        wire [63:0] reorder_sequence = {cdc1_data[41:10],cdc0_data[41:10]};

        assign cdc0_ready = reorder_ready[0];
        assign cdc1_ready = reorder_ready[1];

        bonded_packet_rx #(
            .LANE_COUNT(2), .WINDOW_SIZE(REORDER_WINDOW),
            .MAX_PACKET_BYTES(MAX_PACKET_BYTES)
        ) packet_reorder (
            .clk(bond_clk), .rst(!bond_rst_n),
            .lane_valid(reorder_valid), .lane_ready(reorder_ready),
            .lane_data(reorder_data), .lane_sop(reorder_sop), .lane_eop(reorder_eop),
            .lane_packet_sequence(reorder_sequence),
            .out_valid(out_valid), .out_ready(out_ready), .out_data(out_data),
            .out_sop(out_sop), .out_eop(out_eop),
            .out_packet_sequence(out_packet_sequence),
            .expected_packet_sequence(expected_packet_sequence), .packet_error(packet_error),
            .packet_accept_valid(packet_accept_valid), .packet_accept_bytes(packet_accept_bytes),
            .packet_consume_valid(packet_consume_valid), .packet_consume_bytes(packet_consume_bytes)
        );
    end else begin : ring_store
        // Decoder, packer and both sides of a ring share one reset, as the
        // decoder and its asynchronous FIFO do in the other store. The merge
        // is reset by bond_rst_n alone: whoever resets a lane must also
        // assert bond_rst_n, as bonded_two_lane_endpoint does (a lane reset
        // drops its session gate), because the descriptors the merge holds
        // are void once a ring is reset.
        wire lane0_store_rst_n = bond_rst_n && lane0_rst_n;
        wire lane1_store_rst_n = bond_rst_n && lane1_rst_n;

        wire pl0_clear, pl0_valid, pl0_last, pl0_empty;
        wire [15:0] pl0_data;
        wire [1:0] pl0_keep;
        wire ring0_wr_en, ring0_abort, ring0_commit, ring0_commit_ready;
        wire [31:0] ring0_wr_data;
        wire [44:0] ring0_desc;
        wire desc0_valid, desc0_ready, ring0_rd_en;
        wire [44:0] desc0_data;
        wire [31:0] ring0_rd_data;

        wire pl1_clear, pl1_valid, pl1_last, pl1_empty;
        wire [15:0] pl1_data;
        wire [1:0] pl1_keep;
        wire ring1_wr_en, ring1_abort, ring1_commit, ring1_commit_ready;
        wire [31:0] ring1_wr_data;
        wire [44:0] ring1_desc;
        wire desc1_valid, desc1_ready, ring1_rd_en;
        wire [44:0] desc1_data;
        wire [31:0] ring1_rd_data;

        if (RX_LANE_IMPL == 0) begin : lane0_byte_decoder
            wire [7:0] pl0_data_byte;
            assign pl0_data = {8'h00, pl0_data_byte};
            assign pl0_keep = 2'b01;
            bonded_wire_rx_lane_store #(.LANE_ID(LANE0_ID),.MAX_PAYLOAD(MAX_PACKET_BYTES),.DYNAMIC_LANE_ID(1)) lane0_decoder (
                .clk(lane0_clk), .rst(!lane0_store_rst_n), .relaxed(lane0_relaxed),
                .expected_session_id(expected_session_id),.expected_frame_sequence_override(lane0_expected_wire_sequence),
                .expected_lane_id(lane0_expected_lane_id),
                .in_valid(data0_valid), .in_ready(data0_ready), .in_data(data0_data),
                .in_sop(data0_sop), .in_eop(data0_eop),
                .out_lane_id(rx0_lane_id), .expected_frame_sequence(rx0_expected_frame),
                .frame_error(lane0_data_frame_error), .frame_valid_pulse(rx0_frame_pulse),
                .pl_clear(pl0_clear), .pl_valid(pl0_valid), .pl_data(pl0_data_byte),
                .pl_last(pl0_last), .pl_empty(pl0_empty),
                .ring_abort(ring0_abort), .ring_commit(ring0_commit), .ring_desc(ring0_desc),
                .ring_commit_ready(ring0_commit_ready)
            );
        end else begin : lane0_word_parser
            bonded_lane_rx_parser #(.LANE_ID(LANE0_ID),.MAX_PAYLOAD(MAX_PACKET_BYTES),.DYNAMIC_LANE_ID(1)) lane0_parser (
                .clk(lane0_clk), .rst(lane0_control_reset), .data_rst(!lane0_store_rst_n),
                .relaxed(lane0_relaxed), .data_enable(lane0_data_enable),
                .expected_session_id(expected_session_id),
                .expected_frame_sequence_override(lane0_expected_wire_sequence),
                .expected_lane_id(lane0_expected_lane_id),
                .in_valid(lane0_word_valid), .in_sop(lane0_word_sop),
                .in_keep(lane0_word_keep), .in_data(lane0_word_data),
                .framing_error(ctrl0_demux_error),
                .data_frame_error(lane0_data_frame_error), .data_frame_pulse(rx0_frame_pulse),
                .data_lane_id(rx0_lane_id),
                .pl_clear(pl0_clear), .pl_valid(pl0_valid), .pl_data(pl0_data), .pl_keep(pl0_keep),
                .pl_last(pl0_last), .pl_empty(pl0_empty),
                .ring_abort(ring0_abort), .ring_commit(ring0_commit), .ring_desc(ring0_desc),
                .ring_commit_ready(ring0_commit_ready),
                .ctrl_valid(ctrl0_message_valid), .ctrl_ready(ctrl0_message_ready),
                .ctrl_body(ctrl0_message_body), .ctrl_body_length(ctrl0_message_length),
                .received_frame_sequence(ctrl0_frame_seq), .received_lane_id(ctrl0_received_lane_id),
                .received_session_id(ctrl0_received_session_id),
                .new_session_hello_pulse(ctrl0_new_session_hello),
                .ctrl_frame_pulse(ctrl0_frame_pulse), .ctrl_frame_error(ctrl0_frame_error)
            );
        end
        bonded_rx_payload_packer lane0_packer (
            .clk(lane0_clk), .rst(!lane0_store_rst_n), .clear(pl0_clear),
            .in_valid(pl0_valid), .in_data(pl0_data), .in_keep(pl0_keep),
            .in_last(pl0_last), .in_empty(pl0_empty),
            .wr_en(ring0_wr_en), .wr_data(ring0_wr_data)
        );
        bonded_packet_ring #(.DATA_WIDTH(32),.RING_WORDS(RX_STORE_WORDS),.DESC_WIDTH(45)) lane0_ring (
            .wr_clk(lane0_clk), .wr_rst_n(lane0_store_rst_n),
            .wr_en(ring0_wr_en), .wr_data(ring0_wr_data),
            .wr_abort(ring0_abort), .wr_commit(ring0_commit), .wr_desc(ring0_desc),
            .wr_commit_ready(ring0_commit_ready), .wr_overflowed(),
            .rd_clk(bond_clk), .rd_rst_n(lane0_store_rst_n),
            .rd_en(ring0_rd_en), .rd_data(ring0_rd_data),
            .desc_valid(desc0_valid), .desc_ready(desc0_ready), .desc_data(desc0_data)
        );

        if (RX_LANE_IMPL == 0) begin : lane1_byte_decoder
            wire [7:0] pl1_data_byte;
            assign pl1_data = {8'h00, pl1_data_byte};
            assign pl1_keep = 2'b01;
            bonded_wire_rx_lane_store #(.LANE_ID(LANE1_ID),.MAX_PAYLOAD(MAX_PACKET_BYTES),.DYNAMIC_LANE_ID(1)) lane1_decoder (
                .clk(lane1_clk), .rst(!lane1_store_rst_n), .relaxed(lane1_relaxed),
                .expected_session_id(expected_session_id),.expected_frame_sequence_override(lane1_expected_wire_sequence),
                .expected_lane_id(lane1_expected_lane_id),
                .in_valid(data1_valid), .in_ready(data1_ready), .in_data(data1_data),
                .in_sop(data1_sop), .in_eop(data1_eop),
                .out_lane_id(rx1_lane_id), .expected_frame_sequence(rx1_expected_frame),
                .frame_error(lane1_data_frame_error), .frame_valid_pulse(rx1_frame_pulse),
                .pl_clear(pl1_clear), .pl_valid(pl1_valid), .pl_data(pl1_data_byte),
                .pl_last(pl1_last), .pl_empty(pl1_empty),
                .ring_abort(ring1_abort), .ring_commit(ring1_commit), .ring_desc(ring1_desc),
                .ring_commit_ready(ring1_commit_ready)
            );
        end else begin : lane1_word_parser
            bonded_lane_rx_parser #(.LANE_ID(LANE1_ID),.MAX_PAYLOAD(MAX_PACKET_BYTES),.DYNAMIC_LANE_ID(1)) lane1_parser (
                .clk(lane1_clk), .rst(lane1_control_reset), .data_rst(!lane1_store_rst_n),
                .relaxed(lane1_relaxed), .data_enable(lane1_data_enable),
                .expected_session_id(expected_session_id),
                .expected_frame_sequence_override(lane1_expected_wire_sequence),
                .expected_lane_id(lane1_expected_lane_id),
                .in_valid(lane1_word_valid), .in_sop(lane1_word_sop),
                .in_keep(lane1_word_keep), .in_data(lane1_word_data),
                .framing_error(ctrl1_demux_error),
                .data_frame_error(lane1_data_frame_error), .data_frame_pulse(rx1_frame_pulse),
                .data_lane_id(rx1_lane_id),
                .pl_clear(pl1_clear), .pl_valid(pl1_valid), .pl_data(pl1_data), .pl_keep(pl1_keep),
                .pl_last(pl1_last), .pl_empty(pl1_empty),
                .ring_abort(ring1_abort), .ring_commit(ring1_commit), .ring_desc(ring1_desc),
                .ring_commit_ready(ring1_commit_ready),
                .ctrl_valid(ctrl1_message_valid), .ctrl_ready(ctrl1_message_ready),
                .ctrl_body(ctrl1_message_body), .ctrl_body_length(ctrl1_message_length),
                .received_frame_sequence(ctrl1_frame_seq), .received_lane_id(ctrl1_received_lane_id),
                .received_session_id(ctrl1_received_session_id),
                .new_session_hello_pulse(ctrl1_new_session_hello),
                .ctrl_frame_pulse(ctrl1_frame_pulse), .ctrl_frame_error(ctrl1_frame_error)
            );
        end
        bonded_rx_payload_packer lane1_packer (
            .clk(lane1_clk), .rst(!lane1_store_rst_n), .clear(pl1_clear),
            .in_valid(pl1_valid), .in_data(pl1_data), .in_keep(pl1_keep),
            .in_last(pl1_last), .in_empty(pl1_empty),
            .wr_en(ring1_wr_en), .wr_data(ring1_wr_data)
        );
        bonded_packet_ring #(.DATA_WIDTH(32),.RING_WORDS(RX_STORE_WORDS),.DESC_WIDTH(45)) lane1_ring (
            .wr_clk(lane1_clk), .wr_rst_n(lane1_store_rst_n),
            .wr_en(ring1_wr_en), .wr_data(ring1_wr_data),
            .wr_abort(ring1_abort), .wr_commit(ring1_commit), .wr_desc(ring1_desc),
            .wr_commit_ready(ring1_commit_ready), .wr_overflowed(),
            .rd_clk(bond_clk), .rd_rst_n(lane1_store_rst_n),
            .rd_en(ring1_rd_en), .rd_data(ring1_rd_data),
            .desc_valid(desc1_valid), .desc_ready(desc1_ready), .desc_data(desc1_data)
        );

        wire word_valid, word_ready, word_sop, word_eop;
        wire [31:0] word_data, word_packet_sequence;
        wire [3:0] word_keep;
        wire [12:0] word_packet_bytes, out_packet_bytes;
        wire [7:0] packet_error_cause;
        bonded_packet_rx_merge #(
            .MAX_PACKET_BYTES(MAX_PACKET_BYTES), .RX_CREDIT_PACKETS(RX_CREDIT_PACKETS),
            .RX_DESC_QUEUE_DEPTH(RX_DESC_QUEUE_DEPTH),
            .RX_GAP_TIMEOUT_CYCLES(RX_GAP_TIMEOUT_CYCLES)
        ) packet_merge (
            .clk(bond_clk), .rst(!bond_rst_n),
            .lane0_desc_valid(desc0_valid), .lane0_desc_ready(desc0_ready), .lane0_desc_data(desc0_data),
            .lane0_ring_rd_en(ring0_rd_en), .lane0_ring_rd_data(ring0_rd_data),
            .lane1_desc_valid(desc1_valid), .lane1_desc_ready(desc1_ready), .lane1_desc_data(desc1_data),
            .lane1_ring_rd_en(ring1_rd_en), .lane1_ring_rd_data(ring1_rd_data),
            .out_valid(word_valid), .out_ready(word_ready), .out_data(word_data),
            .out_keep(word_keep), .out_sop(word_sop), .out_eop(word_eop),
            .out_packet_sequence(word_packet_sequence), .out_packet_bytes(word_packet_bytes),
            .expected_packet_sequence(expected_packet_sequence), .packet_error(packet_error),
            .packet_accept_valid(packet_accept_valid), .packet_accept_bytes(packet_accept_bytes),
            .packet_error_cause(packet_error_cause)
        );
        if (APP_RX_WIDTH == 32) begin : word_port
            assign out_word_valid = word_valid;
            assign word_ready = out_word_ready;
            assign out_word_data = word_data;
            assign out_word_keep = word_keep;
            assign out_word_sop = word_sop;
            assign out_word_eop = word_eop;
            assign out_word_packet_sequence = word_packet_sequence;
            assign out_valid = 1'b0;
            assign out_data = 8'd0;
            assign out_sop = 1'b0;
            assign out_eop = 1'b0;
            assign out_packet_sequence = 32'd0;
            // The grant returns when the application takes the last word.
            assign packet_consume_valid = word_valid && word_ready && word_eop;
            assign packet_consume_bytes = {3'b000, word_packet_bytes};
        end else begin : byte_port
            assign out_word_valid = 1'b0;
            assign out_word_data = 32'd0;
            assign out_word_keep = 4'd0;
            assign out_word_sop = 1'b0;
            assign out_word_eop = 1'b0;
            assign out_word_packet_sequence = 32'd0;
            bonded_word_to_byte_out byte_out (
                .clk(bond_clk), .rst(!bond_rst_n),
                .in_valid(word_valid), .in_ready(word_ready), .in_data(word_data),
                .in_keep(word_keep), .in_sop(word_sop), .in_eop(word_eop),
                .in_packet_sequence(word_packet_sequence), .in_packet_bytes(word_packet_bytes),
                .out_valid(out_valid), .out_ready(out_ready), .out_data(out_data),
                .out_sop(out_sop), .out_eop(out_eop),
                .out_packet_sequence(out_packet_sequence), .out_packet_bytes(out_packet_bytes)
            );
            // The grant returns when the application takes the last byte,
            // as with the slot store.
            assign packet_consume_valid = out_valid && out_ready && out_eop;
            assign packet_consume_bytes = {3'b000, out_packet_bytes};
        end
    end
    endgenerate
endmodule
