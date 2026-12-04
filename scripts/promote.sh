#!/usr/bin/env bash
# Progressive promotion 25% -> 50% with the guard watching, then CONVERGE:
#   stable track (account-service-v1) gets the new image, 100% traffic returns to v1, and only then last_good_image = new image.
# Invariant kept: release-state.last_good_image == image of Deployment account-service-v1 == subset v1.
# Runs only after human approval in Jenkins. GUARD_CMD is a test seam (default: scripts/canary-guard.sh).
set -Eeuo pipefail
cd "$(dirname "$0")/.."; NS=fintrack; IMAGE="${1:?image}"
GUARD="${GUARD_CMD:-scripts/canary-guard.sh}"

cur=$(kubectl -n $NS get deploy account-service-v2 -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$cur" = "$IMAGE" ] || { echo "ERROR: canary (v2) runs '$cur', not candidate '$IMAGE'" >&2; exit 1; }

for w in 25 50; do
  echo "canary weight -> ${w}%"
  kubectl -n $NS patch virtualservice account-service --type=json -p \
   "[{\"op\":\"replace\",\"path\":\"/spec/http/0/route/0/weight\",\"value\":$((100-w))},{\"op\":\"replace\",\"path\":\"/spec/http/0/route/1/weight\",\"value\":$w}]"
  "$GUARD" 60 5
done

echo "converge: stable v1 -> $IMAGE"
kubectl -n $NS set image deploy/account-service-v1 app="$IMAGE"
kubectl -n $NS rollout status deploy/account-service-v1 --timeout=180s
echo "route 100% to v1 (now running $IMAGE)"
kubectl apply -f istio/rollback-v1-only.yaml     # the stable-only route, despite the file name
scripts/mark-release.sh promoted "$IMAGE"
