# Parallel lane-word interface proposal

## Motivation

The current node consumes and emits one byte per lane clock. The generic
8b/10b bring-up adapter maps one byte into a 2-, 4- or 8-symbol PHY word and fills
the rest with control/filler symbols. This is portable and useful for initial
hardware bring-up, but it leaves most of a 20-/40-bit transceiver interface
unused.

The next performance step is to process multiple bytes per lane clock without
changing the v0 DATA/CONTROL byte sequence.

## PHY word format

For 8b/10b PHYs, use one K28.5 comma at symbol 0 of each frame-start word:

- Idle word: symbol 0 is K28.5; all remaining symbols are K28.0 empty markers.
- Frame-start word: symbol 0 is K28.5; symbols 1..N-1 carry the first
  N-1 frame bytes, with K28.0 in unused trailing positions.
- Continuation word: symbols 0..N-1 carry frame bytes; unused trailing
  positions in the final word use K28.0.
- Data bytes always use the 8b/10b data-character indication, even when the
  byte value happens to equal 0xBC or 0x1C. Only control-character indications
  identify K28.5/K28.0.

The comma is a PHY-level alignment marker and is removed before the v0 byte
stream reaches the generic wire parser. It is not included in CRCs or packet
lengths. A new comma at each frame start also gives the receiver a recovery
point after a truncated frame.

## Internal lane-word handshake

The generic wide lane interface should carry:

- `valid/ready`
- `data[PHY_DATA_WIDTH-1:0]`
- `keep[PHY_DATA_WIDTH/8-1:0]`
- `sop` on the first word of a wire frame

The byte order is little-endian: byte 0 is the least-significant byte slice.
The keep mask uses contiguous low-order ones; on an SOP word it can mark at
most N-1 bytes, and on a continuation word at most N bytes. The adapter packs
those valid bytes into the PHY data symbols after removing the comma slot.
For a 40-bit encoded PHY word (four 8b/10b symbols), the decoded data bus is
32 bits wide with four control-character flags. The first frame word has
three valid data bytes because symbol 0 is the comma; continuation words can
carry four bytes.

For a 20-bit encoded PHY word (two symbols), the decoded data bus is 16 bits
wide. The first frame word carries one data byte after the comma; continuation
words carry two bytes. For an 80-bit encoded PHY word (eight symbols), the
decoded data bus is 64 bits wide with eight control-character flags; the first
frame word can carry seven data bytes and continuation words eight.

The RX adapter removes control characters and emits data words with a keep
mask and SOP indication. An idle comma word has no data bytes and is not
reported as an SOP. The v0 header length and CRC determine the logical EOP. The wire parser still validates the v0 header CRC,
length and frame CRC; the PHY comma does not replace protocol-level checks. The stall-free lane parser (`bonded_lane_rx_parser`, `RX_LANE_IMPL=1`)
relies on the SOP mark to find a frame start, so it needs no magic search
and no header replay; it still checks the magic and every CRC.

## Clock-domain boundary

The PHY adapter has distinct `tx_clk/tx_rst` and `rx_clk/rx_rst` ports.
TX packing and the PHY transmit interface stay in the transceiver's TX user
clock domain; RX symbol decoding and its output FIFO stay in that lane's
recovered RX clock domain. The two directions must never share a clock merely
because they belong to the same SFP cage.

The board-specific transceiver wrapper is responsible for presenting the
native TX user clock and recovered RX user clock, and for implementing any
vendor-specific TX FIFO / RX FIFO handshake. The adapter's RX FIFO is only a
small elasticity buffer; it does not replace the transceiver's clock-domain
crossing or rate-matching logic.

The standalone gearbox regression models the physical link boundary with a
dual-clock FIFO between TX and RX, using unrelated clock phases and periods.
That test is a digital CDC/ordering regression, not a simulation of serial
encoding, CDR behavior, clock tolerance or actual transceiver timing.

## RTL prototype

`rtl/bonded_phy_8b10b_word_adapter.sv` implements the parallel symbol-word
mapping independently of the existing byte-wide node. It supports two-, four- and
eight-symbol words, SOP comma insertion/reconstruction, K28.0 partial-word
markers, contiguous keep validation, RX buffering/backpressure and overflow/
symbol-error reporting. `rtl/bonded_byte_to_phy_word.sv` packs the existing
byte-framed TX stream into N-1-byte SOP words and N-byte continuation words;
`rtl/bonded_phy_word_to_byte.sv` restores the byte stream on RX. This keeps the
v0 frame encoder, CRCs and frame parser byte-oriented while allowing the PHY
boundary to carry multiple bytes per clock. The integrated loopback regression
is `rtl/tb_bonded_phy_word_gearbox.sv` and is included in CI. The per-lane
wrapper `rtl/bonded_lane_phy_word_bridge.sv` now combines the packer, symbol
adapter and unpacker with separate TX and recovered-RX clocks and session-drop
flushing. `rtl/bonded_two_lane_phy_word_node.sv` connects two such bridges to
the unchanged byte-oriented autonomous node. Its end-to-end two-node regression
is `rtl/tb_bonded_two_lane_phy_word_node.sv`; it exercises eight packet
lengths, both physical lanes, partial words, application backpressure and
simultaneous DATA traffic in both directions. The earlier two-/four-symbol version passed CI run 43115216096; the new
8-symbol parameterization and Gowin mapper regressions are awaiting a fresh
CI result.

## TX/RX adapter requirements

1. TX inserts K28.5 at frame start and during idle. It inserts K28.0 in unused
   positions of partial words. It never marks payload bytes as control symbols.
2. RX recognizes K28.5 only when its control flag is set, so payload byte
   values cannot create false commas.
3. RX removes K28.5/K28.0 and preserves all payload bytes in order.
4. The adapter must support ready/valid backpressure or buffer the decoded
   words when the PHY source cannot stall.
5. A malformed symbol word, disparity/code error, FIFO overrun or loss of
   word alignment must invalidate the lane/session.
6. A new SOP while a frame is open must abandon the truncated frame and
   restart parsing at the new frame boundary.
7. The implementation must support both two-symbol and four-symbol PHY
   words, with the same byte sequence and CRC results.

## Current integration throughput limit

The standalone PHY adapter and configurable packer can encode/decode multiple
bytes per PHY word, but the present bonded node's wire framing interfaces are
still byte-wide:
`bonded_wire_tx_lane` emits one byte per lane clock and
`bonded_wire_rx_framer` consumes one byte per lane clock. The bridge's RX
word-to-byte gearbox also drains one byte per RX clock. Consequently, a
continuous two-symbol PHY stream can deliver up to two decoded bytes per RX
clock and a four-symbol stream up to four; the current byte-wide receiver
cannot sustain either rate. Its small elasticity FIFO will eventually
overflow under continuous full-rate input.

The current two-node regression proves finite-packet interoperability,
ordering, backpressure and fault handling, but it is not a sustained
line-rate test. **Do not treat the current parallel-PHY node as a full-rate
implementation or connect it to an unthrottled live PHY for sustained DATA.**

The next datapath milestone must widen both sides of the wire boundary:
parallel TX framing/CRC generation and parallel RX framing/CRC validation,
with multi-byte ready/valid lane streams carried through the packet scheduler,
per-lane CDC, reorder/reassembly engine and logical application interface. Until that is done, the per-lane bridge and two-lane PHY node default to
`DATA_BYTES_PER_WORD=1` / `PHY_DATA_BYTES_PER_WORD=1`: one payload byte per
PHY user-clock word, with K28.5 reserved for SOP and K28.0 in unused symbols.
This is the safe interoperability/bring-up mode, not a bandwidth optimization.
The packer parameter can be raised for isolated gearbox experiments, but must
not be raised in the integrated byte-wide node until the wide wire datapath is
implemented.

## Integration strategy

Keep the current byte-wide node and `bonded_phy_8b10b_adapter` as the simple
reference/bring-up path. The parallel path is integrated through the separate
`bonded_two_lane_phy_word_node` wrapper; it does not alter the existing byte-
wide node or its protocol framing. The full-duplex parallel two-node simulation, malformed-symbol session
fault test, crossed-cable lane-map discovery and duplicate remote lane-ID
rejection test now pass. Do not claim validated full-rate hardware support until a
board-specific PHY wrapper has been synthesized, timed and tested on real
transceivers.

The target configurations are:

- Acorn GTP: two 8b/10b symbols per user clock (20-bit encoded datapath),
  using LiteICLink only in the board wrapper.
- Tang Mega 138K Pro: four symbols with the 1:2 Gowin ratio for the candidate
  common 5-Gb/s profile, or eight symbols with the 1:4 ratio used by the Sipeed
  reference project.

The bonding scheduler, packet sequence space, cumulative credits, session
manager and application packet interface remain independent of the PHY word
width.
