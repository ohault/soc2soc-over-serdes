// SPDX-License-Identifier: BSD-2-Clause
`timescale 1ns/1ps
// One-sided SoC resets on the GTP-like channel pair of tb_bonded_gtp_channel_pair
// (Acorn configuration, PHY RX not stallable, RX clock = remote TX clock, crossed
// cables, 64-byte packets in both directions, keepalives running).
// Sequence: cold start, reset of the lower peer A alone (it reboots at its initial
// session ID), reset of the higher peer B alone (A restarts with the next epoch),
// then A again (its HELLO now carries an epoch lower than B's last one).
// While a peer is in reset, its PHY keeps sending decodable but unframed data
// words (as the Acorn GTPs do while the SoC restarts), so the other peer's lanes
// stay qualified and no physical RX reset clears its receivers.
// Pass: after each reset, both sessions active without fault and packets flowing
// in both directions again.
module tb_bonded_gtp_one_side_reset #(parameter integer PHY_RX_FIFO_DEPTH=64,
                                    parameter integer GAP_CYCLES=112,
                                    parameter integer RXIMPL=0,
    // RX lane front end of the nodes (RX_LANE_IMPL; 1 needs RXIMPL=1).
    parameter integer RXLANE=0,
    // Lane DATA encoders without the dead cycle per beat (TX_LANE_PREFETCH).
    parameter integer PREFETCH=0,
                                    // Packet size in 32-bit beats (16 = 64 bytes, up to 1024),
                                    // and TX_LANE_FIFO_BEATS and LANE_POLICY of both nodes.
                                    parameter integer BEATS=16,
                                    parameter integer TXFIFO=0, parameter integer POLICY=0);
    reg bond_a=0,bond_b=0,a_tx0=0,a_tx1=0,b_tx0=0,b_tx1=0;
    always #5      bond_a=~bond_a;
    always #5.0007 bond_b=~bond_b;
    always #4      a_tx0=~a_tx0;
    always #4.0003 a_tx1=~a_tx1;
    always #3.9997 b_tx0=~b_tx0;
    always #4.0002 b_tx1=~b_tx1;
    wire a_rx0=b_tx1, b_rx1=a_tx0, a_rx1=b_tx0, b_rx0=a_tx1;

    reg bond_rst_n_a=0,bond_rst_n_b=0,tx_rst_n_a=0,tx_rst_n_b=0;
    reg rxq_a=0,rxq_b=0,up_a=0,up_b=0;

    wire [15:0] a0_txd,a1_txd,b0_txd,b1_txd;
    wire [1:0] a0_txc,a1_txc,b0_txc,b1_txc;
    wire a0_txv,a1_txv,b0_txv,b1_txv;
    reg [17:0] w_a0=0,w_a1=0,w_b0=0,w_b1=0;
    reg garbage_a=0,garbage_b=0;
    always @(posedge a_tx0) w_a0<=garbage_a ? {2'b00,w_a0[15:0]+16'h0101} : {a0_txc,a0_txd};
    always @(posedge a_tx1) w_a1<=garbage_a ? {2'b00,w_a1[15:0]+16'h0101} : {a1_txc,a1_txd};
    always @(posedge b_tx0) w_b0<=garbage_b ? {2'b00,w_b0[15:0]+16'h0101} : {b0_txc,b0_txd};
    always @(posedge b_tx1) w_b1<=garbage_b ? {2'b00,w_b1[15:0]+16'h0101} : {b1_txc,b1_txd};
    reg [17:0] r_a0=0,r_a1=0,r_b0=0,r_b1=0;
    always @(posedge a_rx0) r_a0<=w_b1;
    always @(posedge a_rx1) r_a1<=w_b0;
    always @(posedge b_rx0) r_b0<=w_a1;
    always @(posedge b_rx1) r_b1<=w_a0;

    wire act_a,act_b,flt_a,flt_b,cr_a,cr_b,tpe_a,tpe_b,rpe_a,rpe_b;
    wire [1:0] ptx_a,ptx_b,prx_a,prx_b,tfe_a,tfe_b,rfe_a,rfe_b;
    wire a_rxv,b_rxv,a_rxs,a_rxe,b_rxs,b_rxe,a_txr,b_txr;
    wire [7:0] a_rxd,b_rxd;
    wire [31:0] a_seq,b_seq;
    wire unused_a0,unused_a1,unused_b0,unused_b1;
    // Packets each way required within 400 us after a reset. The byte-wide
    // receive port takes ~41 us per 4 KB packet and the session comes up
    // ~250 us into the first window.
    localparam integer MIN_PKTS = (BEATS > 64) ? 3 : 50;

    // Back-to-back packets of BEATS 32-bit beats, GAP_CYCLES idle cycles after
    // each one, while the local session is active.
    reg [10:0] beat_a=0,beat_b=0;
    reg [31:0] data_a=0,data_b=0;
    integer gap_a=0,gap_b=0,tx_pkts_a=0,tx_pkts_b=0,rx_pkts_a=0,rx_pkts_b=0;
    wire gen_v_a=act_a && gap_a==0, gen_v_b=act_b && gap_b==0;
    always @(posedge bond_a)
        if(gap_a>0) gap_a<=gap_a-1;
        else if(gen_v_a && a_txr) begin
            beat_a<=(beat_a==BEATS-1) ? 0 : beat_a+1'b1; data_a<=data_a+1;
            if(beat_a==BEATS-1) begin tx_pkts_a=tx_pkts_a+1; gap_a<=GAP_CYCLES; end
        end
    always @(posedge bond_b)
        if(gap_b>0) gap_b<=gap_b-1;
        else if(gen_v_b && b_txr) begin
            beat_b<=(beat_b==BEATS-1) ? 0 : beat_b+1'b1; data_b<=data_b+1;
            if(beat_b==BEATS-1) begin tx_pkts_b=tx_pkts_b+1; gap_b<=GAP_CYCLES; end
        end
    always @(posedge bond_a) if(a_rxv && a_rxe) rx_pkts_a=rx_pkts_a+1;
    always @(posedge bond_b) if(b_rxv && b_rxe) rx_pkts_b=rx_pkts_b+1;

    bonded_two_lane_phy_word_node #(
        .RX_STORE_IMPL(RXIMPL),.RX_LANE_IMPL(RXLANE),.TX_LANE_PREFETCH(PREFETCH),.DATA_WIDTH(32),.KEEP_WIDTH(4),.SYMBOLS_PER_WORD(2),.PHY_DATA_BYTES_PER_WORD(1),
        .PHY_RX_FIFO_DEPTH(PHY_RX_FIFO_DEPTH),.RX_PHY_STALLABLE(0),
        .LOCAL_PEER_ID(64'd1),.EXPECTED_PEER_ID(64'd2),.SESSION_ID(64'd1),.PROFILE_ID(16'd1),
        .MAX_PACKET_BYTES(4096),.MAX_PAYLOAD(16'd4096),.PING_INTERVAL_CYCLES(32'd15000),
        .TX_LANE_FIFO_BEATS(TXFIFO),.LANE_POLICY(POLICY)
    ) node_a (
        .bond_clk(bond_a),.bond_rst_n(bond_rst_n_a),.lane0_up(up_a),.lane1_up(up_a),
        .lane0_tx_clk(a_tx0),.lane0_tx_rst_n(tx_rst_n_a),.lane0_phy_tx_valid(a0_txv),.lane0_phy_tx_ready(1'b1),
        .lane0_phy_tx_data(a0_txd),.lane0_phy_tx_ctrl(a0_txc),
        .lane0_rx_clk(a_rx0),.lane0_rx_rst_n(tx_rst_n_a && rxq_a),.lane0_phy_rx_valid(1'b1),.lane0_phy_rx_ready(unused_a0),
        .lane0_phy_rx_data(r_a0[15:0]),.lane0_phy_rx_ctrl(r_a0[17:16]),
        .lane1_tx_clk(a_tx1),.lane1_tx_rst_n(tx_rst_n_a),.lane1_phy_tx_valid(a1_txv),.lane1_phy_tx_ready(1'b1),
        .lane1_phy_tx_data(a1_txd),.lane1_phy_tx_ctrl(a1_txc),
        .lane1_rx_clk(a_rx1),.lane1_rx_rst_n(tx_rst_n_a && rxq_a),.lane1_phy_rx_valid(1'b1),.lane1_phy_rx_ready(unused_a1),
        .lane1_phy_rx_data(r_a1[15:0]),.lane1_phy_rx_ctrl(r_a1[17:16]),
        .tx_valid(gen_v_a),.tx_ready(a_txr),.tx_data(data_a),.tx_keep(4'hf),
        .tx_sop(beat_a==0),.tx_eop(beat_a==BEATS-1),
        .rx_valid(a_rxv),.rx_ready(1'b1),.rx_data(a_rxd),.rx_sop(a_rxs),.rx_eop(a_rxe),.rx_packet_sequence(a_seq),
        .session_active(act_a),.control_fault(flt_a),.rx_credit_error(cr_a),
        .tx_packet_error(tpe_a),.rx_packet_error(rpe_a),
        .lane0_phy_tx_error(ptx_a[0]),.lane1_phy_tx_error(ptx_a[1]),
        .lane0_phy_rx_error(prx_a[0]),.lane1_phy_rx_error(prx_a[1]),
        .lane0_tx_frame_error(tfe_a[0]),.lane1_tx_frame_error(tfe_a[1]),
        .lane0_rx_frame_error(rfe_a[0]),.lane1_rx_frame_error(rfe_a[1])
    );

    bonded_two_lane_phy_word_node #(
        .RX_STORE_IMPL(RXIMPL),.RX_LANE_IMPL(RXLANE),.TX_LANE_PREFETCH(PREFETCH),.DATA_WIDTH(32),.KEEP_WIDTH(4),.SYMBOLS_PER_WORD(2),.PHY_DATA_BYTES_PER_WORD(1),
        .PHY_RX_FIFO_DEPTH(PHY_RX_FIFO_DEPTH),.RX_PHY_STALLABLE(0),
        .LOCAL_PEER_ID(64'd2),.EXPECTED_PEER_ID(64'd1),.SESSION_ID(64'd1),.PROFILE_ID(16'd1),
        .MAX_PACKET_BYTES(4096),.MAX_PAYLOAD(16'd4096),.PING_INTERVAL_CYCLES(32'd15000),
        .TX_LANE_FIFO_BEATS(TXFIFO),.LANE_POLICY(POLICY)
    ) node_b (
        .bond_clk(bond_b),.bond_rst_n(bond_rst_n_b),.lane0_up(up_b),.lane1_up(up_b),
        .lane0_tx_clk(b_tx0),.lane0_tx_rst_n(tx_rst_n_b),.lane0_phy_tx_valid(b0_txv),.lane0_phy_tx_ready(1'b1),
        .lane0_phy_tx_data(b0_txd),.lane0_phy_tx_ctrl(b0_txc),
        .lane0_rx_clk(b_rx0),.lane0_rx_rst_n(tx_rst_n_b && rxq_b),.lane0_phy_rx_valid(1'b1),.lane0_phy_rx_ready(unused_b0),
        .lane0_phy_rx_data(r_b0[15:0]),.lane0_phy_rx_ctrl(r_b0[17:16]),
        .lane1_tx_clk(b_tx1),.lane1_tx_rst_n(tx_rst_n_b),.lane1_phy_tx_valid(b1_txv),.lane1_phy_tx_ready(1'b1),
        .lane1_phy_tx_data(b1_txd),.lane1_phy_tx_ctrl(b1_txc),
        .lane1_rx_clk(b_rx1),.lane1_rx_rst_n(tx_rst_n_b && rxq_b),.lane1_phy_rx_valid(1'b1),.lane1_phy_rx_ready(unused_b1),
        .lane1_phy_rx_data(r_b1[15:0]),.lane1_phy_rx_ctrl(r_b1[17:16]),
        .tx_valid(gen_v_b),.tx_ready(b_txr),.tx_data(data_b),.tx_keep(4'hf),
        .tx_sop(beat_b==0),.tx_eop(beat_b==BEATS-1),
        .rx_valid(b_rxv),.rx_ready(1'b1),.rx_data(b_rxd),.rx_sop(b_rxs),.rx_eop(b_rxe),.rx_packet_sequence(b_seq),
        .session_active(act_b),.control_fault(flt_b),.rx_credit_error(cr_b),
        .tx_packet_error(tpe_b),.rx_packet_error(rpe_b),
        .lane0_phy_tx_error(ptx_b[0]),.lane1_phy_tx_error(ptx_b[1]),
        .lane0_phy_rx_error(prx_b[0]),.lane1_phy_rx_error(prx_b[1]),
        .lane0_tx_frame_error(tfe_b[0]),.lane1_tx_frame_error(tfe_b[1]),
        .lane0_rx_frame_error(rfe_b[0]),.lane1_rx_frame_error(rfe_b[1])
    );

    // Shorten the HELLO/READY retry so the lost-HELLO recovery fits the run.
    defparam node_a.node.control_manager.HELLO_RETRY_CYCLES = 20000;
    defparam node_b.node.control_manager.HELLO_RETRY_CYCLES = 20000;

    integer pings_a=0,pings_b=0;
    always @(posedge bond_a) if(node_a.node.control_manager.tx_handshake &&
                                node_a.node.control_manager.ctrl_tx_body[207:200]==8'h04) pings_a=pings_a+1;
    always @(posedge bond_b) if(node_b.node.control_manager.tx_handshake &&
                                node_b.node.control_manager.ctrl_tx_body[207:200]==8'h04) pings_b=pings_b+1;


    task show(input [8*24-1:0] what); begin
        $display("%9.1f us %0s: prx=%b/%b act=%b%b flt=%b%b sid A=%0d B=%0d | pkts A rx=%0d B rx=%0d", $realtime/1000.0, what, prx_a, prx_b,
            act_a,act_b,flt_a,flt_b, node_a.node.control_manager.active_session_id, node_b.node.control_manager.active_session_id, rx_pkts_a, rx_pkts_b);
    end endtask
    // Reset one whole SoC: bonding logic, TX and RX lanes; requalify like the Acorn.
    task reset_a; begin
        bond_rst_n_a=0; tx_rst_n_a=0; rxq_a=0; up_a=0; garbage_a=1;  // B stays qualified
        #20000 bond_rst_n_a=1; #20000 tx_rst_n_a=1; garbage_a=0;
        #35000 rxq_a=1; #100 up_a=1;
    end endtask
    task reset_b; begin
        bond_rst_n_b=0; tx_rst_n_b=0; rxq_b=0; up_b=0; garbage_b=1;
        #20000 bond_rst_n_b=1; #20000 tx_rst_n_b=1; garbage_b=0;
        #35000 rxq_b=1; #100 up_b=1;
    end endtask
    integer pa, pb;
    task check(input [8*24-1:0] what); begin
        pa=rx_pkts_a; pb=rx_pkts_b; #400000; show(what);
        if(!(act_a && act_b) || flt_a || flt_b || rx_pkts_a<pa+MIN_PKTS || rx_pkts_b<pb+MIN_PKTS) begin
            $display("FAIL: %0s", what); $fatal(1);
        end
    end endtask
    initial begin
        #200 bond_rst_n_a=1; bond_rst_n_b=1;
        #20000 tx_rst_n_a=1; tx_rst_n_b=1;
        #33000 rxq_b=1; #100 up_b=1; #30000 rxq_a=1; #100 up_a=1;
        check("cold start");
        reset_a; check("after reset of A");
        reset_b; check("after reset of B");
        reset_a; check("after 2nd reset of A");
        $display("PASS: one-sided resets recovered");
        $finish;
    end
endmodule
