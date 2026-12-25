# SafeDeploy runbook (copy-paste commands)

All commands run in **WSL Ubuntu**. Paste one block at a time.

## Start the lab
Double-click `Desktop\k8s-setup\START-LAB.bat`, **or**:
```bash
sudo service docker start
docker start sre-lab-control-plane sre-lab-worker
sleep 60
kubectl get nodes                                   # both Ready
kubectl get pods -n argo-rollouts                   # controller + dashboard Running
kubectl argo rollouts get rollout safedeploy -n safedeploy
```
If an Argo CD app shows `Unknown` right after boot, give it a nudge:
`kubectl annotate application <name> -n argocd argocd.argoproj.io/refresh=hard --overwrite`

## Open the UIs
```bash
kubectl port-forward -n monitoring svc/monitoring-kube-prometheus-prometheus 9090:9090 >/dev/null 2>&1 &   # Prometheus  http://localhost:9090
kubectl port-forward -n argo-rollouts svc/argo-rollouts-dashboard 3100:3100 >/dev/null 2>&1 &            # Rollouts UI http://localhost:3100
kubectl port-forward -n argocd svc/argocd-server 8081:80 >/dev/null 2>&1 &                                # Argo CD     http://localhost:8081
```
Useful Prometheus query (requests per second, by version and status code):
```
sum by (version, code) (rate(http_requests_total{namespace="safedeploy"}[1m]))
```

**Grafana (SLO dashboard):**
```bash
kubectl port-forward -n monitoring svc/monitoring-grafana 3000:80 >/dev/null 2>&1 &   # http://localhost:3000
echo "user: admin  password: $(cat ~/.grafana-password)"
```
Dashboards → **"SafeDeploy - SLO & Canary"**.

**SLO health check in the terminal:**
```bash
for q in 'slo:sli_error:ratio_rate5m{sloth_service="safedeploy"}' 'slo:period_error_budget_remaining:ratio{sloth_service="safedeploy"}' 'slo:current_burn_rate:ratio{sloth_service="safedeploy"}'; do
  echo "== $q"; curl -s -G localhost:9090/api/v1/query --data-urlencode "query=$q" | python3 -c 'import sys,json;r=json.load(sys.stdin)["data"]["result"];print(r[0]["value"][1] if r else "no data yet")'
done
```

**Change the SLO:** edit `slo/safedeploy-slo.yaml`, run `bash slo/generate.sh`, then commit and push. Never edit `deploy/slo-rules.yaml` by hand; it's generated.

## Demo A: a healthy release (should reach 100%)
```bash
cd ~/safedeploy
sed -i '/name: APP_VERSION/{n;s/value: ".*"/value: "v4"/}' deploy/rollout.yaml
sed -i '/name: ERROR_RATE/{n;s/value: ".*"/value: "0"/}' deploy/rollout.yaml
grep -A1 -E 'APP_VERSION|ERROR_RATE' deploy/rollout.yaml
git commit -am "release: v4 (healthy)" && git push
kubectl annotate application safedeploy -n argocd argocd.argoproj.io/refresh=hard --overwrite
kubectl argo rollouts get rollout safedeploy -n safedeploy --watch     # Ctrl+C when ✔ Healthy, Step 4/4
```
Expected: 20% → AnalysisRun ✔ Successful (about 2.5 min) → 60% → 30s → 100%.

## Demo B: a broken release (should roll back by itself)
```bash
cd ~/safedeploy
sed -i '/name: APP_VERSION/{n;s/value: ".*"/value: "v5"/}' deploy/rollout.yaml
sed -i '/name: ERROR_RATE/{n;s/value: ".*"/value: "0.3"/}' deploy/rollout.yaml
git commit -am "release: v5 (contains a bug)" && git push
kubectl annotate application safedeploy -n argocd argocd.argoproj.io/refresh=hard --overwrite
kubectl argo rollouts get rollout safedeploy -n safedeploy --watch     # Ctrl+C when ✖ Degraded
```
Expected after about 90 seconds: `✖ Degraded`, `RolloutAborted … failed (2) > failureLimit (1)`, canary ScaledDown, stable still 5/5.

Evidence:
```bash
kubectl get analysisrun -n safedeploy
kubectl describe analysisrun -n safedeploy $(kubectl get analysisrun -n safedeploy -o name | tail -1 | cut -d/ -f2) | grep -A12 "Measurements:"
```

Close the incident (Git must match reality):
```bash
git revert --no-edit HEAD && git push
kubectl annotate application safedeploy -n argocd argocd.argoproj.io/refresh=hard --overwrite
sleep 30 && kubectl argo rollouts get rollout safedeploy -n safedeploy   # ✔ Healthy
```

## Release through CI (the normal way)
Change something in `app/`, then:
```bash
git add app && git commit -m "feat: my change" && git push
gh run watch $(gh run list --workflow safedeploy-ci.yaml -L 1 --json databaseId -q '.[0].databaseId')
git pull                                                               # get CI's release commit
kubectl argo rollouts get rollout safedeploy -n safedeploy --watch     # Ctrl+C when Healthy
```
If a run fails: `gh run view <run-id> --log-failed | tail -25`

## Load test and DORA report
```bash
PEAK=500 bash loadtest/run.sh     # about 2 minutes; default peak is 50 requests/s
python3 dora/dora.py              # prints the metrics and rewrites docs/DORA.md
```

## Manual controls (emergencies)
```bash
kubectl argo rollouts promote safedeploy -n safedeploy        # approve the next step
kubectl argo rollouts promote safedeploy -n safedeploy --full # skip all steps (use carefully)
kubectl argo rollouts abort   safedeploy -n safedeploy        # stop now, go back to stable
kubectl argo rollouts retry rollout safedeploy -n safedeploy  # retry an aborted rollout
```

## Stop the lab
Double-click `Desktop\k8s-setup\STOP-LAB.bat`. It checks for unsaved work in both repos, **backs up both projects to `Desktop\DevOps-Projects`**, stops the nodes and shuts down WSL.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| App `Sync: Unknown`, no pods | Argo CD slow after boot | Hard refresh (see above); check `.status.conditions` for errors |
| Pods `ErrImageNeverPull` or `ImagePullBackOff` for `safedeploy:v1` | Image missing from the nodes (e.g. cluster recreated) | `cd ~/safedeploy/app && docker build -t safedeploy:v1 . && kind load docker-image safedeploy:v1 --name sre-lab` |
| `kind load` errors about `content digest` | Build attestations | Rebuild with `docker build --provenance=false …` |
| AnalysisRun `Error` (not Failed) | Prometheus query returned nothing | Check the port-forward or query in Prometheus; confirm `rollouts_pod_template_hash` exists on `http_requests_total` |
| `curl localhost:9090` connection refused | The port-forward died | Re-run the Prometheus port-forward |
| `--watch` never ends | It's designed that way | Ctrl+C |

## Rebuild from zero
Assumes the cluster, Argo CD and Prometheus from Project 1 already exist (see Project 1 notes).
```bash
git clone https://github.com/yogeshpriyadarshi33-ops/safedeploy ~/safedeploy && cd ~/safedeploy
kubectl apply -f argocd/argo-rollouts-app.yaml
curl -sLO https://github.com/argoproj/argo-rollouts/releases/latest/download/kubectl-argo-rollouts-linux-amd64
chmod +x kubectl-argo-rollouts-linux-amd64 && sudo mv kubectl-argo-rollouts-linux-amd64 /usr/local/bin/kubectl-argo-rollouts
cd app && docker build -t safedeploy:v1 . && kind load docker-image safedeploy:v1 --name sre-lab && cd ..
kubectl apply -f argocd/safedeploy-app.yaml
```
