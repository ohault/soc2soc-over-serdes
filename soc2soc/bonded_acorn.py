# SPDX-License-Identifier: BSD-2-Clause
"""Acorn CLE-215+ / LiteICLink GTP wrapper for the generic bonded transport.

The generic SystemVerilog node remains board- and SoC-independent. This module
only binds its two PHY ports to the Acorn's two 7-Series GTP/SFP channels.
"""
import os
from types import SimpleNamespace

from migen import *
from migen.genlib.cdc import MultiReg
from litex.gen import *
from litex.soc.interconnect import stream
from litex.soc.interconnect.csr import CSRField, CSRStatus, CSRStorage

from liteiclink.serdes.gtp_7series import GTP, GTPQuadPLL


# Complete RTL dependency list for bonded_two_lane_phy_word_node.
_BONDED_RTL = (
    "bonded_control_manager.sv",
    "bonded_two_lane_node.sv",
    "bonded_two_lane_endpoint.sv",
    "bonded_two_lane_tx.sv",
    "bonded_two_lane_rx.sv",
    "bonded_packet_tx.sv",
    "bonded_credit_manager.sv",
    "bonded_async_fifo.sv",
    "bonded_wire_tx_lane.sv",
    "bonded_wire_rx_lane.sv",
    "bonded_control_frame_tx.sv",
    "bonded_control_frame_rx.sv",
    "bonded_control_queue.sv",
    "bonded_lane_frame_arbiter.sv",
    "bonded_lane_tx_mux.sv",
    "bonded_wire_rx_demux.sv",
    "bonded_wire_rx_framer.sv",
    "bonded_sync_byte_fifo.sv",
    "bonded_sync_word_fifo.sv",
    "bonded_lane_rx_parser.sv",
    "bonded_two_lane_cdc.sv",
    "bonded_packet_rx.sv",
    "bonded_dc_ram.sv",
    "bonded_packet_ring.sv",
    "bonded_rx_payload_packer.sv",
    "bonded_wire_rx_lane_store.sv",
    "bonded_packet_rx_merge.sv",
    "bonded_word_to_byte_out.sv",
    "bonded_session_gate.sv",
    "bonded_byte_to_phy_word.sv",
    "bonded_phy_8b10b_word_adapter.sv",
    "bonded_phy_word_to_byte.sv",
    "bonded_lane_phy_word_bridge.sv",
    "bonded_two_lane_phy_word_node.sv",
)


class _RxLaneQualifier(LiteXModule):
    """Qualify a recovered RX lane before the bonded node uses it.

    Runs in the recovered RX clock domain. After RX init, the GTP needs some
    time to align on commas, and the misaligned words decoded meanwhile carry
    decoder errors. The lane is qualified only after ``good_cycles``
    consecutive RX words without decoder error. A decoder error removes the
    qualification: the lane is then held in reset in the bonded node (which
    also clears the node's sticky RX fault flags) until a new clean run.
    """

    def __init__(self, rx_ready, invalid, good_cycles=4096):
        self.qualified = Signal()

        # # #

        count = Signal(max=good_cycles)
        self.sync += [
            If(~rx_ready | invalid,
                count.eq(0),
                self.qualified.eq(0),
            ).Elif(~self.qualified,
                If(count == (good_cycles - 1),
                    self.qualified.eq(1),
                ).Else(
                    count.eq(count + 1),
                ),
            ),
        ]


class _GTPInitWatchdog(LiteXModule):
    """Restart a GTP channel's TX or RX initialization when it reports ready but is not working.

    Runs in the ``sys`` domain. On the Acorn (fabric QPLL reference), a GTP
    channel can come out of initialization with ``tx_ready`` set and its TX
    user clock stopped, or with ``rx_ready`` set and its receiver locked at the
    wrong rate, and LiteICLink's own init watchdogs do not see either case.

    - TX: ``tx_toggle`` (a bit that toggles in the TX user clock) has not
      changed for ``tx_stall_cycles`` while ``tx_ready``: restart TX init.
    - RX: the lane has not qualified within ``rx_timeout_cycles`` while
      ``rx_ready``: restart RX init. Without a peer, this repeats every
      ``rx_timeout_cycles``.

    ``tx_restart``/``rx_restart`` are held for ``restart_cycles`` and must gate
    the GTP's ``tx_enable``/``rx_enable``.
    """

    def __init__(self, tx_ready, tx_toggle, rx_ready, rx_qualified,
                 tx_stall_cycles=10_000, rx_timeout_cycles=1_000_000, restart_cycles=1_000):
        self.tx_restart  = Signal()
        self.rx_restart  = Signal()
        self.tx_restarts = Signal(8)  # Saturating counters, for diagnosis.
        self.rx_restarts = Signal(8)

        # # #

        tx_toggle_sys = Signal()
        tx_toggle_d   = Signal()
        self.specials += MultiReg(tx_toggle, tx_toggle_sys)
        tx_stall      = Signal(max=tx_stall_cycles + 1)
        tx_hold       = Signal(max=restart_cycles + 1)
        rx_wait       = Signal(max=rx_timeout_cycles + 1)
        rx_hold       = Signal(max=restart_cycles + 1)
        self.comb += [
            self.tx_restart.eq(tx_hold != 0),
            self.rx_restart.eq(rx_hold != 0),
        ]
        self.sync += [
            tx_toggle_d.eq(tx_toggle_sys),
            If(tx_hold != 0,
                tx_hold.eq(tx_hold - 1),
                tx_stall.eq(0),
            ).Elif(~tx_ready | (tx_toggle_sys != tx_toggle_d),
                tx_stall.eq(0),
            ).Elif(tx_stall == tx_stall_cycles,
                tx_stall.eq(0),
                tx_hold.eq(restart_cycles),
                If(self.tx_restarts != 0xff, self.tx_restarts.eq(self.tx_restarts + 1)),
            ).Else(
                tx_stall.eq(tx_stall + 1),
            ),
            If(rx_hold != 0,
                rx_hold.eq(rx_hold - 1),
                rx_wait.eq(0),
            ).Elif(~rx_ready | rx_qualified,
                rx_wait.eq(0),
            ).Elif(rx_wait == rx_timeout_cycles,
                rx_wait.eq(0),
                rx_hold.eq(restart_cycles),
                If(self.rx_restarts != 0xff, self.rx_restarts.eq(self.rx_restarts + 1)),
            ).Else(
                rx_wait.eq(rx_wait + 1),
            ),
        ]


def _add_base_control(gtp, tx_restart, rx_restart):
    """LiteICLink's GTP.add_base_control(), with init restarts from a watchdog.

    Same CSRs (names, fields and reset values) as LiteICLink, but the GTP's
    ``tx_enable``/``rx_enable`` are the CSR value AND NOT the watchdog restart.
    """
    gtp._tx_enable = CSRStorage(fields=[CSRField("enable", size=1, reset=1)])
    gtp._tx_ready  = CSRStatus(fields=[CSRField("ready", size=1)])
    gtp._tx_inhibit = CSRStorage(fields=[CSRField("inhibit", size=1)])
    gtp._tx_produce_square_wave = CSRStorage(fields=[CSRField("enable", size=1)])
    gtp._rx_enable = CSRStorage(fields=[CSRField("enable", size=1, reset=1)])
    gtp._rx_ready  = CSRStatus(fields=[CSRField("ready", size=1)])
    gtp.comb += [
        gtp.tx_enable.eq(gtp._tx_enable.fields.enable & ~tx_restart),
        gtp._tx_ready.fields.ready.eq(gtp.tx_ready),
        gtp.tx_inhibit.eq(gtp._tx_inhibit.fields.inhibit),
        gtp.tx_produce_square_wave.eq(gtp._tx_produce_square_wave.fields.enable),
        gtp.rx_enable.eq(gtp._rx_enable.fields.enable & ~rx_restart),
        gtp._rx_ready.fields.ready.eq(gtp.rx_ready),
    ]


class AcornBondedSerdes(LiteXModule):
    """Two-lane bonded transport PHY for the Acorn CLE-215+.

    The caller supplies the fabric-generated GTP reference clock. The module
    exposes a 32-bit packet TX endpoint and an 8-bit packet RX endpoint.
    """

    def __init__(
        self,
        platform,
        refclk,
        refclk_freq=125e6,
        linerate=2.5e9,
        sys_clk_freq=100e6,
        sys_clk=None,
        peer_id=1,
        expected_peer_id=2,
        session_id=1,
        profile_id=1,
        max_payload=4096,
        tx_polarities=(0, 0),
        rx_polarities=(1, 1),
        rx_fifo_depth=16,
        qpll=None,
        tx_rate=None,
        reorder_window=4,
        credit_update=None,
        rx_elastic_depth=64,
        rx_store_impl=0,
        rx_fatal_store_errors=False,
        rx_ring=None,
        app_rx_width=8,
        tx_lane_fifo_beats=0,
        lane_policy=0,
        rx_lane_impl=0,
        tx_lane_prefetch=0,
    ):
        # tx_rate: (num, den) DATA pacing in payload bytes per sys cycle, or
        # None. The peer stores received payload at most one byte per cycle
        # and its GTP RX cannot be stalled (see rtl/bonded_two_lane_tx.sv).
        # reorder_window: receive slots, i.e. packets in flight (power of 2).
        # credit_update: (packets, bytes, delay_cycles) CREDIT batching, or None
        # to advertise every change (see rtl/bonded_control_manager.sv).
        # rx_elastic_depth: per-lane RX byte FIFO (power of 2). A lane decoder
        # accepts nothing while it outputs a validated frame (up to 4 KB, at
        # most one byte per sys cycle shared by both lanes): the FIFO must hold
        # what the peer may send on that lane meanwhile, i.e. the packets in
        # flight behind it on the same lane.
        # rx_store_impl: RX payload store (see rtl/bonded_two_lane_rx.sv). 0:
        # frame buffer per lane and slot store. 1: a packet ring per lane,
        # written while a frame arrives and merged in packet order; a lane
        # then stalls for one cycle per frame only. Both use the same grants.
        # rx_ring: (packets, words, queue_depth) for the packet-ring store, or
        # None for the RTL defaults (reorder_window packets, a ring of
        # reorder_window x 1024 words per lane): packet grant, 32-bit words
        # per lane ring and descriptor queue depth. The byte grant is
        # 4 x words - 4 x packets, so that every packet in flight fits in one
        # lane's ring whatever its size and lane.
        # app_rx_width: 8 or 32 (packet-ring store only), the width of
        # self.source: 32-bit beats carry a 4-bit byte keep, full except on
        # the last beat of a packet.
        # tx_lane_fifo_beats: per-lane TX packet FIFO in the GTP TX clock, in
        # 32-bit beats (0 = none; 1024 holds a 4 KB packet), so that both lanes
        # stay busy with large packets (see rtl/bonded_two_lane_tx.sv).
        # lane_policy: 0 = packets alternate between the lanes, 1 = each packet
        # goes to the lane with fewer bytes sent (packet-ring receiver on the
        # peer only: the slot store's reorder window assumes alternation).
        # rx_lane_impl: RX lane front end (packet-ring store only). 0: byte
        # path (elastic FIFO, framer, demultiplexer, DATA and CONTROL
        # decoders). 1: one stall-free parser per lane, fed with the PHY words
        # and started by the K28.5 frame-start word; rx_elastic_depth is then
        # unused (see rtl/bonded_lane_rx_parser.sv).
        # tx_lane_prefetch: 1 = the lane DATA encoders send payload one byte per
        # cycle, with no dead cycle per 32-bit beat (see
        # rtl/bonded_wire_tx_lane.sv). The peer must receive with
        # rx_lane_impl=1, which never stalls; use a PROFILE_ID that says so.
        # rx_fatal_store_errors: rx_packet_error and rx_credit_error end the
        # session (see rtl/bonded_two_lane_node.sv) instead of only being
        # reported.
        if rx_store_impl not in (0, 1):
            raise ValueError("rx_store_impl must be 0 or 1")
        if app_rx_width not in (8, 32) or (app_rx_width == 32 and rx_store_impl != 1):
            raise ValueError("app_rx_width must be 8, or 32 with rx_store_impl=1")
        if rx_ring is not None:
            packets, words, depth = rx_ring
            if rx_store_impl != 1:
                raise ValueError("rx_ring applies to rx_store_impl=1 only")
            if words & (words - 1) or depth & (depth - 1) or depth < 2 * packets:
                raise ValueError("rx_ring: words and queue_depth must be powers of two, queue_depth >= 2 x packets")
        if tx_lane_fifo_beats and (tx_lane_fifo_beats < 2 or tx_lane_fifo_beats & (tx_lane_fifo_beats - 1)):
            raise ValueError("tx_lane_fifo_beats must be 0 or a power of two >= 2")
        if lane_policy not in (0, 1) or (lane_policy == 1 and rx_store_impl != 1):
            raise ValueError("lane_policy must be 0, or 1 with rx_store_impl=1")
        if rx_lane_impl not in (0, 1) or (rx_lane_impl == 1 and rx_store_impl != 1):
            raise ValueError("rx_lane_impl must be 0, or 1 with rx_store_impl=1")
        if tx_lane_prefetch not in (0, 1) or (tx_lane_prefetch == 1 and rx_lane_impl != 1):
            raise ValueError("tx_lane_prefetch must be 0, or 1 with rx_lane_impl=1 (a stall-free receiver on both peers)")
        self.sink = stream.Endpoint([
            ("data", 32), ("keep", 4), ("sop", 1), ("eop", 1),
        ])
        if app_rx_width == 8:
            self.source = stream.Endpoint([
                ("data", 8), ("sop", 1), ("eop", 1), ("packet_sequence", 32),
            ])
        else:
            self.source = stream.Endpoint([
                ("data", 32), ("keep", 4), ("sop", 1), ("eop", 1), ("packet_sequence", 32),
            ])

        self.session_active = Signal()
        self.control_fault = Signal()
        self.rx_credit_error = Signal()
        self.tx_packet_error = Signal()
        self.rx_packet_error = Signal()
        self.phy_tx_error = Signal(2)
        self.phy_rx_error = Signal(2)
        self.tx_frame_error = Signal(2)
        self.rx_frame_error = Signal(2)
        # Individual RX frame error sources, levels in mixed clock domains
        # (see rtl/bonded_two_lane_phy_word_node.sv), for diagnosis.
        self.debug_rx_error_sources = Signal(17)
        self.gtp_rx_invalid = Signal(2)
        self.lane_up = Signal(2)
        self.gtp_tx_restarts = [Signal(8), Signal(8)]
        self.gtp_rx_restarts = [Signal(8), Signal(8)]

        rtl_dir = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "rtl"))
        for filename in _BONDED_RTL:
            platform.add_source(os.path.join(rtl_dir, filename))

        if qpll is None:
            self.qpll = qpll = GTPQuadPLL(
                refclk, refclk_freq, linerate, refclk_from_fabric=True
            )

        if sys_clk is None:
            raise ValueError("sys_clk must be provided for timing constraints")

        qpll_lock_sys = Signal()
        self.specials += MultiReg(qpll.lock, qpll_lock_sys, "sys")

        gtp_channels = []
        tx_clocks, rx_clocks = [], []
        async_phy_clocks = []
        tx_resets_n, rx_resets_n = [], []
        lane_up = []
        tx_phy_valid, tx_phy_data, tx_phy_ctrl, tx_phy_ready = [], [], [], []
        rx_phy_valid, rx_phy_data, rx_phy_ctrl, rx_phy_ready = [], [], [], []

        for lane in range(2):
            pads = platform.request("sfp", lane)
            tx_pads = SimpleNamespace(p=pads.txp, n=pads.txn)
            rx_pads = SimpleNamespace(p=pads.rxp, n=pads.rxn)

            gtp = GTP(
                qpll,
                tx_pads=tx_pads,
                rx_pads=rx_pads,
                sys_clk_freq=sys_clk_freq,
                qpll_reset=(lane == 0),
                data_width=20,             # Two 8b/10b symbols per user clock.
                tx_buffer_enable=True,
                rx_buffer_enable=True,
                clock_aligner=False,       # The GTP comma aligner remains enabled.
                tx_polarity=tx_polarities[lane],
                rx_polarity=rx_polarities[lane],
            )
            tx_cd = f"bond_sfp{lane}_tx"
            rx_cd = f"bond_sfp{lane}_rx"
            gtp = ClockDomainsRenamer({"tx": tx_cd, "rx": rx_cd})(gtp)

            # The GTP user clocks are generated by each channel's TXOUTCLK
            # and RXOUTCLK. Constrain both clocks explicitly; otherwise the
            # standalone bonded target has no timing requirements for these
            # domains (the legacy GTPSoCLink helper is not instantiated).
            platform.add_period_constraint(gtp.cd_tx.clk, 1e9 / gtp.tx_clk_freq)
            platform.add_period_constraint(gtp.cd_rx.clk, 1e9 / gtp.rx_clk_freq)
            platform.add_false_path_constraints(
                gtp.cd_tx.clk, gtp.cd_rx.clk, sys_clk
            )
            async_phy_clocks.extend([gtp.cd_tx.clk, gtp.cd_rx.clk])

            gtp.add_stream_endpoints()
            tx_restart = Signal()
            rx_restart = Signal()
            _add_base_control(gtp, tx_restart, rx_restart)
            gtp.add_prbs_control()
            gtp.add_loopback_control()
            gtp.add_electrical_control()
            gtp.add_clock_cycles()
            setattr(self.submodules, f"gtp{lane}", gtp)
            gtp_channels.append(gtp)

            tx_clocks.append(ClockSignal(tx_cd))
            rx_clocks.append(ClockSignal(rx_cd))
            tx_resets_n.append(~ResetSignal(tx_cd))

            tx_phy_valid.append(Signal())
            tx_phy_data.append(Signal(16))
            tx_phy_ctrl.append(Signal(2))
            rx_phy_ready.append(Signal())
            tx_phy_ready.append(gtp.sink.ready)
            rx_phy_valid.append(gtp.source.valid)
            rx_phy_data.append(gtp.source.data)
            rx_phy_ctrl.append(gtp.source.ctrl)

            # LiteICLink exposes continuous TX/RX streams: sink.ready=1 and
            # source.valid=1. Qualify the lane in the recovered RX clock
            # (comma alignment done, no decoder error) and keep it in reset
            # in the bonded node until then.
            rx_ready_local = Signal()
            self.specials += MultiReg(gtp.rx_ready, rx_ready_local, rx_cd)
            invalid = gtp.decoders[0].invalid | gtp.decoders[1].invalid
            qualifier = ClockDomainsRenamer(rx_cd)(_RxLaneQualifier(rx_ready_local, invalid))
            setattr(self.submodules, f"gtp{lane}_rx_qualifier", qualifier)
            rx_resets_n.append(~ResetSignal(rx_cd) & qualifier.qualified)
            qualified_sys = Signal()
            self.specials += MultiReg(qualifier.qualified, qualified_sys, "sys")
            self.comb += self.gtp_rx_invalid[lane].eq(~qualified_sys)
            lane_up.append(gtp.tx_ready & gtp.rx_ready & qpll_lock_sys & qualified_sys)

            # Restart TX init if the TX user clock stops, RX init if the lane
            # does not qualify, while LiteICLink reports the channel ready.
            tx_alive = Signal(10)
            getattr(self.sync, tx_cd).__iadd__(tx_alive.eq(tx_alive + 1))
            watchdog = _GTPInitWatchdog(
                tx_ready=gtp.tx_ready, tx_toggle=tx_alive[-1],
                rx_ready=gtp.rx_ready, rx_qualified=qualified_sys,
            )
            setattr(self.submodules, f"gtp{lane}_watchdog", watchdog)
            self.comb += [
                tx_restart.eq(watchdog.tx_restart),
                rx_restart.eq(watchdog.rx_restart),
                self.gtp_tx_restarts[lane].eq(watchdog.tx_restarts),
                self.gtp_rx_restarts[lane].eq(watchdog.rx_restarts),
            ]

        # The two channels have independent TX and recovered-RX clocks.
        # Declare their inter-channel paths asynchronous as in the legacy
        # SerDes-link integration.
        platform.add_false_path_constraints(*async_phy_clocks)

        self.comb += [self.lane_up[0].eq(lane_up[0]), self.lane_up[1].eq(lane_up[1])]

        tx_ready = Signal()
        rx_valid = Signal()
        rx_data = Signal(8)
        rx_sop = Signal()
        rx_eop = Signal()
        rx_sequence = Signal(32)
        rxw_valid = Signal()
        rxw_data = Signal(32)
        rxw_keep = Signal(4)
        rxw_sop = Signal()
        rxw_eop = Signal()
        rxw_sequence = Signal(32)

        node_params = dict(
            p_DATA_WIDTH=32,
            p_KEEP_WIDTH=4,
            p_SYMBOLS_PER_WORD=2,
            p_PHY_DATA_BYTES_PER_WORD=1,
            p_PHY_RX_FIFO_DEPTH=rx_fifo_depth,
            p_TX_RATE_NUM=tx_rate[0] if tx_rate else 0,
            p_TX_RATE_DEN=tx_rate[1] if tx_rate else 1,
            p_REORDER_WINDOW=reorder_window,
            p_RX_ELASTIC_DEPTH=rx_elastic_depth,
            p_CREDIT_UPDATE_PACKETS=credit_update[0] if credit_update else 1,
            p_CREDIT_UPDATE_BYTES=credit_update[1] if credit_update else 1,
            p_CREDIT_UPDATE_DELAY_CYCLES=credit_update[2] if credit_update else 0,
            p_RX_PHY_STALLABLE=0,
            p_RX_STORE_IMPL=rx_store_impl,
            p_APP_RX_WIDTH=app_rx_width,
            **({} if rx_ring is None else dict(
                p_RX_CREDIT_PACKETS=rx_ring[0],
                p_RX_STORE_WORDS=rx_ring[1],
                p_RX_CREDIT_BYTES=4*rx_ring[1] - 4*rx_ring[0],
                p_RX_DESC_QUEUE_DEPTH=rx_ring[2],
            )),
            p_RX_FATAL_STORE_ERRORS=int(bool(rx_fatal_store_errors)),
            p_TX_LANE_FIFO_BEATS=tx_lane_fifo_beats,
            p_LANE_POLICY=lane_policy,
            p_RX_LANE_IMPL=rx_lane_impl,
            p_TX_LANE_PREFETCH=tx_lane_prefetch,
            p_LOCAL_PEER_ID=peer_id,
            p_EXPECTED_PEER_ID=expected_peer_id,
            p_SESSION_ID=session_id,
            p_PROFILE_ID=profile_id,
            p_MAX_PACKET_BYTES=max_payload,
            p_MAX_PAYLOAD=max_payload,
        )
        node_ports = dict(
            i_bond_clk=ClockSignal("sys"),
            i_bond_rst_n=~ResetSignal("sys"),
            i_lane0_up=lane_up[0],
            i_lane1_up=lane_up[1],
            i_lane0_tx_clk=tx_clocks[0],
            i_lane0_tx_rst_n=tx_resets_n[0],
            o_lane0_phy_tx_valid=tx_phy_valid[0],
            i_lane0_phy_tx_ready=tx_phy_ready[0],
            o_lane0_phy_tx_data=tx_phy_data[0],
            o_lane0_phy_tx_ctrl=tx_phy_ctrl[0],
            i_lane0_rx_clk=rx_clocks[0],
            i_lane0_rx_rst_n=rx_resets_n[0],
            i_lane0_phy_rx_valid=rx_phy_valid[0],
            o_lane0_phy_rx_ready=rx_phy_ready[0],
            i_lane0_phy_rx_data=rx_phy_data[0],
            i_lane0_phy_rx_ctrl=rx_phy_ctrl[0],
            i_lane1_tx_clk=tx_clocks[1],
            i_lane1_tx_rst_n=tx_resets_n[1],
            o_lane1_phy_tx_valid=tx_phy_valid[1],
            i_lane1_phy_tx_ready=tx_phy_ready[1],
            o_lane1_phy_tx_data=tx_phy_data[1],
            o_lane1_phy_tx_ctrl=tx_phy_ctrl[1],
            i_lane1_rx_clk=rx_clocks[1],
            i_lane1_rx_rst_n=rx_resets_n[1],
            i_lane1_phy_rx_valid=rx_phy_valid[1],
            o_lane1_phy_rx_ready=rx_phy_ready[1],
            i_lane1_phy_rx_data=rx_phy_data[1],
            i_lane1_phy_rx_ctrl=rx_phy_ctrl[1],
            i_tx_valid=self.sink.valid,
            o_tx_ready=tx_ready,
            i_tx_data=self.sink.data,
            i_tx_keep=self.sink.keep,
            i_tx_sop=self.sink.sop,
            i_tx_eop=self.sink.eop,
            o_rx_valid=rx_valid,
            i_rx_ready=self.source.ready,
            o_rx_data=rx_data,
            o_rx_sop=rx_sop,
            o_rx_eop=rx_eop,
            o_rx_packet_sequence=rx_sequence,
            o_rx_word_valid=rxw_valid,
            i_rx_word_ready=self.source.ready,
            o_rx_word_data=rxw_data,
            o_rx_word_keep=rxw_keep,
            o_rx_word_sop=rxw_sop,
            o_rx_word_eop=rxw_eop,
            o_rx_word_packet_sequence=rxw_sequence,
            o_session_active=self.session_active,
            o_control_fault=self.control_fault,
            o_rx_credit_error=self.rx_credit_error,
            o_tx_packet_error=self.tx_packet_error,
            o_rx_packet_error=self.rx_packet_error,
            o_lane0_phy_tx_error=self.phy_tx_error[0],
            o_lane1_phy_tx_error=self.phy_tx_error[1],
            o_lane0_phy_rx_error=self.phy_rx_error[0],
            o_lane1_phy_rx_error=self.phy_rx_error[1],
            o_lane0_tx_frame_error=self.tx_frame_error[0],
            o_lane1_tx_frame_error=self.tx_frame_error[1],
            o_lane0_rx_frame_error=self.rx_frame_error[0],
            o_lane1_rx_frame_error=self.rx_frame_error[1],
            o_debug_rx_error_sources=self.debug_rx_error_sources,
        )
        self.specials += Instance("bonded_two_lane_phy_word_node", **node_params, **node_ports)

        self.comb += [
            self.sink.ready.eq(tx_ready),
            self.source.valid.eq(rx_valid if app_rx_width == 8 else rxw_valid),
            self.source.data.eq(rx_data if app_rx_width == 8 else rxw_data),
            self.source.sop.eq(rx_sop if app_rx_width == 8 else rxw_sop),
            self.source.eop.eq(rx_eop if app_rx_width == 8 else rxw_eop),
            self.source.packet_sequence.eq(rx_sequence if app_rx_width == 8 else rxw_sequence),
            *([self.source.keep.eq(rxw_keep)] if app_rx_width == 32 else []),
            gtp_channels[0].sink.data.eq(tx_phy_data[0]),
            gtp_channels[0].sink.ctrl.eq(tx_phy_ctrl[0]),
            gtp_channels[0].sink.valid.eq(tx_phy_valid[0]),
            gtp_channels[1].sink.data.eq(tx_phy_data[1]),
            gtp_channels[1].sink.ctrl.eq(tx_phy_ctrl[1]),
            gtp_channels[1].sink.valid.eq(tx_phy_valid[1]),
            gtp_channels[0].source.ready.eq(rx_phy_ready[0]),
            gtp_channels[1].source.ready.eq(rx_phy_ready[1]),
        ]
