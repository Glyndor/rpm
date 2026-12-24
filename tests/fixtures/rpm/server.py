#!/usr/bin/env python3
"""A stand-in for the public host of the channel, on the loopback, for scripts/publish/prove-served.sh.

  server.py ROOT PORT_FILE [--state DIR] [--named-clients]

It serves ROOT on 127.0.0.1, on the port the system picks, and writes that port to PORT_FILE. GET and HEAD serve ROOT,
and every request is appended to DIR/requests.log as `METHOD PATH`. With --state DIR, the files of DIR name what the
edge does differently; a path is relative to ROOT, and a line of a file names one path:

  stale/<path>   served instead of <path> while DIR/stale-count holds a positive number, which each such answer decrements
  stale-count    how many answers still come from stale/ (the edge that still holds the old copy)
  redirect       `<path> <location>`: the path answers 302 with Location: <location>, which is not followed
  refuse         `<path>`: the path answers 403 with an empty body
  never          `<path>`: the request is accepted and never answered
  status         `<path> <code>`: the path answers with that status and an empty body (a 500, say)
  chunked        `<path>`: the path answers 200 with Transfer-Encoding: chunked and no Content-Length, and streams
                 until the client goes away
  encoded        `<path>`: the path answers the file, gzip-compressed, with Content-Encoding: gzip

Every mode is per path and opt-in: a path with no line in these files is served as it is.

With --named-clients, a GET or HEAD whose User-Agent does not start with glyndor-rpm is answered 403 with an empty body,
because the public host refuses clients it cannot name.
"""
import gzip
import http.server
import os
import sys
import threading
import urllib.parse

AGENT = "glyndor-rpm"
root, port_file = os.path.abspath(sys.argv[1]), sys.argv[2]
state = os.path.abspath(sys.argv[sys.argv.index("--state") + 1]) if "--state" in sys.argv else None
named = "--named-clients" in sys.argv


def log(name, line):
	if state:
		with open(os.path.join(state, name), "a", encoding="utf-8") as handle:
			handle.write(line + "\n")


def lines(name):
	"""The non-empty lines of DIR/<name>; none when there is no such file."""
	if not state:
		return []
	try:
		with open(os.path.join(state, name), encoding="utf-8") as handle:
			return [line.rstrip("\n") for line in handle if line.strip()]
	except FileNotFoundError:
		return []


class Handler(http.server.SimpleHTTPRequestHandler):
	def __init__(self, *args, **kwargs):
		super().__init__(*args, directory=root, **kwargs)

	def translate_path(self, path):
		real = super().translate_path(path)
		if state:
			count_file = os.path.join(state, "stale-count")
			stale = os.path.join(state, "stale", os.path.relpath(real, root))
			if os.path.isfile(stale) and os.path.isfile(count_file):
				with open(count_file, encoding="utf-8") as handle:
					left = int(handle.read().strip() or 0)
				if left > 0:
					with open(count_file, "w", encoding="utf-8") as handle:
						handle.write(str(left - 1))
					return stale
		return real

	def empty(self, code, location=None):
		self.send_response(code)
		if location is not None:
			self.send_header("Location", location)
		self.send_header("Content-Length", "0")
		self.end_headers()

	def chunked(self):
		"""A body with no length, streamed in 64 KiB pieces until the client closes the connection."""
		self.wfile.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
			b"Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
		self.close_connection = True
		piece = b"x" * 65536
		frame = b"%x\r\n" % len(piece) + piece + b"\r\n"
		try:
			while True:
				self.wfile.write(frame)
		except OSError:
			return

	def encoded(self):
		"""The file at the path, gzip-compressed, announced as Content-Encoding: gzip."""
		with open(self.translate_path(urllib.parse.urlsplit(self.path).path), "rb") as handle:
			body = gzip.compress(handle.read())
		self.send_response(200)
		self.send_header("Content-Type", "application/octet-stream")
		self.send_header("Content-Encoding", "gzip")
		self.send_header("Content-Length", str(len(body)))
		self.end_headers()
		self.wfile.write(body)

	def admit(self, method):
		"""Logs the request; answers it here, and returns False, when the client or the state says so."""
		log("requests.log", f"{method} {self.path}")
		if named and not self.headers.get("User-Agent", "").startswith(AGENT):
			self.empty(403)
			return False
		rel = urllib.parse.urlsplit(self.path).path.lstrip("/")
		for line in lines("redirect"):
			path, _, location = line.partition(" ")
			if path == rel:
				self.empty(302, location)
				return False
		for line in lines("status"):
			path, _, code = line.partition(" ")
			if path == rel:
				self.empty(int(code))
				return False
		if rel in lines("refuse"):
			self.empty(403)
			return False
		if rel in lines("never"):
			threading.Event().wait()
		if method == "GET" and rel in lines("chunked"):
			self.chunked()
			return False
		if method == "GET" and rel in lines("encoded"):
			self.encoded()
			return False
		return True

	def do_GET(self):
		if self.admit("GET"):
			super().do_GET()

	def do_HEAD(self):
		if self.admit("HEAD"):
			super().do_HEAD()

	def log_message(self, *args):
		pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="ascii") as handle:
	handle.write(str(server.server_address[1]))
server.serve_forever()
