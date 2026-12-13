// SPDX-License-Identifier: BSD-2-Clause
// Two-lane end-to-end receive integration:
// recovered-clock wire decoders -> per-lane async FIFOs -> common-clock
// global packet reordering -> logical byte stream.
module bonded_two_lane_rx #(
    parameter integer FIFO_DEPTH = 64,
    parameter integer REORDER_WINDOW = 4,
    parameter integer MAX_PACKET_BYTES = 4096,
    parameter integer LANE0_ID = 0,
    parameter integer LANE1_ID = 1,
    parameter integer DYNAMIC_LANE_MAP = 0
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
        if(!DYNAMIC_LANE_MAP && LANE0_ID==LANE1_ID)
            $error("LANE0_ID and LANE1_ID must be distinct");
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
    wire rx0_valid, rx0_ready, rx0_sop, rx0_eop;
    wire [7:0] rx0_data;
    wire [31:0] rx0_packet_seq, rx0_frame_seq, rx0_expected_frame;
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
    wire rx1_valid, rx1_ready, rx1_sop, rx1_eop;
    wire [7:0] rx1_data;
    wire [31:0] rx1_packet_seq, rx1_frame_seq, rx1_expected_frame;
    wire rx1_frame_pulse;

    bonded_wire_rx_demux demux0 (
        .clk(lane0_clk),.rst(lane0_control_reset),.data_enable(lane0_data_enable),
        .in_valid(lane0_valid),.in_ready(lane0_ready),.in_data(lane0_data),
        .in_sop(lane0_sop),.in_eop(lane0_eop),
        .data_valid(data0_valid),.data_ready(data0_ready),.data_data(data0_data),
        .data_sop(data0_sop),.data_eop(data0_eop),
        .ctrl_valid(ctrl0_stream_valid),.ctrl_ready(ctrl0_stream_ready),.ctrl_data(ctrl0_stream_data),
        .ctrl_sop(ctrl0_stream_sop),.ctrl_eop(ctrl0_stream_eop),.frame_error(ctrl0_demux_error)
    );
    bonded_wire_rx_demux demux1 (
        .clk(lane1_clk),.rst(lane1_control_reset),.data_enable(lane1_data_enable),
        .in_valid(lane1_valid),.in_ready(lane1_ready),.in_data(lane1_data),
        .in_sop(lane1_sop),.in_eop(lane1_eop),
        .data_valid(data1_valid),.data_ready(data1_ready),.data_data(data1_data),
        .data_sop(data1_sop),.data_eop(data1_eop),
        .ctrl_valid(ctrl1_stream_valid),.ctrl_ready(ctrl1_stream_ready),.ctrl_data(ctrl1_stream_data),
        .ctrl_sop(ctrl1_stream_sop),.ctrl_eop(ctrl1_stream_eop),.frame_error(ctrl1_demux_error)
    );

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

    wire packet_accept_valid, packet_consume_valid;
    wire [15:0] packet_accept_bytes, packet_consume_bytes;
    wire [63:0] tx_reserved_bytes, rx_accepted_bytes, rx_consumed_bytes;
    wire [31:0] tx_reserved_packets, rx_accepted_packets, rx_consumed_packets;
    wire rx_accept_ready;

    bonded_credit_manager #(
        .INITIAL_RX_BYTES(REORDER_WINDOW * MAX_PACKET_BYTES),
        .INITIAL_RX_PACKETS(REORDER_WINDOW)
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
        .expected_packet_sequence(), .packet_error(packet_error),
        .packet_accept_valid(packet_accept_valid), .packet_accept_bytes(packet_accept_bytes),
        .packet_consume_valid(packet_consume_valid), .packet_consume_bytes(packet_consume_bytes)
    );
endmodule
