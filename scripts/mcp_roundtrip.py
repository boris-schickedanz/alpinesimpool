#!/usr/bin/env python3
"""One MCP stdio round trip against `alpinesimpool mcp --daemon URL`.

Stdout of the alpinesimpool process is JSON-RPC. This script prints that stdout.
"""

import json
import subprocess
import sys
import threading


def main() -> None:
    if len(sys.argv) != 3:
        print("usage: mcp_roundtrip.py <alpinesimpool> <daemon-url>", file=sys.stderr)
        sys.exit(2)
    binary, url = sys.argv[1], sys.argv[2]
    messages = [
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"protocolVersion": "2025-11-25", "capabilities": {}},
        },
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
        {
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "pool_checkout",
                "arguments": {"owner": "mcp-smoke", "slot": "phone-17"},
            },
        },
    ]
    process = subprocess.Popen(
        [binary, "mcp", "--daemon", url],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    # A real client reads each answer before it sends more, so stdin stays open.
    watchdog = threading.Timer(30, process.kill)
    watchdog.start()
    try:
        for message in messages:
            process.stdin.write(json.dumps(message) + "\n")
            process.stdin.flush()
            if "id" not in message:
                continue
            line = process.stdout.readline()
            if not line or json.loads(line).get("id") != message["id"]:
                sys.exit(f"no answer to {message['method']}")
            sys.stdout.write(line)
        process.stdin.close()
        sys.exit(process.wait())
    finally:
        watchdog.cancel()
        process.kill()


if __name__ == "__main__":
    main()
