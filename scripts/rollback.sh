#!/usr/bin/env bash
# Invariant: release-state.last_good_image = image of the STABLE track = Deployment account-service-v1 = VirtualService subset v1.
# Rollback: stop canary traffic first, restore both deployments to last_good_image, verify, then record state.
# Fails loudly: missing state, failed rollout or mismatched routing -> non-zero exit (no silent fallback).
set -Eeuo pipefail
cd "$(dirname "$0")/.."; NS=fintrack
if [ "${1:-}" = "--if-deploying" ]; then
  st=$(kubectl -n $NS get cm release-state -o jsonpath='{.data.status}' 2>/dev/null || true)
  [ "$st" = "deploying" ] || { echo "no deploy in progress (status=${st:-none}): nothing to roll back"; exit 0; }
fi
LAST=$(kubectl -n $NS get cm release-state -o jsonpath='{.data.last_good_image}' 2>/dev/null || true)
[ -n "$LAST" ] || { echo "ERROR: release-state/last_good_image missing; refusing to guess a tag" >&2; exit 1; }

echo "ROLLBACK: stable image = $LAST"
echo "1/4 route 100% to v1";               kubectl apply -f istio/rollback-v1-only.yaml
echo "2/4 restore stable + canary images"
kubectl -n $NS set image deploy/account-service-v1 app="$LAST"
kubectl -n $NS set image deploy/account-service-v2 app="$LAST"
echo "3/4 wait for rollouts"
kubectl -n $NS rollout status deploy/account-service-v1 --timeout=120s
kubectl -n $NS rollout status deploy/account-service-v2 --timeout=120s
ready=$(kubectl -n $NS get deploy account-service-v1 -o jsonpath='{.status.availableReplicas}'); ready=${ready:-0}
[ "$ready" -ge 1 ] || { echo "ERROR: stable v1 has no available replicas; traffic has nowhere to go" >&2; exit 1; }

echo "4/4 verify and record"
v1img=$(kubectl -n $NS get deploy account-service-v1 -o jsonpath='{.spec.template.spec.containers[0].image}')
v2img=$(kubectl -n $NS get deploy account-service-v2 -o jsonpath='{.spec.template.spec.containers[0].image}')
route=$(kubectl -n $NS get virtualservice account-service -o jsonpath='{.spec.http[0].route}')
python3 - "$route" <<'PY' || { echo "ERROR: live route is not 100% v1" >&2; exit 1; }
import sys, json
r = json.loads(sys.argv[1])
sys.exit(0 if len(r) == 1 and r[0]["destination"]["subset"] == "v1" and r[0]["weight"] == 100 else 1)
PY
[ "$v1img" = "$LAST" ] && [ "$v2img" = "$LAST" ] || { echo "ERROR: deployed images differ from $LAST" >&2; exit 1; }
scripts/mark-release.sh rolled-back "$LAST"
echo "--- rollback verified ---"
echo "stored last_good_image : $LAST"
echo "v1 deployed image      : $v1img"
echo "v2 deployed image      : $v2img"
echo "active traffic         : $route"
