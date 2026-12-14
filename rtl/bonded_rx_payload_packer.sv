// SPDX-License-Identifier: BSD-2-Clause
// Packs a payload byte stream into 32-bit words for a packet ring.
//
// Byte i of a packet goes to bits 8*(i mod 4) of word i/4. A word is written
// (wr_en for one cycle, with wr_data) when its fourth byte arrives or when
// in_last marks the last byte of the packet; the unused upper bytes of that
// last word are zero. Only whole words are written, there are no byte
// enables.
//
//   in_valid  one byte (in_keep = 2'b01, in_data[7:0]) or two bytes
//             (in_keep = 2'b11, in_data[7:0] first), at any fill level. Two
//             bytes on a word holding three complete it and start the next
//             one; if they are the last bytes of the packet, that second
//             word is written in the following cycle (wr_en is then high two
//             cycles in a row), so in_valid and in_empty must stay low in
//             that cycle (the frame CRC follows the payload on the wire).
//   in_last   with in_valid: these are the last bytes of the packet.
//   in_empty  writes one zero word (the marker of an empty packet). Not
//             together with in_valid.
//   clear     drops the bytes accumulated so far and wins over in_valid and
//             in_empty of the same cycle, so that nothing of an abandoned
//             packet is written afterwards. A word already on wr_en is not
//             recalled: the writer discards it with the ring's abort.
//
// wr_en and wr_data are registers: a byte accepted at one clock edge is on
// wr_data, at the earliest, in the cycle that follows.
module bonded_rx_payload_packer (
    input wire clk, input wire rst,
    input wire clear,
    input wire in_valid,
    input wire [15:0] in_data,
    input wire [1:0] in_keep,
    input wire in_last,
    input wire in_empty,
    output reg wr_en,
    output reg [31:0] wr_data
);
    reg [1:0] fill;
    reg [23:0] acc;
    reg pend;          // Second word of a two-byte last input, due next cycle.
    reg [7:0] pend_byte;

    wire two_bytes = in_keep[1];
    wire [15:0] in_bytes = {two_bytes ? in_data[15:8] : 8'h00, in_data[7:0]};
    wire [39:0] placed = {24'h000000, in_bytes} << {fill, 3'b000};
    wire [39:0] merged = {16'h0000, acc} | placed;
    wire [2:0] fill_next = {1'b0, fill} + (two_bytes ? 3'd2 : 3'd1);
    wire spill = (fill_next == 3'd5);   // The second byte starts a new word.
    wire word_done = in_last || fill_next[2];

    always @(posedge clk) begin
        if (rst || clear) begin
            wr_en <= 1'b0;
            fill <= 2'd0;
            acc <= 24'h000000;
            pend <= 1'b0;
        end else begin
            wr_en <= 1'b0;
            pend <= 1'b0;
            if (pend) begin
                wr_en <= 1'b1;
                wr_data <= {24'h000000, pend_byte};
            end else if (in_empty) begin
                wr_en <= 1'b1;
                wr_data <= 32'h00000000;
                fill <= 2'd0;
                acc <= 24'h000000;
            end else if (in_valid) begin
                if (word_done) begin
                    wr_en <= 1'b1;
                    wr_data <= merged[31:0];
                    if (spill && in_last) begin
                        pend <= 1'b1;
                        pend_byte <= merged[39:32];
                        fill <= 2'd0;
                        acc <= 24'h000000;
                    end else if (spill) begin
                        fill <= 2'd1;
                        acc <= {16'h0000, merged[39:32]};
                    end else begin
                        fill <= 2'd0;
                        acc <= 24'h000000;
                    end
                end else begin
                    fill <= fill_next[1:0];
                    acc <= merged[23:0];
                end
            end
        end
    end

    `ifndef SYNTHESIS
    // synthesis translate_off
    always @(posedge clk) begin
        if (!rst && !clear) begin
            if (in_valid && !in_keep[0])
                $error("bonded_rx_payload_packer: in_keep must be 01 or 11");
            if (pend && (in_valid || in_empty))
                $error("bonded_rx_payload_packer: input in the cycle of a spilled last word");
            if (in_valid && in_empty)
                $error("bonded_rx_payload_packer: in_empty together with in_valid");
        end
    end
    // synthesis translate_on
    `endif
endmodule
