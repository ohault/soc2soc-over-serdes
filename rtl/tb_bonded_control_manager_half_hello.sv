// SPDX-License-Identifier: BSD-2-Clause
// Handshake recovery when the higher peer re-adopts an epoch from a single
// lane's copy of the lower peer's HELLO while the lower peer is already
// established (seen on hardware after a one-sided reset):
//   1. HELLO and READY are exchanged; the lower peer (scripted here)
//      establishes on the higher peer's READYs.
//   2. The higher peer's lanes flap. It faults and forgets the epoch.
//   3. Of the lower peer's last HELLO, still in flight, only the lane-0 copy
//      arrives (the lane-1 receiver was not up yet). The higher peer re-adopts
//      the epoch with only lane 0's HELLO seen.
//   4. The established lower peer never sends HELLO again: it answers each
//      HELLO retry with READY on both lanes, and each PING with a PONG.
// The higher peer must establish. Before the fix, it ignored the READY of the
// lane whose HELLO it had not seen and never established, while the lower peer
// stayed established (its PINGs were answered) with no data flowing.
module tb_bonded_control_manager_half_hello;
 reg clk=0; always #5 clk=~clk;
 reg rst=1;
 reg [1:0] lane_up=2'b11;
 reg rx_valid=0,rx_lane=0;
 reg [207:0] rx_body=0;
 reg [5:0] rx_len=0;
 reg [63:0] rx_session=64'd1;
 wire rx_ready,tx_valid,session_established,fault,peer_confirmed;
 wire [207:0] tx_body;
 wire [5:0] tx_len;
 wire [63:0] remote_bytes,active_session_id;
 wire [31:0] remote_packets;
 bonded_control_manager #(.LOCAL_PEER_ID(64'd2),.EXPECTED_PEER_ID(64'd1),
  .PROFILE_ID(16'd1),.MAX_PAYLOAD(16'd64),.INITIAL_SESSION_ID(64'd1),.RESTART_BACKOFF_CYCLES(32'd64),
  .PING_INTERVAL_CYCLES(32'd2000),.PONG_TIMEOUT_CYCLES(32'd6000),
  .HELLO_RETRY_CYCLES(32'd200)) dut(
  .clk(clk),.rst(rst),.lane_up(lane_up),
  .ctrl_rx_valid(rx_valid),.ctrl_rx_ready(rx_ready),.ctrl_rx_body(rx_body),
  .ctrl_rx_body_length(rx_len),.ctrl_rx_lane(rx_lane),.ctrl_rx_session_id(rx_session),
  .ctrl_tx_valid(tx_valid),.ctrl_tx_ready(1'b1),.ctrl_tx_body(tx_body),.ctrl_tx_body_length(tx_len),
  .local_byte_limit(64'd100),.local_packet_limit(32'd2),
  .remote_byte_limit(remote_bytes),.remote_packet_limit(remote_packets),
  .session_established(session_established),.fault(fault),
  .active_session_id(active_session_id),.peer_confirmed(peer_confirmed));

 reg [207:0] hello,ready,pong;
 // What the DUT sent, latched for the scripted peer.
 reg got_hello=0,got_ready=0,got_ping=0;
 reg [31:0] ping_nonce=0;
 always @(posedge clk) if(tx_valid) begin
  if(tx_body[207:200]==8'h01) got_hello<=1;
  if(tx_body[207:200]==8'h02) got_ready<=1;
  if(tx_body[207:200]==8'h04) begin got_ping<=1;ping_nonce<=tx_body[199:168];end
 end

 task send_rx(input [207:0] b,input [5:0] len,input bit lane);
 begin
  @(negedge clk);rx_body=b;rx_len=len;rx_lane=lane;rx_valid=1;
  @(posedge clk);@(negedge clk);rx_valid=0;
 end endtask
 task send_both(input [207:0] b,input [5:0] len);
 begin send_rx(b,len,0);send_rx(b,len,1); end endtask

 integer n,pongs=0,readies=0;
 initial begin
  hello=0;hello[207:200]=8'h01;hello[199:136]=64'd1;hello[135:128]=2;
  hello[127:112]=1;hello[111:96]=64;hello[95:32]=200;hello[31:0]=4;
  ready=0;ready[207:200]=8'h02;ready[199:136]=64'd1;ready[135:128]=2;ready[127:112]=1;
  repeat(3) @(posedge clk);@(negedge clk);rst=0;

  // 1. Handshake: the DUT's HELLO and READY are sent; the lower peer's
  //    HELLO arrives on both lanes. The lower peer establishes on the DUT's
  //    READYs, but its READYs to the DUT are lost.
  n=0;while(!got_hello && n<1000) begin @(posedge clk);n=n+1;end
  if(!got_hello) $fatal(1,"timeout waiting for HELLO");
  send_both(hello,26);
  n=0;while(!got_ready && n<1000) begin @(posedge clk);n=n+1;end
  if(!got_ready) $fatal(1,"timeout waiting for READY");

  // 2. The DUT's lanes flap.
  @(negedge clk);lane_up=2'b00;
  repeat(20) @(posedge clk);
  @(negedge clk);lane_up=2'b11;
  repeat(5) @(posedge clk);
  if(!fault || session_established) $fatal(1,"lane flap did not fault the DUT");

  // 3. Only lane 0's copy of the lower peer's in-flight HELLO arrives.
  send_rx(hello,26,0);
  repeat(2) @(posedge clk);
  if(fault || active_session_id!=64'd1) $fatal(1,"DUT did not re-adopt epoch 1");
  got_hello=0;got_ping=0;

  // 4. The lower peer is established: it never resends HELLO, answers each
  //    HELLO with READY on both lanes and each PING with a PONG.
  n=0;
  while(!session_established && n<20000) begin
   @(posedge clk);n=n+1;
   if(got_hello) begin got_hello=0;send_both(ready,12);readies=readies+1;end
   if(got_ping) begin
    got_ping=0;pong=0;pong[207:200]=8'h05;pong[199:168]=ping_nonce;
    send_both(pong,5);pongs=pongs+1;
   end
  end
  if(!session_established || fault)
   $fatal(1,"higher peer stuck: not established after %0d READY pairs (fault=%0b)",readies,fault);
  if(remote_bytes!=200 || remote_packets!=4) $fatal(1,"remote limits not learned");
  $display("PASS: higher peer establishes from a single-lane HELLO copy after %0d READY pair(s)",readies);
  $finish;
 end
 initial begin #2000000;$fatal(1,"timeout");end
endmodule
