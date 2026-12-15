// SPDX-License-Identifier: BSD-2-Clause
`timescale 1ns/1ps
// DATA pacing under full offered load. Two bonded nodes with the Acorn
// parameters (2.5 Gb/s GTP-like lanes, 16-bit words carrying one payload
// byte, 100 MHz bonding clocks, 64-word PHY RX FIFOs that cannot be stalled),
// joined by crossed lanes: TX ready always 1, TX valid ignored (the stale word
// is repeated), RX valid always 1, RX clock = remote TX clock. Both sides send
// back-to-back 256-byte packets. Without pacing, a packet leaves on one lane at
// 125 MB/s while the receiver stores at most one byte per bonding cycle, and
// the PHY RX FIFO overflows within microseconds. With pacing at 0.9 byte per
// cycle, the sessions must stay up without PHY or frame errors, every packet
// must be received, and each direction must carry 80 to 90 MB/s.
module tb_bonded_tx_pacing #(parameter integer GAP=0, parameter integer FIFO=64, parameter integer RUN_US=200,
    parameter integer BEATS=64, parameter integer NUM=90, parameter integer DEN=100, parameter integer BURST=64,
    parameter integer OVH=0, parameter real MIN_MBPS=80.0, parameter real MAX_MBPS=91.0,
    // The receiving application accepts one byte every RX_EVERY bonding cycles.
    parameter integer RX_EVERY=1,
    // Receive window (packets in flight) and CREDIT batching (every CUP
    // packets, CUP KB or 20 us; CUP=1 advertises every change).
    parameter integer WIN=4, parameter integer CUP=1,
    // MIXED=1: packet n has the size of soc2soc/bonded_tester.py's mixed mode
    // (4 bytes to 4 KB, in equal shares) instead of BEATS beats. MIXED=2:
    // 4 KB and 4-byte packets alternate.
    parameter integer MIXED=0,
    // Per-lane RX elastic FIFO (bytes): it must absorb what arrives on a lane
    // while its decoder outputs a validated frame (see bonded_wire_rx_lane).
    parameter integer ELASTIC=64,
    // RX payload store of both nodes (RX_STORE_IMPL of bonded_two_lane_rx), or
    // of each node: RXIMPL_A=0 with RXIMPL_B=1 joins a slot-store node and a
    // packet-ring node.
    parameter integer RXIMPL=0, parameter integer RXIMPL_A=RXIMPL, parameter integer RXIMPL_B=RXIMPL,
    // Packet-ring receive store sizing (RX_STORE_IMPL=1): packet grant, words
    // per lane ring, byte grant and descriptor queue depth; the defaults are
    // the RTL defaults for the window WIN. CUPB is the CREDIT batching byte
    // threshold (default CUP KB).
    parameter integer PKTS=WIN, parameter integer STORE=WIN*1024, parameter integer CBYTES=WIN*4096,
    parameter integer QDEPTH=16, parameter integer CUPB=(CUP==1 ? 1 : CUP*1024),
    // PROFILE_ID of each node. With different profiles no session may come up
    // (EXPECT_NO_SESSION=1): the bench then checks that for 400 us.
    parameter integer PROF_A=1, parameter integer PROF_B=1, parameter integer EXPECT_NO_SESSION=0,
    // The receiving application of both nodes stops for STOP_US once traffic
    // flows, then resumes, before the measurement.
    parameter integer STOP_US=0,
    // Application RX port width of both nodes (APP_RX_WIDTH): 8 or 32 (32
    // needs the packet-ring store; the slow reader then takes one word every
    // RX_EVERY cycles).
    parameter integer RXW=8,
    // TX lane-clock packet FIFO in beats (TX_LANE_FIFO_BEATS, 0 = none) and
    // lane choice (LANE_POLICY) of both nodes.
    parameter integer TXFIFO=0, parameter integer POLICY=0,
    // RX lane front end of both nodes (RX_LANE_IMPL): 1 = stall-free parser
    // on the PHY words (no elastic FIFO).
    parameter integer RXLANE=0,
    // TX lane encoders without the dead cycle per beat (TX_LANE_PREFETCH).
    parameter integer PREFETCH=0);
    defparam node_a.node.control_manager.HELLO_RETRY_CYCLES = 20000;
    defparam node_b.node.control_manager.HELLO_RETRY_CYCLES = 20000;
    reg bond_a=0,bond_b=0,a_tx0=0,a_tx1=0,b_tx0=0,b_tx1=0;
    always #5      bond_a=~bond_a;
    always #5.0007 bond_b=~bond_b;
    always #4      a_tx0=~a_tx0;
    always #4.0003 a_tx1=~a_tx1;
    always #3.9997 b_tx0=~b_tx0;
    always #4.0002 b_tx1=~b_tx1;
    wire a_rx0=b_tx1, b_rx1=a_tx0, a_rx1=b_tx0, b_rx0=a_tx1;

    reg bond_rst_n_a=0,bond_rst_n_b=0,tx_rst_n_a=0,tx_rst_n_b=0;
    reg rxq_a0=0,rxq_a1=0,rxq_b0=0,rxq_b1=0;
    reg up_a0=0,up_a1=0,up_b0=0,up_b1=0;

    wire [15:0] a0_txd,a1_txd,b0_txd,b1_txd; wire [1:0] a0_txc,a1_txc,b0_txc,b1_txc;
    wire a0_txv,a1_txv,b0_txv,b1_txv;
    // GTP encoder input: samples data/ctrl every TX clock regardless of valid.
    reg [17:0] w_a0=0,w_a1=0,w_b0=0,w_b1=0;
    always @(posedge a_tx0) w_a0<={a0_txc,a0_txd};
    always @(posedge a_tx1) w_a1<={a1_txc,a1_txd};
    always @(posedge b_tx0) w_b0<={b0_txc,b0_txd};
    always @(posedge b_tx1) w_b1<={b1_txc,b1_txd};
    // Receiver output registered in the recovered clock (= remote TX clock).
    reg [17:0] r_a0=0,r_a1=0,r_b0=0,r_b1=0;
    always @(posedge a_rx0) r_a0<=w_b1;
    always @(posedge a_rx1) r_a1<=w_b0;
    always @(posedge b_rx0) r_b0<=w_a1;
    always @(posedge b_rx1) r_b1<=w_a0;

    wire act_a,act_b,flt_a,flt_b,cr_a,cr_b,tpe_a,tpe_b,rpe_a,rpe_b;
    wire [1:0] ptx_a,ptx_b,prx_a,prx_b,tfe_a,tfe_b,rfe_a,rfe_b;
    wire a_rxv,b_rxv,a_rxv_rdy,b_rxv_rdy;
    wire a_rxv_wv,b_rxv_wv,a_rxv_ws,b_rxv_ws,a_rxv_we,b_rxv_we; wire [31:0] a_rxv_wd,b_rxv_wd; wire [3:0] a_rxv_wk,b_rxv_wk; wire [7:0] a_rxd,b_rxd; wire a_rxs,a_rxe,b_rxs,b_rxe; wire [31:0] a_seq,b_seq;
    wire a_txr,b_txr; wire a0r,a1r,b0r,b1r;

`define NODE(N,IMPL,PROF,PEER,EXP,BCLK,BRST,TXRST,TX0,TX1,RX0,RX1,Q0,Q1,UP0,UP1,R0,R1,ACT,FLT,CR,TPE,RPE,PTX,PRX,TFE,RFE,RXV,RXD,RXS,RXE,SEQ,TXR,T0V,T0D,T0C,T1V,T1D,T1C,RR0,RR1,GV,GD,GS,GE) \
    bonded_two_lane_phy_word_node #(.DATA_WIDTH(32),.KEEP_WIDTH(4),.SYMBOLS_PER_WORD(2), \
        .PHY_DATA_BYTES_PER_WORD(1),.PHY_RX_FIFO_DEPTH(FIFO),.RX_PHY_STALLABLE(0),.RX_STORE_IMPL(IMPL),.APP_RX_WIDTH(RXW), \
        .LOCAL_PEER_ID(PEER),.EXPECTED_PEER_ID(EXP),.SESSION_ID(64'd1),.PROFILE_ID(PROF), \
        .MAX_PACKET_BYTES(4096),.MAX_PAYLOAD(16'd4096),.REORDER_WINDOW(WIN),.RX_ELASTIC_DEPTH(ELASTIC),.CREDIT_UPDATE_PACKETS(CUP),.CREDIT_UPDATE_BYTES(CUPB), \
        .RX_CREDIT_PACKETS(PKTS),.RX_STORE_WORDS(STORE),.RX_CREDIT_BYTES(CBYTES),.RX_DESC_QUEUE_DEPTH(QDEPTH), \
        .CREDIT_UPDATE_DELAY_CYCLES(CUP==1 ? 0 : 2000),.TX_RATE_NUM(NUM),.TX_RATE_DEN(DEN),.TX_RATE_BURST_BYTES(BURST),.TX_RATE_PACKET_OVERHEAD_BYTES(OVH), \
        .TX_LANE_FIFO_BEATS(TXFIFO),.TX_LANE_PREFETCH(PREFETCH),.LANE_POLICY(POLICY),.RX_LANE_IMPL(RXLANE)) N ( \
        .bond_clk(BCLK),.bond_rst_n(BRST),.lane0_up(UP0),.lane1_up(UP1), \
        .lane0_tx_clk(TX0),.lane0_tx_rst_n(TXRST),.lane0_phy_tx_valid(T0V),.lane0_phy_tx_ready(1'b1), \
        .lane0_phy_tx_data(T0D),.lane0_phy_tx_ctrl(T0C), \
        .lane0_rx_clk(RX0),.lane0_rx_rst_n(TXRST & Q0),.lane0_phy_rx_valid(1'b1),.lane0_phy_rx_ready(RR0), \
        .lane0_phy_rx_data(R0[15:0]),.lane0_phy_rx_ctrl(R0[17:16]), \
        .lane1_tx_clk(TX1),.lane1_tx_rst_n(TXRST),.lane1_phy_tx_valid(T1V),.lane1_phy_tx_ready(1'b1), \
        .lane1_phy_tx_data(T1D),.lane1_phy_tx_ctrl(T1C), \
        .lane1_rx_clk(RX1),.lane1_rx_rst_n(TXRST & Q1),.lane1_phy_rx_valid(1'b1),.lane1_phy_rx_ready(RR1), \
        .lane1_phy_rx_data(R1[15:0]),.lane1_phy_rx_ctrl(R1[17:16]), \
        .tx_valid(GV),.tx_ready(TXR),.tx_data(GD),.tx_keep(4'hf),.tx_sop(GS),.tx_eop(GE), \
        .rx_valid(RXV),.rx_ready(RXV``_rdy),.rx_data(RXD),.rx_sop(RXS),.rx_eop(RXE),.rx_packet_sequence(SEQ), \
        .rx_word_valid(RXV``_wv),.rx_word_ready(RXV``_rdy),.rx_word_data(RXV``_wd),.rx_word_keep(RXV``_wk), \
        .rx_word_sop(RXV``_ws),.rx_word_eop(RXV``_we),.rx_word_packet_sequence(), \
        .session_active(ACT),.control_fault(FLT),.rx_credit_error(CR),.tx_packet_error(TPE),.rx_packet_error(RPE), \
        .lane0_phy_tx_error(PTX[0]),.lane1_phy_tx_error(PTX[1]),.lane0_phy_rx_error(PRX[0]),.lane1_phy_rx_error(PRX[1]), \
        .lane0_tx_frame_error(TFE[0]),.lane1_tx_frame_error(TFE[1]),.lane0_rx_frame_error(RFE[0]),.lane1_rx_frame_error(RFE[1]));

    `NODE(node_a,RXIMPL_A,PROF_A,64'd1,64'd2,bond_a,bond_rst_n_a,tx_rst_n_a,a_tx0,a_tx1,a_rx0,a_rx1,rxq_a0,rxq_a1,up_a0,up_a1,r_a0,r_a1,act_a,flt_a,cr_a,tpe_a,rpe_a,ptx_a,prx_a,tfe_a,rfe_a,a_rxv,a_rxd,a_rxs,a_rxe,a_seq,a_txr,a0_txv,a0_txd,a0_txc,a1_txv,a1_txd,a1_txc,a0r,a1r,ga_v,ga_d,ga_s,ga_e)
    `NODE(node_b,RXIMPL_B,PROF_B,64'd2,64'd1,bond_b,bond_rst_n_b,tx_rst_n_b,b_tx0,b_tx1,b_rx0,b_rx1,rxq_b0,rxq_b1,up_b0,up_b1,r_b0,r_b1,act_b,flt_b,cr_b,tpe_b,rpe_b,ptx_b,prx_b,tfe_b,rfe_b,b_rxv,b_rxd,b_rxs,b_rxe,b_seq,b_txr,b0_txv,b0_txd,b0_txc,b1_txv,b1_txd,b1_txc,b0r,b1r,gb_v,gb_d,gb_s,gb_e)


    // Back-to-back 64-byte packets (16 x 32-bit beats) once the session is up.
    reg [15:0] ba=0, bb=0; integer gapa=0, gapb=0; reg [31:0] ca=0, cb=0; integer pa=0, pb=0, ra=0, rb=0;
    wire ga_v=act_a && gapa==0, gb_v=act_b && gapb==0; wire [31:0] ga_d=ca, gb_d=cb;
    function integer mixed_beats(input integer n);
        integer idx; begin
            idx = (n & 7) ^ ((n >> 3) & 7);
            case(idx) 0: mixed_beats=16; 1: mixed_beats=1; 2: mixed_beats=375; 3: mixed_beats=64;
                4: mixed_beats=8; 5: mixed_beats=1024; 6: mixed_beats=32; default: mixed_beats=4; endcase
        end endfunction
    wire [15:0] la = MIXED==2 ? ((pa & 1) ? 0 : 1023) : MIXED ? mixed_beats(pa)-1 : BEATS-1,
                lb = MIXED==2 ? ((pb & 1) ? 0 : 1023) : MIXED ? mixed_beats(pb)-1 : BEATS-1;
    wire ga_s=(ba==0), ga_e=(ba==la), gb_s=(bb==0), gb_e=(bb==lb);
    always @(posedge bond_a) if(gapa>0) gapa<=gapa-1; else if(ga_v && a_txr) begin ba<=(ba==la)?0:ba+1; ca<=ca+1; if(ba==la) begin pa=pa+1; gapa<=GAP; end end
    always @(posedge bond_b) if(gapb>0) gapb<=gapb-1; else if(gb_v && b_txr) begin bb<=(bb==lb)?0:bb+1; cb<=cb+1; if(bb==lb) begin pb=pb+1; gapb<=GAP; end end
    // Slow receiving application: ready one cycle out of RX_EVERY.
    integer rxc_a=0, rxc_b=0;
    always @(posedge bond_a) rxc_a <= (rxc_a==RX_EVERY-1) ? 0 : rxc_a+1;
    always @(posedge bond_b) rxc_b <= (rxc_b==RX_EVERY-1) ? 0 : rxc_b+1;
    reg app_stop=0;
    assign a_rxv_rdy = (rxc_a==0) && !app_stop, b_rxv_rdy = (rxc_b==0) && !app_stop;
    wire a_rx_fire = a_rxv && a_rxv_rdy, b_rx_fire = b_rxv && b_rxv_rdy;
    wire a_w_fire = a_rxv_wv && a_rxv_rdy, b_w_fire = b_rxv_wv && b_rxv_rdy;
    function integer keep_bytes(input [3:0] k); begin keep_bytes = k[0]+k[1]+k[2]+k[3]; end endfunction
    always @(posedge bond_a) if(a_rx_fire && a_rxe || a_w_fire && a_rxv_we) ra=ra+1;
    always @(posedge bond_b) if(b_rx_fire && b_rxe || b_w_fire && b_rxv_we) rb=rb+1;
    // Count control-ish activity on each wire: words with a data symbol.
    integer da0=0,da1=0,db0=0,db1=0;
    always @(posedge a_tx0) if(a0_txc!=2'b11) da0=da0+1;
    always @(posedge a_tx1) if(a1_txc!=2'b11) da1=da1+1;
    always @(posedge b_tx0) if(b0_txc!=2'b11) db0=db0+1;
    always @(posedge b_tx1) if(b1_txc!=2'b11) db1=db1+1;

    // High-water mark of each RX elastic FIFO (storage array plus output
    // register), sampled in its lane clock.
`define ELASTIC_FILL(F) ((((F.wr_ptr - F.rd_ptr) & (2*ELASTIC-1)) + F.out_reg_valid) + 0)
    integer ehw_a0=0, ehw_a1=0, ehw_b0=0, ehw_b1=0;
    generate if(RXLANE==0) begin : elastic_mon
    always @(posedge a_rx0) if(`ELASTIC_FILL(node_a.node.byte_front.lane0_rx_elastic) > ehw_a0) ehw_a0 = `ELASTIC_FILL(node_a.node.byte_front.lane0_rx_elastic);
    always @(posedge a_rx1) if(`ELASTIC_FILL(node_a.node.byte_front.lane1_rx_elastic) > ehw_a1) ehw_a1 = `ELASTIC_FILL(node_a.node.byte_front.lane1_rx_elastic);
    always @(posedge b_rx0) if(`ELASTIC_FILL(node_b.node.byte_front.lane0_rx_elastic) > ehw_b0) ehw_b0 = `ELASTIC_FILL(node_b.node.byte_front.lane0_rx_elastic);
    always @(posedge b_rx1) if(`ELASTIC_FILL(node_b.node.byte_front.lane1_rx_elastic) > ehw_b1) ehw_b1 = `ELASTIC_FILL(node_b.node.byte_front.lane1_rx_elastic);
    end endgenerate

    // High-water marks of the PHY RX FIFOs (words), and with the packet-ring
    // store of the rings (words in use) and descriptor queues (entries).
    integer phw_a0=0, phw_a1=0, phw_b0=0, phw_b1=0, rhw_a=0, rhw_b=0, qhw_a=0, qhw_b=0;
    always @(posedge a_rx0) if(node_a.lane0_bridge.symbol_adapter.count > phw_a0) phw_a0 = node_a.lane0_bridge.symbol_adapter.count;
    always @(posedge a_rx1) if(node_a.lane1_bridge.symbol_adapter.count > phw_a1) phw_a1 = node_a.lane1_bridge.symbol_adapter.count;
    always @(posedge b_rx0) if(node_b.lane0_bridge.symbol_adapter.count > phw_b0) phw_b0 = node_b.lane0_bridge.symbol_adapter.count;
    always @(posedge b_rx1) if(node_b.lane1_bridge.symbol_adapter.count > phw_b1) phw_b1 = node_b.lane1_bridge.symbol_adapter.count;
`define RING_USED(RG) ((RG.wr_spec_ptr - RG.rd_ptr) & (2*STORE-1))
`define QUEUE_USED(Q) ((Q.wr_ptr - Q.rd_ptr) & (2*QDEPTH-1))
    generate if(RXIMPL_A==1) begin : mon_a
        always @(posedge bond_a) begin
            if(`RING_USED(node_a.node.endpoint.rx_path.ring_store.lane0_ring) > rhw_a) rhw_a = `RING_USED(node_a.node.endpoint.rx_path.ring_store.lane0_ring);
            if(`RING_USED(node_a.node.endpoint.rx_path.ring_store.lane1_ring) > rhw_a) rhw_a = `RING_USED(node_a.node.endpoint.rx_path.ring_store.lane1_ring);
            if(`QUEUE_USED(node_a.node.endpoint.rx_path.ring_store.packet_merge.lane0_queue) > qhw_a) qhw_a = `QUEUE_USED(node_a.node.endpoint.rx_path.ring_store.packet_merge.lane0_queue);
            if(`QUEUE_USED(node_a.node.endpoint.rx_path.ring_store.packet_merge.lane1_queue) > qhw_a) qhw_a = `QUEUE_USED(node_a.node.endpoint.rx_path.ring_store.packet_merge.lane1_queue);
        end
    end endgenerate
    generate if(RXIMPL_B==1) begin : mon_b
        always @(posedge bond_b) begin
            if(`RING_USED(node_b.node.endpoint.rx_path.ring_store.lane0_ring) > rhw_b) rhw_b = `RING_USED(node_b.node.endpoint.rx_path.ring_store.lane0_ring);
            if(`RING_USED(node_b.node.endpoint.rx_path.ring_store.lane1_ring) > rhw_b) rhw_b = `RING_USED(node_b.node.endpoint.rx_path.ring_store.lane1_ring);
            if(`QUEUE_USED(node_b.node.endpoint.rx_path.ring_store.packet_merge.lane0_queue) > qhw_b) qhw_b = `QUEUE_USED(node_b.node.endpoint.rx_path.ring_store.packet_merge.lane0_queue);
            if(`QUEUE_USED(node_b.node.endpoint.rx_path.ring_store.packet_merge.lane1_queue) > qhw_b) qhw_b = `QUEUE_USED(node_b.node.endpoint.rx_path.ring_store.packet_merge.lane1_queue);
        end
    end endgenerate

    task check_errors(input [8*24-1:0] where); begin
        if(prx_a!=0 || prx_b!=0 || !act_a || !act_b || flt_a || flt_b || rfe_a!=0 || rfe_b!=0 ||
           ptx_a!=0 || ptx_b!=0 || tfe_a!=0 || tfe_b!=0 || cr_a || cr_b || tpe_a || tpe_b || rpe_a || rpe_b) begin
            report; $fatal(1,"FAIL: overflow, error or session drop %0s at %0.1f us", where, $realtime/1000.0);
        end
    end endtask

    task report; begin
        $display("%8.1f us A: act=%0d flt=%0d ptx=%b prx=%b tfe=%b rfe=%b cr=%0d | B: act=%0d flt=%0d ptx=%b prx=%b tfe=%b rfe=%b cr=%0d | pkts A tx=%0d rx=%0d B tx=%0d rx=%0d",
            $realtime/1000.0, act_a,flt_a,ptx_a,prx_a,tfe_a,rfe_a,cr_a, act_b,flt_b,ptx_b,prx_b,tfe_b,rfe_b,cr_b, pa,ra,pb,rb);
    end endtask

    // Received bytes are checked against the sent counter pattern.
    reg [31:0] ea=0, eb=0; reg [1:0] ia=0, ib=0; integer bad=0, na=0, nb=0;
    always @(posedge bond_a) if(a_rx_fire) na=na+1; else if(a_w_fire) na=na+keep_bytes(a_rxv_wk);
    always @(posedge bond_b) if(b_rx_fire) nb=nb+1; else if(b_w_fire) nb=nb+keep_bytes(b_rxv_wk);
    // 32-bit port: every packet is a whole number of words, so each word must
    // be complete and equal to the next word of the sender's counter.
    always @(posedge bond_a) if(a_w_fire) begin
        if(a_rxv_wk!==4'hf || a_rxv_wd!==eb) bad=bad+1;
        eb<=eb+1;
    end
    always @(posedge bond_b) if(b_w_fire) begin
        if(b_rxv_wk!==4'hf || b_rxv_wd!==ea) bad=bad+1;
        ea<=ea+1;
    end
    always @(posedge bond_a) if(a_rx_fire) begin
        if(a_rxd!==eb[ia*8 +: 8]) bad=bad+1;
        ia<=ia+1; if(ia==3) eb<=eb+1;
    end
    always @(posedge bond_b) if(b_rx_fire) begin
        if(b_rxd!==ea[ib*8 +: 8]) bad=bad+1;
        ib<=ib+1; if(ib==3) ea<=ea+1;
    end

    real t0, mbps_ab, mbps_ba; integer na0, nb0, k;
    initial begin
        #200; tx_rst_n_a=1; bond_rst_n_a=1; #3000; tx_rst_n_b=1; bond_rst_n_b=1;
        #33000; rxq_b1=1; rxq_b0=1;
        #100; up_b1=1; up_b0=1; #30000; rxq_a0=1; rxq_a1=1; #100; up_a0=1; up_a1=1;
        if(EXPECT_NO_SESSION) begin
            // Different profiles: neither side may ever become active.
            k=0; while(!act_a && !act_b && k<400) begin #1000; k=k+1; end
            if(act_a || act_b || na!=0 || nb!=0) begin report; $fatal(1,"FAIL: a session came up between profiles %0d and %0d", PROF_A, PROF_B); end
            $display("profiles %0d and %0d: no session in 400 us, control fault A=%0d B=%0d", PROF_A, PROF_B, flt_a, flt_b);
            $display("PASS: tb_bonded_tx_pacing");
            $finish;
        end
        k=0; while(!(act_a && act_b) && k<200) begin #1000; k=k+1; end
        if(!(act_a && act_b)) begin report; $fatal(1,"FAIL: sessions not established"); end
        // Measure in steady state: once two packets have arrived each way
        // (a 4 KB packet takes ~90 us from the sender to the receiver's output).
        k=0; while((ra<2 || rb<2) && k<1000) begin #1000; k=k+1; end
        if(STOP_US>0) begin
            // Application stopped: the credits must stop the senders before
            // any receive buffer overflows, and traffic must resume after.
            app_stop=1;
            repeat(STOP_US) begin #1000; check_errors("while stopped"); end
            app_stop=0;
            k=0; while(k<100) begin #1000; k=k+1; check_errors("after resume"); end
        end
        t0=$realtime; na0=na; nb0=nb;
        repeat(RUN_US) begin
            #1000; check_errors("while measuring");
        end
        report;
        mbps_ab=(nb-nb0)*1000.0/($realtime-t0);
        mbps_ba=(na-na0)*1000.0/($realtime-t0);
        if(MIXED==2) $display("pacing %0d/%0d, alternating 4 KB and 4-byte packets: A->B %0.1f MB/s, B->A %0.1f MB/s, %0d byte mismatches",
            NUM, DEN, mbps_ab, mbps_ba, bad);
        else if(MIXED) $display("pacing %0d/%0d, mixed-size packets: A->B %0.1f MB/s, B->A %0.1f MB/s, %0d byte mismatches",
            NUM, DEN, mbps_ab, mbps_ba, bad);
        else $display("pacing %0d/%0d, %0d-byte packets: A->B %0.1f MB/s, B->A %0.1f MB/s, %0d byte mismatches",
            NUM, DEN, BEATS*4, mbps_ab, mbps_ba, bad);
        $display("TX lane FIFO %0d beats, lane policy %0d; wire words with data A lanes %0d/%0d, B lanes %0d/%0d",
            TXFIFO, POLICY, da0, da1, db0, db1);
        $display("RX store A=%0d B=%0d, elastic FIFO high-water mark of %0d bytes: A lanes %0d/%0d, B lanes %0d/%0d",
            RXIMPL_A, RXIMPL_B, ELASTIC, ehw_a0, ehw_a1, ehw_b0, ehw_b1);
        $display("high-water marks: PHY RX FIFO of %0d words A %0d/%0d B %0d/%0d; ring of %0d words A %0d B %0d; descriptor queue of %0d A %0d B %0d",
            FIFO, phw_a0, phw_a1, phw_b0, phw_b1, STORE, rhw_a, rhw_b, QDEPTH, qhw_a, qhw_b);
        if(bad!=0) $fatal(1,"FAIL: received data mismatch");
        if(mbps_ab<MIN_MBPS || mbps_ba<MIN_MBPS || mbps_ab>MAX_MBPS || mbps_ba>MAX_MBPS)
            $fatal(1,"FAIL: throughput outside %0.1f..%0.1f MB/s", MIN_MBPS, MAX_MBPS);
        $display("PASS: tb_bonded_tx_pacing");
        $finish;
    end
endmodule
