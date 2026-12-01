import importlib.util
import os
from pathlib import Path
import socket
import threading
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    "registry_origin", Path(__file__).with_name("registry-origin.py")
)
origin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(origin)


class RegistryOriginTests(unittest.TestCase):
    def test_relay_moves_data_in_both_directions_under_backpressure(self):
        payload = b"upload" * 400_000
        reply = b"registry response" * 40_000
        client, local = socket.socketpair()
        upstream, registry = socket.socketpair()
        with client, local, upstream, registry:
            for sock in (client, local, upstream, registry):
                sock.settimeout(5)
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
            upload = threading.Thread(target=origin.relay, args=(local, upstream))
            download = threading.Thread(target=origin.relay, args=(upstream, local))
            upload.start()
            download.start()

            def send(sock, data):
                sock.sendall(data)
                sock.shutdown(socket.SHUT_WR)

            # Both sides start sending before the reads, so the relay must
            # keep both directions alive even with full send buffers.
            sends = [threading.Thread(target=send, args=(client, payload)),
                     threading.Thread(target=send, args=(registry, reply))]
            for worker in sends:
                worker.start()
            received = {}

            def read(sock, name):
                with sock.makefile("rb") as stream:
                    received[name] = stream.read()

            reads = [threading.Thread(target=read, args=(client, "reply")),
                     threading.Thread(target=read, args=(registry, "payload"))]
            for worker in reads:
                worker.start()
            for worker in sends + reads + [upload, download]:
                worker.join(6)
                self.assertFalse(worker.is_alive())
            self.assertEqual(received, {"reply": reply, "payload": payload})

    def test_error_redacts_credentials_and_keeps_the_http_failure(self):
        line = (
            'PUT https://user:password@registry.example/v2/path?state=secret: '
            '500 Internal Server Error\nAuthorization: Bearer sensitive-value\n'
            '{"token":"secret-value"} PAT value-to-hide'
        )
        with patch.dict(os.environ, {"REGISTRY_TOKEN": "value-to-hide"}):
            result = origin.redact(line)
        for secret in ("password", "state=secret", "sensitive-value", "secret-value", "value-to-hide"):
            self.assertNotIn(secret, result)
        self.assertIn("500 Internal Server Error", result)
        self.assertIn("/v2/path", result)


if __name__ == "__main__":
    unittest.main()
