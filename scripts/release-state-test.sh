#!/usr/bin/env bash
# Verifies release-state transitions: failed deployment, promotion, rollback, missing state.
# NOTE: the canary guard is stubbed here (GUARD_CMD) to test STATE LOGIC only. The real guard is tested separately.
# Scales v1/v2 to 1 replica for the test and restores the original replica counts on exit.
set -uo pipefail
cd "$(dirname "$0")/.."; NS=fintrack
OLD=${OLD_IMAGE:-fintrack/app:v1}; NEW=${NEW_IMAGE:-fintrack/app:v2}; FAILS=0
cm()  { kubectl -n $NS get cm release-state -o jsonpath="{.data.$1}" 2>/dev/null; }
img() { kubectl -n $NS get deploy "$1" -o jsonpath='{.spec.template.spec.containers[0].image}'; }
rsum(){ kubectl -n $NS get virtualservice account-service -o jsonpath='{.spec.http[0].route}' \
        | python3 -c "import sys,json;print(' '.join('%s=%s'%(x['destination']['subset'],x.get('weight',0)) for x in json.load(sys.stdin)))"; }
show(){ echo "  state=$(cm status) candidate=$(cm candidate_image) last_good=$(cm last_good_image)"
        echo "  v1 image=$(img account-service-v1)  v2 image=$(img account-service-v2)  route: $(rsum)"; }
expect(){ if [ "$2" = "$3" ]; then echo "  PASS $1 ($2)"; else echo "  FAIL $1: got '$2', expected '$3'"; FAILS=$((FAILS+1)); fi; }
wait_ready(){ for d in v1 v2; do kubectl -n $NS rollout status deploy/account-service-$d --timeout=180s >/dev/null || { echo "  FAIL rollout $d"; FAILS=$((FAILS+1)); }; done; }
R1=$(kubectl -n $NS get deploy account-service-v1 -o jsonpath='{.spec.replicas}')
R2=$(kubectl -n $NS get deploy account-service-v2 -o jsonpath='{.spec.replicas}')
cleanup(){ echo "== restoring replicas (v1=$R1 v2=$R2)"; kubectl -n $NS scale deploy/account-service-v1 --replicas="$R1" >/dev/null
           kubectl -n $NS scale deploy/account-service-v2 --replicas="$R2" >/dev/null; }
trap cleanup EXIT
echo "test started $(date -u +%FT%TZ)  OLD=$OLD NEW=$NEW"

echo "== T0 baseline: stable on OLD, 90/10 route"
kubectl apply -f istio/30-routing.yaml >/dev/null
kubectl -n $NS set image deploy/account-service-v1 app="$OLD" >/dev/null
kubectl -n $NS set image deploy/account-service-v2 app="$OLD" >/dev/null
kubectl -n $NS scale deploy/account-service-v1 deploy/account-service-v2 --replicas=1 >/dev/null
wait_ready; scripts/mark-release.sh stable "$OLD" >/dev/null; show
expect "T0 last_good" "$(cm last_good_image)" "$OLD"; expect "T0 route" "$(rsum)" "v1=90 v2=10"

echo "== T1 FAILED DEPLOYMENT: candidate deployed, guard fails, pipeline post{failure} rolls back"
kubectl -n $NS set image deploy/account-service-v2 app="$NEW" >/dev/null; wait_ready
scripts/mark-release.sh deploying "$NEW" >/dev/null; show
expect "T1 state while deploying" "$(cm status)" "deploying"; expect "T1 last_good unchanged" "$(cm last_good_image)" "$OLD"
GUARD_CMD=false scripts/promote.sh "$NEW" >/dev/null 2>&1; echo "  promote exit=$? (non-zero expected, stub guard failed)"
scripts/rollback.sh --if-deploying >/dev/null; echo "  rollback exit=$?"; show
expect "T1 state" "$(cm status)" "rolled-back"; expect "T1 last_good" "$(cm last_good_image)" "$OLD"
expect "T1 v1 image" "$(img account-service-v1)" "$OLD"; expect "T1 v2 image" "$(img account-service-v2)" "$OLD"
expect "T1 route" "$(rsum)" "v1=100"

echo "== T2 PROMOTION: guard passes (stub), stable converges to NEW"
kubectl apply -f istio/30-routing.yaml >/dev/null
kubectl -n $NS set image deploy/account-service-v2 app="$NEW" >/dev/null; wait_ready
scripts/mark-release.sh deploying "$NEW" >/dev/null
GUARD_CMD=true scripts/promote.sh "$NEW" >/dev/null 2>&1; echo "  promote exit=$? (0 expected)"; show
expect "T2 state" "$(cm status)" "promoted"; expect "T2 last_good" "$(cm last_good_image)" "$NEW"
expect "T2 v1 image" "$(img account-service-v1)" "$NEW"; expect "T2 route" "$(rsum)" "v1=100"

echo "== T3 ROLLBACK after promotion: restores last_good on both tracks"
scripts/rollback.sh >/dev/null; echo "  rollback exit=$?"; show
expect "T3 state" "$(cm status)" "rolled-back"; expect "T3 last_good" "$(cm last_good_image)" "$NEW"
expect "T3 v1 image" "$(img account-service-v1)" "$NEW"; expect "T3 v2 image" "$(img account-service-v2)" "$NEW"
expect "T3 route" "$(rsum)" "v1=100"

echo "== T4 MISSING STATE: rollback must refuse to guess"
kubectl -n $NS delete cm release-state >/dev/null
scripts/rollback.sh >/dev/null 2>&1; rc=$?; expect "T4 exit code non-zero" "$([ $rc -ne 0 ] && echo yes || echo no)" "yes"
scripts/mark-release.sh stable "$NEW" >/dev/null; echo "  state re-created: $(cm status)/$(cm last_good_image)"

echo "== RESULT: $([ $FAILS -eq 0 ] && echo PASS || echo "FAIL ($FAILS checks)")"
[ $FAILS -eq 0 ]
