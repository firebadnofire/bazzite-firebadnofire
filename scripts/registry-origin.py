"""Run a registry client through a TLS tunnel to the Forgejo origin."""

import base64
import binascii
import errno
import http.server
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import threading
from urllib.parse import quote


def relay(source, destination):
    """Pump one direction independently, preserving TCP half-closes."""
    try:
        while data := source.recv(65536):
            destination.sendall(data)
        try:
            destination.shutdown(socket.SHUT_WR)
        except OSError as error:
            if error.errno != errno.ENOTCONN:
                raise
    except OSError as error:
        print(f"Registry relay I/O error: {error}", file=sys.stderr)
        for side in (source, destination):
            try:
                side.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def redact(text):
    secrets = {os.environ.get(key, "") for key in
               ("REGISTRY_TOKEN", "GH_KEY", "COSIGN_PASSWORD", "COSIGN_PRIVATE_KEY")}
    config = Path(os.environ.get("DOCKER_CONFIG") or Path.home() / ".docker") / "config.json"
    try:
        for entry in json.loads(config.read_text()).get("auths", {}).values():
            encoded = entry.get("auth", "")
            secrets.update((encoded, entry.get("identitytoken", ""), entry.get("registrytoken", "")))
            if encoded:
                try:
                    secrets.add(base64.b64decode(encoded).decode().partition(":")[2])
                except (binascii.Error, UnicodeDecodeError):
                    pass
    except (OSError, ValueError):
        pass

    for secret in sorted((value for value in secrets if value), key=len, reverse=True):
        text = text.replace(secret, "[redacted]").replace(quote(secret, safe=""), "[redacted]")
    text = re.sub(r"(https?://)[^/\s@]+@", r"\1[redacted]@", text)
    text = re.sub(r"(https?://[^?\s\"<>]+)\?[^\s\"<>]+", r"\1?[redacted]", text)
    text = re.sub(r"(?i)\b(Bearer|Basic) [A-Za-z0-9._~+/=-]+", r"\1 [redacted]", text)
    text = re.sub(r'(?i)("(?:access_token|token|refresh_token|password|auth)"\s*:\s*)"(?:[^"\\]|\\.)*"',
                  r'\1"[redacted]"', text)
    return re.sub(r"\beyJ[\w-]+\.[\w-]+\.[\w-]+", "[redacted]", text)


def main():
    if sys.argv[1:] == ["--redact"]:
        sys.stdout.write(redact(sys.stdin.read()))
        return 0
    canonical, origin, *command = sys.argv[1:]
    signing = command[0] == "--signing"
    if signing:
        command = command[1:]
    try:
        addresses = socket.getaddrinfo(origin, 443, socket.AF_INET, socket.SOCK_STREAM)
    except socket.gaierror:
        print(f"Registry origin DNS lookup failed for {origin}", file=sys.stderr)
        return 1
    address = addresses[0][4]

    class Tunnel(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_CONNECT(self):
            if self.path != f"{canonical}:443":
                print("Registry tunnel rejected a redirect to a different host or port", file=sys.stderr)
                self.send_error(403)
                return
            try:
                with socket.create_connection(address, timeout=15) as upstream:
                    upstream.settimeout(None)
                    peer_ip, peer_port = upstream.getpeername()
                    print(f"Registry TLS peer for {canonical}: {peer_ip}:{peer_port}", file=sys.stderr)
                    self.send_response(200)
                    self.end_headers()
                    upload = threading.Thread(target=relay, args=(self.connection, upstream))
                    upload.start()
                    relay(upstream, self.connection)
                    upload.join()
            except OSError as error:
                print(f"Registry origin connection interrupted: {error.strerror or error}", file=sys.stderr)

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Tunnel) as proxy:
        threading.Thread(target=proxy.serve_forever, daemon=True).start()
        env = {key: value for key, value in os.environ.items()
               if key.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")}
        env["HTTP_PROXY"] = env["HTTPS_PROXY"] = f"http://127.0.0.1:{proxy.server_port}"
        if signing:
            env["NO_PROXY"] = "rekor.sigstore.dev,tuf-repo-cdn.sigstore.dev"
        try:
            return subprocess.run(command, env=env, check=False).returncode
        finally:
            proxy.shutdown()


if __name__ == "__main__":
    sys.exit(main())
