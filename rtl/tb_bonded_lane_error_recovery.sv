// SPDX-License-Identifier: BSD-2-Clause
`timescale 1ns/1ps
// Recovery from one lane RX error under continuous traffic. Two bonded nodes
// with the Acorn parameters on the GTP-like channel of tb_bonded_tx_pacing
// (crossed lanes, PHY RX not stallable, RX clock = remote TX clock) exchange
// back-to-back packets at the paced rate. One error at a time is put on a
// wire into the lower-ID peer A (which starts every new epoch itself) or into
// the higher-ID peer B (which waits for A's next HELLO, sent when A's PONG
// timeout expires). The peer of the faulted node does not know of the error
// and keeps transmitting while the faulted node recovers.
//
// Error kinds, each in one DATA frame:
//   0  one payload bit flipped (CRC-32C mismatch in the DATA decoder);
//   1  CUT words in the middle of the frame replaced by idle words (the
//      frame is truncated: the framer takes the start of the next frame as
//      its tail);
//   2  one header bit flipped (header CRC mismatch in the framer);
//   3  kind 0, then one header bit flipped in the first frame that reaches
//      the faulted node once its session has dropped: an error outside a
//      session may cost a handshake retry, never a session.
// With MAGIC, every eighth payload word is the four bytes that start a DATA
// frame, so a framer that looks for a frame start inside a DATA frame (after
// a truncated frame) finds a false header.
//
// Pass, for every case: the error is reported in debug_rx_error_sources and
// ends the session of the faulted node; each node's session drops exactly
// once (the faulted node on the error, its peer once because both must change
// epoch: any further drop is a recovery fault); both sessions are active
// again and three packets have been delivered in each direction within
// RECOVER_US; they then stay up for STAY_US without fault or error flag while
// traffic continues; every delivered packet is complete, with the expected
// bytes, in increasing order, and none is missing unless a session drop
// separates it from the previous one (at most one such gap per direction).
//
// The recovery of A must survive a new epoch that resets its demuxes inside
// a frame. With the default 32-byte packets, B starts a frame on one of the
// two lanes every 44 lane cycles, which puts a frame inside a demux of A when
// A starts its epoch (64 bonding cycles after the drop) in several of the
// cases. The run counts these restarts, and the headers rejected outside a
// session, and fails if it did not exercise both (COVER).
//
// Epoch-credit case (EPOCH_CREDIT, after the error cases): both senders stop,
// so the links carry no DATA and no CREDIT; B then sends one packet, which is
// corrupted into A (on the lane that carries it, whatever LANE is). A drops
// its session without cutting a frame of its own, so B is still established
// when A's new HELLO arrives and adopts the new epoch from its established
// session (checked). After the recovery, B's application takes one byte
// every four cycles, a quarter of what A sends, so A's packet window binds
// (checked). A frame that B queued around the adoption must not advertise the
// receive limits of the previous session: A would take them as its new grant
// and overrun B's receiver.
//
// In every case a monitor checks, whenever both sessions are active with the
// same session ID, that what each sender may reserve does not exceed what
// its peer's receiver grants (remote limits against the peer's local
// limits, in bytes and packets).
//
// NEG=1 flips one bit of one byte given to the scoreboard of B, NEG=2 makes
// the injector report errors it did not put on the wire: both must fail.

// Checks the packets delivered by one node: 4*BEATS bytes of `RECOVERY_WORD.
module tb_bonded_recovery_scoreboard #(parameter integer BEATS=64, parameter integer MAGIC=1) (
    input wire clk, input wire active,
    input wire valid, input wire [7:0] data, input wire sop, input wire eop,
    // Session drops of both nodes so far.
    input wire [31:0] drop_events,
    output reg [31:0] packets, output reg [31:0] gaps, output reg [31:0] cuts, output reg [31:0] bad
);
`define RECOVERY_WORD(pkt,beat) ((MAGIC!=0 && (beat & 12'd7)==12'd2) ? 32'h0101_4253 : {pkt,beat})
    reg [12:0] n;
    reg [19:0] pkt;
    reg [19:0] last_pkt;
    reg last_valid;
    reg [31:0] drops_at_last;
    wire [11:0] beat = n[12:2];
    wire [19:0] pkt_now = {data,pkt[11:0]};
    wire [31:0] expected_word = `RECOVERY_WORD(pkt,beat);
    wire [7:0] expected = expected_word[8*n[1:0] +: 8];
    initial begin packets=0; gaps=0; cuts=0; bad=0; n=0; pkt=0; last_pkt=0; last_valid=0; drops_at_last=0; end
    task mismatch(input [8*28-1:0] what); begin
        bad<=bad+1;
        if(bad<5) $display("%9.1f us %m: %0s at byte %0d of packet %0d: data=%02x sop=%b eop=%b",
            $realtime/1000.0, what, n, pkt, data, sop, eop);
    end endtask
    always @(posedge clk) begin
        if(!active) begin
            // A session drop may cut the packet in delivery; nothing of it
            // may follow in the next session.
            if(n!=0) cuts<=cuts+1;
            n<=0;
        end else if(valid) begin
            if(sop!==(n==0)) mismatch("SOP mismatch");
            if(eop!==(n==4*BEATS-1)) mismatch("EOP mismatch");
            case(n)
                0: if(data!==8'h00) mismatch("first byte");
                1: begin if(data[3:0]!==4'h0) mismatch("second byte"); pkt[3:0]<=data[7:4]; end
                2: pkt[11:4]<=data;
                3: begin
                    pkt[19:12]<=data;
                    if(last_valid) begin
                        if(pkt_now<=last_pkt) mismatch("packet repeated or reordered");
                        else if(pkt_now!=last_pkt+1'b1) begin
                            if(drop_events==drops_at_last) mismatch("packet lost without a drop");
                            else gaps<=gaps+1;
                        end
                    end
                    last_pkt<=pkt_now; last_valid<=1'b1; drops_at_last<=drop_events;
                end
                default: if(data!==expected) mismatch("payload byte");
            endcase
            if(eop) begin
                n<=0;
                if(n==4*BEATS-1) packets<=packets+1;
            end else n<=n+1'b1;
        end
    end
endmodule

// Puts one error on a wire, in the first DATA frame (kind 3: the first frame
// of any type) that starts after arm rises. Words are {ctrl[1:0],data[15:0]}
// with one frame byte each: the first byte of a frame follows a K28.5 in the
// same word.
module tb_bonded_wire_error_injector #(parameter integer OFFSET=40, parameter integer CUT=16,
                                       parameter integer HEADER_OFFSET=10) (
    input wire clk, input wire [17:0] w, output reg [17:0] r,
    input wire arm, input wire [1:0] kind, input wire dry_run, output reg done
);
    localparam [17:0] IDLE_WORD = {2'b11,8'h1c,8'hbc};
    wire sop = w[17:16]==2'b01 && w[7:0]==8'hbc;
    wire cont = w[17:16]==2'b10;
    // Index in the frame of the byte in a continuation word.
    reg [12:0] idx;
    reg selected, is_data;
    initial begin r=0; done=0; idx=0; selected=0; is_data=0; end
    always @(posedge clk) begin
        r<=w;
        if(!arm) begin done<=1'b0; selected<=1'b0; end
        if(sop) begin idx<=1; is_data<=1'b0; selected<=arm && !done; end
        else if(cont) begin
            idx<=idx+1'b1;
            if(idx==3) is_data<=(w[7:0]==8'h01);
            if(selected && (is_data || kind==2'd3)) case(kind)
                2'd0: if(idx==OFFSET) begin
                    if(!dry_run) r<=w^18'h00010;
                    done<=1'b1; selected<=1'b0;
                end
                2'd1: if(idx>=OFFSET && idx<OFFSET+CUT) begin
                    if(!dry_run) r<=IDLE_WORD;
                    if(idx==OFFSET+CUT-1) begin done<=1'b1; selected<=1'b0; end
                end
                default: if(idx==HEADER_OFFSET) begin
                    if(!dry_run) r<=w^18'h00010;
                    done<=1'b1; selected<=1'b0;
                end
            endcase
        end
    end
endmodule

module tb_bonded_lane_error_recovery #(
    // RX payload store of both nodes (RX_STORE_IMPL of bonded_two_lane_rx).
    parameter integer RXIMPL=0,
    // RX lane front end of the nodes (RX_LANE_IMPL; 1 needs RXIMPL=1).
    parameter integer RXLANE=0,
    // Lane DATA encoders without the dead cycle per beat (TX_LANE_PREFETCH).
    parameter integer PREFETCH=0,
    // Bit 0: inject into A (lower ID); bit 1: into B (higher ID).
    parameter integer TARGETS=3,
    // Bit k: inject error kind k.
    parameter integer KINDS=15,
    // Local lane of the faulted node that receives the error.
    parameter integer LANE=0,
    // Packets of BEATS 32-bit words.
    parameter integer BEATS=8,
    parameter integer MAGIC=1,
    parameter integer RECOVER_US=1000,
    parameter integer STAY_US=150,
    // 1: fail unless the run exercised both situations counted below (the
    // first depends on where the frames are when A restarts, hence on BEATS).
    parameter integer COVER=1,
    // 1: run the epoch-credit case after the error cases.
    parameter integer EPOCH_CREDIT=1,
    // Duration of its slow-receiver phase.
    parameter integer CREDIT_US=200,
    parameter integer NEG=0);
    // PING every 100 us and PONG timeout of 200 us, so that A notices within
    // the run that B has left the session; HELLO and READY resent every 50 us.
    localparam [31:0] PING_CYCLES=32'd10000, PONG_CYCLES=32'd20000;
    defparam node_a.node.control_manager.HELLO_RETRY_CYCLES = 5000;
    defparam node_b.node.control_manager.HELLO_RETRY_CYCLES = 5000;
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

    wire [15:0] a0_txd,a1_txd,b0_txd,b1_txd; wire [1:0] a0_txc,a1_txc,b0_txc,b1_txc;
    wire a0_txv,a1_txv,b0_txv,b1_txv;
    // GTP encoder input: samples data/ctrl every TX clock regardless of valid.
    reg [17:0] w_a0=0,w_a1=0,w_b0=0,w_b1=0;
    always @(posedge a_tx0) w_a0<={a0_txc,a0_txd};
    always @(posedge a_tx1) w_a1<={a1_txc,a1_txd};
    always @(posedge b_tx0) w_b0<={b0_txc,b0_txd};
    always @(posedge b_tx1) w_b1<={b1_txc,b1_txd};

    // Receiver output registered in the recovered clock (= remote TX clock),
    // through the error injector of that wire.
    reg [1:0] inj_kind=0;
    reg [3:0] inj_arm=0;
    wire [3:0] inj_done;
    wire [17:0] r_a0,r_a1,r_b0,r_b1;
    tb_bonded_wire_error_injector inj_a0 (.clk(a_rx0),.w(w_b1),.r(r_a0),.arm(inj_arm[0]),.kind(inj_kind),.dry_run(NEG==2),.done(inj_done[0]));
    tb_bonded_wire_error_injector inj_a1 (.clk(a_rx1),.w(w_b0),.r(r_a1),.arm(inj_arm[1]),.kind(inj_kind),.dry_run(NEG==2),.done(inj_done[1]));
    tb_bonded_wire_error_injector inj_b0 (.clk(b_rx0),.w(w_a1),.r(r_b0),.arm(inj_arm[2]),.kind(inj_kind),.dry_run(NEG==2),.done(inj_done[2]));
    tb_bonded_wire_error_injector inj_b1 (.clk(b_rx1),.w(w_a0),.r(r_b1),.arm(inj_arm[3]),.kind(inj_kind),.dry_run(NEG==2),.done(inj_done[3]));

    wire act_a,act_b,flt_a,flt_b,cr_a,cr_b,tpe_a,tpe_b,rpe_a,rpe_b;
    wire [1:0] ptx_a,ptx_b,prx_a,prx_b,tfe_a,tfe_b,rfe_a,rfe_b;
    wire [16:0] dbg_a,dbg_b;
    wire a_rxv,b_rxv,a_rxs,a_rxe,b_rxs,b_rxe,a_txr,b_txr;
    wire [7:0] a_rxd,b_rxd;
    wire [31:0] a_seq,b_seq;
    wire a0r,a1r,b0r,b1r;
    wire [31:0] ga_d,gb_d;
    wire ga_s,ga_e,gb_s,gb_e;

`define RECOVERY_NODE(N,PEER,EXP,BCLK,BRST,TXRST,TX0,TX1,RX0,RX1,RXQ,UP,R0,R1,ACT,FLT,CR,TPE,RPE,PTX,PRX,TFE,RFE,DBG,RXV,RXD,RXS,RXE,SEQ,TXR,T0V,T0D,T0C,T1V,T1D,T1C,RR0,RR1,GD,GS,GE,SEND,RXRDY) \
    bonded_two_lane_phy_word_node #(.DATA_WIDTH(32),.KEEP_WIDTH(4),.SYMBOLS_PER_WORD(2), \
        .PHY_DATA_BYTES_PER_WORD(1),.PHY_RX_FIFO_DEPTH(64),.RX_PHY_STALLABLE(0),.RX_STORE_IMPL(RXIMPL),.RX_LANE_IMPL(RXLANE),.TX_LANE_PREFETCH(PREFETCH), \
        .LOCAL_PEER_ID(PEER),.EXPECTED_PEER_ID(EXP),.SESSION_ID(64'd1),.PROFILE_ID(16'd1), \
        .MAX_PACKET_BYTES(4096),.MAX_PAYLOAD(16'd4096),.REORDER_WINDOW(8),.RX_ELASTIC_DEPTH(16384), \
        .PING_INTERVAL_CYCLES(PING_CYCLES),.PONG_TIMEOUT_CYCLES(PONG_CYCLES), \
        .CREDIT_UPDATE_PACKETS(4),.CREDIT_UPDATE_BYTES(4096),.CREDIT_UPDATE_DELAY_CYCLES(2000), \
        .TX_RATE_NUM(90),.TX_RATE_DEN(100),.TX_RATE_BURST_BYTES(64)) N ( \
        .bond_clk(BCLK),.bond_rst_n(BRST),.lane0_up(UP),.lane1_up(UP), \
        .lane0_tx_clk(TX0),.lane0_tx_rst_n(TXRST),.lane0_phy_tx_valid(T0V),.lane0_phy_tx_ready(1'b1), \
        .lane0_phy_tx_data(T0D),.lane0_phy_tx_ctrl(T0C), \
        .lane0_rx_clk(RX0),.lane0_rx_rst_n(TXRST & RXQ),.lane0_phy_rx_valid(1'b1),.lane0_phy_rx_ready(RR0), \
        .lane0_phy_rx_data(R0[15:0]),.lane0_phy_rx_ctrl(R0[17:16]), \
        .lane1_tx_clk(TX1),.lane1_tx_rst_n(TXRST),.lane1_phy_tx_valid(T1V),.lane1_phy_tx_ready(1'b1), \
        .lane1_phy_tx_data(T1D),.lane1_phy_tx_ctrl(T1C), \
        .lane1_rx_clk(RX1),.lane1_rx_rst_n(TXRST & RXQ),.lane1_phy_rx_valid(1'b1),.lane1_phy_rx_ready(RR1), \
        .lane1_phy_rx_data(R1[15:0]),.lane1_phy_rx_ctrl(R1[17:16]), \
        .tx_valid(ACT && SEND),.tx_ready(TXR),.tx_data(GD),.tx_keep(4'hf),.tx_sop(GS),.tx_eop(GE), \
        .rx_valid(RXV),.rx_ready(RXRDY),.rx_data(RXD),.rx_sop(RXS),.rx_eop(RXE),.rx_packet_sequence(SEQ), \
        .session_active(ACT),.control_fault(FLT),.rx_credit_error(CR),.tx_packet_error(TPE),.rx_packet_error(RPE), \
        .lane0_phy_tx_error(PTX[0]),.lane1_phy_tx_error(PTX[1]),.lane0_phy_rx_error(PRX[0]),.lane1_phy_rx_error(PRX[1]), \
        .lane0_tx_frame_error(TFE[0]),.lane1_tx_frame_error(TFE[1]),.lane0_rx_frame_error(RFE[0]),.lane1_rx_frame_error(RFE[1]), \
        .debug_rx_error_sources(DBG));

    // Senders and B's application, controlled by the epoch-credit case. A
    // sender with its stop request set ends the packet in progress, then
    // stops; send set again with stop still set sends one packet.
    reg send_a=1,send_b=1,stop_a=0,stop_b=0,slow_b=0;
    reg [1:0] slow_count=0;
    always @(posedge bond_b) slow_count<=slow_count+1'b1;
    wire rdy_b=!slow_b || slow_count==2'd0;
    `RECOVERY_NODE(node_a,64'd1,64'd2,bond_a,bond_rst_n_a,tx_rst_n_a,a_tx0,a_tx1,a_rx0,a_rx1,rxq_a,up_a,r_a0,r_a1,act_a,flt_a,cr_a,tpe_a,rpe_a,ptx_a,prx_a,tfe_a,rfe_a,dbg_a,a_rxv,a_rxd,a_rxs,a_rxe,a_seq,a_txr,a0_txv,a0_txd,a0_txc,a1_txv,a1_txd,a1_txc,a0r,a1r,ga_d,ga_s,ga_e,send_a,1'b1)
    `RECOVERY_NODE(node_b,64'd2,64'd1,bond_b,bond_rst_n_b,tx_rst_n_b,b_tx0,b_tx1,b_rx0,b_rx1,rxq_b,up_b,r_b0,r_b1,act_b,flt_b,cr_b,tpe_b,rpe_b,ptx_b,prx_b,tfe_b,rfe_b,dbg_b,b_rxv,b_rxd,b_rxs,b_rxe,b_seq,b_txr,b0_txv,b0_txd,b0_txc,b1_txv,b1_txd,b1_txc,b0r,b1r,gb_d,gb_s,gb_e,send_b,rdy_b)

    // Back-to-back packets of BEATS words while the local session is active.
    // Word b of packet p is `RECOVERY_WORD(p,b). A packet cut by a session
    // drop is abandoned; the next session starts with a new packet.
    reg [11:0] ba=0,bb=0;
    reg [19:0] pa=0,pb=0;
    assign ga_d=`RECOVERY_WORD(pa,ba), gb_d=`RECOVERY_WORD(pb,bb);
    assign ga_s=(ba==0), ga_e=(ba==BEATS-1), gb_s=(bb==0), gb_e=(bb==BEATS-1);
    always @(posedge bond_a)
        if(!act_a) begin if(ba!=0) begin ba<=0; pa<=pa+1'b1; end end
        else if(a_txr && send_a) begin
            ba<=ga_e ? 12'd0 : ba+1'b1;
            if(ga_e) begin pa<=pa+1'b1; if(stop_a) send_a<=1'b0; end
        end
    always @(posedge bond_b)
        if(!act_b) begin if(bb!=0) begin bb<=0; pb<=pb+1'b1; end end
        else if(b_txr && send_b) begin
            bb<=gb_e ? 12'd0 : bb+1'b1;
            if(gb_e) begin pb<=pb+1'b1; if(stop_b) send_b<=1'b0; end
        end

    // Session drops, and the packets each node had delivered at its last one.
    reg act_a_d=0,act_b_d=0;
    integer drops_a=0,drops_b=0;
    wire [31:0] rx_pkts_a,rx_pkts_b,gaps_a,gaps_b,cuts_a,cuts_b,bad_a,bad_b;
    integer mark_a=0,mark_b=0;
    always @(posedge bond_a) begin
        act_a_d<=act_a;
        if(act_a_d && !act_a) begin drops_a=drops_a+1; mark_a=rx_pkts_a; end
    end
    always @(posedge bond_b) begin
        act_b_d<=act_b;
        if(act_b_d && !act_b) begin drops_b=drops_b+1; mark_b=rx_pkts_b; end
    end
    wire [31:0] drop_events=drops_a+drops_b;

    // NEG=1: one bit flipped in the 200th byte B delivers after a recovery.
    integer rx_bytes_b=0, neg_at=-1;
    always @(posedge bond_b) if(act_b && b_rxv && rdy_b) rx_bytes_b=rx_bytes_b+1;
    wire [7:0] b_rxd_checked=(NEG==1 && rx_bytes_b==neg_at) ? b_rxd^8'h01 : b_rxd;
    tb_bonded_recovery_scoreboard #(.BEATS(BEATS),.MAGIC(MAGIC)) board_a (
        .clk(bond_a),.active(act_a),.valid(a_rxv),.data(a_rxd),.sop(a_rxs),.eop(a_rxe),
        .drop_events(drop_events),.packets(rx_pkts_a),.gaps(gaps_a),.cuts(cuts_a),.bad(bad_a));
    tb_bonded_recovery_scoreboard #(.BEATS(BEATS),.MAGIC(MAGIC)) board_b (
        .clk(bond_b),.active(act_b),.valid(b_rxv && rdy_b),.data(b_rxd_checked),.sop(b_rxs),.eop(b_rxe),
        .drop_events(drop_events),.packets(rx_pkts_b),.gaps(gaps_b),.cuts(cuts_b),.bad(bad_b));

    // Error sources each node reports while its session is active.
    reg [16:0] dbg_seen_a=0,dbg_seen_b=0;
    reg dbg_clear=0;
    always @(posedge a_rx0 or posedge a_rx1 or posedge bond_a or posedge dbg_clear)
        if(dbg_clear) dbg_seen_a<=0; else if(act_a) dbg_seen_a<=dbg_seen_a|dbg_a;
    always @(posedge b_rx0 or posedge b_rx1 or posedge bond_b or posedge dbg_clear)
        if(dbg_clear) dbg_seen_b<=0; else if(act_b) dbg_seen_b<=dbg_seen_b|dbg_b;

    // What a recovery must survive, counted to prove that the run exercised
    // it: a new epoch that resets a demux of A inside a frame, and a framer
    // that rejects a header while its session is not active (error kind 3, or
    // a frame that the peer cut when it dropped its session).
    integer restarts_in_frame=0, relaxed_header_rejects=0;
    reg [2:0] fs_a0=0,fs_a1=0,fs_b0=0,fs_b1=0;
`define RECOVERY_COVER(N,L,FS) \
    always @(posedge N.node.lane``L``_rx_clk) begin \
        if(N.node.endpoint.rx_path.lane``L``_epoch_pulse && (N.node.endpoint.rx_path.byte_front.demux``L``.state!=0 || \
           N.node.endpoint.rx_path.byte_front.demux``L``.header_count!=0)) restarts_in_frame=restarts_in_frame+1; \
        FS<=N.node.byte_front.lane``L``_framer.state; \
        if(N.node.byte_front.lane``L``_framer.state==3'd2 && FS!=3'd2 && !N.session_active) \
            relaxed_header_rejects=relaxed_header_rejects+1; \
    end
    // Same events on the word parser front end: an epoch pulse inside a
    // frame, and a header check that fails while the session is not active.
`define RECOVERY_COVER_WORD(N,L) \
    always @(posedge N.node.lane``L``_rx_clk) begin \
        if(N.node.endpoint.rx_path.lane``L``_epoch_pulse && \
           N.node.endpoint.rx_path.ring_store.lane``L``_word_parser.lane``L``_parser.in_frame) restarts_in_frame=restarts_in_frame+1; \
        if(!N.node.endpoint.rx_path.ring_store.lane``L``_word_parser.lane``L``_parser.rst && \
           N.node.endpoint.rx_path.ring_store.lane``L``_word_parser.lane``L``_parser.header_fail && !N.session_active) \
            relaxed_header_rejects=relaxed_header_rejects+1; \
    end
    generate if (RXLANE == 0) begin : cover_byte
    `RECOVERY_COVER(node_a,0,fs_a0) `RECOVERY_COVER(node_a,1,fs_a1)
    `RECOVERY_COVER(node_b,0,fs_b0) `RECOVERY_COVER(node_b,1,fs_b1)
    end else begin : cover_word
    `RECOVERY_COVER_WORD(node_a,0) `RECOVERY_COVER_WORD(node_a,1)
    `RECOVERY_COVER_WORD(node_b,0) `RECOVERY_COVER_WORD(node_b,1)
    end endgenerate

    // Credit monitor: within one session, a sender's remote limits never
    // exceed the peer receiver's local limits (which only grow in a session).
    integer credit_violations=0;
`define RECOVERY_CREDIT(TX,RX,CLK,NAME) \
    always @(posedge CLK) if(TX.session_active && RX.session_active && \
        TX.node.control_manager.active_session_id==RX.node.control_manager.active_session_id && \
        (TX.node.remote_packet_limit>RX.node.local_packet_limit || \
         TX.node.remote_byte_limit>RX.node.local_byte_limit)) begin \
        if(credit_violations<3) \
            $display("%9.1f us %0s: remote limits %0d bytes, %0d packets above the peer's grant %0d bytes, %0d packets (session %0d)", \
                $realtime/1000.0, NAME, TX.node.remote_byte_limit, TX.node.remote_packet_limit, \
                RX.node.local_byte_limit, RX.node.local_packet_limit, TX.node.control_manager.active_session_id); \
        credit_violations=credit_violations+1; \
    end
    `RECOVERY_CREDIT(node_a,node_b,bond_a,"A->B") `RECOVERY_CREDIT(node_b,node_a,bond_b,"B->A")

    // Epoch adoptions by B from an established session, and cycles in which
    // A's sender has reserved its whole packet window.
    integer adopts_established=0, window_full_cycles=0;
    always @(posedge bond_b) if(node_b.node.control_manager.peer_epoch_adopt &&
        node_b.node.control_manager.session_established) adopts_established=adopts_established+1;
    always @(posedge bond_a) if(act_a && node_a.node.endpoint.tx_path.credit_accounting.tx_reserved_packets==
        node_a.node.endpoint.tx_path.credit_accounting.remote_packet_limit) window_full_cycles=window_full_cycles+1;

    task show(input [8*40-1:0] what); begin
        $display("%9.1f us %0s: act=%b%b flt=%b%b rfe=%b/%b prx=%b/%b dbg=%05x/%05x sid A=%0d B=%0d drops A=%0d B=%0d | pkts A rx=%0d B rx=%0d",
            $realtime/1000.0, what, act_a,act_b,flt_a,flt_b,rfe_a,rfe_b,prx_a,prx_b,dbg_a,dbg_b,
            node_a.node.control_manager.active_session_id, node_b.node.control_manager.active_session_id,
            drops_a,drops_b,rx_pkts_a,rx_pkts_b);
    end endtask
    wire any_error = flt_a || flt_b || rfe_a!=0 || rfe_b!=0 || prx_a!=0 || prx_b!=0 || ptx_a!=0 || ptx_b!=0 ||
        tfe_a!=0 || tfe_b!=0 || cr_a || cr_b || tpe_a || tpe_b || rpe_a || rpe_b;
    task check_data; begin
        if(bad_a!=0 || bad_b!=0) begin
            show("data"); $fatal(1,"FAIL: delivered data mismatch (A %0d, B %0d)", bad_a, bad_b);
        end
        if(credit_violations!=0) begin
            show("credit"); $fatal(1,"FAIL: a sender's remote limits exceeded its peer's receive grant (%0d cycles)", credit_violations);
        end
    end endtask

    integer cases=0, k;
    integer d0_a, d0_b, g0_a, g0_b, p0_a, p0_b, h0;
    real t_inj, t_up, t_traffic;
    reg [16:0] seen, want;
    task run_case(input integer target, input integer kind); begin
        if(!(act_a && act_b) || any_error) begin show("before the error"); $fatal(1,"FAIL: link not clean before the error"); end
        d0_a=drops_a; d0_b=drops_b; g0_a=gaps_a; g0_b=gaps_b; h0=relaxed_header_rejects;
        dbg_clear=1; #1; dbg_clear=0;
        inj_kind=(kind==3) ? 2'd0 : kind[1:0]; inj_arm=4'd1<<(2*target+LANE);
        k=0; while((inj_done & inj_arm)==0 && k<200) begin #1000; k=k+1; end
        if((inj_done & inj_arm)==0) begin show("no DATA frame"); $fatal(1,"FAIL: no DATA frame to corrupt"); end
        t_inj=$realtime; inj_arm=0;
        // The error must end the session of the node that received it.
        k=0; while((target ? drops_b==d0_b : drops_a==d0_a) && k<1000) begin #100; k=k+1; end
        seen=target ? dbg_seen_b : dbg_seen_a;
        if(target ? drops_b==d0_b : drops_a==d0_a) begin
            show("no session drop"); $fatal(1,"FAIL: the error did not end the session of %0s", target ? "B" : "A");
        end
        if(kind==3) begin
            // Its session is down: corrupt the next frame it receives. The
            // injector clears done on its clock while disarmed; wait for it,
            // or the done of the first error would end the wait below at once.
            k=0; while((inj_done & (4'd1<<(2*target+LANE)))!=0 && k<1000) begin #10; k=k+1; end
            inj_kind=2'd3; inj_arm=4'd1<<(2*target+LANE);
            k=0; while((inj_done & inj_arm)==0 && (target ? !act_b : !act_a) && k<RECOVER_US*10) begin #100; k=k+1; end
            if((inj_done & inj_arm)==0) begin
                show("no frame"); $fatal(1,"FAIL: no frame to corrupt while the session of %0s was down", target ? "B" : "A");
            end
            inj_arm=0;
        end
        // Recovery: both nodes changed epoch, both sessions are active and
        // each node has delivered three packets since its drop.
        t_up=0; k=0;
        while(!(drops_a>d0_a && drops_b>d0_b && act_a && act_b &&
                rx_pkts_a>=mark_a+3 && rx_pkts_b>=mark_b+3) && k<RECOVER_US*10) begin
            #100; k=k+1; check_data;
            if(t_up==0 && drops_a>d0_a && drops_b>d0_b && act_a && act_b) t_up=$realtime;
        end
        if(k>=RECOVER_US*10) begin
            show("not recovered");
            $fatal(1,"FAIL: error into %0s, kind %0d: no recovery in %0d us (session drops A=%0d B=%0d)",
                target ? "B" : "A", kind, RECOVER_US, drops_a-d0_a, drops_b-d0_b);
        end
        t_traffic=$realtime; p0_a=rx_pkts_a; p0_b=rx_pkts_b;
        if(neg_at<0) neg_at=rx_bytes_b+200;
        repeat(STAY_US) begin
            #1000; check_data;
            if(!act_a || !act_b || any_error) begin
                show("not stable");
                $fatal(1,"FAIL: error into %0s, kind %0d: session lost or error flag %0.1f us after recovery (session drops A=%0d B=%0d)",
                    target ? "B" : "A", kind, ($realtime-t_traffic)/1000.0, drops_a-d0_a, drops_b-d0_b);
            end
        end
        $display("error into %0s (%0s ID), kind %0d: sources %05x, session drops A=%0d B=%0d, both active after %0.1f us, traffic both ways after %0.1f us, then %0d/%0d packets in %0d us, gaps A=%0d B=%0d",
            target ? "B" : "A", target ? "higher" : "lower", kind, seen, drops_a-d0_a, drops_b-d0_b,
            (t_up-t_inj)/1000.0, (t_traffic-t_inj)/1000.0, rx_pkts_a-p0_a, rx_pkts_b-p0_b, STAY_US, gaps_a-g0_a, gaps_b-g0_b);
        // Node sources (see bonded_two_lane_node): bit 2+LANE is the framer
        // of the lane, bit 4+4*LANE its DATA decoder, bit 5+4*LANE its
        // framing (demultiplexer, or the word parser's framing checks, which
        // also report a truncated frame).
        if(RXLANE!=0) want=(kind==1 || kind==2) ? 17'd32<<(4*LANE) : 17'd16<<(4*LANE);
        else want=(kind==2) ? 17'd4<<LANE : 17'd16<<(4*LANE);
        if((seen & want)==0) $fatal(1,"FAIL: error source %05x not reported during the session (seen %05x)", want, seen);
        if(kind==3 && NEG!=2 && relaxed_header_rejects==h0)
            $fatal(1,"FAIL: the corrupted header did not reach a framer outside a session");
        if(drops_a-d0_a!=1 || drops_b-d0_b!=1)
            $fatal(1,"FAIL: one error caused %0d session drops on A and %0d on B, expected 1 and 1", drops_a-d0_a, drops_b-d0_b);
        if(gaps_a-g0_a>1 || gaps_b-g0_b>1) $fatal(1,"FAIL: more than one gap in the delivered packets of a direction");
        // A quarter of the paced rate of 90 bytes per 100 cycles.
        if(rx_pkts_a-p0_a<STAY_US*90/(16*BEATS) || rx_pkts_b-p0_b<STAY_US*90/(16*BEATS))
            $fatal(1,"FAIL: traffic too slow after recovery");
        cases=cases+1;
    end endtask

    integer a0_adopt, w0;
    task epoch_credit_case; begin
        if(!(act_a && act_b) || any_error) begin show("before the epoch-credit case"); $fatal(1,"FAIL: link not clean before the epoch-credit case"); end
        d0_a=drops_a; d0_b=drops_b; g0_a=gaps_a; g0_b=gaps_b; a0_adopt=adopts_established;
        // Both senders end their packet and stop; after 40 us every CREDIT
        // (sent at the latest 2000 cycles after a change) has gone out.
        stop_a=1; stop_b=1;
        k=0; while((send_a || send_b) && k<1000) begin #100; k=k+1; end
        if(send_a || send_b) begin show("senders"); $fatal(1,"FAIL: the senders did not stop"); end
        #40000; check_data;
        // One packet from B, corrupted into A on whichever lane carries it.
        inj_kind=2'd0; inj_arm=4'b0011;
        send_b=1;
        k=0; while((inj_done & inj_arm)==0 && k<200) begin #1000; k=k+1; end
        if((inj_done & inj_arm)==0) begin show("no DATA frame"); $fatal(1,"FAIL: no DATA frame to corrupt in the epoch-credit case"); end
        t_inj=$realtime; inj_arm=0;
        k=0; while(!(drops_a>d0_a && drops_b>d0_b && act_a && act_b) && k<RECOVER_US*10) begin #100; k=k+1; check_data; end
        if(k>=RECOVER_US*10) begin show("not recovered"); $fatal(1,"FAIL: epoch-credit case: no recovery in %0d us", RECOVER_US); end
        t_up=$realtime;
        if(adopts_established==a0_adopt)
            $fatal(1,"FAIL: epoch-credit case: B did not adopt the new epoch from an established session");
        // A sends at the paced rate, B's application takes a quarter of it.
        #1000;
        slow_b=1; w0=window_full_cycles; p0_a=rx_pkts_a; p0_b=rx_pkts_b;
        stop_a=0; stop_b=0; send_a=1; send_b=1;
        repeat(CREDIT_US) begin
            #1000; check_data;
            if(!act_a || !act_b || any_error) begin
                show("not stable");
                $fatal(1,"FAIL: epoch-credit case: session lost or error flag %0.1f us into the slow-receiver phase (session drops A=%0d B=%0d)",
                    ($realtime-t_up)/1000.0, drops_a-d0_a, drops_b-d0_b);
            end
        end
        slow_b=0;
        $display("epoch-credit case: B adopted the new epoch from its established session %0d times, both active %0.1f us after the error; slow receiver: %0d/%0d packets in %0d us, A's packet window full in %0d cycles",
            adopts_established-a0_adopt, (t_up-t_inj)/1000.0, rx_pkts_a-p0_a, rx_pkts_b-p0_b, CREDIT_US, window_full_cycles-w0);
        if(drops_a-d0_a!=1 || drops_b-d0_b!=1)
            $fatal(1,"FAIL: epoch-credit case: %0d session drops on A and %0d on B, expected 1 and 1", drops_a-d0_a, drops_b-d0_b);
        if(window_full_cycles==w0) $fatal(1,"FAIL: epoch-credit case: A's packet window never bound");
        // B's application takes 25 bytes per microsecond: ask for half of it.
        if(rx_pkts_b-p0_b<CREDIT_US*25/(8*BEATS) || rx_pkts_a-p0_a<CREDIT_US*90/(16*BEATS))
            $fatal(1,"FAIL: epoch-credit case: traffic too slow");
        if(gaps_a-g0_a>1 || gaps_b-g0_b>1) $fatal(1,"FAIL: epoch-credit case: more than one gap in a direction");
        cases=cases+1;
    end endtask

    integer target, kind;
    initial begin
        #200; tx_rst_n_a=1; bond_rst_n_a=1; #3000; tx_rst_n_b=1; bond_rst_n_b=1;
        #33000; rxq_b=1; #100; up_b=1; #30000; rxq_a=1; #100; up_a=1;
        k=0; while(!(act_a && act_b && rx_pkts_a>=8 && rx_pkts_b>=8) && k<1500) begin #1000; k=k+1; end
        if(!(act_a && act_b && rx_pkts_a>=8 && rx_pkts_b>=8)) begin show("start"); $fatal(1,"FAIL: no traffic after start"); end
        if(drops_a!=0 || drops_b!=0) begin show("start"); $fatal(1,"FAIL: session drop during start"); end
        for(target=0;target<2;target=target+1)
            for(kind=0;kind<4;kind=kind+1)
                if(TARGETS[target] && KINDS[kind]) run_case(target,kind);
        if(EPOCH_CREDIT!=0) epoch_credit_case;
        check_data;
        if(cases==0) $fatal(1,"FAIL: no case selected");
        $display("coverage: %0d epoch restarts of A inside a frame, %0d headers rejected outside a session",
            restarts_in_frame, relaxed_header_rejects);
        if(COVER!=0 && TARGETS[0] && (restarts_in_frame==0 || relaxed_header_rejects==0))
            $fatal(1,"FAIL: the run did not exercise both situations (see COVER)");
        $display("PASS: tb_bonded_lane_error_recovery, RX store %0d, %0d errors, %0d and %0d packets delivered, %0d and %0d cut by a session drop",
            RXIMPL, cases, rx_pkts_a, rx_pkts_b, cuts_a, cuts_b);
        $finish;
    end
endmodule
