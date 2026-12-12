# SPDX-License-Identifier: BSD-2-Clause
"""Simulation of the Acorn bonded wrapper's GTP init watchdog."""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from migen import Signal, run_simulation

from soc2soc.bonded_acorn import _GTPInitWatchdog


class TestGTPInitWatchdog(unittest.TestCase):
    def run_wd(self, tx_toggling, rx_qualify, cycles=400):
        tx_ready, tx_toggle, rx_ready, rx_qualified = Signal(reset=1), Signal(), Signal(reset=1), Signal()
        dut = _GTPInitWatchdog(tx_ready, tx_toggle, rx_ready, rx_qualified,
                               tx_stall_cycles=50, rx_timeout_cycles=100, restart_cycles=10)
        trace = {"tx_restart": [], "rx_restart": []}

        def gen():
            for i in range(cycles):
                if tx_toggling(i):
                    yield tx_toggle.eq(~(yield tx_toggle))
                yield rx_qualified.eq(rx_qualify(i))
                trace["tx_restart"].append((yield dut.tx_restart))
                trace["rx_restart"].append((yield dut.rx_restart))
                yield
            trace["tx_restarts"] = (yield dut.tx_restarts)
            trace["rx_restarts"] = (yield dut.rx_restarts)

        run_simulation(dut, gen())
        return trace

    def test_healthy_lane_is_left_alone(self):
        t = self.run_wd(tx_toggling=lambda i: i % 8 == 0, rx_qualify=lambda i: i >= 20)
        self.assertEqual(sum(t["tx_restart"]) + sum(t["rx_restart"]), 0)
        self.assertEqual((t["tx_restarts"], t["rx_restarts"]), (0, 0))

    def test_stopped_tx_clock_restarts_tx_init(self):
        # TX clock stops at cycle 100: one restart pulse ~50 cycles later, then
        # one per stall period while it stays stopped.
        t = self.run_wd(tx_toggling=lambda i: i < 100 and i % 8 == 0, rx_qualify=lambda i: True)
        first = t["tx_restart"].index(1)
        self.assertTrue(140 <= first <= 170, first)
        self.assertEqual(t["tx_restart"][first:first + 10], [1] * 10)
        self.assertGreaterEqual(t["tx_restarts"], 2)
        self.assertEqual(t["rx_restarts"], 0)

    def test_unqualified_rx_restarts_rx_init(self):
        t = self.run_wd(tx_toggling=lambda i: i % 8 == 0, rx_qualify=lambda i: False)
        first = t["rx_restart"].index(1)
        self.assertTrue(95 <= first <= 110, first)
        self.assertEqual(t["rx_restart"][first:first + 10], [1] * 10)
        self.assertGreaterEqual(t["rx_restarts"], 2)
        self.assertEqual(t["tx_restarts"], 0)

    def test_qualification_before_timeout_prevents_restart(self):
        t = self.run_wd(tx_toggling=lambda i: i % 8 == 0, rx_qualify=lambda i: i >= 80)
        self.assertEqual(t["rx_restarts"], 0)


if __name__ == "__main__":
    unittest.main()
