#!/usr/bin/env python3
"""Serves browser-call.html on 127.0.0.1 and passes commands to it, for the
Firefox call scenario (scripts/e2e-firefox-scenario.sh).

  GET  /              the page
  GET  /command       the latest command, {"n": count, "name": ...}
  POST /command/NAME  the scenario gives the page its next command
  POST /status        the page reports its state after a command
  GET  /status        the last state it reported, or null

Prints "port N" once it listens (a free port unless one is given). It runs
until it is killed. Stdlib only.
"""

import http.server
import json
import os
import sys

PAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "browser-call.html")
command = {"n": 0, "name": None}
status = b"null"


class Handler(http.server.BaseHTTPRequestHandler):
    def answer(self, body, content_type="application/json"):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/":
            with open(PAGE, "rb") as f:
                self.answer(f.read(), "text/html; charset=utf-8")
        elif self.path == "/command":
            self.answer(json.dumps(command).encode())
        elif self.path == "/status":
            self.answer(status)
        else:
            self.send_error(404)

    def do_POST(self):
        global command, status
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path == "/status":
            status = body
            self.answer(b"{}")
        elif self.path.startswith("/command/"):
            command = {"n": command["n"] + 1, "name": self.path[len("/command/"):]}
            self.answer(json.dumps(command).encode())
        else:
            self.send_error(404)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 0), Handler)
print("port %d" % server.server_address[1], flush=True)
server.serve_forever()
