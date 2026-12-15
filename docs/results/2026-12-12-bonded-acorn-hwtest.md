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

- Throughput: the receiver stores payload one byte per bonding cycle. Since 2026-12-13 the sender
  paces DATA below that rate (last section); going beyond ~90 MB/s per direction needs a wider RX
  datapath.
- The 64-word PHY RX FIFO is sized from measurement, not from a worst-case analysis of the
  stalls of the per-lane RX path.
- One-sided resets: fixed on 2026-12-13, see the last section (100/100 recoveries).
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

#### Reset loop: RX error sources and two fixes (2026-12-13)

`scripts/acorn_bonded_debug.py` now exports the individual RX frame error sources
(`main_dbg_rxerr_live`, `_seen` since a write to `main_dbg_rxerr_clear`, `_drop` for the last session
that dropped, and `main_dbg_session_drops`; bit names in `RXERR_SOURCES`). Two causes of a one-sided
reset that does not recover, both reproduced in simulation and fixed:

- **Duplicate remote lane ID latched from a half-synchronized mapping**
  (`rtl/bonded_two_lane_rx.sv`, `rtl/tb_bonded_lane_map_race.sv`). With the crossed cables, A's
  lane 0 learns the peer's TX lane ID 1 and lane 1 learns ID 0, and a lane RX reset restores VALID=0
  and the lane's own ID. VALID and the ID bits reach the bonding clock through independent
  synchronizers, so a reset or relearn sampled half-way looks like both lanes valid on one ID.
  `duplicate_remote_lane_id` then stayed set until a reset of the bonding domain: RX frame errors on
  both lanes after every new session. This matches the loop of the previous section (not cleared by an
  RX restart, cleared by a SoC reset); it was not caught again on hardware before the fix. The check
  now compares only mappings stable for several samples and clears when a lane relearns.
- **Higher peer stuck after re-adopting the epoch from one HELLO copy**
  (`rtl/bonded_control_manager.sv`, `rtl/tb_bonded_control_manager_half_hello.sv`). Caught on hardware
  with the instrumented images at the 17th reset: A established (PINGs answered, no fault), B not
  established, no RX error source. After A's reset, B's lanes flapped once A had completed the
  handshake; B forgot the epoch and re-adopted it from the single copy of A's in-flight HELLO that
  reached it. A, established, only answers HELLO retries with READY, and B ignored the READY of the
  lane whose HELLO it had not seen. A READY now also counts as that lane's HELLO once a HELLO of the
  epoch has been received.

Hardware with both fixes (debug images, A: WNS +0.215 ns, B: WNS +0.122 ns), alternate one-sided
resets of A and B during traffic: **100/100 recovered**, sessions back 0.25 s after the reset and
packets checked both ways within the following 1.5 s. The only RX error sources recorded are PHY
symbol errors on the surviving board while its peer resets. Simulation: 51 RTL regressions and 120
randomized one-sided resets pass.

#### DATA pacing: back-to-back traffic without overflow (2026-12-13)

The receiver stores payload through one byte-wide write port in the bonding clock, shared by both
lanes (`rtl/bonded_packet_rx.sv`): at most 100 MB/s per direction. The TX scheduler is
store-and-forward and sends each packet on one lane at that lane's rate (125 MB/s), and the GTP RX
cannot be stalled. RX credits bound the reorder slots (4 packets), not the rate. Simulation of two
Acorn-like nodes over GTP-like lanes, back-to-back packets, before the change:

| Packet | Result |
|--------|--------|
| 64 bytes | 60.8 MB/s per direction, no overflow (the 4-packet credit window limits the rate) |
| 256 bytes and larger | PHY RX FIFO overflow within microseconds |

`rtl/bonded_two_lane_tx.sv` now paces the scheduler's output with a token bucket
(`TX_RATE_NUM/TX_RATE_DEN` payload bytes per bonding cycle, 64-byte burst); the Acorn target uses 90 %
(`--tx-rate-percent`), and the tester now sends back to back (`--tester-gap=0`) with a configurable
packet size (`--tester-packet-bytes`). `rtl/tb_bonded_tx_pacing.sv` (CI) checks 256-byte packets at
full offered load: 89.9 MB/s per direction without error with pacing, session drop 1 us after
traffic starts without it. 4 KB packets were limited to ~72 MB/s by the scheduler's single packet
buffer (it stopped collecting while sending); `rtl/bonded_packet_tx.sv` now has two (`PACKET_SLOTS`),
and 4 KB packets reach the pacing rate (89.8 MB/s in simulation). Earlier figures of 41 to 55 MB/s for
4 KB packets were a measurement artefact: the window started before the first large packet had
reached the receiver's output.

Hardware (debug images, A: WNS +0.155 / +0.069 ns, B: WNS +0.289 / +0.430 ns for 64 / 256-byte
packets), back-to-back traffic, 300 s each:

| Packet | Per direction | Packets each way | Errors |
|--------|---------------|------------------|--------|
| 64 bytes | 61.1 MB/s (955 k pkt/s) | 286 M | none |
| 256 bytes | 90.0 MB/s (352 k pkt/s) | 105 M | none |
| 4096 bytes (two-slot scheduler, A: WNS +0.023 ns, B: +0.360 ns) | 90.0 MB/s (22.0 k pkt/s) | 6.6 M | none |

No tester, frame, PHY or credit error, no session drop and no RX error source in either run (previous
soak: 51 MB/s with 64-byte packets and an idle gap). `test_bonded_acorn.py monitor` now allows the
packets sent during the ~50 ms it takes to read both boards' counters; it previously required the
deltas to match within one packet, which fails at these rates. Load both boards before judging the
sticky flags: a board running against a peer that is still being reprogrammed records PHY errors,
and a tester error if the peer's image uses another packet size; a SoC reset of both clears them.

#### Small packets: CREDIT batching and 8 packets in flight (2026-12-13)

64-byte packets were held at ~61 MB/s per direction by the 4-packet receive window. Raising the window
to 8 in simulation overflowed the PHY RX FIFO from ~65 MB/s: the control manager advertised new limits
after every packet read out, and CONTROL frames go out on both lanes, so ~1.5 M CREDIT frames per second
took ~70 MB/s of each 125 MB/s lane. `rtl/bonded_control_manager.sv` now batches CREDIT updates
(`CREDIT_UPDATE_PACKETS/BYTES/DELAY_CYCLES`; the defaults keep one per change), and the Acorn target uses
8 receive slots with an update every 4 packets, 4 KB or 20 us (block RAM 21.5 -> 25.5 tiles). With the
previous settings, 4 to 32-byte packets were checked not to overflow (the window caps them at ~1.2 M
packets/s).

| Packet | Simulation, window 4 | Simulation, window 8 + batching | Hardware (300 s) |
|--------|----------------------|---------------------------------|------------------|
| 16 bytes | 18.6 MB/s | 34.7 MB/s | |
| 32 bytes | 34.7 MB/s | 59.8 MB/s | |
| 64 bytes | 61.0 MB/s | 85.7 MB/s | 79.7 MB/s (1.25 M pkt/s, 374 M packets each way, no error) |
| 4096 bytes | 89.8 MB/s | 89.4 MB/s | |

Hardware images: A WNS +0.181 ns, B WNS +0.197 ns. In simulation, batching every 2 packets still
overflows, so the margin on lane bandwidth for small packets is modest. With a slow receiving
application (one byte every 3 cycles) the sender settles at the reading rate (33.3 MB/s) without error.

#### Mixed packet sizes: deep RX elastic FIFO and a CONTROL CDC reset fix (2026-12-13)

The tester's mixed-size mode (`--tester-packet-bytes=0`: 4, 16, 32, 64, 128, 256, 1500 and 4096 bytes in
equal shares, sizes predicted by both peers from their packet counters) exposed two receiver faults in
simulation that uniform sizes hide:

- **PHY RX overflow behind a large frame.** A lane's DATA decoder (`rtl/bonded_wire_rx_lane.sv`)
  validates a whole frame before releasing its payload and accepts nothing while it outputs it (at
  most one byte per bonding cycle shared by both lanes: 41 us or more for 4 KB). Small packets the
  sender places on that lane meanwhile only had the 64-word PHY RX FIFO and the 64-byte elastic FIFO.
  What can arrive is bounded by the packets in flight (with 8 alternating over 2 lanes, at most 3
  follow a frame on its lane, ~12.4 KB with framing): the Acorn target now uses a 16 KB per-lane
  elastic FIFO, mapped to block RAM (`rtl/bonded_sync_byte_fifo.sv` now has a registered read).
- **Garbage CONTROL messages after a session flush.** The RX CONTROL CDC FIFOs were reset with a
  bonding-clock pulse on the read side and later lane-clock pulses on the write side (lane 1's read
  side also ignored flushes); a message written in between left the read side delivering entries
  never written, decoded as CONTROL messages, and the first one faulted the session. Both read sides
  now reset on either event and stay in reset for 16 bonding cycles (`rtl/bonded_two_lane_rx.sv`).

Hardware (A: WNS +0.051 ns, B: WNS +0.097 ns; block RAM 33.5 tiles), back-to-back mixed sizes,
300 s: **56.9 MB/s per direction** (74.7 k packets/s, 22.4 M packets each way), no error, no session
drop, no RX error source. Simulation: 53 MB/s. Mixed traffic is slower than uniform sizes because each
lane releases a frame only once it is complete and validated: a cut-through lane decoder (payload
released as it arrives, the packet discarded in the reorder store if its CRC fails) would remove both
the stall and the need for the deep FIFO.

#### RX commit ring (stage 1 of the throughput roadmap) and a PHY TX error loop (2026-12-14)

`RX_STORE_IMPL=1` replaces each lane decoder's frame buffer, the per-byte DATA CDC and the slot store by
a per-lane dual-clock packet ring written as frames arrive and committed only after every frame check
passes, and a bonding-clock merge on packet_sequence (`rtl/bonded_packet_ring.sv`,
`rtl/bonded_wire_rx_lane_store.sv`, `rtl/bonded_packet_rx_merge.sv` and their benches). The lane no
longer stalls while a frame is output. Out-of-context implementation of `bonded_two_lane_rx`: lane
clocks +1.22 ns, bonding clock +1.79 ns, 8 RAMB36 per ring. Full images (A / B): WNS +0.545 / +0.090 ns
(mixed tester), +0.546 / +0.516 ns (64-byte tester, with the TX fix below); block RAM 39.5 tiles.

Fixes found on the way, all applying to the default build:
- RX framer and demux latched frame errors while the session was down; on the lower-ID peer an epoch
  restart inside a frame then looped the session (simulation: 308 drops per node in 1 ms, no recovery).
- After an epoch change the higher-ID peer could send the previous session's cumulative limits under
  the new session ID, and the peer then overran the receive grant (simulation).
- **PHY TX error loop (hardware).** One-sided resets of B left A dropping its session about 70 000
  times per second, at resets 68 and 18 of two runs, until a SoC reset of A (a reset of B did not clear
  it). A's sticky PHY TX error bit was set (lane 1, then lane 0) and no RX error source. The TX packer
  error and the adapter's TX symbol error were sticky across session drops, so an error raised while
  the session was down dropped every later session; both are now cleared while the session is down
  (`rtl/bonded_byte_to_phy_word.sv`, `rtl/bonded_phy_8b10b_word_adapter.sv`,
  `rtl/tb_bonded_lane_tx_error_session.sv`). This is likely what left A stuck on 2026-12-12.

Hardware, back-to-back traffic, `RX_STORE_IMPL=1`:

| Run | Result |
|-----|--------|
| Mixed sizes, store errors reported only, 300 s | **71.5 MB/s per direction** (57 with the slot store), 28.2 M packets each way, no error |
| 64 bytes, store errors fatal, 300 s | **90.0 MB/s per direction** (80 with the slot store), 422 M packets each way, no error |
| One-sided resets, before the TX fix | loop at reset 68/100, and at 18/100 in a second run |
| One-sided resets, with the TX fix | **200/200 recovered**, then 120 s at 90.1 MB/s, no error |

The Acorn target now defaults to `--rx-store-impl=1 --rx-fatal-store-errors=1`.

#### No pacing in front of the packet-ring receiver (stage 2, 2026-12-14)

With the packet-ring receiver the Acorn target sends DATA unpaced (`--tx-rate-percent` defaults to 0),
with 32 packets in flight, a 16384-word ring per lane (byte grant 65408: 15 packets of 4 KB), a 64-entry
descriptor queue, CREDIT every 16 packets / 8 KB / 20 us, and PROFILE_ID 2, so that a peer whose receiver
still needs pacing refuses the session at HELLO (checked in simulation). The 8-bit application port, one
byte per 100 MHz cycle, is now the only limit. Images: WNS +0.26 to +0.75 ns, block RAM 55.5 tiles.

| Run (back-to-back traffic) | Per direction | Before (stage 1) | Errors |
|----------------------------|---------------|------------------|--------|
| 64 bytes, 300 s | **100.1 MB/s** (1.56 M pkt/s, 469 M packets each way) | 90.0 | none |
| 4096 bytes, 300 s | **100.1 MB/s** (24.4 k pkt/s, 7.3 M packets each way) | 90.0 | none |
| Mixed 4 B..4 KB, 300 s | **93.9 MB/s** (123 k pkt/s, 37 M packets each way) | 71.5 | none |
| One-sided resets (64-byte images) | **200/200 recovered** | 200/200 | none |

Simulation of the same configuration: 100.0 MB/s from 64 bytes to 4 KB, mixed 86.7; high-water marks
PHY RX FIFO 1 word, elastic FIFO 401 bytes, rings 8185 of 16384 words (after a 1 ms application stop).
The 4 KB run recorded one GTP TX init restart on A (`bond_gtp_restarts` 0x1) without a session drop,
most likely during the loading of the images.

#### 32-bit application RX port (stage 3, 2026-12-14)

`APP_RX_WIDTH=32` exposes the merge's 32-bit words (`rx_word_*`, byte keep full except on the last beat)
instead of serializing them to one byte per 100 MHz cycle; the credit returns at the last word. The Acorn
target uses it with the packet-ring store, and the tester checks 32-bit beats. Images: WNS +0.40 to
+0.63 ns.

| Run (back-to-back traffic, unpaced) | Per direction | Stage 2 | Errors |
|-------------------------------------|---------------|---------|--------|
| 64 bytes, 300 s | **120.7 MB/s** (1.89 M pkt/s, 566 M packets each way) | 100.1 | none |
| 256 bytes, 300 s | **178.9 MB/s** (699 k pkt/s, 210 M packets each way) | 100 (sim) | none |
| Mixed 4 B..4 KB, 300 s | 93.9 MB/s (123 k pkt/s, 37 M packets each way) | 93.9 | none |
| One-sided resets (64-byte images) | **200/200 recovered** | 200/200 | none |

Simulation: 121.0 / 179.2 MB/s at 64 / 256 bytes, 4 KB 102.4, mixed 91.9. Large and mixed packets are now
limited by the sender: `bonded_packet_tx` sends one packet at a time into 256-byte lane FIFOs, so the
two lanes do not overlap on large packets (stage 4 of the roadmap: per-lane packet FIFOs and a
least-loaded lane choice).


#### Per-lane TX packet FIFO and byte-deficit lane choice (stage 4, 2026-12-14)

Each lane gets a 1024-beat (4 KB) FIFO in its TX clock, in block RAM behind the unchanged 64-entry
asynchronous lane FIFO (`TX_LANE_FIFO_BEATS`, new `bonded_sync_word_fifo`), so the scheduler hands a whole
packet to one lane and moves on to the other while the first is still sending it. Each packet goes to the
lane with fewer bytes sent so far (`LANE_POLICY=1`; strict alternation stays available as 0). The peer's
packet-ring receiver accepts any lane order, so the profile is unchanged. Images: WNS +0.14 to +0.66 ns,
block RAM 60.5 tiles (55.5 before).

| Run (back-to-back traffic, unpaced) | Per direction | Stage 3 | Errors |
|-------------------------------------|---------------|---------|--------|
| 4096 bytes, 300 s | **197.3 MB/s** (48.2 k pkt/s, 14.4 M packets each way) | 100.1 (stage 2) | none |
| Mixed 4 B..4 KB, 300 s | **191.6 MB/s** (251 k pkt/s, 75 M packets each way) | 93.9 | none |
| 64 bytes, 300 s | 120.7 MB/s (1.89 M pkt/s, 566 M packets each way) | 120.7 | none |
| 256 bytes, 300 s | 178.8 MB/s (699 k pkt/s, 210 M packets each way) | 178.9 | none |
| One-sided resets (mixed images, 4 KB packets in the FIFOs) | **200/200 recovered** | 200/200 | none |

Simulation: 4 KB 190.3, mixed 179.0 (180.4 with strict alternation: the tester's size pattern balances
the lanes), 64 / 256 bytes 120.7 / 179.2 MB/s; alternating 4 KB and 4-byte packets 95.7 MB/s with strict
alternation and 164.4 with the byte-deficit choice; one-sided resets with 4 KB packets and the FIFOs. Large
packets are now limited by the byte-serial lane encoder, which spends one dead cycle per 32-bit beat
(stage 6 of the roadmap); small packets by the RX framer and demux (stage 5: a stall-free lane parser).


#### Stall-free word lane parser (stage 5, 2026-12-14)

Each receive lane stalled for about 29 cycles per frame: the byte framer searched for the magic and
replayed the header, the demultiplexer replayed the type, and the DATA decoder took a cycle for its
verdict, behind a 16 KB elastic FIFO per lane. One parser per lane now takes the PHY words directly
(`bonded_lane_rx_parser`, `RX_LANE_IMPL=1`), starts a frame on the K28.5 frame-start word, checks every
field as its bytes pass and decides in the cycle after the last byte, while the next frame arrives. The
elastic FIFOs, framers, demultiplexers and decoders are gone on that path. Images: WNS +0.17 to +0.56 ns
(after one input register in the parser: the first 64-byte images had +0.045 ns, on a path from the PHY
adapter's word valid through the parser to the packer), block RAM 52.5 tiles (60.5 at stage 4), LUTs
14.8 k (17.0 k).

| Run (back-to-back traffic, unpaced) | Per direction | Stage 4 | Errors |
|-------------------------------------|---------------|---------|--------|
| 64 bytes, 300 s | **136.5 MB/s** (2.13 M pkt/s, 640 M packets each way) | 120.7 | none |
| 256 bytes, 300 s | 178.9 MB/s (699 k pkt/s, 210 M packets each way) | 178.8 | none |
| 4096 bytes, 300 s | 197.3 MB/s (48.2 k pkt/s, 14.4 M packets each way) | 197.3 | none |
| Mixed 4 B..4 KB, 300 s | 191.6 MB/s (251 k pkt/s, 75 M packets each way) | 191.6 | none |
| One-sided resets (mixed images) | **200/200 recovered** | 200/200 | none |

Simulation: 64 bytes 136.3, 4 bytes 23.7 (13.8 at stage 4), 256 bytes 179.2, 4 KB 190.0, mixed 178.9 MB/s.
All sizes are now limited by the sender: the lane encoder's dead cycle per 32-bit beat (stage 6) and one
byte per PHY word (stage 7). A truncated frame or a corrupted header is now reported as a framing error of
the lane (`ctrl_demux` in the debug sources), which the peer of a reset SoC sees on some resets. After one
image load, board A had one session drop with symbol errors on lane 1 (the peer's reload); the soak ran
clean after a reset of both SoCs.


#### Lane encoder without the dead cycle per beat (stage 6, 2026-12-15)

The lane DATA encoder took each 32-bit beat only after sending the last byte of the previous one, so
payload left at four bytes per five lane cycles. A shadow beat register (`TX_LANE_PREFETCH=1`,
`PREFETCH=1` of `bonded_wire_tx_lane`) takes the next beat of the frame while the current one is sent; its
in_ready is still a function of registered state. The frame bytes are unchanged, only the idle cycles go, so
the sender relies on the stage 5 parsers: the Acorn build uses PROFILE_ID 3, and a stage 2 to 5 peer
refuses the session. Images: WNS +0.14 to +0.49 ns, lane TX clocks +0.61 to +0.81 ns.

| Run (back-to-back traffic, unpaced) | Per direction | Stage 5 | Errors |
|-------------------------------------|---------------|---------|--------|
| 4096 bytes, 300 s | **245.7 MB/s** (60.0 k pkt/s, 18.0 M packets each way) | 197.3 | none |
| 256 bytes, 300 s | **217.6 MB/s** (850 k pkt/s, 255 M packets each way) | 178.9 | none |
| Mixed 4 B..4 KB, 300 s | **216.0 MB/s** (283 k pkt/s, 85 M packets each way) | 191.6 | none |
| 64 bytes, 300 s | **156.6 MB/s** (2.45 M pkt/s, 734 M packets each way) | 136.5 | none |
| One-sided resets (mixed images) | **200/200 recovered** | 200/200 | none |

Simulation: 4 KB 245.8, 256 bytes 217.6, 64 bytes 156.5, mixed 203.1, alternating 4 KB and 4-byte
packets 198.2 MB/s. 4 KB packets now pass the 227 MB/s of the single-lane stream port. Each lane still
carries one byte per 16-bit PHY word (125 MB/s of frame bytes per lane), the next limit (stage 7: two
bytes per word).
