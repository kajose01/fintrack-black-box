#!/usr/bin/env bash
# Before/after evidence per failure. Usage: failure-scenarios.sh capacity|misroute|imagepull|oom|pending
# Each run applies the broken manifest, captures symptoms, applies the fix, captures recovery, and cleans up.
set -uo pipefail
cd "$(dirname "$0")/.."; NS=fintrack; URL=${URL:-http://localhost:30090/}; export URL
sec() { echo; echo "== $*"; }
events() { kubectl -n $NS describe pod "$@" | sed -n '/^Events:/,$p'; }

capacity() {
  sec "node allocatable and allocated"; kubectl describe node | sed -n '/^Allocatable:/,/^System Info:/p;/^Allocated resources:/,/^Events:/p'
  sec "live usage"; kubectl top node 2>&1 || true
}
misroute() {
  trap 'kubectl apply -f istio/30-routing.yaml >/dev/null' RETURN
  sec "BEFORE: apply broken/canary-misrouted.yaml (100% to subset v2, subset selects label v2-canary)"
  kubectl apply -f broken/canary-misrouted.yaml; sleep 10
  sec "pod labels"; kubectl -n $NS get pods -l app=account-service --show-labels
  sec "symptom: traffic"; scripts/test-traffic.sh 20
  command -v istioctl >/dev/null && { sec "istioctl analyze"; istioctl analyze -n $NS 2>&1 | head -20; }
  sec "FIX: kubectl apply -f istio/30-routing.yaml"; kubectl apply -f istio/30-routing.yaml; sleep 10
  sec "AFTER: traffic"; scripts/test-traffic.sh 30
  kubectl -n $NS get virtualservice account-service -o jsonpath='route: {.spec.http[0].route}{"\n"}'
}
imagepull() {
  trap 'kubectl -n $NS delete deploy account-service-v3 --ignore-not-found >/dev/null' RETURN
  sec "BEFORE: apply broken/imagepull-account-v3.yaml (image fintrack/app:v2.0.1-typo)"
  kubectl apply -f broken/imagepull-account-v3.yaml; sleep 40
  kubectl -n $NS get pods -l version=v3; events -l version=v3
  kubectl -n $NS rollout status deploy/account-service-v3 --timeout=140s; echo "rollout exit=$? (non-zero expected: progress deadline 120s)"
  sec "FIX: set image fintrack/app:v2 (exists on the node)"
  kubectl -n $NS set image deploy/account-service-v3 app=fintrack/app:v2
  kubectl -n $NS rollout status deploy/account-service-v3 --timeout=150s; echo "rollout exit=$?"
  sec "AFTER"; kubectl -n $NS get pods -l version=v3
  kubectl -n $NS port-forward deploy/account-service-v3 18080:8080 >/dev/null 2>&1 & PF=$!; sleep 3
  echo "response: $(curl -s -m 5 localhost:18080/ | head -c 200)"; kill $PF 2>/dev/null
}
oom() {
  trap 'kubectl delete -f broken/oom-ledger.yaml --ignore-not-found >/dev/null' RETURN
  sec "BEFORE: apply broken/oom-ledger.yaml (memory limit 64Mi, AUTO_LEAK_MB=200)"
  kubectl apply -f broken/oom-ledger.yaml; sleep 75
  kubectl -n $NS get pods -l app=ledger-service
  kubectl -n $NS get pod -l app=ledger-service -o jsonpath='{range .items[*]}{.metadata.name}{" lastReason="}{.status.containerStatuses[?(@.name=="app")].lastState.terminated.reason}{" exit="}{.status.containerStatuses[?(@.name=="app")].lastState.terminated.exitCode}{" restarts="}{.status.containerStatuses[?(@.name=="app")].restartCount}{"\n"}{end}'
  kubectl -n $NS describe pod -l app=ledger-service | sed -n '/Last State/,/Ready:/p'; events -l app=ledger-service
  sec "FIX: raise memory limit to 384Mi"
  kubectl -n $NS set resources deploy/ledger-service-v1 -c app --limits=memory=384Mi
  kubectl -n $NS rollout status deploy/ledger-service-v1 --timeout=150s; echo "rollout exit=$?"; sleep 30
  sec "AFTER"; kubectl -n $NS get pods -l app=ledger-service
  kubectl -n $NS get pod -l app=ledger-service -o jsonpath='{range .items[*]}{.metadata.name}{" restarts="}{.status.containerStatuses[?(@.name=="app")].restartCount}{"\n"}{end}'
}
pending() {
  trap 'kubectl -n $NS delete statefulset mongo-broken mongo-fixed --ignore-not-found >/dev/null; kubectl -n $NS delete pvc data-mongo-broken-0 data-mongo-broken-1 data-mongo-fixed-0 data-mongo-fixed-1 --ignore-not-found >/dev/null' RETURN
  sec "BEFORE: apply broken/mongo-pending.yaml (StorageClass fast-ssd missing; required anti-affinity)"
  kubectl apply -f broken/mongo-pending.yaml; sleep 25
  kubectl -n $NS get pvc,sts,pods | grep -E "NAME|mongo-broken"
  kubectl -n $NS describe pvc data-mongo-broken-0 | sed -n '/^Events:/,$p'; events mongo-broken-0
  echo "(mongo-broken-1 is not created while -0 is Pending: StatefulSet starts pods in order)"
  sec "FIX: delete broken set and PVC, apply fixed/mongo-fixed.yaml (local-path, preferred anti-affinity, uid 999)"
  kubectl -n $NS delete statefulset mongo-broken; kubectl -n $NS delete pvc data-mongo-broken-0 data-mongo-broken-1 --ignore-not-found
  kubectl apply -f fixed/mongo-fixed.yaml
  kubectl -n $NS rollout status statefulset/mongo-fixed --timeout=240s; echo "rollout exit=$?"
  sec "AFTER"; kubectl -n $NS get pvc,pods -o wide | grep -E "NAME|mongo-fixed"
  kubectl -n $NS exec mongo-fixed-0 -- mongosh --quiet --eval 'db.runCommand({ping:1}).ok' 2>&1 | tail -n 2
}
case "${1:-}" in capacity|misroute|imagepull|oom|pending)
  { echo "# $1 $(date -u +%FT%TZ)"; "$1"; } 2>&1 | tee "evidence/failure-$1.log" ;;
  *) echo "usage: $0 capacity|misroute|imagepull|oom|pending"; exit 2 ;;
esac
