#!/usr/bin/env python3
"""Plan deterministic addresses for the remote macvlan deployment."""

from __future__ import annotations

import argparse
import ipaddress


def plan(interface_cidr: str, gateway: str) -> tuple[str, str, str]:
    interface = ipaddress.ip_interface(interface_cidr)
    if interface.version != 4:
        raise ValueError("macvlan auto-detection currently supports IPv4 only")
    network = interface.network
    if network.prefixlen > 29:
        raise ValueError(f"network {network} does not have enough usable addresses")

    gateway_ip = ipaddress.ip_address(gateway)
    if gateway_ip not in network:
        raise ValueError(f"gateway {gateway_ip} is outside {network}")

    first = int(network.network_address) + 1
    last = int(network.broadcast_address) - 1
    usable_count = last - first + 1
    excluded = {int(interface.ip), int(gateway_ip)}
    start = first + ((int(interface.ip) - first + 100) % usable_count)
    selected: list[int] = []
    for offset in range(usable_count):
        candidate = first + ((start - first + offset) % usable_count)
        if candidate not in excluded:
            selected.append(candidate)
            excluded.add(candidate)
            if len(selected) == 2:
                break
    if len(selected) != 2:
        raise ValueError(f"network {network} does not have two free candidate addresses")
    return str(network), str(ipaddress.ip_address(selected[0])), str(ipaddress.ip_address(selected[1]))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("interface_cidr")
    parser.add_argument("gateway")
    args = parser.parse_args()
    network, container_ip, shim_ip = plan(args.interface_cidr, args.gateway)
    print(f"{network}\t{container_ip}\t{shim_ip}")


if __name__ == "__main__":
    main()
