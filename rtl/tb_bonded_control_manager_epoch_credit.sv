// SPDX-License-Identifier: BSD-2-Clause
// The higher peer's control manager across an epoch it adopts while it is
// established (the lower peer dropped its session without cutting a frame,
// so the higher peer sees no error and is still in the old session).
//
// The receive limits come from the RX credit manager, which the node resets
// synchronously while the session is not active: the new epoch's grant
// reaches local_*_limit only on the edge after the adoption. No frame queued
// in the adoption cycle or the next one may leave under the new session ID:
// it would carry the previous session's cumulative limits (the peer, which
// cleared its remote limits at its restart, would take them as the new
// grant and overrun the receiver) or a heartbeat of the previous session (a
// PONG the lower peer never asked for is a fault there).
//
// The credit manager is modelled here: limits are registers reset to the
// initial grant while !session_established, otherwise the initial grant plus
// what the bench says the application has consumed. CREDIT updates are
// immediate. Cases, each from a fresh reset:
//   1  nothing pending at the adoption: the new epoch's HELLO must carry the
//      initial grant;
//   2  a CREDIT becomes due in the adoption cycle;
//   3  a PING of the old session is received in the cycle before the
//      adoption, so its PONG would be queued in the adoption cycle.
// Pass: every frame sent in the new session carries the initial grant, no
// PING or PONG is sent before the new session is established, and the new
// session establishes.
module tb_bonded_control_manager_epoch_credit;
    localparam [63:0] GRANT_BYTES = 64'd32768;
    localparam [31:0] GRANT_PACKETS = 32'd8;
    localparam [63:0] NEW_SESSION = 64'd2;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1;
    reg [1:0] lane_up = 2'b00;
    reg rx_valid = 0, rx_lane = 0;
    reg [207:0] rx_body = 0;
    reg [5:0] rx_len = 0;
    reg [63:0] rx_session = 64'd1;
    reg tx_ready = 1;
    wire rx_ready, tx_valid, session_established, fault, session_changed, session_initiated, peer_confirmed;
    wire [207:0] tx_body;
    wire [5:0] tx_len;
    wire [63:0] remote_bytes, active_session_id;
    wire [31:0] remote_packets;

    // Credit manager model.
    reg [63:0] local_bytes;
    reg [31:0] local_packets;
    reg [31:0] consumed = 0;
    always @(posedge clk)
        if (rst || !session_established) begin
            local_bytes <= GRANT_BYTES;
            local_packets <= GRANT_PACKETS;
        end else begin
            local_bytes <= GRANT_BYTES + 64'd64 * consumed;
            local_packets <= GRANT_PACKETS + consumed;
        end

    bonded_control_manager #(.LOCAL_PEER_ID(64'd2), .EXPECTED_PEER_ID(64'd1),
        .PROFILE_ID(16'd1), .MAX_PAYLOAD(16'd4096), .INITIAL_SESSION_ID(64'd1),
        .RESTART_BACKOFF_CYCLES(32'd64), .PING_INTERVAL_CYCLES(32'd100000),
        .PONG_TIMEOUT_CYCLES(32'd200000), .HELLO_RETRY_CYCLES(32'd1000),
        .CREDIT_UPDATE_PACKETS(32'd1), .CREDIT_UPDATE_BYTES(64'd1),
        .CREDIT_UPDATE_DELAY_CYCLES(32'd0)) dut (
        .clk(clk), .rst(rst), .lane_up(lane_up),
        .ctrl_rx_valid(rx_valid), .ctrl_rx_ready(rx_ready), .ctrl_rx_body(rx_body),
        .ctrl_rx_body_length(rx_len), .ctrl_rx_lane(rx_lane), .ctrl_rx_session_id(rx_session),
        .ctrl_tx_valid(tx_valid), .ctrl_tx_ready(tx_ready), .ctrl_tx_body(tx_body),
        .ctrl_tx_body_length(tx_len),
        .local_byte_limit(local_bytes), .local_packet_limit(local_packets),
        .remote_byte_limit(remote_bytes), .remote_packet_limit(remote_packets),
        .session_established(session_established), .fault(fault),
        .active_session_id(active_session_id), .session_changed(session_changed),
        .session_initiated(session_initiated), .peer_confirmed(peer_confirmed));

    // Messages of the lower peer (ID 1).
    function [207:0] body_of(input [7:0] opcode, input [31:0] nonce);
        begin
            body_of = 0;
            body_of[207:200] = opcode;
            case (opcode)
                8'h01: begin
                    body_of[199:136] = 64'd1; body_of[135:128] = 8'd2; body_of[127:112] = 16'd1;
                    body_of[111:96] = 16'd4096; body_of[95:32] = GRANT_BYTES; body_of[31:0] = GRANT_PACKETS;
                end
                8'h02: begin
                    body_of[199:136] = 64'd1; body_of[135:128] = 8'd2; body_of[127:112] = 16'd1;
                end
                8'h03: begin body_of[199:136] = GRANT_BYTES; body_of[135:104] = GRANT_PACKETS; end
                default: body_of[199:168] = nonce;
            endcase
        end
    endfunction
    function [5:0] length_of(input [7:0] opcode);
        length_of = (opcode == 8'h01) ? 6'd26 : (opcode == 8'h02) ? 6'd12 :
                    (opcode == 8'h03) ? 6'd13 : 6'd5;
    endfunction
    // One message in the next cycle (inputs change at the falling edge).
    task send(input [7:0] opcode, input [63:0] session, input lane, input [31:0] nonce);
        begin
            @(negedge clk);
            rx_body = body_of(opcode, nonce); rx_len = length_of(opcode);
            rx_session = session; rx_lane = lane; rx_valid = 1;
            @(negedge clk);
            rx_valid = 0;
        end
    endtask

    // Every frame handed over in the new session.
    integer errors = 0, new_frames = 0;
    always @(posedge clk) if (!rst && tx_valid && tx_ready && active_session_id == NEW_SESSION) begin
        new_frames = new_frames + 1;
        case (tx_body[207:200])
            8'h01: if (tx_body[95:32] != GRANT_BYTES || tx_body[31:0] != GRANT_PACKETS) begin
                errors = errors + 1;
                $display("ERROR: HELLO of the new session advertises %0d bytes, %0d packets (grant %0d, %0d)",
                         tx_body[95:32], tx_body[31:0], GRANT_BYTES, GRANT_PACKETS);
            end
            8'h03: if (tx_body[199:136] != GRANT_BYTES || tx_body[135:104] != GRANT_PACKETS) begin
                errors = errors + 1;
                $display("ERROR: CREDIT of the new session advertises %0d bytes, %0d packets (grant %0d, %0d)",
                         tx_body[199:136], tx_body[135:104], GRANT_BYTES, GRANT_PACKETS);
            end
            8'h04, 8'h05: if (!session_established) begin
                errors = errors + 1;
                $display("ERROR: opcode %02x of the previous session sent in the new one", tx_body[207:200]);
            end
            default: begin end
        endcase
    end

    integer n, path;
    task run_path(input integer which);
        begin
            rst = 1; lane_up = 2'b00; consumed = 0; tx_ready = 1;
            repeat (3) @(negedge clk);
            rst = 0; lane_up = 2'b11;
            // Session 1: HELLO and READY on both lanes, then a CREDIT that
            // confirms the peer.
            repeat (5) @(negedge clk);
            send(8'h01, 64'd1, 0, 0); send(8'h01, 64'd1, 1, 0);
            repeat (5) @(negedge clk);
            send(8'h02, 64'd1, 0, 0); send(8'h02, 64'd1, 1, 0);
            repeat (5) @(negedge clk);
            if (!session_established) $fatal(1, "FAIL: case %0d: session 1 not established", which);
            send(8'h03, 64'd1, 0, 0);
            // The application consumes 300 packets (not in case 3, which
            // is about the heartbeat alone); the CREDIT goes out.
            consumed = (which == 3) ? 0 : 300;
            n = 0;
            repeat (2) @(negedge clk);
            while ((dut.tx_pending || dut.credit_changed) && n < 100) begin @(negedge clk); n = n + 1; end
            if (dut.tx_pending || dut.credit_changed || local_packets != GRANT_PACKETS + consumed)
                $fatal(1, "FAIL: case %0d: CREDIT of session 1 not sent", which);
            if (which == 2) begin
                // A CREDIT due in exactly the cycle the new HELLO arrives:
                // the limit register changes at the edge before it.
                consumed = 301;
                @(negedge clk);
                if (dut.tx_pending || !dut.credit_due) $fatal(1, "FAIL: case 2: setup");
                rx_body = body_of(8'h01, 0); rx_len = 6'd26; rx_session = NEW_SESSION; rx_lane = 0; rx_valid = 1;
                @(negedge clk);
                rx_valid = 0;
            end else if (which == 3) begin
                // A PING of session 1 just before the new HELLO.
                @(negedge clk);
                rx_body = body_of(8'h04, 32'd77); rx_len = 6'd5; rx_session = 64'd1; rx_lane = 0; rx_valid = 1;
                @(negedge clk);
                rx_body = body_of(8'h01, 0); rx_len = 6'd26; rx_session = NEW_SESSION; rx_lane = 0;
                @(negedge clk);
                rx_valid = 0;
            end else begin
                send(8'h01, NEW_SESSION, 0, 0);
            end
            if (active_session_id != NEW_SESSION || session_established)
                $fatal(1, "FAIL: case %0d: the new epoch was not adopted", which);
            // Nothing is consumed yet in the new session.
            consumed = 0;
            // The rest of the new handshake; the peer confirms with a CREDIT.
            repeat (5) @(negedge clk);
            send(8'h01, NEW_SESSION, 1, 0);
            repeat (5) @(negedge clk);
            send(8'h02, NEW_SESSION, 0, 0); send(8'h02, NEW_SESSION, 1, 0);
            repeat (5) @(negedge clk);
            send(8'h03, NEW_SESSION, 0, 0);
            repeat (20) @(negedge clk);
            if (!session_established || fault)
                $fatal(1, "FAIL: case %0d: the new session did not establish (fault %b)", which, fault);
            if (new_frames < 2) $fatal(1, "FAIL: case %0d: only %0d frames sent in the new session", which, new_frames);
            $display("case %0d done: %0d frames sent in the new session, %0d errors so far", which, new_frames, errors);
            new_frames = 0;
        end
    endtask

    initial begin
        for (path = 1; path <= 3; path = path + 1) run_path(path);
        if (errors != 0) $fatal(1, "FAIL: %0d frames of the new session carried the previous session's limits or heartbeat", errors);
        $display("PASS: control frames of an adopted epoch carry only the new session's grant");
        $finish;
    end
endmodule
