#!/usr/bin/env python3
"""Generate a sing-box config for the K3 "AnyTLS downstream" setup.

Structure produced:
  inbounds   socks 127.0.0.1:1080     <- the Xray "proxy" outbound points here
             socks 127.0.0.1:1081     <- javdb pin (javdb 403s on some exits)
             http  127.0.0.1:17900+i  <- one test port per node (auto-node.sh uses these)
  outbounds  anytls-<name> ...        <- one per node in nodes.conf
             selector "auto"          <- switched at runtime through the Clash API
             direct
  route      test-in-<name> -> anytls-<name>; final -> auto

Usage:
  export ANYTLS_PASSWORD='...'            # never put the password on the command line
  python gen_config.py nodes.conf config.json [--pin javdb=singapore]

nodes.conf format (one node per line, '#' comments allowed):
  <name> <host> <port> <sni>
"""

import argparse
import json
import os
import sys

BASE_TEST_PORT = 17900


def parse_nodes(path):
    nodes = []
    with open(path, encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split()
            if len(parts) != 4:
                sys.exit(f"{path}:{lineno}: expected 'name host port sni', got: {raw.rstrip()}")
            name, host, port, sni = parts
            nodes.append({"name": name, "host": host, "port": int(port), "sni": sni})
    if not nodes:
        sys.exit(f"{path}: no nodes found")
    return nodes


def build(nodes, password, pin_name):
    inbounds = [
        {"type": "socks", "tag": "socks-in", "listen": "127.0.0.1", "listen_port": 1080},
        {"type": "socks", "tag": "socks-javdb", "listen": "127.0.0.1", "listen_port": 1081},
    ]
    outbounds = []
    rules = []

    for i, node in enumerate(nodes, 1):
        tag = f"anytls-{node['name']}"
        test_tag = f"test-{node['name']}"
        inbounds.append({
            "type": "http",
            "tag": test_tag,
            "listen": "127.0.0.1",
            "listen_port": BASE_TEST_PORT + i,
        })
        outbounds.append({
            "type": "anytls",
            "tag": tag,
            "server": node["host"],
            "server_port": node["port"],
            "password": password,
            "idle_session_check_interval": "30s",
            "idle_session_timeout": "30s",
            "tls": {"enabled": True, "server_name": node["sni"], "insecure": True},
        })
        rules.append({"inbound": [test_tag], "outbound": tag})

    # javdb pin: some exits get HTTP 403 from javdb.com, so keep it on one node
    outbounds.append({
        "type": "selector",
        "tag": "auto",
        "outbounds": [f"anytls-{n['name']}" for n in nodes],
        "default": f"anytls-{nodes[0]['name']}",
    })
    outbounds.append({"type": "direct", "tag": "direct"})

    rules.append({"inbound": ["socks-javdb"], "outbound": f"anytls-{pin_name}"})

    return {
        "log": {"level": "warn", "timestamp": True},
        "experimental": {"clash_api": {"external_controller": "127.0.0.1:9090"}},
        "inbounds": inbounds,
        "outbounds": outbounds,
        "route": {"rules": rules, "final": "auto"},
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("nodes_conf")
    ap.add_argument("out_json")
    ap.add_argument("--pin", default=None,
                    help="tag for the javdb inbound, e.g. javdb=singapore (default: first node)")
    args = ap.parse_args()

    password = os.environ.get("ANYTLS_PASSWORD")
    if not password:
        sys.exit("ANYTLS_PASSWORD is not set (export it instead of passing on the command line)")

    nodes = parse_nodes(args.nodes_conf)
    names = {n["name"] for n in nodes}

    pin_name = nodes[0]["name"]
    if args.pin:
        _, _, pin_name = args.pin.partition("=")
    if pin_name not in names:
        sys.exit(f"pin node '{pin_name}' not in {sorted(names)}")

    config = build(nodes, password, pin_name)
    with open(args.out_json, "w", encoding="utf-8", newline="\n") as fh:
        json.dump(config, fh, indent=2, ensure_ascii=False)
        fh.write("\n")

    # companion list consumed by auto-node.sh: "<name>:<test_port>" per line
    list_path = os.path.join(os.path.dirname(os.path.abspath(args.out_json)), "nodes.list")
    with open(list_path, "w", encoding="utf-8", newline="\n") as fh:
        for i, node in enumerate(nodes, 1):
            fh.write(f"{node['name']}:{BASE_TEST_PORT + i}\n")

    print(f"wrote {args.out_json} ({len(nodes)} nodes, javdb -> {pin_name})")
    print(f"wrote {list_path}")


if __name__ == "__main__":
    main()
