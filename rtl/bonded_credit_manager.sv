// SPDX-License-Identifier: BSD-2-Clause
// Cumulative byte and packet credit accounting for one bonded session.
// All counters are session-scoped and must be reset before wraparound.
//
// Sender admission (tx_reserve_ready) is decided from registers, so that the
// 64-bit limit arithmetic is not on the path of the application's tx_ready.
// Contract for remote_byte_limit and remote_packet_limit: they may rise at
// any time and take effect one cycle later; they may fall only together with
// rst (a new session epoch). tx_reserve_ready is low in the cycle after a
// reservation and in the first cycle after rst.
module bonded_credit_manager #(
    parameter [63:0] INITIAL_RX_BYTES = 64'd16384,
    parameter [31:0] INITIAL_RX_PACKETS = 32'd64
) (
    input wire clk,
    input wire rst,

    // Sender: reserve one complete packet before assigning its sequence.
    input wire tx_reserve_valid,
    input wire [15:0] tx_reserve_bytes,
    output wire tx_reserve_ready,
    input wire [63:0] remote_byte_limit,
    input wire [31:0] remote_packet_limit,
    output reg [63:0] tx_reserved_bytes,
    output reg [31:0] tx_reserved_packets,

    // Receiver: count a verified DATA packet before admitting it to reorder.
    input wire rx_accept_valid,
    input wire [15:0] rx_accept_bytes,
    output wire rx_accept_ready,
    input wire rx_consume_valid,
    input wire [15:0] rx_consume_bytes,
    output reg [63:0] rx_accepted_bytes,
    output reg [31:0] rx_accepted_packets,
    output reg [63:0] rx_consumed_bytes,
    output reg [31:0] rx_consumed_packets,
    output wire [63:0] local_byte_limit,
    output wire [31:0] local_packet_limit,

    output reg credit_error
);
    wire [64:0] tx_bytes_sum = {1'b0,tx_reserved_bytes} + tx_reserve_bytes;
    wire [32:0] tx_packets_sum = {1'b0,tx_reserved_packets} + 33'd1;
    wire [64:0] rx_bytes_sum = {1'b0,rx_accepted_bytes} + rx_accept_bytes;
    wire [32:0] rx_packets_sum = {1'b0,rx_accepted_packets} + 33'd1;
    wire [64:0] consume_bytes_sum = {1'b0,rx_consumed_bytes} + rx_consume_bytes;
    wire [32:0] consume_packets_sum = {1'b0,rx_consumed_packets} + 33'd1;
    // A one-byte packet can become visible immediately after its admission
    // pulse. Permit its acceptance and application-consumption events to be
    // accounted on the same clock edge.
    // Evaluate the bound with and without the current acceptance in
    // parallel, then select, so the comparison does not wait for
    // rx_accept_ready (timing).
    wire rx_accept_fire = rx_accept_valid && rx_accept_ready;
    wire consume_within_accepted =
        (consume_bytes_sum <= {1'b0,rx_accepted_bytes}) &&
        (consume_packets_sum <= {1'b0,rx_accepted_packets});
    wire consume_within_accepted_with_current =
        (consume_bytes_sum <= rx_bytes_sum) &&
        (consume_packets_sum <= rx_packets_sum);
    wire consume_within_limit = rx_accept_fire ?
        consume_within_accepted_with_current : consume_within_accepted;

    // Sender admission from registered headroom. The registers describe the
    // limits and counters of the previous cycle, which can only under-state
    // the present credit:
    // - a limit that rose in between leaves more room than registered;
    // - the counters move only on a reservation, and the cycle after one is
    //   blanked (tx_blank) until the registers have seen the new counters;
    // - a limit that fell comes with rst, which closes the admission.
    // A reservation is at most 65535 bytes, so saturating the headroom at
    // 65536 loses nothing. tx_byte_ok refuses every size, including zero,
    // while the limit is below the reserved count.
    reg [16:0] tx_byte_headroom;
    reg tx_byte_ok;
    reg tx_packet_ok;
    reg tx_blank;
    wire tx_byte_limit_below = remote_byte_limit < tx_reserved_bytes;
    wire [63:0] tx_byte_room = remote_byte_limit - tx_reserved_bytes;
    assign tx_reserve_ready = !tx_blank && tx_packet_ok && tx_byte_ok &&
        ({1'b0,tx_reserve_bytes} <= tx_byte_headroom);
    assign rx_accept_ready = (rx_bytes_sum[64] == 1'b0) &&
        (rx_packets_sum[32] == 1'b0) &&
        (rx_bytes_sum[63:0] <= local_byte_limit) &&
        (rx_packets_sum[31:0] <= local_packet_limit) &&
        (rx_accepted_packets < 32'hffff_ffff);

    // Cumulative grants are independent and monotonic. Saturate at the
    // counter maximum; the protocol requires session restart before wrap.
    // The limits are registered and updated on the same edge as the consumed
    // counters, so they always equal the saturated sums of the current
    // counter values (no added latency).
    function [63:0] byte_limit_of(input [63:0] consumed);
        byte_limit_of = (INITIAL_RX_BYTES + consumed < INITIAL_RX_BYTES) ?
            64'hffff_ffff_ffff_ffff : INITIAL_RX_BYTES + consumed;
    endfunction
    function [31:0] packet_limit_of(input [31:0] consumed);
        packet_limit_of = (INITIAL_RX_PACKETS + consumed < INITIAL_RX_PACKETS) ?
            32'hffff_ffff : INITIAL_RX_PACKETS + consumed;
    endfunction
    reg [63:0] local_byte_limit_q;
    reg [31:0] local_packet_limit_q;
    assign local_byte_limit = local_byte_limit_q;
    assign local_packet_limit = local_packet_limit_q;

    always @(posedge clk) begin
        if (rst) begin
            tx_reserved_bytes <= 0;
            tx_reserved_packets <= 0;
            tx_byte_headroom <= 0;
            tx_byte_ok <= 1'b0;
            tx_packet_ok <= 1'b0;
            tx_blank <= 1'b0;
            rx_accepted_bytes <= 0;
            rx_accepted_packets <= 0;
            rx_consumed_bytes <= 0;
            rx_consumed_packets <= 0;
            local_byte_limit_q <= byte_limit_of(64'd0);
            local_packet_limit_q <= packet_limit_of(32'd0);
            credit_error <= 0;
        end else begin
            // READY/VALID backpressure is not a protocol violation. Account
            // only accepted handshakes; upstream must hold VALID and payload
            // stable until READY is observed.
            if (tx_reserve_valid && tx_reserve_ready) begin
                tx_reserved_bytes <= tx_bytes_sum[63:0];
                tx_reserved_packets <= tx_packets_sum[31:0];
            end
            tx_byte_headroom <= tx_byte_limit_below ? 17'd0 :
                (|tx_byte_room[63:16]) ? 17'h10000 : {1'b0,tx_byte_room[15:0]};
            tx_byte_ok <= !tx_byte_limit_below;
            tx_packet_ok <= (tx_reserved_packets < remote_packet_limit) &&
                (tx_reserved_packets != 32'hffff_ffff);
            tx_blank <= tx_reserve_valid && tx_reserve_ready;
            if (rx_accept_valid && rx_accept_ready) begin
                rx_accepted_bytes <= rx_bytes_sum[63:0];
                rx_accepted_packets <= rx_packets_sum[31:0];
            end else if (rx_accept_valid && !rx_accept_ready) begin
                // Unlike sender-side reservation backpressure, this event is
                // emitted after the reorder buffer has stored the packet. It
                // therefore indicates that the peer exceeded its grant.
                credit_error <= 1'b1;
            end
            if (rx_consume_valid) begin
                if ((consume_bytes_sum[64] == 1'b0) &&
                    (consume_packets_sum[32] == 1'b0) &&
                    consume_within_limit) begin
                    rx_consumed_bytes <= consume_bytes_sum[63:0];
                    rx_consumed_packets <= consume_packets_sum[31:0];
                    local_byte_limit_q <= byte_limit_of(consume_bytes_sum[63:0]);
                    local_packet_limit_q <= packet_limit_of(consume_packets_sum[31:0]);
                end else begin
                    credit_error <= 1'b1;
                end
            end
        end
    end

    `ifndef SYNTHESIS
    // synthesis translate_off
    // The direct comparison against the present limits and counters. The
    // registered admission may refuse what this accepts, never the opposite.
    wire tx_reserve_within_limits = (tx_bytes_sum[64] == 1'b0) &&
        (tx_packets_sum[32] == 1'b0) &&
        (tx_bytes_sum[63:0] <= remote_byte_limit) &&
        (tx_packets_sum[31:0] <= remote_packet_limit) &&
        (tx_reserved_packets < 32'hffff_ffff);
    always @(posedge clk) begin
        if (!rst && tx_reserve_valid && tx_reserve_ready && !tx_reserve_within_limits)
            $fatal(1, "%m: reservation of %0d bytes beyond the remote limits (reserved %0d bytes, %0d packets; limits %0d bytes, %0d packets)",
                tx_reserve_bytes, tx_reserved_bytes, tx_reserved_packets,
                remote_byte_limit, remote_packet_limit);
    end
    // synthesis translate_on
    `endif
endmodule
