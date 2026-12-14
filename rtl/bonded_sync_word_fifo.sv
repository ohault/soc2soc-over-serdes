// SPDX-License-Identifier: BSD-2-Clause
// Single-clock word FIFO, WIDTH bits by DEPTH entries (width-generic version
// of bonded_sync_byte_fifo). First-word-fall-through: the storage array has a
// registered read, so a deep FIFO maps to block RAM, and feeds an output
// register that holds one more word than DEPTH. Sustains one word per cycle.
module bonded_sync_word_fifo #(
    parameter integer WIDTH=8,
    parameter integer DEPTH=64,
    parameter integer PTR_WIDTH=(DEPTH<=2)?1:$clog2(DEPTH)
) (
    input wire clk,
    input wire rst,
    input wire in_valid,
    output wire in_ready,
    input wire [WIDTH-1:0] in_data,
    output wire out_valid,
    input wire out_ready,
    output wire [WIDTH-1:0] out_data,
    output wire full,
    output wire empty,
    // Words held, output register included (0..DEPTH+1).
    output wire [PTR_WIDTH+1:0] level
);
    reg [WIDTH-1:0] mem[0:DEPTH-1];
    reg [PTR_WIDTH:0] wr_ptr,rd_ptr;     // One extra bit tells full from empty.
    reg [WIDTH-1:0] out_reg;
    reg out_reg_valid;
    wire mem_empty = (wr_ptr==rd_ptr);
    wire mem_full = (wr_ptr[PTR_WIDTH-1:0]==rd_ptr[PTR_WIDTH-1:0]) && (wr_ptr[PTR_WIDTH]!=rd_ptr[PTR_WIDTH]);
    wire push=in_valid && in_ready;
    wire pop=out_valid && out_ready;
    // Refill the output register from the array when it is empty or popped.
    wire load=!mem_empty && (!out_reg_valid || pop);
    wire [PTR_WIDTH:0] mem_level = wr_ptr-rd_ptr;
    assign full=mem_full;
    assign empty=!out_reg_valid;
    assign level={1'b0,mem_level}+out_reg_valid;
    assign in_ready=!rst && !mem_full;
    assign out_valid=!rst && out_reg_valid;
    assign out_data=out_reg;
    initial begin
        if(DEPTH<2 || (DEPTH & (DEPTH-1))!=0)
            $error("word FIFO DEPTH must be a power of two >= 2");
        if(WIDTH<1)
            $error("word FIFO WIDTH must be positive");
    end
    always @(posedge clk) begin
        if(push) mem[wr_ptr[PTR_WIDTH-1:0]]<=in_data;
        if(load) out_reg<=mem[rd_ptr[PTR_WIDTH-1:0]];
    end
    always @(posedge clk) begin
        if(rst) begin wr_ptr<=0;rd_ptr<=0;out_reg_valid<=1'b0; end
        else begin
            if(push) wr_ptr<=wr_ptr+1'b1;
            if(load) begin rd_ptr<=rd_ptr+1'b1;out_reg_valid<=1'b1; end
            else if(pop) out_reg_valid<=1'b0;
        end
    end
endmodule
