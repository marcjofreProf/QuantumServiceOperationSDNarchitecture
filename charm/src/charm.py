#!/usr/bin/env python3
import requests
from ops.charm import CharmBase
from ops.main import main

MODULE = "example-quantum-switching-terminal-service:"
TIMEOUT = 20  # The controller answers after the node has applied the change


class QuantumTerminalCharm(CharmBase):
    def __init__(self, *args):
        super().__init__(*args)
        self.framework.observe(self.on.create_cross_connect_action, self._on_create_cross_connect)
        self.framework.observe(self.on.delete_cross_connect_action, self._on_delete_cross_connect)

    def _request(self, event, method, service, success):
        """Sends the service to the RESTCONF interface of the controller."""
        url = (f"http://{self.config['controller-ip']}:8181/restconf/data/"
               f"{MODULE}quantum-services/cross-connect-service")
        headers = {"Content-Type": "application/yang-data+json",
                   "X-Southbound-Target": event.params["southbound-protocol"]}
        try:
            response = requests.request(method, url, headers=headers, timeout=TIMEOUT,
                                        json={MODULE + "cross-connect-service": [service]})
        except requests.RequestException as e:
            event.fail(f"Connection to controller failed: {e}")
            return
        if response.ok:
            event.set_results({"status": "SUCCESS", "message": success})
        else:
            event.fail(f"RESTCONF HTTP {response.status_code}: {response.text}")

    def _on_create_cross_connect(self, event):
        service = {key: event.params[key] for key in (
            "service-id", "target-node-ip", "ingress-port", "egress-port", "admin-state")}
        self._request(event, "POST", service,
                      f"Service {service['service-id']} provisioned on {service['target-node-ip']}")

    def _on_delete_cross_connect(self, event):
        service = {key: event.params[key] for key in ("service-id", "target-node-ip")}
        self._request(event, "DELETE", service, f"Service {service['service-id']} deleted")


if __name__ == "__main__":
    main(QuantumTerminalCharm)
