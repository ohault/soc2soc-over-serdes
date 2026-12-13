// SPDX-License-Identifier: BSD-2-Clause
// Byte-stream v0 DATA frame decoder that stores the payload in a packet ring.
//
// It accepts and rejects frames exactly as bonded_wire_rx_lane does, but has
// no payload buffer and no output phase. Payload bytes go to a
// bonded_rx_payload_packer as they arrive, and from there to the speculative
// side of a bonded_packet_ring. Once the header CRC-16, the frame CRC-32C,
// the session, the lane and the frame sequence have all been checked, the
// packet is committed with the descriptor
//   ring_desc = {packet_sequence[31:0], payload_length[12:0]}
// Every other end of a frame aborts the ring, so the words of a rejected
// frame are never addressable from the read side. pl_clear empties the
// packer at each of those ends and again at every frame start.
//
// The input is stalled only for the one check cycle that follows the last
// byte of a frame: in_ready = !rst && state != ST_CHECK.
//
// Payload: with P = body length - 4, the P bytes from frame offset 28 go to
// the packer, pl_last on the last one; the trailing CRC is not stored. P is
// taken from the header before the header CRC is known and is limited to
// MAX_PAYLOAD, so a frame writes at most ceil(MAX_PAYLOAD/4) words. A legal
// empty packet (P = 0) is stored as one zero word with payload_length = 1,
// the one-zero-byte marker of bonded_wire_rx_lane; pl_empty is given with
// the byte at offset 27.
//
// Timing towards the ring. pl_* are valid in the cycle in which the byte is
// accepted; ring_abort, ring_commit, ring_desc, pl_clear, frame_valid_pulse
// and frame_error are registers, set at the end of the cycle that decides.
// ring_commit_ready is sampled in the check cycle. The ring cannot withdraw
// it before it sees ring_commit one cycle later, because nothing is written
// in between and its descriptor FIFO only empties.
//
// Invariant: the last ring write of a packet precedes its descriptor push by
// at least 5 lane cycles. The last payload byte (or the byte at offset 27 of
// an empty packet) is followed by the four CRC bytes and by the check cycle;
// the packer register and the ring_commit register each add one cycle to
// their side, which cancels out.
//
// A commit refused by the ring (ring full during the frame, or descriptor
// FIFO full) means that the peer sent beyond its grant: the frame is aborted
// and reported as a frame error unless relaxed.
module bonded_wire_rx_lane_store #(
    parameter integer LANE_ID = 0,
    parameter integer MAX_PAYLOAD = 4096,
    parameter integer DYNAMIC_LANE_ID = 0
) (
    input wire clk, input wire rst,
    // While the local session is not active (handshake in progress), frames
    // can legitimately be lost or arrive ahead of the local handshake: drop
    // bad frames without latching a frame error.
    input wire relaxed,
    input wire [63:0] expected_session_id,
    input wire [31:0] expected_frame_sequence_override,
    input wire [7:0] expected_lane_id,
    input wire in_valid, output wire in_ready,
    input wire [7:0] in_data, input wire in_sop, input wire in_eop,
    output reg [7:0] out_lane_id,
    output reg [31:0] expected_frame_sequence,
    output reg frame_error, output reg frame_valid_pulse,

    // Payload bytes, to bonded_rx_payload_packer.
    output reg pl_clear,
    output wire pl_valid,
    output wire [7:0] pl_data,
    output wire pl_last,
    output wire pl_empty,

    // Write side of bonded_packet_ring.
    output reg ring_abort,
    output reg ring_commit,
    output reg [44:0] ring_desc,
    input wire ring_commit_ready
);
    localparam integer MAX_FRAME = 24 + 4 + MAX_PAYLOAD + 4;
    localparam integer HEADER_BYTES = 28;
    localparam [1:0] ST_IDLE=2'd0, ST_COLLECT=2'd1, ST_CHECK=2'd2;
    localparam [12:0] PAYLOAD_LIMIT = MAX_PAYLOAD;

    initial begin
        // payload_length has 13 bits in the descriptor.
        if (MAX_PAYLOAD < 1 || MAX_PAYLOAD > 4096)
            $error("MAX_PAYLOAD must be between 1 and 4096");
    end

    reg [1:0] state;
    reg [12:0] rx_count;
    // Header bytes 0..27 are checked field by field and stay in registers.
    // The trailing CRC bytes are tracked by tail0..tail3.
    reg [7:0] frame_mem [0:HEADER_BYTES-1];
    reg [7:0] tail0, tail1, tail2, tail3;
    reg [15:0] header_crc;
    reg [31:0] frame_crc;
    reg [63:0] active_session;

    // Payload window of the frame being collected. payload_last is the
    // frame offset of the last payload byte.
    reg [12:0] payload_last;
    reg payload_none;
    reg payload_active;

    function [15:0] crc16_byte(input [15:0] crc_in,input [7:0] data);
        integer k; reg [15:0] c;
        begin
            c=crc_in ^ {data,8'h00};
            for(k=0;k<8;k=k+1)
                c=c[15] ? ((c<<1)^16'h1021) : (c<<1);
            crc16_byte=c;
        end
    endfunction
    function [31:0] crc32c_byte(input [31:0] crc_in,input [7:0] data);
        integer k; reg [31:0] c;
        begin
            c=crc_in ^ data;
            for(k=0;k<8;k=k+1)
                c=c[0] ? ((c>>1)^32'h82f63b78) : (c>>1);
            crc32c_byte=c;
        end
    endfunction

    wire [15:0] body_length = {frame_mem[20],frame_mem[21]};
    wire [15:0] body_payload = body_length - 16'd4;
    wire [12:0] payload_bytes =
        (body_length < 16'd4) ? 13'd0 :
        (body_payload > MAX_PAYLOAD) ? PAYLOAD_LIMIT : body_payload[12:0];

    assign in_ready = !rst && (state==ST_IDLE || state==ST_COLLECT);

    // A byte that continues the frame being collected. A byte with in_sop
    // restarts the frame instead and is never payload.
    wire collect_fire = in_valid && in_ready && (state==ST_COLLECT) && !in_sop;
    assign pl_valid = collect_fire && payload_active;
    assign pl_data = in_data;
    assign pl_last = pl_valid && (rx_count==payload_last);
    assign pl_empty = collect_fire && payload_none && (rx_count==13'd27);

    always @(posedge clk) begin
        if(rst) begin
            state<=ST_IDLE; rx_count<=0;
            tail0<=0; tail1<=0; tail2<=0; tail3<=0;
            header_crc<=16'hffff; frame_crc<=32'hffffffff;
            active_session<=0;
            payload_last<=0; payload_none<=0; payload_active<=0;
            out_lane_id<=0;
            expected_frame_sequence<=0; frame_error<=0; frame_valid_pulse<=0;
            pl_clear<=0; ring_abort<=0; ring_commit<=0; ring_desc<=0;
        end else begin
            frame_valid_pulse<=0;
            pl_clear<=0; ring_abort<=0; ring_commit<=0;
            if(in_valid && in_ready) begin
                if(state==ST_IDLE) begin
                    if(!in_sop || in_eop || expected_session_id==0) begin
                        if(!relaxed) frame_error<=1;
                    end else begin
                        state<=ST_COLLECT; rx_count<=1;
                        frame_mem[0]<=in_data;
                        tail0<=in_data; tail1<=0; tail2<=0; tail3<=0;
                        header_crc<=crc16_byte(16'hffff,in_data);
                        frame_crc<=32'hffffffff;
                        active_session<=expected_session_id;
                        payload_active<=0;
                        pl_clear<=1;
                    end
                end else begin
                    if(in_sop) begin
                        // A fresh SOP is an explicit resynchronization point:
                        // discard the truncated frame and start collecting anew.
                        if(!relaxed) frame_error<=1; state<=ST_COLLECT; rx_count<=1;
                        frame_mem[0]<=in_data;
                        tail0<=in_data; tail1<=0; tail2<=0; tail3<=0;
                        header_crc<=crc16_byte(16'hffff,in_data);
                        frame_crc<=32'hffffffff;
                        active_session<=expected_session_id;
                        payload_active<=0;
                        ring_abort<=1; pl_clear<=1;
                    end else if(rx_count>=MAX_FRAME) begin
                        if(!relaxed) frame_error<=1; state<=ST_IDLE; rx_count<=0;
                        payload_active<=0;
                        ring_abort<=1; pl_clear<=1;
                    end else begin
                        if(rx_count<HEADER_BYTES)
                            frame_mem[rx_count]<=in_data;
                        if(rx_count<22)
                            header_crc<=crc16_byte(header_crc,in_data);
                        if(rx_count>=4)
                            frame_crc<=crc32c_byte(frame_crc,tail3);
                        tail3<=tail2; tail2<=tail1; tail1<=tail0; tail0<=in_data;
                        rx_count<=rx_count+1'b1;
                        // The length field is complete from offset 22 on. It
                        // is used before the header CRC is checked: a wrong
                        // value only changes what is written speculatively.
                        if(rx_count==13'd23) begin
                            payload_last<=13'd27+payload_bytes;
                            payload_none<=(payload_bytes==13'd0);
                        end
                        if(rx_count==13'd27)
                            payload_active<=!payload_none;
                        if(pl_last)
                            payload_active<=0;
                        if(in_eop) state<=ST_CHECK;
                    end
                end
            end

            if(state==ST_CHECK) begin
                state<=ST_IDLE; rx_count<=0;
                payload_active<=0;
                if(frame_mem[0]!=8'h53 || frame_mem[1]!=8'h42 ||
                   frame_mem[2]!=8'h01 || frame_mem[3]!=8'h01 ||
                   frame_mem[4]!=8'h00 ||
                   (DYNAMIC_LANE_ID ? ((expected_lane_id!=8'hff) && (frame_mem[5]!=expected_lane_id)) : (frame_mem[5]!=LANE_ID[7:0])) ||
                   frame_mem[6]!=8'h00 || frame_mem[7]!=8'h18 ||
                   {frame_mem[22],frame_mem[23]}!=header_crc ||
                   body_length<4 ||
                   body_length>MAX_PAYLOAD+4 ||
                   rx_count!=(24+body_length+4) ||
                   {tail3,tail2,tail1,tail0}!=~frame_crc) begin
                    if(!relaxed) frame_error<=1;
                    ring_abort<=1; pl_clear<=1;
                end else if({frame_mem[8],frame_mem[9],frame_mem[10],frame_mem[11],
                             frame_mem[12],frame_mem[13],frame_mem[14],frame_mem[15]}!=active_session) begin
                    // A complete frame from an older or unadopted session is
                    // stale, not a physical-lane framing error.
                    ring_abort<=1; pl_clear<=1;
                end else if({frame_mem[16],frame_mem[17],frame_mem[18],frame_mem[19]}!=expected_frame_sequence_override ||
                            expected_frame_sequence_override==32'hffffffff) begin
                    if(!relaxed) frame_error<=1;
                    ring_abort<=1; pl_clear<=1;
                end else if(!ring_commit_ready) begin
                    // The ring could not take the whole packet or has no
                    // room for its descriptor.
                    if(!relaxed) frame_error<=1;
                    ring_abort<=1; pl_clear<=1;
                end else begin
                    ring_commit<=1;
                    // Represent a legal empty DATA packet by one zero byte,
                    // as on the byte-stream interface of bonded_wire_rx_lane.
                    ring_desc<={frame_mem[24],frame_mem[25],frame_mem[26],frame_mem[27],
                                (body_length==16'd4) ? 13'd1 : body_payload[12:0]};
                    out_lane_id<=frame_mem[5];
                    expected_frame_sequence<=expected_frame_sequence_override+1'b1;
                    frame_valid_pulse<=1;
                end
            end
        end
    end

    `ifndef SYNTHESIS
    // synthesis translate_off
    always @(posedge clk) begin
        if (!rst) begin
            // ring_commit_ready was high in the check cycle and must still
            // be high now that the ring sees the commit.
            if (ring_commit && !ring_commit_ready)
                $error("bonded_wire_rx_lane_store: the ring refuses an announced commit");
            if (payload_active && state==ST_IDLE)
                $error("bonded_wire_rx_lane_store: payload window open outside a frame");
        end
    end
    // synthesis translate_on
    `endif
endmodule
