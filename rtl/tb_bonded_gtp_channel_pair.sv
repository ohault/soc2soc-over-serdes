// SPDX-License-Identifier: BSD-2-Clause
`timescale 1ns/1ps
// Two bonded PHY-word nodes with the Acorn configuration (2 symbols and 1 data
// byte per PHY word, 100 MHz bonding clocks, 125 MHz PHY clocks) joined by a
// GTP-like channel instead of handshaked FIFOs:
//   - TX ready is always 1 and the PHY encodes the word presented every cycle;
//   - RX valid is always 1 and RX ready is ignored (the PHY cannot be stalled);
//   - each RX clock is the remote TX clock (recovered clock); cables crossed.
// Scenario (hardware bring-up failures, 2026-12-12):
//   - A's RX lanes qualify only after B's first HELLO was sent (lost HELLO,
//     then READY before HELLO, then resent HELLOs with a non-zero sequence);
//   - both peers then exchange 64-byte packets (~50 MB/s per direction);
//   - keepalive PING/PONG runs under traffic (CONTROL frames arrive once per
//     lane, so every PING and PONG is received twice).
// Pass: both sessions established and still active at the end, no fault, no
// PHY or frame error, and packets received and checked in both directions.
module tb_bonded_gtp_channel_pair #(parameter integer PHY_RX_FIFO_DEPTH=64,
                                    parameter integer GAP_CYCLES=112,
                                    parameter integer RXIMPL=0,
    // RX lane front end of the nodes (RX_LANE_IMPL; 1 needs RXIMPL=1).
    parameter integer RXLANE=0,
    // Lane DATA encoders without the dead cycle per beat (TX_LANE_PREFETCH).
    parameter integer PREFETCH=0);
    reg bond_a=0,bond_b=0,a_tx0=0,a_tx1=0,b_tx0=0,b_tx1=0;
    always #5      bond_a=~bond_a;
    always #5.0007 bond_b=~bond_b;
    always #4      a_tx0=~a_tx0;
    always #4.0003 a_tx1=~a_tx1;
    always #3.9997 b_tx0=~b_tx0;
    always #4.0002 b_tx1=~b_tx1;
    wire a_rx0=b_tx1, b_rx1=a_tx0, a_rx1=b_tx0, b_rx0=a_tx1;

    reg bond_rst_n=0,tx_rst_n_a=0,tx_rst_n_b=0;
    reg rxq_a=0,rxq_b=0,up_a=0,up_b=0;

    wire [15:0] a0_txd,a1_txd,b0_txd,b1_txd;
    wire [1:0] a0_txc,a1_txc,b0_txc,b1_txc;
    wire a0_txv,a1_txv,b0_txv,b1_txv;
    reg [17:0] w_a0=0,w_a1=0,w_b0=0,w_b1=0;
    always @(posedge a_tx0) w_a0<={a0_txc,a0_txd};
    always @(posedge a_tx1) w_a1<={a1_txc,a1_txd};
    always @(posedge b_tx0) w_b0<={b0_txc,b0_txd};
    always @(posedge b_tx1) w_b1<={b1_txc,b1_txd};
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

    // Back-to-back 64-byte packets (16 x 32-bit beats), GAP_CYCLES idle cycles
    // after each one, while the local session is active.
    reg [3:0] beat_a=0,beat_b=0;
    reg [31:0] data_a=0,data_b=0;
    integer gap_a=0,gap_b=0,tx_pkts_a=0,tx_pkts_b=0,rx_pkts_a=0,rx_pkts_b=0;
    wire gen_v_a=act_a && gap_a==0, gen_v_b=act_b && gap_b==0;
    always @(posedge bond_a)
        if(gap_a>0) gap_a<=gap_a-1;
        else if(gen_v_a && a_txr) begin
            beat_a<=beat_a+1'b1; data_a<=data_a+1;
            if(beat_a==15) begin tx_pkts_a=tx_pkts_a+1; gap_a<=GAP_CYCLES; end
        end
    always @(posedge bond_b)
        if(gap_b>0) gap_b<=gap_b-1;
        else if(gen_v_b && b_txr) begin
            beat_b<=beat_b+1'b1; data_b<=data_b+1;
            if(beat_b==15) begin tx_pkts_b=tx_pkts_b+1; gap_b<=GAP_CYCLES; end
        end
    always @(posedge bond_a) if(a_rxv && a_rxe) rx_pkts_a=rx_pkts_a+1;
    always @(posedge bond_b) if(b_rxv && b_rxe) rx_pkts_b=rx_pkts_b+1;

    bonded_two_lane_phy_word_node #(
        .RX_STORE_IMPL(RXIMPL),.RX_LANE_IMPL(RXLANE),.TX_LANE_PREFETCH(PREFETCH),.DATA_WIDTH(32),.KEEP_WIDTH(4),.SYMBOLS_PER_WORD(2),.PHY_DATA_BYTES_PER_WORD(1),
        .PHY_RX_FIFO_DEPTH(PHY_RX_FIFO_DEPTH),.RX_PHY_STALLABLE(0),
        .LOCAL_PEER_ID(64'd1),.EXPECTED_PEER_ID(64'd2),.SESSION_ID(64'd1),.PROFILE_ID(16'd1),
        .MAX_PACKET_BYTES(4096),.MAX_PAYLOAD(16'd4096),.PING_INTERVAL_CYCLES(32'd15000)
    ) node_a (
        .bond_clk(bond_a),.bond_rst_n(bond_rst_n),.lane0_up(up_a),.lane1_up(up_a),
        .lane0_tx_clk(a_tx0),.lane0_tx_rst_n(tx_rst_n_a),.lane0_phy_tx_valid(a0_txv),.lane0_phy_tx_ready(1'b1),
        .lane0_phy_tx_data(a0_txd),.lane0_phy_tx_ctrl(a0_txc),
        .lane0_rx_clk(a_rx0),.lane0_rx_rst_n(tx_rst_n_a && rxq_a),.lane0_phy_rx_valid(1'b1),.lane0_phy_rx_ready(unused_a0),
        .lane0_phy_rx_data(r_a0[15:0]),.lane0_phy_rx_ctrl(r_a0[17:16]),
        .lane1_tx_clk(a_tx1),.lane1_tx_rst_n(tx_rst_n_a),.lane1_phy_tx_valid(a1_txv),.lane1_phy_tx_ready(1'b1),
        .lane1_phy_tx_data(a1_txd),.lane1_phy_tx_ctrl(a1_txc),
        .lane1_rx_clk(a_rx1),.lane1_rx_rst_n(tx_rst_n_a && rxq_a),.lane1_phy_rx_valid(1'b1),.lane1_phy_rx_ready(unused_a1),
        .lane1_phy_rx_data(r_a1[15:0]),.lane1_phy_rx_ctrl(r_a1[17:16]),
        .tx_valid(gen_v_a),.tx_ready(a_txr),.tx_data(data_a),.tx_keep(4'hf),
        .tx_sop(beat_a==0),.tx_eop(beat_a==15),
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
        .MAX_PACKET_BYTES(4096),.MAX_PAYLOAD(16'd4096),.PING_INTERVAL_CYCLES(32'd15000)
    ) node_b (
        .bond_clk(bond_b),.bond_rst_n(bond_rst_n),.lane0_up(up_b),.lane1_up(up_b),
        .lane0_tx_clk(b_tx0),.lane0_tx_rst_n(tx_rst_n_b),.lane0_phy_tx_valid(b0_txv),.lane0_phy_tx_ready(1'b1),
        .lane0_phy_tx_data(b0_txd),.lane0_phy_tx_ctrl(b0_txc),
        .lane0_rx_clk(b_rx0),.lane0_rx_rst_n(tx_rst_n_b && rxq_b),.lane0_phy_rx_valid(1'b1),.lane0_phy_rx_ready(unused_b0),
        .lane0_phy_rx_data(r_b0[15:0]),.lane0_phy_rx_ctrl(r_b0[17:16]),
        .lane1_tx_clk(b_tx1),.lane1_tx_rst_n(tx_rst_n_b),.lane1_phy_tx_valid(b1_txv),.lane1_phy_tx_ready(1'b1),
        .lane1_phy_tx_data(b1_txd),.lane1_phy_tx_ctrl(b1_txc),
        .lane1_rx_clk(b_rx1),.lane1_rx_rst_n(tx_rst_n_b && rxq_b),.lane1_phy_rx_valid(1'b1),.lane1_phy_rx_ready(unused_b1),
        .lane1_phy_rx_data(r_b1[15:0]),.lane1_phy_rx_ctrl(r_b1[17:16]),
        .tx_valid(gen_v_b),.tx_ready(b_txr),.tx_data(data_b),.tx_keep(4'hf),
        .tx_sop(beat_b==0),.tx_eop(beat_b==15),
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

    // Any fault or error once both peers have come up fails the test.
    reg both_up=0;
    always @(posedge bond_a) begin
        if(act_a && act_b) both_up<=1;
        if(both_up && (flt_a || flt_b || !act_a || !act_b ||
                       ptx_a || ptx_b || prx_a || prx_b || tfe_a || tfe_b || rfe_a || rfe_b ||
                       cr_a || cr_b || tpe_a || tpe_b || rpe_a || rpe_b)) begin
            $display("FAIL at %0t: act=%b%b fault=%b%b ptx=%b/%b prx=%b/%b tfe=%b/%b rfe=%b/%b",
                     $time,act_a,act_b,flt_a,flt_b,ptx_a,ptx_b,prx_a,prx_b,tfe_a,tfe_b,rfe_a,rfe_b);
            $fatal(1);
        end
    end

    initial begin
        #200 bond_rst_n=1;
        #20000 tx_rst_n_a=1; tx_rst_n_b=1;
        // B's RX qualifies first: its lanes come up and it sends HELLO while
        // A's RX lanes are still held in reset, so that HELLO is lost.
        #33000 rxq_b=1; #100 up_b=1;
        #30000 rxq_a=1; #100 up_a=1;
        #600000;
        if(!(act_a && act_b) || !both_up) begin
            $display("FAIL: session not established (act=%b%b fault=%b%b rfe=%b/%b)",
                     act_a,act_b,flt_a,flt_b,rfe_a,rfe_b);
            $fatal(1);
        end
        if(pings_a<2 || pings_b<2) begin
            $display("FAIL: keepalive not exercised (pings %0d/%0d)",pings_a,pings_b);
            $fatal(1);
        end
        if(rx_pkts_a<100 || rx_pkts_b<100 || rx_pkts_a+4<tx_pkts_b || rx_pkts_b+4<tx_pkts_a) begin
            $display("FAIL: packets A tx=%0d rx=%0d, B tx=%0d rx=%0d",tx_pkts_a,rx_pkts_a,tx_pkts_b,rx_pkts_b);
            $fatal(1);
        end
        $display("PASS: GTP-like channel pair, lost HELLO recovered, %0d/%0d pings, packets A tx=%0d rx=%0d, B tx=%0d rx=%0d",
                 pings_a,pings_b,tx_pkts_a,rx_pkts_a,tx_pkts_b,rx_pkts_b);
        $finish;
    end
endmodule
