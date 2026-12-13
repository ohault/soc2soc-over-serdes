#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause
"""Debug build of the bonded Acorn target (acorn_bonded.py).

Same gateware and arguments (including --rx-store-impl and
--rx-fatal-store-errors), plus read-only CSRs:
- main_dbg_flags: node error flags that bond_status does not report
  (TX/RX frame errors, credit and packet errors, session, fault, tester error);
- main_dbg{0,1}_*: per-lane GTP word counters: TX words carrying data, TX words
  presented with valid=0, RX words carrying data, RX frame starts (K28.5 then
  data), RX words with an unexpected K symbol in position 1, last RX data word;
- main_dbg_rxerr_*: the individual RX frame error sources (17 bits, see
  RXERR_SOURCES): live levels, sticky since the last write to
  main_dbg_rxerr_clear, and those seen during the last session that dropped,
  plus main_dbg_session_drops, a count of session drops.

Run from the repository root: python3 scripts/acorn_bonded_debug.py --build ...
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from migen import Signal, Cat, If
from migen.genlib.cdc import BusSynchronizer, MultiReg
from litex.soc.interconnect.csr import CSRStatus, CSR

# Bit order of main_dbg_rxerr_* (rtl/bonded_two_lane_phy_word_node.sv).
RXERR_SOURCES = [
    "l0_phy_fault", "l1_phy_fault", "l0_framer", "l1_framer",
    "l0_data_frame", "l0_ctrl_demux", "l0_ctrl_frame", "l0_map",
    "l1_data_frame", "l1_ctrl_demux", "l1_ctrl_frame", "l1_map",
    "dup_lane_id", "l0_symbol", "l0_gearbox", "l1_symbol", "l1_gearbox",
]

import acorn_bonded


class BondedAcornDebugSoC(acorn_bonded.BondedAcornSoC):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        b = self.bonded
        self._dbg_flags = CSRStatus(10, description="tx_frame_error[2], rx_frame_error[2], rx_credit_error, tx_packet_error, rx_packet_error, session_active, control_fault, tester_error.")
        self.comb += self._dbg_flags.status.eq(Cat(
            b.tx_frame_error, b.rx_frame_error, b.rx_credit_error,
            b.tx_packet_error, b.rx_packet_error, b.session_active,
            b.control_fault, self.tester.error))
        # Individual RX frame error sources.
        n = len(RXERR_SOURCES)
        live = Signal(n)
        self.specials += MultiReg(b.debug_rx_error_sources, live)
        self._dbg_rxerr_live = CSRStatus(n, description="RX error sources, live.")
        self._dbg_rxerr_seen = CSRStatus(n, description="RX error sources seen since the last clear.")
        self._dbg_rxerr_drop = CSRStatus(n, description="RX error sources seen during the last session that dropped.")
        self._dbg_rxerr_clear = CSR()
        self._dbg_session_drops = CSRStatus(32, description="Session drops.")
        seen, acc, drop, drops, active_d = Signal(n), Signal(n), Signal(n), Signal(32), Signal()
        self.sync += [
            active_d.eq(b.session_active),
            If(self._dbg_rxerr_clear.re, seen.eq(0)).Else(seen.eq(seen | live)),
            If(b.session_active, acc.eq(acc | live)),
            If(active_d & ~b.session_active,
                drop.eq(acc | live), acc.eq(0), drops.eq(drops + 1)),
        ]
        self.comb += [
            self._dbg_rxerr_live.status.eq(live),
            self._dbg_rxerr_seen.status.eq(seen),
            self._dbg_rxerr_drop.status.eq(drop),
            self._dbg_session_drops.status.eq(drops),
        ]
        for lane in range(2):
            gtp = getattr(b, f"gtp{lane}")
            tx_cd, rx_cd = f"bond_sfp{lane}_tx", f"bond_sfp{lane}_rx"
            counters = {
                # TX words carrying at least one data symbol (frame bytes).
                "tx_data": (tx_cd, gtp.sink.ctrl != 0b11),
                # TX words presented with valid=0 (the GTP sends them anyway).
                "tx_novalid": (tx_cd, ~gtp.sink.valid),
                # RX words carrying at least one data symbol.
                "rx_data": (rx_cd, gtp.source.ctrl != 0b11),
                # RX frame-start words: K28.5 in symbol 0, data in symbol 1.
                "rx_sop": (rx_cd, (gtp.source.ctrl == 0b01) & (gtp.source.data[0:8] == 0xbc)),
                # RX words with a K symbol in position 1 other than K28.0 (malformed idle).
                "rx_oddk": (rx_cd, gtp.source.ctrl[1] & (gtp.source.data[8:16] != 0x1c)),
            }
            for name, (cd, cond) in counters.items():
                cnt = Signal(32)
                getattr(self.sync, cd).__iadd__(If(cond, cnt.eq(cnt + 1)))
                bs = BusSynchronizer(32, cd, "sys")
                self.submodules += bs
                self.comb += bs.i.eq(cnt)
                csr = CSRStatus(32, name=f"dbg{lane}_{name}")
                setattr(self, f"_dbg{lane}_{name}", csr)
                self.comb += csr.status.eq(bs.o)
            # Last RX word carrying data: {ctrl[2], data[16]}.
            last = Signal(18)
            getattr(self.sync, rx_cd).__iadd__(
                If(gtp.source.ctrl != 0b11, last.eq(Cat(gtp.source.data, gtp.source.ctrl))))
            bs = BusSynchronizer(18, rx_cd, "sys")
            self.submodules += bs
            self.comb += bs.i.eq(last)
            csr = CSRStatus(18, name=f"dbg{lane}_rx_last")
            setattr(self, f"_dbg{lane}_rx_last", csr)
            self.comb += csr.status.eq(bs.o)


acorn_bonded.BondedAcornSoC = BondedAcornDebugSoC


if __name__ == "__main__":
    acorn_bonded.main()
