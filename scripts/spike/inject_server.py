#!/usr/bin/env python3
"""Headless stand-in for the InjectionNext.app server side (spike).

Speaks InjectionNext's client protocol on 127.0.0.1:8887, watches source files by mtime,
recompiles a changed file with the swift-frontend command line Xcode logged (EMIT_FRONTEND_COMMAND_LINES),
links a dylib exactly like InjectionLite does, and tells the connected client to load it.

usage: inject_server.py --log-dir DD/Logs/Build --module PhotoNotes --watch FILE [FILE...]
"""
import argparse
import glob
import gzip
import os
import re
import shlex
import socket
import struct
import subprocess
import sys
import threading
import time

VERSION = 4001
CMD_LOG, CMD_LOAD, CMD_INJECT, CMD_XCODEPATH = 0, 1, 2, 3
RSP_PLATFORM, RSP_INJECTED, RSP_FAILED, RSP_TMPPATH, RSP_UNHIDE = 0, 1, 2, 3, 4
RSP_PROJECTROOT, RSP_DETAIL, RSP_BAZEL, RSP_EXECUTABLE, RSP_SCREENSHOT, RSP_TOUCH, RSP_REPLAY = 5, 6, 7, 8, 9, 10, 11
STRING_RESPONSES = {RSP_TMPPATH, RSP_PROJECTROOT, RSP_DETAIL, RSP_BAZEL, RSP_EXECUTABLE, RSP_TOUCH, RSP_REPLAY}
DROP_WITH_VALUE = {
    "-o", "-emit-dependencies-path", "-emit-const-values-path", "-emit-reference-dependencies-path",
    "-serialize-diagnostics-path", "-index-unit-output-path", "-index-store-path",
    "-supplementary-output-file-map", "-pch-output-dir", "-clang-build-session-file",
}
DROP_FLAGS = {"-index-system-modules", "-validate-clang-modules-once", "-whole-module-optimization"}
T0 = time.time()


def say(msg):
    line = "[%8.3f|%d] %s" % (time.time() - T0, int(time.time() * 1000), msg)
    print(line, flush=True)


def recv_exact(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise EOFError
        data += chunk
    return data


def read_int(sock):
    return struct.unpack("<i", recv_exact(sock, 4))[0]


def read_string(sock):
    length = read_int(sock)
    return recv_exact(sock, length).decode("utf-8")


def write_int(sock, value):
    sock.sendall(struct.pack("<i", value))


def write_string(sock, text):
    raw = text.encode("utf-8")
    write_int(sock, len(raw))
    sock.sendall(raw)


class Client:
    def __init__(self, sock):
        self.sock = sock
        self.platform = None
        self.arch = "arm64"
        self.tmp_path = None
        self.executable = None
        self.number = 0
        self.lock = threading.Lock()
        self.last_result = None
        self.result_event = threading.Event()

    def command(self, cmd, text=None):
        with self.lock:
            write_int(self.sock, cmd)
            if text is not None:
                write_string(self.sock, text)

    def serve(self, xcode_path):
        version = read_int(self.sock)
        home = read_string(self.sock)
        say("client hello version=%d home=%s" % (version, home))
        if version != VERSION:
            raise SystemExit("protocol version mismatch")
        self.command(CMD_XCODEPATH, xcode_path)
        while True:
            rsp = read_int(self.sock)
            if rsp == RSP_PLATFORM:
                self.platform = read_string(self.sock)
                self.arch = read_string(self.sock)
                say("platform=%s arch=%s" % (self.platform, self.arch))
            elif rsp in STRING_RESPONSES:
                value = read_string(self.sock)
                if rsp == RSP_TMPPATH:
                    self.tmp_path = value.rstrip("/")
                if rsp == RSP_EXECUTABLE:
                    self.executable = value
                say("response %d %s" % (rsp, value))
            elif rsp == RSP_INJECTED:
                self.last_result = "injected"
                say("client: injected")
                self.result_event.set()
            elif rsp == RSP_FAILED:
                self.last_result = "failed"
                say("client: FAILED to load")
                self.result_event.set()
            elif rsp == RSP_UNHIDE:
                say("client: unhide hint (load failed on hidden symbol)")
            elif rsp == RSP_SCREENSHOT:
                read_string(self.sock)
                recv_exact(self.sock, read_int(self.sock))
            else:
                say("unknown response %d" % rsp)
                return


class Compiler:
    def __init__(self, log_dir, module, xcode_dev):
        self.log_dir = log_dir
        self.module = module
        self.xcode_dev = xcode_dev
        self.commands = {}

    def latest_log(self):
        logs = sorted(glob.glob(os.path.join(self.log_dir, "*.xcactivitylog")), key=os.path.getmtime, reverse=True)
        return logs

    def load_commands(self):
        started = time.time()
        for log in self.latest_log():
            with gzip.open(log, "rb") as handle:
                text = handle.read().decode("utf-8", "replace").replace("\r", "\n")
            found = 0
            for line in text.split("\n"):
                if "swift-frontend" not in line or " -primary-file " not in line or " -frontend " not in line:
                    continue
                match = re.search(r"(/\S*swift-frontend) -frontend ", line)
                if not match:
                    continue
                command = line[match.start():]
                primary = re.search(r" -primary-file (\S+) ", command)
                if primary:
                    self.commands.setdefault(primary.group(1), command)
                    found += 1
            if found:
                say("parsed %s: %d compile commands in %.0f ms" % (os.path.basename(log), found, (time.time() - started) * 1000))
                return
        raise SystemExit("no frontend command lines in logs under %s (EMIT_FRONTEND_COMMAND_LINES=YES?)" % self.log_dir)

    def prepare(self, command):
        tokens = shlex.split(command)
        out, skip = [], False
        for token in tokens:
            if skip:
                skip = False
                continue
            if token in DROP_WITH_VALUE:
                skip = True
                continue
            if token in DROP_FLAGS:
                continue
            out.append(token)
        return out

    def sdk_of(self, tokens):
        for index, token in enumerate(tokens):
            if token == "-sdk":
                return tokens[index + 1]
        raise SystemExit("no -sdk in command")

    def recompile(self, source, number, tmp_dir, arch):
        if source not in self.commands:
            raise RuntimeError("no logged compile command for %s" % source)
        tokens = self.prepare(self.commands[source])
        name = os.path.splitext(os.path.basename(source))[0]
        obj = "/tmp/injspike_%s_%d.o" % (name, number)
        tokens += ["-o", obj, "-DINJECTING", "-warn-long-expression-type-checking=150"]
        started = time.time()
        proc = subprocess.run(tokens, capture_output=True, text=True)
        compile_ms = (time.time() - started) * 1000
        if proc.returncode != 0 or " error: " in proc.stderr:
            raise RuntimeError("compile failed:\n" + proc.stderr[-1500:])
        sdk = self.sdk_of(tokens)
        toolchain = self.xcode_dev + "/Toolchains/XcodeDefault.xctoolchain"
        dylib = "%s/eval_injection_%s_%d.dylib" % (tmp_dir, name, number)
        link = [
            toolchain + "/usr/bin/clang", "-arch", arch, "-Xlinker", "-dylib", "-isysroot", sdk,
            "-mios-simulator-version-min=9.0",
            "-L" + toolchain + "/usr/lib/swift/iphonesimulator",
            "-undefined", "dynamic_lookup", "-dead_strip", "-Xlinker", "-objc_abi_version", "-Xlinker", "2",
            "-Xlinker", "-interposable", "-fobjc-arc", "-fprofile-instr-generate",
            "-rpath", "/usr/lib/swift", "-rpath", toolchain + "/usr/lib/swift-5.5/iphonesimulator",
            obj, "-o", dylib,
        ]
        started = time.time()
        proc = subprocess.run(link, capture_output=True, text=True)
        link_ms = (time.time() - started) * 1000
        if proc.returncode != 0:
            raise RuntimeError("link failed:\n" + proc.stderr[-1500:])
        return dylib, compile_ms, link_ms


def refresh_loop(listener, state):
    while True:
        sock, _ = listener.accept()
        state.setdefault("refreshers", []).append(sock)
        say("refresh hook connected")
        threading.Thread(target=read_probe, args=(sock,), daemon=True).start()


def read_probe(sock):
    buffer = b""
    while True:
        try:
            chunk = sock.recv(256)
        except OSError:
            return
        if not chunk:
            return
        buffer += chunk
        while b"\n" in buffer:
            line, buffer = buffer.split(b"\n", 1)
            say("frame committed after refresh: %s" % line.decode())


def poke_refreshers(state):
    for sock in list(state.get("refreshers", [])):
        try:
            sock.sendall(b"R")
        except OSError:
            state["refreshers"].remove(sock)


def accept_loop(listener, state, xcode_path):
    while True:
        sock, _ = listener.accept()
        client = Client(sock)
        state["client"] = client

        def run(c=client):
            try:
                c.serve(xcode_path)
            except EOFError:
                say("client disconnected")
            except Exception as exc:
                say("client error %r" % exc)
            if state.get("client") is c:
                state["client"] = None

        threading.Thread(target=run, daemon=True).start()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--log-dir", required=True)
    parser.add_argument("--module", required=True)
    parser.add_argument("--xcode", default="/Applications/Xcode-27.1.0-Release.Candidate.app")
    parser.add_argument("--port", type=int, default=8887)
    parser.add_argument("--watch", nargs="+", required=True)
    args = parser.parse_args()

    compiler = Compiler(args.log_dir, args.module, args.xcode + "/Contents/Developer")
    compiler.load_commands()
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", args.port))
    listener.listen(4)
    state = {"client": None}
    threading.Thread(target=accept_loop, args=(listener, state, args.xcode), daemon=True).start()
    refresh_listener = socket.socket()
    refresh_listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    refresh_listener.bind(("127.0.0.1", args.port + 1))
    refresh_listener.listen(4)
    threading.Thread(target=refresh_loop, args=(refresh_listener, state), daemon=True).start()
    say("listening on 127.0.0.1:%d, watching %d files" % (args.port, len(args.watch)))

    mtimes = {path: os.stat(path).st_mtime_ns for path in args.watch}
    while True:
        time.sleep(0.02)
        for path in args.watch:
            current = os.stat(path).st_mtime_ns
            if current == mtimes[path]:
                continue
            mtimes[path] = current
            detected = time.time()
            client = state["client"]
            if client is None or client.tmp_path is None:
                say("changed %s but no client connected" % path)
                continue
            client.number += 1
            client.result_event.clear()
            try:
                dylib, compile_ms, link_ms = compiler.recompile(path, client.number, client.tmp_path, client.arch)
            except RuntimeError as exc:
                say("INJECT BUILD ERROR %s: %s" % (path, exc))
                continue
            client.command(CMD_LOAD, dylib)
            sent = time.time()
            say("changed %s: compile %.0f ms, link %.0f ms, sent load (%.0f ms since detect)" % (
                os.path.basename(path), compile_ms, link_ms, (sent - detected) * 1000))
            if client.result_event.wait(10):
                say("load round trip %.0f ms -> %s" % ((time.time() - sent) * 1000, client.last_result))
                if client.last_result == "injected":
                    poke_refreshers(state)
                    say("refresh poked (%.0f ms since detect)" % ((time.time() - detected) * 1000))
            else:
                say("no load answer within 10 s")


if __name__ == "__main__":
    main()
