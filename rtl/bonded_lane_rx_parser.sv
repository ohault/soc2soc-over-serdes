// SPDX-License-Identifier: BSD-2-Clause
// Stall-free v0 lane receiver for PHY word lanes (RX_LANE_IMPL=1).
//
// Replaces, on one lane, the byte framer (magic search and header replay),
// the frame-type demultiplexer, the DATA store decoder
// (bonded_wire_rx_lane_store) and the CONTROL decoder
// (bonded_control_frame_rx). It has no ready: it takes one PHY word per
// cycle, carrying one or two frame bytes, and a frame starts with the word
// that the PHY adapter marks as SOP (the K28.5 frame-start word), so no
// search is needed. Every field is checked as its bytes pass; the verdict on
// a frame is taken in the cycle after its last byte, while the next frame
// may already be arriving.
//
// Input, registered once inside: in_valid with in_keep 01 (one byte,
// in_data[7:0]) or 11 (two bytes, in_data[7:0] first); in_sop marks the
// first byte of a frame (offset 0).
//
// Frame handling, by offset in the frame:
//   0..3    magic and type, checked once offset 4 is reached (1 = DATA,
//           2 = CONTROL); anything else is a framing error.
//   20..21  body length, checked once offset 22 is reached: DATA 4..
//           MAX_PAYLOAD+4, CONTROL 1..26. It sets the frame length
//           N = 28 + length (24-byte header, body, 4-byte CRC-32C).
//   22..23  header CRC-16 over offsets 0..21, checked once offset 24 is
//           reached.
//   A failure of one of these three checks is a framing error; the rest of
//   the frame is then discarded silently until the next SOP.
//   28..    DATA payload, to bonded_rx_payload_packer (pl_*), one or two
//           bytes per cycle, in the cycle in which they arrive; an empty
//           packet writes the one-zero-word marker (pl_empty, at offset 27).
//   N-4..   CRC-32C over offsets 0..N-5; offset N-1 ends the frame.
// The checks at the end of a frame are those of bonded_wire_rx_lane_store
// for DATA (commit or abort of the ring) and of bonded_control_frame_rx for
// CONTROL (a validated message goes to a one-entry holding register that
// ctrl_ready empties; a message that finds it still full is dropped and is a
// CONTROL frame error).
//
// Framing rules: a SOP inside a frame truncates it (framing error, ring
// abort); bytes outside a frame are discarded, and are a framing error only
// after a frame that ended in sync. After a reset the parser discards
// silently until the first SOP. While relaxed (local session not active) no
// error is latched and latched errors are cleared; CONTROL acceptance then
// follows the relaxed rule of bonded_control_frame_rx.
//
// Resets: rst is the lane's CONTROL-side reset (new epoch, flush, lane reset)
// and restarts framing; data_rst (datapath reset) clears the DATA outputs and
// stops storing payload. DATA frames are stored only while data_enable is
// high and data_rst low for the whole frame; otherwise they are dropped
// silently, without a frame pulse, like the demultiplexer did.
module bonded_lane_rx_parser #(
    parameter integer LANE_ID = 0,
    parameter integer MAX_PAYLOAD = 4096,
    parameter integer DYNAMIC_LANE_ID = 1
) (
    input wire clk,
    input wire rst,
    input wire data_rst,
    input wire relaxed,
    input wire data_enable,
    input wire [63:0] expected_session_id,
    input wire [31:0] expected_frame_sequence_override,
    input wire [7:0] expected_lane_id,

    input wire in_valid,
    input wire in_sop,
    input wire [1:0] in_keep,
    input wire [15:0] in_data,

    output reg framing_error,

    // DATA: frame verdicts and the write side of the packer and ring.
    output reg data_frame_error,
    output reg data_frame_pulse,
    output reg [7:0] data_lane_id,
    output reg pl_clear,
    output wire pl_valid,
    output wire [15:0] pl_data,
    output wire [1:0] pl_keep,
    output wire pl_last,
    output wire pl_empty,
    output reg ring_abort,
    output reg ring_commit,
    output reg [44:0] ring_desc,
    input wire ring_commit_ready,

    // CONTROL: validated messages and frame verdicts.
    output reg ctrl_valid,
    input wire ctrl_ready,
    output reg [207:0] ctrl_body,
    output reg [5:0] ctrl_body_length,
    output reg [31:0] received_frame_sequence,
    output reg [7:0] received_lane_id,
    output reg [63:0] received_session_id,
    output reg new_session_hello_pulse,
    output reg ctrl_frame_pulse,
    output reg ctrl_frame_error
);
    localparam integer MEM_BYTES = 50;       // Header and CONTROL body: offsets 0..49.
    localparam [15:0] DATA_MAX_BODY = MAX_PAYLOAD + 4;

    initial begin
        if (MAX_PAYLOAD < 1 || MAX_PAYLOAD > 4096)
            $error("MAX_PAYLOAD must be between 1 and 4096");
    end

    function [15:0] crc16_byte(input [15:0] ci, input [7:0] d);
        integer k; reg [15:0] c;
        begin c = ci ^ {d, 8'h00}; for (k = 0; k < 8; k = k + 1) c = c[15] ? ((c << 1) ^ 16'h1021) : (c << 1); crc16_byte = c; end
    endfunction
    function [31:0] crc32c_byte(input [31:0] ci, input [7:0] d);
        integer k; reg [31:0] c;
        begin c = ci ^ d; for (k = 0; k < 8; k = k + 1) c = c[0] ? ((c >> 1) ^ 32'h82f63b78) : (c >> 1); crc32c_byte = c; end
    endfunction
    function body_valid(input [7:0] opcode, input [5:0] length);
        begin
            case (opcode)
                8'h01: body_valid = (length == 26);
                8'h02: body_valid = (length == 12);
                8'h03: body_valid = (length == 13);
                8'h04, 8'h05, 8'h07: body_valid = (length == 5);
                8'h06: body_valid = (length == 3);
                default: body_valid = 1'b0;
            endcase
        end
    endfunction


    // Input register: the PHY adapter's word valid logic and the parser's
    // offset decode would otherwise share one lane clock cycle.
    reg w_valid, w_sop;
    reg [1:0] w_keep;
    reg [15:0] w_data;
    always @(posedge clk) begin
        w_valid <= in_valid && !rst;
        w_sop <= in_sop;
        w_keep <= in_keep;
        w_data <= in_data;
    end

    // Frame state.
    reg in_frame;            // Between a SOP and the end of its frame.
    reg synced;              // The last frame ended at its length.
    reg [12:0] off;          // Offset of the next byte of the frame.
    reg type_done, len_done, hcrc_done;
    reg is_data, is_ctrl;
    reg data_ok;             // DATA frame whose payload is being stored.
    reg data_veto;           // DATA was off at some point of this frame.
    reg [12:0] flen;         // Frame length N, from offset 22 on.
    reg [12:0] pay_last;     // Offset of the last payload byte.
    reg pay_none;            // Empty DATA packet.
    reg [7:0] fm [0:MEM_BYTES-1];
    reg [7:0] tl [0:3];      // CRC-32C bytes, offsets N-4..N-1.
    reg [15:0] hcrc;
    reg [31:0] fcrc;
    reg [63:0] sess_snap;    // expected_session_id at SOP.
    reg check_data, check_ctrl, check_data_ok;
    reg ctrl_synced;         // A CONTROL frame was accepted since the reset.

    wire data_on = data_enable && !data_rst;
    wire start = w_valid && w_sop;
    wire [12:0] base = start ? 13'd0 : off;
    wire [12:0] o0 = base;
    wire [12:0] o1 = base + 13'd1;
    wire [7:0] b0 = w_data[7:0];
    wire [7:0] b1 = w_data[15:8];

    // Header checks, evaluated from registered bytes once their offsets have
    // passed. A failure discards the word of the same cycle.
    wire [15:0] body_length = {fm[20], fm[21]};
    wire magic_ok = fm[0] == 8'h53 && fm[1] == 8'h42 && fm[2] == 8'h01;
    wire do_type = in_frame && !type_done && off >= 13'd4;
    wire type_bad = !magic_ok || (fm[3] != 8'h01 && fm[3] != 8'h02);
    wire do_len = in_frame && type_done && !len_done && off >= 13'd22;
    wire len_bad = is_data ? (body_length < 16'd4 || body_length > DATA_MAX_BODY)
                           : (fm[20] != 8'h00 || fm[21] == 8'h00 || fm[21] > 8'd26);
    wire do_hcrc = in_frame && len_done && !hcrc_done && off >= 13'd24;
    wire hcrc_bad = {fm[22], fm[23]} != hcrc;
    wire header_fail = (do_type && type_bad) || (do_len && len_bad) || (do_hcrc && hcrc_bad);

    // Bytes of the current word that belong to the frame.
    wire live = w_valid && (start || (in_frame && !header_fail));
    wire v0 = live && w_keep[0];
    wire v1 = live && w_keep[1];
    wire len_known = len_done;   // flen is valid (offsets >= 27 come later).
    wire e0 = v0 && len_known && o0 == flen - 13'd1;
    wire e1 = v1 && !e0 && len_known && o1 == flen - 13'd1;
    wire v1_in = v1 && !e0;      // Byte 1 is not past the end of the frame.

    // DATA payload of this word.
    wire pay_on = data_ok && !start && in_frame && !header_fail && data_on && !pay_none;
    wire p0 = pay_on && v0 && o0 >= 13'd28 && o0 <= pay_last;
    wire p1 = pay_on && v1_in && o1 >= 13'd28 && o1 <= pay_last;
    assign pl_valid = p0 || p1;
    assign pl_keep = (p0 && p1) ? 2'b11 : 2'b01;
    assign pl_data = (p0 && p1) ? {b1, b0} : (p0 ? {8'h00, b0} : {8'h00, b1});
    assign pl_last = (p0 && o0 == pay_last) || (p1 && o1 == pay_last);
    assign pl_empty = data_ok && !start && in_frame && !header_fail && data_on && pay_none &&
                      ((v0 && o0 == 13'd27) || (v1_in && o1 == 13'd27));

    // Running CRCs over the bytes of this word.
    wire h0 = v0 && o0 < 13'd22;
    wire h1 = v1_in && o1 < 13'd22;
    wire [15:0] hcrc_in = start ? 16'hffff : hcrc;
    wire [15:0] hcrc_a = h0 ? crc16_byte(hcrc_in, b0) : hcrc_in;
    wire [15:0] hcrc_b = h1 ? crc16_byte(hcrc_a, b1) : hcrc_a;
    wire c0 = v0 && (!len_known || o0 < flen - 13'd4);
    wire c1 = v1_in && (!len_known || o1 < flen - 13'd4);
    wire [31:0] fcrc_in = start ? 32'hffffffff : fcrc;
    wire [31:0] fcrc_a = c0 ? crc32c_byte(fcrc_in, b0) : fcrc_in;
    wire [31:0] fcrc_b = c1 ? crc32c_byte(fcrc_a, b1) : fcrc_a;
    wire t0 = v0 && len_known && o0 >= flen - 13'd4;
    wire t1 = v1_in && len_known && o1 >= flen - 13'd4;
    wire [12:0] tail_base = flen - 13'd4;
    wire [12:0] ti0 = o0 - tail_base;
    wire [12:0] ti1 = o1 - tail_base;

    // Verdicts (cycle after the last byte), from registered state.
    wire [63:0] frame_session = {fm[8], fm[9], fm[10], fm[11], fm[12], fm[13], fm[14], fm[15]};
    wire [31:0] frame_sequence = {fm[16], fm[17], fm[18], fm[19]};
    wire crc_ok = {tl[0], tl[1], tl[2], tl[3]} == ~fcrc;
    wire lane_ok = DYNAMIC_LANE_ID ? (expected_lane_id == 8'hff || fm[5] == expected_lane_id)
                                   : (fm[5] == LANE_ID[7:0]);
    wire common_ok = fm[4] == 8'h00 && lane_ok && fm[6] == 8'h00 && fm[7] == 8'h18 && crc_ok;
    wire data_frame_bad = !magic_ok || fm[3] != 8'h01 || !common_ok;
    wire ctrl_frame_bad = !magic_ok || fm[3] != 8'h02 || !common_ok || fm[5] > 8'd1 ||
                          frame_session == 64'd0 || !body_valid(fm[24], fm[21][5:0]);
    wire seq_unusable = expected_frame_sequence_override == 32'hffffffff;
    wire ctrl_hold_free = !ctrl_valid || ctrl_ready;

    integer i;
    always @(posedge clk) begin
        if (rst) begin
            in_frame <= 1'b0; synced <= 1'b0; off <= 13'd0;
            type_done <= 1'b0; len_done <= 1'b0; hcrc_done <= 1'b0;
            is_data <= 1'b0; is_ctrl <= 1'b0; data_ok <= 1'b0; data_veto <= 1'b0;
            flen <= 13'd0; pay_last <= 13'd0; pay_none <= 1'b0;
            hcrc <= 16'hffff; fcrc <= 32'hffffffff; sess_snap <= 64'd0;
            check_data <= 1'b0; check_ctrl <= 1'b0; check_data_ok <= 1'b0;
            ctrl_synced <= 1'b0;
            framing_error <= 1'b0; ctrl_frame_error <= 1'b0;
            ctrl_valid <= 1'b0; ctrl_body <= 208'd0; ctrl_body_length <= 6'd0;
            received_frame_sequence <= 32'd0; received_lane_id <= 8'd0; received_session_id <= 64'd0;
            new_session_hello_pulse <= 1'b0; ctrl_frame_pulse <= 1'b0;
            // A DATA frame cut by this reset may have written ring words.
            ring_abort <= 1'b1; pl_clear <= 1'b1; ring_commit <= 1'b0;
            data_frame_pulse <= 1'b0;
            if (data_rst) begin
                data_frame_error <= 1'b0; data_lane_id <= 8'd0; ring_desc <= 45'd0;
            end
        end else begin
            new_session_hello_pulse <= 1'b0; ctrl_frame_pulse <= 1'b0;
            data_frame_pulse <= 1'b0;
            ring_abort <= 1'b0; ring_commit <= 1'b0; pl_clear <= 1'b0;
            check_data <= 1'b0; check_ctrl <= 1'b0;
            if (ctrl_valid && ctrl_ready) ctrl_valid <= 1'b0;

            // ---- Framing ----
            if (start) begin
                if (in_frame) begin
                    // Truncated frame.
                    if (!relaxed) framing_error <= 1'b1;
                    ring_abort <= 1'b1;
                end
                in_frame <= 1'b1;
                type_done <= 1'b0; len_done <= 1'b0; hcrc_done <= 1'b0;
                is_data <= 1'b0; is_ctrl <= 1'b0; data_ok <= 1'b0;
                data_veto <= !data_on;
                sess_snap <= expected_session_id;
                pl_clear <= 1'b1;
            end else if (in_frame && header_fail) begin
                if (!relaxed) framing_error <= 1'b1;
                in_frame <= 1'b0; synced <= 1'b0;
                ring_abort <= 1'b1; pl_clear <= 1'b1;
            end else if (in_frame) begin
                if (do_type) begin
                    type_done <= 1'b1;
                    is_data <= fm[3] == 8'h01;
                    is_ctrl <= fm[3] == 8'h02;
                    data_ok <= fm[3] == 8'h01 && data_on && !data_veto;
                end
                if (do_len) begin
                    len_done <= 1'b1;
                    flen <= 13'd28 + body_length[12:0];
                    pay_last <= 13'd27 + (body_length[12:0] - 13'd4);
                    pay_none <= is_data && body_length == 16'd4;
                end
                if (do_hcrc) hcrc_done <= 1'b1;
                if (!data_on) begin data_ok <= 1'b0; data_veto <= 1'b1; end
            end else if (w_valid) begin
                // Bytes outside a frame.
                if (synced && !relaxed) framing_error <= 1'b1;
            end

            // ---- Bytes of the frame ----
            if (live) begin
                if (v0 && o0 < MEM_BYTES) fm[o0] <= b0;
                if (v1_in && o1 < MEM_BYTES) fm[o1] <= b1;
                if (t0) tl[ti0[1:0]] <= b0;
                if (t1) tl[ti1[1:0]] <= b1;
                hcrc <= hcrc_b;
                fcrc <= fcrc_b;
                off <= base + (v1 ? 13'd2 : 13'd1);
                if (e0 || e1) begin
                    in_frame <= 1'b0; synced <= 1'b1;
                    check_data <= is_data; check_ctrl <= is_ctrl;
                    check_data_ok <= data_ok && data_on;
                end
                if (e0 && v1 && !relaxed) framing_error <= 1'b1;   // Byte past the end.
            end

            // ---- DATA verdict ----
            if (check_data) begin
                if (!check_data_ok || !data_on) begin
                    ring_abort <= 1'b1; pl_clear <= 1'b1;   // DATA disabled: dropped silently.
                end else if (sess_snap == 64'd0 || data_frame_bad) begin
                    if (!relaxed) data_frame_error <= 1'b1;
                    ring_abort <= 1'b1; pl_clear <= 1'b1;
                end else if (frame_session != sess_snap) begin
                    ring_abort <= 1'b1; pl_clear <= 1'b1;   // Stale frame.
                end else if (frame_sequence != expected_frame_sequence_override || seq_unusable) begin
                    if (!relaxed) data_frame_error <= 1'b1;
                    ring_abort <= 1'b1; pl_clear <= 1'b1;
                end else if (!ring_commit_ready) begin
                    if (!relaxed) data_frame_error <= 1'b1;
                    ring_abort <= 1'b1; pl_clear <= 1'b1;
                end else begin
                    ring_commit <= 1'b1;
                    ring_desc <= {fm[24], fm[25], fm[26], fm[27],
                                  (body_length == 16'd4) ? 13'd1 : (body_length[12:0] - 13'd4)};
                    data_lane_id <= fm[5];
                    data_frame_pulse <= 1'b1;
                end
            end

            // ---- CONTROL verdict ----
            if (check_ctrl) begin
                if (ctrl_frame_bad) begin
                    if (!relaxed) ctrl_frame_error <= 1'b1;
                end else if (frame_session != expected_session_id &&
                             !(frame_session > expected_session_id && fm[24] == 8'h01)) begin
                    // Stale: older epoch, or a non-HELLO of an unadopted epoch.
                end else if (frame_session == expected_session_id &&
                             (frame_sequence != expected_frame_sequence_override || seq_unusable) &&
                             !((fm[24] == 8'h01 || relaxed) && !seq_unusable)) begin
                    if (ctrl_synced && !relaxed) ctrl_frame_error <= 1'b1;
                end else if (!ctrl_hold_free) begin
                    if (!relaxed) ctrl_frame_error <= 1'b1;   // Holding register still full.
                end else begin
                    ctrl_valid <= 1'b1;
                    for (i = 0; i < 26; i = i + 1)
                        ctrl_body[207 - i*8 -: 8] <= (i < fm[21]) ? fm[24 + i] : 8'h00;
                    ctrl_body_length <= fm[21][5:0];
                    received_frame_sequence <= frame_sequence;
                    received_lane_id <= fm[5];
                    received_session_id <= frame_session;
                    if ((fm[24] == 8'h01 && frame_session > expected_session_id) ||
                        ((fm[24] == 8'h01 || relaxed) && frame_session == expected_session_id &&
                         frame_sequence != expected_frame_sequence_override))
                        new_session_hello_pulse <= 1'b1;
                    ctrl_frame_pulse <= 1'b1;
                    ctrl_synced <= 1'b1;
                end
            end

            if (relaxed) begin
                framing_error <= 1'b0; ctrl_frame_error <= 1'b0;
            end
        end

        // DATA-side reset and error clearing.
        if (data_rst) begin
            data_frame_error <= 1'b0;
            ring_commit <= 1'b0;
            data_frame_pulse <= 1'b0;
        end else if (!rst && relaxed) begin
            data_frame_error <= 1'b0;
        end
    end

    `ifndef SYNTHESIS
    // synthesis translate_off
    always @(posedge clk) begin
        if (!rst && w_valid && !(w_keep == 2'b01 || w_keep == 2'b11))
            $error("bonded_lane_rx_parser: w_keep must be 01 or 11");
    end
    // synthesis translate_on
    `endif
endmodule
