#!/usr/bin/env python3
"""Sends a rate pattern to the node through the SDN controller.

Usage:
    terminal-rate-pattern-client.py <restconf|gnmi> <gnmi|gnoi|netconf> <pattern> [start_in_s]

    pattern     configuration:holding_us,...   or   none (stops the pattern)
    start_in_s  start time, in seconds from now. Without it, the pattern starts
                at the next pattern period.

Example:
    terminal-rate-pattern-client.py restconf gnoi 1:3990,2:2990,3:1990,4:990 1

The controller address and the node are read from ~/.quantum-sdn/config.env.
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

script_dir = os.path.dirname(os.path.abspath(__file__))
project_root = os.path.dirname(script_dir)
venv_python = os.path.join(project_root, ".venv", "bin", "python3")
if os.path.exists(venv_python) and sys.executable != venv_python:
    os.execv(venv_python, [venv_python] + sys.argv)

RESOURCE = ("/restconf/data/example-quantum-switching-terminal-service:"
            "quantum-services/rate-pattern-service")
CERTS = "/etc/onos/certs"


def load_config():
    path = os.path.expanduser("~/.quantum-sdn/config.env")
    config = {}
    if os.path.exists(path):
        with open(path) as f:
            for line in f:
                key, sep, value = line.strip().partition("=")
                if sep and not key.startswith("#"):
                    config[key] = value.strip("\"'")
    config.update(os.environ)
    return (config.get("CONTROLLER_HOST", "172.21.2.23"),
            config.get("QUANTUM_NODE_ID", "quantum-node-1"))


def send_restconf(host, node, sb, slots, start):
    sent = time.time_ns()
    body = {"target-node": node, "start-time-ns": start, "sent-time-ns": sent,
            "slot": [{"configuration": c, "holding-ns": h} for c, h in slots]}
    req = urllib.request.Request(
        "http://%s:8181%s" % (host, RESOURCE), data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json", "X-Southbound-Target": sb},
        method="POST" if slots else "DELETE")
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            reply = json.loads(resp.read())
    except urllib.error.HTTPError as e:
        reply = json.loads(e.read())
    except OSError as e:
        return False, "controller not reachable: %s" % e, {}
    reply["sent"] = sent
    return reply["status"] == "SUCCESS", reply["message"], reply


def send_gnmi(host, node, sb, slots, start):
    sys.path.insert(0, os.path.join(project_root, "proto"))
    import grpc
    import gnmi_pb2
    import gnmi_pb2_grpc

    if sb == "gnmi":  # straight to onos-config
        with open(CERTS + "/tls.cacrt", "rb") as ca, open(CERTS + "/client1.key", "rb") as key, \
                open(CERTS + "/client1.crt", "rb") as crt:
            creds = grpc.ssl_channel_credentials(ca.read(), key.read(), crt.read())
        channel = grpc.secure_channel(host + ":5150", creds, options=[
            ("grpc.ssl_target_name_override", "onos-config.opennetworking.org"),
            ("grpc.default_authority", "onos-config.opennetworking.org")])
    else:             # gNMI server of the gateway, which uses the SB adapter
        channel = grpc.insecure_channel(host + ":9339")
    try:
        grpc.channel_ready_future(channel).result(timeout=10)
    except grpc.FutureTimeoutError:
        return False, "controller not reachable by gNMI", {}
    sent = time.time_ns()  # after opening the channel

    text = "none"
    if slots:
        # onos-config ignores a value equal to the stored one, and the node reads
        # a time in the past as "start of the next period".
        stamp = start or (sent if sb == "gnmi" else 0)
        text = "%s@%d" % (",".join("%d:%.3f" % (c, h / 1000) for c, h in slots), stamp)
    request = gnmi_pb2.SetRequest(
        prefix=gnmi_pb2.Path(target=node, origin="" if sb == "gnmi" else sb),
        update=[gnmi_pb2.Update(
            path=gnmi_pb2.Path(elem=[gnmi_pb2.PathElem(name="switching"),
                                     gnmi_pb2.PathElem(name="rate-pattern")]),
            val=gnmi_pb2.TypedValue(string_val=text))])
    try:
        _, call = gnmi_pb2_grpc.gNMIStub(channel).Set.with_call(
            request, timeout=15, metadata=(("sent-time-ns", str(sent)),))
    except grpc.RpcError as e:
        return False, "%s: %s" % (e.code().name, e.details()), {}
    times = {k.replace("-", "_"): int(v) for k, v in call.trailing_metadata()
             if k.endswith("-ns")}
    times["sent"] = sent
    return True, "accepted", times


def main():
    args = [a.lower() for a in sys.argv[1:]]
    if len(args) not in (3, 4) or args[0] not in ("restconf", "gnmi") \
            or args[1] not in ("gnmi", "gnoi", "netconf"):
        sys.exit(__doc__)
    nb, sb, pattern = args[:3]
    slots = []
    if pattern != "none":
        for slot in pattern.split(","):
            configuration, holding_us = slot.split(":")
            slots.append((int(configuration), round(float(holding_us) * 1000)))
    host, node = load_config()

    send = send_restconf if nb == "restconf" else send_gnmi
    start = time.time_ns() + int(float(args[3]) * 1e9) if len(args) == 4 else 0
    ok, message, t = send(host, node, sb, slots, start)
    done = time.time_ns()
    sent = t.get("sent")

    def show(label, begin, end):
        if begin and end:
            print("    %-24s %10.3f ms" % (label, (end - begin) / 1e6))

    print("[%s] %s -> %s: %s" % ("+" if ok else "-", nb, sb, message))
    show("Terminal to controller:", sent, t.get("controller_received_time_ns"))
    show("Controller to node:", t.get("controller_received_time_ns"), t.get("received_time_ns"))
    show("Node processing:", t.get("received_time_ns"), t.get("replied_time_ns"))
    show("Total at terminal:", sent, done)
    show("Start after sending:", sent, t.get("start_time_ns"))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
