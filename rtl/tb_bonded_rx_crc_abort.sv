// SPDX-License-Identifier: BSD-2-Clause
`timescale 1ns/1ps
// A corrupted DATA frame must never reach the application. Two bonded nodes
// with the Acorn parameters on the GTP-like channel of tb_bonded_tx_pacing
// (crossed lanes, PHY RX not stallable, RX clock = remote TX clock) exchange
// back-to-back packets at the paced rate: one LARGE_BEATS-word packet followed
// by two SMALL_BEATS-word packets, so that both sizes travel on both lanes.
// One bit of one payload byte is flipped on one wire, in a packet of a chosen
// size, in its first word, in the middle or in its last word; then the link
// must recover before the next flip. Every case uses another bit and byte.
//
// Word b of application packet p is {p[19:0], b[11:0]}, so the first word of
// a delivered packet names it. The injector reads the application packet
// number and the transport packet sequence of the frame it corrupts from the
// words as they were sent.
//
// Checked for every byte a node delivers on rx_data:
//   - it does not belong to a corrupted packet, by transport packet sequence
//     within the session (every byte) and, independently, by application
//     packet number (from the fourth byte of the packet on);
//   - the packet is complete and has the expected bytes, SOP and EOP (only a
//     packet cut by a session drop may lack its end, one per drop at most);
//   - application packet numbers increase, transport packet sequences are
//     consecutive within a session, and no packet is missing unless a session
//     drop separates it from the previous one (one gap per direction at most).
//
// Checked inside the store of each lane, because the session drop that
// follows a rejected frame resets the store before a fault there could show
// on rx_data: the DATA decoder never accepts the corrupted frame (packet
// rings: no descriptor is pushed for it), and with the packet rings every
// decoder abort leaves the ring without uncommitted words; each case must see
// such an abort on the lane it corrupts.
//
// What ends the session. The DATA decoder of the lane rejects the frame on
// its CRC-32C and raises the lane's frame error, which the node treats as a
// lane fault whatever RX_FATAL_STORE_ERRORS (FATAL) is: the session drops a
// few bonding cycles later, long before the receive store could see a gap.
// So the run requires, for both values of FATAL: the frame error of that
// lane's DATA decoder is reported, both sessions drop exactly once and are
// active again, a large and three packets are delivered each way within
// RECOVER_US, and the link then stays up without any error flag for STAY_US
// at a quarter of the paced rate or more. The report line of each case says
// which flags were seen before the drop (rx_packet_error, store fault).
//
// HIDE=1 is an experiment that removes that first detector: the lane RX
// error flags are forced to 0 at the input of both control managers, so that
// only the receive store can notice that a packet is missing. The lane that
// received the corrupted frame then rejects every later frame (its frame
// sequence no longer advances) while the other lane keeps delivering.
//   FATAL=1: the store error must end the session and the link must recover
//            as above (the slot store has no gap timer and never reports).
//   FATAL=0: the session must stay up and delivery must stop in front of the
//            corrupted packet for STALL_US: nothing after it is delivered.
//            With the packet-ring store, rx_packet_error must rise with a gap
//            cause. The run ends after this one case, the link being stalled.
// Use a short GAP_CYCLES with HIDE (the default is the 10 ms of the design).
//
// Negative controls, which must all fail: NEG=1 flips one bit of one byte
// given to the scoreboard of B; NEG=2 makes the injector report flips it did
// not put on the wire; NEG=3 (packet rings) makes the rings ignore aborts.

`define CRC_ABORT_LARGE(p) (((p) % 20'd3) == 20'd0)

// Checks the packets delivered by one node.
module tb_bonded_crc_abort_scoreboard #(parameter integer SMALL_BEATS=16, parameter integer LARGE_BEATS=1024) (
    input wire clk, input wire active,
    input wire valid, input wire [7:0] data, input wire sop, input wire eop,
    input wire [31:0] seq,
    // Session drops of both nodes so far.
    input wire [31:0] drop_events,
    // Transport packet sequence that this session must not deliver.
    input wire watch, input wire [31:0] watch_sequence,
    output reg [31:0] packets, output reg [31:0] large_packets, output reg [31:0] bytes,
    output reg [31:0] gaps, output reg [31:0] lost, output reg [31:0] cuts,
    output wire [31:0] bad
);
    reg [12:0] n;
    reg [19:0] pkt;
    reg [19:0] last_pkt;
    reg last_valid;
    reg [31:0] drops_at_last;
    reg [31:0] seq0, last_seq;
    reg last_seq_valid;
    reg [31:0] bad_bytes, bad_late;
    assign bad = bad_bytes + bad_late;
    wire [19:0] pkt_now = {data,pkt[11:0]};
    wire [19:0] pkt_id = (n==13'd3) ? pkt_now : pkt;
    wire [13:0] total = `CRC_ABORT_LARGE(pkt_id) ? 4*LARGE_BEATS : 4*SMALL_BEATS;
    wire eop_expected = (n>=13'd3) && ({1'b0,n}==total-14'd1);
    wire [31:0] expected_word = {pkt,1'b0,n[12:2]};
    wire [7:0] expected = expected_word[8*n[1:0] +: 8];

    // Application packets corrupted on the wire.
    reg [19:0] forbidden [0:63];
    integer forbidden_count, i;
    task forbid(input [19:0] id); begin
        // Its first bytes are on the wire now: nothing of it, and nothing
        // sent after it, can have been delivered yet.
        if(last_valid && id<=last_pkt) begin
            bad_late=bad_late+1;
            $display("%9.1f us %m: packet %0d was delivered before its frame ended on the wire (last delivered %0d)",
                $realtime/1000.0, id, last_pkt);
        end
        forbidden[forbidden_count & 63]=id;
        forbidden_count=forbidden_count+1;
    end endtask

    initial begin
        packets=0; large_packets=0; bytes=0; gaps=0; lost=0; cuts=0; bad_bytes=0; bad_late=0;
        n=0; pkt=0; last_pkt=0; last_valid=0; drops_at_last=0; seq0=0; last_seq=0; last_seq_valid=0;
        forbidden_count=0;
    end
    task mismatch(input [8*44-1:0] what); begin
        bad_bytes=bad_bytes+1;
        if(bad_bytes<=5) begin
            if(n>=13'd3) $display("%9.1f us %m: %0s at byte %0d of packet %0d: data=%02x sop=%b eop=%b transport sequence %0d",
                $realtime/1000.0, what, n, pkt_id, data, sop, eop, seq);
            else $display("%9.1f us %m: %0s at byte %0d of the packet delivered after packet %0d: data=%02x sop=%b eop=%b transport sequence %0d",
                $realtime/1000.0, what, n, last_pkt, data, sop, eop, seq);
        end
    end endtask
    always @(posedge clk) begin
        if(!active) begin
            // A session drop may cut the packet in delivery; nothing of it
            // may follow in the next session.
            if(n!=0) cuts<=cuts+1;
            n<=0; last_seq_valid<=1'b0;
            if(valid!==1'b0) mismatch("byte offered outside a session");
        end else if(valid!==1'b0) begin
            bytes<=bytes+1;
            if(^{valid,data,sop,eop,seq}===1'bx) mismatch("unknown value");
            if(watch && seq==watch_sequence) mismatch("transport sequence of a corrupted packet");
            if(sop!==(n==0)) mismatch("SOP mismatch");
            if(eop!==eop_expected) mismatch("EOP mismatch");
            if(n==0) begin
                seq0<=seq;
                if(last_seq_valid && seq!=last_seq+1'b1) mismatch("transport sequence not consecutive");
            end else if(seq!==seq0) mismatch("transport sequence changed inside a packet");
            case(n)
                0: if(data!==8'h00) mismatch("first byte");
                1: begin if(data[3:0]!==4'h0) mismatch("second byte"); pkt[3:0]<=data[7:4]; end
                2: pkt[11:4]<=data;
                3: begin
                    pkt[19:12]<=data;
                    for(i=0;i<forbidden_count && i<64;i=i+1)
                        if(forbidden[i]==pkt_now) mismatch("corrupted packet delivered");
                    if(last_valid) begin
                        if(pkt_now<=last_pkt) mismatch("packet repeated or reordered");
                        else if(pkt_now!=last_pkt+1'b1) begin
                            if(drop_events==drops_at_last) mismatch("packet lost without a session drop");
                            else begin gaps<=gaps+1; lost<=lost+(pkt_now-last_pkt-1'b1); end
                        end
                    end
                    last_pkt<=pkt_now; last_valid<=1'b1; drops_at_last<=drop_events;
                end
                default: if(data!==expected) mismatch("payload byte");
            endcase
            if(eop) begin
                n<=0;
                last_seq<=(n==0) ? seq : seq0; last_seq_valid<=1'b1;
                if(eop_expected) begin
                    packets<=packets+1;
                    if(`CRC_ABORT_LARGE(pkt_id)) large_packets<=large_packets+1;
                end
            end else n<=n+1'b1;
        end
    end
endmodule

// Flips bit bit_index of payload byte offset in a DATA frame with want_bytes
// of payload: the first one that starts after arm rises, once skip of them
// have passed. Words are
// {ctrl[1:0],data[15:0]} with one frame byte each: the first byte of a frame
// follows a K28.5 in the same word, every other byte is the low byte of a
// word with ctrl = 10. The frame's transport packet sequence (frame bytes 24
// to 27) and application packet number (payload bytes 1 to 3) are read from
// the unmodified words; id_valid rises once the bit is flipped and they are
// known. offset must be below want_bytes, and want_bytes at least 4.
module tb_bonded_crc_abort_injector (
    input wire clk, input wire [17:0] w, output reg [17:0] r,
    input wire arm, input wire [7:0] skip,
    input wire [15:0] want_bytes, input wire [12:0] offset, input wire [2:0] bit_index,
    input wire dry_run,
    output reg id_valid, output reg done,
    output reg [19:0] hit_id, output reg [31:0] hit_sequence
);
    wire sop = w[17:16]==2'b01 && w[7:0]==8'hbc;
    wire cont = w[17:16]==2'b10;
    // Index in the frame of the byte in a continuation word.
    reg [12:0] idx;
    reg candidate, selected, id_known;
    reg [7:0] length_high, skip_left;
    // Time of the flip, for the report.
    real t_flip;
    initial begin
        t_flip=0; r=0; id_valid=0; done=0; hit_id=0; hit_sequence=0; idx=0;
        candidate=0; selected=0; id_known=0; length_high=0; skip_left=0;
    end
    always @(posedge clk) begin
        r<=w;
        id_valid<=arm && done && id_known;
        if(!arm) begin done<=1'b0; candidate<=1'b0; selected<=1'b0; id_known<=1'b0; skip_left<=skip; end
        else if(sop) begin idx<=1; candidate<=!done; selected<=1'b0; if(!done) id_known<=1'b0; end
        else if(cont) begin
            idx<=idx+1'b1;
            if(idx==3 && w[7:0]!=8'h01) candidate<=1'b0;
            if(idx==20) length_high<=w[7:0];
            if(idx==21) begin
                if(candidate && ({length_high,w[7:0]}==want_bytes+16'd4)) begin
                    if(skip_left==0) selected<=1'b1;
                    else skip_left<=skip_left-1'b1;
                end
                candidate<=1'b0;
            end
            if(selected) begin
                if(idx>=24 && idx<28) hit_sequence<={hit_sequence[23:0],w[7:0]};
                if(idx==29) hit_id[3:0]<=w[7:4];
                if(idx==30) hit_id[11:4]<=w[7:0];
                if(idx==31) begin hit_id[19:12]<=w[7:0]; id_known<=1'b1; end
                if(idx==13'd28+offset && !done) begin
                    if(!dry_run) r<=w^(18'd1<<bit_index);
                    done<=1'b1; t_flip=$realtime;
                end
            end
        end
    end
endmodule

// Watches the write side of one lane ring (RX_STORE_IMPL = 1), in the lane
// clock. The delivered bytes cannot show these two faults when the session
// drops right after the rejected frame, because the drop resets the ring:
//   - a descriptor pushed for the corrupted packet (commit, with the
//     transport packet sequence of the descriptor);
//   - words of a rejected frame left in the ring: in the second cycle after
//     the decoder's abort pulse, rewound must be high (speculative write
//     pointer back on the commit pointer, overflow flag clear).
module tb_bonded_crc_abort_ring_monitor (
    input wire clk, input wire rst_n,
    input wire abort,
    input wire commit, input wire [31:0] commit_sequence,
    input wire rewound,
    input wire watch, input wire [31:0] watch_sequence,
    output reg [31:0] aborts, output reg [31:0] bad
);
    reg abort_d;
    initial begin aborts=0; bad=0; abort_d=0; end
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) abort_d<=1'b0;
        else begin
            abort_d<=(abort===1'b1);
            if(abort_d) begin
                aborts<=aborts+1;
                if(rewound!==1'b1) begin
                    bad<=bad+1;
                    if(bad<5) $display("%9.1f us %m: words of a rejected frame stay in the ring after the abort", $realtime/1000.0);
                end
            end
            if(commit===1'b1 && watch && commit_sequence==watch_sequence) begin
                bad<=bad+1;
                if(bad<5) $display("%9.1f us %m: descriptor pushed for the corrupted packet, transport sequence %0d",
                    $realtime/1000.0, commit_sequence);
            end
        end
    end
endmodule

module tb_bonded_rx_crc_abort #(
    // RX payload store of both nodes (RX_STORE_IMPL of bonded_two_lane_rx):
    // 1 packet rings, 0 slot store.
    parameter integer RXIMPL=1,
    // RX lane front end of the nodes (RX_LANE_IMPL; 1 needs RXIMPL=1).
    parameter integer RXLANE=0,
    // Lane DATA encoders without the dead cycle per beat (TX_LANE_PREFETCH).
    parameter integer PREFETCH=0,
    // RX_FATAL_STORE_ERRORS of both nodes.
    parameter integer FATAL=1,
    // Node that receives the corrupted frames: 0 A (lower ID, starts every
    // new epoch itself), 1 B (higher ID, waits for A's PONG timeout and
    // HELLO), 2 one or the other, so that each gets both lanes, both sizes
    // and the three positions.
    parameter integer TARGET=2,
    // Bit l: corrupt a frame on local RX lane l of the receiving node.
    parameter integer LANES=3,
    // Bit 0: in a small packet; bit 1: in a large packet.
    parameter integer SIZES=3,
    // Bit 0: in the first word of the payload; bit 1: in the middle; bit 2:
    // in the last word.
    parameter integer POSITIONS=7,
    parameter integer SMALL_BEATS=16,
    parameter integer LARGE_BEATS=1024,
    // Frames of the chosen size and lane left intact before each flip: moves
    // every flip to another place in the traffic of both directions.
    parameter integer SKIP=0,
    // RX_GAP_TIMEOUT_CYCLES of both nodes.
    parameter integer GAP_CYCLES=1000000,
    // 1: hide the lane RX errors from both control managers (see above).
    parameter integer HIDE=0,
    // Longest wait for a frame to corrupt (per frame of the kind, SKIP + 1
    // of them), from the flip to the session drop (plus the gap timeout with
    // HIDE), and for the recovery.
    parameter integer WAIT_US=600,
    parameter integer DROP_US=200,
    parameter integer RECOVER_US=1500,
    parameter integer STAY_US=100,
    parameter integer STALL_US=300,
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
    // through the bit-flip injector of that wire.
    reg [3:0] inj_arm=0;
    reg [15:0] inj_bytes=0;
    reg [12:0] inj_offset=0;
    reg [2:0] inj_bit=0;
    wire [7:0] inj_skip=SKIP;
    wire [3:0] inj_done, inj_idv;
    wire [19:0] inj_id_a0, inj_id_a1, inj_id_b0, inj_id_b1;
    wire [31:0] inj_seq_a0, inj_seq_a1, inj_seq_b0, inj_seq_b1;
    wire [17:0] r_a0,r_a1,r_b0,r_b1;
`define CRC_ABORT_INJECTOR(N,CLK,W,R,I,ID,SEQ) \
    tb_bonded_crc_abort_injector N (.clk(CLK),.w(W),.r(R),.arm(inj_arm[I]),.skip(inj_skip),.want_bytes(inj_bytes), \
        .offset(inj_offset),.bit_index(inj_bit),.dry_run(NEG==2),.id_valid(inj_idv[I]),.done(inj_done[I]), \
        .hit_id(ID),.hit_sequence(SEQ));
    `CRC_ABORT_INJECTOR(inj_a0,a_rx0,w_b1,r_a0,0,inj_id_a0,inj_seq_a0)
    `CRC_ABORT_INJECTOR(inj_a1,a_rx1,w_b0,r_a1,1,inj_id_a1,inj_seq_a1)
    `CRC_ABORT_INJECTOR(inj_b0,b_rx0,w_a1,r_b0,2,inj_id_b0,inj_seq_b0)
    `CRC_ABORT_INJECTOR(inj_b1,b_rx1,w_a0,r_b1,3,inj_id_b1,inj_seq_b1)

    wire act_a,act_b,flt_a,flt_b,cr_a,cr_b,tpe_a,tpe_b,rpe_a,rpe_b;
    wire [1:0] ptx_a,ptx_b,prx_a,prx_b,tfe_a,tfe_b,rfe_a,rfe_b;
    wire [16:0] dbg_a,dbg_b;
    wire a_rxv,b_rxv,a_rxs,a_rxe,b_rxs,b_rxe,a_txr,b_txr;
    wire [7:0] a_rxd,b_rxd;
    wire [31:0] a_seq,b_seq;
    wire a0r,a1r,b0r,b1r;
    wire [31:0] ga_d,gb_d;
    wire ga_s,ga_e,gb_s,gb_e;

`define CRC_ABORT_NODE(N,PEER,EXP,BCLK,BRST,TXRST,TX0,TX1,RX0,RX1,RXQ,UP,R0,R1,ACT,FLT,CR,TPE,RPE,PTX,PRX,TFE,RFE,DBG,RXV,RXD,RXS,RXE,SEQ,TXR,T0V,T0D,T0C,T1V,T1D,T1C,RR0,RR1,GD,GS,GE) \
    bonded_two_lane_phy_word_node #(.DATA_WIDTH(32),.KEEP_WIDTH(4),.SYMBOLS_PER_WORD(2), \
        .PHY_DATA_BYTES_PER_WORD(1),.PHY_RX_FIFO_DEPTH(64),.RX_PHY_STALLABLE(0), \
        .RX_STORE_IMPL(RXIMPL),.RX_LANE_IMPL(RXLANE),.TX_LANE_PREFETCH(PREFETCH),.RX_FATAL_STORE_ERRORS(FATAL),.RX_GAP_TIMEOUT_CYCLES(GAP_CYCLES), \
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
        .tx_valid(ACT),.tx_ready(TXR),.tx_data(GD),.tx_keep(4'hf),.tx_sop(GS),.tx_eop(GE), \
        .rx_valid(RXV),.rx_ready(1'b1),.rx_data(RXD),.rx_sop(RXS),.rx_eop(RXE),.rx_packet_sequence(SEQ), \
        .session_active(ACT),.control_fault(FLT),.rx_credit_error(CR),.tx_packet_error(TPE),.rx_packet_error(RPE), \
        .lane0_phy_tx_error(PTX[0]),.lane1_phy_tx_error(PTX[1]),.lane0_phy_rx_error(PRX[0]),.lane1_phy_rx_error(PRX[1]), \
        .lane0_tx_frame_error(TFE[0]),.lane1_tx_frame_error(TFE[1]),.lane0_rx_frame_error(RFE[0]),.lane1_rx_frame_error(RFE[1]), \
        .debug_rx_error_sources(DBG));

    `CRC_ABORT_NODE(node_a,64'd1,64'd2,bond_a,bond_rst_n_a,tx_rst_n_a,a_tx0,a_tx1,a_rx0,a_rx1,rxq_a,up_a,r_a0,r_a1,act_a,flt_a,cr_a,tpe_a,rpe_a,ptx_a,prx_a,tfe_a,rfe_a,dbg_a,a_rxv,a_rxd,a_rxs,a_rxe,a_seq,a_txr,a0_txv,a0_txd,a0_txc,a1_txv,a1_txd,a1_txc,a0r,a1r,ga_d,ga_s,ga_e)
    `CRC_ABORT_NODE(node_b,64'd2,64'd1,bond_b,bond_rst_n_b,tx_rst_n_b,b_tx0,b_tx1,b_rx0,b_rx1,rxq_b,up_b,r_b0,r_b1,act_b,flt_b,cr_b,tpe_b,rpe_b,ptx_b,prx_b,tfe_b,rfe_b,dbg_b,b_rxv,b_rxd,b_rxs,b_rxe,b_seq,b_txr,b0_txv,b0_txd,b0_txc,b1_txv,b1_txd,b1_txc,b0r,b1r,gb_d,gb_s,gb_e)

    // HIDE: the control managers never see a lane RX error.
    generate if(HIDE!=0) begin : hide_lane_errors
        initial begin
            force node_a.node.lane_rx_error_sync1 = 2'b00;
            force node_b.node.lane_rx_error_sync1 = 2'b00;
        end
    end endgenerate

    // Back-to-back packets while the local session is active: packet p has
    // LARGE_BEATS words when p is a multiple of 3, SMALL_BEATS otherwise. A
    // packet cut by a session drop is abandoned; the next session starts with
    // a new packet.
    reg [11:0] ba=0,bb=0;
    reg [19:0] pa=0,pb=0;
    wire [11:0] la=(`CRC_ABORT_LARGE(pa) ? LARGE_BEATS : SMALL_BEATS)-1;
    wire [11:0] lb=(`CRC_ABORT_LARGE(pb) ? LARGE_BEATS : SMALL_BEATS)-1;
    assign ga_d={pa,ba}, gb_d={pb,bb};
    assign ga_s=(ba==0), ga_e=(ba==la), gb_s=(bb==0), gb_e=(bb==lb);
    always @(posedge bond_a)
        if(!act_a) begin if(ba!=0) begin ba<=0; pa<=pa+1'b1; end end
        else if(a_txr) begin ba<=ga_e ? 12'd0 : ba+1'b1; if(ga_e) pa<=pa+1'b1; end
    always @(posedge bond_b)
        if(!act_b) begin if(bb!=0) begin bb<=0; pb<=pb+1'b1; end end
        else if(b_txr) begin bb<=gb_e ? 12'd0 : bb+1'b1; if(gb_e) pb<=pb+1'b1; end

    // Session drops, and what each node had delivered at its last one.
    reg act_a_d=0,act_b_d=0;
    integer drops_a=0,drops_b=0;
    wire [31:0] rx_pkts_a,rx_pkts_b,large_a,large_b,bytes_a,bytes_b;
    wire [31:0] gaps_a,gaps_b,lost_a,lost_b,cuts_a,cuts_b,bad_a,bad_b;
    integer mark_a=0,mark_b=0,lmark_a=0,lmark_b=0;
    real t_down_a=0,t_down_b=0;
    always @(posedge bond_a) begin
        act_a_d<=act_a;
        if(act_a_d && !act_a) begin drops_a=drops_a+1; mark_a=rx_pkts_a; lmark_a=large_a; t_down_a=$realtime; end
    end
    always @(posedge bond_b) begin
        act_b_d<=act_b;
        if(act_b_d && !act_b) begin drops_b=drops_b+1; mark_b=rx_pkts_b; lmark_b=large_b; t_down_b=$realtime; end
    end
    wire [31:0] drop_events=drops_a+drops_b;

    // The packets corrupted on the wires into a node are forbidden to its
    // scoreboard as soon as the injector knows them.
    reg watch_a=0,watch_b=0;
    reg [31:0] watch_seq_a=0,watch_seq_b=0;
    reg [3:0] idv_a_d=0,idv_b_d=0;
    always @(posedge bond_a) begin
        idv_a_d<=inj_idv;
        if(!act_a) watch_a<=1'b0;
        if(inj_idv[0] && !idv_a_d[0]) begin board_a.forbid(inj_id_a0); watch_a<=1'b1; watch_seq_a<=inj_seq_a0; end
        if(inj_idv[1] && !idv_a_d[1]) begin board_a.forbid(inj_id_a1); watch_a<=1'b1; watch_seq_a<=inj_seq_a1; end
    end
    always @(posedge bond_b) begin
        idv_b_d<=inj_idv;
        if(!act_b) watch_b<=1'b0;
        if(inj_idv[2] && !idv_b_d[2]) begin board_b.forbid(inj_id_b0); watch_b<=1'b1; watch_seq_b<=inj_seq_b0; end
        if(inj_idv[3] && !idv_b_d[3]) begin board_b.forbid(inj_id_b1); watch_b<=1'b1; watch_seq_b<=inj_seq_b1; end
    end

    // NEG=1: one bit flipped in one byte that B delivers after the first case.
    integer neg_at=-1;
    wire [7:0] b_rxd_checked=(NEG==1 && bytes_b==neg_at) ? b_rxd^8'h01 : b_rxd;
    tb_bonded_crc_abort_scoreboard #(.SMALL_BEATS(SMALL_BEATS),.LARGE_BEATS(LARGE_BEATS)) board_a (
        .clk(bond_a),.active(act_a),.valid(a_rxv),.data(a_rxd),.sop(a_rxs),.eop(a_rxe),.seq(a_seq),
        .drop_events(drop_events),.watch(watch_a),.watch_sequence(watch_seq_a),
        .packets(rx_pkts_a),.large_packets(large_a),.bytes(bytes_a),
        .gaps(gaps_a),.lost(lost_a),.cuts(cuts_a),.bad(bad_a));
    tb_bonded_crc_abort_scoreboard #(.SMALL_BEATS(SMALL_BEATS),.LARGE_BEATS(LARGE_BEATS)) board_b (
        .clk(bond_b),.active(act_b),.valid(b_rxv),.data(b_rxd_checked),.sop(b_rxs),.eop(b_rxe),.seq(b_seq),
        .drop_events(drop_events),.watch(watch_b),.watch_sequence(watch_seq_b),
        .packets(rx_pkts_b),.large_packets(large_b),.bytes(bytes_b),
        .gaps(gaps_b),.lost(lost_b),.cuts(cuts_b),.bad(bad_b));

    // What each node reports while its session is active, and when first.
    reg [16:0] dbg_seen_a=0,dbg_seen_b=0;
    reg [7:0] cause_seen_a=0,cause_seen_b=0;
    reg rpe_seen_a=0,rpe_seen_b=0,cr_seen_a=0,cr_seen_b=0,sf_seen_a=0,sf_seen_b=0;
    real t_rfe_a=0,t_rfe_b=0,t_rpe_a=0,t_rpe_b=0;
    reg dbg_clear=0;
    always @(posedge a_rx0 or posedge a_rx1 or posedge bond_a or posedge dbg_clear)
        if(dbg_clear) dbg_seen_a<=0; else if(act_a) dbg_seen_a<=dbg_seen_a|dbg_a;
    always @(posedge b_rx0 or posedge b_rx1 or posedge bond_b or posedge dbg_clear)
        if(dbg_clear) dbg_seen_b<=0; else if(act_b) dbg_seen_b<=dbg_seen_b|dbg_b;
    wire [7:0] cause_a,cause_b;
    generate if(RXIMPL!=0) begin : ring_cause
        assign cause_a=node_a.node.endpoint.rx_path.ring_store.packet_merge.packet_error_cause;
        assign cause_b=node_b.node.endpoint.rx_path.ring_store.packet_merge.packet_error_cause;
    end else begin : slot_cause
        assign cause_a=8'd0;
        assign cause_b=8'd0;
    end endgenerate
    // Inside the store, per lane: the DATA decoder never accepts the
    // corrupted frame and, with the packet rings, its words are discarded
    // (see tb_bonded_crc_abort_ring_monitor). store_aborts counts the checked
    // aborts of the four lanes, {B1, B0, A1, A0}.
    wire [127:0] store_aborts;
    wire [127:0] store_bad_lane;
    wire [31:0] store_bad=store_bad_lane[31:0]+store_bad_lane[63:32]+store_bad_lane[95:64]+store_bad_lane[127:96];
    generate if(RXIMPL!=0) begin : ring_monitors
`define CRC_ABORT_RING_MONITOR(M,NODE,L,CLK,WATCH,WSEQ,I) \
        tb_bonded_crc_abort_ring_monitor M (.clk(CLK), \
            .rst_n(NODE.node.endpoint.rx_path.ring_store.lane``L``_ring.wr_local_rst_n), \
            .abort(NODE.node.endpoint.rx_path.ring_store.ring``L``_abort), \
            .commit(NODE.node.endpoint.rx_path.ring_store.lane``L``_ring.do_commit), \
            .commit_sequence(NODE.node.endpoint.rx_path.ring_store.lane``L``_ring.wr_desc[44:13]), \
            .rewound(NODE.node.endpoint.rx_path.ring_store.lane``L``_ring.wr_spec_ptr== \
                     NODE.node.endpoint.rx_path.ring_store.lane``L``_ring.wr_commit_ptr && \
                     !NODE.node.endpoint.rx_path.ring_store.lane``L``_ring.wr_overflowed), \
            .watch(WATCH),.watch_sequence(WSEQ), \
            .aborts(store_aborts[32*I +: 32]),.bad(store_bad_lane[32*I +: 32]));
        `CRC_ABORT_RING_MONITOR(a0,node_a,0,a_rx0,watch_a,watch_seq_a,0)
        `CRC_ABORT_RING_MONITOR(a1,node_a,1,a_rx1,watch_a,watch_seq_a,1)
        `CRC_ABORT_RING_MONITOR(b0,node_b,0,b_rx0,watch_b,watch_seq_b,2)
        `CRC_ABORT_RING_MONITOR(b1,node_b,1,b_rx1,watch_b,watch_seq_b,3)
        // NEG=3: the rings do not act on an abort.
        if(NEG==3) begin : no_abort
            initial begin
                force node_a.node.endpoint.rx_path.ring_store.lane0_ring.do_abort = 1'b0;
                force node_a.node.endpoint.rx_path.ring_store.lane1_ring.do_abort = 1'b0;
                force node_b.node.endpoint.rx_path.ring_store.lane0_ring.do_abort = 1'b0;
                force node_b.node.endpoint.rx_path.ring_store.lane1_ring.do_abort = 1'b0;
            end
        end
    end else begin : slot_monitors
        reg [31:0] accepted [0:3];
        initial begin accepted[0]=0; accepted[1]=0; accepted[2]=0; accepted[3]=0; end
`define CRC_ABORT_SLOT_MONITOR(NODE,L,CLK,WATCH,WSEQ,I) \
        always @(posedge CLK) \
            if(NODE.node.endpoint.rx_path.legacy_store.lane``L``_decoder.frame_valid_pulse===1'b1 && WATCH && \
               NODE.node.endpoint.rx_path.legacy_store.lane``L``_decoder.out_packet_sequence==WSEQ) begin \
                accepted[I]<=accepted[I]+1; \
                if(accepted[I]<5) $display("%9.1f us lane %0d: the DATA decoder accepted the corrupted packet, transport sequence %0d", \
                    $realtime/1000.0, I, WSEQ); \
            end
        `CRC_ABORT_SLOT_MONITOR(node_a,0,a_rx0,watch_a,watch_seq_a,0)
        `CRC_ABORT_SLOT_MONITOR(node_a,1,a_rx1,watch_a,watch_seq_a,1)
        `CRC_ABORT_SLOT_MONITOR(node_b,0,b_rx0,watch_b,watch_seq_b,2)
        `CRC_ABORT_SLOT_MONITOR(node_b,1,b_rx1,watch_b,watch_seq_b,3)
        assign store_aborts=128'd0;
        assign store_bad_lane={accepted[3],accepted[2],accepted[1],accepted[0]};
    end endgenerate

    always @(posedge bond_a or posedge dbg_clear)
        if(dbg_clear) begin rpe_seen_a<=0; cr_seen_a<=0; sf_seen_a<=0; cause_seen_a<=0; t_rfe_a=0; t_rpe_a=0; end
        else if(act_a) begin
            rpe_seen_a<=rpe_seen_a|rpe_a; cr_seen_a<=cr_seen_a|cr_a; sf_seen_a<=sf_seen_a|node_a.node.store_fault_q;
            cause_seen_a<=cause_seen_a|cause_a;
            if(rfe_a!=0 && t_rfe_a==0) t_rfe_a=$realtime;
            if(rpe_a && t_rpe_a==0) t_rpe_a=$realtime;
        end
    always @(posedge bond_b or posedge dbg_clear)
        if(dbg_clear) begin rpe_seen_b<=0; cr_seen_b<=0; sf_seen_b<=0; cause_seen_b<=0; t_rfe_b=0; t_rpe_b=0; end
        else if(act_b) begin
            rpe_seen_b<=rpe_seen_b|rpe_b; cr_seen_b<=cr_seen_b|cr_b; sf_seen_b<=sf_seen_b|node_b.node.store_fault_q;
            cause_seen_b<=cause_seen_b|cause_b;
            if(rfe_b!=0 && t_rfe_b==0) t_rfe_b=$realtime;
            if(rpe_b && t_rpe_b==0) t_rpe_b=$realtime;
        end

    task show(input [8*40-1:0] what); begin
        $display("%9.1f us %0s: act=%b%b flt=%b%b rfe=%b/%b prx=%b/%b rpe=%b%b cr=%b%b dbg=%05x/%05x cause=%02x/%02x sid A=%0d B=%0d drops A=%0d B=%0d | A tx=%0d rx=%0d (last %0d) B tx=%0d rx=%0d (last %0d)",
            $realtime/1000.0, what, act_a,act_b,flt_a,flt_b,rfe_a,rfe_b,prx_a,prx_b,rpe_a,rpe_b,cr_a,cr_b,dbg_a,dbg_b,cause_a,cause_b,
            node_a.node.control_manager.active_session_id, node_b.node.control_manager.active_session_id,
            drops_a,drops_b,pa,rx_pkts_a,board_a.last_pkt,pb,rx_pkts_b,board_b.last_pkt);
    end endtask
    wire any_error = flt_a || flt_b || rfe_a!=0 || rfe_b!=0 || prx_a!=0 || prx_b!=0 || ptx_a!=0 || ptx_b!=0 ||
        tfe_a!=0 || tfe_b!=0 || cr_a || cr_b || tpe_a || tpe_b || rpe_a || rpe_b;
    task check_data; begin
        if(bad_a!=0 || bad_b!=0) begin
            show("data"); $fatal(1,"FAIL: delivered data check failed (A %0d, B %0d)", bad_a, bad_b);
        end
        if(store_bad!=0) begin
            show("store"); $fatal(1,"FAIL: a lane kept or accepted a corrupted frame (%0d events)", store_bad);
        end
    end endtask

    integer cases=0, k, stalled=0;
    integer d0_a, d0_b, g0_a, g0_b, c0_a, c0_b, l0_a, l0_b, p_inj, p_drop, y0_a, y0_b, nbytes, drop_limit, last_rx;
    integer aborts0, aborts;
    integer total_lost_a=0, total_lost_b=0;
    real t_inj, t_drop, t_up, t_traffic, t_rfe, t_rpe, t_last;
    reg [16:0] seen, want;
    reg [7:0] cause;
    reg [19:0] hit_id;
    reg [31:0] hit_seq;
    reg saw_rpe, saw_cr, saw_sf, dropped;
    task sample_target(input integer target); begin
        seen=target ? dbg_seen_b : dbg_seen_a; cause=target ? cause_seen_b : cause_seen_a;
        saw_rpe=target ? rpe_seen_b : rpe_seen_a; saw_cr=target ? cr_seen_b : cr_seen_a;
        saw_sf=target ? sf_seen_b : sf_seen_a;
        t_rfe=target ? t_rfe_b : t_rfe_a; t_rpe=target ? t_rpe_b : t_rpe_a;
    end endtask
    task run_case(input integer target, input integer lane, input integer big, input integer pos); begin
        if(!(act_a && act_b) || any_error) begin show("before the flip"); $fatal(1,"FAIL: link not clean before the flip"); end
        check_data;
        nbytes=4*(big ? LARGE_BEATS : SMALL_BEATS);
        inj_bytes=nbytes; inj_bit=cases%8;
        case(pos)
            0: inj_offset=cases%4;
            1: inj_offset=nbytes/2+cases%4;
            default: inj_offset=nbytes-1-cases%4;
        endcase
        d0_a=drops_a; d0_b=drops_b; g0_a=gaps_a; g0_b=gaps_b; c0_a=cuts_a; c0_b=cuts_b; l0_a=lost_a; l0_b=lost_b;
        aborts0=store_aborts[32*(2*target+lane) +: 32];
        dbg_clear=1; #1; dbg_clear=0;
        inj_arm=4'd1<<(2*target+lane);
        k=0; while((inj_done & inj_arm)==0 && k<WAIT_US*10*(SKIP+1)) begin #100; k=k+1; check_data; end
        if((inj_done & inj_arm)==0) begin
            show("no frame"); $fatal(1,"FAIL: no DATA frame of %0d bytes on lane %0d into %0s", nbytes, lane, target ? "B" : "A");
        end
        p_inj=target ? rx_pkts_b : rx_pkts_a; last_rx=p_inj; t_last=0;
        // The packet number follows a flip in the first word by a few lane
        // cycles; the scoreboard needs a bonding cycle to take it.
        #200;
        case(2*target+lane)
            0: begin hit_id=inj_id_a0; hit_seq=inj_seq_a0; t_inj=inj_a0.t_flip; end
            1: begin hit_id=inj_id_a1; hit_seq=inj_seq_a1; t_inj=inj_a1.t_flip; end
            2: begin hit_id=inj_id_b0; hit_seq=inj_seq_b0; t_inj=inj_b0.t_flip; end
            default: begin hit_id=inj_id_b1; hit_seq=inj_seq_b1; t_inj=inj_b1.t_flip; end
        endcase
        if((inj_idv & inj_arm)==0) $fatal(1,"FAIL: the injector did not read the packet number");
        inj_arm=0;

        // What the receiving node makes of it.
        drop_limit=(DROP_US+(HIDE!=0 ? GAP_CYCLES/100 : 0))*10;
        k=0; dropped=0;
        while(!dropped && k<drop_limit) begin
            #100; k=k+1; check_data;
            dropped=target ? drops_b>d0_b : drops_a>d0_a;
            if((target ? rx_pkts_b : rx_pkts_a)!=last_rx) begin last_rx=target ? rx_pkts_b : rx_pkts_a; t_last=$realtime; end
        end
        t_drop=target ? t_down_b : t_down_a; p_drop=target ? mark_b : mark_a;
        sample_target(target);
        aborts=store_aborts[32*(2*target+lane) +: 32]-aborts0;
        // Node sources (see bonded_two_lane_node): bit 4+4*lane is the DATA
        // decoder of the lane.
        want=17'd16<<(4*lane);
        if(!dropped) begin
            // Delivery in front of the gap: watch it for STALL_US more.
            y0_a=bytes_a; y0_b=bytes_b;
            repeat(STALL_US*10) begin
                #100; check_data;
                if((target ? rx_pkts_b : rx_pkts_a)!=last_rx) begin last_rx=target ? rx_pkts_b : rx_pkts_a; t_last=$realtime; end
            end
            sample_target(target);
            aborts=store_aborts[32*(2*target+lane) +: 32]-aborts0;
            show("no session drop");
            $display("case %0d: into %0s on lane %0d, %0d-byte packet %0d (transport sequence %0d), bit %0d of payload byte %0d: no session drop in %0.1f us; lane frame error %0s (sources %05x), rx_packet_error %0s (cause %02x), rx_credit_error %0d, store fault %0d, ring aborts %0d; %0d packets delivered after the flip, the last one (packet %0d) %0.1f us after it; in the last %0d us %0d bytes delivered by %0s and %0d the other way; sessions active A=%0d B=%0d; sender at packet %0d",
                cases, target ? "B" : "A", lane, nbytes, hit_id, hit_seq, inj_bit, inj_offset, ($realtime-t_inj)/1000.0,
                t_rfe!=0 ? "raised" : "not raised", seen, t_rpe!=0 ? "raised" : "not raised", cause, saw_cr, saw_sf, aborts,
                (target ? rx_pkts_b : rx_pkts_a)-p_inj, target ? board_b.last_pkt : board_a.last_pkt,
                t_last!=0 ? (t_last-t_inj)/1000.0 : 0.0, STALL_US, target ? bytes_b-y0_b : bytes_a-y0_a, target ? "B" : "A",
                target ? bytes_a-y0_a : bytes_b-y0_b, act_a, act_b, target ? pa : pb);
            if(t_rfe!=0) $display("        lane frame error %0.1f us after the flip", (t_rfe-t_inj)/1000.0);
            if(t_rpe!=0) $display("        rx_packet_error %0.1f us after the flip", (t_rpe-t_inj)/1000.0);
            if(!(HIDE!=0 && FATAL==0))
                $fatal(1,"FAIL: the corrupted frame did not end the session of %0s", target ? "B" : "A");
            // Stall expected: the sessions are up, the node delivered
            // nothing during the watch, and nothing from the corrupted packet
            // on; the other direction is not affected.
            if(!act_a || !act_b || drops_a!=d0_a || drops_b!=d0_b) $fatal(1,"FAIL: a session dropped although no error is fatal");
            if((target ? bytes_b-y0_b : bytes_a-y0_a)!=0) $fatal(1,"FAIL: delivery did not stop in front of the corrupted packet");
            if((target ? bytes_a-y0_a : bytes_b-y0_b)<STALL_US*90/4) $fatal(1,"FAIL: the other direction stopped too");
            if((target ? board_b.last_pkt : board_a.last_pkt)>=hit_id) $fatal(1,"FAIL: a packet was delivered past the corrupted one");
            if((seen & want)==0) $fatal(1,"FAIL: DATA decoder error %05x not reported (seen %05x)", want, seen);
            if(RXIMPL!=0 && (!saw_rpe || (cause & 8'h60)==0)) $fatal(1,"FAIL: the packet-ring store did not report the gap");
            if(RXIMPL!=0 && aborts==0) $fatal(1,"FAIL: no ring abort seen for the corrupted frame");
            stalled=1; cases=cases+1;
        end else begin
            // Recovery: both nodes changed epoch, both sessions are active,
            // and each node has delivered three packets and a large one
            // since its drop.
            t_up=0; k=0;
            while(!(drops_a>d0_a && drops_b>d0_b && act_a && act_b &&
                    rx_pkts_a>=mark_a+3 && rx_pkts_b>=mark_b+3 && large_a>lmark_a && large_b>lmark_b) && k<RECOVER_US*10) begin
                #100; k=k+1; check_data;
                if(t_up==0 && drops_a>d0_a && drops_b>d0_b && act_a && act_b) t_up=$realtime;
            end
            if(k>=RECOVER_US*10) begin
                show("not recovered");
                $fatal(1,"FAIL: case %0d, flip into %0s: no recovery in %0d us (session drops A=%0d B=%0d)",
                    cases, target ? "B" : "A", RECOVER_US, drops_a-d0_a, drops_b-d0_b);
            end
            t_traffic=$realtime; y0_a=bytes_a; y0_b=bytes_b;
            if(neg_at<0) neg_at=bytes_b+200;
            repeat(STAY_US) begin
                #1000; check_data;
                if(!act_a || !act_b || any_error) begin
                    show("not stable");
                    $fatal(1,"FAIL: case %0d, flip into %0s: session lost or error flag %0.1f us after recovery (session drops A=%0d B=%0d)",
                        cases, target ? "B" : "A", ($realtime-t_traffic)/1000.0, drops_a-d0_a, drops_b-d0_b);
                end
            end
            $display("case %0d: into %0s on lane %0d, %0d-byte packet %0d (transport sequence %0d), bit %0d of payload byte %0d: lane frame error after %0.2f us, session of %0s down after %0.2f us (sources %05x, rx_packet_error %0d cause %02x, rx_credit_error %0d, store fault %0d, ring aborts %0d), %0d packets delivered in between; session drops A=%0d B=%0d, both active %0.1f us after the flip, traffic both ways after %0.1f us, then %0d/%0d bytes in %0d us; packets lost A->B %0d, B->A %0d; cut in delivery A=%0d B=%0d",
                cases, target ? "B" : "A", lane, nbytes, hit_id, hit_seq, inj_bit, inj_offset,
                t_rfe!=0 ? (t_rfe-t_inj)/1000.0 : -1.0, target ? "B" : "A", (t_drop-t_inj)/1000.0, seen, saw_rpe, cause, saw_cr, saw_sf, aborts,
                p_drop-p_inj, drops_a-d0_a, drops_b-d0_b, (t_up-t_inj)/1000.0, (t_traffic-t_inj)/1000.0,
                bytes_a-y0_a, bytes_b-y0_b, STAY_US, lost_b-l0_b, lost_a-l0_a, cuts_a-c0_a, cuts_b-c0_b);
            total_lost_a=total_lost_a+(lost_a-l0_a); total_lost_b=total_lost_b+(lost_b-l0_b);
            if((seen & want)==0) $fatal(1,"FAIL: DATA decoder error %05x not reported during the session (seen %05x)", want, seen);
            if(RXIMPL!=0 && aborts==0) $fatal(1,"FAIL: no ring abort seen for the corrupted frame");
            if(HIDE!=0 && !saw_sf) $fatal(1,"FAIL: the session dropped without a store fault although the lane errors are hidden");
            if(drops_a-d0_a!=1 || drops_b-d0_b!=1)
                $fatal(1,"FAIL: one flip caused %0d session drops on A and %0d on B, expected 1 and 1", drops_a-d0_a, drops_b-d0_b);
            if(gaps_a-g0_a>1 || gaps_b-g0_b>1) $fatal(1,"FAIL: more than one gap in the delivered packets of a direction");
            if(cuts_a-c0_a>1 || cuts_b-c0_b>1) $fatal(1,"FAIL: more than one packet cut in delivery by one session drop");
            // The corrupted packet is lost, with what was in flight.
            if((target ? lost_b-l0_b : lost_a-l0_a)<1) $fatal(1,"FAIL: no packet missing at %0s after a corrupted frame", target ? "B" : "A");
            // A quarter of the paced rate of 90 bytes per 100 cycles.
            if(bytes_a-y0_a<STAY_US*90/4 || bytes_b-y0_b<STAY_US*90/4) $fatal(1,"FAIL: traffic too slow after recovery");
            cases=cases+1;
        end
    end endtask

    integer lane, big, pos, target;
    initial begin
        if(SMALL_BEATS<2 || LARGE_BEATS<=SMALL_BEATS || LARGE_BEATS>1024)
            $fatal(1,"FAIL: packets of 2 <= SMALL_BEATS < LARGE_BEATS <= 1024 words are required");
        if(SKIP<0 || SKIP>255) $fatal(1,"FAIL: SKIP must be between 0 and 255");
        if(NEG==3 && RXIMPL==0) $fatal(1,"FAIL: NEG=3 needs the packet rings");
        #200; tx_rst_n_a=1; bond_rst_n_a=1; #3000; tx_rst_n_b=1; bond_rst_n_b=1;
        #33000; rxq_b=1; #100; up_b=1; #30000; rxq_a=1; #100; up_a=1;
        k=0; while(!(act_a && act_b && rx_pkts_a>=6 && rx_pkts_b>=6 && large_a>=2 && large_b>=2) && k<2000) begin #1000; k=k+1; end
        if(!(act_a && act_b && rx_pkts_a>=6 && rx_pkts_b>=6)) begin show("start"); $fatal(1,"FAIL: no traffic after start"); end
        if(drops_a!=0 || drops_b!=0) begin show("start"); $fatal(1,"FAIL: session drop during start"); end
        for(lane=0;lane<2;lane=lane+1)
            for(big=0;big<2;big=big+1)
                for(pos=0;pos<3;pos=pos+1)
                    if(LANES[lane] && SIZES[big] && POSITIONS[pos] && !stalled) begin
                        target=(TARGET==2) ? (lane+big+pos)%2 : TARGET;
                        run_case(target,lane,big,pos);
                    end
        check_data;
        if(cases==0) $fatal(1,"FAIL: no case selected");
        if(cuts_a>drops_a || cuts_b>drops_b) $fatal(1,"FAIL: a packet lost its end without a session drop");
        if(stalled)
            $display("PASS: tb_bonded_rx_crc_abort, RX store %0d, store errors fatal %0d, lane errors hidden: delivery stalled in front of the corrupted packet, nothing of it delivered (%0d and %0d packets delivered)",
                RXIMPL, FATAL, rx_pkts_a, rx_pkts_b);
        else
            $display("PASS: tb_bonded_rx_crc_abort, RX store %0d, store errors fatal %0d%0s: %0d corrupted packets, none delivered; %0d and %0d packets delivered complete and in order, %0d and %0d lost with the session drops, %0d and %0d cut by a drop",
                RXIMPL, FATAL, HIDE!=0 ? ", lane errors hidden" : "", cases, rx_pkts_a, rx_pkts_b, total_lost_a, total_lost_b, cuts_a, cuts_b);
        $finish;
    end
endmodule
