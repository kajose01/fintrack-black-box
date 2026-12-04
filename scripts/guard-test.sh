#!/usr/bin/env bash
# End-to-end canary guard test using REAL Istio metrics. Usage: guard-test.sh healthy|buggy
#  healthy: 90/10 route, no fault, sustained traffic     -> guard must exit 0
#  buggy:   FAIL_RATE=0.6 injected on canary (v2) pods   -> guard must exit 1, roll back, 100% to v1
# The bug is injected with an env var because :v1 and :v2 are the same image digest in this lab.
set -uo pipefail
cd "$(dirname "$0")/.."; NS=fintrack; URL=${URL:-http://localhost:30090/}; export URL
mode="${1:-}"; case "$mode" in healthy|buggy) ;; *) echo "usage: $0 healthy|buggy"; exit 2;; esac
TRAF=""
traffic() { while true; do curl -s -m 5 -o /dev/null "$URL"; sleep 0.1; done; }
cleanup() { [ -n "$TRAF" ] && kill "$TRAF" 2>/dev/null
            kubectl -n $NS set env deploy/account-service-v2 FAIL_RATE- >/dev/null 2>&1 || true; }
trap cleanup EXIT
show() { echo "  state : $(kubectl -n $NS get cm release-state -o jsonpath='{.data.status}') last_good=$(kubectl -n $NS get cm release-state -o jsonpath='{.data.last_good_image}')"
         echo "  images: v1=$(kubectl -n $NS get deploy account-service-v1 -o jsonpath='{.spec.template.spec.containers[0].image}') v2=$(kubectl -n $NS get deploy account-service-v2 -o jsonpath='{.spec.template.spec.containers[0].image}')"
         echo "  route : $(kubectl -n $NS get virtualservice account-service -o jsonpath='{.spec.http[0].route}')"; }
echo "test=$mode started $(date -u +%FT%TZ)"
echo "== setup: baseline 90/10, canary candidate fintrack/app:v2"
kubectl apply -f istio/30-routing.yaml >/dev/null
kubectl -n $NS set image deploy/account-service-v1 app=fintrack/app:v1 >/dev/null
kubectl -n $NS set image deploy/account-service-v2 app=fintrack/app:v2 >/dev/null
if [ "$mode" = buggy ]; then echo "inject: FAIL_RATE=0.6 on canary v2"; kubectl -n $NS set env deploy/account-service-v2 FAIL_RATE=0.6 >/dev/null; fi
for d in account-service-v1 account-service-v2 frontend-v1 payment-service-v1; do
  kubectl -n $NS rollout status deploy/$d --timeout=180s >/dev/null || { echo "ERROR: $d not ready"; exit 3; }; done
scripts/mark-release.sh deploying fintrack/app:v2; show
echo "== warm-up: 60s of sustained traffic so Prometheus has samples"
traffic & TRAF=$!
sleep 60
echo "== request split before guard (version read from response body)"; scripts/test-traffic.sh 100
echo "== guard (120s window, threshold 5%)"
scripts/canary-guard.sh 120 5; rc=$?
echo "guard exit=$rc"
echo "== state after guard"; show
kill "$TRAF" 2>/dev/null; TRAF=""; sleep 2
echo "== final request split"; scripts/test-traffic.sh 100
st=$(kubectl -n $NS get cm release-state -o jsonpath='{.data.status}')
res=FAIL
[ "$mode" = healthy ] && [ $rc -eq 0 ] && [ "$st" = deploying ] && res=PASS
[ "$mode" = buggy ] && [ $rc -eq 1 ] && [ "$st" = rolled-back ] && res=PASS
echo "== RESULT ($mode): $res"
echo "== restoring baseline (stable v1, 90/10, FAIL_RATE removed)"
cleanup
kubectl -n $NS set image deploy/account-service-v2 app=fintrack/app:v1 >/dev/null
scripts/mark-release.sh stable fintrack/app:v1 >/dev/null
kubectl apply -f istio/30-routing.yaml >/dev/null
[ "$res" = PASS ]
