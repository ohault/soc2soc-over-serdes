// SPDX-License-Identifier: BSD-2-Clause
// Autonomous two-lane bonded node: endpoint datapaths plus RTL control manager.
// v0 session ID is provisioned identically at both peers.
module bonded_two_lane_node #(
    parameter integer DATA_WIDTH=32,
    parameter integer KEEP_WIDTH=DATA_WIDTH/8,
    parameter integer TX_FIFO_DEPTH=64,
    parameter integer RX_FIFO_DEPTH=64,
    parameter integer RX_ELASTIC_DEPTH=64,
    parameter integer REORDER_WINDOW=4,
    parameter integer MAX_PACKET_BYTES=4096,
    parameter integer LANE0_ID=0,
    parameter integer LANE1_ID=1,
    parameter [63:0] SESSION_ID=64'h1,
    parameter [63:0] LOCAL_PEER_ID=64'd1,
    parameter [63:0] EXPECTED_PEER_ID=64'd2,
    parameter [15:0] PROFILE_ID=16'd1,
    parameter [15:0] MAX_PAYLOAD=MAX_PACKET_BYTES,
    parameter [31:0] RESTART_BACKOFF_CYCLES=32'd64,
    parameter [31:0] PING_INTERVAL_CYCLES=32'd100000000,
    parameter [31:0] PONG_TIMEOUT_CYCLES=32'd300000000,
    // CREDIT update batching (see bonded_control_manager); the defaults
    // advertise every change at once.
    parameter [31:0] CREDIT_UPDATE_PACKETS=32'd1,
    parameter [63:0] CREDIT_UPDATE_BYTES=64'd1,
    parameter [31:0] CREDIT_UPDATE_DELAY_CYCLES=32'd0,
    // DATA pacing (see bonded_two_lane_tx); TX_RATE_NUM=0 disables it.
    parameter integer TX_RATE_NUM=0,
    parameter integer TX_RATE_DEN=1,
    parameter integer TX_RATE_BURST_BYTES=64,
    parameter integer TX_RATE_PACKET_OVERHEAD_BYTES=0,
    // TX lane-clock packet FIFO (beats, 0 = none) and lane choice (see bonded_two_lane_tx).
    parameter integer TX_LANE_PREFETCH=0,
    parameter integer TX_LANE_FIFO_BEATS=0,
    parameter integer LANE_POLICY=0,
    parameter integer LANE_POLICY_OVERHEAD_BYTES=32,
    // RX payload store (see bonded_two_lane_rx); 0 is the slot store, 1 the
    // per-lane packet rings, which the other RX_* parameters size.
    parameter integer RX_STORE_IMPL=0,
    // RX lane front end: 0 = byte stream (elastic FIFO, framer, demux and
    // decoders); 1 = stall-free parser fed by PHY words (lane*_rx_word_*,
    // see bonded_lane_rx_parser; needs RX_STORE_IMPL=1).
    parameter integer RX_LANE_IMPL=0,
    // Application RX port width: 8 (rx_*) or 32 (rx_word_*), see bonded_two_lane_rx.
    parameter integer APP_RX_WIDTH=8,
    parameter integer RX_STORE_WORDS=REORDER_WINDOW*((MAX_PACKET_BYTES+3)/4),
    parameter integer RX_CREDIT_PACKETS=REORDER_WINDOW,
    parameter integer RX_CREDIT_BYTES=REORDER_WINDOW*MAX_PACKET_BYTES,
    parameter integer RX_DESC_QUEUE_DEPTH=16,
    parameter integer RX_GAP_TIMEOUT_CYCLES=1000000,
    // 1: rx_packet_error and rx_credit_error end the session, like a lane
    // error. 0: they are only reported, and delivery stops on rx_packet_error.
    parameter integer RX_FATAL_STORE_ERRORS=0
) (
    input wire bond_clk,
    input wire bond_rst_n,
    input wire lane0_up,
    input wire lane1_up,

    input wire lane0_tx_clk,input wire lane0_tx_rst_n,
    output wire lane0_tx_valid,input wire lane0_tx_ready,
    output wire [7:0] lane0_tx_data,
    output wire lane0_tx_sop, output wire lane0_tx_eop,
    input wire lane1_tx_clk,input wire lane1_tx_rst_n,
    output wire lane1_tx_valid,input wire lane1_tx_ready,
    output wire [7:0] lane1_tx_data,
    output wire lane1_tx_sop, output wire lane1_tx_eop,

    input wire lane0_rx_clk,input wire lane0_rx_rst_n,
    input wire lane0_rx_valid,output wire lane0_rx_ready,
    input wire [7:0] lane0_rx_data,
    // Sticky adapter overrun level; hold until bond_rst_n is asserted.
    input wire lane0_rx_overflow,
    // PHY words (RX_LANE_IMPL=1): one or two frame bytes, SOP on the frame-start word.
    input wire lane0_rx_word_valid, input wire lane0_rx_word_sop,
    input wire [1:0] lane0_rx_word_keep, input wire [15:0] lane0_rx_word_data,
    input wire lane1_rx_clk,input wire lane1_rx_rst_n,
    input wire lane1_rx_valid,output wire lane1_rx_ready,
    input wire [7:0] lane1_rx_data,
    // Sticky adapter overrun level; hold until bond_rst_n is asserted.
    input wire lane1_rx_overflow,
    input wire lane1_rx_word_valid, input wire lane1_rx_word_sop,
    input wire [1:0] lane1_rx_word_keep, input wire [15:0] lane1_rx_word_data,

    input wire tx_valid,output wire tx_ready,
    input wire [DATA_WIDTH-1:0] tx_data,
    input wire [KEEP_WIDTH-1:0] tx_keep,
    input wire tx_sop,input wire tx_eop,

    output wire rx_valid,input wire rx_ready,
    output wire [7:0] rx_data,output wire rx_sop,output wire rx_eop,
    output wire [31:0] rx_packet_sequence,
    // 32-bit application RX port (APP_RX_WIDTH = 32, see bonded_two_lane_rx).
    output wire rx_word_valid, input wire rx_word_ready,
    output wire [31:0] rx_word_data, output wire [3:0] rx_word_keep,
    output wire rx_word_sop, output wire rx_word_eop,
    output wire [31:0] rx_word_packet_sequence,

    output wire session_active,
    output wire control_fault,
    output wire rx_credit_error,
    output wire tx_packet_error,
    output wire rx_packet_error,
    output wire lane0_tx_frame_error,output wire lane1_tx_frame_error,
    output wire lane0_rx_frame_error,output wire lane1_rx_frame_error,
    // Diagnostics: individual sources of lane{0,1}_rx_frame_error, as levels in
    // mixed clock domains: {endpoint sources[8:0] (see bonded_two_lane_rx),
    // lane1 framer, lane0 framer, lane1 RX overflow input, lane0 RX overflow input}.
    output wire [12:0] debug_rx_error_sources
);
    initial begin
        if(SESSION_ID==0) $error("v0 SESSION_ID must be non-zero");
        if(LOCAL_PEER_ID==EXPECTED_PEER_ID) $error("local and expected peer IDs must differ");
        if(MAX_PAYLOAD!=MAX_PACKET_BYTES) $error("v0 peer payload limit must match MAX_PACKET_BYTES");
    end

    (* async_reg = "true" *) reg [1:0] lane_up_sync1,lane_up_sync2;
    (* async_reg = "true" *) reg [1:0] lane_rx_error_sync1,lane_rx_error_sync2;
    (* async_reg = "true" *) reg [1:0] lane_tx_error_sync1,lane_tx_error_sync2;
    always @(posedge bond_clk or negedge bond_rst_n) begin
        if(!bond_rst_n) begin
            lane_up_sync1<=0;lane_up_sync2<=0;
            lane_rx_error_sync1<=0;lane_rx_error_sync2<=0;
            lane_tx_error_sync1<=0;lane_tx_error_sync2<=0;
        end else begin
            lane_up_sync1<={lane1_up,lane0_up};
            lane_up_sync2<=lane_up_sync1;
            lane_rx_error_sync1<={lane1_rx_frame_error && session_active,
                                  lane0_rx_frame_error && session_active};
            lane_rx_error_sync2<=lane_rx_error_sync1;
            lane_tx_error_sync1<={lane1_tx_frame_error && session_active,
                                  lane0_tx_frame_error && session_active};
            lane_tx_error_sync2<=lane_tx_error_sync1;
        end
    end
    // A receive-store error cannot be repaired within the session: the
    // packet it concerns is never delivered. With RX_FATAL_STORE_ERRORS it
    // takes both lanes down for the control manager, which ends the session.
    // Both flags are bonding-clock registers that the session drop clears
    // through the datapath reset, so the lanes come back by themselves.
    reg store_fault_q;
    always @(posedge bond_clk or negedge bond_rst_n) begin
        if(!bond_rst_n) store_fault_q<=1'b0;
        else store_fault_q<=session_active && (rx_packet_error || rx_credit_error);
    end
    wire [1:0] store_fault_mask=(RX_FATAL_STORE_ERRORS!=0) ? {2{store_fault_q}} : 2'b00;
    wire [1:0] lane_up=lane_up_sync2 & ~lane_rx_error_sync2 & ~lane_tx_error_sync2 & ~store_fault_mask;

    // A session drop flushes both the recovered RX streams and each
    // independent TX lane encoder/packer. Use one toggle per transition so
    // unrelated lane clocks cannot miss a one-bond-clock reset pulse.
    reg session_active_d,session_drop_toggle;
    always @(posedge bond_clk or negedge bond_rst_n) begin
        if(!bond_rst_n) begin
            session_active_d<=1'b0;
            session_drop_toggle<=1'b0;
        end else begin
            session_active_d<=session_active;
            if(session_active_d && !session_active)
                session_drop_toggle<=~session_drop_toggle;
        end
    end

    wire lane0_rx_base_rst_n=bond_rst_n && lane0_rx_rst_n;
    wire lane1_rx_base_rst_n=bond_rst_n && lane1_rx_rst_n;
    (* async_reg = "true" *) reg [1:0] lane0_drop_sync,lane1_drop_sync;
    reg lane0_drop_seen,lane1_drop_seen;
    wire lane0_session_drop_pulse=(lane0_drop_sync[1]!=lane0_drop_seen);
    wire lane1_session_drop_pulse=(lane1_drop_sync[1]!=lane1_drop_seen);
    always @(posedge lane0_rx_clk or negedge lane0_rx_base_rst_n) begin
        if(!lane0_rx_base_rst_n) begin lane0_drop_sync<=0;lane0_drop_seen<=0;end
        else begin
            lane0_drop_sync<={lane0_drop_sync[0],session_drop_toggle};
            if(lane0_session_drop_pulse) lane0_drop_seen<=lane0_drop_sync[1];
        end
    end
    always @(posedge lane1_rx_clk or negedge lane1_rx_base_rst_n) begin
        if(!lane1_rx_base_rst_n) begin lane1_drop_sync<=0;lane1_drop_seen<=0;end
        else begin
            lane1_drop_sync<={lane1_drop_sync[0],session_drop_toggle};
            if(lane1_session_drop_pulse) lane1_drop_seen<=lane1_drop_sync[1];
        end
    end
    wire lane0_rx_local_reset=!lane0_rx_base_rst_n || lane0_session_drop_pulse;
    wire lane1_rx_local_reset=!lane1_rx_base_rst_n || lane1_session_drop_pulse;
    // While the session is not active the framers latch no frame error, like
    // the receivers behind them (see bonded_two_lane_rx).
    (* async_reg = "true" *) reg [1:0] lane0_active_sync,lane1_active_sync;
    always @(posedge lane0_rx_clk or negedge lane0_rx_base_rst_n)
        if(!lane0_rx_base_rst_n) lane0_active_sync<=0;
        else lane0_active_sync<={lane0_active_sync[0],session_active};
    always @(posedge lane1_rx_clk or negedge lane1_rx_base_rst_n)
        if(!lane1_rx_base_rst_n) lane1_active_sync<=0;
        else lane1_active_sync<={lane1_active_sync[0],session_active};
    wire lane0_rx_relaxed=!lane0_active_sync[1];
    wire lane1_rx_relaxed=!lane1_active_sync[1];
    wire ctrl_tx_valid,ctrl_tx_ready,ctrl_rx_valid,ctrl_rx_ready,ctrl_rx_lane;
    wire [207:0] ctrl_tx_body,ctrl_rx_body;
    wire [5:0] ctrl_tx_length,ctrl_rx_length;
    wire [63:0] local_byte_limit,remote_byte_limit;
    wire [31:0] local_packet_limit,remote_packet_limit;
    wire session_established,peer_confirmed;
    // The RX datapath opens when this side is established. Application DATA
    // is held until the peer has confirmed that it is established too (its
    // RX is then open): a peer that missed a READY would drop the DATA and
    // the credit it consumes.
    wire endpoint_tx_ready;
    assign tx_ready = endpoint_tx_ready && peer_confirmed;
    wire [63:0] active_session_id,ctrl_rx_session_id;
    wire session_changed,session_initiated;
    reg session_rx_reset_toggle;
    always @(posedge bond_clk or negedge bond_rst_n) begin
        if(!bond_rst_n) session_rx_reset_toggle<=1'b0;
        else if(session_initiated) session_rx_reset_toggle<=~session_rx_reset_toggle;
    end
    wire session_drop_event=session_active_d && !session_active;
    wire control_tx_rst_n=bond_rst_n && !session_drop_event;
    wire [31:0] lane0_tx_seq,lane1_tx_seq;
    wire lane0_tx_sop_internal,lane0_tx_eop_internal,lane1_tx_sop_internal,lane1_tx_eop_internal;
    wire lane0_framed_valid,lane0_framed_ready,lane0_framed_sop,lane0_framed_eop;
    wire lane1_framed_valid,lane1_framed_ready,lane1_framed_sop,lane1_framed_eop;
    wire [7:0] lane0_framed_data,lane1_framed_data;
    wire lane0_framer_error,lane1_framer_error;
    wire lane0_raw_valid,lane0_raw_ready,lane1_raw_valid,lane1_raw_ready;
    wire [7:0] lane0_raw_data,lane1_raw_data;

    wire lane0_endpoint_rx_error,lane1_endpoint_rx_error;
    wire [8:0] endpoint_debug_rx_error_sources;

    generate
    if (RX_LANE_IMPL == 0) begin : byte_front
        bonded_sync_byte_fifo #(.DEPTH(RX_ELASTIC_DEPTH)) lane0_rx_elastic (
            .clk(lane0_rx_clk),.rst(lane0_rx_local_reset),
            .in_valid(lane0_rx_valid),.in_ready(lane0_rx_ready),.in_data(lane0_rx_data),
            .out_valid(lane0_raw_valid),.out_ready(lane0_raw_ready),.out_data(lane0_raw_data),
            .full(),.empty()
        );
        bonded_sync_byte_fifo #(.DEPTH(RX_ELASTIC_DEPTH)) lane1_rx_elastic (
            .clk(lane1_rx_clk),.rst(lane1_rx_local_reset),
            .in_valid(lane1_rx_valid),.in_ready(lane1_rx_ready),.in_data(lane1_rx_data),
            .out_valid(lane1_raw_valid),.out_ready(lane1_raw_ready),.out_data(lane1_raw_data),
            .full(),.empty()
        );
        bonded_wire_rx_framer #(.MAX_FRAME_BODY(MAX_PACKET_BYTES+4)) lane0_framer (
            .clk(lane0_rx_clk),.rst(lane0_rx_local_reset),.relaxed(lane0_rx_relaxed),
            .in_valid(lane0_raw_valid),.in_ready(lane0_raw_ready),.in_data(lane0_raw_data),
            .out_valid(lane0_framed_valid),.out_ready(lane0_framed_ready),
            .out_data(lane0_framed_data),.out_sop(lane0_framed_sop),.out_eop(lane0_framed_eop),
            .frame_error(lane0_framer_error)
        );
        bonded_wire_rx_framer #(.MAX_FRAME_BODY(MAX_PACKET_BYTES+4)) lane1_framer (
            .clk(lane1_rx_clk),.rst(lane1_rx_local_reset),.relaxed(lane1_rx_relaxed),
            .in_valid(lane1_raw_valid),.in_ready(lane1_raw_ready),.in_data(lane1_raw_data),
            .out_valid(lane1_framed_valid),.out_ready(lane1_framed_ready),
            .out_data(lane1_framed_data),.out_sop(lane1_framed_sop),.out_eop(lane1_framed_eop),
            .frame_error(lane1_framer_error)
        );
    end else begin : word_front
        // The PHY words go to the endpoint's lane parsers; the byte path is unused.
        assign lane0_rx_ready=1'b1; assign lane1_rx_ready=1'b1;
        assign lane0_framed_valid=1'b0; assign lane0_framed_data=8'h00;
        assign lane0_framed_sop=1'b0; assign lane0_framed_eop=1'b0;
        assign lane1_framed_valid=1'b0; assign lane1_framed_data=8'h00;
        assign lane1_framed_sop=1'b0; assign lane1_framed_eop=1'b0;
        assign lane0_framer_error=1'b0; assign lane1_framer_error=1'b0;
    end
    endgenerate

    bonded_control_manager #(
        .LOCAL_PEER_ID(LOCAL_PEER_ID),.EXPECTED_PEER_ID(EXPECTED_PEER_ID),
        .PROFILE_ID(PROFILE_ID),.MAX_PAYLOAD(MAX_PAYLOAD),
        .INITIAL_SESSION_ID(SESSION_ID),.RESTART_BACKOFF_CYCLES(RESTART_BACKOFF_CYCLES),
        .PING_INTERVAL_CYCLES(PING_INTERVAL_CYCLES),
        .PONG_TIMEOUT_CYCLES(PONG_TIMEOUT_CYCLES),
        .CREDIT_UPDATE_PACKETS(CREDIT_UPDATE_PACKETS),.CREDIT_UPDATE_BYTES(CREDIT_UPDATE_BYTES),
        .CREDIT_UPDATE_DELAY_CYCLES(CREDIT_UPDATE_DELAY_CYCLES)
    ) control_manager (
        .clk(bond_clk),.rst(!bond_rst_n),.lane_up(lane_up),
        .ctrl_rx_valid(ctrl_rx_valid),.ctrl_rx_ready(ctrl_rx_ready),
        .ctrl_rx_body(ctrl_rx_body),.ctrl_rx_body_length(ctrl_rx_length),
        .ctrl_rx_session_id(ctrl_rx_session_id),.ctrl_rx_lane(ctrl_rx_lane),
        .ctrl_tx_valid(ctrl_tx_valid),.ctrl_tx_ready(ctrl_tx_ready),
        .ctrl_tx_body(ctrl_tx_body),.ctrl_tx_body_length(ctrl_tx_length),
        .local_byte_limit(local_byte_limit),.local_packet_limit(local_packet_limit),
        .remote_byte_limit(remote_byte_limit),.remote_packet_limit(remote_packet_limit),
        .session_established(session_established),.fault(control_fault),
        .active_session_id(active_session_id),.session_changed(session_changed),
        .session_initiated(session_initiated),.peer_confirmed(peer_confirmed)
    );

    bonded_two_lane_endpoint #(
        .DATA_WIDTH(DATA_WIDTH),.KEEP_WIDTH(KEEP_WIDTH),
        .TX_FIFO_DEPTH(TX_FIFO_DEPTH),.RX_FIFO_DEPTH(RX_FIFO_DEPTH),
        .REORDER_WINDOW(REORDER_WINDOW),.MAX_PACKET_BYTES(MAX_PACKET_BYTES),
        .LANE0_ID(LANE0_ID),.LANE1_ID(LANE1_ID),.DYNAMIC_LANE_MAP(1),
        .TX_RATE_NUM(TX_RATE_NUM),.TX_RATE_DEN(TX_RATE_DEN),
        .TX_RATE_BURST_BYTES(TX_RATE_BURST_BYTES),
        .TX_RATE_PACKET_OVERHEAD_BYTES(TX_RATE_PACKET_OVERHEAD_BYTES),
        .TX_LANE_FIFO_BEATS(TX_LANE_FIFO_BEATS),.TX_LANE_PREFETCH(TX_LANE_PREFETCH),.LANE_POLICY(LANE_POLICY),.LANE_POLICY_OVERHEAD_BYTES(LANE_POLICY_OVERHEAD_BYTES),
        .RX_STORE_IMPL(RX_STORE_IMPL),.RX_LANE_IMPL(RX_LANE_IMPL),.APP_RX_WIDTH(APP_RX_WIDTH),.RX_STORE_WORDS(RX_STORE_WORDS),
        .RX_CREDIT_PACKETS(RX_CREDIT_PACKETS),.RX_CREDIT_BYTES(RX_CREDIT_BYTES),
        .RX_DESC_QUEUE_DEPTH(RX_DESC_QUEUE_DEPTH),
        .RX_GAP_TIMEOUT_CYCLES(RX_GAP_TIMEOUT_CYCLES)
    ) endpoint (
        .bond_clk(bond_clk),.bond_rst_n(bond_rst_n),
        .control_tx_rst_n(control_tx_rst_n),.session_rx_reset_toggle(session_rx_reset_toggle),
        .session_rx_flush_toggle(session_drop_toggle),
        .tx_session_id(active_session_id),.rx_expected_session_id(active_session_id),
        .remote_byte_limit(remote_byte_limit),.remote_packet_limit(remote_packet_limit),
        .ctrl_tx_valid(ctrl_tx_valid),.ctrl_tx_ready(ctrl_tx_ready),
        .ctrl_tx_body(ctrl_tx_body),.ctrl_tx_body_length(ctrl_tx_length),
        .session_established(session_established),.session_active(session_active),
        .local_byte_limit(local_byte_limit),.local_packet_limit(local_packet_limit),
        .rx_credit_error(rx_credit_error),
        .ctrl_rx_valid(ctrl_rx_valid),.ctrl_rx_ready(ctrl_rx_ready),
        .ctrl_rx_body(ctrl_rx_body),.ctrl_rx_body_length(ctrl_rx_length),
        .ctrl_rx_session_id(ctrl_rx_session_id),.ctrl_rx_lane(ctrl_rx_lane),
        .tx_valid(tx_valid && peer_confirmed),.tx_ready(endpoint_tx_ready),.tx_data(tx_data),.tx_keep(tx_keep),
        .tx_sop(tx_sop),.tx_eop(tx_eop),
        .rx_valid(rx_valid),.rx_ready(rx_ready),.rx_data(rx_data),
        .rx_sop(rx_sop),.rx_eop(rx_eop),.rx_packet_sequence(rx_packet_sequence),
        .rx_word_valid(rx_word_valid),.rx_word_ready(rx_word_ready),.rx_word_data(rx_word_data),
        .rx_word_keep(rx_word_keep),.rx_word_sop(rx_word_sop),.rx_word_eop(rx_word_eop),
        .rx_word_packet_sequence(rx_word_packet_sequence),
        .lane0_tx_clk(lane0_tx_clk),.lane0_tx_rst_n(lane0_tx_rst_n),
        .lane0_tx_valid(lane0_tx_valid),.lane0_tx_ready(lane0_tx_ready),
        .lane0_tx_data(lane0_tx_data),.lane0_tx_sop(lane0_tx_sop_internal),.lane0_tx_eop(lane0_tx_eop_internal),
        .lane1_tx_clk(lane1_tx_clk),.lane1_tx_rst_n(lane1_tx_rst_n),
        .lane1_tx_valid(lane1_tx_valid),.lane1_tx_ready(lane1_tx_ready),
        .lane1_tx_data(lane1_tx_data),.lane1_tx_sop(lane1_tx_sop_internal),.lane1_tx_eop(lane1_tx_eop_internal),
        .lane0_rx_clk(lane0_rx_clk),.lane0_rx_rst_n(lane0_rx_rst_n),
        .lane0_rx_valid(lane0_framed_valid),.lane0_rx_ready(lane0_framed_ready),
        .lane0_rx_data(lane0_framed_data),.lane0_rx_sop(lane0_framed_sop),.lane0_rx_eop(lane0_framed_eop),
        .lane1_rx_clk(lane1_rx_clk),.lane1_rx_rst_n(lane1_rx_rst_n),
        .lane1_rx_valid(lane1_framed_valid),.lane1_rx_ready(lane1_framed_ready),
        .lane1_rx_data(lane1_framed_data),.lane1_rx_sop(lane1_framed_sop),.lane1_rx_eop(lane1_framed_eop),
        .lane0_rx_word_valid(lane0_rx_word_valid),.lane0_rx_word_sop(lane0_rx_word_sop),
        .lane0_rx_word_keep(lane0_rx_word_keep),.lane0_rx_word_data(lane0_rx_word_data),
        .lane1_rx_word_valid(lane1_rx_word_valid),.lane1_rx_word_sop(lane1_rx_word_sop),
        .lane1_rx_word_keep(lane1_rx_word_keep),.lane1_rx_word_data(lane1_rx_word_data),
        .tx_packet_error(tx_packet_error),
        .lane0_tx_frame_error(lane0_tx_frame_error),.lane1_tx_frame_error(lane1_tx_frame_error),
        .lane0_rx_frame_error(lane0_endpoint_rx_error),.lane1_rx_frame_error(lane1_endpoint_rx_error),
        .rx_packet_error(rx_packet_error),
        .lane0_tx_frame_sequence(lane0_tx_seq),.lane1_tx_frame_sequence(lane1_tx_seq),
        .debug_rx_error_sources(endpoint_debug_rx_error_sources)
    );
    assign lane0_tx_sop = lane0_tx_sop_internal;
    assign lane0_tx_eop = lane0_tx_eop_internal;
    assign lane1_tx_sop = lane1_tx_sop_internal;
    assign lane1_tx_eop = lane1_tx_eop_internal;
    assign lane0_rx_frame_error = lane0_rx_overflow | lane0_framer_error | lane0_endpoint_rx_error;
    assign lane1_rx_frame_error = lane1_rx_overflow | lane1_framer_error | lane1_endpoint_rx_error;
    assign debug_rx_error_sources = {endpoint_debug_rx_error_sources,
        lane1_framer_error, lane0_framer_error, lane1_rx_overflow, lane0_rx_overflow};
endmodule
