#!/usr/bin/env python3
"""Update latency of a complete rate pattern, for the six protocol paths.

Usage:
    ./tests/test-rate-pattern-performance.py [trials] [pattern]

    trials    measured trials per path (default 10)
    pattern   configuration:holding_us,... (default 1:3990,2:2990,3:1990,4:990)

Each trial sends the pattern through the controller, with a start time one second
later, and reads the node until it holds the new pattern. All the times are taken
with the clock of this terminal, so they do not depend on the synchronization:

    Answer   from sending the request to the answer of the controller
    T_upd    from sending the request to reading the new pattern in the node

All the paths go through onos-config, and the answer arrives after the node has
applied the pattern. The connections remain open, and the node is always read by
gNMI. The paths are measured in turns, and the first turn is discarded. The addresses are read from ~/.quantum-sdn/config.env.
"""
import importlib.util
import os
import statistics
import sys
import time

project_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
venv_python = os.path.join(project_root, ".venv", "bin", "python3")
if os.path.exists(venv_python) and sys.executable != venv_python:
    os.execv(venv_python, [venv_python] + sys.argv)

sys.path.insert(0, os.path.join(project_root, "proto"))
import grpc
import gnmi_pb2
import gnmi_pb2_grpc

spec = importlib.util.spec_from_file_location("client", os.path.join(
    project_root, "scripts", "terminal-rate-pattern-client.py"))
client = importlib.util.module_from_spec(spec)
spec.loader.exec_module(client)

PATHS = [(nb, sb) for nb in ("restconf", "gnmi") for sb in ("gnoi", "netconf", "gnmi")]
NAMES = {"restconf": "RESTCONF", "gnmi": "gNMI", "gnoi": "gNOI", "netconf": "NETCONF"}
LEAD_NS = 1000000000    # start of the pattern after sending
TIMEOUT_NS = 5000000000
# CSV_FILE = "/tmp/rate_pattern_benchmark.csv"


def node_address():
    path = os.path.expanduser("~/.quantum-sdn/config.env")
    address = "172.21.128.254"
    if os.path.exists(path):
        with open(path) as f:
            for line in f:
                if line.startswith("QUANTUM_NODE_IP="):
                    address = line.split("=", 1)[1].strip().strip("\"'")
    return os.environ.get("QUANTUM_NODE_IP", address) + ":50051"


def trial(controller, sb, slots, node, node_stub):
    """Returns (answer_ms, update_ms, error, clock_ms)."""
    sent = time.time_ns()
    start = sent + LEAD_NS
    ok, message, _ = controller.set_switch(node, sb, "enabled", slots, start)
    answered = time.time_ns()
    if not ok:
        return None, None, message, None
    request = gnmi_pb2.GetRequest(path=[gnmi_pb2.Path(elem=[
        gnmi_pb2.PathElem(name="switching"), gnmi_pb2.PathElem(name="rate-pattern")])])
    while time.time_ns() - sent < TIMEOUT_NS:
        asked = time.time_ns()
        reply = node_stub.Get(request, timeout=5)
        now = time.time_ns()
        if reply.notification[0].update[0].val.string_val.endswith("@%d" % start):
            time.sleep(max(0, start + 200000000 - now) / 1e9)  # let the pattern start
            return (answered - sent) / 1e6, (now - sent) / 1e6, None, \
                (reply.notification[0].timestamp - (asked + now) / 2) / 1e6
        time.sleep(0.001)
    return None, None, "the node did not receive the pattern", None


def main():
    if any(a in ("-h", "--help") for a in sys.argv[1:]):
        sys.exit(__doc__)
    trials = int(sys.argv[1]) if len(sys.argv) > 1 else 10
    text = sys.argv[2] if len(sys.argv) > 2 else "1:3990,2:2990,3:1990,4:990"
    slots = [(int(s.split(":")[0]), round(float(s.split(":")[1]) * 1000))
             for s in text.split(",")]
    host, node = client.load_config()
    address = node_address()
    channel = grpc.insecure_channel(address)
    try:
        grpc.channel_ready_future(channel).result(timeout=5)
    except grpc.FutureTimeoutError:
        sys.exit("[!] ERROR: node %s not reachable" % address)
    node_stub = gnmi_pb2_grpc.gNMIStub(channel)
    try:
        controllers = {nb: client.NORTHBOUND[nb](host) for nb in client.NORTHBOUND}
    except OSError as e:
        sys.exit("[!] ERROR: controller not reachable: %s" % e)

    print("Controller %s, node %s (%s), %d trials per path" % (host, node, address, trials))
    print("Pattern %s" % text)
    results = {p: [] for p in PATHS}
    errors = {p: [] for p in PATHS}
    clock = []
    # with open(CSV_FILE, "w") as f:
    # f.write("northbound,southbound,trial,answer_ms,t_upd_ms,error\n")
    for i in range(trials + 1):
        print("\r  Turn %d/%d%s" % (i, trials, " (discarded)" if i == 0 else " " * 12),
              end="", flush=True)
        for nb, sb in PATHS:
            answer, update, error, offset = trial(controllers[nb], sb, slots, node, node_stub)
            if i == 0:
                continue
            if error:
                errors[nb, sb].append(error)
                # f.write("%s,%s,%d,,,%s\n" % (nb, sb, i, error.replace(",", ";")))
                continue
            results[nb, sb].append((answer, update))
            # f.write("%s,%s,%d,%.3f,%.3f,\n" % (nb, sb, i, answer, update))
            clock.append(offset)
    print("\n")
    row = "%-20s | %-17s | %-17s | %8s | %8s | %6s"
    head = row % ("Path", "Answer (ms)", "T_upd (ms)", "Min", "Max", "Failed")
    print(head + "\n" + "-" * len(head))
    for p in sorted(PATHS, key=lambda p: statistics.mean(r[1] for r in results[p])
                    if results[p] else float("inf")):
        name = "%s -> %s" % (NAMES[p[0]], NAMES[p[1]])
        if not results[p]:
            print(row % (name, "-", "-", "-", "-", len(errors[p])))
            continue
        cells = []
        for values in zip(*results[p]):
            sd = statistics.stdev(values) if len(values) > 1 else 0
            cells.append("%.1f +/- %.1f" % (statistics.mean(values), sd))
        update = [r[1] for r in results[p]]
        print(row % (name, cells[0], cells[1], "%.1f" % min(update),
                     "%.1f" % max(update), len(errors[p])))
    for p in PATHS:
        if errors[p]:
            print("[!] %s -> %s: %s" % (NAMES[p[0]], NAMES[p[1]], errors[p][-1]))
    if clock:
        print("\nClock of the node minus clock of the terminal: %.1f ms" % statistics.median(clock))
    # print("Trials saved in %s" % CSV_FILE)

    for sb in ("gnoi", "netconf", "gnmi"):  # stop the pattern in the three targets
        controllers["gnmi"].set_switch(node, sb, "disabled")
    sys.exit(1 if any(errors.values()) else 0)


if __name__ == "__main__":
    main()
