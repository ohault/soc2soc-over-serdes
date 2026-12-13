// SPDX-License-Identifier: BSD-2-Clause
// Simple dual-clock RAM: one write port, one read port, unrelated clocks.
//
// rd_data is registered: it holds the word addressed by rd_addr one rd_clk
// cycle after rd_en, and keeps its value while rd_en is low. Neither the
// array nor rd_data has a reset, so that the memory maps to block RAM; the
// surrounding logic must not use rd_data before its first read.
//
// The module does not arbitrate between the ports: reading an address while
// it is being written on the other clock returns undefined data. The caller
// must only read words whose write completed earlier.
module bonded_dc_ram #(
    parameter integer DATA_WIDTH = 32,
    parameter integer DEPTH = 8192,
    parameter integer ADDR_WIDTH = (DEPTH <= 2) ? 1 : $clog2(DEPTH)
) (
    input  wire                  wr_clk,
    input  wire                  wr_en,
    input  wire [ADDR_WIDTH-1:0] wr_addr,
    input  wire [DATA_WIDTH-1:0] wr_data,

    input  wire                  rd_clk,
    input  wire                  rd_en,
    input  wire [ADDR_WIDTH-1:0] rd_addr,
    output reg  [DATA_WIDTH-1:0] rd_data
);
    reg [DATA_WIDTH-1:0] mem [0:DEPTH-1];

    initial begin
        if (DEPTH < 2 || DEPTH > (1 << ADDR_WIDTH))
            $error("DEPTH must be at least two and fit in ADDR_WIDTH");
    end

    always @(posedge wr_clk) begin
        if (wr_en)
            mem[wr_addr] <= wr_data;
    end

    always @(posedge rd_clk) begin
        if (rd_en)
            rd_data <= mem[rd_addr];
    end
endmodule
