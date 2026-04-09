#!/bin/bash
# query-container-os.sh — pretty-print discovered OS info from CRD
# Usage: ./query-container-os.sh [--namespace <ns>] [--node <node>] [--distroless-only]

NAMESPACE=""
NODE_FILTER=""
DISTROLESS_ONLY=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --namespace|-n) NAMESPACE="$2"; shift 2 ;;
    --node)         NODE_FILTER="$2"; shift 2 ;;
    --distroless-only) DISTROLESS_ONLY=true; shift ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

echo "=== Container OS Discovery Results ==="
echo ""

kubectl get containerosinfos.discovery.example.com \
  -o json 2>/dev/null | python3 - <<PYEOF
import json, sys, os

data = json.load(sys.stdin)
items = data.get("items", [])

namespace_filter = os.environ.get("NS_FILTER", "")
node_filter      = os.environ.get("NODE_FILTER", "")
distroless_only  = os.environ.get("DISTROLESS_ONLY", "false") == "true"

fmt = "{:<20} {:<15} {:<20} {:<12} {:<30} {:<20} {:<10}"
print(fmt.format("NODE","NAMESPACE","POD","CONTAINER","OS","VERSION","METHOD"))
print("-" * 135)

for item in items:
    node   = item.get("spec", {}).get("nodeName", "?")
    if node_filter and node_filter not in node:
        continue
    for c in item.get("status", {}).get("containers", []):
        ns     = c.get("podNamespace", "?")
        if namespace_filter and ns != namespace_filter:
            continue
        dl = c.get("distroless", False)
        if distroless_only and not dl:
            continue
        flag = " [DISTROLESS]" if dl else ""
        print(fmt.format(
            node[:19],
            ns[:14],
            c.get("podName","?")[:19],
            c.get("containerName","?")[:19],
            c.get("osPrettyName","?")[:29],
            c.get("osVersionID","?")[:19],
            c.get("method","?")[:9],
        ) + flag)
PYEOF
NS_FILTER="$NAMESPACE" NODE_FILTER="$NODE_FILTER" DISTROLESS_ONLY="$DISTROLESS_ONLY"

echo ""
echo "Tip: kubectl get cosinfo        # short alias"
echo "     kubectl describe cosinfo <node-name>"
