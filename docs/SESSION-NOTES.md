# Project 2: SafeDeploy (session notes)

**Repo:** https://github.com/yogeshpriyadarshi33-ops/safedeploy
**One line:** SLO-guarded progressive delivery on Kubernetes. New versions go out as **canary releases**, **Prometheus** judges them, and **Argo Rollouts** promotes or **rolls back automatically**.

**Why it matters:** most outages start right after a deployment. A normal Deployment gives the bug to 100% of users. SafeDeploy limits the blast radius to about 20% for about 2 minutes, and needs no human.

---

## Progress

| Session | Goal | Status |
|---|---|---|
| 1 (12 Dec 2026) | Repo; Argo Rollouts installed through Argo CD | ✅ |
| 2 (15 Dec 2026) | Demo app with metrics; first canary; Prometheus analysis; **automatic rollback demo** | ✅ |
| 3 | SLOs with Sloth, burn-rate alerts, Grafana dashboard | ⏭️ next |
| 4 | k6 load testing, CI pipeline (build → scan → GHCR), DORA metrics | |
| 5 | README with architecture diagram, demo video, resume bullet | |

## Architecture (after Session 2)

```
 git push ──► GitHub (safedeploy repo) ──► Argo CD (app "safedeploy", path deploy/)
                                               │
          ┌──────────────── namespace safedeploy ──────────────┐
          │ Rollout "safedeploy" (5 pods, canary strategy)      │
          │   step 1: setWeight 20                              │
          │   step 2: analysis "error-rate" ──► Prometheus      │
          │   step 3: setWeight 60                              │
          │   step 4: pause 30s → 100%                          │
          │ Service + ServiceMonitor (adds pod-template-hash)   │
          │ loadgen (busybox, about 5 requests/s)               │
          └─────────────────────────────────────────────────────┘
 Argo Rollouts controller (namespace argo-rollouts, Helm chart 2.44.0, 1 replica)
 Prometheus (from Project 1, namespace monitoring) scrapes /metrics every 15s
```

## Repo layout

```
safedeploy/
├── app/
│   ├── app.py              Flask app: /, /healthz, /metrics; ERROR_RATE and EXTRA_LATENCY_MS switches
│   ├── Dockerfile          python:3.13-slim, non-root user 10001, gunicorn 1 worker × 4 threads
│   └── requirements.txt
├── deploy/                 ← Argo CD syncs this folder
│   ├── rollout.yaml        Rollout with canary steps and analysis
│   ├── service.yaml        Service + ServiceMonitor (podTargetLabels: rollouts-pod-template-hash)
│   ├── analysis-template.yaml   Prometheus error-rate check
│   └── loadgen.yaml        fake traffic
├── argocd/
│   ├── argo-rollouts-app.yaml   installs the Argo Rollouts Helm chart 2.44.0
│   └── safedeploy-app.yaml      deploys deploy/
└── docs/
```

---

## Session 1: foundations

1. **Repo:** created `~/safedeploy` and ran `gh repo create safedeploy --public --source=. --push`.
2. **Argo Rollouts installed GitOps-style:** wrote `argocd/argo-rollouts-app.yaml` (an Argo CD Application pointing at the Helm chart) and `kubectl apply`'d it. Argo CD did the install; we never ran `helm install`.
   - `targetRevision: 2.44.0` is **pinned**, so nothing changes silently.
   - Requests and limits on the controller prevent an OOMKill like Grafana's in Project 1.
   - `automated + prune + selfHeal`: Git is the truth, and manual changes get reverted.
   - `ServerSideApply=true`: Argo Rollouts' CRDs are too big for client-side apply.
3. **Plugin:** `kubectl-argo-rollouts` v1.11.0 in `/usr/local/bin`.
4. **Troubleshooting "Sync: Unknown" with no pods:** the conditions were empty and all Argo CD pods were Running, so Argo CD was just slow after the laptop booted. We forced a re-check with `kubectl annotate application argo-rollouts -n argocd argocd.argoproj.io/refresh=hard --overwrite`. **Lesson: diagnose before changing things.**
5. **Laptop tuning through Git:** the chart runs 2 controllers (leader election, one active and one standby). We set `controller.replicas: 1` **in Git**, commit `8f52ad5`. A `kubectl scale` would have been reverted by selfHeal.

## Session 2: the app, canaries and automatic rollback

### 2.1 The demo app (`app/app.py`)
- `GET /` returns `hello from SafeDeploy <version>`. With probability `ERROR_RATE` it returns **500** instead. That's our fault-injection switch.
- Metrics:
  - `http_requests_total{code, version}` (counter)
  - `http_request_duration_seconds{version}` (histogram)
- Gunicorn runs **1 worker** with threads, because prometheus_client counters live per process, and several workers would each report different numbers.
- Tested locally: `docker run -p 18080:8080 safedeploy:v1` and `curl localhost:18080/` returned `hello from SafeDeploy v1`, and `/metrics` showed `http_requests_total{code="200",version="v1"} 1.0`.
- `kind load docker-image safedeploy:v1 --name sre-lab` copies the image into the cluster nodes, so no registry is needed yet.

### 2.2 Deploying as a Rollout (commit `9e87ae7`)
- A **Rollout** is a Deployment with **steps**. The first install goes straight to 100% because there's nothing to compare against.
- The **ServiceMonitor** has the label `release: monitoring`, which is how Project 1's Prometheus finds it.
- **loadgen** sends a request every 0.2s, about 5 requests per second. Verified in Prometheus: `sum by (version, code) (rate(http_requests_total{namespace="safedeploy"}[1m]))`.

### 2.3 First canary: a healthy v2 (commit `6d42e4b`)
- Changed `APP_VERSION` from v1 to v2 in Git. **Any pod-template change is a new revision** (the image tag stayed `safedeploy:v1`, which is why the CLI still shows `v1`).
- The rollout stopped at 20% (1 of 5 pods) on `pause: {}`. Prometheus showed traffic split about 4:1 between v1 and v2.
- `kubectl argo rollouts promote safedeploy -n safedeploy` took it to 60%, then a 30s pause, then 100%. v2 became stable and revision 1 was `ScaledDown` (kept for an instant rollback). **Zero downtime.**

### 2.4 Prometheus replaces the human (commit `90df7fa`)
`deploy/analysis-template.yaml`:
```yaml
metrics:
  - name: error-rate
    initialDelay: 60s        # let Prometheus collect data first
    interval: 30s            # measure every 30s
    count: 4                 # 4 measurements = pass
    failureLimit: 1          # 2nd failure = abort
    successCondition: result[0] < 0.05   # under 5% errors
    provider:
      prometheus:
        address: http://monitoring-kube-prometheus-prometheus.monitoring.svc:9090
        query: |
          (sum(rate(http_requests_total{namespace="safedeploy",rollouts_pod_template_hash="{{args.canary-hash}}",code=~"5.."}[1m])) or vector(0))
          /
          sum(rate(http_requests_total{namespace="safedeploy",rollouts_pod_template_hash="{{args.canary-hash}}"}[1m]))
```
Key design decisions:
- **Measure only the canary pods.** The ServiceMonitor's `podTargetLabels: [rollouts-pod-template-hash]` copies each pod's revision ID onto its metrics. The Rollout passes the new revision's hash automatically with `valueFrom.podTemplateHashValue: Latest`. **No hard-coded version numbers.**
- **`or vector(0)`:** a healthy version has *no* 500 series at all, so without this the query returns nothing and the analysis would *error* instead of *pass*.
- **The denominator has no fallback,** on purpose: if there's no traffic at all, the analysis should not pass.

### 2.5 💥 The broken release: automatic rollback (commit `bcab49e`)
- Set `APP_VERSION: v3` and `ERROR_RATE: "0.3"` (30% of requests fail).
- Timeline:
  - the canary got 1 pod (20%) and AnalysisRun `safedeploy-878bdfffb-3-1` started
  - after the 60s delay, the first measurement was about 0.3, the first failure
  - 30s later, the second failure: **`failed (2) > failureLimit (1)`**
- Result: **`✖ Degraded`**, `RolloutAborted: Rollout aborted update to revision 3: Step-based analysis phase error/failed: Metric "error-rate" assessed Failed`. The v3 ReplicaSet was `ScaledDown`, and v2 stayed `stable` with **5/5 pods**.
- **Total time from release to rollback was about 2 minutes** (60s delay + 2 × 30s). Only about 20% of requests ever saw v3.
- **Finishing the incident the GitOps way:** `git revert --no-edit HEAD && git push`, so Git matches the healthy state again and the history shows release → revert as an audit trail.

### Why `--watch` "flickers" and "never ends"
`kubectl argo rollouts get rollout … --watch` redraws on every status update and **never exits by itself**. Read the bottom frame, and press **Ctrl+C** when done.

---

## Glossary

| Term | Meaning |
|---|---|
| Canary release | Give the new version to a small share of users first, then increase |
| Progressive delivery | Releasing in steps, with automatic checks between them |
| Rollout | Argo Rollouts' replacement for a Deployment, with `steps` |
| AnalysisTemplate / AnalysisRun | The rules for "healthy" / one execution of those rules for a release |
| SLO | Service Level Objective, e.g. "99.5% of requests succeed" |
| Blast radius | How many users a bad change can hurt |
| Pod-template-hash | The unique ID Argo Rollouts gives each revision's pods |
| Leader election | Several controller copies, one active, the rest on standby |
| Hard refresh | Tell Argo CD to re-check Git or a Helm chart right now |
| GitOps | Git is the source of truth; change Git, not the cluster |

## Interview pitch (30 seconds)

> "SafeDeploy is SLO-guarded progressive delivery. Argo Rollouts, installed through Argo CD, releases each new version as a canary to 20% of pods. An AnalysisTemplate queries Prometheus for that revision's error rate only, using the pod-template-hash label, so nothing is hard-coded. When I shipped a version with 30% errors, analysis failed twice and the rollout aborted itself in about 2 minutes. 80% of traffic never saw the bug, and no human was involved. Then I reverted in Git so the repo stayed the source of truth."

**Likely follow-up questions:**
- *Why not just use readiness probes?* Probes check if a pod is *alive*, not if it's *correct*. v3 passed `/healthz` but failed 30% of real requests.
- *Why `initialDelay`?* With no data yet, the analysis would error or pass on nothing.
- *How would you do exact traffic percentages?* With a traffic router (NGINX Ingress, Istio or Gateway API). Without one, the weight is approximated by replica counts (1 of 5 = 20%).
- *Downside of the safety checks?* Slower releases. You tune `interval`, `count` and `failureLimit` to trade speed against confidence.
