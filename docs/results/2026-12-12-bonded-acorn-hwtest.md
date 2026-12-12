### Bonded two-lane transport: first hardware session on two Acorn boards

- Date: 2026-12-12
- Boards: A (host USB port 1-2, `litex_server` port 1234), B (USB port 1-5, port 1235), loaded in SRAM
- Cabling: two DAC cables, A.SFP0 <-> B.SFP1 and A.SFP1 <-> B.SFP0 (crossed)
- Line rate 2.5 Gb/s, fabric-generated 125 MHz QPLL reference, `sys` (bonding) clock 100 MHz
- Toolchain for the final images: Vivado 2023.2, LiteX 9c1139259, LiteICLink 9ebb1cd
- Final images: `scripts/acorn_bonded_debug.py --build --peer-id=1 --expected-peer-id=2 --session-id=1`
  (B: `--peer-id=2 --expected-peer-id=1`) with the defaults `--rx-fifo-depth=64 --tester-gap=112`,
  i.e. `acorn_bonded.py` plus the read-only debug CSRs of that script

| Image | Timing (WNS / WHS) | LUT | FF | BRAM tiles |
|-------|--------------------|-----|----|------------|
| A | +0.130 / +0.063 ns | 15 127 (11.3%) | 12 768 (4.7%) | 21.5 |
| B | +0.376 / +0.059 ns | 14 832 (11.1%) | 12 741 (4.7%) | 21.5 |

#### Result

| Step | Result | Notes |
|------|--------|-------|
| Lanes (4 GTP channels) | PASS | TX/RX ready, comma-aligned, qualified; no decoder or PHY errors |
| Session | PASS | HELLO/READY completes on both boards after load and after a simultaneous reset of both SoCs |
| Traffic, 30 s | PASS | ~24 M packets each way, 0 tester errors |
| Traffic soak, 300 s | PASS | ~235 M 64-byte packets each way (~51 MB/s per direction), 0 tester, frame, PHY, credit or packet errors, no session drop through ~300 PING/PONG exchanges |

The test packets are 64-byte frames with a checked byte pattern (`soc2soc/bonded_tester.py`),
throttled to one packet per 128 bonding cycles (`--tester-gap=112`).

#### Bring-up history and root causes

1. **2026-11-12, `e2a44ab`**: all GTP channels ready and PRBS7 error-free in all four directions,
   but every lane stayed down: the decoder-error latch armed before comma alignment and was never
   cleared. Fixed in `6f782b0` (lane qualification after 4096 clean RX words).
2. **`6f782b0`**: lanes up on both boards, session never established (a single HELLO lost while
   the peer's lane was still qualifying). `49dd698` resends HELLO/READY until the session is up.
3. **`49dd698` (2026-12-12)**: lanes up, no fault, still no session. Debug counters showed every
   frame crossing the cables intact in both directions, B accepting A's frames, and A rejecting all
   of B's frames as RX frame errors. Causes, reproduced in simulation with a GTP-like channel
   (`rtl/tb_bonded_gtp_channel_pair.sv`), fixed in `rtl/bonded_control_frame_rx.sv`:
   - the CONTROL receiver required a strict per-lane frame sequence from 0, and only a HELLO with
     sequence 0 could re-anchor it. When a receiver qualified after the peer's first frame, every
     resent HELLO (with the next sequence number) was rejected forever. A HELLO of the current
     session is now accepted whatever its sequence and re-anchors the lane;
   - a READY received before its HELLO set a sticky frame error, which dropped the lane as soon as
     the session became active. Until a lane has accepted its first frame, an out-of-sequence
     frame is now dropped silently, like a stale-epoch frame; the peer resends.
4. **With that fix, back-to-back 64-byte packets**: session up and traffic flowing, then a PHY RX
   FIFO overflow on B. The GTP RX cannot be stalled, and the byte-wide bonded RX path does not
   drain 400 MB/s (simulation: overflow at 100, 200 and 400 MB/s per direction, stable at 50 MB/s).
   The tester now has an idle gap after each packet (`--tester-gap`).
5. **Throttled traffic**: deterministic session drop 1 s after establishment, at the first
   keepalive. CONTROL messages are sent on both lanes, so every PING and PONG is received twice;
   the second PONG found no PING pending and faulted the session. Fixed in
   `rtl/bonded_control_manager.sv` (a PING whose nonce was already received and a PONG for the PING
   just answered are ignored). In the same window, a lane handling a CONTROL frame briefly stops
   accepting bytes, which overflowed the 16-word PHY RX FIFO; the Acorn default is now 64 words.

#### Limitations and follow-up

- Throughput: the bonded RX path is byte-wide at the bonding clock. Sustained traffic must stay
  below what the receiver drains (between 50 and 100 MB/s per direction in simulation); the
  protocol does not limit the sender, and the PHY RX cannot apply backpressure. Widening the RX
  datapath, or a TX rate limit derived from the receiver's drain rate, is needed for full rate.
- The 64-word PHY RX FIFO is sized from measurement, not from a worst-case analysis of the
  stalls of the per-lane RX path.
- One-sided resets: 17 consecutive recoveries, then one reset left a loop in which A faulted on RX
  frame errors shortly after every new session (sessions up ~1% of the time on A, 40% on B, no
  packets checked). An RX restart of A did not clear it; a SoC reset of A did. The state is in A's
  bonding-clock logic and was not reproduced in simulation (120 randomized one-sided resets pass);
  locating it needs the individual error sources exported for debug, or a logic-analyzer capture.
- Bitstreams loaded with `openFPGALoader` directly (no SoC regeneration), using the CSR maps
  written at build time.

#### One-sided reset recovery (same day, later images)

Resetting one board alone (`ctrl_reset`: SoC, GTPs and bonded node) left the other in
`control_fault`. Two causes, reproduced with `rtl/tb_bonded_gtp_one_side_reset.sv` and fixed:

- The higher peer accepts only a HELLO with a strictly newer session ID (to reject delayed frames of
  old epochs), but a lower peer that reboots restarts from its initial session ID. On a lane loss,
  which resets the RX lanes, the higher peer now forgets its epoch, so any HELLO from the expected
  peer is newer (`rtl/bonded_control_manager.sv`).
- While a peer reboots, its GTPs send decodable but unframed words: the other peer's lanes stay
  qualified, no physical RX reset occurs, and its sticky PHY RX faults latched then dropped the
  next session as soon as it became active. PHY fault flags now latch only while the session is
  active and clear once it has dropped (`rtl/bonded_lane_phy_word_bridge.sv`). `acorn_bonded.py`
  keeps the PHY error bits of `bond_status` sticky until a SoC reset for diagnosis.

Hardware, images built with these fixes (A: WNS +0.144 ns, B: WNS +0.646 ns), alternate resets of A
and B during traffic: 9 of 10 recovered, each in ~0.3 s, with ~0.8 M packets/s each way again
within the following 1.5 s (which spans a keepalive). The 10th (a reset of B) failed in the GTP
layer, see the limitation above.

#### GTP init watchdog and handshake confirmation (same day, later images)

- **GTP init watchdog** (`soc2soc/bonded_acorn.py`): a GTP channel can come out of initialization
  with `tx_ready` set and its TX user clock stopped, or with `rx_ready` set and its receiver locked
  at the wrong rate (seen in 1 of 10 resets above; restarting RX init on all four channels
  recovered it). Per lane, the wrapper now restarts TX init if the TX user clock does not toggle
  for 100 us, and RX init if the lane has not qualified 10 ms after `rx_ready`. Restart counts are
  in `bond_gtp_restarts`. On hardware it restarted a stopped SFP0 TX clock on B after a reset,
  and that session came back in the usual 0.32 s.
- **Lost READY** (`rtl/tb_bonded_gtp_lost_ready.sv`): after a reset, B missed A's READY on one
  lane while A completed the handshake and sent DATA. B, not established, dropped it (and A lost
  that credit), and rejected A's later frames as out of sequence: A sends no HELLO once established,
  so B never re-anchored. Fixed by:
  - relaxed lane receivers while the local session is not active: any intact frame of the current
    session re-anchors the lane's sequence, and no frame error is latched
    (`rtl/bonded_control_frame_rx.sv`, `rtl/bonded_wire_rx_lane.sv`, `rtl/bonded_two_lane_rx.sv`);
  - peer confirmation: once established, each side sends a CREDIT, repeated every
    `HELLO_RETRY_CYCLES` until it receives a CREDIT or PING from the peer. A side's RX datapath
    opens when it is established, but application DATA waits for the peer's confirmation
    (`rtl/bonded_control_manager.sv`, `rtl/bonded_two_lane_node.sv`).
- Hardware with these images (A: WNS +0.195 ns, B: WNS +0.176 ns), alternate one-sided resets
  during traffic: 17 consecutive recoveries (previous images: 12), then the loop described in the
  limitations above.
