"""Run a registry client through a TLS tunnel to the Forgejo origin."""

import http.server
import os
import select
import socket
import subprocess
import sys
import threading


def main():
    canonical, origin, *command = sys.argv[1:]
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
                    print(f"Registry TLS connection to {origin} at {address[0]}:443", file=sys.stderr)
                    self.send_response(200)
                    self.end_headers()
                    upstream.settimeout(180)
                    self.connection.settimeout(180)
                    peers = {self.connection: upstream, upstream: self.connection}
                    while ready := select.select(list(peers), [], [], 180)[0]:
                        for source in ready:
                            data = source.recv(65536)
                            if not data:
                                return
                            peers[source].sendall(data)
            except OSError as error:
                print(f"Registry origin connection interrupted: {error.strerror or error}", file=sys.stderr)

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Tunnel) as proxy:
        threading.Thread(target=proxy.serve_forever, daemon=True).start()
        env = {key: value for key, value in os.environ.items()
               if key.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")}
        env["HTTP_PROXY"] = env["HTTPS_PROXY"] = f"http://127.0.0.1:{proxy.server_port}"
        try:
            return subprocess.run(command, env=env, check=False).returncode
        finally:
            proxy.shutdown()


if __name__ == "__main__":
    sys.exit(main())
