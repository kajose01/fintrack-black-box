#!/usr/bin/env bash
# Pulls recent traces from Jaeger (inside the cluster) and prints per-service span durations.
# Usage: jaeger-latency.sh [service=frontend.fintrack] [limit=50]
set -Eeuo pipefail
SVC="${1:-frontend.fintrack}"; LIM="${2:-50}"
URL="http://tracing.istio-system:80/jaeger/api/traces?service=${SVC}&limit=${LIM}&lookback=1h"
kubectl -n istio-system run jq-$RANDOM --rm -i --restart=Never --quiet --image=curlimages/curl --command -- curl -s "$URL" > /tmp/traces.json
python3 - <<'PY'
import json, statistics as st, collections
d = json.load(open("/tmp/traces.json"))["data"]
print(f"traces returned: {len(d)}")
per = collections.defaultdict(list); tot = []
for t in d:
    procs = {k: v["serviceName"] for k, v in t["processes"].items()}
    tot.append(max(s["startTime"] + s["duration"] for s in t["spans"]) - min(s["startTime"] for s in t["spans"]))
    for s in t["spans"]:
        per[procs[s["processID"]]].append(s["duration"])
def ms(x): return round(x / 1000, 1)
print(f"end-to-end ms: median={ms(st.median(tot))} max={ms(max(tot))}")
print("span duration by service (ms): count median p95 max")
for k, v in sorted(per.items(), key=lambda kv: -max(kv[1])):
    v.sort(); p95 = v[min(len(v) - 1, int(len(v) * 0.95))]
    print(f"  {k:45s} {len(v):4d} {ms(st.median(v)):8} {ms(p95):8} {ms(max(v)):8}")
PY
rm -f /tmp/traces.json
