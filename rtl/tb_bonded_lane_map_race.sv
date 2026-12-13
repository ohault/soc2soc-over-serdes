// SPDX-License-Identifier: BSD-2-Clause
// Duplicate remote lane-ID check against lane-mapping changes seen mid-way
// by the bonding clock.
//
// With crossed cables, lane 0 learns the peer's TX lane ID 1 and lane 1 learns
// ID 0. A lane RX reset restores its defaults (VALID=0, ID=its own lane ID),
// and relearning sets VALID and the ID again. VALID and the ID bits cross into
// the bonding clock through independent synchronizers, so the bonding clock
// can sample one of them before the other. This bench forces the mapping
// registers so that a bonding-clock edge falls between the two changes, at
// every phase of the edge, and checks that:
//   - no such transient flags a duplicate (on hardware, the flag then stayed
//     set until a SoC reset and dropped every later session);
//   - a real duplicate (both lanes stable on one ID) is still flagged;
//   - the flag clears once a lane relearns its mapping.
`timescale 1ns/1ps
module tb_bonded_lane_map_race #(parameter integer RXIMPL=0);
    reg bond_clk=0, lane0_clk=0, lane1_clk=0;
    reg bond_rst_n=0, control_rst_n=0;
    always #5 bond_clk=~bond_clk;
    always #4 lane0_clk=~lane0_clk;
    always #4.3 lane1_clk=~lane1_clk;

    wire lane0_ready, lane1_ready, ctrl_rx_valid, ctrl_rx_lane, credit_error;
    wire out_valid, out_sop, out_eop, lane0_frame_error, lane1_frame_error, packet_error;
    wire [207:0] ctrl_rx_body;
    wire [5:0] ctrl_rx_body_length;
    wire [63:0] ctrl_rx_session_id, local_byte_limit;
    wire [31:0] local_packet_limit, out_packet_sequence;
    wire [7:0] out_data;
    wire [8:0] debug_rx_error_sources;

    bonded_two_lane_rx #(.RX_STORE_IMPL(RXIMPL),.DYNAMIC_LANE_MAP(1)) dut (
        .bond_rst_n(bond_rst_n), .control_rst_n(control_rst_n),
        .expected_session_id(64'h1),
        .session_rx_reset_toggle(1'b0), .session_rx_flush_toggle(1'b0),
        .session_active(1'b0),
        .lane0_clk(lane0_clk), .lane0_rst_n(1'b1),
        .lane0_valid(1'b0), .lane0_ready(lane0_ready),
        .lane0_data(8'h00), .lane0_sop(1'b0), .lane0_eop(1'b0),
        .lane1_clk(lane1_clk), .lane1_rst_n(1'b1),
        .lane1_valid(1'b0), .lane1_ready(lane1_ready),
        .lane1_data(8'h00), .lane1_sop(1'b0), .lane1_eop(1'b0),
        .bond_clk(bond_clk),
        .ctrl_rx_valid(ctrl_rx_valid), .ctrl_rx_ready(1'b1),
        .ctrl_rx_body(ctrl_rx_body), .ctrl_rx_body_length(ctrl_rx_body_length),
        .ctrl_rx_session_id(ctrl_rx_session_id), .ctrl_rx_lane(ctrl_rx_lane),
        .local_byte_limit(local_byte_limit), .local_packet_limit(local_packet_limit),
        .credit_error(credit_error),
        .out_valid(out_valid), .out_ready(1'b1), .out_data(out_data),
        .out_sop(out_sop), .out_eop(out_eop), .out_packet_sequence(out_packet_sequence),
        .lane0_frame_error(lane0_frame_error), .lane1_frame_error(lane1_frame_error),
        .packet_error(packet_error),
        .debug_rx_error_sources(debug_rx_error_sources)
    );

    wire duplicate = debug_rx_error_sources[8];
    reg watch = 0, spurious = 0;
    always @(posedge bond_clk) if(watch && duplicate) spurious <= 1'b1;

    integer errors = 0;
    integer phase, k;

    task set_lane0(input v, input [7:0] id);
        begin force dut.lane0_mapping_valid = v; force dut.lane0_remote_lane_id = id; end
    endtask
    task set_lane1(input v, input [7:0] id);
        begin force dut.lane1_mapping_valid = v; force dut.lane1_remote_lane_id = id; end
    endtask
    task wait_bond(input integer n);
        integer i; begin for(i=0;i<n;i=i+1) @(posedge bond_clk); end
    endtask

    // Change lane 0's mapping in two steps that straddle a bonding-clock
    // edge: the first change lands ph+0.5 ns before the edge (10 ns period),
    // the second one 0.5 ns after it.
    task lane0_split(input first_is_id, input v, input [7:0] id, input integer ph);
        begin
            @(posedge bond_clk); #(9.5 - ph);
            if(first_is_id) force dut.lane0_remote_lane_id = id;
            else force dut.lane0_mapping_valid = v;
            @(posedge bond_clk); #0.5;
            if(first_is_id) force dut.lane0_mapping_valid = v;
            else force dut.lane0_remote_lane_id = id;
            wait_bond(12);
        end
    endtask

    initial begin
        set_lane0(1'b0, 8'd0); set_lane1(1'b0, 8'd1);  // Reset defaults.
        #40 bond_rst_n = 1; control_rst_n = 1;
        wait_bond(10);

        // Crossed cables: lane 0 learns ID 1, lane 1 learns ID 0.
        set_lane0(1'b1, 8'd1); set_lane1(1'b1, 8'd0);
        wait_bond(12);
        watch = 1;
        for(phase=0; phase<9; phase=phase+1) begin
            // Lane 0 RX reset: ID back to 0 seen before VALID drops.
            lane0_split(1'b1, 1'b0, 8'd0, phase);
            // Relearn: VALID seen before the ID becomes 1.
            lane0_split(1'b0, 1'b1, 8'd1, phase);
        end
        watch = 0;
        if(spurious) begin
            $display("FAIL: a lane-mapping change mid-sample flagged a duplicate lane ID");
            errors = errors + 1;
        end
        if(lane0_frame_error || lane1_frame_error) begin
            $display("FAIL: lane frame error after the mapping changes");
            errors = errors + 1;
        end

        // A real duplicate: both lanes stable on ID 0.
        set_lane0(1'b1, 8'd0);
        k = 0;
        while(!duplicate && k < 20) begin @(posedge bond_clk); k = k + 1; end
        if(!duplicate || !lane0_frame_error || !lane1_frame_error) begin
            $display("FAIL: a stable duplicate lane ID was not flagged");
            errors = errors + 1;
        end

        // Lane 0 relearns (RX reset): the verdict is cleared, then the right
        // mapping is not flagged.
        set_lane0(1'b0, 8'd0);
        wait_bond(6);
        if(duplicate) begin
            $display("FAIL: the duplicate flag did not clear when lane 0 relearned its mapping");
            errors = errors + 1;
        end
        set_lane0(1'b1, 8'd1);
        wait_bond(12);
        if(duplicate || lane0_frame_error || lane1_frame_error) begin
            $display("FAIL: error flagged after lane 0 relearned the right mapping");
            errors = errors + 1;
        end

        if(errors == 0) $display("PASS: tb_bonded_lane_map_race");
        else $display("FAIL: tb_bonded_lane_map_race (%0d errors)", errors);
        $finish;
    end
endmodule
