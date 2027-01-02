#!/usr/bin/env python3
"""A small server for testing uploads from a phone on the same network.

    python3 Tools/upload_server.py                  works normally
    python3 Tools/upload_server.py --fail 0.5       answers half the uploads with error 503
    python3 Tools/upload_server.py --lose-replies 0.5   stores the file, then drops the connection
    python3 Tools/upload_server.py --slow 20        waits 20 seconds before each answer
    python3 Tools/upload_server.py --busy 60        answers 429 and asks for a 60-second wait

Stop it with Ctrl-C to test being offline. Files go to ./uploads. It has no password and no
encryption, so only run it on a network you trust.
"""
import argparse
import hashlib
import os
import random
import re
import tempfile
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PATH = re.compile(r"/chunks/([\w-]+)/([0-9a-f]{64})/(\w+\.m4a)")
LIMIT = 100_000_000


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 120

    def do_PUT(self):
        options = self.server.options
        match = PATH.fullmatch(self.path)
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            length = -1
        if not match or not 0 <= length <= LIMIT:
            self.close_connection = True
            return self.answer(400, "not a recording")
        session, expected, name = match.groups()

        # Written to a temporary file first, so an upload that is cut off never looks finished.
        folder = os.path.join(options.folder, session, expected)
        os.makedirs(options.folder, exist_ok=True)
        digest, left = hashlib.sha256(), length
        with tempfile.NamedTemporaryFile(dir=options.folder, delete=False) as file:
            while left > 0 and (data := self.rfile.read(min(left, 65536))):
                file.write(data)
                digest.update(data)
                left -= len(data)
        try:
            if left:
                self.close_connection = True
                return self.log(f"{session}/{name}: cut off, {left} bytes missing")
            time.sleep(options.slow)
            if options.busy:
                return self.answer(429, f"{session}/{name}: busy", {"Retry-After": str(options.busy)})
            if random.random() < options.fail:
                return self.answer(503, f"{session}/{name}: failed on purpose")
            if digest.hexdigest() != expected:
                return self.answer(422, f"{session}/{name}: contents don't match the hash")
            target = os.path.join(folder, name)
            repeat = os.path.exists(target)
            if not repeat:
                os.makedirs(folder, exist_ok=True)
                os.replace(file.name, target)
            what = f"{session}/{name}: " + ("already here, ignored" if repeat else f"stored, {length} bytes")
            if random.random() < options.lose_replies:
                self.close_connection = True
                return self.log(what + ", reply lost on purpose")
            self.answer(200, what, {"X-Content-SHA256": expected})
        finally:
            if os.path.exists(file.name):
                os.remove(file.name)

    def answer(self, status, what, headers={}):
        self.log(f"{status} {what}")
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log(self, text):
        print(time.strftime("%H:%M:%S"), text, flush=True)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, default=8080)
    parser.add_argument("--folder", default="uploads")
    parser.add_argument("--fail", type=float, default=0, metavar="SHARE")
    parser.add_argument("--lose-replies", type=float, default=0, metavar="SHARE")
    parser.add_argument("--slow", type=float, default=0, metavar="SECONDS")
    parser.add_argument("--busy", type=int, default=0, metavar="SECONDS")
    server = ThreadingHTTPServer(("", parser.parse_args().port), Handler)
    server.options = parser.parse_args()
    print(f"Listening on port {server.options.port}. Files go to {server.options.folder}/", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
