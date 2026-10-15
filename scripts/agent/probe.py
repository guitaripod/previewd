#!/usr/bin/env python3
import argparse
import json
import socket
import sys
import time


class Agent:
    def __init__(self, host, port, timeout=15):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.buf = b""
        self.next_id = 1

    def call(self, op, **params):
        request = {"id": self.next_id, "op": op, **params}
        self.next_id += 1
        self.sock.sendall(json.dumps(request).encode() + b"\n")
        while b"\n" not in self.buf:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("agent closed the connection")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        reply = json.loads(line)
        if reply.get("id") != request["id"]:
            raise RuntimeError("reply id mismatch: %r" % (reply.get("id"),))
        if not reply.get("ok"):
            raise RuntimeError("%s failed: %s" % (op, reply.get("error")))
        return reply

    def timed(self, op, **params):
        started = time.perf_counter()
        reply = self.call(op, **params)
        return reply, (time.perf_counter() - started) * 1000


def walk(node):
    yield node
    for child in node.get("children", []):
        yield from walk(child)


def center(node):
    x, y, w, h = node["frame"]
    return x + w / 2, y + h / 2


def find_node(root, predicate):
    return next((n for n in walk(root) if predicate(n)), None)


def short(node):
    a11y = node.get("accessibility", {})
    bits = ["%s %s" % (node["id"], node["class"]), "frame=%s" % node["frame"]]
    for key in ("text", "placeholder"):
        if node.get(key):
            bits.append("%s=%r" % (key, node[key]))
    if a11y.get("label"):
        bits.append("label=%r" % a11y["label"])
    if a11y.get("identifier"):
        bits.append("identifier=%r" % a11y["identifier"])
    if node.get("background"):
        bits.append("bg=%s" % node["background"])
    if node.get("textColor"):
        bits.append("fg=%s" % node["textColor"])
    if "controlTargets" in node:
        bits.append("controlTargets=%s" % node["controlTargets"])
    return "  ".join(bits)


def main():
    parser = argparse.ArgumentParser(description="Probe a PreviewAgent socket")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=47001)
    parser.add_argument("--find", default="SaveButton", help="class name to locate and hit-test")
    parser.add_argument("--depth", type=int, default=40, help="maxDepth for the tree op")
    parser.add_argument("--strict", action="store_true", help="audit system semantic text colors too")
    parser.add_argument("--runs", type=int, default=0, help="repeat tree and audit N times and print wall times")
    parser.add_argument("--json", action="store_true", help="dump raw replies instead of a summary")
    args = parser.parse_args()

    agent = Agent(args.host, args.port)
    print("ping:", agent.call("ping"))
    hello = agent.call("hello")
    if args.json:
        print(json.dumps(hello, indent=2))
    else:
        print("hello:", json.dumps({k: v for k, v in hello.items() if k not in ("id", "ok")}))

    tree, tree_ms = agent.timed("tree", maxDepth=args.depth)
    root = tree["root"]
    nodes = list(walk(root))
    print("tree: %d nodes, depth %d, truncated=%s (%.1f ms)" % (tree["nodeCount"], tree["depth"], tree["truncated"], tree_ms))
    if args.json:
        print(json.dumps(tree, indent=2))

    target = find_node(root, lambda n: n["class"] == args.find)
    if target:
        print("%s node:" % args.find, short(target))
        x, y = center(target)
        hit, hit_ms = agent.timed("hit", x=x, y=y)
        deepest = hit["node"]
        print("hit (%.1f, %.1f): path=%s deepest=%s (%.1f ms)" % (x, y, hit["path"], short(deepest) if deepest else None, hit_ms))
        print("  touchTarget (UIKit hitTest): %s" % hit.get("touchTarget"))
    else:
        print("no node of class %s" % args.find)

    audit, audit_ms = agent.timed("audit", strict=args.strict)
    print("audit: %d findings %s, %d nodes visited, %d system-color texts trusted (%.1f ms)" % (
        len(audit["findings"]), audit["counts"], audit["nodesVisited"], audit.get("trustedSystemColors", 0), audit_ms))
    for f in audit["findings"]:
        print("  [%s] %-12s %-8s %s %r measured=%s required=%s\n      %s" % (
            f["severity"], f["kind"], f["nodeId"], f["class"], f.get("text"), f["measured"], f["required"], f["message"]))

    if args.runs:
        for op in ("tree", "audit"):
            times = sorted(agent.timed(op, **({"maxDepth": args.depth} if op == "tree" else {}))[1] for _ in range(args.runs))
            print("%s wall ms over %d runs: min %.1f median %.1f max %.1f" % (op, args.runs, times[0], times[len(times) // 2], times[-1]))


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError) as error:
        print("probe error:", error, file=sys.stderr)
        sys.exit(1)
