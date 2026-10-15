#!/usr/bin/env python3
"""Edit-to-pixels latency: rewrite Metrics.swift saveHeight, poll simulator screenshots at ~10 Hz until the screen under the status bar changes.

usage: measure.py SOURCE_FILE UDID PID REPS SERVER_LOG [VALUE_A VALUE_B]
"""
import io
import os
import re
import statistics
import subprocess
import sys
import threading
import time

from PIL import Image, ImageChops

source, udid, pid, reps = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
server_log = sys.argv[5]
value_a = sys.argv[6] if len(sys.argv) > 6 else "70"
value_b = sys.argv[7] if len(sys.argv) > 7 else "130"
SIMCTL = ["xcrun", "simctl", "--set", "/tmp/injset"]
CROP = (0, 320, 1206, 2622)


def shot(path):
    started = time.time()
    subprocess.run(SIMCTL + ["io", udid, "screenshot", "--type=png", path], capture_output=True)
    return started, time.time()


def region(path):
    return Image.open(path).convert("RGB").crop(CROP)


def alive():
    return subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode == 0


def current_value():
    return re.search(r"saveHeight: CGFloat = (\d+)", open(source).read()).group(1)


def poll_until_change(baseline, t_edit, deadline=6.0):
    result = {}
    lock = threading.Lock()

    def worker(index):
        n = 0
        time.sleep(0.1 * index)
        while time.time() - t_edit < deadline and "hit" not in result:
            path = "/tmp/injset-measure-%d-%d.png" % (index, n)
            n += 1
            started, finished = shot(path)
            try:
                diff = ImageChops.difference(baseline, region(path)).getbbox()
            except Exception:
                diff = None
            with lock:
                if diff and "hit" not in result:
                    result["hit"] = (started, finished, diff)
            os.unlink(path) if os.path.exists(path) else None

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(3)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return result.get("hit")


def commit_ms(t_edit):
    best = None
    for line in open(server_log):
        found = re.search(r"\|(\d+)\] frame committed after refresh: D(\d+)", line)
        if found and int(found.group(2)) >= t_edit * 1000 - 5:
            best = int(found.group(2)) - t_edit * 1000
            break
    return best


rows = []
commits = []
pid_alive_start = alive()
for rep in range(reps):
    baseline_path = "/tmp/injset-measure-base.png"
    shot(baseline_path)
    baseline = region(baseline_path)
    new = value_a if current_value() == value_b else value_b
    text = open(source).read()
    text = re.sub(r"saveHeight: CGFloat = \d+", "saveHeight: CGFloat = " + new, text)
    t_edit = time.time()
    with open(source, "w") as handle:
        handle.write(text)
    hit = poll_until_change(baseline, t_edit)
    time.sleep(0.3)
    commit = commit_ms(t_edit)
    commits.append(commit)
    print("rep %d: in-app frame committed after refresh at +%s ms" % (rep, "%.0f" % commit if commit is not None else "?"), flush=True)
    if hit is None:
        rows.append((rep, new, None, None))
        print("rep %d -> %s: NO CHANGE within 6 s" % (rep, new), flush=True)
    else:
        started, finished, diff = hit
        rows.append((rep, new, (started - t_edit) * 1000, (finished - t_edit) * 1000))
        print("rep %d -> %s: first changed frame captured at +%.0f ms (capture ended +%.0f ms) diff bbox %s" % (
            rep, new, (started - t_edit) * 1000, (finished - t_edit) * 1000, diff), flush=True)
    time.sleep(1.5)

ok = [r for r in rows if r[2] is not None]
if ok:
    for label, index in (("capture start", 2), ("capture end", 3)):
        values = [r[index] for r in ok]
        print("%s ms: min %.0f median %.0f max %.0f (n=%d)" % (label, min(values), statistics.median(values), max(values), len(values)))
good = [c for c in commits if c is not None]
if good:
    print("in-app commit ms: min %.0f median %.0f max %.0f (n=%d)" % (min(good), statistics.median(good), max(good), len(good)))
print("pid %d alive before: %s after: %s" % (pid, pid_alive_start, alive()))
