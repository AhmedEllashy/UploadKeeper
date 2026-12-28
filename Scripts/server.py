#!/usr/bin/env python3
"""A slow local upload server for trying out UploadKeeper. Files are hashed, never saved.

    python3 Scripts/server.py --mbps 2 --fail-first 1
    python3 Scripts/server.py --lan        # also reachable from an iPhone on the same Wi-Fi

GET /log returns every upload request seen so far, as JSON. Forms are taken apart and the file inside is
hashed. With --hold-at-mb the first upload pauses there until GET /release. With --resumable it follows draft 6 of IETF resumable uploads, the version iOS 27 asks for.
"""
import argparse
import hashlib
import json
import re
import socket
import subprocess
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("--port", type=int, default=8099)
parser.add_argument("--lan", action="store_true", help="accept uploads from other devices on the network")
parser.add_argument("--mbps", type=float, default=2, help="megabytes read per second, 0 for no limit")
parser.add_argument("--fail-first", type=int, default=0, help="answer 503 to this many uploads first")
parser.add_argument("--resumable", type=int, default=0, help="1 to let uploads continue part-way")
parser.add_argument("--drop-at-mb", type=float, default=0, help="cut the first upload off at this point")
parser.add_argument("--hold-at-mb", type=float, default=0, help="pause the first upload at this point")
args = parser.parse_args()

log, lock, uploads, released = [], threading.Lock(), {}, threading.Event()
visitors, clock = set(), {}
failures_left = args.fail_first


def describe(body, content_type):
    """The hash of the file, and the text fields if it came in a form."""
    match = re.match(r"multipart/form-data; boundary=(.+)", content_type or "")
    if not match:
        return {"sha256": hashlib.sha256(body).hexdigest()}
    result = {"fields": {}}
    parts = body.split(b"--" + match[1].encode())
    if parts[0] or parts[-1] != b"--\r\n":
        return {"error": "malformed form"}
    for part in parts[1:-1]:
        head, _, value = part[2:-2].partition(b"\r\n\r\n")
        if b"filename=" in head:
            result["sha256"] = hashlib.sha256(value).hexdigest()
        else:
            result["fields"][re.search(rb'name="(.*?)"', head)[1].decode()] = value.decode()
    return result


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, status, value=None, headers=()):
        body = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        for name, text in headers:
            self.send_header(name, text)
        if status != 204:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def draft(self, *headers):
        version = self.headers.get("Upload-Draft-Interop-Version")
        return [("Upload-Draft-Interop-Version", version), *headers] if version else []

    def do_GET(self):
        if self.path == "/release":
            released.set()
        if self.path == "/hello":
            visitors.add(self.client_address[0])
        if self.path == "/adding":  # The app is about to queue a file: the speed test starts its clock.
            clock["adding"] = time.time()
        with lock:
            self.reply(200, sorted(visitors) if self.path == "/visitors" else log)

    def do_HEAD(self):
        upload = uploads.get(self.path)
        if not upload:
            return self.reply(404)
        # Stop reading the old connection before reporting how much arrived.
        upload["stopped"] = True
        try:
            upload["connection"].shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        with upload["busy"]:
            upload["stopped"] = False
            self.reply(204, headers=self.draft(("Upload-Offset", str(len(upload["body"]))),
                                               ("Upload-Complete", "?0"), ("Cache-Control", "no-store")))

    def do_PUT(self):
        upload = {"body": bytearray(), "busy": threading.Lock(), "stopped": False,
                  "type": self.headers.get("Content-Type")}
        if args.resumable and self.headers.get("Upload-Draft-Interop-Version"):
            path = f"/resume/{uuid.uuid4()}"
            uploads[path] = upload
            lines = [f"{k}: {v}" for k, v in self.draft(("Location", f"http://{self.headers['Host']}{path}"))]
            head = "\r\n".join(["HTTP/1.1 104 Upload Resumption Supported", *lines, "", ""])
            self.wfile.write(head.encode())
        self.receive(upload)

    do_POST = do_PUT

    def do_PATCH(self):
        upload = uploads.get(self.path)
        if not upload or int(self.headers["Upload-Offset"]) != len(upload["body"]):
            self.close_connection = True
            return self.reply(409 if upload else 404)
        self.receive(upload)

    def receive(self, upload):
        global failures_left
        length, body = int(self.headers.get("Content-Length", 0)), upload["body"]
        entry = {"method": self.command, "key": self.headers.get("Idempotency-Key"), "offset": len(body),
                 "expected": length, "received": 0, "status": None, "seconds": None,
                 "draft": self.headers.get("Upload-Draft-Interop-Version")}
        begin = time.time()
        entry["waited"] = round(begin - clock.get("adding", begin), 2)
        with lock:
            first = not log
            log.append(entry)
        with upload["busy"]:
            upload["connection"] = self.connection
            while entry["received"] < length:
                try:
                    chunk = self.rfile.read(min(64 * 1024, length - entry["received"]))
                except OSError:
                    chunk = b""
                body.extend(chunk)
                entry["received"] += len(chunk)
                if not chunk or (first and args.drop_at_mb and len(body) >= args.drop_at_mb * 1e6):
                    entry["status"] = "dropped"
                    self.close_connection = True
                    return
                if args.mbps:
                    time.sleep(len(chunk) / (args.mbps * 1e6))
                if first and args.hold_at_mb and len(body) >= args.hold_at_mb * 1e6:
                    while not released.wait(0.02) and not upload["stopped"]:
                        pass
        entry["seconds"] = round(time.time() - begin, 2)
        result = describe(bytes(body), upload["type"])
        entry.update(result)
        with lock:
            fail = failures_left > 0
            failures_left -= fail
        status = 503 if fail else 400 if "error" in result else 201
        self.reply(status, result, self.draft(("Upload-Complete", "?1"), ("Upload-Offset", str(len(body)))))
        entry["status"] = status

    def log_message(self, *_):
        pass


name = "127.0.0.1"
if args.lan:
    name = subprocess.run(["scutil", "--get", "LocalHostName"], capture_output=True, text=True).stdout.strip() + ".local"
print(f"Listening on http://{name}:{args.port}", flush=True)


class Server(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        if not isinstance(sys.exc_info()[1], ConnectionError):  # Lost connections are part of the tests.
            super().handle_error(request, client_address)


Server(("0.0.0.0" if args.lan else "127.0.0.1", args.port), Handler).serve_forever()
