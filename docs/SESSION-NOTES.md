# Project 2: SafeDeploy (session notes)

**Repo:** https://github.com/yogeshpriyadarshi33-ops/safedeploy
**One line:** SLO-guarded progressive delivery on Kubernetes. New versions go out as **canary releases**, **Prometheus** judges them, and **Argo Rollouts** promotes or **rolls back automatically**.

**Why it matters:** most outages start right after a deployment. A normal Deployment gives the bug to 100% of users. SafeDeploy limits the blast radius to about 20% for about 90 seconds, and needs no human.

---

## Progress

| Session | Goal | Status |
|---|---|---|
| 1 (12 Dec 2026) | Repo; Argo Rollouts installed through Argo CD | ✅ |
| 2 (15 Dec 2026) | Demo app with metrics; first canary; Prometheus analysis; **automatic rollback demo** | ✅ |
| 3 (15 Dec 2026) | SLOs with Sloth, burn-rate alerts, Grafana dashboard; error-budget demo | ✅ |
| 4 (25 Dec 2026) | CI pipeline (build → test → scan → GHCR → GitOps), k6 load test, DORA metrics | ✅ |
| 5 | README with architecture diagram, demo video, resume bullet | ⏭️ next |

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
├── .github/workflows/safedeploy-ci.yaml   CI: build → test → scan → push → release
├── loadtest/               load.js (k6 test), run.sh, RESULTS.md
├── dora/dora.py            calculates DORA metrics → docs/DORA.md
├── slo/                    ← SLO "source code" (NOT applied to the cluster directly)
│   ├── safedeploy-slo.yaml Sloth spec: 99.5% availability over 30 days
│   └── generate.sh         runs Sloth v0.16.0 in Docker → deploy/slo-rules.yaml
├── deploy/                 ← Argo CD syncs this folder
│   ├── rollout.yaml        Rollout with canary steps and analysis
│   ├── service.yaml        Service + ServiceMonitor (podTargetLabels: rollouts-pod-template-hash)
│   ├── analysis-template.yaml   Prometheus error-rate check
│   ├── loadgen.yaml        fake traffic
│   ├── slo-rules.yaml      GENERATED PrometheusRule (SLI recordings, metadata, burn-rate alerts)
│   └── grafana-dashboard.yaml   ConfigMap → Grafana dashboard "SafeDeploy - SLO & Canary"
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
- **Total time from release to rollback was about 90 seconds** (first check at 60s, second at 90s; measured by `dora/dora.py`). Only about 20% of requests ever saw v3.
- **Finishing the incident the GitOps way:** `git revert --no-edit HEAD && git push`, so Git matches the healthy state again and the history shows release → revert as an audit trail.

## Session 3: SLOs and error budgets

### 3.1 The vocabulary
| Term | Meaning | SafeDeploy value |
|---|---|---|
| **SLI** (indicator) | What we measure | Share of requests that are **not** 5xx |
| **SLO** (objective) | The promise | **99.5%** over a rolling **30 days** |
| **Error budget** | Allowed failure = 1 − SLO | 0.5%. At about 5 requests/s that's about 13M requests a month, so **about 64,800 failures allowed** |
| **Burn rate** | Speed of spending the budget | 1x = lasts exactly 30 days; **14.4x** = 2% of the monthly budget gone in 1 hour |
| **Multi-window, multi-burn-rate alert** | Alert only when a long **and** a short window both burn fast | Catches real outages quickly, ignores short blips (Google SRE Workbook, chapter 5) |

### 3.2 SLO as code with Sloth (commit `bcda134`)
`slo/safedeploy-slo.yaml` (Sloth `PrometheusServiceLevel`) has:
- `objective: 99.5`
- `errorQuery`: `(sum(rate(http_requests_total{namespace="safedeploy",code=~"5.."}[{{.window}}])) or vector(0))`
- `totalQuery`: `sum(rate(http_requests_total{namespace="safedeploy"}[{{.window}}]))`
- `pageAlert` (severity critical) and `ticketAlert` (severity warning), named `SafeDeployErrorBudgetBurn`
- `metadata.labels.release: monitoring`, without which Prometheus would ignore the generated rules

`bash slo/generate.sh` runs **Sloth v0.16.0** (pinned) in Docker and writes `deploy/slo-rules.yaml`, an 800+ line **PrometheusRule** with 3 groups:
1. **sli-recordings:** `slo:sli_error:ratio_rate{5m,30m,1h,2h,6h,1d,3d,30d}`
2. **meta-recordings:** `slo:objective:ratio`, `slo:error_budget:ratio`, `slo:current_burn_rate:ratio`, `slo:period_error_budget_remaining:ratio`, …
3. **alerts:**
   - page: 14.4x over (5m AND 1h), or 6x over (30m AND 6h)
   - ticket: 3x over (2h AND 1d), or 1x over (6h AND 3d)

**Why `slo/` and not `deploy/`:** the Sloth spec is the "source code" and the PrometheusRule is the "compiled output". The cluster has no Sloth CRD, so only the output gets deployed.

Verified in Prometheus:
- `slo:objective:ratio = 0.995`
- `ratio_rate5m = 0`
- `period_error_budget_remaining = 1`
- `current_burn_rate = 0`
- all 3 sloth rule groups `health: ok`

Lesson learned: dependent recording rules fill in **one evaluation cycle (30s) at a time**, so "no data yet" in the first minute is normal.

### 3.3 Dashboard as code
`deploy/grafana-dashboard.yaml` is a ConfigMap labelled `grafana_dashboard: "1"` in namespace `monitoring`. Grafana's sidecar auto-loads it, so there's no clicking in the UI and it's GitOps-managed. Panels:
- **Top row:** SLO target, Availability (30d), Error budget remaining (gauge), Burn rate (now)
- **Requests per second by version** (canary versus stable split)
- **Error ratio by version**, with a red line at 5%, the canary abort threshold
- **Burn rate 5m versus 1h**, with a red line at 14.4x, the page threshold
- **p95 latency by version**

It uses a `${datasource}` variable instead of a hard-coded datasource ID, so it's portable.

### 3.4 Error-budget demo: broken v5 (commit `bc18550`, reverted in `b4c6963`)
- The canary v5 with `ERROR_RATE=0.3` was **aborted automatically** after `✖2` failed measurements, exactly like v3. v2 stayed stable with 5/5 pods.
- On the dashboard:
  - v5 error ratio jumped to about 30%
  - the **5m burn rate spiked while the 1h stayed low**, so **no page alert**. A 2-minute canary blip is not worth waking someone.
  - the error budget dipped
- **Why the budget dip looked large:** the SLO had only about 20 minutes of history, and 2 bad minutes out of 20 is a big share. Over a real 30-day window the same blip is about 0.005% of the time. **SLOs need a long enough window to be meaningful.**

### 3.5 How canary analysis and SLOs fit together
- **Canary analysis** = a fast, local check on *one release* ("is v5 worse than 5% errors right now?").
- **SLO / error budget** = a slow, global check on *the service over 30 days* ("are we keeping our promise to users?").
- **Error budget policy** (the next step in real teams): if the budget is nearly gone, freeze risky releases and spend time on reliability. Canary releases **protect the budget**: v5 cost a few hundred failed requests instead of thousands.

## Session 4: CI pipeline, load test, DORA metrics

### 4.1 CI pipeline (`.github/workflows/safedeploy-ci.yaml`)
Runs when `app/**` changes:
1. Build the image, tagged with the short commit SHA
2. Smoke test: start the container, call `/healthz`, `/` and `/metrics`
3. Trivy scan: stop on any fixable CRITICAL vulnerability
4. Push to `ghcr.io/yogeshpriyadarshi33-ops/safedeploy:<sha>` (up to 3 attempts)
5. Check the image can be pulled anonymously, as the cluster will
6. Commit the new tag to `deploy/rollout.yaml` (`release: <sha> [skip ci]`)

**CI never touches the cluster.** It only changes Git; Argo CD and Argo Rollouts do the release. So CI holds no cluster credentials, and a bad build stops before it is released.

First pipeline release: **`57c9b70`**. AnalysisRun `Successful ✔4`, the first release Prometheus approved with no human.

**Problem hit:** the first push failed with `error from registry: denied` after every layer had uploaded. Reading the failed log (`gh run view <id> --log-failed`) and searching showed a known GHCR quirk with brand-new packages. Fix: build a plain image (`--provenance=false --sbom=false`), add the `org.opencontainers.image.source` label, and retry the push. All three went in together, so which one fixed it is not proven.

### 4.2 Load test (`loadtest/`)
- k6 runs inside the cluster. The pass rule matches the SLO: under 0.5% errors, plus p95 under 250 ms.
- **Passed at 1,500 requests/s (300x normal traffic) with 0% errors and p95 1.81 ms.**
- At 2,000/s the run failed only because k6 could not start 188 planned requests. The app still answered everything it received, so the load generator was the bottleneck, not the app.
- Cross-checked: Prometheus independently saw a peak of 2,002 requests/s.
- Change the load: `PEAK=1500 bash loadtest/run.sh`

### 4.3 DORA metrics (`dora/dora.py` → `docs/DORA.md`)
| Metric | Value |
|---|---|
| Deployment frequency | 4 releases on 2 working days |
| Lead time for changes | 5.0 min (commit → canary passed) |
| Change failure rate | 2 of 4 (50%): v3 and v5 were broken **on purpose** |
| Failed deployment recovery time | **1.5 min**, automatic |

### 4.4 Interview answers from this session
- *How does code reach production?* "A push builds, tests and scans the image, then CI commits the new tag. Argo CD syncs it and Argo Rollouts runs a canary that Prometheus approves or rejects. About 5 minutes, with no manual step."
- *How much traffic can it take?* "It passed at 1,500 requests/s with zero errors. At 2,000 my load generator was the bottleneck, so I'd move k6 to a separate machine to find the app's real limit."
- *Why is your change failure rate 50%?* "I injected those failures to test the rollback. The number I care about is recovery: 90 seconds with nobody involved."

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

> "SafeDeploy is SLO-guarded progressive delivery. The service has a 99.5% availability SLO defined as code with Sloth, which generates multi-window burn-rate alerts and a Grafana error-budget dashboard, all deployed through GitOps. Argo Rollouts, installed through Argo CD, releases each new version as a canary to 20% of pods. An AnalysisTemplate queries Prometheus for that revision's error rate only, using the pod-template-hash label, so nothing is hard-coded. When I shipped a version with 30% errors, analysis failed twice and the rollout aborted itself in 90 seconds. 80% of traffic never saw the bug, and no human was involved. Then I reverted in Git so the repo stayed the source of truth."

**Likely follow-up questions:**
- *Why not just use readiness probes?* Probes check if a pod is *alive*, not if it's *correct*. v3 passed `/healthz` but failed 30% of real requests.
- *Why `initialDelay`?* With no data yet, the analysis would error or pass on nothing.
- *How would you do exact traffic percentages?* With a traffic router (NGINX Ingress, Istio or Gateway API). Without one, the weight is approximated by replica counts (1 of 5 = 20%).
- *Why 99.5% and not 99.99%?* Each extra 9 costs a lot more engineering. The SLO should match what users actually need, and a demo service doesn't need four nines.
- *Why multi-window burn-rate alerts instead of "error rate > 5%"?* A plain threshold either pages on every blip (noisy) or misses slow leaks. Burn rate ties alerts to the budget, and two windows confirm the problem is both real and still happening.
- *What do you do when the budget runs out?* Apply an error-budget policy: freeze feature releases and prioritise reliability work until the budget recovers.
- *Downside of the safety checks?* Slower releases. You tune `interval`, `count` and `failureLimit` to trade speed against confidence.
