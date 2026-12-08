# FinTrack: Kubernetes & Docker Black Box Challenge (Assignment #2, "Release Night Chaos")

**Student:** KANKERA JOSEPHINE
**Assignment:** Assignment #2, Release Night Chaos: Stabilizing Hypergrowth Infra (Skillfyme DevOps Program)
**Platform:** AWS EC2 (Ubuntu), Docker, k3s, Istio, Jenkins, GitHub Actions

## 1. Problem statement
FinTrack shipped a release at 11:59 PM with env-var feature toggles, a canary of `account-service:v2`, a Jenkins multi-stage pipeline and an Istio mesh. By morning: canary stuck at 100%, OOMKilled services, hung Jenkins agents, unapproved merges, CrashLoopBackOff / ImagePullBackOff / Pending pods, silent alerting, failed rollback (tag mismatch) and secrets committed to Git. Stabilize, secure and optimize in 4 phases without rebuilding from scratch.

## 2. Solution approach
| Phase | What was done | Where |
|---|---|---|
| 1 Git hygiene | bisect/revert/reflog on a reproduced bad release; secret purge + rotation; branch protection + CODEOWNERS; `release/YYYY.MM.N` tags; auto changelog; pre-commit/pre-push secret hooks **plus the same scan as a required CI check** | `scripts/phase1-simulate.sh`, `scripts/secret-scan.sh`, `.githooks/`, `.github/`, `scripts/protect-branch.sh`, `scripts/changelog.sh` |
| 2 Jenkins | agent diagnosis (disk/overload/disconnect), resource-bounded controller + agent with auto-restart, pipeline with timeouts, notifications, approval gate, Istio-5xx rollback; rollback uses a recorded `last_good_image` (fixes tag mismatch); JCasC users + credentials | `Jenkinsfile`, `jenkins/`, `scripts/jenkins-diagnose.sh`, `scripts/rollback.sh`, `scripts/mark-release.sh` |
| 3 K8s resilience | OOMKilled / ImagePull / Pending reproduced and fixed; limits, probes, `progressDeadlineSeconds`; Mongo StatefulSet storage + anti-affinity fix; ResourceQuota + LimitRange; canary label/subset fix; fault injection | `k8s/`, `broken/`, `chaos/`, `scripts/fault-injection.sh` |
| 4 Istio | STRICT mTLS; 90/10 canary; retries(2)+timeout(3s) everywhere; circuit breaker on payment-service; Jaeger tracing frontend -> account -> payment; baseline trace captured; no latency problem reproduced | `istio/`, `scripts/canary-guard.sh` |
| Bonus | Jenkins agent crash, secret hook bypass, 100% buggy canary; prevention designs | `scripts/chaos.sh`, `scripts/reconcile.sh`, `docs/REPORT.md` |

Details, diagnosis commands and prevention measures: **[docs/REPORT.md](docs/REPORT.md)**.

## 3. Dependencies / setup
- EC2 Ubuntu (tested on t3.large: 2 vCPU / 8 GB + 4 GB swap, 40 GB disk; t3.xlarge recommended), Docker + k3s (`scripts/01` from the previous assignment, or `curl -sfL https://get.k3s.io | sh -`)
- Istio (installed by `scripts/install-istio.sh`), `gh` CLI for branch protection (optional)

## 4. Execution steps
```bash
./scripts/install-hooks.sh                     # Phase 1 hooks
./scripts/build-images.sh                      # fintrack/app:v1 and :v2 -> k3s
./scripts/install-istio.sh                     # Istio + Prometheus + Jaeger
./scripts/deploy-all.sh                        # namespace, quota, mongo, services, Istio routing
./scripts/test-traffic.sh 100                  # ~90/10 split across v1/v2
./scripts/phase1-simulate.sh                   # Phase 1 walkthrough
kubectl apply -f broken/oom-ledger.yaml        # Phase 3 failures (see REPORT)
./scripts/fault-injection.sh                   # Phase 3 fault injection + recovery
./scripts/chaos.sh canary-100                  # Bonus 3
```
App entry point: `http://<EC2 public IP>:30090` (Istio ingress gateway). Jaeger: `kubectl -n istio-system port-forward svc/tracing 16686:80`.

## 5. Notes
No secrets are stored in Git (`mongo-credentials` is generated on the cluster; Jenkins secrets come from an ignored `.env`).
Istio has no "5 failures per 60 s window" primitive; the circuit breaker uses `consecutive5xxErrors: 5` with a 60 s ejection.


## 6. Screenshots

**Phase 1: CI checks and release workflow (green)**

![GitHub Actions](docs/screenshots/Screenshot-for-project.png)

**Phase 1: bisect, revert and secret purge**

![Phase 1 simulation](docs/screenshots/03-phase1-simulation.png)

**Phase 3/4: healthy mesh, all application pods 2/2 Running**

![Healthy mesh](docs/screenshots/01-healthy-mesh.png)

**Phase 4: 90/10 canary split, all requests 200**

![Canary split](docs/screenshots/02-canary-split.png)

**Phase 4: STRICT mTLS rejects a client outside the mesh**

![mTLS enforced](docs/screenshots/04-mtls-enforced.png)

**Phase 3: namespace resource quota**

![Namespace quota](docs/screenshots/05-namespace-quota.png)

## 7. Evidence document

The full written evidence for every phase is in the Word document:
[EVIDENCE.docx](docs/EVIDENCE.docx)

## Release state and rollback consistency

**Invariant:** `release-state.last_good_image` is the image of the *stable track*: Deployment `account-service-v1`, which is VirtualService subset `v1`. The canary track (`account-service-v2`) is the candidate only.

| Event | Script | Stored `last_good_image` | v1 image | v2 image | Traffic |
|---|---|---|---|---|---|
| Canary deployed | Jenkins deploy stage | unchanged | unchanged | candidate | 90/10 |
| Failed deployment | `rollback.sh --if-deploying` | unchanged | last good | last good | 100% v1 |
| Promotion | `promote.sh` (25%, 50%, converge) | candidate | candidate | candidate | 100% v1 |
| Manual rollback | `rollback.sh` | unchanged | last good | last good | 100% v1 |

`rollback.sh` refuses to run if `last_good_image` is missing (no guessed tag), waits for both rollouts, then verifies and prints the stored image, both deployed images and the live route. It exits non-zero on any mismatch.

**Status: Executed.** `scripts/release-state-test.sh` covers failed deployment, promotion, rollback and missing state. Output: `evidence/release-state-test.log` (PASS, exit 0).

**Limitations (observed or by design):**
- The canary guard is stubbed in this test (`GUARD_CMD`), so it verifies state logic only. The real guard is tested separately.
- `fintrack/app:v1` and `:v2` have the same image digest here, so the test verifies state transitions, not application differences.
- Rollback needs a healthy Istio control plane. With istiod scaled to 0 the route change was rejected by the validation webhook and `rollback.sh` exited non-zero rather than reporting success: `evidence/rollback-istiod-down.log`.
- Before the fix, the stored state said `rolled-back` while the live route was still 90/10 with no v2 pods (a mismatch observed on this cluster).

## Evidence and verification status

Status key: **Executed** = run on this cluster, output saved in `evidence/`. **Simulated** = stubbed or lab-only behavior. **Not executed** = design and configuration only.

| Area | Claim | Status | Evidence |
|---|---|---|---|
| Rollback and release state | `last_good_image` always refers to the stable track (v1). Rollback routes 100% to v1, restores both Deployments, and verifies image and route. | Executed | `evidence/release-state-test.log`, `evidence/rollback-run.log` |
| Release-state transitions | State after failed deploy, promotion, rollback, and missing state (rollback refuses to guess) | Executed (guard stubbed in the test) | `evidence/release-state-test.log` |
| Canary guard, buggy canary | 58.7% 5xx detected, guard exit 1, rollback to 100% v1 | Executed | `evidence/guard-buggy.log` |
| Canary guard, healthy canary | 0.0% 5xx across 8 samples, exit 0 | Executed | `evidence/guard-healthy.log` |
| Canary guard, monitoring down | Prometheus scaled to 0: guard exits 2 and rolls back (unknown is never treated as healthy) | Executed | `evidence/guard-prometheus-down.log` |
| Traffic split | `test-traffic.sh` counts v1/v2 from the response body; observed about 91/9 for a 90/10 route | Executed | `evidence/guard-*.log` |
| Manifest validator | 10% and 25% canary pass; 100% canary rejected (v2 weight above 25) | Executed | `evidence/validator-allowed.log`, `validator-25.log`, `validator-rejected.log` |
| STRICT mTLS | In-mesh request returned HTTP 200; plain request from a pod without a sidecar got "connection reset by peer", consistent with STRICT mTLS | Executed | `evidence/mtls-in-mesh-ok.log`, `mtls-external-rejected.log`, `peerauth.log` |
| MongoDB recovery | Crash loop (`chown ... Permission denied`, exit 2). Fixed with `runAsUser/runAsGroup/fsGroup: 999` and a `startupProbe`. PVC stayed Bound. | Executed | `evidence/mongo-before-fix.*`, `mongo-after-fix.txt` |
| OOMKilled, ImagePullBackOff, Pending, canary mislabel | Broken manifests in `broken/` with fixes | Not re-executed (manifests and fixes provided) | `broken/` |
| Jenkins pipeline | Stages, timeouts, approval, rollback logic | Not executed (design only; no Jenkins instance was run) | `Jenkinsfile`, `jenkins/` |
| Branch protection and required checks | `main` requires a PR; required checks `secret-scan` and `validate`; branch must be up to date; no admin bypass | Executed (live settings checked on GitHub; see Git hygiene section) | `evidence/branch-protection-push-rejected.log`, `evidence/secret-bypass-test.log` |
| Jaeger latency diagnosis | Payment-service latency identified from a trace | Baseline trace only; no latency problem reproduced | `evidence/jaeger-latency.log` |

## Behavior notes
- **Validator:** scans `istio/` and `k8s/`. It rejects a v2 weight above 25, missing timeout or retries, non-STRICT mesh mTLS, missing resource limits, unpinned image tags, and payment-service without outlier detection.
- **Guard with Prometheus unreachable:** queries time out. The guard exits 2 and rolls back, either after 3 unknown samples or at the end of the window with no valid samples.
- **MongoDB storage:** `local-path` stores data on the node's disk. There is no replication, so data is lost if the node is lost. No backup was tested.
- **Secrets:** if a secret is ever committed, removing it is not enough. Rotate it.
- **Capacity:** all workloads share one 2-CPU EC2 node (k3s), so resource limits were chosen for that node.

## Git hygiene and release controls

**Layers.** Local hooks (`pre-commit`, `pre-push`) run `scripts/secret-scan.sh`. CI runs the same script as the required check `secret-scan`, scanning only the lines added by the pull request (`--range origin/main...HEAD`). It does not scan older history.

**Branch protection on `main`:**
- A pull request is required; a direct push was rejected (`evidence/branch-protection-push-rejected.log`).
- Required status checks: `secret-scan` and `validate` (workflow `pr-checks`).
- The branch must be up to date before merging.
- "Do not allow bypassing" is on, so administrators are bound too. Force pushes and deletions are off.

**Status: Executed.** A deliberately fake value was committed with `git commit --no-verify` and pushed with `git push --no-verify` on a throwaway branch (PR #9, closed unmerged). The local hooks blocked the normal commit and push; with both skipped, `secret-scan` failed in 4s as a Required check, `validate` passed, and "Merge pull request" was disabled. Log: `evidence/secret-bypass-test.log` (steps 1-4 captured; 5-7 transcribed and marked as such).

**If a secret is committed:** rotate or revoke the credential first, then remove it from the repository. Removing it from history does not make it safe again.

**Limits.** The CI scan covers added lines only; the regex patterns can miss unusual formats; the fake test value stays visible in the closed PR #9.

## Canary guard behaviour

Missing monitoring data is treated as unknown, not healthy. Three consecutive unknown samples roll back and exit 2.

| Test | Guard exit | Evidence | Status |
|---|---|---|---|
| Prometheus unreachable | 2, rollback verified | `evidence/guard-prom-down.log` | Executed |
| No traffic / no data | 2, rollback verified | `evidence/guard-no-traffic.log` | Executed |
| Healthy canary | 0, state stays `deploying` | `evidence/guard-healthy.log` | Executed |
| Buggy canary (`FAIL_RATE=0.6` on v2) | 1, rolled back to 100% v1 | `evidence/guard-buggy.log` | Executed |

Reproduce with `scripts/guard-test.sh healthy|buggy`.

**Observed:** in the buggy run the guard measured 58.7% 5xx on v2 and rolled back; the final split was v1=100 v2=0. All 100 client requests returned HTTP 200 before and after. The route retries 5xx twice, which is the likely reason (not isolated by a separate test). A failing canary can therefore be invisible to clients and visible only in server-side metrics, which is why the guard reads destination metrics.


**Limits:** `:v1` and `:v2` share one image digest here, so the bug is injected with the env var `FAIL_RATE`, which rollback does not undo (`guard-test.sh` removes it). The guard needs at least 0.1 req/s. Rollback needs a healthy istiod (`evidence/rollback-istiod-down.log`).

## Screenshots: git hygiene evidence

- Branch protection rule, required checks `secret-scan` and `validate`: `docs/screenshots/branch-protection-1.png`
- Branch protection rule, no bypass, force pushes and deletions off: `docs/screenshots/branch-protection-2.png`
- Required check `secret-scan` failing on PR #9 (fake value, hooks bypassed): `docs/screenshots/ci-secret-scan-blocked.png`
- Merge button disabled while the required check fails: `docs/screenshots/pr-merge-blocked.png`

## Failure scenarios: before and after (Phase 2/3)

Run with `scripts/failure-scenarios.sh capacity|misroute|imagepull|oom|pending`. Each run applies the broken manifest, captures symptoms, applies the fix, captures recovery, and cleans up. All **Executed** on this cluster.

| Scenario | Symptom observed | Fix | Result after fix | Evidence |
|---|---|---|---|---|
| Canary misroute | 20/20 requests 503; `istioctl analyze` IST0173: subset v2 selects no pods (label `v2-canary` vs pod label `version=v2`) | `kubectl apply -f istio/30-routing.yaml` | 30/30 requests 200, split v1=26 v2=4, route 90/10 | `evidence/failure-misroute.log` |
| ImagePullBackOff | `ErrImagePull` then `ImagePullBackOff` ("repository does not exist"); rollout failed at the 120 s deadline | image set to an existing tag | pod 2/2 Running; responded as account-service v3 | `evidence/failure-imagepull.log` |
| OOMKilled | `OOMKilled`, exit 137, CrashLoopBackOff, 3 restarts; readiness probe returned 500 | memory limit raised from 64Mi to 384Mi | 2/2 Running, 0 restarts | `evidence/failure-oom.log` |
| Pending (MongoDB) | PVC Pending: StorageClass `fast-ssd` not found; pod Pending ("unbound PersistentVolumeClaims") | `local-path` StorageClass, preferred anti-affinity, uid 999 (`fixed/mongo-fixed.yaml`) | both PVCs Bound, both pods 1/1 Running, ping ok | `evidence/failure-pending.log` |

**Caveats.** The OOM fix works because the lab app leaks a fixed 200 MB; in a real service the leak must be found, not hidden by a bigger limit. The required anti-affinity cause of Pending was **not observed**: the second pod is never created while the first is Pending, so it is described, not demonstrated. With preferred anti-affinity both Mongo pods share the one node, so this setup gives no node-level spread.

### Requests and limits against the EC2 node (`evidence/failure-capacity.log`)

The node has 2 CPU and about 7.6 GiB memory allocatable. At capture time CPU requests were 1720m (86%) and memory requests 2508Mi (32%); CPU limits totalled 362% (overcommitted) and memory limits 60%. Live use was 175m CPU (8%) and 4103Mi memory (52%). CPU requests are the scheduling constraint, with about 280m free; each extra pod must fit there. Overcommitted CPU limits mean contention causes throttling, not eviction. This is a single-node lab, not a sizing recommendation.

## MongoDB storage and scheduling

- **Binding:** `data-mongo-0` is Bound (2Gi, RWO, StorageClass `local-path`) and `mongo-0` is scheduled and Running. Before and after evidence for the Pending failure: `evidence/failure-pending.log`.
- **Persistence (tested):** a marker document survived deleting `mongo-0` (new pod UID, same PVC): `evidence/mongo-persistence.log`.
- **What `local-path` is:** the k3s default provisioner stores each volume as a directory on the node's disk. It gives pod-level persistence only.
- **Limits:** it does not survive loss of the node or its disk. The `local-path` class has reclaim policy `Delete`, so deleting the PVC also deletes the data. Data is bound to one node, so a pod cannot move to another node and keep its data.
- **Backups:** none are configured for MongoDB in this project. For anything beyond a lab, take regular `mongodump` backups off the node and consider storage with node-failure protection.
