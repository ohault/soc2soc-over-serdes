// SPDX-License-Identifier: BSD-2-Clause
// Credit manager regression.
//
// Sender side: the admission is registered. A monitor compares it in every
// cycle with the direct comparison against the present limits and counters
// (bonded_credit_manager.sv keeps the same comparison as an assertion):
// - a reservation that fires must pass the direct comparison;
// - no reservation is admitted in the cycle after one, nor in the first
//   cycle after reset;
// - once limits and counters have been stable for a cycle, the admission
//   equals the direct comparison, so no credit is lost.
//
// +seed=<n> changes the random phase.
// +limit_drop_without_reset is a negative control: it lowers the limit under
// a pending reservation without resetting, which the contract forbids. The
// monitor is silenced and the run must die on the assertion of the module.
module tb_bonded_credit_manager;
 reg clk=0; always #10 clk=~clk;
 reg rst=1;
 reg tv=0; reg [15:0] tb=0; wire tr;
 reg [63:0] remote_b=0; reg [31:0] remote_p=0;
 wire [63:0] sent_b; wire [31:0] sent_p;
 reg av=0; reg [15:0] ab=0; wire ar;
 reg cv=0; reg [15:0] cb=0;
 wire [63:0] acc_b,used_b,grant_b;
 wire [31:0] acc_p,used_p,grant_p;
 wire err;
 bonded_credit_manager #(.INITIAL_RX_BYTES(100),.INITIAL_RX_PACKETS(2)) dut(
 .clk(clk),.rst(rst),.tx_reserve_valid(tv),.tx_reserve_bytes(tb),.tx_reserve_ready(tr),
 .remote_byte_limit(remote_b),.remote_packet_limit(remote_p),
 .tx_reserved_bytes(sent_b),.tx_reserved_packets(sent_p),
 .rx_accept_valid(av),.rx_accept_bytes(ab),.rx_accept_ready(ar),
 .rx_consume_valid(cv),.rx_consume_bytes(cb),
 .rx_accepted_bytes(acc_b),.rx_accepted_packets(acc_p),
 .rx_consumed_bytes(used_b),.rx_consumed_packets(used_p),
 .local_byte_limit(grant_b),.local_packet_limit(grant_p),.credit_error(err));

 // Stimulus changes 1 time unit after a clock edge; the monitor samples at
 // the edge, like the design.
 task tick; begin @(posedge clk); #1; end endtask

 // ---- Sender-side monitor -------------------------------------------
 wire [64:0] ref_b = {1'b0,sent_b} + tb;
 wire [32:0] ref_p = {1'b0,sent_p} + 33'd1;
 wire direct_ok = !ref_b[64] && !ref_p[32] &&
     (ref_b[63:0] <= remote_b) && (ref_p[31:0] <= remote_p) &&
     (sent_p < 32'hffff_ffff);
 reg monitor_on=1;
 reg prev_rst=1, prev_fire=0;
 reg [63:0] prev_remote_b=0, prev_sent_b=0, model_b=0;
 reg [31:0] prev_remote_p=0, prev_sent_p=0, model_p=0;
 integer fires=0, blank_requests=0, refused=0, settled_cycles=0, wide_room_fires=0;
 wire settled = !prev_rst && prev_remote_b==remote_b && prev_remote_p==remote_p &&
     prev_sent_b==sent_b && prev_sent_p==sent_p;
 always @(posedge clk) begin
   if(monitor_on && !rst) begin
     if(sent_b!==model_b || sent_p!==model_p)
       $fatal(1,"reserved counters %0d/%0d differ from the admitted total %0d/%0d",
              sent_b,sent_p,model_b,model_p);
     if(tv && tr && !direct_ok)
       $fatal(1,"reservation of %0d bytes admitted beyond the limits (reserved %0d/%0d, limits %0d/%0d)",
              tb,sent_b,sent_p,remote_b,remote_p);
     if(prev_rst && tr) $fatal(1,"admission open in the first cycle after reset");
     if(prev_fire && tr) $fatal(1,"admission open in the cycle after a reservation");
     if(settled && tr!==direct_ok)
       $fatal(1,"settled admission %b differs from the direct comparison %b (bytes %0d, reserved %0d/%0d, limits %0d/%0d)",
              tr,direct_ok,tb,sent_b,sent_p,remote_b,remote_p);
     if(settled) settled_cycles=settled_cycles+1;
     if(prev_fire && tv) blank_requests=blank_requests+1;
     if(tv && !tr && !direct_ok) refused=refused+1;
   end
   if(rst) begin model_b<=0; model_p<=0; end
   else if(tv && tr) begin
     model_b<=model_b+tb; model_p<=model_p+1; fires=fires+1;
     if(remote_b>=sent_b && remote_b-sent_b>64'd65535) wide_room_fires=wide_room_fires+1;
   end
   prev_rst<=rst; prev_fire<=!rst && tv && tr;
   prev_remote_b<=remote_b; prev_remote_p<=remote_p;
   prev_sent_b<=sent_b; prev_sent_p<=sent_p;
 end

 // The admission is combinational from the reservation size.
 task expect_tr(input [15:0] bytes, input expected, input [8*72-1:0] what);
   begin
     tb=bytes; #1;
     if(tr!==expected) begin
       $display("FAIL: %0s (bytes %0d, ready %b, reserved %0d/%0d, limits %0d/%0d)",
                what,bytes,tr,sent_b,sent_p,remote_b,remote_p);
       $fatal(1);
     end
   end
 endtask
 task expect_reserved(input [63:0] bytes, input [31:0] packets, input [8*72-1:0] what);
   begin
     if(sent_b!==bytes || sent_p!==packets) begin
       $display("FAIL: %0s (reserved %0d/%0d, expected %0d/%0d)",what,sent_b,sent_p,bytes,packets);
       $fatal(1);
     end
   end
 endtask
 // Counter ends cannot be reached by counting: deposit them.
 task deposit_reserved(input [63:0] bytes, input [31:0] packets);
   begin
     dut.tx_reserved_bytes=bytes; dut.tx_reserved_packets=packets;
     model_b=bytes; model_p=packets;
   end
 endtask

 integer seed, n, r, start_fires;
 reg [63:0] room;
 initial begin
   if(!$value$plusargs("seed=%d",seed)) seed=32'h5eed0001;

   // ---- Sender: first reservation, exact fit, both limits -------------
   tick; rst=0; remote_b=10; remote_p=1; tv=1;
   expect_tr(10,0,"admission open before the limits were registered");
   tick;
   expect_tr(11,0,"one byte above the byte limit admitted");
   expect_tr(10,1,"exact-fit first reservation denied");
   tick;                                   // Reserved 10 bytes, 1 packet.
   expect_reserved(10,1,"first reservation not counted");
   expect_tr(0,0,"cycle after a reservation not blanked");
   tick;
   expect_tr(1,0,"byte credit overrun admitted");
   expect_tr(0,0,"packet credit overrun admitted");

   // ---- A raised limit is used one cycle later, never earlier ---------
   remote_b=30; remote_p=4;
   expect_tr(1,0,"raised limit used before it was registered");
   tick;
   expect_tr(21,0,"one byte above the raised limit admitted");
   expect_tr(20,1,"exact fit under the raised limit denied");
   tick; tv=0;                             // Reserved 30 bytes, 2 packets.
   expect_reserved(30,2,"second reservation not counted");

   // ---- Reservations requested on consecutive cycles ------------------
   // 10 bytes are left. Two requests of 6 bytes follow each other: the
   // registered headroom still shows 10 in the cycle after the first one.
   remote_b=40; tick; tv=1;
   expect_tr(6,1,"first of two consecutive reservations denied");
   tick;                                   // Reserved 36 bytes, 3 packets.
   expect_tr(6,0,"second consecutive reservation admitted on stale headroom");
   expect_tr(1,0,"cycle after a reservation not blanked");
   tick;
   expect_tr(6,0,"second consecutive reservation overran the byte limit");
   expect_tr(5,0,"one byte above the remaining credit admitted");
   expect_tr(4,1,"exact fit of the remaining credit denied");
   tick; tv=0;                             // Reserved 40 bytes, 4 packets.
   expect_reserved(40,4,"consecutive reservations miscounted");
   // Same with one packet credit left and plenty of bytes.
   remote_b=1000; remote_p=5; tick; tick; tv=1;
   expect_tr(1,1,"last packet credit denied");
   tick;                                   // Reserved 41 bytes, 5 packets.
   expect_tr(1,0,"last packet credit taken twice (blank cycle)");
   tick;
   expect_tr(1,0,"last packet credit taken twice");
   tv=0;
   // A sender that always asks gets one reservation every second cycle.
   remote_b=10000; remote_p=100; tick; tick;
   start_fires=fires; tv=1; tb=7;
   repeat(16) tick;
   tv=0;
   if(fires-start_fires!=8) $fatal(1,"%0d reservations in 16 cycles, expected 8",fires-start_fires);
   expect_reserved(41+8*7,5+8,"back-to-back reservations miscounted");

   // ---- A limit raised in the cycle of a reservation ------------------
   // Reserved 97 bytes. The limit is 107, then 112 from the cycle in which
   // 10 bytes are reserved: the registers next load 112 - 97 = 15, although
   // 5 bytes are left.
   remote_b=107; tick; tick; tv=1;
   expect_tr(10,1,"exact-fit reservation denied");
   remote_b=112;
   expect_tr(10,1,"limit raise disturbed the pending reservation");
   tick;                                   // Reserved 107 bytes, 14 packets.
   expect_tr(6,0,"stale headroom used after a limit raise in the reservation cycle");
   tick;
   expect_tr(6,0,"limit raised in the reservation cycle counted twice");
   expect_tr(5,1,"credit of a limit raised in the reservation cycle lost");
   tick;                                   // Reserved 112 bytes, 15 packets.
   // A limit raised in the blank cycle is usable right after it.
   remote_b=120;
   expect_tr(1,0,"cycle after a reservation not blanked");
   tick;
   expect_tr(9,0,"one byte above the limit raised in the blank cycle admitted");
   expect_tr(8,1,"limit raised in the blank cycle not usable in the next cycle");
   tick; tv=0;                             // Reserved 120 bytes, 16 packets.
   expect_reserved(120,16,"reservations around limit raises miscounted");

   // ---- Limit below the reserved count ---------------------------------
   // Inside a session this cannot happen (limits only rise); the admission
   // must still stay closed for every size instead of wrapping around.
   tick; remote_b=119; tick;
   expect_tr(0,0,"zero bytes admitted with the limit below reserved");
   expect_tr(1,0,"one byte admitted with the limit below reserved");
   expect_tr(16'hffff,0,"headroom wrapped with the limit below reserved");
   remote_b=0; tick;
   expect_tr(0,0,"zero bytes admitted with a zero limit below reserved");
   expect_tr(1,0,"one byte admitted with a zero limit below reserved");
   expect_tr(16'hffff,0,"headroom wrapped with a zero limit below reserved");
   remote_b=120; tick;
   expect_tr(1,0,"one byte admitted with the limit equal to reserved");
   remote_b=125; tick;
   expect_tr(6,0,"one byte above the restored limit admitted");
   expect_tr(5,1,"exact fit under the restored limit denied");
   tv=1; tick; tv=0;                       // Reserved 125 bytes, 17 packets.
   remote_b=1000; remote_p=16; tick; tick;
   expect_tr(1,0,"admitted with the packet limit below reserved");
   remote_p=17; tick;
   expect_tr(1,0,"admitted with the packet limit equal to reserved");
   remote_p=18; tick;
   expect_tr(1,1,"denied with one packet credit");

   // ---- Headroom saturation: any 16-bit size fits from 65535 bytes up --
   remote_b=125+65534; tick;
   expect_tr(16'hffff,0,"65535 bytes admitted with 65534 left");
   expect_tr(16'hfffe,1,"65534 bytes denied with 65534 left");
   remote_b=125+65535; tick;
   expect_tr(16'hffff,1,"65535 bytes denied with 65535 left");
   remote_b=125+65536; tick;
   expect_tr(16'hffff,1,"65535 bytes denied with 65536 left");
   remote_b=125+64'h2_0000; tick;          // Low 17 bits of the room: 0.
   expect_tr(1,1,"one byte denied with 2^17 left");
   expect_tr(16'hffff,1,"65535 bytes denied with 2^17 left");
   remote_b=125+64'h1_0000_0003; tick;
   expect_tr(4,1,"four bytes denied with 2^32 + 3 left");
   expect_tr(16'hffff,1,"65535 bytes denied with 2^32 + 3 left");
   remote_b=125+64'h8000_0000_0000_0000; tick;
   expect_tr(16'hffff,1,"65535 bytes denied with 2^63 left");
   remote_b=64'hffff_ffff_ffff_ffff; tick;
   expect_tr(16'hffff,1,"65535 bytes denied with an unlimited byte limit");

   // ---- Counter ends ---------------------------------------------------
   remote_p=32'hffff_ffff;
   deposit_reserved(64'hffff_ffff_ffff_fff0,32'hffff_fffd);
   tick; tick;
   expect_tr(16,0,"byte counter wrap admitted");
   expect_tr(15,1,"exact fit at the end of the byte counter denied");
   tv=1; tick;                             // Bytes at the maximum.
   expect_reserved(64'hffff_ffff_ffff_ffff,32'hffff_fffe,"counter end miscounted");
   tick;
   expect_tr(1,0,"byte counter wrap admitted at the maximum");
   expect_tr(0,1,"last packet number denied");
   tick;                                   // Packets at the maximum.
   expect_reserved(64'hffff_ffff_ffff_ffff,32'hffff_ffff,"packet counter end miscounted");
   tick;
   expect_tr(0,0,"packet counter wrap admitted");
   tv=0;

   // ---- Epoch change through reset --------------------------------------
   // The control manager lowers the limits on the edge that drops the
   // session, and the session gate resets this module in that same cycle.
   // The headroom registered for the old session must not admit anything
   // against the new limits.
   rst=1; remote_b=5000; remote_p=50; tick; rst=0; tick; tv=1;
   expect_tr(3000,1,"reservation in the old session denied");
   tick; tv=0;                             // Reserved 3000 bytes, 1 packet.
   tick;                                   // Registered headroom: 2000.
   rst=1; remote_b=8; remote_p=1; tv=1; tb=100;
   tick;
   expect_reserved(0,0,"counters not cleared by the epoch reset");
   rst=0;
   expect_tr(100,0,"headroom of the previous session survived the reset");
   expect_tr(8,0,"admission open in the first cycle of the new session");
   tb=100; tick;
   expect_tr(100,0,"old headroom used against the new limits");
   expect_tr(9,0,"one byte above the new limit admitted");
   expect_tr(8,1,"exact fit under the new limit denied");
   tick;                                   // Reserved 8 bytes, 1 packet.
   expect_reserved(8,1,"first reservation of the new session not counted");
   tick;
   expect_tr(1,0,"new session exceeded its byte limit");
   expect_tr(0,0,"new session exceeded its packet limit");
   tv=0;
   // A locally initiated session starts with zero limits until HELLO.
   remote_b=4000; remote_p=40; tick; tick; tv=1;
   expect_tr(4000,0,"reservation above the remaining credit admitted");
   expect_tr(3992,1,"exact fit denied");
   tb=100; #1;                             // Leave a request pending.
   rst=1; remote_b=0; remote_p=0;
   tick; rst=0; tick; tick;
   expect_reserved(0,0,"reservation admitted with zero limits");
   expect_tr(100,0,"reservation admitted with zero limits");
   expect_tr(0,0,"zero bytes admitted with a zero packet limit");
   remote_b=64; remote_p=2; tb=64; tick;   // HELLO limits arrive.
   expect_tr(65,0,"one byte above the HELLO limit admitted");
   expect_tr(64,1,"HELLO limit not usable");
   tick; tv=0;                             // Reserved 64 bytes, 1 packet.
   expect_reserved(64,1,"first reservation after HELLO not counted");

   if($test$plusargs("limit_drop_without_reset")) begin
     // Negative control: 936 bytes of registered headroom, then the limit
     // falls to the reserved count in the cycle of a 100-byte request.
     monitor_on=0;
     remote_b=1000; remote_p=10; tick; tick;
     remote_b=64; tv=1; tb=100;
     tick; tv=0; tick;
     $display("FAIL: a limit lowered without reset went unnoticed (reserved %0d/%0d)",sent_b,sent_p);
     $fatal(1);
   end

   // ---- Random: rising limits, epoch changes through reset --------------
   rst=1; remote_b=0; remote_p=0; tv=0; tick;
   start_fires=fires;
   for(n=0;n<60000;n=n+1) begin
     r=$random(seed);
     if(r[9:0]==0) begin
       rst=1;
       remote_b={32'd0,$random(seed)} & 64'h3ff;
       remote_p=$random(seed) & 3;
     end else begin
       rst=0;
       if(r[12:10]==0) remote_b=remote_b+($random(seed) & 1023);
       // Now and then more room than a reservation can take at once.
       if(r[27:20]==0) remote_b=remote_b+($random(seed) & 20'hfffff);
       if(r[15:13]==0) remote_p=remote_p+($random(seed) & 3);
     end
     tv=r[16] | r[17];
     room=(remote_b<sent_b) ? 64'd0 : remote_b-sent_b;
     if(room>64'd65535) room=64'd65535;
     case(r[19:18])
       2'd0: tb=room[15:0];                        // Exact fit.
       2'd1: tb=(room<64'd65535) ? room[15:0]+16'd1 : 16'hffff;
       2'd2: tb=$random(seed) & 255;
       default: tb=$random(seed);
     endcase
     tick;
   end
   tv=0; rst=0;
   if(fires-start_fires<5000 || blank_requests<2000 || refused<5000 ||
      settled_cycles<20000 || wide_room_fires<100)
     $fatal(1,"random phase too weak: %0d reservations (%0d with more than 65535 bytes of room), %0d requests in blank cycles, %0d refusals, %0d settled cycles",
            fires-start_fires,wide_room_fires,blank_requests,refused,settled_cycles);

   // ---- Receiver ---------------------------------------------------------
   rst=1; tick; rst=0;
   av=1;ab=60; #1;if(!ar)$fatal(1,"first RX packet denied");tick;
   ab=40; #1;if(!ar)$fatal(1,"second RX packet denied at exact limit");tick;
   av=0; if(grant_b!=100 || grant_p!=2)$fatal(1,"initial grant mismatch");
   cv=1;cb=60;tick;cv=0;
   if(grant_b!=160 || grant_p!=3)$fatal(1,"credit return not cumulative");
   av=1;ab=60;#1;if(!ar)$fatal(1,"returned byte/packet credit unavailable");tick;
   av=0;cv=1;cb=101;tick;cv=0;
   if(!err)$fatal(1,"over-consumption was not flagged");
   // A newly admitted short packet may be consumed immediately on the
   // following cycle while the admission pulse is still being accounted.
   rst=1; tick; rst=0; av=1;ab=1;cv=1;cb=1;tick;
   av=0;cv=0;
   if(err || acc_b!=1 || used_b!=1 || acc_p!=1 || used_p!=1)
       $fatal(1,"simultaneous admission/consumption accounting failed");
   $display("PASS: registered TX admission (%0d reservations, %0d requests in blank cycles, %0d refusals, %0d settled cycles compared), RX cumulative credits, exact limits, returns, overrun and simultaneous events",
            fires,blank_requests,refused,settled_cycles);
   $finish;
 end
endmodule
