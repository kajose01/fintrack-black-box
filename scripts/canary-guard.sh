#!/usr/bin/env bash
# Watches Istio telemetry for the canary (v2).
# Exit codes: 0 = healthy | 1 = 5xx threshold exceeded, rolled back | 2 = monitoring unavailable or no data, rolled back
# Unknown is NOT healthy: query failure, empty result or too little traffic counts as "unknown".
# Usage: canary-guard.sh [seconds=120] [threshold_pct=5]
# Env:   MIN_RPS (default 0.1)  MAX_UNKNOWN consecutive unknown samples (default 3)  PROM_DEPLOY (default prometheus)
set -uo pipefail
cd "$(dirname "$0")/.."
DUR=${1:-120}; TH=${2:-5}
MIN_RPS=${MIN_RPS:-0.1}; MAX_UNKNOWN=${MAX_UNKNOWN:-3}; PROM_DEPLOY=${PROM_DEPLOY:-prometheus}

# q <promql>: prints value. rc 0 = value, rc 2 = query/transport failure, rc 3 = empty result
q() {
  local enc raw
  enc=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$1") || return 2
  raw=$(kubectl -n istio-system exec "deploy/$PROM_DEPLOY" -c prometheus-server -- \
        wget -qO- -T 5 "http://localhost:9090/api/v1/query?query=$enc" 2>/dev/null) || return 2
  printf '%s' "$raw" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(2)
if d.get("status") != "success":
    sys.exit(2)
r = d["data"]["result"]
if not r:
    sys.exit(3)
print(r[0]["value"][1])
'
}

BASE='istio_requests_total{reporter="destination",destination_service_name="account-service",destination_version="v2"'
end=$((SECONDS+DUR)); unknown=0; valid=0
while [ $SECONDS -lt $end ]; do
  reason=""; pct=""
  tot=$(q "sum(rate(${BASE}}[1m]))"); rc=$?
  if [ $rc -ne 0 ]; then
    reason="total-rate query failed or empty (rc=$rc)"
  elif ! python3 -c "import sys;sys.exit(0 if float('$tot')>=float('$MIN_RPS') else 1)"; then
    reason="traffic ${tot} req/s is below minimum ${MIN_RPS}"
  else
    bad=$(q "sum(rate(${BASE},response_code=~\"5..\"}[1m]))"); brc=$?
    if [ $brc -eq 3 ]; then bad=0; brc=0; fi          # no 5xx series while traffic exists = 0 errors
    if [ $brc -ne 0 ]; then reason="5xx query failed (rc=$brc)"
    else pct=$(python3 -c "print(round(100*float('$bad')/float('$tot'),2))"); fi
  fi

  if [ -n "$reason" ]; then
    unknown=$((unknown+1))
    echo "[$(date +%T)] UNKNOWN ($unknown/$MAX_UNKNOWN): $reason"
    if [ $unknown -ge $MAX_UNKNOWN ]; then
      echo "MONITORING UNAVAILABLE -> cannot prove canary is healthy, failing open to v1"
      scripts/rollback.sh; exit 2
    fi
  else
    unknown=0; valid=$((valid+1))
    echo "[$(date +%T)] canary v2: ${pct}% 5xx (threshold ${TH}%, ${tot} req/s)"
    if python3 -c "import sys;sys.exit(0 if float('$pct')>float('$TH') else 1)"; then
      echo "THRESHOLD EXCEEDED -> failing open to v1"; scripts/rollback.sh; exit 1
    fi
  fi
  sleep 15
done
if [ $valid -eq 0 ]; then
  echo "no valid samples in ${DUR}s -> treating as monitoring failure"; scripts/rollback.sh; exit 2
fi
echo "canary healthy for ${DUR}s ($valid valid samples)"
