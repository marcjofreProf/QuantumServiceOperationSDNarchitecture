#!/usr/bin/env python3
"""
Persistent gNMI client for the SDN protocol benchmark.

Reads commands from stdin, one per line:
    SET|<value>|<sb-hint>
    GET||<sb-hint>
    QUIT
and writes back either a latency in milliseconds or FAILED.

Two connection modes are supported, selected by the third CLI argument:

  mtls   -- connect to onos-config over mTLS.
  plain  -- connect to a plaintext gNMI server directly.

The third field (<sb-hint>) selects the southbound transport:
  NETCONF / gNOI  ->  sent by gNMI to the gateway on
                      ${CONTROLLER_HOST}:9339, which uses sdn-adapter.
  gNMI / empty    ->  dispatched to onos-config over the existing
                      mTLS channel (this is the original Mode 5 path).

Invocation:
    gnmi_daemon.py <host:port> <device-name> <mtls|plain> [device-ip]

Environment:
    CONTROLLER_HOST  host of the RESTCONF gateway LoadBalancer
                     (exported by the benchmark script from
                      ~/.quantum-sdn/config.env). Default: 10.0.0.2.
    GNMI_GATEWAY     host:port of the gNMI gateway. Overrides the above.
    GATEWAY_TIMEOUT  seconds per gateway call. Default: 15.
"""
import sys
import os
import time
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
PROTO_DIR = os.path.abspath(os.path.join(HERE, "..", "proto"))
if PROTO_DIR not in sys.path:
    sys.path.insert(0, PROTO_DIR)

import grpc
import gnmi_pb2 as gnmi
import gnmi_pb2_grpc as gnmi_grpc

DEBUG_LOG = "/tmp/gnmi_debug.log"

GATEWAY_HOST    = os.environ.get("CONTROLLER_HOST", "10.0.0.2")
GNMI_GATEWAY    = os.environ.get("GNMI_GATEWAY", f"{GATEWAY_HOST}:9339")
GATEWAY_TIMEOUT = float(os.environ.get("GATEWAY_TIMEOUT", "15"))


def log(msg):
    with open(DEBUG_LOG, "a") as f:
        f.write(msg + "\n")


def main():
    if len(sys.argv) < 3:
        print("FATAL|usage: gnmi_daemon.py <host:port> <device-name> <mtls|plain> [device-ip]")
        sys.stdout.flush()
        sys.exit(1)

    target   = sys.argv[1]
    device   = sys.argv[2]
    tls_mode = sys.argv[3] if len(sys.argv) > 3 else "mtls"
    device_ip = sys.argv[4] if len(sys.argv) > 4 else device
    host, port = target.split(":") if ":" in target else (target, "5150")

    log(f"daemon starting target={target} device={device} "
        f"tls_mode={tls_mode} device_ip={device_ip} gateway={GNMI_GATEWAY}")

    if tls_mode == "mtls":
        try:
            cert = open("/etc/onos/certs/client1.crt", "rb").read()
            key  = open("/etc/onos/certs/client1.key", "rb").read()
            ca   = open("/etc/onos/certs/tls.cacrt", "rb").read()
        except Exception as e:
            log(f"cert read failed: {e}")
            print(f"FATAL|cert read failed: {e}")
            sys.stdout.flush()
            sys.exit(1)

        creds = grpc.ssl_channel_credentials(
            root_certificates=ca,
            private_key=key,
            certificate_chain=cert,
        )
        options = [
            ("grpc.ssl_target_name_override", "onos-config.opennetworking.org"),
            ("grpc.default_authority",        "onos-config.opennetworking.org"),
        ]
        channel = grpc.secure_channel(f"{host}:{port}", creds, options=options)

    elif tls_mode == "plain":
        channel = grpc.insecure_channel(f"{host}:{port}")

    else:
        log(f"unknown tls_mode: {tls_mode}")
        print(f"FATAL|unknown tls_mode: {tls_mode}")
        sys.stdout.flush()
        sys.exit(1)

    try:
        grpc.channel_ready_future(channel).result(timeout=10)
        log("channel ready")
    except Exception as e:
        log(f"connect failed: {e}")
        log(traceback.format_exc())
        print(f"FATAL|connect failed: {e}")
        sys.stdout.flush()
        sys.exit(1)

    stub = gnmi_grpc.gNMIStub(channel)

    # ------------------------------------------------------------------
    # Southbound dispatch
    # ------------------------------------------------------------------

    # gNMI server of the gateway, for southbound NETCONF and gNOI.
    gateway_channel = grpc.insecure_channel(GNMI_GATEWAY)
    try:
        grpc.channel_ready_future(gateway_channel).result(timeout=10)
    except grpc.FutureTimeoutError:
        print(f"FATAL|gNMI gateway {GNMI_GATEWAY} not reachable")
        sys.stdout.flush()
        sys.exit(1)
    gateway_stub = gnmi_grpc.gNMIStub(gateway_channel)
    STATE_PATH = gnmi.Path(elem=[gnmi.PathElem(name="switching"),
                                 gnmi.PathElem(name="state")])

    def _dispatch_gnmi_set(enum_value):
        path = "/switching/state"
        elems = [gnmi.PathElem(name=x) for x in path.strip("/").split("/") if x]
        req = gnmi.SetRequest(
            prefix=gnmi.Path(target=device),
            update=[gnmi.Update(
                path=gnmi.Path(elem=elems),
                val=gnmi.TypedValue(string_val=enum_value),
            )],
        )
        stub.Set(req, timeout=15)

    def _dispatch_gnmi_get():
        elems = [gnmi.PathElem(name=x) for x in
                 "/switching/state".strip("/").split("/") if x]
        req = gnmi.GetRequest(
            prefix=gnmi.Path(target=device),
            path=[gnmi.Path(elem=elems)],
            type=gnmi.GetRequest.CONFIG,
            encoding=gnmi.Encoding.JSON_IETF,
        )
        stub.Get(req, timeout=15)

    # ------------------------------------------------------------------
    # do_set / do_get take the SB hint and route accordingly
    # ------------------------------------------------------------------

    def do_set(value, sb_hint=""):
        is_disabled = str(value).strip().lower() == "disabled"

        if sb_hint in ("NETCONF", "GNOI"):
            gateway_stub.Set(gnmi.SetRequest(
                prefix=gnmi.Path(target=device, origin=sb_hint.lower()),
                update=[gnmi.Update(path=STATE_PATH, val=gnmi.TypedValue(
                    string_val="disabled" if is_disabled else "enabled"))],
            ), timeout=GATEWAY_TIMEOUT)
            return

        # gNMI (or empty hint): route through onos-config as before.
        enum_value = "disabled" if is_disabled else "enabled"
        _dispatch_gnmi_set(enum_value)

    def do_get(sb_hint=""):
        if sb_hint in ("NETCONF", "GNOI"):
            gateway_stub.Get(gnmi.GetRequest(
                prefix=gnmi.Path(target=device, origin=sb_hint.lower()),
                path=[STATE_PATH],
            ), timeout=GATEWAY_TIMEOUT)
            return

        _dispatch_gnmi_get()

    # ------------------------------------------------------------------
    # Command loop
    # ------------------------------------------------------------------

    while True:
        line = sys.stdin.readline()
        if not line or "QUIT" in line:
            break

        parts = line.strip().split("|")
        action  = parts[0]
        raw_val = parts[1] if len(parts) > 1 else ""
        sb_hint = parts[2].strip().upper() if len(parts) > 2 else ""

        try:
            t0 = time.perf_counter()
            if action == "SET":
                do_set(raw_val, sb_hint)
            elif action == "GET":
                do_get(sb_hint)
            elapsed = int((time.perf_counter() - t0) * 1000)
            print(f"{elapsed}")
        except grpc.RpcError as e:
            log(f"action {action} gRPC error: {e.code().name}: {e.details()}")
            log(traceback.format_exc())
            print("FAILED")
        except Exception as e:
            log(f"action {action} failed: {e}")
            log(traceback.format_exc())
            print("FAILED")
        sys.stdout.flush()

    try:
        channel.close()
    except Exception:
        pass


if __name__ == "__main__":
    main()
