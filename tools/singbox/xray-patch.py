#!/usr/bin/env python3
"""Patch an existing Xray config so its proxy outbound goes through sing-box.

Only three things change; DNS, sniffing and routing keeps working as before:
  * the outbound tagged "proxy"      -> socks 127.0.0.1:1080
  * a new outbound tagged "proxy-sg" -> socks 127.0.0.1:1081 (javdb pin)
  * the rule matching domain:javdb.com -> proxy-sg
  * leftovers of the Xray multi-node setup (node-* outbounds, test-in-* inbounds
    and their rules) are dropped

Usage:
  python xray-patch.py /path/to/config.json > config.new.json
  python xray-patch.py /path/to/config.json -o config.new.json -i   # in place
"""

import argparse
import json
import sys

PROXY_SOCKS_PORT = 1080
JAVDB_SOCKS_PORT = 1081


def socks_outbound(tag, port):
    return {
        "tag": tag,
        "protocol": "socks",
        "settings": {"servers": [{"address": "127.0.0.1", "port": port}]},
        "streamSettings": {"network": "tcp"},
    }


def patch(cfg):
    # inbounds: drop the per-node test ports
    cfg["inbounds"] = [i for i in cfg.get("inbounds", [])
                       if not str(i.get("tag", "")).startswith("test-in-")]

    kept = [o for o in cfg.get("outbounds", [])
            if not str(o.get("tag", "")).startswith("node-")
            and o.get("tag") not in ("proxy", "proxy-sg")]
    cfg["outbounds"] = [socks_outbound("proxy", PROXY_SOCKS_PORT),
                        socks_outbound("proxy-sg", JAVDB_SOCKS_PORT)] + kept

    def is_javdb(rule):
        return any("javdb" in str(d) for d in (rule.get("domain") or []))

    rules = [r for r in cfg.get("routing", {}).get("rules", [])
             if not any(str(t).startswith("test-in-") for t in r.get("inboundTag", []))
             and (is_javdb(r)
                  or not str(r.get("outboundTag", "")).startswith("node-"))]

    javdb = next((r for r in rules if is_javdb(r)), None)
    if javdb is None:
        javdb = {"type": "field", "domain": ["domain:javdb.com"]}
        # keep it ahead of the geoip fallbacks, behind the dns_inbound rules
        pos = next((i for i, r in enumerate(rules)
                    if any("geoip:cn" in str(x) for x in (r.get("ip") or []))), len(rules))
        rules.insert(pos, javdb)
    javdb["outboundTag"] = "proxy-sg"

    cfg.setdefault("routing", {})["rules"] = rules
    return cfg


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("config")
    ap.add_argument("-o", "--output", help="write here instead of stdout")
    ap.add_argument("-i", "--in-place", action="store_true")
    args = ap.parse_args()

    with open(args.config, encoding="utf-8") as fh:
        cfg = json.load(fh)
    cfg = patch(cfg)

    text = json.dumps(cfg, indent=2, ensure_ascii=False) + "\n"
    if args.in_place:
        with open(args.config, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
        print(f"patched in place: {args.config}", file=sys.stderr)
    elif args.output:
        with open(args.output, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
    else:
        sys.stdout.write(text)


if __name__ == "__main__":
    main()
