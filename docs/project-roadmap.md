# Project roadmap — bonded multi-lane interconnect

## Objective

A board-agnostic, SoC-independent FPGA interconnect that bonds multiple
physical SerDes byte lanes into one reliable logical packet transport. LiteX
is an integration option, not a dependency of the bonding core.

## Current status

| Work package | Status | Notes |
|---|---|---|
| Architecture and v0 wire protocol | Implemented in reference model | DATA/CONTROL envelope, CRCs, sequence spaces, session concepts |
| Python control-plane reference | Implemented | HELLO/READY, CREDIT, heartbeat, lane/session supervision |
| RTL DATA framing and packet streams | Implemented; CI passing | Packet TX/RX, CRC, ordering and reassembly |
| Two-lane TX/RX integration | Integrated; CI passing | Current RTL integration is two lanes |
| CDC and width adaptation | Implemented; CI passing | Common bonding clock and per-lane asynchronous FIFOs |
| Cumulative flow control | Integrated for v0; CI passing | TX reserves whole-packet byte/packet credits including partial final KEEP; RX reports post-admission overrun |
| RTL CONTROL frame TX/RX | Integrated; CI passing | Dedicated queues, frame-boundary priority, raw frame decode, epoch-scoped RX flushing |
| RTL control manager | Integrated; CI passing | HELLO/READY, CREDIT, PING/PONG, stale-heartbeat clearing and lane/session supervision |
| Autonomous two-lane node | Integrated; end-to-end CI passing | Full-duplex packets, crossed lanes, backpressure and asymmetric lane-loss recovery |
| Raw physical byte-stream boundary | Implemented at 8-bit interface | RX elastic FIFO, adapter overrun input and header-CRC-checked SOP/EOP reconstruction |
| Generic 8b/10b byte adapter | Implemented; regression added | 2/4/8 symbols per PHY word, comma/empty markers, byte FIFO |
| Parallel 8b/10b word adapter and byte/word gearboxes | Integrated prototype; sustained throughput limited | The safe default is one payload byte per PHY word; multi-byte mode is experimental because the bonded wire TX/RX framing core remains byte-wide and cannot consume full-rate multi-byte RX traffic |
| PHY FIFO read adapter | Implemented; delayed-valid regression added | Reservation-aware read-enable/data-valid FIFO to ready/valid bridge, including outstanding read tracking |
| Experimental RAM-backed RX | Candidate regression passing; not integrated | 8/16/32-bit RAM tests, 27 reference-vs-RAM differential configurations and generic Yosys memory inference pass |
| RX commit ring and in-order merge (`RX_STORE_IMPL=1`) | Acorn default; validated on hardware | Per-lane dual-clock packet ring with commit after all frame checks, merge on packet_sequence, 8-bit port and pacing kept. Hardware (2026-12-14): 71.5 MB/s per direction with mixed sizes (57 with the slot store), 90 MB/s with 64-byte packets (80), 200/200 one-sided resets with fatal store errors ([results](results/2026-12-12-bonded-acorn-hwtest.md), [design](parallel-rx-payload-memory-architecture.md#packet-ring-receive-store-rx_store_impl1)) |
| Gowin 8b/10b FIFO mapper | Implemented; 4/8-symbol mapping regressions added | Maps 40/44-bit and 80/88-bit Gowin interfaces, including disparity and decoder-error flags |
| Per-lane PHY bridge | Integrated as generic RTL | Independent TX/recovered-RX clocks, word packer/decoder, byte unpacker, session-drop flushing and sticky PHY faults |
| Two-lane parallel-PHY node wrapper | Integrated RTL; CI passing | End-to-end parallel-word PHY tests, session-flush recovery and malformed-symbol fault propagation; no sustained line-rate claim |
| Board-specific transceiver adapters | Acorn: session, one-sided reset recovery and paced back-to-back traffic validated on hardware at 2.5 Gb/s | Vivado timing met; 300 s soaks at 121 MB/s (64-byte packets), 179 MB/s (256-byte), 100 MB/s (4 KB, stage 2) and 94 MB/s (mixed) per direction without error, 100/100 one-sided resets recovered ([results](results/2026-12-12-bonded-acorn-hwtest.md)); beyond ~90 MB/s per direction needs a wider RX path; 5.0 Gb/s elaborates only |
| PCIe / USB 3.x adapters | Future work | Must preserve each protocol's own ordering and flow-control rules |

## Current top-level RTL

- `rtl/bonded_two_lane_node.sv`: autonomous byte-oriented node wrapper.
- `rtl/bonded_two_lane_phy_word_node.sv`: parallel 8b/10b two-lane wrapper.
- `soc2soc/bonded_acorn.py`: LiteICLink GTP binding for the Acorn; built and hardware-tested at 2.5 Gb/s.
- `rtl/bonded_lane_phy_word_bridge.sv`: per-lane TX/RX clock-domain PHY bridge.
- `rtl/bonded_control_manager.sv`: v0 session and credit manager.
- `rtl/bonded_two_lane_endpoint.sv`: lower-level endpoint with external control ports.
- `rtl/bonded_wire_rx_framer.sv`: reconstructs frame boundaries from raw bytes.
- `rtl/bonded_sync_byte_fifo.sv`: per-lane RX elastic buffering.
- `docs/physical-byte-stream-interface.md`: contract for a board PHY adapter.
- `docs/dynamic-lane-mapping.md`: remote lane-ID discovery, crossed cabling and duplicate-ID rejection.
- `docs/acorn-gtp-adapter.md`: exact LiteICLink GTP stream, clock, reset and error mapping for the Acorn.
- `docs/tang-gowin-phy-adapter.md`: Tang Mega 138K Pro Gowin PHY/FIFO mapping and outstanding-read reservation plan.
- `docs/rtl-control-transport.md`: RTL control architecture and limitations.

## Current limitations

1. Both peers need the same non-zero initial session seed for first power-up.
   Runtime session epochs are elected by peer ID, but the epoch register is
   volatile and cannot prevent rollback after independent cold boots.
2. Dynamic remote lane-ID discovery is enabled in the autonomous node and
   crossed cable mapping is covered by simulation. Duplicate remote lane IDs
   are rejected.
3. Lane loss invalidates the bonded session. When both local lanes recover,
   the lower peer-ID endpoint initiates a strictly newer epoch and the higher
   peer adopts it. In-flight application packets are not preserved.
4. The parallel-PHY wrapper is configurable for two- or four-symbol words,
   but the actual board transceiver user-side width, clocking, line rate,
   signal integrity, resource use and timing closure remain unvalidated.
5. The PHY bridge flushes stale continuation words until a fresh SOP; the
   session layer rejects complete DATA frames carrying an old epoch.
6. The RTL flow-control violation is reported after a complete packet has
   entered reorder storage. Early admission reservation remains a hardening item.

## Verification gate before hardware

The raw-byte framer regression explicitly stalls its consumer during header
replay and body forwarding, checking that VALID and DATA remain stable until
READY. The RTL workflow exercises the control encoder/decoder, queueing,
frame arbitration, receiver credits, raw-byte framing, session-abort recovery,
the full-duplex endpoint, and an autonomous two-node parallel-PHY test with
unrelated lane and bonding clocks.

**Current code verification (12 November 2026):** GitHub Actions run
[43196352941](https://github.com/ohault/soc2soc-over-serdes/actions/runs/43196352941)
on commit `63ce5c2fc153ad9b7b005bc2203717b3b0ceb413` passes all three jobs:
Python bonding tests, the complete RTL frame-boundary workflow (including
serial/parallel TX equivalence, two-node parallel-PHY transport, asymmetric
lane-loss recovery, PHY session-flush recovery, crossed-lane mapping and
full-duplex backpressure), and Acorn LiteX/Migen elaboration at both 2.5 and
5.0 Gb/s. The generated-Verilog structural checker also confirms one shared
GTP QPLL and two GTP channel instances. This is elaboration and structural
inspection, not vendor synthesis.

The separate payload-RAM workflow
[43175183427](https://github.com/ohault/soc2soc-over-serdes/actions/runs/43175183427)
passes the 8/16/32-bit RAM regressions, all 27 reference-versus-RAM receiver
differential configurations (payload lengths 0 through 4096), and the generic
Yosys memory-inference check. The RAM-backed receiver remains an experimental
candidate and is not selected into the endpoint.

This is digital simulation and generic synthesis evidence only. It does not
model analogue SERDES behavior, PLL/CDR lock, actual transceiver code/disparity
indications, signal integrity, vendor BRAM mapping, FPGA resource utilization,
timing closure or bitstream behavior.

**Generated Acorn wiring review (12 November 2026):** the `acorn-bonded-generated-verilog`
artifact from run [43196352941](https://github.com/ohault/soc2soc-over-serdes/actions/runs/43196352941)
was inspected at both 2.5 and 5.0 Gb/s. Each output has one shared `GTPE2_COMMON`
and two `GTPE2_CHANNEL` instances. The channels use the shared QPLL and map to
their matching SFP pin pairs. Separate buffered TXOUTCLK and RXOUTCLK signals
drive each lane's GTP user clocks and the corresponding generic-node clocks;
the node reset inputs also match each lane's TX/RX domains. TX data and K flags
enter the matching LiteICLink encoder path, while each lane's decoded RX data,
K flags and decoder errors return through that lane's node ports. No lane swap
or shared recovered RX clock was found. This confirms elaborated connectivity;
it does not establish vendor timing closure or hardware operation.

## Next engineering steps

1. Done (12 December 2026): Vivado synthesis and timing closure, and Acorn
   bring-up with the two-DAC topology (lanes, session, throttled sustained
   traffic). Remaining on hardware: asymmetric reset recovery (resetting one
   peer leaves the other in `control_fault`), and a worst-case sizing of the
   PHY RX FIFO, which cannot be stalled on the GTP.
2. Done (13 December 2026): DATA pacing below the receiver's store rate
   (`TX_RATE_NUM/TX_RATE_DEN` in `bonded_two_lane_tx`), and one-sided reset
   recovery on hardware.
3. Done (13 December 2026): 300 s soaks at 61, 90 and 90 MB/s per direction
   with 64, 256 and 4096-byte packets (two-slot TX scheduler); then 80 MB/s with
   64-byte packets (8 packets in flight, batched CREDIT updates). A slow
   receiving application holds the sender at its reading rate (simulation).
   Mixed sizes (4 B to 4 KB): 57 MB/s per direction without error, with a
   16 KB per-lane RX elastic FIFO. Next: a cut-through lane DATA decoder.
   Done (14 December 2026): the RX commit ring (`RX_STORE_IMPL=1`, now the
   Acorn default with `RX_FATAL_STORE_ERRORS=1`), with the per-lane rule that
   packet_sequence increases: 71.5 MB/s mixed, 90 MB/s at 64 bytes, 200/200
   one-sided resets on hardware. Done the same day (stage 2): no pacing in
   front of the packet-ring receiver, 32 packets in flight, PROFILE_ID 2:
   100 MB/s per direction from 64 bytes to 4 KB, 94 MB/s mixed, 200/200
   one-sided resets. Done the same day (stage 3): 32-bit RX application
   port: 121 MB/s at 64 bytes and 179 MB/s at 256 bytes per direction on
   hardware. Stage 4: the sender sent one packet at a time into 256-byte lane
   FIFOs, which capped 4 KB packets near 100 MB/s and mixed sizes near 94. A
   4 KB TX FIFO per lane in the lane clock (`TX_LANE_FIFO_BEATS=1024`) and the
   byte-deficit lane choice (`LANE_POLICY=1`) give 190 MB/s at 4 KB and
   179 MB/s mixed per direction in simulation; alternating 4 KB and 4-byte
   packets go from 96 MB/s (strict alternation) to 164 MB/s. On hardware:
   197 MB/s at 4 KB and 192 MB/s mixed per direction, 200/200 one-sided
   resets. Stage 5: the receive lanes stalled for about 29 cycles per frame
   (magic search, header and type replay, verdict), which limited 64-byte
   packets to 121 MB/s. One stall-free parser per lane on the PHY words
   (`bonded_lane_rx_parser`, `RX_LANE_IMPL=1`), started by the K28.5
   frame-start word, gives 136 MB/s at 64 bytes and 24 MB/s at 4 bytes per
   direction in simulation (the sender's limit; other sizes unchanged), and
   removes the 16 KB elastic FIFO of each lane. On hardware: 136.5 MB/s at
   64 bytes per direction, other sizes unchanged, 200/200 one-sided resets.
   Stage 6: the lane DATA encoder took each 32-bit beat only after sending
   the previous one, one dead cycle per four payload bytes. A shadow beat
   register (`TX_LANE_PREFETCH=1`, in_ready still a function of registered
   state) sends payload one byte per cycle: 246 MB/s at 4 KB, 218 at 256
   bytes, 157 at 64 bytes and 203 mixed per direction in simulation. The
   sender then relies on the stall-free parsers, so the Acorn build uses
   PROFILE_ID 3 and a stage 2 to 5 peer refuses the session. On hardware:
   245.7 MB/s at 4 KB, 217.6 at 256 bytes, 216.0 mixed and 156.6 at 64
   bytes per direction, 200/200 one-sided resets. Next: two payload bytes
   per 16-bit PHY word (stage 7).
4. Widen the entire datapath for full-rate operation: TX/RX wire framing and
   CRC, CONTROL/DATA arbitration, per-lane CDC, packet reorder/reassembly and
   the logical application RX interface. Add sustained-rate regressions for
   two-, four- and eight-symbol PHY words, including overflow checks.
5. Audit asymmetric peer reboot, delayed CONTROL frames and stale complete
   DATA frames. The runtime epoch counter is volatile across cold boots and
   both peers still need the same non-zero initial session seed.
6. Generate the candidate 5.0-Gb/s Gowin PHY IP (20-bit internal width,
   1:2 ratio, 8b/10b encode/decode and RX word alignment), then add the
   board-specific Tang wrapper using the 40/44-bit FIFO adapter. Keep the
   80/88-bit 1:4 profile available as an alternative.
7. Add PCIe and USB protocol adapters only after the generic transport is
   stable and validated on hardware.
