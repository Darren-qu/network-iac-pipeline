"""Small helpers for the fabric templates and the fabric state check."""
import ipaddress


def svi_network(address):
    """'10.10.11.1/24' -> '10.10.11.0/24'"""
    return str(ipaddress.ip_interface(address).network)


def address_of(interface):
    """'10.255.0.11/32' -> '10.255.0.11'"""
    return str(ipaddress.ip_interface(interface).ip)


class FilterModule:
    def filters(self):
        return {"svi_network": svi_network, "address_of": address_of}
