"""A nix daemon that accepts every connection and never answers (sector7#598).

Usage: fake-hung-daemon.py SOCKET ACCEPTS_FILE OPEN_FILE

It listens on SOCKET, keeps every client connected without sending a byte, and
keeps two counters current in files: connections accepted so far (ACCEPTS_FILE)
and connections still open (OPEN_FILE). A client that dies closes its end, which
is how a test tells a killed nix client from one left running.
"""

import os
import selectors
import socket
import sys

path, accepts_file, open_file = sys.argv[1:4]
sel = selectors.DefaultSelector()
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(path)
srv.listen(64)
sel.register(srv, selectors.EVENT_READ)
accepts = 0
live: dict[int, socket.socket] = {}  # fd -> connection, still open


def note():
    for name, value in ((accepts_file, accepts), (open_file, len(live))):
        tmp = name + ".tmp"
        with open(tmp, "w") as f:
            f.write(f"{value}\n")
        os.replace(tmp, name)


note()
while True:
    for key, _ in sel.select():
        if key.fd == srv.fileno():
            conn, _ = srv.accept()
            accepts += 1
            live[conn.fileno()] = conn
            sel.register(conn, selectors.EVENT_READ)
        else:
            conn = live[key.fd]
            try:
                gone = not conn.recv(
                    65536
                )  # never answers; only notices the client leaving
            except OSError:  # a killed client can reset instead of closing
                gone = True
            if gone:
                sel.unregister(conn)
                del live[key.fd]
                conn.close()
        note()
