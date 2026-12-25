# Load test results (25 Dec 2026)

Tool: k6 2.4.0, running inside the cluster. App: 5 pods, image `57c9b70`.
Setup: kind cluster on one laptop (i5-9300H, 8 GB RAM). Normal traffic is about 5 requests/s.
Each run: 30 s ramp-up, 60 s at the peak, 15 s ramp-down.

**Pass rules:** under 0.5% failed requests (same as the 99.5% SLO), p95 under 250 ms, fewer than 10 dropped iterations.

| Peak (requests/s) | p95 latency | Failed requests | Dropped by k6 | Result |
|---|---|---|---|---|
| 50 | 7.14 ms | 0% | 0 | pass |
| 100 | 7.35 ms | 0% | 0 | pass |
| 200 | 5.91 ms | 0% | 0 | pass |
| 500 | 22.36 ms | 0% | 0 | pass |
| 1000 | 1.28 ms | 0% | 0 | pass |
| **1500** | **1.81 ms** | **0%** | **0** | **pass** |
| 2000 | 5.95 ms | 0% | 188 | fail |

## What this means
- The highest load that met every rule was **1,500 requests/s, 300x normal traffic**.
- At 2,000/s the app still answered every request it received, quickly. The run failed because
  k6 could not start 188 planned requests (about 0.1%). That points to the **test setup** (k6 and the app
  share one laptop CPU, and k6 is capped at 400 virtual users), not to the app. The app's own limit was not reached.
- No app pod restarted during the tests.

## Caveats
- The demo endpoint does almost no work (no database), so a real service would handle far less on this hardware.
- Latency is not comparable between runs: conditions on the laptop changed (500/s was slower than 1,000/s).
- To find the app's true limit, run k6 on a separate machine.

Reproduce: `PEAK=1500 bash loadtest/run.sh`
