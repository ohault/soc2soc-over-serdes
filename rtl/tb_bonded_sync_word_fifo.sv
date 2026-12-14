// SPDX-License-Identifier: BSD-2-Clause
`timescale 1ns/1ps
// bonded_sync_word_fifo against a queue model: fill to full (DEPTH words in
// the array plus one in the output register), drain to empty, one word per
// cycle with simultaneous push and pop, random push/pop traffic, and a reset
// while full that must leave the FIFO empty and usable.
module tb_bonded_sync_word_fifo;
    localparam integer W=86, D=16;
    reg clk=0; always #5 clk=~clk;
    reg rst=1, in_valid=0, out_ready=0; reg [W-1:0] in_data=0;
    wire in_ready, out_valid, full, empty; wire [W-1:0] out_data; wire [$clog2(D)+1:0] level;
    bonded_sync_word_fifo #(.WIDTH(W),.DEPTH(D)) dut (
        .clk(clk),.rst(rst),.in_valid(in_valid),.in_ready(in_ready),.in_data(in_data),
        .out_valid(out_valid),.out_ready(out_ready),.out_data(out_data),.full(full),.empty(empty),.level(level));

    reg [W-1:0] model[$]; integer pushed=0, popped=0, errors=0, i, cyc;
    reg [W-1:0] next_word=0, drop;
    function [W-1:0] word(input integer n); word = {n[21:0], ~n, n} ^ {W{n[0]}}; endfunction
    // Model update and output check at each clock edge.
    always @(posedge clk) if(!rst) begin
        if(out_valid && out_ready) begin
            if(model.size()==0 || out_data!==model[0]) begin
                errors=errors+1; $display("ERROR: popped %h (model holds %0d words)", out_data, model.size());
            end
            if(model.size()) drop=model.pop_front();
            popped=popped+1;
        end
        if(in_valid && in_ready) begin model.push_back(in_data); pushed=pushed+1; end
    end
    always @(negedge clk) if(!rst && level !== model.size()) begin
        errors=errors+1; $display("ERROR: level %0d, model %0d", level, model.size());
    end
    task push_word; begin in_data=word(next_word); next_word=next_word+1; end endtask

    initial begin
        repeat(3) @(negedge clk); rst=0;
        // Fill: DEPTH+1 words are accepted (array plus output register).
        in_valid=1; out_ready=0; push_word;
        for(cyc=0; cyc<3*D; cyc=cyc+1) begin @(posedge clk); #1; if(in_ready) push_word; end
        @(negedge clk);
        if(pushed!=D+1 || in_ready || !full || !out_valid) begin
            errors=errors+1; $display("ERROR: fill accepted %0d words (expected %0d), in_ready=%0d full=%0d", pushed, D+1, in_ready, full);
        end
        // Drain with simultaneous push and pop: one word per cycle each way.
        out_ready=1;
        for(cyc=0; cyc<4*D; cyc=cyc+1) begin @(posedge clk); #1; if(in_ready) push_word; end
        if(popped<4*D-2) begin errors=errors+1; $display("ERROR: only %0d pops in %0d cycles", popped, 4*D); end
        in_valid=0;
        repeat(2*D+4) @(negedge clk);
        if(model.size()!=0 || out_valid || !empty) begin errors=errors+1; $display("ERROR: not empty after drain"); end
        // Random traffic.
        for(cyc=0; cyc<20000; cyc=cyc+1) begin
            @(negedge clk);
            if(!in_valid || in_ready) begin in_valid=($random & 3)!=0; push_word; end
            out_ready=($random % 3)==0 || cyc>19000;
        end
        in_valid=0; out_ready=1; repeat(2*D+4) @(negedge clk);
        if(model.size()!=0) begin errors=errors+1; $display("ERROR: %0d words left after random traffic", model.size()); end
        // Reset while full.
        out_ready=0; in_valid=1;
        for(cyc=0; cyc<2*D+4; cyc=cyc+1) begin @(posedge clk); #1; if(in_ready) push_word; end
        @(negedge clk); in_valid=0;
        if(!full) begin errors=errors+1; $display("ERROR: not full before reset"); end
        rst=1; @(negedge clk); @(negedge clk);
        if(out_valid || in_ready) begin errors=errors+1; $display("ERROR: outputs active in reset"); end
        model.delete(); rst=0; @(negedge clk);
        if(out_valid || full || level!=0) begin errors=errors+1; $display("ERROR: not empty after reset"); end
        in_valid=1; push_word; out_ready=1;
        for(cyc=0; cyc<3*D; cyc=cyc+1) begin @(posedge clk); #1; if(in_ready) push_word; end
        in_valid=0; repeat(4) @(negedge clk);
        if(model.size()!=0) begin errors=errors+1; $display("ERROR: %0d words left after reset traffic", model.size()); end
        $display("pushed %0d, popped %0d, %0d errors", pushed, popped, errors);
        if(errors) $fatal(1, "FAIL: tb_bonded_sync_word_fifo");
        $display("PASS: tb_bonded_sync_word_fifo");
        $finish;
    end
endmodule
