#!/usr/bin/env python3
"""Sends a rate pattern to the node through the SDN controller.

Usage:
    terminal-rate-pattern-client.py <restconf|gnmi> <gnmi|gnoi|netconf> <pattern> [start_in_s]

    pattern     configuration:holding_us,...   or   none (stops the pattern)
    start_in_s  start time, in seconds from now. Without it, the pattern starts
                at the next pattern period.

Example:
    terminal-rate-pattern-client.py restconf gnoi 1:3990,2:2990,3:1990,4:990 1

All the requests reach onos-config, by the RESTCONF gateway (TCP 8181) or directly
by gNMI (TCP 5150). The southbound protocol selects the target of onos-config:
<node>, <node>-gnoi or <node>-netconf. The answer arrives after the node has applied
the pattern, and the times of the node are read afterwards.

The controller address and the node are read from ~/.quantum-sdn/config.env.
"""
import http.client
import json
import os
import sys
import time

script_dir = os.path.dirname(os.path.abspath(__file__))
project_root = os.path.dirname(script_dir)
venv_python = os.path.join(project_root, ".venv", "bin", "python3")
if os.path.exists(venv_python) and sys.executable != venv_python:
    os.execv(venv_python, [venv_python] + sys.argv)

MODULE = "example-quantum-switching-terminal-service:"
RESOURCES = "/restconf/data/" + MODULE + "quantum-services/"
SUFFIX = {"gnmi": "", "gnoi": "-gnoi", "netconf": "-netconf"}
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


class Restconf:
    """Connection to the RESTCONF gateway, which remains open."""

    def __init__(self, host):
        self.connection = http.client.HTTPConnection(host, 8181, timeout=20)
        self.connection.connect()

    def request(self, method, resource, body=None, sb="gnmi"):
        """Returns (status, body)."""
        self.connection.request(method, RESOURCES + resource, json.dumps(body or {}).encode(), {
            "Content-Type": "application/json", "X-Southbound-Target": sb})
        response = self.connection.getresponse()
        return response.status, json.loads(response.read() or b"{}")

    def set_switch(self, node, sb, state, slots=(), start=0):
        """Returns (ok, message, times of the controller)."""
        if slots:
            status, reply = self.request("POST", "rate-pattern-service", {
                "target-node": node, "start-time-ns": start,
                "slot": [{"configuration": c, "holding-ns": h} for c, h in slots]}, sb)
        else:
            status, reply = self.request("POST", "cross-connect-service", {
                "service-id": "terminal", "target-node": node, "admin-state": state.upper()}, sb)
        return status < 300, reply.get("message", reply["status"]), reply

    def get_state(self, node, sb):
        status, reply = self.request("GET", "cross-connect-service?target-node=" + node, sb=sb)
        if status != 200:
            raise RuntimeError(reply["message"])
        return reply[MODULE + "cross-connect-service"][0]["admin-state"].lower()

    def get_pattern(self, node, sb):
        status, reply = self.request("GET", "rate-pattern-service?target-node=" + node, sb=sb)
        if status != 200:
            raise RuntimeError(reply["message"])
        reply = reply[MODULE + "rate-pattern-service"]
        return reply["rate-pattern"], reply["rate-pattern-status"]


class Gnmi:
    """Channel to onos-config with mTLS, which remains open."""

    def __init__(self, host):
        sys.path.insert(0, os.path.join(project_root, "proto"))
        import grpc
        import gnmi_pb2
        import gnmi_pb2_grpc
        self.grpc, self.pb = grpc, gnmi_pb2
        with open(CERTS + "/tls.cacrt", "rb") as ca, open(CERTS + "/client1.key", "rb") as key, \
                open(CERTS + "/client1.crt", "rb") as crt:
            creds = grpc.ssl_channel_credentials(ca.read(), key.read(), crt.read())
        channel = grpc.secure_channel(host + ":5150", creds, options=[
            ("grpc.ssl_target_name_override", "onos-config.opennetworking.org"),
            ("grpc.default_authority", "onos-config.opennetworking.org")])
        try:
            grpc.channel_ready_future(channel).result(timeout=10)
        except grpc.FutureTimeoutError:
            raise OSError("onos-config not reachable by gNMI in %s:5150" % host)
        self.stub = gnmi_pb2_grpc.gNMIStub(channel)

    def _path(self, leaf, target):
        # The target goes also in the path, because onos-config only keeps the
        # path when it reads the state of a target.
        return self.pb.Path(target=target, elem=[self.pb.PathElem(name="switching"),
                                                 self.pb.PathElem(name=leaf)])

    def set_switch(self, node, sb, state, slots=(), start=0):
        """Returns (ok, message, {})."""
        target = node + SUFFIX[sb]
        text = "none"
        if slots:
            text = "%s@%d" % (",".join("%d:%.3f" % (c, h / 1000) for c, h in slots), start)
        request = self.pb.SetRequest(prefix=self.pb.Path(target=target), update=[
            self.pb.Update(path=self._path(leaf, target), val=self.pb.TypedValue(string_val=value))
            for leaf, value in (("state", state), ("rate-pattern", text))])
        # Extension 111 of onos-config: synchronous transaction
        extension = request.extension.add().registered_ext
        extension.id, extension.msg = 111, b"\x08\x01"
        try:
            self.stub.Set(request, timeout=20)
        except self.grpc.RpcError as e:
            return False, "%s: %s" % (e.code().name, e.details()), {}
        return True, "applied in the node", {}

    def _get(self, node, sb, *leaves):
        target = node + SUFFIX[sb]
        reply = self.stub.Get(self.pb.GetRequest(
            prefix=self.pb.Path(target=target), path=[self._path(leaf, target) for leaf in leaves],
            type=self.pb.GetRequest.STATE, encoding=self.pb.JSON_IETF), timeout=20)
        return [u.val for n in reply.notification for u in n.update]

    def get_state(self, node, sb):
        return self._get(node, sb, "state")[0].string_val

    def get_pattern(self, node, sb):
        text, status = self._get(node, sb, "rate-pattern", "rate-pattern-status")
        return text.string_val, json.loads(status.json_ietf_val)


NORTHBOUND = {"restconf": Restconf, "gnmi": Gnmi}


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

    try:
        controller = NORTHBOUND[nb](host)
        start = time.time_ns() + int(float(args[3]) * 1e9) if len(args) == 4 else 0
        sent = time.time_ns()
        ok, message, t = controller.set_switch(
            node, sb, "enabled" if slots else "disabled", slots, start)
        done = time.time_ns()
        text, status = controller.get_pattern(node, sb) if ok else (None, {})
    except OSError as e:
        sys.exit("[-] controller not reachable: %s" % e)
    received = int(status.get("received-time-ns", 0)) if slots else 0

    def show(label, end):
        if end:
            print("    %-26s %10.3f ms" % (label, (end - sent) / 1e6))

    print("[%s] %s -> %s: %s" % ("+" if ok else "-", nb, sb, message))
    show("Reception in controller:", t.get("controller_received_time_ns"))
    show("Reception in node:", received)
    show("Applied in node:", received and int(status["replied-time-ns"]))
    show("Answer in terminal:", done)
    show("Start of the pattern:", received and int(status["start-time-ns"]))
    if text:
        print("    Pattern in the node: %s" % text)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
