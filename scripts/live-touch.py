#!/usr/bin/env python3
"""Drives a live previewd session through POST /sessions/:id/touch and proves each touch by what
the running app and the picture say afterwards. Run it on the Mac against a session of the
PhotoNotes fixture: live-touch.py [--url http://127.0.0.1:4300] [--session ID]."""
import argparse
import hashlib
import json
import sys
import time
import urllib.error
import urllib.request

parser = argparse.ArgumentParser()
parser.add_argument("--url", default="http://127.0.0.1:4300")
parser.add_argument("--session")
options = parser.parse_args()
failures = []


def call(method, path, body=None, expect=None):
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(options.url + path, data=data, method=method)
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as error:
        return error.code, error.read()


def check(name, condition, detail=""):
    print(("ok   " if condition else "FAIL ") + name + (" " + detail if detail and not condition else ""))
    if not condition:
        failures.append(name)


def frame_hash(session):
    status, body = call("GET", f"/sessions/{session}/frame.jpg")
    return hashlib.md5(body).hexdigest()


def inspect(session, operation, arguments=None):
    status, body = call("POST", f"/sessions/{session}/inspect/{operation}", arguments or {})
    return json.loads(body) if status == 200 else None


def texts(node, found=None):
    found = [] if found is None else found
    if node.get("hidden") or (node.get("alpha") or 1) < 0.01:
        return found
    for value in (node.get("text"), node.get("placeholder")):
        if value:
            found.append(value)
    for child in node.get("children") or []:
        texts(child, found)
    return found


def screen_text(session):
    tree = inspect(session, "tree", {"maxDepth": 40})
    return texts(tree["root"]) if tree and "root" in tree else None


def center_of(session, wanted):
    hello = inspect(session, "hello")
    tree = inspect(session, "tree", {"maxDepth": 40})
    if not hello or not tree or "root" not in tree:
        return None

    def walk(node):
        if node.get("hidden"):
            return None
        for value in (node.get("text"), node.get("placeholder"), (node.get("accessibility") or {}).get("label")):
            if value and value.lower() == wanted.lower() and node["frame"][2] > 0:
                x, y, w, h = node["frame"]
                return ((x + w / 2) / hello["window"]["width"], (y + h / 2) / hello["window"]["height"])
        for child in node.get("children") or []:
            found = walk(child)
            if found:
                return found
        return None

    return walk(tree["root"])


def touch(session, body):
    started = time.time()
    status, answer = call("POST", f"/sessions/{session}/touch", body)
    return status, time.time() - started, answer


def until_picture_changes(session, before, limit=6.0):
    started = time.time()
    while time.time() - started < limit:
        if frame_hash(session) != before:
            return time.time() - started
        time.sleep(0.01)
    return None


def until_screen_has(session, word, limit=8.0):
    started = time.time()
    while time.time() - started < limit:
        found = screen_text(session)
        if found and any(word in line for line in found):
            return time.time() - started
        time.sleep(0.15)
    return None


session = options.session
if not session:
    status, body = call("GET", "/sessions")
    live = [s for s in json.loads(body) if s["state"] == "live"]
    if not live:
        sys.exit("no live session")
    session = live[0]["id"]

status, body = call("GET", "/status")
check("status says touch is offered", json.loads(body)["streaming"]["touch"] is True)

if (screen_text(session) or []) and "Photo Notes" not in screen_text(session):
    call("POST", f"/sessions/{session}/launch", {})
    time.sleep(3)
check("starts on the notes screen", "Photo Notes" in (screen_text(session) or []))

settings = center_of(session, "Settings")
before = frame_hash(session)
status, took, _ = touch(session, {"action": "tap", "x": settings[0], "y": settings[1]})
check("tap answers 204", status == 204, f"got {status}")
changed = until_picture_changes(session, before)
check("tap changes the picture", changed is not None)
print(f"     tap request {took * 1000:.0f} ms, first changed picture {((changed or 0) + took) * 1000:.0f} ms after sending")
check("tap on Settings opens Settings", until_screen_has(session, "Dark tiles") is not None)

before = frame_hash(session)
status, _, _ = touch(session, {"action": "swipe", "x": 0.004, "y": 0.5, "toX": 0.8, "toY": 0.5, "seconds": 0.3})
check("swipe answers 204", status == 204, f"got {status}")
check("edge swipe goes back", until_screen_has(session, "Photo Notes") is not None)

field = center_of(session, "Add a note…")
before = frame_hash(session)
status, _, _ = touch(session, {"action": "tap", "x": field[0], "y": field[1]})
changed = until_picture_changes(session, before)
check("tap on the field raises the keyboard", changed is not None)
time.sleep(1.2)

status, _, _ = touch(session, {"action": "text", "text": "Hello, World! 42"})
check("text answers 204", status == 204, f"got {status}")
check("typed text appears in the field", until_screen_has(session, "Hello, World! 42") is not None)

status, _, _ = touch(session, {"action": "key", "key": "delete"})
check("delete answers 204", status == 204, f"got {status}")
check("delete removes a character", until_screen_has(session, "Hello, World! 4") is not None and not any(
    line == "Hello, World! 42" for line in screen_text(session) or []))

status, _, _ = touch(session, {"action": "key", "key": "return"})
check("return answers 204", status == 204, f"got {status}")

before = frame_hash(session)
status, _, _ = touch(session, {"action": "button", "button": "home"})
check("home answers 204", status == 204, f"got {status}")
check("home leaves the app", until_picture_changes(session, before) is not None)
time.sleep(1)
call("POST", f"/sessions/{session}/launch", {})
time.sleep(3)

check("a position outside the picture is a 400", touch(session, {"action": "tap", "x": 1.5, "y": 0.5})[0] == 400)
check("text that is not ASCII is a 400", touch(session, {"action": "text", "text": "café"})[0] == 400)
check("an unknown key is a 400", touch(session, {"action": "key", "key": "f13"})[0] == 400)
check("an unreadable touch is a 400", call("POST", f"/sessions/{session}/touch", {"action": "dance"})[0] == 400)
check("an unknown session is a 404", call("POST", "/sessions/nope00/touch", {"action": "tap", "x": 0.5, "y": 0.5})[0] == 404)

print("failures:", failures if failures else "none")
sys.exit(1 if failures else 0)
