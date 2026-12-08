#!/usr/bin/env python3
"""A stand-in for ops/fetch-extract in Druzhok.Fetch.WorkerTest (no sudo, no
systemd). The test copies it into a temp dir; what it does there is read from
files beside it: `mode` (how a page call behaves) and `stop` ("fail" makes
--stop exit 1). Every call appends "start <id>" or "stop <id>" to `calls`, and
a page call writes its pid to `pid.<id>`."""

import json
import os
import struct
import sys
import time

here = os.path.dirname(os.path.abspath(__file__))


def setting(name, default):
    try:
        with open(os.path.join(here, name)) as f:
            return f.read().strip() or default
    except FileNotFoundError:
        return default


def log(line):
    with open(os.path.join(here, "calls"), "a") as f:
        f.write(line + "\n")


def read_request():
    header = sys.stdin.buffer.read(4)
    (length,) = struct.unpack(">I", header)
    return json.loads(sys.stdin.buffer.read(length))


def send(raw):
    sys.stdout.buffer.write(raw)
    sys.stdout.buffer.flush()


def frame(payload):
    return struct.pack(">I", len(payload)) + payload


args = sys.argv[1:]

if len(args) == 2 and args[0] == "--stop":
    log("stop " + args[1])
    sys.exit(1 if setting("stop", "ok") == "fail" else 0)

if len(args) != 1:
    sys.exit(2)

page = args[0]
log("start " + page)
with open(os.path.join(here, "pid." + page), "w") as f:
    f.write(str(os.getpid()))

mode = setting("mode", "good")

if mode == "refuse":
    # As sudo or the helper refusing: nothing read, nothing written.
    sys.exit(1)

if mode == "no_read":
    # A unit that never starts reading: druzhok's write must not hold it up.
    time.sleep(30)
    sys.exit(0)

request = read_request()

if mode == "good":
    body = json.dumps({"title": "t", "markdown": "page " + request["url"]}).encode()
    send(frame(body))
elif mode == "bad_title":
    send(frame(json.dumps({"title": {"x": 1}, "markdown": "m"}).encode()))
elif mode == "bad_json":
    send(frame(b"{not json"))
elif mode == "crash":
    sys.exit(3)
elif mode == "crash_mid_reply":
    send(struct.pack(">I", 100) + b'{"title"')
    sys.exit(3)
elif mode == "hang":
    time.sleep(30)
elif mode == "huge":
    send(struct.pack(">I", 4 * 1024 * 1024 + 1) + b"x" * 1000)
    time.sleep(30)
elif mode == "extra":
    send(frame(b'{"title":"t","markdown":"m"}') + b"trailing")
    time.sleep(30)
elif mode == "flood":
    # A frame that never ends, sent as fast as the pipe takes it.
    try:
        send(struct.pack(">I", 4 * 1024 * 1024 - 1))
        while True:
            send(b"y" * 65536)
    except BrokenPipeError:
        pass

# The worker exits when druzhok closes stdin.
sys.stdin.buffer.read()
