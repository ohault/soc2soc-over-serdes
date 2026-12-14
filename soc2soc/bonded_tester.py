# SPDX-License-Identifier: BSD-2-Clause
"""Bidirectional packet-pattern generator/checker for bonded-link bring-up."""

from functools import reduce
from operator import or_

from migen import *
from litex.gen import *
from litex.soc.interconnect import stream


class BondedPatternTester(LiteXModule):
    """Send and verify fixed-size packets in both directions.

    Payload byte pattern:
        peer_id + packet_count * 13 + byte_offset  (modulo 256)

    Both peers use complementary local/remote peer IDs. Counters restart while
    the bonded session is down, so a newly negotiated session starts cleanly.
    """

    # packet_bytes=0: mixed sizes. Packet n has MIXED_SIZES[mixed_index(n)]
    # bytes, which both peers compute from their packet counters.
    MIXED_SIZES = [64, 4, 1500, 256, 32, 4096, 128, 16]

    @staticmethod
    def mixed_index(count):
        return (count & 7) ^ ((count >> 3) & 7)

    def __init__(self, session_active, local_peer_id, remote_peer_id, gap_cycles=0, packet_bytes=64, rx_width=8):
        # rx_width: 8 (one byte per beat) or 32 (four bytes per beat with a
        # byte keep, byte i of the packet in bits 8 x (i mod 4)).
        # gap_cycles: idle cycles after each packet, to lower the offered load.
        if packet_bytes and (packet_bytes % 4 or not (4 <= packet_bytes <= 4096)):
            raise ValueError("packet_bytes must be 0 (mixed sizes) or a multiple of 4 between 4 and 4096")
        self.PACKET_BYTES = packet_bytes or max(self.MIXED_SIZES)
        self.PACKET_BEATS = self.PACKET_BYTES // 4
        self.tx = stream.Endpoint([
            ("data", 32), ("keep", 4), ("sop", 1), ("eop", 1),
        ])
        if rx_width not in (8, 32):
            raise ValueError("rx_width must be 8 or 32")
        if rx_width == 8:
            self.rx = stream.Endpoint([
                ("data", 8), ("sop", 1), ("eop", 1), ("packet_sequence", 32),
            ])
        else:
            self.rx = stream.Endpoint([
                ("data", 32), ("keep", 4), ("sop", 1), ("eop", 1), ("packet_sequence", 32),
            ])

        self.error = Signal(reset=0)
        self.tx_packets = Signal(32)
        self.rx_packets = Signal(32)

        startup_delay = Signal(max=1024)
        tx_word_index = Signal(max=max(self.PACKET_BEATS, 2))
        tx_packet_count = Signal(32)
        rx_byte_index = Signal(max=self.PACKET_BYTES)
        rx_packet_count = Signal(32)

        if packet_bytes:
            tx_last_beat = self.PACKET_BEATS - 1
            rx_last_byte = self.PACKET_BYTES - 1
        else:
            sizes = Array([size for size in self.MIXED_SIZES])
            tx_last_beat = Signal(max=self.PACKET_BEATS)
            rx_last_byte = Signal(max=self.PACKET_BYTES)
            self.comb += [
                tx_last_beat.eq((sizes[self.mixed_index(tx_packet_count[:6])] >> 2) - 1),
                rx_last_byte.eq(sizes[self.mixed_index(rx_packet_count[:6])] - 1),
            ]

        tx_base = tx_packet_count * 13 + tx_word_index * 4 + local_peer_id
        tx_bytes = [((tx_base + i)[:8]) for i in range(4)]
        rx_index = Mux(self.rx.sop, 0, rx_byte_index)
        rx_base = rx_packet_count * 13 + remote_peer_id + rx_index
        if rx_width == 8:
            rx_beat_bytes = 1
            rx_data_bad = self.rx.data != rx_base[:8]
        else:
            # Keep is contiguous from bit 0: one to four bytes in the beat.
            rx_beat_bytes = Signal(3)
            rx_data_bad = Signal()
            keep = self.rx.keep
            self.comb += [
                rx_beat_bytes.eq(Mux(keep[3], 4, Mux(keep[2], 3, Mux(keep[1], 2, 1)))),
                rx_data_bad.eq(
                    ~((keep == 0b0001) | (keep == 0b0011) | (keep == 0b0111) | (keep == 0b1111)) |
                    reduce(or_, [keep[i] & (self.rx.data[8*i:8*i+8] != (rx_base + i)[:8]) for i in range(4)])),
            ]

        gap = Signal(max=max(gap_cycles, 1) + 1)
        tx_enabled = session_active & (startup_delay == 1023) & (gap == 0)
        self.comb += [
            self.tx.valid.eq(tx_enabled),
            self.tx.data.eq(Cat(*tx_bytes)),
            self.tx.keep.eq(0xf),
            self.tx.sop.eq(tx_word_index == 0),
            self.tx.eop.eq(tx_word_index == tx_last_beat),
            self.rx.ready.eq(1),
        ]

        self.sync += [
            If(~session_active,
                startup_delay.eq(0),
                gap.eq(0),
                tx_word_index.eq(0),
                tx_packet_count.eq(0),
                self.tx_packets.eq(0),
                rx_byte_index.eq(0),
                rx_packet_count.eq(0),
                self.rx_packets.eq(0),
            ).Else(
                If(startup_delay < 1023,
                    startup_delay.eq(startup_delay + 1)
                ),
                If(gap != 0,
                    gap.eq(gap - 1)
                ),
                If(self.tx.valid & self.tx.ready,
                    If(tx_word_index == tx_last_beat,
                        gap.eq(gap_cycles),
                        tx_word_index.eq(0),
                        tx_packet_count.eq(tx_packet_count + 1),
                        self.tx_packets.eq(self.tx_packets + 1),
                    ).Else(
                        tx_word_index.eq(tx_word_index + 1)
                    )
                ),
                If(self.rx.valid & self.rx.ready,
                    If(self.rx.sop != (rx_byte_index == 0),
                        self.error.eq(1)
                    ),
                    If(rx_data_bad,
                        self.error.eq(1)
                    ),
                    If(self.rx.eop != (rx_index + rx_beat_bytes - 1 == rx_last_byte),
                        self.error.eq(1)
                    ),
                    If(self.rx.eop,
                        rx_byte_index.eq(0),
                        rx_packet_count.eq(rx_packet_count + 1),
                        self.rx_packets.eq(self.rx_packets + 1),
                    ).Else(
                        rx_byte_index.eq(rx_index + rx_beat_bytes)
                    )
                )
            )
        ]
