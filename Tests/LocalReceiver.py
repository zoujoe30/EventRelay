"""One-use loopback fixture for the outbound JSON contract and redirect test."""
from http.server import HTTPServer, BaseHTTPRequestHandler
import json
import sys
from pathlib import Path


class Receiver(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        self.connection.settimeout(3)
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 8192:
            self.send_error(400)
            return
        body = json.loads(self.rfile.read(size))
        if self.path == "/accept" and set(body) == {"version", "id", "title", "detail", "type"}:
            ok = (
                body["version"] == 1
                and body["id"] == self.headers.get("Idempotency-Key")
                and body["title"] == "样例"
                and body["type"] == "webhook"
            )
            self.send_response(202 if ok else 400)
        elif self.path == "/redirect":
            self.send_response(307)
            self.send_header("Location", "/unexpected")
        else:
            self.send_response(418)
        self.send_header("Content-Length", "0")
        self.end_headers()


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", 0), Receiver) as server:
        server.timeout = 6
        Path(sys.argv[1]).write_text(str(server.server_port))
        for _ in range(2):
            server.handle_request()

