// SPDX-License-Identifier: BSD-2-Clause
// Serializes the 32-bit packet beats of bonded_packet_rx_merge into the
// 8-bit application stream: one byte per cycle, low byte first, with no idle
// cycle between two words when the next word is waiting (the word register
// is reloaded in the cycle its last byte is taken).
//
// in_keep must be 0001, 0011, 0111 or 1111. The packet sequence and byte
// count travel with each word, so they stay valid on the last byte of a
// packet after the source has moved on to the next one.
module bonded_word_to_byte_out (
    input wire clk, input wire rst,

    input wire in_valid, output wire in_ready,
    input wire [31:0] in_data,
    input wire [3:0] in_keep,
    input wire in_sop, input wire in_eop,
    input wire [31:0] in_packet_sequence,
    input wire [12:0] in_packet_bytes,

    output wire out_valid, input wire out_ready,
    output wire [7:0] out_data,
    output wire out_sop, output wire out_eop,
    output wire [31:0] out_packet_sequence,
    output wire [12:0] out_packet_bytes
);
    reg holding;
    reg [31:0] held_data;
    reg [1:0] held_last;          // Index of the last valid byte of the word.
    reg held_sop, held_eop;
    reg [31:0] held_sequence;
    reg [12:0] held_bytes;
    reg [1:0] byte_index;

    wire [1:0] in_last = in_keep[3] ? 2'd3 : in_keep[2] ? 2'd2 :
                         in_keep[1] ? 2'd1 : 2'd0;
    wire last_byte = (byte_index == held_last);
    wire byte_pop = out_valid && out_ready;

    assign out_valid = !rst && holding;
    assign out_data = held_data[byte_index*8 +: 8];
    assign out_sop = out_valid && held_sop && (byte_index == 2'd0);
    assign out_eop = out_valid && held_eop && last_byte;
    assign out_packet_sequence = held_sequence;
    assign out_packet_bytes = held_bytes;
    assign in_ready = !rst && (!holding || (byte_pop && last_byte));

    always @(posedge clk) begin
        if (rst) begin
            holding <= 1'b0;
            held_data <= 32'd0;
            held_last <= 2'd0;
            held_sop <= 1'b0;
            held_eop <= 1'b0;
            held_sequence <= 32'd0;
            held_bytes <= 13'd0;
            byte_index <= 2'd0;
        end else begin
            if (byte_pop) begin
                if (last_byte) holding <= 1'b0;
                else byte_index <= byte_index + 1'b1;
            end
            if (in_valid && in_ready) begin
                holding <= 1'b1;
                held_data <= in_data;
                held_last <= in_last;
                held_sop <= in_sop;
                held_eop <= in_eop;
                held_sequence <= in_packet_sequence;
                held_bytes <= in_packet_bytes;
                byte_index <= 2'd0;
            end
        end
    end

    `ifndef SYNTHESIS
    // synthesis translate_off
    always @(posedge clk) begin
        if (!rst && in_valid && in_ready &&
            in_keep != 4'b0001 && in_keep != 4'b0011 &&
            in_keep != 4'b0111 && in_keep != 4'b1111)
            $error("bonded_word_to_byte_out: in_keep is not a low run of ones");
    end
    // synthesis translate_on
    `endif
endmodule
