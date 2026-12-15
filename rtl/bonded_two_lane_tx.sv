// SPDX-License-Identifier: BSD-2-Clause
// Complete two-lane TX path: common-clock packet scheduler -> independent
// asynchronous lane FIFOs -> per-lane v0 wire encoders.
module bonded_two_lane_tx #(
    parameter integer DATA_WIDTH = 32,
    parameter integer KEEP_WIDTH = DATA_WIDTH/8,
    parameter integer FIFO_DEPTH = 64,
    parameter integer MAX_PACKET_BYTES = 4096,
    parameter integer LANE0_ID = 0,
    parameter integer LANE1_ID = 1,
    // DATA pacing, in payload bytes per bond_clk cycle: TX_RATE_NUM/TX_RATE_DEN
    // (0 disables it). The peer's receiver stores payload at a bounded rate
    // and its PHY RX cannot be stalled, while a packet leaves on one lane at
    // that lane's full rate: pace the scheduler's output below the receiver's
    // rate. Bursts are bounded by TX_RATE_BURST_BYTES; each packet is also
    // charged TX_RATE_PACKET_OVERHEAD_BYTES (the receiver's per-packet cost).
    parameter integer TX_RATE_NUM = 0,
    parameter integer TX_RATE_DEN = 1,
    parameter integer TX_RATE_BURST_BYTES = 64,
    parameter integer TX_RATE_PACKET_OVERHEAD_BYTES = 0,
    // Per-lane DATA FIFO in the lane clock, in beats, between the asynchronous
    // lane FIFO and the encoder (0 = none). With room for a whole packet, the
    // scheduler hands a packet to one lane and moves on to the other while the
    // first is still sending it, so both lanes stay busy with large packets.
    // 1: the lane DATA encoders send payload one byte per cycle, with no
    // dead cycle per beat; the peer's receiver must take a byte every cycle.
    parameter integer TX_LANE_PREFETCH = 0,
    parameter integer TX_LANE_FIFO_BEATS = 0,
    // Lane choice (see bonded_packet_tx): 0 = strict alternation, 1 = the
    // lane with fewer bytes dispatched, each packet counted as its length plus
    // LANE_POLICY_OVERHEAD_BYTES.
    parameter integer LANE_POLICY = 0,
    parameter integer LANE_POLICY_OVERHEAD_BYTES = 32
) (
    input wire bond_clk,
    input wire bond_rst_n,
    input wire global_rst_n,
    input wire control_rst_n,
    input wire session_reset_toggle,
    input wire [63:0] session_id,
    // Latest cumulative grants received from the peer's CONTROL/CREDIT frames.
    input wire [63:0] remote_byte_limit,
    input wire [31:0] remote_packet_limit,
    input wire ctrl_valid, output wire ctrl_ready,
    input wire [207:0] ctrl_body, input wire [5:0] ctrl_body_length,

    input wire tx_valid, output wire tx_ready,
    input wire [DATA_WIDTH-1:0] tx_data,
    input wire [KEEP_WIDTH-1:0] tx_keep,
    input wire tx_sop, input wire tx_eop,

    input wire lane0_clk, input wire lane0_rst_n,
    output wire lane0_valid, input wire lane0_ready,
    output wire [7:0] lane0_data, output wire lane0_sop, output wire lane0_eop,

    input wire lane1_clk, input wire lane1_rst_n,
    output wire lane1_valid, input wire lane1_ready,
    output wire [7:0] lane1_data, output wire lane1_sop, output wire lane1_eop,

    output wire packet_error,
    output wire lane0_frame_error, output wire lane1_frame_error,
    output wire [31:0] lane0_frame_sequence, output wire [31:0] lane1_frame_sequence
);
    localparam integer LANE_COUNT=2;
    localparam integer META_WIDTH=DATA_WIDTH+KEEP_WIDTH+2+32+16;
    wire [1:0] sched_valid, sched_ready, sched_sop, sched_eop;
    wire [2*DATA_WIDTH-1:0] sched_data;
    wire [2*KEEP_WIDTH-1:0] sched_keep;
    wire [63:0] sched_packet_sequence;
    wire [31:0] sched_packet_length;
    wire [META_WIDTH-1:0] fifo0_in, fifo1_in, fifo0_out, fifo1_out;
    wire fifo0_wr_ready, fifo1_wr_ready;
    wire [META_WIDTH-1:0] afifo0_out, afifo1_out;
    wire afifo0_rd_valid, afifo1_rd_valid, afifo0_rd_ready, afifo1_rd_ready;
    wire fifo0_rd_valid, fifo1_rd_valid;
    wire enc0_in_ready, enc1_in_ready;
    wire ctrl0_wr_ready,ctrl1_wr_ready,ctrl0_rd_valid,ctrl1_rd_valid;
    wire ctrl0_encoder_ready,ctrl1_encoder_ready;
    wire ctrl0_error,ctrl1_error,arb0_error,arb1_error;
    wire lane0_data_error,lane1_data_error;
    wire [213:0] ctrl_fifo_in={ctrl_body_length,ctrl_body};
    wire [213:0] ctrl0_fifo_out,ctrl1_fifo_out;
    (* async_reg = "true" *) reg [1:0] lane0_session_sync,lane1_session_sync;
    reg lane0_session_seen,lane1_session_seen;
    wire lane0_session_reset_pulse = lane0_session_sync[1] != lane0_session_seen;
    wire lane1_session_reset_pulse = lane1_session_sync[1] != lane1_session_seen;
    (* async_reg = "true" *) reg [1:0] lane0_seen_bond_sync,lane1_seen_bond_sync;
    always @(posedge lane0_clk or negedge global_rst_n or negedge lane0_rst_n) begin
        if(!global_rst_n || !lane0_rst_n) begin
            lane0_session_sync<=0;lane0_session_seen<=0;
        end else begin
            lane0_session_sync<={lane0_session_sync[0],session_reset_toggle};
            if(lane0_session_reset_pulse) lane0_session_seen<=lane0_session_sync[1];
        end
    end
    always @(posedge lane1_clk or negedge global_rst_n or negedge lane1_rst_n) begin
        if(!global_rst_n || !lane1_rst_n) begin
            lane1_session_sync<=0;lane1_session_seen<=0;
        end else begin
            lane1_session_sync<={lane1_session_sync[0],session_reset_toggle};
            if(lane1_session_reset_pulse) lane1_session_seen<=lane1_session_sync[1];
        end
    end
    always @(posedge bond_clk or negedge global_rst_n) begin
        if(!global_rst_n) begin
            lane0_seen_bond_sync<=0;lane1_seen_bond_sync<=0;
        end else begin
            lane0_seen_bond_sync<={lane0_seen_bond_sync[0],lane0_session_seen};
            lane1_seen_bond_sync<={lane1_seen_bond_sync[0],lane1_session_seen};
        end
    end
    wire control_reset_ready =
        (lane0_seen_bond_sync[1]==session_reset_toggle) &&
        (lane1_seen_bond_sync[1]==session_reset_toggle);
    wire ctrl_broadcast_ready = ctrl0_wr_ready && ctrl1_wr_ready && control_reset_ready;
    wire ctrl_broadcast_valid = ctrl_valid && ctrl_broadcast_ready;
    assign ctrl_ready = ctrl_broadcast_ready;
    wire credit_reserve_ready, credit_reserve_valid;
    wire [15:0] credit_reserve_bytes;
    wire [63:0] tx_reserved_bytes;
    wire [31:0] tx_reserved_packets;

    bonded_credit_manager credit_accounting (
        .clk(bond_clk), .rst(!bond_rst_n),
        .tx_reserve_valid(credit_reserve_valid),
        .tx_reserve_bytes(credit_reserve_bytes),
        .tx_reserve_ready(credit_reserve_ready),
        .remote_byte_limit(remote_byte_limit),
        .remote_packet_limit(remote_packet_limit),
        .tx_reserved_bytes(tx_reserved_bytes),
        .tx_reserved_packets(tx_reserved_packets),
        .rx_accept_valid(1'b0), .rx_accept_bytes(16'd0),
        .rx_accept_ready(), .rx_consume_valid(1'b0), .rx_consume_bytes(16'd0),
        .rx_accepted_bytes(), .rx_accepted_packets(),
        .rx_consumed_bytes(), .rx_consumed_packets(),
        .local_byte_limit(), .local_packet_limit(), .credit_error()
    );

    // Token bucket in 1/TX_RATE_DEN byte units. A beat may leave while the
    // balance is non-negative; it is charged its payload bytes (plus the
    // per-packet overhead on SOP), so the balance can go briefly negative.
    localparam integer RATE_MAX = TX_RATE_BURST_BYTES * TX_RATE_DEN;
    initial begin
        if(TX_RATE_NUM<0 || TX_RATE_DEN<=0 || TX_RATE_BURST_BYTES<KEEP_WIDTH)
            $error("invalid DATA pacing parameters");
        if(TX_LANE_FIFO_BEATS!=0 && (TX_LANE_FIFO_BEATS<2 || (TX_LANE_FIFO_BEATS & (TX_LANE_FIFO_BEATS-1))!=0))
            $error("TX_LANE_FIFO_BEATS must be 0 or a power of two >= 2");
    end
    reg signed [31:0] rate_tokens;
    wire rate_ok = (TX_RATE_NUM==0) || !rate_tokens[31];
    function integer keep_bytes(input [KEEP_WIDTH-1:0] keep);
        integer k; begin keep_bytes=0; for(k=0;k<KEEP_WIDTH;k=k+1) keep_bytes=keep_bytes+keep[k]; end
    endfunction
    wire [1:0] sched_fire = sched_valid & sched_ready;
    wire signed [31:0] rate_cost =
        (sched_fire[0] ? (keep_bytes(sched_keep[0 +: KEEP_WIDTH]) +
                          (sched_sop[0] ? TX_RATE_PACKET_OVERHEAD_BYTES : 0)) : 0) +
        (sched_fire[1] ? (keep_bytes(sched_keep[KEEP_WIDTH +: KEEP_WIDTH]) +
                          (sched_sop[1] ? TX_RATE_PACKET_OVERHEAD_BYTES : 0)) : 0);
    wire signed [31:0] rate_next = rate_tokens + TX_RATE_NUM - rate_cost*TX_RATE_DEN;
    always @(posedge bond_clk or negedge bond_rst_n) begin
        if(!bond_rst_n) rate_tokens<=RATE_MAX;
        else if(TX_RATE_NUM!=0) rate_tokens<=(rate_next>RATE_MAX) ? RATE_MAX : rate_next;
    end
    assign sched_ready={fifo1_wr_ready && rate_ok,fifo0_wr_ready && rate_ok};
    bonded_packet_tx #(
        .DATA_WIDTH(DATA_WIDTH),.LANE_COUNT(LANE_COUNT),
        .MAX_PACKET_BYTES(MAX_PACKET_BYTES),
        .LANE_POLICY(LANE_POLICY),.LANE_POLICY_OVERHEAD_BYTES(LANE_POLICY_OVERHEAD_BYTES)
    ) scheduler (
        .clk(bond_clk),.rst(!bond_rst_n),
        .tx_valid(tx_valid),.tx_ready(tx_ready),.tx_data(tx_data),
        .tx_keep(tx_keep),.tx_sop(tx_sop),.tx_eop(tx_eop),
        .credit_reserve_ready(credit_reserve_ready),
        .credit_reserve_valid(credit_reserve_valid),
        .credit_reserve_bytes(credit_reserve_bytes),
        .lane_valid(sched_valid),.lane_ready(sched_ready),
        .lane_data(sched_data),.lane_keep(sched_keep),
        .lane_sop(sched_sop),.lane_eop(sched_eop),
        .lane_packet_sequence(sched_packet_sequence),
        .lane_packet_length(sched_packet_length),
        .packet_error(packet_error)
    );

    assign fifo0_in={sched_packet_length[15:0],sched_packet_sequence[31:0],
                     sched_eop[0],sched_sop[0],sched_keep[0 +: KEEP_WIDTH],
                     sched_data[0 +: DATA_WIDTH]};
    assign fifo1_in={sched_packet_length[31:16],sched_packet_sequence[63:32],
                     sched_eop[1],sched_sop[1],sched_keep[KEEP_WIDTH +: KEEP_WIDTH],
                     sched_data[DATA_WIDTH +: DATA_WIDTH]};

    bonded_async_fifo #(.DATA_WIDTH(META_WIDTH),.DEPTH(FIFO_DEPTH)) lane0_fifo (
        .wr_clk(bond_clk),.wr_rst_n(bond_rst_n && lane0_rst_n),
        .wr_valid(sched_valid[0] && rate_ok),.wr_ready(fifo0_wr_ready),.wr_data(fifo0_in),
        .rd_clk(lane0_clk),.rd_rst_n(bond_rst_n && lane0_rst_n),
        .rd_valid(afifo0_rd_valid),.rd_ready(afifo0_rd_ready),.rd_data(afifo0_out)
    );
    bonded_async_fifo #(.DATA_WIDTH(META_WIDTH),.DEPTH(FIFO_DEPTH)) lane1_fifo (
        .wr_clk(bond_clk),.wr_rst_n(bond_rst_n && lane1_rst_n),
        .wr_valid(sched_valid[1] && rate_ok),.wr_ready(fifo1_wr_ready),.wr_data(fifo1_in),
        .rd_clk(lane1_clk),.rd_rst_n(bond_rst_n && lane1_rst_n),
        .rd_valid(afifo1_rd_valid),.rd_ready(afifo1_rd_ready),.rd_data(afifo1_out)
    );

    // Optional lane-clock DATA FIFO behind each asynchronous lane FIFO. It is
    // flushed whenever the asynchronous FIFO is (datapath or lane reset), so
    // the pair behaves as one deeper FIFO: reset asserts asynchronously and
    // is released two lane clock cycles later.
    generate
        if (TX_LANE_FIFO_BEATS > 0) begin : lane_fifo
            (* async_reg = "true" *) reg [1:0] lane0_fifo_rst_sync, lane1_fifo_rst_sync;
            always @(posedge lane0_clk or negedge bond_rst_n or negedge lane0_rst_n) begin
                if(!bond_rst_n || !lane0_rst_n) lane0_fifo_rst_sync<=2'b00;
                else lane0_fifo_rst_sync<={lane0_fifo_rst_sync[0],1'b1};
            end
            always @(posedge lane1_clk or negedge bond_rst_n or negedge lane1_rst_n) begin
                if(!bond_rst_n || !lane1_rst_n) lane1_fifo_rst_sync<=2'b00;
                else lane1_fifo_rst_sync<={lane1_fifo_rst_sync[0],1'b1};
            end
            bonded_sync_word_fifo #(.WIDTH(META_WIDTH),.DEPTH(TX_LANE_FIFO_BEATS)) lane0_packet_fifo (
                .clk(lane0_clk),.rst(!lane0_fifo_rst_sync[1]),
                .in_valid(afifo0_rd_valid),.in_ready(afifo0_rd_ready),.in_data(afifo0_out),
                .out_valid(fifo0_rd_valid),.out_ready(enc0_in_ready),.out_data(fifo0_out),
                .full(),.empty(),.level()
            );
            bonded_sync_word_fifo #(.WIDTH(META_WIDTH),.DEPTH(TX_LANE_FIFO_BEATS)) lane1_packet_fifo (
                .clk(lane1_clk),.rst(!lane1_fifo_rst_sync[1]),
                .in_valid(afifo1_rd_valid),.in_ready(afifo1_rd_ready),.in_data(afifo1_out),
                .out_valid(fifo1_rd_valid),.out_ready(enc1_in_ready),.out_data(fifo1_out),
                .full(),.empty(),.level()
            );
        end else begin : no_lane_fifo
            assign fifo0_rd_valid=afifo0_rd_valid; assign afifo0_rd_ready=enc0_in_ready; assign fifo0_out=afifo0_out;
            assign fifo1_rd_valid=afifo1_rd_valid; assign afifo1_rd_ready=enc1_in_ready; assign fifo1_out=afifo1_out;
        end
    endgenerate

    bonded_async_fifo #(.DATA_WIDTH(214),.DEPTH(FIFO_DEPTH)) lane0_control_fifo (
        .wr_clk(bond_clk),.wr_rst_n(control_rst_n && lane0_rst_n),
        .wr_valid(ctrl_broadcast_valid),.wr_ready(ctrl0_wr_ready),.wr_data(ctrl_fifo_in),
        .rd_clk(lane0_clk),.rd_rst_n(global_rst_n && lane0_rst_n && !lane0_session_reset_pulse),
        .rd_valid(ctrl0_rd_valid),.rd_ready(ctrl0_encoder_ready),.rd_data(ctrl0_fifo_out)
    );
    bonded_async_fifo #(.DATA_WIDTH(214),.DEPTH(FIFO_DEPTH)) lane1_control_fifo (
        .wr_clk(bond_clk),.wr_rst_n(control_rst_n && lane1_rst_n),
        .wr_valid(ctrl_broadcast_valid),.wr_ready(ctrl1_wr_ready),.wr_data(ctrl_fifo_in),
        .rd_clk(lane1_clk),.rd_rst_n(global_rst_n && lane1_rst_n && !lane1_session_reset_pulse),
        .rd_valid(ctrl1_rd_valid),.rd_ready(ctrl1_encoder_ready),.rd_data(ctrl1_fifo_out)
    );
    bonded_lane_tx_mux #(.DATA_WIDTH(DATA_WIDTH),.KEEP_WIDTH(KEEP_WIDTH),.LANE_ID(LANE0_ID),.DATA_PREFETCH(TX_LANE_PREFETCH)) encoder0 (
        .clk(lane0_clk),.rst(!control_rst_n || !lane0_rst_n || lane0_session_reset_pulse),.data_rst(!bond_rst_n),.session_id(session_id),
        .ctrl_valid(ctrl0_rd_valid),.ctrl_ready(ctrl0_encoder_ready),
        .ctrl_body(ctrl0_fifo_out[207:0]),.ctrl_body_length(ctrl0_fifo_out[213:208]),
        .data_valid(fifo0_rd_valid),.data_ready(enc0_in_ready),
        .data_data(fifo0_out[DATA_WIDTH-1:0]),
        .data_keep(fifo0_out[DATA_WIDTH +: KEEP_WIDTH]),
        .data_sop(fifo0_out[DATA_WIDTH+KEEP_WIDTH]),
        .data_eop(fifo0_out[DATA_WIDTH+KEEP_WIDTH+1]),
        .data_packet_sequence(fifo0_out[DATA_WIDTH+KEEP_WIDTH+2 +: 32]),
        .data_packet_length(fifo0_out[DATA_WIDTH+KEEP_WIDTH+34 +: 16]),
        .out_valid(lane0_valid),.out_ready(lane0_ready),.out_data(lane0_data),
        .out_sop(lane0_sop),.out_eop(lane0_eop),
        .data_frame_sequence(lane0_frame_sequence),.control_frame_sequence(),
        .data_frame_error(lane0_data_error),.control_frame_error(ctrl0_error),
        .arbiter_protocol_error(arb0_error)
    );
    bonded_lane_tx_mux #(.DATA_WIDTH(DATA_WIDTH),.KEEP_WIDTH(KEEP_WIDTH),.LANE_ID(LANE1_ID),.DATA_PREFETCH(TX_LANE_PREFETCH)) encoder1 (
        .clk(lane1_clk),.rst(!control_rst_n || !lane1_rst_n || lane1_session_reset_pulse),.data_rst(!bond_rst_n),.session_id(session_id),
        .ctrl_valid(ctrl1_rd_valid),.ctrl_ready(ctrl1_encoder_ready),
        .ctrl_body(ctrl1_fifo_out[207:0]),.ctrl_body_length(ctrl1_fifo_out[213:208]),
        .data_valid(fifo1_rd_valid),.data_ready(enc1_in_ready),
        .data_data(fifo1_out[DATA_WIDTH-1:0]),
        .data_keep(fifo1_out[DATA_WIDTH +: KEEP_WIDTH]),
        .data_sop(fifo1_out[DATA_WIDTH+KEEP_WIDTH]),
        .data_eop(fifo1_out[DATA_WIDTH+KEEP_WIDTH+1]),
        .data_packet_sequence(fifo1_out[DATA_WIDTH+KEEP_WIDTH+2 +: 32]),
        .data_packet_length(fifo1_out[DATA_WIDTH+KEEP_WIDTH+34 +: 16]),
        .out_valid(lane1_valid),.out_ready(lane1_ready),.out_data(lane1_data),
        .out_sop(lane1_sop),.out_eop(lane1_eop),
        .data_frame_sequence(lane1_frame_sequence),.control_frame_sequence(),
        .data_frame_error(lane1_data_error),.control_frame_error(ctrl1_error),
        .arbiter_protocol_error(arb1_error)
    );
    assign lane0_frame_error = lane0_data_error | ctrl0_error | arb0_error;
    assign lane1_frame_error = lane1_data_error | ctrl1_error | arb1_error;
endmodule
