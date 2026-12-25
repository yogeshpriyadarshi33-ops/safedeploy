# SafeDeploy

[![safedeploy-ci](https://github.com/yogeshpriyadarshi33-ops/safedeploy/actions/workflows/safedeploy-ci.yaml/badge.svg)](https://github.com/yogeshpriyadarshi33-ops/safedeploy/actions/workflows/safedeploy-ci.yaml)

**A release platform that undoes its own bad releases.** Every new version goes to 20% of pods first. Prometheus measures that version's error rate, and Argo Rollouts either finishes the release or rolls it back, with no human involved.

| Result | Measured |
|---|---|
| Automatic rollback of a release with 30% errors | **90 seconds** |
| Commit to verified canary (build, test, scan, release) | **5 minutes** |
| Load test: highest load meeting the SLO | **1,500 requests/s**, 0% errors, p95 1.81 ms |
| Service level objective | **99.5%** availability over 30 days |

## The problem

Many outages begin with a deployment. A standard Kubernetes Deployment only checks that new pods are *running*, so a version that starts fine but fails 30% of requests still reaches every user. SafeDeploy checks that a version is *working* before most users see it.

## How it works

```mermaid
flowchart LR
    Dev[git push] --> CI[GitHub Actions<br/>build, test, Trivy scan]
    CI -->|push image| GHCR[(GHCR)]
    CI -->|commit new tag| Git[(Git: deploy/)]
    Git -->|sync| Argo[Argo CD]
    Argo --> Canary[Canary<br/>20% of pods]
    Canary --> Check{Prometheus:<br/>errors below 5%?}
    Check -->|yes, 4 checks| Live[60%, then 100%]
    Check -->|no, 2 failures| Back[Automatic rollback<br/>stable version keeps serving]
```

1. **CI** builds the image, smoke tests it, scans it with Trivy and pushes it to GHCR. Its last step is a Git commit with the new tag. CI has no cluster credentials.
2. **Argo CD** syncs that commit, and **Argo Rollouts** starts one canary pod out of five.
3. An **AnalysisTemplate** asks Prometheus for the error rate of *that revision only*, using its pod-template-hash label.
4. Four good checks promote the release. Two bad checks abort it, and the stable version keeps serving.

## Proof

**A broken release, rolled back automatically.** Version 3 failed 30% of requests. Two checks failed, the canary was removed, and all five stable pods kept running.

![Argo Rollouts showing a degraded rollout that was aborted after two failed checks](docs/images/automatic-rollback.png)

**A healthy release, promoted automatically.** Built by CI and approved by four Prometheus checks. The two earlier rollbacks are still in the history below it.

![Argo Rollouts showing a healthy rollout with a successful analysis run](docs/images/automatic-promotion.png)

## What is inside

| Area | Implementation |
|---|---|
| Progressive delivery | Argo Rollouts canary: 20% → analysis → 60% → 100% |
| GitOps | Argo CD with automatic sync, prune and self-heal |
| SLO as code | [Sloth](slo/safedeploy-slo.yaml) generates multi-window burn-rate alerts and error-budget metrics |
| Dashboard as code | Grafana: error budget, burn rate, canary vs stable traffic |
| CI and supply chain | Actions pinned by commit SHA, Trivy gate, non-root container |
| Load testing | [k6 test](loadtest/RESULTS.md) whose pass rule is the SLO |
| Delivery metrics | [DORA report](docs/DORA.md) calculated from Git and cluster records |

## Design decisions

- **Measure the canary alone.** At 20% of traffic, a 30% error rate looks like only 6% overall. Filtering by revision shows the real number.
- **`or vector(0)` on errors, no fallback on traffic.** A healthy version has no 5xx series, so errors default to zero. If there is no traffic at all, the check must not pass.
- **Two failures, not one.** One bad sample can be noise. The cost is 30 more seconds of exposure.
- **Change Git, not the cluster.** After a rollback the release commit is reverted, so Git always describes what is running.

## Limits

- It runs on a two-node kind cluster on one laptop. The demo endpoint does almost no work, so the load figures show the method, not production capacity.
- Traffic is split by pod count (1 of 5 pods = 20%). Exact percentages would need a traffic router such as Istio or the Gateway API.
- The canary check covers error rate only. Latency is on the dashboard but does not block a release yet.
- The DORA failure rate is 50% because two of the four releases were broken on purpose to test the rollback.

## Run it yourself

You need a Kubernetes cluster with Argo CD, kube-prometheus-stack (Helm release named `monitoring` in namespace `monitoring`) and the `kubectl argo rollouts` plugin. To release your own changes, fork the repo and replace `yogeshpriyadarshi33-ops` in `argocd/safedeploy-app.yaml` and `deploy/rollout.yaml`.

```bash
kubectl apply -f argocd/argo-rollouts-app.yaml
kubectl apply -f argocd/safedeploy-app.yaml
kubectl argo rollouts get rollout safedeploy -n safedeploy --watch
```

To see a rollback, set `ERROR_RATE` to `"0.3"` in `deploy/rollout.yaml`, then commit and push. The [runbook](docs/RUNBOOK.md) has every demo and troubleshooting step.

## Related project

[Self-Healing Kubernetes Platform](https://github.com/yogeshpriyadarshi33-ops/k8s-self-healing-platform) runs on the same cluster and covers the other half: SafeDeploy stops bad releases, and that project recovers from crashes.
