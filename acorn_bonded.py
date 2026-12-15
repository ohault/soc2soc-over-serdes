# SPDX-License-Identifier: BSD-2-Clause
"""Separate Acorn target for the experimental bonded two-lane packet link.

The existing acorn_soc2soc.py SerWB target remains unchanged and continues to
own its GTP channels whenever that target is selected.
"""
import os

from migen import Cat, If, Signal
from migen.genlib.cdc import MultiReg

from litex.build.parser import LiteXArgumentParser
from litex.soc.integration.builder import Builder
from litex.soc.interconnect.csr import CSRStatus

from litex_boards.platforms import sqrl_acorn

import board_lock
from acorn_soc2soc import SoC2SoC, SFP_POLARITIES, create_programmer
from soc2soc.bonded_acorn import AcornBondedSerdes
from soc2soc.bonded_tester import BondedPatternTester


class BondedAcornSoC(SoC2SoC):
    def __init__(
        self,
        variant="cle-215+",
        sys_clk_freq=100e6,
        linerate=2.5e9,
        refclk_freq=125e6,
        peer_id=1,
        expected_peer_id=2,
        session_id=1,
        max_payload=4096,
        sfp_polarities=SFP_POLARITIES,
        rx_fifo_depth=64,
        tester_gap=0,
        tester_packet_bytes=64,
        tx_rate_percent=None,
        rx_store_impl=1,
        rx_fatal_store_errors=True,
        **kwargs,
    ):
        if not (64 <= max_payload <= 4096):
            raise ValueError("max_payload must be between 64 and the v0 maximum of 4096 bytes")
        if rx_fifo_depth < 2 or (rx_fifo_depth & (rx_fifo_depth - 1)):
            raise ValueError("rx_fifo_depth must be a power of two >= 2")
        if tester_packet_bytes > max_payload:
            raise ValueError("tester_packet_bytes must not exceed max_payload")
        # The packet-ring receiver stores faster than the lanes deliver, so the
        # sender needs no pacing in front of it; the slot store needs 90 %.
        if tx_rate_percent is None:
            tx_rate_percent = 0 if rx_store_impl == 1 else 90
        if not (0 <= tx_rate_percent <= 100):
            raise ValueError("tx_rate_percent must be between 0 (no pacing) and 100")
        if tx_rate_percent == 0 and rx_store_impl != 1:
            raise ValueError("an unpaced sender (tx_rate_percent=0) needs the packet-ring receiver (rx_store_impl=1) on both peers")
        # PROFILE_ID names the receiver the sender relies on, and both peers
        # must agree on it (HELLO check), so a peer whose receiver is slower
        # than the sender refuses the session instead of overflowing:
        # 3 = unpaced sender whose lanes send a byte every cycle, stall-free
        # lane parsers on the receiver; 2 = unpaced sender and packet-ring
        # receiver (stage 2 to 5 builds); 1 = paced sender.
        unpaced = tx_rate_percent == 0
        profile_id = 3 if unpaced else 1
        if not (0 < session_id < (1 << 64)):
            raise ValueError("session_id must be a non-zero unsigned 64-bit value")
        if peer_id == expected_peer_id:
            raise ValueError("peer_id and expected_peer_id must differ")
        if not (0 < peer_id < (1 << 64) and 0 < expected_peer_id < (1 << 64)):
            raise ValueError("peer IDs must be non-zero unsigned 64-bit values")
        # Reuse the established Acorn CRG and shared QPLL setup, but leave both
        # SFP cages unclaimed by the legacy SerWB/GTPSoCLink modules.
        kwargs.setdefault("ident", "Experimental bonded two-lane packet transport on Acorn CLE-215+")
        SoC2SoC.__init__(
            self,
            variant=variant,
            sys_clk_freq=sys_clk_freq,
            sfp_roles={0: "none", 1: "none"},
            sfp_polarities=sfp_polarities,
            linerate=linerate,
            refclk_freq=refclk_freq,
            with_crc=False,
            with_stream=False,
            mailbox_size=0,
            with_bench=False,
            with_led_chaser=False,
            **kwargs,
        )

        self.bonded = AcornBondedSerdes(
            platform=self.platform,
            refclk=self.crg.cd_refclk.clk,
            refclk_freq=refclk_freq,
            linerate=linerate,
            sys_clk_freq=sys_clk_freq,
            sys_clk=self.crg.cd_sys.clk,
            peer_id=peer_id,
            expected_peer_id=expected_peer_id,
            session_id=session_id,
            max_payload=max_payload,
            tx_polarities=(sfp_polarities[0][0], sfp_polarities[1][0]),
            rx_polarities=(sfp_polarities[0][1], sfp_polarities[1][1]),
            rx_fifo_depth=rx_fifo_depth,
            qpll=self.qpll,
            tx_rate=(tx_rate_percent, 100) if tx_rate_percent else None,
            profile_id=profile_id,
            # Paced: 8 packets in flight, CREDIT every 4 packets / 4 KB / 20 us
            # (one CREDIT per small packet, sent on both lanes, saturates the
            # lanes). Unpaced: 32 packets in flight and a 16384-word ring per
            # lane (byte grant 65408: 15 packets of 4 KB), CREDIT every 16
            # packets / 8 KB / 20 us.
            reorder_window=8,
            credit_update=(16, 8192, 2000) if unpaced else (4, 4096, 2000),
            rx_ring=(32, 16384, 64) if unpaced else None,
            # The packet-ring store delivers 32-bit words; the slot store bytes.
            app_rx_width=32 if rx_store_impl == 1 else 8,
            # With 8 packets in flight alternating over 2 lanes, at most 3 can
            # follow a frame on its lane while it is output: ~12.4 KB plus
            # CONTROL frames.
            rx_elastic_depth=16384,
            rx_store_impl=rx_store_impl,
            rx_fatal_store_errors=rx_fatal_store_errors,
            # Unpaced: a 4 KB TX FIFO per lane, so that the next packet goes to
            # the other lane while one is sent, and each packet on the lane
            # with fewer bytes sent (the peer's packet-ring receiver accepts
            # any lane order).
            tx_lane_fifo_beats=1024 if unpaced else 0,
            lane_policy=1 if unpaced else 0,
            # Unpaced: one stall-free parser per lane on the PHY words in
            # place of the elastic FIFO, framer and decoders, so that small
            # frames cost no receive cycles.
            rx_lane_impl=1 if unpaced else 0,
            # Unpaced: no dead cycle per 32-bit beat in the lane encoders (the
            # peer's lane parsers take a byte every cycle); PROFILE_ID 3.
            tx_lane_prefetch=1 if unpaced else 0,
        )

        # Generate and verify fixed-size bidirectional DATA packets after
        # both peers have established the bonded session.
        self.tester = BondedPatternTester(
            session_active=self.bonded.session_active,
            local_peer_id=peer_id,
            remote_peer_id=expected_peer_id,
            gap_cycles=tester_gap,
            packet_bytes=tester_packet_bytes,
            rx_width=32 if rx_store_impl == 1 else 8,
        )
        self.comb += self.tester.tx.connect(self.bonded.sink)
        self.comb += self.bonded.source.connect(self.tester.rx)
        self.comb += [
            self.sfp_leds[0].eq(self.bonded.lane_up[0]),
            self.sfp_leds[1].eq(self.bonded.lane_up[1]),
        ]

        # The node's PHY fault flags clear once the session has dropped, so that
        # the lane can carry the next session. Keep them sticky here (until a SoC
        # reset) so that bond_status still shows which fault dropped a session.
        phy_errors = Signal(4)
        phy_errors_sys = Signal(4)
        phy_errors_seen = Signal(4)
        self.comb += phy_errors.eq(Cat(self.bonded.phy_tx_error, self.bonded.phy_rx_error))
        self.specials += MultiReg(phy_errors, phy_errors_sys)
        self.sync += phy_errors_seen.eq(phy_errors_seen | phy_errors_sys)

        self._bond_status = CSRStatus(11, description="Bonded status: session active, control fault, two lane-up bits, packet tester error, two PHY TX errors and two PHY RX errors (sticky until a SoC reset) and two RX lanes not qualified (decoder errors or comma alignment pending).")
        self._bond_gtp_restarts = CSRStatus(32, description="GTP init restarts by the bonded wrapper's watchdog (saturating, 8 bits each): SFP0 TX, SFP0 RX, SFP1 TX, SFP1 RX.")
        self._bond_tx_packets = CSRStatus(32, description="Bidirectional test packets transmitted.")
        self._bond_rx_packets = CSRStatus(32, description="Bidirectional test packets received and checked.")
        self.comb += [
            self._bond_status.status.eq(Cat(
                self.bonded.session_active,
                self.bonded.control_fault,
                self.bonded.lane_up[0],
                self.bonded.lane_up[1],
                self.tester.error,
                phy_errors_seen,
                self.bonded.gtp_rx_invalid[0],
                self.bonded.gtp_rx_invalid[1],
            )),
            self._bond_gtp_restarts.status.eq(Cat(
                self.bonded.gtp_tx_restarts[0], self.bonded.gtp_rx_restarts[0],
                self.bonded.gtp_tx_restarts[1], self.bonded.gtp_rx_restarts[1],
            )),
            self._bond_tx_packets.status.eq(self.tester.tx_packets),
            self._bond_rx_packets.status.eq(self.tester.rx_packets),
        ]


def main():
    parser = LiteXArgumentParser(
        platform=sqrl_acorn.Platform,
        description="Experimental two-lane bonded packet transport on Acorn CLE-215+.",
    )
    parser.add_target_argument("--variant", default="cle-215+", help="Acorn variant.")
    parser.add_target_argument("--sys-clk-freq", default=100e6, type=float, help="System clock frequency.")
    parser.add_target_argument("--linerate", default=2.5e9, type=float, help="GTP serial line rate.")
    parser.add_target_argument("--refclk-freq", default=125e6, type=float, help="Fabric-generated GTP QPLL reference frequency.")
    parser.add_target_argument("--peer-id", default=1, type=lambda x: int(x, 0), help="Stable local peer ID.")
    parser.add_target_argument("--expected-peer-id", default=2, type=lambda x: int(x, 0), help="Expected remote peer ID.")
    parser.add_target_argument("--session-id", default=1, type=lambda x: int(x, 0), help="Common non-zero cold-boot session seed.")
    parser.add_target_argument("--max-payload", default=4096, type=int, help="Maximum packet payload in bytes.")
    parser.add_target_argument("--rx-fifo-depth", default=64, type=int, help="Per-lane PHY RX word FIFO depth (the GTP RX cannot be stalled: 16 overflows while a lane handles a CONTROL frame under traffic).")
    parser.add_target_argument("--tester-gap", default=0, type=int, help="Idle cycles after each test packet (0: back to back; the DATA pacing keeps the receiver from overflowing).")
    parser.add_target_argument("--tester-packet-bytes", default=64, type=int, help="Test packet size in bytes (multiple of 4, 4 to 4096), or 0 for mixed sizes from 4 to 4096 (see BondedPatternTester.MIXED_SIZES).")
    parser.add_target_argument("--tx-rate-percent", default=None, type=int, help="DATA pacing in percent of one payload byte per sys cycle. Default: 0 (no pacing, PROFILE_ID 3) with the packet-ring receiver, 90 with the slot store (PROFILE_ID 1). Both peers must use the same setting.")
    parser.add_target_argument("--rx-store-impl", default=1, type=int, choices=[0, 1], help="RX payload store: 1 (default) = packet ring per lane written as frames arrive, 0 = frame buffer per lane and slot store (see rtl/bonded_two_lane_rx.sv). The two interoperate.")
    parser.add_target_argument("--rx-fatal-store-errors", default=1, type=int, choices=[0, 1], help="1 (default): end the session on an RX packet or credit error; 0: only report it (see rtl/bonded_two_lane_node.sv).")
    for lane in (0, 1):
        tx, rx = SFP_POLARITIES[lane]
        parser.add_target_argument(f"--sfp{lane}-tx-polarity", default=tx, type=int, choices=[0, 1])
        parser.add_target_argument(f"--sfp{lane}-rx-polarity", default=rx, type=int, choices=[0, 1])
    parser.add_target_argument("--flash", action="store_true", help="Flash bitstream.")
    parser.add_target_argument("--programmer", default="openfpgaloader", choices=["openocd", "openfpgaloader"])
    parser.add_target_argument("--usb-port", default=None, help="Board host USB port when several boards are connected.")
    parser.set_defaults(uart_name="crossover+uartbone", bus_interconnect="crossbar")
    args = parser.parse_args()

    if (args.load or args.flash) and args.usb_port is not None:
        try:
            board_lock.check(args.usb_port, owner=os.environ.get("SOC2SOC_LOCK_OWNER"))
        except board_lock.BoardLockError as exc:
            raise SystemExit(f"Error: {exc}")

    polarities = {
        0: (args.sfp0_tx_polarity, args.sfp0_rx_polarity),
        1: (args.sfp1_tx_polarity, args.sfp1_rx_polarity),
    }
    soc = BondedAcornSoC(
        variant=args.variant,
        sys_clk_freq=args.sys_clk_freq,
        linerate=args.linerate,
        refclk_freq=args.refclk_freq,
        peer_id=args.peer_id,
        expected_peer_id=args.expected_peer_id,
        session_id=args.session_id,
        max_payload=args.max_payload,
        sfp_polarities=polarities,
        rx_fifo_depth=args.rx_fifo_depth,
        tester_gap=args.tester_gap,
        tester_packet_bytes=args.tester_packet_bytes,
        tx_rate_percent=args.tx_rate_percent,
        rx_store_impl=args.rx_store_impl,
        rx_fatal_store_errors=bool(args.rx_fatal_store_errors),
        **parser.soc_argdict,
    )

    builder = Builder(soc, **parser.builder_argdict)
    builder.build(**parser.toolchain_argdict, run=args.build)

    if args.load:
        programmer = create_programmer(soc.platform, args.programmer, args.usb_port)
        programmer.load_bitstream(builder.get_bitstream_filename(mode="sram"))

    if args.flash:
        programmer = create_programmer(soc.platform, args.programmer, args.usb_port)
        programmer.flash(0, builder.get_bitstream_filename(mode="flash"))


if __name__ == "__main__":
    main()
