// SPDX-License-Identifier: BSD-2-Clause
// Board- and SoC-neutral full-duplex bonded endpoint.
// TX and RX use independent lane clocks; a physical adapter connects each
// TX byte stream to its peer's corresponding RX byte stream.
module bonded_two_lane_endpoint #(
    parameter integer DATA_WIDTH = 32,
    parameter integer KEEP_WIDTH = DATA_WIDTH/8,
    parameter integer TX_FIFO_DEPTH = 64,
    parameter integer RX_FIFO_DEPTH = 64,
    parameter integer REORDER_WINDOW = 4,
    parameter integer MAX_PACKET_BYTES = 4096,
    parameter integer LANE0_ID = 0,
    parameter integer LANE1_ID = 1,
    parameter integer DYNAMIC_LANE_MAP = 0,
    // DATA pacing (see bonded_two_lane_tx); TX_RATE_NUM = 0 disables it.
    parameter integer TX_RATE_NUM = 0,
    parameter integer TX_RATE_DEN = 1,
    parameter integer TX_RATE_BURST_BYTES = 64,
    parameter integer TX_RATE_PACKET_OVERHEAD_BYTES = 0,
    // TX lane-clock packet FIFO (beats, 0 = none) and lane choice (see bonded_two_lane_tx).
    parameter integer TX_LANE_PREFETCH = 0,
    parameter integer TX_LANE_FIFO_BEATS = 0,
    parameter integer LANE_POLICY = 0,
    parameter integer LANE_POLICY_OVERHEAD_BYTES = 32,
    // RX payload store (see bonded_two_lane_rx); 0 is the slot store, 1 the
    // per-lane packet rings, which the other RX_* parameters size.
    parameter integer RX_STORE_IMPL = 0,
    // RX lane front end (see bonded_two_lane_rx): 0 = framed byte streams
    // (lane*_rx_*), 1 = PHY words (lane*_rx_word_*).
    parameter integer RX_LANE_IMPL = 0,
    parameter integer APP_RX_WIDTH = 8,
    parameter integer RX_STORE_WORDS = REORDER_WINDOW * ((MAX_PACKET_BYTES + 3) / 4),
    parameter integer RX_CREDIT_PACKETS = REORDER_WINDOW,
    parameter integer RX_CREDIT_BYTES = REORDER_WINDOW * MAX_PACKET_BYTES,
    parameter integer RX_DESC_QUEUE_DEPTH = 16,
    parameter integer RX_GAP_TIMEOUT_CYCLES = 1000000
) (
    input wire bond_clk,
    input wire bond_rst_n,
    input wire control_tx_rst_n,
    input wire session_rx_reset_toggle,
    input wire session_rx_flush_toggle,
    input wire [63:0] tx_session_id,
    input wire [63:0] rx_expected_session_id,
    input wire [63:0] remote_byte_limit,
    input wire [31:0] remote_packet_limit,
    input wire ctrl_tx_valid, output wire ctrl_tx_ready,
    input wire [207:0] ctrl_tx_body, input wire [5:0] ctrl_tx_body_length,
    input wire session_established,
    output wire session_active,
    // Cumulative receive grants to advertise to the peer in CREDIT frames.
    output wire [63:0] local_byte_limit,
    output wire [31:0] local_packet_limit,
    output wire rx_credit_error,
    output wire ctrl_rx_valid, input wire ctrl_rx_ready,
    output wire [207:0] ctrl_rx_body, output wire [5:0] ctrl_rx_body_length,
    output wire [63:0] ctrl_rx_session_id,
    output wire ctrl_rx_lane,

    // Logical application transmit interface (packet stream).
    input wire tx_valid, output wire tx_ready,
    input wire [DATA_WIDTH-1:0] tx_data,
    input wire [KEEP_WIDTH-1:0] tx_keep,
    input wire tx_sop, input wire tx_eop,

    // Logical application receive interface (ordered byte stream).
    output wire rx_valid, input wire rx_ready,
    output wire [7:0] rx_data,
    output wire rx_sop, output wire rx_eop,
    output wire [31:0] rx_packet_sequence,
    // 32-bit application RX port (APP_RX_WIDTH = 32, see bonded_two_lane_rx).
    output wire rx_word_valid, input wire rx_word_ready,
    output wire [31:0] rx_word_data, output wire [3:0] rx_word_keep,
    output wire rx_word_sop, output wire rx_word_eop,
    output wire [31:0] rx_word_packet_sequence,

    // Physical lane 0 transmit byte stream.
    input wire lane0_tx_clk, input wire lane0_tx_rst_n,
    output wire lane0_tx_valid, input wire lane0_tx_ready,
    output wire [7:0] lane0_tx_data,
    output wire lane0_tx_sop, output wire lane0_tx_eop,

    // Physical lane 1 transmit byte stream.
    input wire lane1_tx_clk, input wire lane1_tx_rst_n,
    output wire lane1_tx_valid, input wire lane1_tx_ready,
    output wire [7:0] lane1_tx_data,
    output wire lane1_tx_sop, output wire lane1_tx_eop,

    // Physical lane 0 receive byte stream.
    input wire lane0_rx_clk, input wire lane0_rx_rst_n,
    input wire lane0_rx_valid, output wire lane0_rx_ready,
    input wire [7:0] lane0_rx_data,
    input wire lane0_rx_sop, input wire lane0_rx_eop,

    // Physical lane 1 receive byte stream.
    input wire lane1_rx_clk, input wire lane1_rx_rst_n,
    input wire lane1_rx_valid, output wire lane1_rx_ready,
    input wire [7:0] lane1_rx_data,
    input wire lane1_rx_sop, input wire lane1_rx_eop,
    // PHY words of each lane (RX_LANE_IMPL=1), in its RX clock.
    input wire lane0_rx_word_valid, input wire lane0_rx_word_sop,
    input wire [1:0] lane0_rx_word_keep, input wire [15:0] lane0_rx_word_data,
    input wire lane1_rx_word_valid, input wire lane1_rx_word_sop,
    input wire [1:0] lane1_rx_word_keep, input wire [15:0] lane1_rx_word_data,

    // Diagnostics. These are sticky/error indications from the datapaths.
    output wire tx_packet_error,
    output wire lane0_tx_frame_error, output wire lane1_tx_frame_error,
    output wire lane0_rx_frame_error, output wire lane1_rx_frame_error,
    output wire rx_packet_error,
    output wire [31:0] lane0_tx_frame_sequence,
    output wire [31:0] lane1_tx_frame_sequence,
    // Individual RX frame error sources (see bonded_two_lane_rx).
    output wire [8:0] debug_rx_error_sources
);
    bonded_session_gate session_gate (
        .bond_clk(bond_clk), .bond_rst_n(bond_rst_n),
        .session_established(session_established),
        .lane0_tx_rst_n(lane0_tx_rst_n), .lane1_tx_rst_n(lane1_tx_rst_n),
        .lane0_rx_rst_n(lane0_rx_rst_n), .lane1_rx_rst_n(lane1_rx_rst_n),
        .session_active(session_active)
    );

    // A loss/reset of any physical direction drops session_active. Feed that
    // condition back into both datapaths so all packet, reorder and FIFO state
    // is flushed as one session, not left partially alive per lane.
    wire datapath_rst_n = bond_rst_n && session_active;
    wire tx_path_ready;
    wire rx_path_valid, rx_path_word_valid;
    assign tx_ready = session_active && tx_path_ready;
    assign rx_valid = session_active && rx_path_valid;
    assign rx_word_valid = session_active && rx_path_word_valid;

    bonded_two_lane_tx #(
        .DATA_WIDTH(DATA_WIDTH), .KEEP_WIDTH(KEEP_WIDTH),
        .FIFO_DEPTH(TX_FIFO_DEPTH), .MAX_PACKET_BYTES(MAX_PACKET_BYTES),
        .LANE0_ID(LANE0_ID), .LANE1_ID(LANE1_ID),
        .TX_RATE_NUM(TX_RATE_NUM),.TX_RATE_DEN(TX_RATE_DEN),
        .TX_RATE_BURST_BYTES(TX_RATE_BURST_BYTES),
        .TX_RATE_PACKET_OVERHEAD_BYTES(TX_RATE_PACKET_OVERHEAD_BYTES),
        .TX_LANE_FIFO_BEATS(TX_LANE_FIFO_BEATS),.TX_LANE_PREFETCH(TX_LANE_PREFETCH),.LANE_POLICY(LANE_POLICY),.LANE_POLICY_OVERHEAD_BYTES(LANE_POLICY_OVERHEAD_BYTES)
    ) tx_path (
        .bond_clk(bond_clk), .bond_rst_n(datapath_rst_n), .global_rst_n(bond_rst_n),
        .control_rst_n(control_tx_rst_n), .session_reset_toggle(session_rx_flush_toggle),
        .session_id(tx_session_id),
        .remote_byte_limit(remote_byte_limit), .remote_packet_limit(remote_packet_limit),
        .ctrl_valid(ctrl_tx_valid),.ctrl_ready(ctrl_tx_ready),
        .ctrl_body(ctrl_tx_body),.ctrl_body_length(ctrl_tx_body_length),
        .tx_valid(tx_valid && session_active), .tx_ready(tx_path_ready), .tx_data(tx_data),
        .tx_keep(tx_keep), .tx_sop(tx_sop), .tx_eop(tx_eop),
        .lane0_clk(lane0_tx_clk), .lane0_rst_n(lane0_tx_rst_n),
        .lane0_valid(lane0_tx_valid), .lane0_ready(lane0_tx_ready),
        .lane0_data(lane0_tx_data), .lane0_sop(lane0_tx_sop), .lane0_eop(lane0_tx_eop),
        .lane1_clk(lane1_tx_clk), .lane1_rst_n(lane1_tx_rst_n),
        .lane1_valid(lane1_tx_valid), .lane1_ready(lane1_tx_ready),
        .lane1_data(lane1_tx_data), .lane1_sop(lane1_tx_sop), .lane1_eop(lane1_tx_eop),
        .packet_error(tx_packet_error),
        .lane0_frame_error(lane0_tx_frame_error),
        .lane1_frame_error(lane1_tx_frame_error),
        .lane0_frame_sequence(lane0_tx_frame_sequence),
        .lane1_frame_sequence(lane1_tx_frame_sequence)
    );

    bonded_two_lane_rx #(
        .FIFO_DEPTH(RX_FIFO_DEPTH), .REORDER_WINDOW(REORDER_WINDOW),
        .MAX_PACKET_BYTES(MAX_PACKET_BYTES),
        .LANE0_ID(LANE0_ID), .LANE1_ID(LANE1_ID),
        .DYNAMIC_LANE_MAP(DYNAMIC_LANE_MAP),
        .RX_STORE_IMPL(RX_STORE_IMPL), .RX_LANE_IMPL(RX_LANE_IMPL), .APP_RX_WIDTH(APP_RX_WIDTH), .RX_STORE_WORDS(RX_STORE_WORDS),
        .RX_CREDIT_PACKETS(RX_CREDIT_PACKETS), .RX_CREDIT_BYTES(RX_CREDIT_BYTES),
        .RX_DESC_QUEUE_DEPTH(RX_DESC_QUEUE_DEPTH),
        .RX_GAP_TIMEOUT_CYCLES(RX_GAP_TIMEOUT_CYCLES)
    ) rx_path (
        .bond_rst_n(datapath_rst_n), .control_rst_n(bond_rst_n), .expected_session_id(rx_expected_session_id),
        .session_rx_reset_toggle(session_rx_reset_toggle),
        .session_rx_flush_toggle(session_rx_flush_toggle),
        .session_active(session_active),
        .lane0_clk(lane0_rx_clk), .lane0_rst_n(lane0_rx_rst_n),
        .lane0_valid(lane0_rx_valid), .lane0_ready(lane0_rx_ready),
        .lane0_data(lane0_rx_data), .lane0_sop(lane0_rx_sop), .lane0_eop(lane0_rx_eop),
        .lane1_clk(lane1_rx_clk), .lane1_rst_n(lane1_rx_rst_n),
        .lane1_valid(lane1_rx_valid), .lane1_ready(lane1_rx_ready),
        .lane1_data(lane1_rx_data), .lane1_sop(lane1_rx_sop), .lane1_eop(lane1_rx_eop),
        .lane0_word_valid(lane0_rx_word_valid), .lane0_word_sop(lane0_rx_word_sop),
        .lane0_word_keep(lane0_rx_word_keep), .lane0_word_data(lane0_rx_word_data),
        .lane1_word_valid(lane1_rx_word_valid), .lane1_word_sop(lane1_rx_word_sop),
        .lane1_word_keep(lane1_rx_word_keep), .lane1_word_data(lane1_rx_word_data),
        .bond_clk(bond_clk),
        .local_byte_limit(local_byte_limit), .local_packet_limit(local_packet_limit),
        .credit_error(rx_credit_error),
        .ctrl_rx_valid(ctrl_rx_valid),.ctrl_rx_ready(ctrl_rx_ready),
        .ctrl_rx_body(ctrl_rx_body),.ctrl_rx_body_length(ctrl_rx_body_length),
        .ctrl_rx_session_id(ctrl_rx_session_id),.ctrl_rx_lane(ctrl_rx_lane),
        .out_valid(rx_path_valid), .out_ready(rx_ready && session_active), .out_data(rx_data),
        .out_sop(rx_sop), .out_eop(rx_eop),
        .out_packet_sequence(rx_packet_sequence),
        .out_word_valid(rx_path_word_valid), .out_word_ready(rx_word_ready && session_active),
        .out_word_data(rx_word_data), .out_word_keep(rx_word_keep),
        .out_word_sop(rx_word_sop), .out_word_eop(rx_word_eop),
        .out_word_packet_sequence(rx_word_packet_sequence),
        .lane0_frame_error(lane0_rx_frame_error),
        .lane1_frame_error(lane1_rx_frame_error),
        .packet_error(rx_packet_error),
        .debug_rx_error_sources(debug_rx_error_sources)
    );
endmodule
