from __future__ import annotations

import ipaddress
import unittest

from docker.lib.network import plan


class NetworkPlanTests(unittest.TestCase):
    def test_candidates_stay_inside_non_slash_24_network(self) -> None:
        network, container, shim = plan("192.168.1.200/25", "192.168.1.129")
        parsed = ipaddress.ip_network(network)
        self.assertIn(ipaddress.ip_address(container), parsed)
        self.assertIn(ipaddress.ip_address(shim), parsed)
        self.assertEqual(len({container, shim, "192.168.1.200", "192.168.1.129"}), 4)

    def test_small_network_is_rejected(self) -> None:
        with self.assertRaisesRegex(ValueError, "enough usable addresses"):
            plan("10.0.0.1/30", "10.0.0.2")

    def test_gateway_must_be_in_network(self) -> None:
        with self.assertRaisesRegex(ValueError, "outside"):
            plan("10.0.0.10/24", "10.0.1.1")


if __name__ == "__main__":
    unittest.main()
