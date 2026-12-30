#!/usr/bin/env python3
"""Small loopback-only event source SDK and command line client (Python 3.9+)."""
import argparse
import getpass
import http.client
import json
import os
import re
import sys
import time
import uuid


class EventHub:
    def __init__(self, token, port=47831, timeout=5):
        if not re.fullmatch(r"[a-f0-9]{64}", token):
            raise ValueError("Invalid local token")
        if not 1024 <= int(port) <= 65535:
            raise ValueError("Invalid port")
        self._token = token
        self.port = int(port)
        self.timeout = timeout

    def _call(self, path, data=None, request_id=None):
        headers = {"Authorization": "Bearer " + self._token}
        if request_id is not None:
            headers["X-Request-Id"] = str(uuid.UUID(str(request_id)))
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=self.timeout)
        try:
            if data is None:
                conn.request("GET", path, headers=headers)
            else:
                headers["Content-Type"] = "application/json"
                payload = json.dumps(data, ensure_ascii=False).encode("utf-8")
                if len(payload) > 8192:
                    raise ValueError("Event exceeds 8 KiB")
                conn.request("POST", path, body=payload, headers=headers)
            response = conn.getresponse()
            body = json.loads(response.read(8192))
            if response.status not in (200, 202):
                raise RuntimeError(f"HTTP {response.status} {body.get('error', 'unavailable')}")
            return body
        finally:
            conn.close()

    def health(self):
        return self._call("/v1/health")

    def submit(self, event_id, title, detail=""):
        """Reuse event_id on retries. Never send a decision or a desired target."""
        return self._call("/v1/events", {"id": event_id, "title": title, "detail": detail})

    def status(self, receipt_id):
        return self._call("/v1/events/" + str(uuid.UUID(receipt_id)))

    def confirm(self, title, detail):
        """Ask once for a low-risk local choice. Never infer consent from HTTP 2xx."""
        nonce = uuid.uuid4()
        start = time.monotonic()
        reply = self._call("/v1/confirmations", {"id": str(nonce), "title": title, "detail": detail})
        if reply.get("kind") != "confirmation" or reply.get("status") != "waiting":
            raise RuntimeError("Unexpected confirmation response")
        receipt = uuid.UUID(reply["id"])
        while time.monotonic() - start < 180:
            time.sleep(2)
            reply = self._call("/v1/confirmations/" + str(receipt), request_id=nonce)
            if reply.get("kind") != "confirmation" or uuid.UUID(reply["id"]) != receipt:
                raise RuntimeError("Unexpected confirmation receipt")
            if time.monotonic() - start >= 180:
                break
            if reply.get("status") != "waiting":
                return reply.get("status") == "confirmed"
        return False


def main():
    parser = argparse.ArgumentParser(description="Submit data to a local MacEventHub instance")
    parser.add_argument("--port", type=int, default=47831)
    sub = parser.add_subparsers(dest="op", required=True)
    sub.add_parser("health")
    confirm = sub.add_parser("confirm")
    confirm.add_argument("title")
    confirm.add_argument("detail")
    p = sub.add_parser("send")
    p.add_argument("id")
    p.add_argument("title")
    p.add_argument("detail", nargs="?", default="")
    sub.add_parser("status").add_argument("id")
    args = parser.parse_args()
    token = os.environ.get("HUB_TOKEN") or getpass.getpass("本机 Webhook 令牌（输入不回显） ")
    hub = EventHub(token, args.port)
    if args.op == "confirm":
        accepted = hub.confirm(args.title, args.detail)
        print(json.dumps({"confirmed": accepted}))
        return 0 if accepted else 2
    if args.op == "send":
        result = hub.submit(args.id, args.title, args.detail)
    elif args.op == "status":
        result = hub.status(args.id)
    else:
        result = hub.health()
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, KeyError, TypeError, http.client.HTTPException) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)

