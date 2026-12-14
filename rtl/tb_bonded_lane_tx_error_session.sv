// SPDX-License-Identifier: BSD-2-Clause
// PHY TX errors and session boundaries in bonded_lane_phy_word_bridge.
//
// A TX packer error raised while the session is down (for example a byte of a
// CONTROL frame that the lane encoder started between its own reset and the
// packer flush, which come from different synchronizers) must not survive
// into the next session: the bridge would raise tx_error as soon as that
// session became active, the node would take the lane down, the session would
// drop, and the next one would fail the same way. On the Acorn bench this
// looped about 70 000 times per second on the lower-ID board until its SoC was
// reset. Checks:
//   1. an error raised while the session is down leaves tx_error low in the
//      next session, and CONTROL bytes still go through meanwhile;
//   2. an error raised during a session sets tx_error, which holds until the
//      session drops, then clears;
//   3. the next session after case 2 starts with tx_error low.
`timescale 1ns/1ps
module tb_bonded_lane_tx_error_session;
    reg tx_clk=0, rx_clk=0;
    always #4 tx_clk=~tx_clk;
    always #4.1 rx_clk=~rx_clk;
    reg tx_rst_n=0, rx_rst_n=0, session_active=0;
    reg tx_byte_valid=0, tx_byte_sop=0, tx_byte_eop=0;
    reg [7:0] tx_byte_data=0;
    wire tx_byte_ready, tx_phy_valid, tx_error;
    wire [15:0] tx_phy_data;
    wire [1:0] tx_phy_ctrl;
    wire rx_phy_ready, rx_byte_valid, rx_overflow, rx_symbol_error, rx_gearbox_error;
    wire [7:0] rx_byte_data;

    bonded_lane_phy_word_bridge #(.SYMBOLS_PER_WORD(2),.DATA_BYTES_PER_WORD(1),.RX_FIFO_DEPTH(16)) dut (
        .session_active(session_active),
        .tx_clk(tx_clk),.tx_rst_n(tx_rst_n),
        .tx_byte_valid(tx_byte_valid),.tx_byte_ready(tx_byte_ready),.tx_byte_data(tx_byte_data),
        .tx_byte_sop(tx_byte_sop),.tx_byte_eop(tx_byte_eop),
        .tx_phy_valid(tx_phy_valid),.tx_phy_ready(1'b1),.tx_phy_data(tx_phy_data),.tx_phy_ctrl(tx_phy_ctrl),
        .tx_error(tx_error),
        .rx_clk(rx_clk),.rx_rst_n(rx_rst_n),
        .rx_phy_valid(1'b1),.rx_phy_ready(rx_phy_ready),.rx_phy_data(16'h1cbc),.rx_phy_ctrl(2'b11),
        .rx_byte_valid(rx_byte_valid),.rx_byte_ready(1'b1),.rx_byte_data(rx_byte_data),
        .rx_overflow(rx_overflow),.rx_symbol_error(rx_symbol_error),.rx_gearbox_error(rx_gearbox_error)
    );

    integer errors=0, data_words=0;
    always @(posedge tx_clk) if(tx_phy_valid && tx_phy_ctrl!=2'b11) data_words=data_words+1;

    task send_byte(input [7:0] d, input s, input e);
        begin
            @(negedge tx_clk); tx_byte_valid=1; tx_byte_data=d; tx_byte_sop=s; tx_byte_eop=e;
            @(posedge tx_clk); while(!tx_byte_ready) @(posedge tx_clk);
            @(negedge tx_clk); tx_byte_valid=0; tx_byte_sop=0; tx_byte_eop=0;
        end
    endtask
    task send_frame(input integer n);
        integer k;
        begin for(k=0;k<n;k=k+1) send_byte(8'h40+k, k==0, k==n-1); end
    endtask
    task wait_tx(input integer n);
        integer k; begin for(k=0;k<n;k=k+1) @(posedge tx_clk); end
    endtask
    task check(input cond, input [8*72-1:0] what);
        begin if(!cond) begin $display("FAIL: %0s", what); errors=errors+1; end end
    endtask

    integer w0;
    initial begin
        #50 tx_rst_n=1; rx_rst_n=1;
        wait_tx(10);

        // 1. Session down: a continuation byte with no frame open (packer
        //    error), then a complete CONTROL-like frame that must still go out.
        w0=data_words;
        send_byte(8'h99, 1'b0, 1'b0);
        wait_tx(4);
        // The packer rejects a byte that cannot start a frame (that is its
        // packet error); it must not reach the wire.
        check(data_words==w0, "the stray byte was not rejected by the packer (bench precondition)");
        w0=data_words;
        send_frame(6);
        wait_tx(8);
        check(data_words-w0==6, "a frame sent while the session is down did not go out whole");
        session_active=1;
        wait_tx(20);
        check(!tx_error, "an error raised while the session was down set tx_error in the next session");

        // 2. Error during the session: tx_error sets and holds until the drop.
        send_byte(8'h77, 1'b0, 1'b0);
        wait_tx(6);
        check(tx_error, "an error during the session did not set tx_error");
        wait_tx(20);
        check(tx_error, "tx_error did not hold during the session");
        session_active=0;
        wait_tx(8);
        check(!tx_error, "tx_error did not clear after the session dropped");

        // 3. The next session starts clean, and a frame still goes through.
        w0=data_words;
        send_frame(4);
        wait_tx(4);
        session_active=1;
        wait_tx(20);
        check(!tx_error, "tx_error set at the start of the session after a dropped one");
        check(data_words-w0==4, "a frame sent after the drop did not go out whole");

        if(errors==0) $display("PASS: tb_bonded_lane_tx_error_session");
        else $fatal(1, "tb_bonded_lane_tx_error_session: %0d failure(s)", errors);
        $finish;
    end
    initial begin #200000; $fatal(1, "timeout"); end
endmodule
