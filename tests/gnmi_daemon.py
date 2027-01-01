#!/usr/bin/env python3
"""
Persistent client of the SDN protocol benchmark, for RESTCONF and gNMI.

Reads commands from stdin, one per line, and writes the latency in milliseconds
or FAILED:
    SET|<enabled|disabled>|<sb>|<nb>
    GET||<sb>|<nb>
    QUIT

nb is RESTCONF (gateway, TCP 8181) or gNMI (onos-config, TCP 5150), and sb is
NETCONF, gNOI or gNMI. Both connections are opened at the start and remain open,
so that the two northbound protocols are measured in the same conditions.

Usage: gnmi_daemon.py <controller> <node>
"""
import importlib.util
import os
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEBUG_LOG = "/tmp/gnmi_debug.log"

spec = importlib.util.spec_from_file_location("client", os.path.join(
    ROOT, "scripts", "terminal-rate-pattern-client.py"))
client = importlib.util.module_from_spec(spec)
spec.loader.exec_module(client)


def reply(text):
    print(text, flush=True)


def main():
    if len(sys.argv) != 3:
        reply("FATAL|usage: gnmi_daemon.py <controller> <node>")
        sys.exit(1)
    host, node = sys.argv[1:]
    try:
        controllers = {nb: client.NORTHBOUND[nb](host) for nb in client.NORTHBOUND}
    except Exception as e:
        reply("FATAL|%s" % e)
        sys.exit(1)

    for line in sys.stdin:
        action, value, sb, nb = (line.strip().split("|") + [""] * 3)[:4]
        if action == "QUIT":
            break
        try:
            controller, sb = controllers[nb.lower()], sb.lower()
            begin = time.perf_counter()
            if action == "SET":
                ok, message, _ = controller.set_switch(node, sb, value)
                if not ok:
                    raise RuntimeError(message)
            else:
                controller.get_state(node, sb)
            reply("%d" % round((time.perf_counter() - begin) * 1000))
        except Exception as e:
            with open(DEBUG_LOG, "a") as f:
                f.write("%s -> %s %s failed: %r\n" % (nb, sb, action, e))
            reply("FAILED")


if __name__ == "__main__":
    main()
